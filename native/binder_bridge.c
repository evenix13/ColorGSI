// Изолированный binder-мост для userspace-контейнера GSI на ARM64 Android-устройствах.
// Базируется на архитектуре Apache-2.0 binder bridge с жёсткой блокировкой всех
// хостовых сервисов хранения, шифрования, установки, OTA и сброса (vold, installd, artd,
// keystore2, gatekeeper, weaver, authsecret, recovery, uncrypt, update_engine и OEM-аналогов).
//
// Соединяет два независимых контекста binder:
//   HOST  - /dev/binderfs/binder хостовой ОС (только аппаратные HAL-сервисы)
//   GUEST - приватный экземпляр binderfs внутри контейнера GSI (свой servicemanager)
//
// Все критичные сервисы хоста (данные, ключи, OTA, сброс) жёстко запрещены в DENY[]
// и физически недоступны из гостя. Для Weaver и AuthSecret гость получает локальные
// заглушки, отклоняющие вызовы, чтобы LockSettings не блокировался.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <linux/android/binder.h>
#include <linux/capability.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define HOST 0
#define GUEST 1
#define AID_SYSTEM 1000
#define OTHER(c) (1 - (c))
#define VM_SIZE ((1 * 1024 * 1024) - sysconf(_SC_PAGE_SIZE) * 2)

#define PACK(a, b, c, d) ((uint32_t)(((a) << 24) | ((b) << 16) | ((c) << 8) | (d)))
#define PING_TRANSACTION PACK('_', 'P', 'N', 'G')
#define INTERFACE_TRANSACTION PACK('_', 'N', 'T', 'F')
#define SM_HEADER PACK('S', 'Y', 'S', 'T')
#define SM_GET 1
#define SM_CHECK 3
#define SM_ADD 5
#define SM_LIST 6
#define SM_REGISTER_NOTIFICATIONS 7
#define CB_ON_REGISTRATION 1  // IServiceCallback.onRegistration(String, IBinder), oneway
#define STAB_VINTF 0x3f
#define ST_UNKNOWN_TRANSACTION (-74)
#define ST_DEAD_OBJECT (-32)
#define FIRST_CALL_TRANSACTION 1u
#define LAST_CALL_TRANSACTION 0x00ffffffu
#define ST_FAILED_TRANSACTION ((int32_t)0x80000002)

static const char *CTX_NAME[2] = {"host", "guest"};
static int g_fd[2] = {-1, -1};
static uid_t g_host_uid = 0;
static volatile int g_verbose = 0;
static int g_deny_camera = 0;

static void logf_(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void logf_(const char *fmt, ...) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    fprintf(stderr, "%02d:%02d:%02d [binder_bridge] %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec, buf);
    fflush(stderr);
}
#define LOG(...) logf_(__VA_ARGS__)
#define VLOG(...) do { if (g_verbose) logf_(__VA_ARGS__); } while (0)

// ---------------------------------------------------------------- nodes ---
// A node is an object WE own in context OTHER(ctx) that stands for `handle`
// in context `ctx`. Stubs are local objects with no remote behind them.
typedef struct node {
    int ctx;          // context the real object lives in (-1 for stubs)
    uint32_t handle;  // handle in that context
    const char *stub; // interface descriptor for stubs, else NULL
    const char *lazy; // on-demand host service name, resolved on first call
    volatile int resolved;
    int callback;     // our IServiceCallback for on-demand starts (host side)
    int answers;      // stub replies to every call with int32 `answer`
    int32_t answer;
} node_t;

static pthread_mutex_t g_nodes_lock = PTHREAD_MUTEX_INITIALIZER;
static node_t **g_nodes;
static size_t g_nnodes, g_capnodes;

static int write_cmds(int ctx, const void *buf, size_t len);

static node_t *get_node(int ctx, uint32_t handle) {
    pthread_mutex_lock(&g_nodes_lock);
    for (size_t i = 0; i < g_nnodes; i++) {
        if (g_nodes[i]->ctx == ctx && g_nodes[i]->handle == handle && !g_nodes[i]->stub && !g_nodes[i]->lazy) {
            node_t *n = g_nodes[i];
            pthread_mutex_unlock(&g_nodes_lock);
            return n;
        }
    }
    node_t *n = calloc(1, sizeof *n);
    n->ctx = ctx;
    n->handle = handle;
    if (g_nnodes == g_capnodes) {
        g_capnodes = g_capnodes ? g_capnodes * 2 : 256;
        g_nodes = realloc(g_nodes, g_capnodes * sizeof *g_nodes);
    }
    g_nodes[g_nnodes++] = n;
    pthread_mutex_unlock(&g_nodes_lock);
    // Keep the remote alive for as long as the bridge runs (nodes are never
    // freed in v1; the session ends with a reboot anyway).
    struct { uint32_t c1; uint32_t h1; uint32_t c2; uint32_t h2; } __attribute__((packed)) cmd = {
        BC_INCREFS, handle, BC_ACQUIRE, handle};
    write_cmds(ctx, &cmd, sizeof cmd);
    return n;
}

static node_t *make_stub(const char *descriptor) {
    node_t *n = calloc(1, sizeof *n);
    n->ctx = -1;
    n->stub = descriptor;
    pthread_mutex_lock(&g_nodes_lock);
    if (g_nnodes == g_capnodes) {
        g_capnodes = g_capnodes ? g_capnodes * 2 : 256;
        g_nodes = realloc(g_nodes, g_capnodes * sizeof *g_nodes);
    }
    g_nodes[g_nnodes++] = n;
    pthread_mutex_unlock(&g_nodes_lock);
    return n;
}

// --------------------------------------------------------------- parcel ---
typedef struct {
    uint8_t *data;
    size_t len, cap;
    binder_size_t *offs;
    size_t noffs, capoffs;
} pbuf_t;

static void pb_reserve(pbuf_t *p, size_t n) {
    if (p->len + n > p->cap) {
        size_t c = p->cap ? p->cap : 256;
        while (c < p->len + n) c *= 2;
        p->data = realloc(p->data, c);
        p->cap = c;
    }
}
static void pb_i32(pbuf_t *p, int32_t v) {
    pb_reserve(p, 4);
    memcpy(p->data + p->len, &v, 4);
    p->len += 4;
}
static void pb_str16(pbuf_t *p, const char *s) {
    size_t n = strlen(s);
    pb_i32(p, (int32_t)n);
    size_t bytes = (n + 1) * 2, padded = (bytes + 3) & ~(size_t)3;
    pb_reserve(p, padded);
    uint16_t *u = (uint16_t *)(p->data + p->len);
    for (size_t i = 0; i < n; i++) u[i] = (uint8_t)s[i];
    memset((uint8_t *)u + n * 2, 0, padded - n * 2);
    p->len += padded;
}
static void pb_add_off(pbuf_t *p, binder_size_t off) {
    if (p->noffs == p->capoffs) {
        p->capoffs = p->capoffs ? p->capoffs * 2 : 8;
        p->offs = realloc(p->offs, p->capoffs * sizeof *p->offs);
    }
    p->offs[p->noffs++] = off;
}
static void pb_binder(pbuf_t *p, node_t *n, int32_t stability) {
    pb_reserve(p, sizeof(struct flat_binder_object));
    struct flat_binder_object *o = (void *)(p->data + p->len);
    memset(o, 0, sizeof *o);
    o->hdr.type = BINDER_TYPE_BINDER;
    o->flags = FLAT_BINDER_FLAG_ACCEPTS_FDS | 0x13;  // same as libbinder
    o->binder = (binder_uintptr_t)(uintptr_t)n;
    o->cookie = (binder_uintptr_t)(uintptr_t)n;
    pb_add_off(p, p->len);
    p->len += sizeof *o;
    pb_i32(p, stability);
}
static void pb_iface(pbuf_t *p, const char *iface) {
    pb_i32(p, 0);       // strict mode policy
    pb_i32(p, -1);      // work source: unset
    pb_i32(p, SM_HEADER);
    pb_str16(p, iface);
}
static void pb_free(pbuf_t *p) {
    free(p->data);
    free(p->offs);
    memset(p, 0, sizeof *p);
}

typedef struct {
    const uint8_t *data;
    size_t len, pos;
    const binder_size_t *offs;
    size_t noffs;
} rd_t;
static int rd_i32(rd_t *r, int32_t *v) {
    if (r->pos + 4 > r->len) return -1;
    memcpy(v, r->data + r->pos, 4);
    r->pos += 4;
    return 0;
}
static int rd_str16(rd_t *r, char *out, size_t outsz) {
    int32_t n;
    if (rd_i32(r, &n)) return -1;
    if (n < 0) { out[0] = 0; return 0; }
    size_t bytes = ((size_t)n + 1) * 2, padded = (bytes + 3) & ~(size_t)3;
    if (r->pos + padded > r->len) return -1;
    const uint16_t *u = (const uint16_t *)(r->data + r->pos);
    size_t i;
    for (i = 0; i < (size_t)n && i + 1 < outsz; i++) out[i] = u[i] < 128 ? (char)u[i] : '?';
    out[i] = 0;
    r->pos += padded;
    return 0;
}

// ------------------------------------------------------------- driver io ---
static int bwr(int ctx, const void *w, size_t wl, void *rbuf, size_t rl, size_t *rc) {
    struct binder_write_read b = {0};
    b.write_buffer = (binder_uintptr_t)(uintptr_t)w;
    b.write_size = wl;
    b.read_buffer = (binder_uintptr_t)(uintptr_t)rbuf;
    b.read_size = rl;
    int r;
    do {
        r = ioctl(g_fd[ctx], BINDER_WRITE_READ, &b);
    } while (r < 0 && errno == EINTR);
    if (r < 0) return -errno;
    if (rc) *rc = b.read_consumed;
    return 0;
}
static int write_cmds(int ctx, const void *buf, size_t len) { return bwr(ctx, buf, len, NULL, 0, NULL); }

static void free_buffer(int ctx, binder_uintptr_t buf) {
    struct { uint32_t cmd; binder_uintptr_t p; } __attribute__((packed)) c = {BC_FREE_BUFFER, buf};
    write_cmds(ctx, &c, sizeof c);
}

typedef struct {
    int ok;  // 1 = BR_REPLY received
    int32_t status;
    struct binder_transaction_data tr;
} reply_t;

static void spawn_looper(int ctx, int enter);
static int sm_lookup(int ctx, uint32_t code, const char *name, int *kind, uint32_t *handle, struct node **own, int32_t *stab);
static pthread_mutex_t g_lazy_lock = PTHREAD_MUTEX_INITIALIZER;
static node_t *get_node(int ctx, uint32_t handle);
// One pending on-demand start at a time (serialised by g_lazy_lock); the
// host servicemanager reports the registration to our callback node.
static struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    char name[256];
    uint32_t handle;
    int got;
} g_pending = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, "", 0, 0};
static struct node *g_cb_node;
static void handle_incoming(int ctx, struct binder_transaction_data *tr);

