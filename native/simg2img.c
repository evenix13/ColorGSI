/*
 * Минимальный статический конвертер Android sparse image (0xed26ff3a) -> raw ext4/erofs (aarch64).
 * Не требует Android NDK и сторонних библиотек; работает потоково с малым буфером (256 КБ),
 * поддерживая образы > 4 ГБ (HyperOS 3, OriginOS 5, Pixel 17 и др. GSI).
 */

#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#define SPARSE_HEADER_MAGIC 0xed26ff3au
#define CHUNK_TYPE_RAW       0xCAC1u
#define CHUNK_TYPE_FILL      0xCAC2u
#define CHUNK_TYPE_DONT_CARE 0xCAC3u
#define CHUNK_TYPE_CRC32     0xCAC4u

#define IO_BUF_SIZE (256u * 1024u)

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint16_t major_version;
    uint16_t minor_version;
    uint16_t file_hdr_sz;
    uint16_t chunk_hdr_sz;
    uint32_t blk_sz;
    uint32_t total_blks;
    uint32_t total_chunks;
    uint32_t image_checksum;
} sparse_header_t;

typedef struct __attribute__((packed)) {
    uint16_t chunk_type;
    uint16_t reserved1;
    uint32_t chunk_sz;
    uint32_t total_sz;
} chunk_header_t;

