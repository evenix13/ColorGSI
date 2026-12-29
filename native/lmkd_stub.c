// Пассивная заглушка /dev/socket/lmkd для изолированного гостевого контейнера GSI.
// Отвечает на синхронные запросы ActivityManagerService (LmkdConnection / ProcessList),
// чтобы старт Android 16/17 не зависал на 15–24 с в ожидании lmkd и не вызывал Watchdog.
//
// ИНВАРИАНТ БЕЗОПАСНОСТИ (без PID namespace):
// Этот демон НИКОГДА не открывает /proc, НИКОГДА не вызывает kill() и НИКОГДА не
// записывает oom_score_adj — он только принимает пакеты и отвечает на LMK_GETKILLCNT
// и LMK_UPDATE_PROPS, полностью исключая воздействие на процессы хоста.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define DEFAULT_SOCK_PATH "/dev/socket/lmkd"
#define MAX_CLIENTS 32
#define MAX_PKT_SIZE 1024

#define LMK_GETKILLCNT 4u
#define LMK_UPDATE_PROPS 7u

static volatile sig_atomic_t g_stop = 0;

static void on_stop_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static void setup_signals(void) {
    struct sigaction ign;
    memset(&ign, 0, sizeof(ign));
    ign.sa_handler = SIG_IGN;
    sigemptyset(&ign.sa_mask);
    sigaction(SIGPIPE, &ign, NULL);
    sigaction(SIGHUP, &ign, NULL);
    sigaction(SIGQUIT, &ign, NULL);
#ifdef SIGRTMIN
    sigaction(SIGRTMIN + 3, &ign, NULL);
#endif

    struct sigaction term;
    memset(&term, 0, sizeof(term));
    term.sa_handler = on_stop_signal;
    sigemptyset(&term.sa_mask);
    sigaction(SIGTERM, &term, NULL);
    sigaction(SIGINT, &term, NULL);
}

static void close_slot(struct pollfd *slot) {
    if (slot->fd >= 0) {
        close(slot->fd);
        slot->fd = -1;
        slot->events = 0;
        slot->revents = 0;
    }
}

static void handle_client_readable(struct pollfd *slot) {
    uint8_t buf[MAX_PKT_SIZE];
    for (;;) {
        ssize_t n = recv(slot->fd, buf, sizeof(buf), MSG_DONTWAIT);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                return;
            }
            close_slot(slot);
            return;
        }
        if (n == 0) {
            close_slot(slot);
            return;
        }
        if (n >= 4) {
            uint32_t raw_cmd = 0;
            memcpy(&raw_cmd, buf, sizeof(raw_cmd));
            uint32_t cmd = ntohl(raw_cmd);
            if (cmd == LMK_GETKILLCNT || cmd == LMK_UPDATE_PROPS) {
                uint32_t reply[2];
                reply[0] = htonl(cmd);
                reply[1] = htonl(0u);
                ssize_t sent;
                do {
                    sent = send(slot->fd, reply, sizeof(reply), MSG_NOSIGNAL);
                } while (sent < 0 && errno == EINTR);
                if (sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                    close_slot(slot);
                    return;
                }
            }
            /* Остальные опкоды (LMK_TARGET, LMK_PROCPRIO, LMK_PROCREMOVE, LMK_PROCPURGE,
             * LMK_SUBSCRIBE, LMK_PROCKILL, LMK_STAT_*, LMK_BOOT_COMPLETED и т.д.)
             * потребляются без ответа согласно протоколу ProcessList.java. */
        }
    }
}

int main(int argc, char **argv) {
    const char *sock_path = DEFAULT_SOCK_PATH;
    if (argc >= 2 && argv[1] != NULL && argv[1][0] != '\0') {
        sock_path = argv[1];
    }

    setup_signals();

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    size_t path_len = strlen(sock_path);
    if (path_len >= sizeof(addr.sun_path)) {
        fprintf(stderr, "[lmkd_stub] socket path too long\n");
        return 2;
    }
    memcpy(addr.sun_path, sock_path, path_len + 1);

    unlink(sock_path);

    int srv = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (srv < 0) {
        fprintf(stderr, "[lmkd_stub] socket() failed: %s\n", strerror(errno));
        return 1;
    }

    if (bind(srv, (const struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[lmkd_stub] bind(%s) failed: %s\n", sock_path, strerror(errno));
        close(srv);
        return 1;
    }

    if (chown(sock_path, 0, 1000) < 0) {
        /* Допустимо в непривилегированной тестовой среде */
    }
    if (chmod(sock_path, 0666) < 0) {
        fprintf(stderr, "[lmkd_stub] chmod(%s) warning: %s\n", sock_path, strerror(errno));
    }

    if (listen(srv, 16) < 0) {
        fprintf(stderr, "[lmkd_stub] listen() failed: %s\n", strerror(errno));
        close(srv);
        unlink(sock_path);
        return 1;
    }

    struct pollfd fds[1 + MAX_CLIENTS];
    fds[0].fd = srv;
    fds[0].events = POLLIN;
    fds[0].revents = 0;
    for (int i = 1; i <= MAX_CLIENTS; i++) {
        fds[i].fd = -1;
        fds[i].events = 0;
        fds[i].revents = 0;
    }

    while (!g_stop) {
        int rc = poll(fds, (nfds_t)(1 + MAX_CLIENTS), 1000);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "[lmkd_stub] poll() failed: %s\n", strerror(errno));
            break;
        }
        if (rc == 0) {
            continue;
        }

        if (fds[0].revents & (POLLERR | POLLNVAL)) {
            break;
        }

        if (fds[0].revents & POLLIN) {
            for (;;) {
                int cfd = accept4(srv, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
                if (cfd < 0) {
                    if (errno == EINTR) {
                        continue;
                    }
                    break;
                }
                int placed = 0;
                for (int i = 1; i <= MAX_CLIENTS; i++) {
                    if (fds[i].fd < 0) {
                        fds[i].fd = cfd;
                        fds[i].events = POLLIN;
                        fds[i].revents = 0;
                        placed = 1;
                        break;
                    }
                }
                if (!placed) {
                    close(cfd);
                }
            }
        }

        for (int i = 1; i <= MAX_CLIENTS; i++) {
            if (fds[i].fd < 0 || fds[i].revents == 0) {
                continue;
            }
            if (fds[i].revents & POLLIN) {
                handle_client_readable(&fds[i]);
            }
            if (fds[i].fd >= 0 && (fds[i].revents & (POLLHUP | POLLERR | POLLNVAL))) {
                close_slot(&fds[i]);
            }
        }
    }

    for (int i = 1; i <= MAX_CLIENTS; i++) {
        close_slot(&fds[i]);
    }
    close(srv);
    unlink(sock_path);
    return 0;
}