enum { WAIT_REPLY, WAIT_COMPLETE, LOOP };

// Reads and processes driver commands on `ctx` until the wait condition.
// Returns 0, or a negative binder status for failed transactions.
// The driver can return several commands in one read. Unprocessed ones are
// kept per thread and context, and nested run() calls (a callback handled
// while waiting) consume them in order, so returning early on a reply or
// TRANSACTION_COMPLETE never drops a nested BR_TRANSACTION or an outer reply.
static __thread struct { uint8_t buf[512]; size_t pos, got; } t_rq[2];

static int run(int ctx, int mode, reply_t *rep) {
    for (;;) {
        if (t_rq[ctx].pos + 4 > t_rq[ctx].got) {
            size_t got = 0;
            t_rq[ctx].pos = t_rq[ctx].got = 0;
            int e = bwr(ctx, NULL, 0, t_rq[ctx].buf, sizeof t_rq[ctx].buf, &got);
            if (e) {
                if (mode == LOOP) { usleep(10000); continue; }
                return ST_FAILED_TRANSACTION;
            }
            t_rq[ctx].got = got;
        }
        while (t_rq[ctx].pos + 4 <= t_rq[ctx].got) {
            uint32_t cmd;
            memcpy(&cmd, t_rq[ctx].buf + t_rq[ctx].pos, 4);
            size_t sz = _IOC_SIZE(cmd);
            if (t_rq[ctx].pos + 4 + sz > t_rq[ctx].got) {
                t_rq[ctx].pos = t_rq[ctx].got;  // truncated command; drop rest
                break;
            }
            // Copy the argument out and advance before handling: a nested
            // run() on this thread continues from the next command.
            uint8_t arg[sizeof(struct binder_transaction_data) + 16];
            memcpy(arg, t_rq[ctx].buf + t_rq[ctx].pos + 4, sz < sizeof arg ? sz : sizeof arg);
            t_rq[ctx].pos += 4 + sz;
            switch (cmd) {
            case BR_NOOP:
            case BR_OK:
            case BR_RELEASE:
            case BR_DECREFS:
                break;
            case BR_INCREFS:
            case BR_ACQUIRE: {
                struct binder_ptr_cookie pc;
                memcpy(&pc, arg, sizeof pc);
                struct { uint32_t c; struct binder_ptr_cookie pc; } __attribute__((packed)) a = {
                    cmd == BR_INCREFS ? BC_INCREFS_DONE : BC_ACQUIRE_DONE, pc};
                write_cmds(ctx, &a, sizeof a);
                break;
            }
            case BR_SPAWN_LOOPER:
                spawn_looper(ctx, 0);
                break;
            case BR_TRANSACTION_COMPLETE:
                if (mode == WAIT_COMPLETE) return 0;
                break;
            case BR_TRANSACTION: {
                struct binder_transaction_data tr;
                memcpy(&tr, arg, sizeof tr);
                handle_incoming(ctx, &tr);
                break;
            }
            case BR_REPLY:
                if (rep) {
                    memcpy(&rep->tr, arg, sizeof rep->tr);
                    rep->ok = 1;
                    if (rep->tr.flags & TF_STATUS_CODE) {
                        int32_t st = 0;
                        if (rep->tr.data_size >= 4) memcpy(&st, (void *)(uintptr_t)rep->tr.data.ptr.buffer, 4);
                        free_buffer(ctx, rep->tr.data.ptr.buffer);
                        rep->ok = 0;
                        return st ? st : ST_FAILED_TRANSACTION;
                    }
                }
                if (mode == WAIT_REPLY) return 0;
                break;
            case BR_DEAD_REPLY:
                if (mode != LOOP) return ST_DEAD_OBJECT;
                break;
            case BR_FAILED_REPLY:
            case BR_FROZEN_REPLY:
                if (mode != LOOP) return ST_FAILED_TRANSACTION;
                break;
            case BR_ERROR: {
                int32_t e2;
                memcpy(&e2, arg, 4);
                LOG("%s: BR_ERROR %d", CTX_NAME[ctx], e2);
                if (mode != LOOP) return e2 ? e2 : ST_FAILED_TRANSACTION;
                break;
            }
            default:
                VLOG("%s: ignoring BR cmd 0x%x", CTX_NAME[ctx], cmd);
                break;
            }
        }
    }
}

// Sends a transaction on ctx. For two-way calls, *rep receives the reply
// buffer (caller must free_buffer it).
static int transact(int ctx, uint32_t handle, uint32_t code, uint32_t flags, pbuf_t *p, reply_t *rep) {
    struct { uint32_t cmd; struct binder_transaction_data tr; } __attribute__((packed)) w;
    memset(&w, 0, sizeof w);
    w.cmd = BC_TRANSACTION;
    w.tr.target.handle = handle;
    w.tr.code = code;
    w.tr.flags = flags;
    w.tr.data_size = p ? p->len : 0;
    w.tr.offsets_size = p ? p->noffs * sizeof(binder_size_t) : 0;
    w.tr.data.ptr.buffer = p ? (binder_uintptr_t)(uintptr_t)p->data : 0;
    w.tr.data.ptr.offsets = p ? (binder_uintptr_t)(uintptr_t)p->offs : 0;
    if (write_cmds(ctx, &w, sizeof w)) return ST_FAILED_TRANSACTION;
    if (flags & TF_ONE_WAY) return run(ctx, WAIT_COMPLETE, NULL);
    reply_t local = {0};
    if (!rep) rep = &local;
    int st = run(ctx, WAIT_REPLY, rep);
    if (rep == &local && local.ok) free_buffer(ctx, local.tr.data.ptr.buffer);
    return st;
}

static void send_reply(int ctx, pbuf_t *p, uint32_t flags, int32_t status) {
    pbuf_t tmp = {0};
    if (status) {
        pb_i32(&tmp, status);
        p = &tmp;
        flags = TF_STATUS_CODE;
    }
    struct { uint32_t cmd; struct binder_transaction_data tr; } __attribute__((packed)) w;
    memset(&w, 0, sizeof w);
    w.cmd = BC_REPLY;
    w.tr.flags = flags & ~TF_ONE_WAY;
    w.tr.data_size = p ? p->len : 0;
    w.tr.offsets_size = p ? p->noffs * sizeof(binder_size_t) : 0;
    w.tr.data.ptr.buffer = p ? (binder_uintptr_t)(uintptr_t)p->data : 0;
    w.tr.data.ptr.offsets = p ? (binder_uintptr_t)(uintptr_t)p->offs : 0;
    if (write_cmds(ctx, &w, sizeof w) == 0) run(ctx, WAIT_COMPLETE, NULL);
    pb_free(&tmp);
}

// ----------------------------------------------------------- translation ---
typedef struct { int fds[64]; int n; } fdlist_t;
static void close_fds(fdlist_t *f) {
    for (int i = 0; i < f->n; i++) close(f->fds[i]);
    f->n = 0;
}

