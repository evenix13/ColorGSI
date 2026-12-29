/*
 * Нативный статический загрузчик гостевого zygote + system_server для ARM64 GSI
 * (realme 15 Pro 5G / ColorOS 17 userspace-контейнер).
 *
 * Компилируется системным gcc со статической линковкой (-static) под aarch64
 * без использования Android NDK.
 *
 * КРИТИЧНО: ZygoteInit.main() вызывает Os.setpgid(0, 0). В Linux лидер сессии
 * (после setsid()) получает EPERM при setpgid(0, 0), поэтому zygote_exec создаёт
 * сокеты в родителе и делает fork(), а execv(app_process64) выполняет в потомке
 * (который гарантированно НЕ является лидером сессии).
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define ZYGOTE_SOCKET_PATH "/dev/socket/zygote"
#define USAP_SOCKET_PATH   "/dev/socket/usap_pool_primary"
#define APP_PROCESS_BIN    "/system/bin/app_process64"

static volatile pid_t g_child_pid = 0;
static volatile sig_atomic_t g_stop = 0;

static void handle_stop_signal(int sig) {
    (void)sig;
    g_stop = 1;
    pid_t p = g_child_pid;
    if (p > 0) {
        kill(p, SIGTERM);
    }
}

static int create_unix_socket(const char *path) {
    int fd;
    struct sockaddr_un addr;

    mkdir("/dev/socket", 0755);
    unlink(path);

    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: socket(%s) -> %s\n", path, strerror(errno));
        return -1;
    }

    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: слишком длинный путь сокета: %s\n", path);
        close(fd);
        return -1;
    }
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: bind(%s) -> %s\n", path, strerror(errno));
        close(fd);
        return -1;
    }

    /* Права 0666 + группа system (1000), чтобы system_server без проблем подключился */
    if (chown(path, 0, 1000) < 0) {
        fprintf(stderr, "[zygote_exec] ПРЕДУПРЕЖДЕНИЕ: chown(%s) -> %s\n", path, strerror(errno));
    }
    if (chmod(path, 0666) < 0) {
        fprintf(stderr, "[zygote_exec] ПРЕДУПРЕЖДЕНИЕ: chmod(%s) -> %s\n", path, strerror(errno));
    }

    if (listen(fd, 16) < 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: listen(%s) -> %s\n", path, strerror(errno));
        close(fd);
        return -1;
    }

    return fd;
}

static int move_fd_to_target(int fd, int target_fd) {
    if (fd != target_fd) {
        if (dup2(fd, target_fd) < 0) {
            fprintf(stderr, "[zygote_exec] ОШИБКА: dup2(%d -> %d) -> %s\n",
                    fd, target_fd, strerror(errno));
            return -1;
        }
        close(fd);
    }
    /* Убираем FD_CLOEXEC, чтобы сокет наследовался процессом app_process64 */
    int flags = fcntl(target_fd, F_GETFD);
    if (flags >= 0) {
        fcntl(target_fd, F_SETFD, flags & ~FD_CLOEXEC);
    }
    return target_fd;
}

static void set_default_env(const char *key, const char *val) {
    const char *cur = getenv(key);
    if (cur == NULL || cur[0] == '\0') {
        setenv(key, val, 1);
    }
}

