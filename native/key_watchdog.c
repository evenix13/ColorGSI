/*
 * Нативный статический watchdog аппаратных кнопок (aarch64) для realme 15 Pro 5G.
 * Читает сырые события Linux input (/dev/input/event*) через poll() без буферизации.
 * При одновременном удержании Volume Up (115) + Volume Down (114) в течение 3 секунд:
 *  1. Запускает return_to_coloros.sh --from-watchdog (с жёстким таймаутом 10 сек).
 *  2. Выполняет sync() и прямой системный вызов reboot(RB_AUTOBOOT) (с резервом /system/bin/reboot и sysrq).
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/reboot.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_DEVS 32
#define HOLD_SECONDS 3
#define CLEANUP_TIMEOUT_MS 10000
#define APP_TRIGGER_PATH "/data/local/tmp/gsi_stage/guest_data/local/tmp/gsi_return/trigger"
#define APP_TRIGGER_MAGIC "BACK_TO_COLOROS_17"
#define APP_TRIGGER_GRACE_MS 15000LL

static int check_app_return_trigger(void) {
    int fd = open(APP_TRIGGER_PATH, O_RDONLY);
    if (fd < 0) return 0;
    char buf[64];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';
    if (strstr(buf, APP_TRIGGER_MAGIC) != NULL) {
        unlink(APP_TRIGGER_PATH);
        return 1;
    }
    return 0;
}

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static void log_msg(const char *log_path, const char *msg) {
    FILE *f = fopen(log_path, "a");
    if (f) {
        time_t t = time(NULL);
        struct tm tm_now;
        char tbuf[32];
        localtime_r(&t, &tm_now);
        strftime(tbuf, sizeof(tbuf), "%Y-%m-%d %H:%M:%S", &tm_now);
        fprintf(f, "%s %s\n", tbuf, msg);
        fflush(f);
        fclose(f);
    }
}

static void run_return_script_bounded(const char *return_script, const char *log_path) {
    pid_t pid = fork();
    if (pid < 0) {
        log_msg(log_path, "[key_watchdog] ОШИБКА: fork() для return_to_coloros.sh не удался");
        return;
    }
    if (pid == 0) {
        int lfd = open(log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (lfd >= 0) {
            dup2(lfd, 1);
            dup2(lfd, 2);
            if (lfd > 2) close(lfd);
        }
        execl("/system/bin/sh", "sh", return_script, "--from-watchdog", (char *)NULL);
        _exit(127);
    }

    long long start = now_ms();
    int status = 0;
    while (1) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid || r < 0) break;
        if (now_ms() - start >= CLEANUP_TIMEOUT_MS) {
            log_msg(log_path, "[key_watchdog] Таймаут 10 с для return_to_coloros.sh — продолжаем перезагрузку!");
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            break;
        }
        usleep(100000);
    }
}

static void trigger_clean_reboot(const char *log_path) {
    log_msg(log_path, "[key_watchdog] Выполняем sync() и перезагрузку ядра (RB_AUTOBOOT)...");
    sync();
    usleep(200000);

    /* 1. Основной путь: системный вызов ядра reboot(RB_AUTOBOOT) */
    reboot(RB_AUTOBOOT);

    /* 2. Резерв: штатная утилита /system/bin/reboot */
    pid_t p = fork();
    if (p == 0) {
        execl("/system/bin/reboot", "reboot", (char *)NULL);
        _exit(127);
    }
    if (p > 0) {
        sleep(2);
    }

    /* 3. Крайний резерв: sysrq reboot */
    int fd = open("/proc/sysrq-trigger", O_WRONLY);
    if (fd >= 0) {
        ssize_t w = write(fd, "b\n", 2);
        (void)w;
        close(fd);
    }
}