// Copies a parcel received on `src` into `out`, rewriting objects so it can
// be sent on OTHER(src).
static int translate(int src, const struct binder_transaction_data *tr, pbuf_t *out, fdlist_t *fds) {
    int dst = OTHER(src);
    pb_reserve(out, tr->data_size);
    memcpy(out->data, (void *)(uintptr_t)tr->data.ptr.buffer, tr->data_size);
    out->len = tr->data_size;
    size_t n = tr->offsets_size / sizeof(binder_size_t);
    const binder_size_t *offs = (const void *)(uintptr_t)tr->data.ptr.offsets;
    for (size_t i = 0; i < n; i++) {
        binder_size_t o = offs[i];
        if (o + sizeof(struct binder_object_header) > out->len) return -1;
        struct binder_object_header *h = (void *)(out->data + o);
        switch (h->type) {
        case BINDER_TYPE_HANDLE:
        case BINDER_TYPE_WEAK_HANDLE: {
            struct flat_binder_object *f = (void *)h;
            node_t *nd = get_node(src, f->handle);
            f->hdr.type = h->type == BINDER_TYPE_HANDLE ? BINDER_TYPE_BINDER : BINDER_TYPE_WEAK_BINDER;
            // Our proxy node must accept fds (graphics buffers, shared memory)
            // and must not ask for security contexts we do not parse.
            f->flags = (f->flags & ~FLAT_BINDER_FLAG_TXN_SECURITY_CTX) | FLAT_BINDER_FLAG_ACCEPTS_FDS;
            f->binder = (binder_uintptr_t)(uintptr_t)nd;
            f->cookie = (binder_uintptr_t)(uintptr_t)nd;
            break;
        }
        case BINDER_TYPE_BINDER:
        case BINDER_TYPE_WEAK_BINDER: {
            struct flat_binder_object *f = (void *)h;
            node_t *nd = (node_t *)(uintptr_t)f->cookie;
            if (!nd) break;  // null binder
            if (nd->stub || nd->ctx != dst || (nd->lazy && !nd->resolved)) {
                LOG("refusing to pass %s object to %s", nd->stub ? nd->stub : "foreign", CTX_NAME[dst]);
                return -1;
            }
            uint32_t hd = nd->handle;
            f->hdr.type = h->type == BINDER_TYPE_BINDER ? BINDER_TYPE_HANDLE : BINDER_TYPE_WEAK_HANDLE;
            f->binder = 0;
            f->handle = hd;
            f->cookie = 0;
            break;
        }
        case BINDER_TYPE_FD: {
            struct binder_fd_object *f = (void *)h;
            if (fds->n < 64) fds->fds[fds->n++] = (int)f->fd;
            break;
        }
        default:
            LOG("unsupported binder object type 0x%x (HIDL?)", h->type);
            return -1;
        }
        pb_add_off(out, o);
    }
    return 0;
}

static void stub_reply(int ctx, node_t *nd, struct binder_transaction_data *tr) {
    if (tr->flags & TF_ONE_WAY) return;
    static uint32_t boot_stub_logs = 0;
    pbuf_t p = {0};
    if (tr->code == PING_TRANSACTION) {
        send_reply(ctx, &p, 0, 0);
    } else if (tr->code == INTERFACE_TRANSACTION) {
        pb_str16(&p, nd->stub);
        send_reply(ctx, &p, 0, 0);
    } else if (nd->answers) {
        pb_i32(&p, nd->answer);
        send_reply(ctx, &p, 0, 0);
    } else if (nd->stub && !strcmp(nd->stub, "android.hardware.boot.IBootControl") && tr->code == 8u) {
        if (__atomic_load_n(&boot_stub_logs, __ATOMIC_RELAXED) < 8 &&
            __atomic_fetch_add(&boot_stub_logs, 1, __ATOMIC_RELAXED) < 8) {
            LOG("stub %s: no-op markBootSuccessful (code %u)", nd->stub, tr->code);
        } else {
            VLOG("stub %s: no-op markBootSuccessful (code %u)", nd->stub, tr->code);
        }
        pb_i32(&p, 0);
        send_reply(ctx, &p, 0, 0);
    } else {
        if (nd->stub && !strcmp(nd->stub, "android.hardware.boot.IBootControl")) {
            if (__atomic_load_n(&boot_stub_logs, __ATOMIC_RELAXED) < 8 &&
                __atomic_fetch_add(&boot_stub_logs, 1, __ATOMIC_RELAXED) < 8) {
                LOG("stub %s: refusing code %u", nd->stub, tr->code);
            } else {
                VLOG("stub %s: refusing code %u", nd->stub, tr->code);
            }
        } else {
            VLOG("stub %s: refusing code %u", nd->stub, tr->code);
        }
        send_reply(ctx, NULL, 0, ST_UNKNOWN_TRANSACTION);
    }
    pb_free(&p);
}

// One-way guest calls into host services that the bridge drops instead of
// forwarding (e.g. ISupplicant.terminate() when toggling Wi-Fi off in guest).
static const struct { const char *iface; uint32_t code; } SWALLOW[] = {
    {"android.hardware.wifi.supplicant.ISupplicant", 13},
};

static int swallow_guest_call(const struct binder_transaction_data *tr) {
    if (!(tr->flags & TF_ONE_WAY)) return 0;
    rd_t r = {(void *)(uintptr_t)tr->data.ptr.buffer, tr->data_size, 0, NULL, 0};
    int32_t skip;
    char desc[128];
    // Interface token: strict-mode policy, work source, header, descriptor.
    if (rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_str16(&r, desc, sizeof desc)) return 0;
    for (size_t i = 0; i < sizeof SWALLOW / sizeof SWALLOW[0]; i++) {
        if (tr->code == SWALLOW[i].code && !strcmp(desc, SWALLOW[i].iface)) {
            LOG("dropped guest call %s/%u", desc, tr->code);
            return 1;
        }
    }
    return 0;
}

// INetd.ipSecSetEncapSocketOwner(socket, newUid) (code 19): bridge adopts
// socket ownership so host netd accepts the call on behalf of guest uid 1000.
#define NETD_IFACE "android.net.INetd"
#define NETD_IPSEC_SET_ENCAP_SOCKET_OWNER 19

static void adopt_guest_socket(const struct binder_transaction_data *tr) {
    if (tr->code != NETD_IPSEC_SET_ENCAP_SOCKET_OWNER || (tr->flags & TF_ONE_WAY)) return;
    rd_t r = {(void *)(uintptr_t)tr->data.ptr.buffer, tr->data_size, 0, NULL, 0};
    int32_t skip;
    char desc[64];
    if (rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_str16(&r, desc, sizeof desc)) return;
    if (strcmp(desc, NETD_IFACE)) return;
    size_t n = tr->offsets_size / sizeof(binder_size_t);
    const binder_size_t *offs = (const void *)(uintptr_t)tr->data.ptr.offsets;
    for (size_t i = 0; i < n; i++) {
        if (offs[i] + sizeof(struct binder_fd_object) > tr->data_size) continue;
        const struct binder_fd_object *f = (const void *)((const char *)(uintptr_t)tr->data.ptr.buffer + offs[i]);
        if (f->hdr.type != BINDER_TYPE_FD) continue;
        struct stat st;
        if (fstat((int)f->fd, &st) || !S_ISSOCK(st.st_mode)) continue;
        if (fchown((int)f->fd, g_host_uid, (gid_t)-1))
            LOG("could not take IPsec encap socket for netd: %s", strerror(errno));
    }
}

// ICameraService.connectDevice (code 4): rewrite clientAttribution pid/uid to
// USE_CALLING_PID/UID (-1) so host cameraserver trusts calls forwarded by bridge.
#define CAMERA_IFACE "android.hardware.ICameraService"
#define CAMERA_CONNECT_DEVICE 4

static void use_bridge_camera_identity(const struct binder_transaction_data *tr, pbuf_t *out) {
    if (tr->code != CAMERA_CONNECT_DEVICE || (tr->flags & TF_ONE_WAY)) return;
    rd_t r = {out->data, out->len, 0, NULL, 0};
    int32_t skip;
    char desc[64];
    if (rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_str16(&r, desc, sizeof desc)) return;
    if (strcmp(desc, CAMERA_IFACE)) return;
    int32_t uid = (int32_t)tr->sender_euid;
    for (size_t p = (r.pos + 3) & ~(size_t)3; p + 16 <= out->len; p += 4) {
        int32_t v[4];
        memcpy(v, out->data + p, 16);
        if (v[0] != 1 || v[1] < 16 || v[3] != uid) continue;
        v[2] = -1;
        v[3] = -1;
        memcpy(out->data + p, v, 16);
        return;
    }
    LOG("camera connect from uid %d: client identity not found", uid);
}