static int read_full(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int write_full(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "Использование: %s <sparse.img> <raw.img>\n", argv[0]);
        return 2;
    }

    int in_fd = open(argv[1], O_RDONLY);
    if (in_fd < 0) {
        fprintf(stderr, "[simg2img] ОШИБКА открытия %s: %s\n", argv[1], strerror(errno));
        return 1;
    }

    sparse_header_t sh;
    if (read_full(in_fd, &sh, sizeof(sh)) < 0) {
        fprintf(stderr, "[simg2img] ОШИБКА чтения заголовка sparse-образа.\n");
        close(in_fd);
        return 1;
    }

    if (sh.magic != SPARSE_HEADER_MAGIC || sh.major_version != 1 || sh.blk_sz == 0) {
        fprintf(stderr, "[simg2img] ОШИБКА: неверный заголовок sparse (magic=0x%08x, ver=%u.%u, blk=%u)\n",
                sh.magic, sh.major_version, sh.minor_version, sh.blk_sz);
        close(in_fd);
        return 1;
    }

    if (sh.file_hdr_sz > sizeof(sh)) {
        if (lseek(in_fd, (off_t)(sh.file_hdr_sz - sizeof(sh)), SEEK_CUR) < 0) {
            fprintf(stderr, "[simg2img] ОШИБКА lseek file_hdr: %s\n", strerror(errno));
            close(in_fd);
            return 1;
        }
    }

    int out_fd = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out_fd < 0) {
        fprintf(stderr, "[simg2img] ОШИБКА создания %s: %s\n", argv[2], strerror(errno));
        close(in_fd);
        return 1;
    }

    uint8_t *buf = (uint8_t *)malloc(IO_BUF_SIZE);
    if (!buf) {
        fprintf(stderr, "[simg2img] ОШИБКА выделения буфера.\n");
        close(in_fd);
        close(out_fd);
        return 1;
    }

    uint64_t total_written_blks = 0;
    for (uint32_t c = 0; c < sh.total_chunks; c++) {
        chunk_header_t ch;
        if (read_full(in_fd, &ch, sizeof(ch)) < 0) {
            fprintf(stderr, "[simg2img] ОШИБКА чтения заголовка чанка %u/%u.\n", c, sh.total_chunks);
            goto fail;
        }
        if (sh.chunk_hdr_sz > sizeof(ch)) {
            if (lseek(in_fd, (off_t)(sh.chunk_hdr_sz - sizeof(ch)), SEEK_CUR) < 0) {
                fprintf(stderr, "[simg2img] ОШИБКА lseek chunk_hdr: %s\n", strerror(errno));
                goto fail;
            }
        }

        uint64_t out_bytes = (uint64_t)ch.chunk_sz * (uint64_t)sh.blk_sz;
        uint32_t data_sz = (ch.total_sz >= sh.chunk_hdr_sz) ? (ch.total_sz - sh.chunk_hdr_sz) : 0;

        if (ch.chunk_type == CHUNK_TYPE_RAW) {
            if ((uint64_t)data_sz != out_bytes) {
                fprintf(stderr, "[simg2img] ОШИБКА: размер RAW-чанка %u не совпадает (%u != %llu).\n",
                        c, data_sz, (unsigned long long)out_bytes);
                goto fail;
            }
            uint64_t rem = out_bytes;
            while (rem > 0) {
                size_t step = (rem > IO_BUF_SIZE) ? IO_BUF_SIZE : (size_t)rem;
                if (read_full(in_fd, buf, step) < 0 || write_full(out_fd, buf, step) < 0) {
                    fprintf(stderr, "[simg2img] ОШИБКА копирования RAW-чанка %u: %s\n", c, strerror(errno));
                    goto fail;
                }
                rem -= step;
            }
            total_written_blks += ch.chunk_sz;
        } else if (ch.chunk_type == CHUNK_TYPE_FILL) {
            uint32_t fill_val = 0;
            if (data_sz != 4 || read_full(in_fd, &fill_val, 4) < 0) {
                fprintf(stderr, "[simg2img] ОШИБКА чтения FILL-чанка %u.\n", c);
                goto fail;
            }
            uint32_t *u32 = (uint32_t *)buf;
            for (size_t i = 0; i < IO_BUF_SIZE / 4u; i++) u32[i] = fill_val;
            uint64_t rem = out_bytes;
            while (rem > 0) {
                size_t step = (rem > IO_BUF_SIZE) ? IO_BUF_SIZE : (size_t)rem;
                if (write_full(out_fd, buf, step) < 0) {
                    fprintf(stderr, "[simg2img] ОШИБКА записи FILL-чанка %u: %s\n", c, strerror(errno));
                    goto fail;
                }
                rem -= step;
            }
            total_written_blks += ch.chunk_sz;
        } else if (ch.chunk_type == CHUNK_TYPE_DONT_CARE) {
            if (data_sz > 0 && lseek(in_fd, (off_t)data_sz, SEEK_CUR) < 0) goto fail;
            if (lseek(out_fd, (off_t)out_bytes, SEEK_CUR) < 0) {
                fprintf(stderr, "[simg2img] ОШИБКА lseek DONT_CARE: %s\n", strerror(errno));
                goto fail;
            }
            total_written_blks += ch.chunk_sz;
        } else if (ch.chunk_type == CHUNK_TYPE_CRC32) {
            if (data_sz > 0 && lseek(in_fd, (off_t)data_sz, SEEK_CUR) < 0) goto fail;
        } else {
            fprintf(stderr, "[simg2img] ОШИБКА: неизвестный тип чанка 0x%04x.\n", ch.chunk_type);
            goto fail;
        }
    }

    /* Гарантируем точный итоговый размер raw-файла даже если последний чанк был DONT_CARE */
    uint64_t final_size = (uint64_t)sh.total_blks * (uint64_t)sh.blk_sz;
    if (ftruncate(out_fd, (off_t)final_size) < 0) {
        fprintf(stderr, "[simg2img] ОШИБКА ftruncate(%llu): %s\n",
                (unsigned long long)final_size, strerror(errno));
        goto fail;
    }

    free(buf);
    close(in_fd);
    close(out_fd);
    fprintf(stdout, "[simg2img] OK: распаковано %llu блоков (%llu МБ).\n",
            (unsigned long long)total_written_blks,
            (unsigned long long)(final_size / (1024ULL * 1024ULL)));
    return 0;

fail:
    free(buf);
    close(in_fd);
    close(out_fd);
    unlink(argv[2]);
    return 1;
}
