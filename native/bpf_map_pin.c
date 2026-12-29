// Вспомогательная статическая утилита создания и закрепления (pin) BPF-карты
// в bpffs для гостевого контейнера GSI.
// Использование: bpf_map_pin <pin_path> <key_size> <value_size> <max_entries> [map_type]
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <linux/bpf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static long sys_bpf(enum bpf_cmd cmd, union bpf_attr *attr, unsigned int size) {
    return syscall(__NR_bpf, cmd, attr, size);
}

static int parse_u32(const char *s, uint32_t *out) {
    if (s == NULL || s[0] == '\0' || s[0] == '-' || isspace((unsigned char)s[0])) {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    unsigned long val = strtoul(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || val > UINT32_MAX) {
        return -1;
    }
    *out = (uint32_t)val;
    return 0;
}

static void extract_map_name(const char *pin_path, char *dst, size_t dst_size) {
    const char *slash = strrchr(pin_path, '/');
    const char *base = (slash != NULL) ? (slash + 1) : pin_path;
    size_t j = 0;

    if (dst_size == 0) {
        return;
    }
    for (size_t i = 0; base[i] != '\0' && j + 1 < dst_size; i++) {
        unsigned char c = (unsigned char)base[i];
        if (isalnum(c) || c == '_') {
            dst[j++] = (char)c;
        }
    }
    dst[j] = '\0';
}

int main(int argc, char **argv) {
    if (argc < 5 || argc > 6) {
        fprintf(stderr,
                "Использование: %s <pin_path> <key_size> <value_size> <max_entries> [map_type]\n",
                (argc > 0 && argv[0] != NULL) ? argv[0] : "bpf_map_pin");
        return 2;
    }

    const char *pin_path = argv[1];
    if (pin_path[0] == '\0') {
        fprintf(stderr, "[bpf_map_pin] пустой путь pin_path\n");
        return 2;
    }

    uint32_t key_size = 0;
    uint32_t value_size = 0;
    uint32_t max_entries = 0;
    uint32_t map_type = (uint32_t)BPF_MAP_TYPE_HASH;

    if (parse_u32(argv[2], &key_size) != 0 || key_size == 0) {
        fprintf(stderr, "[bpf_map_pin] некорректный key_size: %s\n", argv[2]);
        return 2;
    }
    if (parse_u32(argv[3], &value_size) != 0) {
        fprintf(stderr, "[bpf_map_pin] некорректный value_size: %s\n", argv[3]);
        return 2;
    }
    if (parse_u32(argv[4], &max_entries) != 0 || max_entries == 0) {
        fprintf(stderr, "[bpf_map_pin] некорректный max_entries: %s\n", argv[4]);
        return 2;
    }
    if (argc == 6 && parse_u32(argv[5], &map_type) != 0) {
        fprintf(stderr, "[bpf_map_pin] некорректный map_type: %s\n", argv[5]);
        return 2;
    }

    if (access(pin_path, F_OK) == 0) {
        fprintf(stderr, "[bpf_map_pin] уже существует: %s\n", pin_path);
        return 0;
    }

    union bpf_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.map_type = map_type;
    attr.key_size = key_size;
    attr.value_size = value_size;
    attr.max_entries = max_entries;
    extract_map_name(pin_path, attr.map_name, sizeof(attr.map_name));

    long map_fd_long = sys_bpf(BPF_MAP_CREATE, &attr, (unsigned int)sizeof(attr));
    if (map_fd_long < 0) {
        fprintf(stderr, "[bpf_map_pin] BPF_MAP_CREATE (%s) failed: %s\n",
                pin_path, strerror(errno));
        return 1;
    }
    int map_fd = (int)map_fd_long;

    memset(&attr, 0, sizeof(attr));
    attr.pathname = (uint64_t)(uintptr_t)pin_path;
    attr.bpf_fd = (uint32_t)map_fd;

    if (sys_bpf(BPF_OBJ_PIN, &attr, (unsigned int)sizeof(attr)) < 0) {
        int saved_errno = errno;
        close(map_fd);
        fprintf(stderr, "[bpf_map_pin] BPF_OBJ_PIN (%s) failed: %s\n",
                pin_path, strerror(saved_errno));
        return 1;
    }

    /* Best-effort: разрешаем гостевому system_server (UID 1000) доступ к карте */
    if (chown(pin_path, 0, 1000) < 0) {
        /* Допустимо в непривилегированной тестовой среде */
    }
    if (chmod(pin_path, 0666) < 0) {
        fprintf(stderr, "[bpf_map_pin] chmod(%s) warning: %s\n",
                pin_path, strerror(errno));
    }

    close(map_fd);
    return 0;
}