// Коды транзакций пробрасываются напрямую без сдвига.
static uint32_t host_code(const struct binder_transaction_data *tr) {
    return tr->code;
}

#define DIAG_MAX_ENTRIES 64
#define DIAG_MAX_LOGS 128
#define DIAG_MAX_ST_LOGS 64

typedef struct {
    int used;
    char desc[96];
    uint32_t code;
    uint32_t count;
    int logged_err;
} diag_entry_t;

static pthread_mutex_t g_diag_lock = PTHREAD_MUTEX_INITIALIZER;
static diag_entry_t g_diag_tab[DIAG_MAX_ENTRIES];
static uint32_t g_diag_logs = 0;
static uint32_t g_diag_st_logs = 0;
typedef struct { uint32_t code; uint32_t err_streak; int stub; } aps_stub_slot_t;
static aps_stub_slot_t g_aps_stubs[] = { {101u, 0u, 0}, {106u, 0u, 0} };

static int aps_stub_slot_index(uint32_t code) {
    for (size_t i = 0; i < sizeof(g_aps_stubs) / sizeof(g_aps_stubs[0]); i++) {
        if (g_aps_stubs[i].code == code) return (int)i;
    }
    return -1;
}

static void send_ok_false_reply(int ctx) {
    pbuf_t okp = {0};
    pb_i32(&okp, 0);
    pb_i32(&okp, 0);
    send_reply(ctx, &okp, 0, 0);
    pb_free(&okp);
}

static int diag_is_soundtrigger(const char *desc) {
    return strstr(desc, "soundtrigger") != NULL ||
           strstr(desc, "SoundTrigger") != NULL ||
           strstr(desc, "CaptureState") != NULL;
}

static int diag_match_iface(const char *desc) {
    return !strcmp(desc, "android.media.IAudioPolicyService") ||
           diag_is_soundtrigger(desc);
}

static int diag_read_iface_desc(const struct binder_transaction_data *tr, char *out, size_t outsz) {
    if (!tr || !out || outsz == 0 || !tr->data.ptr.buffer || tr->data_size < 16) return 0;
    rd_t r = {(const uint8_t *)(uintptr_t)tr->data.ptr.buffer, tr->data_size, 0, NULL, 0};
    int32_t skip;
    if (rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_i32(&r, &skip) || rd_str16(&r, out, outsz)) return 0;
    return out[0] != 0;
}

static void diag_record_tx(const char *desc, uint32_t code, uint32_t flags,
                           int st, int has_rep_i32, int32_t rep_i32) {
    uint32_t cnt = 0;
    int do_log = 0;

    pthread_mutex_lock(&g_diag_lock);
    int slot = -1;
    for (int i = 0; i < DIAG_MAX_ENTRIES; i++) {
        if (g_diag_tab[i].used && g_diag_tab[i].code == code && !strcmp(g_diag_tab[i].desc, desc)) {
            slot = i;
            break;
        }
        if (!g_diag_tab[i].used && slot < 0) slot = i;
    }
    if (slot < 0) {
        pthread_mutex_unlock(&g_diag_lock);
        return;
    }
    if (!g_diag_tab[slot].used) {
        g_diag_tab[slot].used = 1;
        snprintf(g_diag_tab[slot].desc, sizeof g_diag_tab[slot].desc, "%s", desc);
        g_diag_tab[slot].code = code;
        g_diag_tab[slot].count = 0;
        g_diag_tab[slot].logged_err = 0;
    }
    cnt = ++g_diag_tab[slot].count;

    int is_first_err = (st != 0 && !g_diag_tab[slot].logged_err);
    int is_first_nz_reply = (cnt == 1u && has_rep_i32 && rep_i32 != 0);
    int is_milestone = (cnt == 50u || cnt == 500u || (cnt >= 5000u && (cnt % 5000u) == 0u));
    if (is_first_err || is_first_nz_reply || is_milestone) {
        if (diag_is_soundtrigger(desc)) {
            if (g_diag_st_logs < DIAG_MAX_ST_LOGS) {
                g_diag_st_logs++;
                do_log = 1;
            }
        } else {
            if (g_diag_logs < DIAG_MAX_LOGS) {
                g_diag_logs++;
                do_log = 1;
            }
        }
        if (is_first_err) {
            g_diag_tab[slot].logged_err = 1;
        }
    }
    pthread_mutex_unlock(&g_diag_lock);

    if (do_log) {
        if (has_rep_i32) {
            LOG("diag g->h desc=%s code=%u flags=0x%x st=%d rep_i32=%d n=%u",
                desc, code, flags, st, rep_i32, cnt);
        } else {
            LOG("diag g->h desc=%s code=%u flags=0x%x st=%d rep_i32=na n=%u",
                desc, code, flags, st, cnt);
        }
    }
}