int main(int argc, char *argv[]) {
    int raw_zygote_fd;
    int raw_usap_fd;
    int tmp_z;
    int tmp_u;

    (void)argc;
    (void)argv;

    fprintf(stdout, "[zygote_exec] Инициализация гостевого zygote64 (aarch64, -Xforcejitzygote)...\n");
    fflush(stdout);

    if (geteuid() != 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: требуется uid=0, текущий euid=%u\n", (unsigned)geteuid());
        return 1;
    }

    if (access(APP_PROCESS_BIN, X_OK) != 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: %s недоступен (%s)\n", APP_PROCESS_BIN, strerror(errno));
        return 1;
    }

    /* Родитель остаётся лидером сессии, чтобы потомок после fork() мог выполнить setpgid(0, 0) */
    setsid();
    signal(SIGPIPE, SIG_IGN);
    {
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = handle_stop_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);
    }
    umask(0);

    raw_zygote_fd = create_unix_socket(ZYGOTE_SOCKET_PATH);
    if (raw_zygote_fd < 0) {
        return 1;
    }

    raw_usap_fd = create_unix_socket(USAP_SOCKET_PATH);
    if (raw_usap_fd < 0) {
        close(raw_zygote_fd);
        return 1;
    }

    /* Безопасно переносим оба дескриптора на фиксированные FD 3 и FD 4 без коллизий */
    tmp_z = fcntl(raw_zygote_fd, F_DUPFD, 10);
    tmp_u = fcntl(raw_usap_fd, F_DUPFD, 11);
    if (tmp_z < 0 || tmp_u < 0) {
        fprintf(stderr, "[zygote_exec] ОШИБКА: F_DUPFD -> %s\n", strerror(errno));
        close(raw_zygote_fd);
        close(raw_usap_fd);
        return 1;
    }
    close(raw_zygote_fd);
    close(raw_usap_fd);

    if (move_fd_to_target(tmp_z, 3) < 0 || move_fd_to_target(tmp_u, 4) < 0) {
        return 1;
    }

    setenv("ANDROID_SOCKET_zygote", "3", 1);
    setenv("ANDROID_SOCKET_usap_pool_primary", "4", 1);

    /* Базовые переменные окружения Android GSI */
    set_default_env("ANDROID_ROOT", "/system");
    set_default_env("ANDROID_DATA", "/data");
    set_default_env("ANDROID_STORAGE", "/storage");
    set_default_env("ANDROID_ART_ROOT", "/apex/com.android.art");
    set_default_env("ANDROID_I18N_ROOT", "/apex/com.android.i18n");
    set_default_env("ANDROID_TZDATA_ROOT", "/apex/com.android.tzdata");
    set_default_env("ANDROID_ASSETS", "/system/app");
    set_default_env("EXTERNAL_STORAGE", "/sdcard");
    set_default_env("ASEC_MOUNTPOINT", "/mnt/asec");
    set_default_env("PATH", "/product/bin:/apex/com.android.runtime/bin:/apex/com.android.art/bin:/system_ext/bin:/system/bin:/system/xbin:/odm/bin:/vendor/bin");

    /* -Xforcejitzygote обязателен для гостевого ART без предкомпилированного boot image */
    char *zygote_argv[] = {
        "zygote64",
        "-Xzygote",
        "-Xforcejitzygote",
        "/system/bin",
        "--zygote",
        "--start-system-server",
        "--socket-name=zygote",
        NULL
    };

    /* Допускаем до 2 автоперезапусков при разовом сбое первого старта OEM GSI;
     * при SIGKILL/SIGTERM/SIGINT (от return_to_coloros.sh) завершаемся немедленно. */
    int last_rc = 0;
    for (int attempt = 1; attempt <= 3; attempt++) {
        if (g_stop) {
            if (attempt == 1) {
                close(3);
                close(4);
            }
            break;
        }
        if (attempt > 1) {
            fprintf(stdout, "[zygote_exec] Автоперезапуск гостевого zygote64 (попытка %d/3) через 2 сек...\n", attempt);
            fflush(stdout);
            sleep(2);
            if (g_stop) break;
            int rz = create_unix_socket(ZYGOTE_SOCKET_PATH);
            int ru = create_unix_socket(USAP_SOCKET_PATH);
            if (rz < 0 || ru < 0) {
                if (rz >= 0) close(rz);
                if (ru >= 0) close(ru);
                return 1;
            }
            int tz = fcntl(rz, F_DUPFD, 10);
            int tu = fcntl(ru, F_DUPFD, 11);
            close(rz);
            close(ru);
            if (tz < 0 || tu < 0 || move_fd_to_target(tz, 3) < 0 || move_fd_to_target(tu, 4) < 0) {
                return 1;
            }
        }

        sigset_t mask, oldmask;
        sigemptyset(&mask);
        sigaddset(&mask, SIGTERM);
        sigaddset(&mask, SIGINT);
        sigprocmask(SIG_BLOCK, &mask, &oldmask);
        if (g_stop) {
            sigprocmask(SIG_SETMASK, &oldmask, NULL);
            close(3);
            close(4);
            break;
        }

        pid_t child = fork();
        if (child < 0) {
            sigprocmask(SIG_SETMASK, &oldmask, NULL);
            fprintf(stderr, "[zygote_exec] ФАТАЛЬНО: fork() завершился ошибкой: %s\n", strerror(errno));
            close(3);
            close(4);
            return 1;
        }

        if (child == 0) {
            signal(SIGTERM, SIG_DFL);
            signal(SIGINT, SIG_DFL);
            sigprocmask(SIG_SETMASK, &oldmask, NULL);
            /* Потомок НЕ является лидером сессии — ZygoteInit Os.setpgid(0, 0) пройдёт без EPERM */
            fprintf(stdout,
                    "[zygote_exec] child PID=%d (attempt %d/3): execv(%s, zygote64 -Xzygote -Xforcejitzygote --zygote --start-system-server), "
                    "ANDROID_SOCKET_zygote=3, ANDROID_SOCKET_usap_pool_primary=4 (FD 0..2 -> /dev/null, закрытие всех FD >= 5)\n",
                    (int)getpid(), attempt, APP_PROCESS_BIN);
            fflush(stdout);
            fflush(stderr);

            /* КРИТИЧНО: Zygote FileDescriptorTable::Create() запрещает любые открытые файлы вроде gsi_inner.log!
             * Переводим stdin/stdout/stderr (FD 0,1,2) на /dev/null и закрываем все лишние дескрипторы >= 5. */
            int devnull = open("/dev/null", O_RDWR);
            if (devnull >= 0) {
                dup2(devnull, 0);
                dup2(devnull, 1);
                dup2(devnull, 2);
                if (devnull > 4) {
                    close(devnull);
                }
            }

            /* Закрываем все унаследованные от оболочки FD >= 5 (включая скрытые FD mksh вроде FD 68) */
            DIR *fddir = opendir("/proc/self/fd");
            if (fddir != NULL) {
                int dir_fd = dirfd(fddir);
                struct dirent *de;
                while ((de = readdir(fddir)) != NULL) {
                    if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
                    int fd = atoi(de->d_name);
                    if (fd >= 5 && fd != dir_fd) {
                        close(fd);
                    }
                }
                closedir(fddir);
            } else {
                long max_fd = sysconf(_SC_OPEN_MAX);
                if (max_fd < 0 || max_fd > 4096) max_fd = 1024;
                for (int fd = 5; fd < (int)max_fd; fd++) {
                    close(fd);
                }
            }

            execv(APP_PROCESS_BIN, zygote_argv);
            _exit(127);
        }

        /* Родитель фиксирует PID до снятия маски сигналов, исключая гонку fork()/SIGTERM */
        g_child_pid = child;
        sigprocmask(SIG_SETMASK, &oldmask, NULL);
        if (g_stop) {
            kill(child, SIGTERM);
        }
        close(3);
        close(4);

        FILE *pf = fopen("/data/local/tmp/gsi_zygote.pid", "w");
        if (pf) {
            fprintf(pf, "%d\n", (int)child);
            fclose(pf);
        }

        int status = 0;
        pid_t wret;
        do {
            wret = waitpid(child, &status, 0);
        } while (wret < 0 && errno == EINTR);
        g_child_pid = 0;
        if (wret < 0) {
            break;
        }

        if (WIFEXITED(status)) {
            last_rc = WEXITSTATUS(status);
            fprintf(stdout, "[zygote_exec] Гостевой zygote64 (PID=%d) завершился с кодом %d\n",
                    (int)child, last_rc);
            fflush(stdout);
            if (g_stop || last_rc == 127) break;
        } else if (WIFSIGNALED(status)) {
            int sig = WTERMSIG(status);
            last_rc = 128 + sig;
            fprintf(stdout, "[zygote_exec] Гостевой zygote64 (PID=%d) завершён сигналом %d\n",
                    (int)child, sig);
            fflush(stdout);
            if (g_stop || sig == SIGKILL || sig == SIGTERM || sig == SIGINT) break;
        } else {
            break;
        }
    }
    return last_rc;
}