int main(int argc, char *argv[]) {
    const char *return_script = (argc > 1 && argv[1][0])
        ? argv[1]
        : "/data/local/tmp/gsi_stage/scripts/return_to_coloros.sh";
    const char *log_path = "/data/local/tmp/gsi_key_watchdog.log";

    setsid();
    signal(SIGHUP, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
    /* Игнорируем SIGTERM, чтобы init/групповые сигналы случайно не остановили watchdog */
    signal(SIGTERM, SIG_IGN);

    struct pollfd fds[MAX_DEVS];
    int nfds = 0;

    DIR *dir = opendir("/dev/input");
    if (!dir) {
        log_msg(log_path, "[key_watchdog] ОШИБКА: не удалось открыть /dev/input");
        return 1;
    }

    struct dirent *de;
    while ((de = readdir(dir)) != NULL && nfds < MAX_DEVS) {
        if (strncmp(de->d_name, "event", 5) != 0) continue;
        char path[300];
        snprintf(path, sizeof(path), "/dev/input/%s", de->d_name);
        int fd = open(path, O_RDONLY | O_NONBLOCK);
        if (fd >= 0) {
            fds[nfds].fd = fd;
            fds[nfds].events = POLLIN;
            fds[nfds].revents = 0;
            nfds++;
        }
    }
    closedir(dir);

    char start_buf[256];
    snprintf(start_buf, sizeof(start_buf),
             "[key_watchdog] Запущен (PID=%d, устройств=%d), цель=%s",
             (int)getpid(), nfds, return_script);
    log_msg(log_path, start_buf);

    if (nfds == 0) {
        return 1;
    }

    /* Очищаем возможный устаревший триггер приложения при старте */
    unlink(APP_TRIGGER_PATH);
    long long boot_ms = now_ms();

    int vol_up = 0;
    int vol_down = 0;
    long long hold_start = 0;

    while (1) {
        /* Проверка сигнала возврата из гостевого приложения Back to ColorOS (после 15 с прогрева) */
        if ((now_ms() - boot_ms >= APP_TRIGGER_GRACE_MS) && check_app_return_trigger()) {
            log_msg(log_path, "[key_watchdog] Получен сигнал из приложения Back to ColorOS 17 -> запуск return_to_coloros.sh --from-watchdog!");
            run_return_script_bounded(return_script, log_path);
            usleep(300000);
            trigger_clean_reboot(log_path);
            break;
        }

        int timeout_ms = (vol_up && vol_down) ? 200 : 1000;
        int ret = poll(fds, (nfds_t)nfds, timeout_ms);
        if (ret < 0) {
            if (errno == EINTR) continue;
            break;
        }

        if (ret > 0) {
            for (int i = 0; i < nfds; i++) {
                if (!(fds[i].revents & POLLIN)) continue;
                struct input_event ev;
                while (read(fds[i].fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                    if (ev.type != EV_KEY) continue;
                    if (ev.code == KEY_VOLUMEUP) {
                        vol_up = (ev.value != 0) ? 1 : 0;
                    } else if (ev.code == KEY_VOLUMEDOWN) {
                        vol_down = (ev.value != 0) ? 1 : 0;
                    }
                }
            }
        }

        if (vol_up && vol_down) {
            if (hold_start == 0) {
                hold_start = now_ms();
                log_msg(log_path, "[key_watchdog] Обнаружено нажатие VolUp+VolDown, отсчёт 3 сек...");
            } else if (now_ms() - hold_start >= HOLD_SECONDS * 1000LL) {
                log_msg(log_path, "[key_watchdog] Удержание 3 сек подтверждено -> запуск return_to_coloros.sh --from-watchdog!");
                run_return_script_bounded(return_script, log_path);

                /* Ждём отпускания кнопок громкости (до 6 сек), чтобы зажатая VolDown не завела realme в Recovery */
                log_msg(log_path, "[key_watchdog] Ожидание отпускания кнопок громкости перед перезагрузкой...");
                long long wait_rel = now_ms();
                while ((vol_up || vol_down) && (now_ms() - wait_rel < 6000LL)) {
                    int pr = poll(fds, (nfds_t)nfds, 200);
                    if (pr > 0) {
                        for (int i = 0; i < nfds; i++) {
                            if (!(fds[i].revents & POLLIN)) continue;
                            struct input_event ev;
                            while (read(fds[i].fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
                                if (ev.type != EV_KEY) continue;
                                if (ev.code == KEY_VOLUMEUP) vol_up = (ev.value != 0) ? 1 : 0;
                                else if (ev.code == KEY_VOLUMEDOWN) vol_down = (ev.value != 0) ? 1 : 0;
                            }
                        }
                    }
                }
                usleep(400000);
                trigger_clean_reboot(log_path);
                break;
            }
        } else {
            hold_start = 0;
        }
    }

    for (int i = 0; i < nfds; i++) close(fds[i].fd);
    return 0;
}