static void handle_incoming(int ctx, struct binder_transaction_data *tr) {
    node_t *nd = (node_t *)(uintptr_t)tr->cookie;
    int oneway = tr->flags & TF_ONE_WAY;
    if (!nd) {
        if (!oneway) send_reply(ctx, NULL, 0, ST_UNKNOWN_TRANSACTION);
        free_buffer(ctx, tr->data.ptr.buffer);
        return;
    }
    if (nd->callback) {
        // onRegistration(name, binder) from the host servicemanager.
        if (tr->code == CB_ON_REGISTRATION) {
            rd_t r = {(void *)(uintptr_t)tr->data.ptr.buffer, tr->data_size, 0, NULL, 0};
            int32_t skip;
            char desc[128], name[256];
            if (!rd_i32(&r, &skip) && !rd_i32(&r, &skip) && !rd_i32(&r, &skip) && !rd_str16(&r, desc, sizeof desc) &&
                !rd_str16(&r, name, sizeof name) && r.pos + sizeof(struct flat_binder_object) <= r.len) {
                struct flat_binder_object f;
                memcpy(&f, r.data + r.pos, sizeof f);
                pthread_mutex_lock(&g_pending.mu);
                if (f.hdr.type == BINDER_TYPE_HANDLE && !g_pending.got && !strcmp(name, g_pending.name)) {
                    get_node(HOST, f.handle);  // our strong ref keeps it running
                    g_pending.handle = f.handle;
                    g_pending.got = 1;
                    pthread_cond_broadcast(&g_pending.cv);
                }
                pthread_mutex_unlock(&g_pending.mu);
            }
        }
        if (!oneway) send_reply(ctx, NULL, 0, 0);
        free_buffer(ctx, tr->data.ptr.buffer);
        return;
    }
    if (nd->stub) {
        stub_reply(ctx, nd, tr);
        free_buffer(ctx, tr->data.ptr.buffer);
        return;
    }
    if (nd->lazy && !nd->resolved) {
        // First call to an on-demand host service: getService() makes the
        // host servicemanager start it and wait for it. Our reference then
        // keeps it alive (lazy services exit when they have no clients).
        pthread_mutex_lock(&g_lazy_lock);
        if (!nd->resolved) {
            int kind;
            uint32_t h = 0;
            struct node *own = NULL;
            int32_t stab = 0;
            // Same as libbinder's waitForService(): ask for notification,
            // trigger the start with getService(), then wait up to 10 s.
            pthread_mutex_lock(&g_pending.mu);
            snprintf(g_pending.name, sizeof g_pending.name, "%s", nd->lazy);
            g_pending.got = 0;
            pthread_mutex_unlock(&g_pending.mu);
            {
                pbuf_t p = {0};
                pb_iface(&p, "android.os.IServiceManager");
                pb_str16(&p, nd->lazy);
                pb_binder(&p, g_cb_node, 0x0c);
                transact(HOST, 0, SM_REGISTER_NOTIFICATIONS, TF_ACCEPT_FDS, &p, NULL);
                pb_free(&p);
            }
            int got = !sm_lookup(HOST, SM_GET, nd->lazy, &kind, &h, &own, &stab) && kind == 1;
            if (!got) {
                struct timespec dl;
                clock_gettime(CLOCK_REALTIME, &dl);
                dl.tv_sec += 10;
                pthread_mutex_lock(&g_pending.mu);
                while (!g_pending.got && pthread_cond_timedwait(&g_pending.cv, &g_pending.mu, &dl) == 0) {}
                if (g_pending.got) { h = g_pending.handle; got = 1; kind = 1; }
                pthread_mutex_unlock(&g_pending.mu);
            }
            pthread_mutex_lock(&g_pending.mu);
            g_pending.name[0] = 0;
            pthread_mutex_unlock(&g_pending.mu);
            if (got) {
                nd->handle = h;
                nd->resolved = 1;
                LOG("started on-demand host service %s", nd->lazy);
            } else {
                LOG("on-demand host service %s could not be started", nd->lazy);
            }
        }
        pthread_mutex_unlock(&g_lazy_lock);
        if (!nd->resolved) {
            if (!oneway) send_reply(ctx, NULL, 0, ST_DEAD_OBJECT);
            free_buffer(ctx, tr->data.ptr.buffer);
            return;
        }
    }
    if (ctx == GUEST && swallow_guest_call(tr)) {
        free_buffer(ctx, tr->data.ptr.buffer);
        return;
    }
    if (ctx == GUEST) adopt_guest_socket(tr);
    int dst = nd->ctx;
    char diag_desc[96] = {0};
    int has_desc = (ctx == GUEST && dst == HOST &&
                    diag_read_iface_desc(tr, diag_desc, sizeof diag_desc));
    if (has_desc && !strcmp(diag_desc, "com.android.internal.net.IOemNetd")) {
        static uint32_t oem_netd_logs = 0;
        if (__atomic_load_n(&oem_netd_logs, __ATOMIC_RELAXED) < 8u &&
            __atomic_fetch_add(&oem_netd_logs, 1u, __ATOMIC_RELAXED) < 8u) {
            LOG("stubbed guest IOemNetd call code=%u flags=0x%x", tr->code, tr->flags);
        }
        free_buffer(ctx, tr->data.ptr.buffer);
        if (!oneway) send_ok_false_reply(ctx);
        return;
    }
    int diag_hit = (has_desc && diag_match_iface(diag_desc));
    int aps_slot = (ctx == GUEST && dst == HOST && !oneway && diag_hit &&
                    tr->offsets_size > 0 &&
                    !strcmp(diag_desc, "android.media.IAudioPolicyService"))
                   ? aps_stub_slot_index(tr->code)
                   : -1;
    if (aps_slot >= 0 && __atomic_load_n(&g_aps_stubs[aps_slot].stub, __ATOMIC_ACQUIRE)) {
        free_buffer(ctx, tr->data.ptr.buffer);
        send_ok_false_reply(ctx);
        return;
    }
    pbuf_t out = {0};
    fdlist_t fds = {0};
    if (translate(ctx, tr, &out, &fds)) {
        if (!oneway) send_reply(ctx, NULL, 0, ST_FAILED_TRANSACTION);
        free_buffer(ctx, tr->data.ptr.buffer);
        close_fds(&fds);
        pb_free(&out);
        return;
    }
    if (ctx == GUEST) use_bridge_camera_identity(tr, &out);
    uint32_t flags = tr->flags & (TF_ONE_WAY | TF_ACCEPT_FDS | TF_CLEAR_BUF);
    if (fds.n) flags |= TF_ACCEPT_FDS;
    reply_t rep = {0};
    uint32_t code = (ctx == GUEST && dst == HOST) ? host_code(tr) : tr->code;
    int st = transact(dst, nd->handle, code, flags, &out, oneway ? NULL : &rep);
    close_fds(&fds);
    pb_free(&out);
    free_buffer(ctx, tr->data.ptr.buffer);
    if (oneway) {
        if (diag_hit) diag_record_tx(diag_desc, code, flags, st, 0, 0);
        return;
    }
    if (st || !rep.ok) {
        if (diag_hit) diag_record_tx(diag_desc, code, flags, st ? st : ST_FAILED_TRANSACTION, 0, 0);
        if (aps_slot >= 0 && st == -1) {
            int just_activated = 0;
            int stub_active = 0;
            pthread_mutex_lock(&g_diag_lock);
            g_aps_stubs[aps_slot].err_streak++;
            if (!g_aps_stubs[aps_slot].stub && g_aps_stubs[aps_slot].err_streak >= 3u) {
                __atomic_store_n(&g_aps_stubs[aps_slot].stub, 1, __ATOMIC_RELEASE);
                just_activated = 1;
                stub_active = 1;
            } else {
                stub_active = g_aps_stubs[aps_slot].stub;
            }
            pthread_mutex_unlock(&g_diag_lock);
            if (just_activated) {
                LOG("diag stub: activated NO_ERROR+false for IAudioPolicyService code=%u after 3x st=-1",
                    g_aps_stubs[aps_slot].code);
            }
            if (stub_active) {
                send_ok_false_reply(ctx);
                return;
            }
        }
        if (dst == GUEST && st != 0) {
            static int host_to_guest_err_logs = 0;
            if (__atomic_load_n(&host_to_guest_err_logs, __ATOMIC_RELAXED) < 32 &&
                __atomic_fetch_add(&host_to_guest_err_logs, 1, __ATOMIC_RELAXED) < 32) {
                LOG("host->guest_cb transact code=%u failed st=%d", code, st);
            }
        }
        send_reply(ctx, NULL, 0, st ? st : ST_FAILED_TRANSACTION);
        return;
    }
    if (aps_slot >= 0) {
        pthread_mutex_lock(&g_diag_lock);
        if (!g_aps_stubs[aps_slot].stub) g_aps_stubs[aps_slot].err_streak = 0;
        pthread_mutex_unlock(&g_diag_lock);
    }
    if (diag_hit) {
        int has_rep_i32 = 0;
        int32_t rep_i32 = 0;
        if (rep.tr.data.ptr.buffer && rep.tr.data_size >= 4) {
            memcpy(&rep_i32, (const void *)(uintptr_t)rep.tr.data.ptr.buffer, 4);
            has_rep_i32 = 1;
        }
        diag_record_tx(diag_desc, code, flags, 0, has_rep_i32, rep_i32);
    }
    pbuf_t back = {0};
    fdlist_t fds2 = {0};
    if (translate(dst, &rep.tr, &back, &fds2)) {
        send_reply(ctx, NULL, 0, ST_FAILED_TRANSACTION);
    } else {
        send_reply(ctx, &back, rep.tr.flags & (TF_CLEAR_BUF), 0);
    }
    free_buffer(dst, rep.tr.data.ptr.buffer);
    close_fds(&fds2);
    pb_free(&back);
}

// ---------------------------------------------------------------- threads ---
typedef struct { int ctx; int enter; } loop_arg_t;
static void *looper(void *a) {
    loop_arg_t la = *(loop_arg_t *)a;
    free(a);
    uint32_t c = la.enter ? BC_ENTER_LOOPER : BC_REGISTER_LOOPER;
    write_cmds(la.ctx, &c, sizeof c);
    run(la.ctx, LOOP, NULL);
    return NULL;
}
static void spawn_looper(int ctx, int enter) {
    loop_arg_t *a = malloc(sizeof *a);
    a->ctx = ctx;
    a->enter = enter;
    pthread_t t;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&at, 1024 * 1024);
    if (pthread_create(&t, &at, looper, a)) free(a);
    pthread_attr_destroy(&at);
}

// --------------------------------------------------------- servicemanager ---
typedef struct { char **v; size_t n; } names_t;
static void names_free(names_t *s) {
    for (size_t i = 0; i < s->n; i++) free(s->v[i]);
    free(s->v);
    s->v = NULL;
    s->n = 0;
}
static int names_has(const names_t *s, const char *x) {
    for (size_t i = 0; i < s->n; i++)
        if (!strcmp(s->v[i], x)) return 1;
    return 0;
}
static void names_add(names_t *s, const char *x) {
    if (names_has(s, x)) return;
    s->v = realloc(s->v, (s->n + 1) * sizeof *s->v);
    s->v[s->n++] = strdup(x);
}
static int sm_list(int ctx, names_t *out) {
    pbuf_t p = {0};
    pb_iface(&p, "android.os.IServiceManager");
    pb_i32(&p, 0xf);  // DUMP_FLAG_PRIORITY_ALL
    reply_t rep = {0};
    int st = transact(ctx, 0, SM_LIST, TF_ACCEPT_FDS, &p, &rep);
    pb_free(&p);
    if (st || !rep.ok) return st ? st : -1;
    rd_t r = {(void *)(uintptr_t)rep.tr.data.ptr.buffer, rep.tr.data_size, 0, NULL, 0};
    int32_t ex, count;
    int ret = -1;
    if (!rd_i32(&r, &ex) && ex == 0 && !rd_i32(&r, &count) && count >= 0) {
        char name[512];
        ret = 0;
        for (int32_t i = 0; i < count; i++) {
            if (rd_str16(&r, name, sizeof name)) { ret = -1; break; }
            names_add(out, name);
        }
    }
    free_buffer(ctx, rep.tr.data.ptr.buffer);
    return ret;
}

// Looks a service up. *kind: 0 = not found, 1 = remote handle, 2 = our own node.
static int sm_lookup(int ctx, uint32_t code, const char *name, int *kind, uint32_t *handle, node_t **own, int32_t *stab) {
    pbuf_t p = {0};
    pb_iface(&p, "android.os.IServiceManager");
    pb_str16(&p, name);
    reply_t rep = {0};
    int st = transact(ctx, 0, code, TF_ACCEPT_FDS, &p, &rep);
    pb_free(&p);
    *kind = 0;
    if (st || !rep.ok) return st ? st : -1;
    rd_t r = {(void *)(uintptr_t)rep.tr.data.ptr.buffer, rep.tr.data_size, 0, NULL, 0};
    int32_t ex;
    if (!rd_i32(&r, &ex) && ex == 0 && r.pos + sizeof(struct flat_binder_object) <= r.len) {
        struct flat_binder_object f;
        memcpy(&f, r.data + r.pos, sizeof f);
        r.pos += sizeof f;
        int32_t s = 0;
        rd_i32(&r, &s);
        *stab = s;
        if (f.hdr.type == BINDER_TYPE_HANDLE) {
            *kind = 1;
            *handle = f.handle;
            // Take our own reference before the reply buffer (and the
            // kernel's temporary one) is freed.
            get_node(ctx, f.handle);
        } else if (f.hdr.type == BINDER_TYPE_BINDER && f.cookie) {
            *kind = 2;
            *own = (node_t *)(uintptr_t)f.cookie;
        }
    }
    free_buffer(ctx, rep.tr.data.ptr.buffer);
    return 0;
}

static int sm_check(int ctx, const char *name, int *kind, uint32_t *handle, node_t **own, int32_t *stab) {
    return sm_lookup(ctx, SM_CHECK, name, kind, handle, own, stab);
}

static int binder_is_dead(int ctx, uint32_t handle) {
    return transact(ctx, handle, PING_TRANSACTION, 0, NULL, NULL) == ST_DEAD_OBJECT;
}

// Проверяет, мёртв ли сервис `name` в реестре HOST (fail-closed: при любой ошибке IPC
// или исключении возвращает 0), не создавая постоянной записи в g_nodes и освобождая
// временную ссылку BC_RELEASE/BC_DECREFS после PING_TRANSACTION.
static int host_service_is_dead(const char *name) {
    pbuf_t p = {0};
    pb_iface(&p, "android.os.IServiceManager");
    pb_str16(&p, name);
    reply_t rep = {0};
    int st = transact(HOST, 0, SM_CHECK, TF_ACCEPT_FDS, &p, &rep);
    pb_free(&p);
    if (st != 0 || !rep.ok) return 0;

    rd_t r = {(void *)(uintptr_t)rep.tr.data.ptr.buffer, rep.tr.data_size, 0, NULL, 0};
    int32_t ex = -1;
    int dead = 0;
    int have_handle = 0;
    uint32_t hh = 0;
    if (!rd_i32(&r, &ex) && ex == 0 && r.pos + sizeof(struct flat_binder_object) <= r.len) {
        struct flat_binder_object f;
        memcpy(&f, r.data + r.pos, sizeof f);
        if (f.hdr.type == BINDER_TYPE_BINDER && !f.cookie) {
            dead = 1;
        } else if (f.hdr.type == BINDER_TYPE_HANDLE) {
            have_handle = 1;
            hh = f.handle;
            struct { uint32_t c1; uint32_t h1; uint32_t c2; uint32_t h2; } __attribute__((packed)) acq = {
                BC_INCREFS, hh, BC_ACQUIRE, hh};
            write_cmds(HOST, &acq, sizeof acq);
        }
    }
    free_buffer(HOST, rep.tr.data.ptr.buffer);
    if (have_handle) {
        dead = binder_is_dead(HOST, hh);
        struct { uint32_t c1; uint32_t h1; uint32_t c2; uint32_t h2; } __attribute__((packed)) rel = {
            BC_RELEASE, hh, BC_DECREFS, hh};
        write_cmds(HOST, &rel, sizeof rel);
    }
    return dead;
}

// Минимальный белый список хостовых сервисов, чьи мёртвые записи допускается заменить
// живыми гостевыми сервисами в HOST servicemanager (без пробуждения прочих демонов хоста).
static int host_dead_replaceable(const char *name) {
    static const char *const ALLOW[] = {
        "permission",
        "permission_checker",
        "permissionmgr",
        "appops",
        "sensor_privacy",
        "scheduling_policy",
        "processinfo",
        NULL
    };
    for (int i = 0; ALLOW[i]; i++) {
        if (strcmp(name, ALLOW[i]) == 0) return 1;
    }
    return 0;
}

// Проверяет, безопасно ли обновить существующую запись `name` в HOST servicemanager
// при перерегистрации гостевого сервиса (fail-closed: при любой ошибке IPC возвращает 0
// и НИКОГДА не перезаписывает живой чужой хостовый демон).
static int host_entry_is_replaceable_for_update(const char *name) {
    pbuf_t p = {0};
    pb_iface(&p, "android.os.IServiceManager");
    pb_str16(&p, name);
    reply_t rep = {0};
    int st = transact(HOST, 0, SM_CHECK, TF_ACCEPT_FDS, &p, &rep);
    pb_free(&p);
    if (st != 0 || !rep.ok) return 0;

    rd_t r = {(void *)(uintptr_t)rep.tr.data.ptr.buffer, rep.tr.data_size, 0, NULL, 0};
    int32_t ex = -1;
    int replaceable = 0;
    int have_handle = 0;
    uint32_t hh = 0;
    if (!rd_i32(&r, &ex) && ex == 0 && r.pos + sizeof(struct flat_binder_object) <= r.len) {
        struct flat_binder_object f;
        memcpy(&f, r.data + r.pos, sizeof f);
        if (f.hdr.type == BINDER_TYPE_BINDER) {
            // Либо null-binder (!f.cookie), либо наш собственный прокси-узел (f.cookie != 0)
            replaceable = 1;
        } else if (f.hdr.type == BINDER_TYPE_HANDLE) {
            have_handle = 1;
            hh = f.handle;
            struct { uint32_t c1; uint32_t h1; uint32_t c2; uint32_t h2; } __attribute__((packed)) acq = {
                BC_INCREFS, hh, BC_ACQUIRE, hh};
            write_cmds(HOST, &acq, sizeof acq);
        }
    }
    free_buffer(HOST, rep.tr.data.ptr.buffer);
    if (have_handle) {
        int dead = binder_is_dead(HOST, hh);
        struct { uint32_t c1; uint32_t h1; uint32_t c2; uint32_t h2; } __attribute__((packed)) rel = {
            BC_RELEASE, hh, BC_DECREFS, hh};
        write_cmds(HOST, &rel, sizeof rel);
        replaceable = (dead && host_dead_replaceable(name)) ? 1 : 0;
    }
    return replaceable;
}

static int sm_add(int ctx, const char *name, node_t *nd, int32_t stab) {
    pbuf_t p = {0};
    pb_iface(&p, "android.os.IServiceManager");
    pb_str16(&p, name);
    pb_binder(&p, nd, stab);
    pb_i32(&p, 1);  // allowIsolated
    pb_i32(&p, 0xf);
    reply_t rep = {0};
    int st = transact(ctx, 0, SM_ADD, TF_ACCEPT_FDS, &p, &rep);
    pb_free(&p);
    if (st || !rep.ok) return st ? st : -1;
    rd_t r = {(void *)(uintptr_t)rep.tr.data.ptr.buffer, rep.tr.data_size, 0, NULL, 0};
    int32_t ex = -1;
    rd_i32(&r, &ex);
    free_buffer(ctx, rep.tr.data.ptr.buffer);
    return ex;
}

// Жёсткий чёрный список сервисов хоста: НИКОГДА не пробрасываются ни в одну сторону!
// Гарантирует физическую невозможность обращения гостя к хостовому /data, vold, installd, artd,
// ключам шифрования, слотам Weaver, NVRAM и сервисам OTA/сброса/recovery.
static const char *DENY[] = {
    "manager",
    /* Хранилище, флаги и установка приложений хоста (гость запускает свои внутри guest_data) */
    "vold",
    "android.system.vold.",
    "installd",
    "artd",
    "artd_pre_reboot",
    "dexopt_chroot_setup",
    "storaged",
    "storaged_pri",
    "aconfigd",
    "aconfigd_mainline",
    "bootstat",
    /* Безопасность, ключи шифрования, блокировка экрана хоста */
    "android.hardware.weaver.",
    "android.hardware.authsecret.",
    "android.hardware.rebootescrow.",
    "android.system.keystore2.",
    "android.security.",
    "android.service.gatekeeper.",
    "keystore",
    "keystore2",
    "credstore",
    "lock_settings",
    /* Сервисы сброса, OTA, прошивки, переключения слотов A/B и recovery */
    "recovery",
    "android.os.RecoverySystemService",
    "uncrypt",
    "update_engine",
    "android.os.UpdateEngineService",
    "android.os.UpdateEngineStableService",
    "gsiservice",
    "dynamic_system",
    "android.os.image.IDynamicSystemService",
    "ota_dexopt",
    "otadexopt",
    "rebootescrow",
    "persistent_data_block",
    "oem_lock",
    "android.hardware.boot.",
    "android.hardware.oemlock.",
    "android.hardware.fastboot.",
    /* Гостевые сервисы, которые контейнер запускает самостоятельно */
    "SurfaceFlinger",
    "SurfaceFlingerAIDL",
    "wifinl80211",
    "idmap",
    "media.codec",
    "media.metrics",
    /* Защитные / служебные сервисы Oplus (realme / OPPO / OnePlus) */
    "oplus_recovery",
    "oplus_sec",
    "oplus_ota",
    "oplus_sau",
    "oplus_dfr",
    "oplus_exservice",
    "hal_cryptoeng_oplus",
    "vendor.oplus.hardware.cryptoeng.",
    "vendor.oplus.hardware.stability.",
    "vendor.oplus.hardware.engineer.",
    "vendor.oplus.hardware.subsys.",
    /* Защитные / OTA / хранилище сервисы Xiaomi / HyperOS / MIUI */
    "vendor.xiaomi.hardware.fbo.",
    "vendor.xiaomi.hardware.otaservice.",
    "vendor.xiaomi.hardware.mtdservice.",
    "vendor.xiaomi.hardware.tidaservice.",
    "miui.ota",
    "miui_recovery",
    /* Защитные / OTA / recovery сервисы vivo / iQOO */
    "vivo_ota",
    "vivo_recovery",
    "vivo_sec",
    "vendor.vivo.hardware.recovery.",
    "vendor.vivo.hardware.ota.",
    /* MediaTek NVRAM и общие сервисы OTA / recovery / сброса */
    "vendor.mediatek.hardware.nvram.",
    "nvram_agent_binder",
    "vendor.google.hardware.boot.",
    "recovery_service",
    "ota_service",
    "factory_reset",
    NULL,
};
static int denied(const char *name) {
    if (g_deny_camera &&
        (!strcmp(name, "media.camera") ||
         !strncmp(name, "android.frameworks.cameraservice.service.",
                  strlen("android.frameworks.cameraservice.service.")))) {
        return 1;
    }
    for (int i = 0; DENY[i]; i++) {
        size_t n = strlen(DENY[i]);
        if (DENY[i][n - 1] == '.' ? !strncmp(name, DENY[i], n) : !strcmp(name, DENY[i])) return 1;
    }
    return 0;
}

static struct { const char *name; const char *iface; } STUBS[] = {
    {"android.hardware.weaver.IWeaver/default", "android.hardware.weaver.IWeaver"},
    {"android.hardware.authsecret.IAuthSecret/default", "android.hardware.authsecret.IAuthSecret"},
    {"android.hardware.boot.IBootControl/default", "android.hardware.boot.IBootControl"},
};

typedef struct { names_t names; uint32_t *handles; } mirror_t;
static mirror_t g_to_guest;  // names we put in the guest registry, with host handles
static mirror_t g_to_host;   // names we put in the host registry, with guest handles
static names_t g_guest_owned; // names the guest took over from us
static names_t g_failed;      // names a registry refused; not retried
static names_t g_lazy;        // on-demand host services (from init .rc files)
static int g_perm_ready = 0;  // битовая маска: 1=permission, 2=permission_checker, 4=permissionmgr

static void mirror_set(mirror_t *m, const char *name, uint32_t h) {
    for (size_t i = 0; i < m->names.n; i++)
        if (!strcmp(m->names.v[i], name)) { m->handles[i] = h; return; }
    names_add(&m->names, name);
    m->handles = realloc(m->handles, m->names.n * sizeof *m->handles);
    m->handles[m->names.n - 1] = h;
}
static int mirror_get(mirror_t *m, const char *name, uint32_t *h) {
    for (size_t i = 0; i < m->names.n; i++)
        if (!strcmp(m->names.v[i], name)) { *h = m->handles[i]; return 1; }
    return 0;
}

static void sync_once(int initial) {
    names_t hn = {0}, gn = {0};
    if (sm_list(HOST, &hn) || sm_list(GUEST, &gn)) {
        LOG("sync: could not list services");
        names_free(&hn);
        names_free(&gn);
        return;
    }
    int added = 0;
    // host -> guest
    for (size_t i = 0; i < hn.n; i++) {
        const char *n = hn.v[i];
        if (denied(n) || names_has(&g_to_host.names, n) || names_has(&g_guest_owned, n) || names_has(&g_failed, n)) continue;
        uint32_t prev;
        int mirrored = mirror_get(&g_to_guest, n, &prev);
        if (!mirrored && names_has(&gn, n)) continue;  // the guest provides its own
        // Не пробрасываем и не закрепляем в g_nodes мёртвые остатки остановленного хостового system_server.
        if (!mirrored && host_service_is_dead(n)) {
            VLOG("host->guest %s: dead host binder, skipped", n);
            continue;
        }
        int kind;
        uint32_t h = 0;
        node_t *own = NULL;
        int32_t stab = 0;
        if (sm_check(HOST, n, &kind, &h, &own, &stab) || kind != 1) {
            VLOG("host->guest %s: host lookup gave kind %d, skipped", n, kind);
            continue;
        }
        // Still mirrored and still present in the guest registry: nothing to do.
        // (If it vanished from the guest registry, add it again.)
        if (mirrored && prev == h && names_has(&gn, n)) continue;
        if (mirrored && prev == h) LOG("host->guest %s: missing from guest registry, re-adding", n);
        if (mirrored) {
            // Host service restarted. Re-point the guest name, unless the
            // guest registered its own under it meanwhile.
            int gk;
            uint32_t gh;
            node_t *gown = NULL;
            int32_t gs;
            if (!sm_check(GUEST, n, &gk, &gh, &gown, &gs) && gk == 1) {
                names_add(&g_guest_owned, n);
                continue;
            }
        }
        node_t *nd = get_node(HOST, h);
        int ex = sm_add(GUEST, n, nd, stab);
        if (ex == 0) {
            mirror_set(&g_to_guest, n, h);
            added++;
            VLOG("host->guest %s (stability 0x%x)", n, stab);
        } else {
            LOG("host->guest %s: addService failed (%d), not retrying", n, ex);
            names_add(&g_failed, n);
        }
    }
    // On-demand host services that are not running right now: give the guest
    // a placeholder that starts the real one on first use.
    for (size_t i = 0; i < g_lazy.n; i++) {
        const char *n = g_lazy.v[i];
        uint32_t tmp;
        if (denied(n) || names_has(&hn, n) || names_has(&gn, n) || mirror_get(&g_to_guest, n, &tmp) ||
            names_has(&g_failed, n) || names_has(&g_guest_owned, n))
            continue;
        node_t *nd = calloc(1, sizeof *nd);
        nd->ctx = HOST;
        nd->lazy = strdup(n);
        pthread_mutex_lock(&g_nodes_lock);
        if (g_nnodes == g_capnodes) {
            g_capnodes = g_capnodes ? g_capnodes * 2 : 256;
            g_nodes = realloc(g_nodes, g_capnodes * sizeof *g_nodes);
        }
        g_nodes[g_nnodes++] = nd;
        pthread_mutex_unlock(&g_nodes_lock);
        int ex = sm_add(GUEST, n, nd, strchr(n, '/') ? STAB_VINTF : 0x0c);
        if (ex == 0) {
            mirror_set(&g_to_guest, n, 0xffffffffu);
            added++;
            VLOG("host->guest %s (on demand)", n);
        } else {
            names_add(&g_failed, n);
            VLOG("host->guest %s (on demand): addService failed (%d)", n, ex);
        }
    }
    // guest -> host (гостевые framework-сервисы, нужные хостовым HAL-демонам
    // вроде audioserver, cameraserver и netd/resolv; всё из DENY[] строго отбрасывается)
    for (size_t i = 0; i < gn.n; i++) {
        const char *n = gn.v[i];
        uint32_t tmp;
        if (denied(n) || mirror_get(&g_to_guest, n, &tmp) || names_has(&g_failed, n)) continue;
        uint32_t prev = 0;
        int mirrored = mirror_get(&g_to_host, n, &prev);
        int replaced_dead = 0;
        if (!mirrored && names_has(&hn, n)) {
            if (!host_dead_replaceable(n)) continue;
            if (!host_service_is_dead(n)) continue;
            replaced_dead = 1;
        }
        int kind;
        uint32_t h = 0;
        node_t *own = NULL;
        int32_t stab = 0;
        if (sm_check(GUEST, n, &kind, &h, &own, &stab) || kind != 1) continue;
        if (mirrored && prev == h && names_has(&hn, n)) continue;
        if (mirrored && names_has(&hn, n) && prev != h) {
            if (!host_entry_is_replaceable_for_update(n)) continue;
        }
        node_t *nd = get_node(GUEST, h);
        int ex = sm_add(HOST, n, nd, stab);
        if (ex == 0) {
            mirror_set(&g_to_host, n, h);
            added++;
            if (!strcmp(n, "permission")) g_perm_ready |= 1;
            else if (!strcmp(n, "permission_checker")) g_perm_ready |= 2;
            else if (!strcmp(n, "permissionmgr")) g_perm_ready |= 4;
            const char *verb = mirrored
                ? (prev == h ? "re-added (missing from host registry)" : "re-registered (new guest handle)")
                : "registered";
            if (!strcmp(n, "permission") || !strcmp(n, "permission_checker") || !strcmp(n, "permissionmgr")) {
                LOG("guest->host %s: %s%s", n, verb, replaced_dead ? " (replaced dead host service)" : "");
            } else {
                VLOG("guest->host %s: %s%s", n, verb, replaced_dead ? " (replaced dead host service)" : "");
            }
        } else {
            LOG("guest->host %s: addService failed (%d), not retrying", n, ex);
            names_add(&g_failed, n);
        }
    }
    if (initial || added)
        LOG("sync: host %zu, guest %zu services; mirrored %zu to guest, %zu to host (+%d)", hn.n, gn.n,
            g_to_guest.names.n, g_to_host.names.n, added);
    names_free(&hn);
    names_free(&gn);
}

// Необратимо понижает привилегии процесса до AID_SYSTEM (1000:1000), сохраняя
// только CAP_CHOWN (нужен adopt_guest_socket() для fchown encap-сокета netd).
// Fail-closed: при любой ошибке понижения UID/GID возвращает -1 и не продолжает работу как root.
static int drop_to_system_uid(void) {
    int cap_chown_ok = 0;
    if (geteuid() == 0) {
        if (prctl(PR_SET_KEEPCAPS, 1L, 0L, 0L, 0L) != 0) {
            LOG("WARNING: prctl(PR_SET_KEEPCAPS, 1) failed: %s", strerror(errno));
        }
        if (setgroups(0, NULL) != 0) {
            LOG("WARNING: setgroups(0, NULL) failed: %s", strerror(errno));
        }
        if (setresgid((gid_t)AID_SYSTEM, (gid_t)AID_SYSTEM, (gid_t)AID_SYSTEM) != 0) {
            LOG("ERROR: setresgid(%d) failed: %s", AID_SYSTEM, strerror(errno));
            return -1;
        }
        if (setresuid((uid_t)AID_SYSTEM, (uid_t)AID_SYSTEM, (uid_t)AID_SYSTEM) != 0) {
            LOG("ERROR: setresuid(%d) failed: %s", AID_SYSTEM, strerror(errno));
            return -1;
        }
        if (getuid() != (uid_t)AID_SYSTEM || geteuid() != (uid_t)AID_SYSTEM) {
            LOG("ERROR: post-drop UID check failed (ruid=%u euid=%u, expected %d)",
                (unsigned)getuid(), (unsigned)geteuid(), AID_SYSTEM);
            return -1;
        }
        struct __user_cap_header_struct hdr = {
            .version = _LINUX_CAPABILITY_VERSION_3,
            .pid = 0,
        };
        struct __user_cap_data_struct data[2];
        memset(data, 0, sizeof(data));
        data[0].permitted = (1u << CAP_CHOWN);
        data[0].effective = (1u << CAP_CHOWN);
        data[0].inheritable = 0;
        if (syscall(SYS_capset, &hdr, data) == 0) {
            cap_chown_ok = 1;
            LOG("retained CAP_CHOWN after dropping privileges to AID_SYSTEM (%d)", AID_SYSTEM);
        } else {
            LOG("WARNING: capset(CAP_CHOWN) failed (non-fatal): %s", strerror(errno));
        }
        if (prctl(PR_SET_KEEPCAPS, 0L, 0L, 0L, 0L) != 0) {
            LOG("WARNING: prctl(PR_SET_KEEPCAPS, 0) failed: %s", strerror(errno));
        }
    } else {
        struct __user_cap_header_struct hdr = {
            .version = _LINUX_CAPABILITY_VERSION_3,
            .pid = 0,
        };
        struct __user_cap_data_struct data[2];
        memset(data, 0, sizeof(data));
        if (syscall(SYS_capget, &hdr, data) == 0 && (data[0].effective & (1u << CAP_CHOWN))) {
            cap_chown_ok = 1;
        }
    }
    g_host_uid = geteuid();
    uid_t ruid = 0, euid = 0, suid = 0;
    gid_t rgid = 0, egid = 0, sgid = 0;
    if (getresuid(&ruid, &euid, &suid) != 0) {
        ruid = getuid();
        euid = g_host_uid;
        suid = euid;
    }
    if (getresgid(&rgid, &egid, &sgid) != 0) {
        rgid = getgid();
        egid = getegid();
        sgid = egid;
    }
    LOG("running as ruid=%u euid=%u suid=%u rgid=%u egid=%u sgid=%u (cap_chown=%s)",
        (unsigned)ruid, (unsigned)euid, (unsigned)suid,
        (unsigned)rgid, (unsigned)egid, (unsigned)sgid,
        cap_chown_ok ? "yes" : "no");
    return 0;
}

static int open_ctx(int ctx, const char *path) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) { LOG("open %s: %s", path, strerror(errno)); return -1; }
    struct binder_version v = {0};
    if (ioctl(fd, BINDER_VERSION, &v) || v.protocol_version != BINDER_CURRENT_PROTOCOL_VERSION) {
        LOG("%s: bad binder version", path);
        close(fd);
        return -1;
    }
    if (mmap(NULL, VM_SIZE, PROT_READ, MAP_PRIVATE | MAP_NORESERVE, fd, 0) == MAP_FAILED) {
        LOG("mmap %s: %s", path, strerror(errno));
        close(fd);
        return -1;
    }
    uint32_t maxt = 31;
    ioctl(fd, BINDER_SET_MAX_THREADS, &maxt);
    g_fd[ctx] = fd;
    LOG("%s context: %s", CTX_NAME[ctx], path);
    return 0;
}

static int wait_for_sm(int ctx, int seconds) {
    for (int i = 0; i < seconds * 10; i++) {
        if (transact(ctx, 0, PING_TRANSACTION, 0, NULL, NULL) == 0) return 0;
        usleep(100000);
    }
    return -1;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <host binder dev> <guest binder dev> <ready file> [-v] [--deny-camera]\n", argv[0]);
        return 2;
    }
    for (int a = 4; a < argc; a++) {
        if (!strcmp(argv[a], "-v")) {
            g_verbose = 1;
        } else if (!strcmp(argv[a], "--deny-camera")) {
            g_deny_camera = 1;
        } else {
            // File with one on-demand host service name per line.
            FILE *lf = fopen(argv[a], "r");
            char line[512];
            while (lf && fgets(line, sizeof line, lf)) {
                line[strcspn(line, "\r\n")] = 0;
                if (line[0]) names_add(&g_lazy, line);
            }
            if (lf) fclose(lf);
            LOG("%zu on-demand host services listed", g_lazy.n);
        }
    }
    const char *deny_cam_env = getenv("GSI_DENY_CAMERA");
    if (deny_cam_env && !strcmp(deny_cam_env, "1")) {
        g_deny_camera = 1;
    }
    if (g_deny_camera) {
        LOG("camera/torch services denied (--deny-camera / GSI_DENY_CAMERA=1)");
    }
    signal(SIGPIPE, SIG_IGN);
    // Игнорируем сигнал debuggerd (SIGRTMIN+3), чтобы статический мост не убивался
    // при сборе стеков watchdog'ом гостевого system_server.
    signal(__SIGRTMIN + 3, SIG_IGN);
    signal(SIGQUIT, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    if (drop_to_system_uid() != 0) return 1;
    if (open_ctx(HOST, argv[1]) || open_ctx(GUEST, argv[2])) return 1;
    if (wait_for_sm(HOST, 5)) { LOG("host servicemanager not reachable"); return 1; }
    LOG("waiting for the guest servicemanager...");
    if (wait_for_sm(GUEST, 60)) { LOG("guest servicemanager did not start"); return 1; }
    for (int c = 0; c < 2; c++) {
        spawn_looper(c, 1);
        spawn_looper(c, 0);
    }
    g_cb_node = make_stub("android.os.IServiceCallback");
    g_cb_node->stub = NULL;
    g_cb_node->callback = 1;
    for (size_t i = 0; i < sizeof STUBS / sizeof *STUBS; i++) {
        int ex = sm_add(GUEST, STUBS[i].name, make_stub(STUBS[i].iface), STAB_VINTF);
        LOG("guest stub %s: %s", STUBS[i].name, ex == 0 ? "registered" : "not declared on this device, skipped");
        names_add(&g_guest_owned, STUBS[i].name);
    }
    sync_once(1);
    FILE *f = fopen(argv[3], "w");
    if (!f) {
        LOG("ERROR: failed to create ready file %s: %s", argv[3], strerror(errno));
        return 1;
    }
    fputs("ready\n", f);
    fclose(f);
    LOG("READY");
    int fast_polls = 0;
    for (;;) {
        if (fast_polls < 150 && (g_perm_ready & 0x7) != 0x7) {
            usleep(200000);
            fast_polls++;
        } else {
            sleep(2);
        }
        sync_once(0);
    }
}
