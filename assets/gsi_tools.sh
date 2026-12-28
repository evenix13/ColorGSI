#!/system/bin/sh
# Утилиты обслуживания контейнера GSI для realme 15 Pro 5G (ColorOS 17):
# - storage_info: подсчёт занятого места в /data/local/tmp/gsi_stage и список образов
# - export_logs [ui_log_path]: экспорт всех логов хоста, UI и гостя в /sdcard/Download/gsi_logs_<ts>.tar.gz
# - wipe_guest: безопасная очистка только гостевого /data (guest_data) и флага prepared
# - clean_temp: безопасная очистка временных файлов распаковки внутри gsi_stage
# СТРОГОЕ ПРАВИЛО: никаких операций удаления за пределами /data/local/tmp/gsi_stage/!

set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
if [ -r "$SCRIPT_DIR/preflight_guard.sh" ]; then
    . "$SCRIPT_DIR/preflight_guard.sh"
else
    STAGE_DIR="/data/local/tmp/gsi_stage"
    ROOTFS_DIR="$STAGE_DIR/rootfs"
    GUEST_DATA_DIR="$STAGE_DIR/guest_data"
    FLAGS_DIR="$STAGE_DIR/flags"
    find_busybox() {
        for candidate in \
            /data/adb/ksu/bin/busybox \
            /data/adb/magisk/busybox \
            /data/adb/ap/bin/busybox \
            /system/bin/busybox \
            /system/xbin/busybox \
            "$(command -v busybox 2>/dev/null || true)"; do
            if [ -n "$candidate" ] && [ -x "$candidate" ]; then
                echo "$candidate"
                return 0
            fi
        done
        return 1
    }
fi

# Жёсткая фиксация корня контейнера для защиты файловой системы хоста
STAGE_DIR="/data/local/tmp/gsi_stage"
ROOTFS_DIR="$STAGE_DIR/rootfs"
MNT_PIVOT_DIR="$STAGE_DIR/mnt_pivot"
GUEST_DATA_DIR="$STAGE_DIR/guest_data"
FLAGS_DIR="$STAGE_DIR/flags"
IMAGES_DIR="$STAGE_DIR/images"
APEX_DIR="$STAGE_DIR/apex_payloads"
UNPACK_TMP_DIR="$STAGE_DIR/unpack_tmp"
LOG_EXPORT_TMP="$STAGE_DIR/log_export_tmp"
RAW_IMG_TMP="$STAGE_DIR/system_raw.img"

BB="$(find_busybox 2>/dev/null || true)"

# Безопасный подсчёт размера файла или каталога в килобайтах без пересечения точек монтирования (-x)
path_kb() {
    target="$1"
    if [ ! -e "$target" ]; then
        echo 0
        return 0
    fi
    out=""
    if [ -n "$BB" ]; then
        out="$("$BB" du -xsk "$target" 2>/dev/null || true)"
    fi
    if [ -z "$out" ]; then
        out="$(du -xsk "$target" 2>/dev/null || true)"
    fi
    kb=0
    if [ -n "$out" ]; then
        set -- $out
        kb="${1:-0}"
    fi
    case "$kb" in
        ''|*[!0-9]*) kb=0 ;;
    esac
    echo "$kb"
}

# Получение размера файла в байтах через O(1) stat (без чтения многогигабайтных файлов)
file_size_bytes() {
    target="$1"
    if [ ! -f "$target" ]; then
        echo 0
        return 0
    fi
    sz=""
    if [ -n "$BB" ]; then
        sz="$("$BB" stat -c %s "$target" 2>/dev/null | tr -d '\r\n' || true)"
    fi
    case "$sz" in
        ''|*[!0-9]*)
            sz="$(stat -c %s "$target" 2>/dev/null | tr -d '\r\n' || true)"
            ;;
    esac
    case "$sz" in
        ''|*[!0-9]*)
            ls_line="$(ls -ln "$target" 2>/dev/null || true)"
            if [ -n "$ls_line" ]; then
                set -- $ls_line
                sz="${5:-0}"
            else
                sz=0
            fi
            ;;
    esac
    case "$sz" in
        ''|*[!0-9]*) sz=0 ;;
    esac
    echo "$sz"
}

# Проверка наличия точной или дочерней точки монтирования под заданным путём (fail-closed)
has_mount_under() {
    dir="$1"
    if [ ! -r /proc/mounts ]; then
        return 0
    fi
    if [ -n "$BB" ] && "$BB" awk 'BEGIN { exit 0 }' 2>/dev/null; then
        "$BB" awk -v d="$dir" 'BEGIN { f = 0 } ($2 == d || index($2, d "/") == 1) { f = 1; exit 0 } END { exit (f ? 0 : 1) }' /proc/mounts 2>/dev/null
        return $?
    fi
    if command -v awk >/dev/null 2>&1; then
        awk -v d="$dir" 'BEGIN { f = 0 } ($2 == d || index($2, d "/") == 1) { f = 1; exit 0 } END { exit (f ? 0 : 1) }' /proc/mounts 2>/dev/null
        return $?
    fi
    grep -qE "[[:space:]]${dir}(/|[[:space:]])" /proc/mounts 2>/dev/null
}

# Проверка, смонтирован ли rootfs контейнера
is_rootfs_mounted() {
    if [ ! -r /proc/mounts ]; then
        return 1
    fi
    if [ -n "$BB" ] && "$BB" awk 'BEGIN { exit 0 }' 2>/dev/null; then
        "$BB" awk -v d="$ROOTFS_DIR" 'BEGIN { f = 0 } ($2 == d) { f = 1; exit 0 } END { exit (f ? 0 : 1) }' /proc/mounts 2>/dev/null
        return $?
    fi
    if command -v awk >/dev/null 2>&1; then
        awk -v d="$ROOTFS_DIR" 'BEGIN { f = 0 } ($2 == d) { f = 1; exit 0 } END { exit (f ? 0 : 1) }' /proc/mounts 2>/dev/null
        return $?
    fi
    grep -q " $ROOTFS_DIR " /proc/mounts 2>/dev/null
}

# Проверка, активен ли запущенный контейнер GSI (флаг, бинарники и /proc)
is_container_running() {
    if [ -f "$FLAGS_DIR/running" ]; then
        return 0
    fi
    if pidof binder_bridge >/dev/null 2>&1 || pidof zygote_exec >/dev/null 2>&1; then
        return 0
    fi
    if [ -n "$BB" ]; then
        if "$BB" pidof binder_bridge >/dev/null 2>&1 || "$BB" pidof zygote_exec >/dev/null 2>&1; then
            return 0
        fi
    fi
    if ls -l /proc/[0-9]*/root /proc/[0-9]*/exe 2>/dev/null | grep -q "$STAGE_DIR"; then
        return 0
    fi
    return 1
}

# Подкоманда: сводка хранилища и состояния подготовки контейнера
cmd_storage_info() {
    images_kb="$(path_kb "$IMAGES_DIR")"
    guest_kb="$(path_kb "$GUEST_DATA_DIR")"
    apex_kb="$(path_kb "$APEX_DIR")"
    unpack_kb="$(path_kb "$UNPACK_TMP_DIR")"
    export_kb="$(path_kb "$LOG_EXPORT_TMP")"
    raw_kb="$(path_kb "$RAW_IMG_TMP")"
    temp_kb="$((unpack_kb + export_kb + raw_kb))"

    # Суммируем без повторного сканирования крупных каталогов и без захода в точки монтирования
    total_kb="$((images_kb + guest_kb + apex_kb + temp_kb))"
    if [ -d "$STAGE_DIR" ]; then
        for entry in "$STAGE_DIR"/*; do
            if [ ! -e "$entry" ]; then
                continue
            fi
            case "$entry" in
                "$ROOTFS_DIR"|"$MNT_PIVOT_DIR"|"$IMAGES_DIR"|"$GUEST_DATA_DIR"|"$APEX_DIR"|"$UNPACK_TMP_DIR"|"$LOG_EXPORT_TMP"|"$RAW_IMG_TMP")
                    continue
                    ;;
            esac
            if [ -r /proc/mounts ] && has_mount_under "$entry"; then
                continue
            fi
            ekb="$(path_kb "$entry")"
            total_kb="$((total_kb + ekb))"
        done
    fi

    images_mb="$((images_kb / 1024))"
    guest_mb="$((guest_kb / 1024))"
    apex_mb="$((apex_kb / 1024))"
    temp_mb="$((temp_kb / 1024))"
    total_mb="$((total_kb / 1024))"

    prepared=0
    if [ -f "$FLAGS_DIR/prepared" ] && [ -e "$ROOTFS_DIR/system/bin/app_process64" ]; then
        prepared=1
    fi

    prepared_path=""
    if [ -r "$FLAGS_DIR/gsi_image_path" ]; then
        cand_path="$(head -n 1 "$FLAGS_DIR/gsi_image_path" 2>/dev/null | tr -d '\r\n' || true)"
        if [ -n "$cand_path" ] && [ -f "$cand_path" ]; then
            prepared_path="$cand_path"
        fi
    fi

    rootfs_mounted=0
    if is_rootfs_mounted; then
        rootfs_mounted=1
    fi

    # Подсчёт и сбор списка локальных .img образов (от новых к старым)
    images_count=0
    img_list=""
    if [ -d "$IMAGES_DIR" ]; then
        for probe in "$IMAGES_DIR"/*.img; do
            if [ ! -f "$probe" ]; then
                continue
            fi
            images_count="$((images_count + 1))"
        done
        if [ "$images_count" -gt 0 ]; then
            img_list="$(ls -1td "$IMAGES_DIR"/*.img 2>/dev/null || true)"
        fi
    fi

    echo "IMAGES_COUNT=$images_count"
    echo "IMAGES_MB=$images_mb"
    echo "GUEST_DATA_MB=$guest_mb"
    echo "APEX_MB=$apex_mb"
    echo "TEMP_MB=$temp_mb"
    echo "TOTAL_STAGE_MB=$total_mb"
    echo "PREPARED=$prepared"
    echo "PREPARED_PATH=$prepared_path"
    echo "ROOTFS_MOUNTED=$rootfs_mounted"

    if [ -n "$img_list" ]; then
        printf '%s\n' "$img_list" | while IFS= read -r img_path; do
            if [ ! -f "$img_path" ]; then
                continue
            fi
            sz="$(file_size_bytes "$img_path")"
            echo "IMG_ENTRY=${img_path}|${sz}"
        done
    fi
}

# Форматирование размера в человекочитаемый вид
format_bytes_human() {
    b="$1"
    case "$b" in ''|*[!0-9]*) b=0 ;; esac
    if [ "$b" -ge 1048576 ]; then
        mb="$((b / 1048576))"
        tenth="$(((b % 1048576) * 10 / 1048576))"
        echo "${mb}.${tenth} МБ"
    elif [ "$b" -ge 1024 ]; then
        echo "$((b / 1024)) КБ"
    else
        echo "${b} Б"
    fi
}

# Подкоманда: сбор и экспорт диагностических логов в /sdcard/Download
cmd_export_logs() {
    ui_log_path="${1:-}"
    ts="$(date '+%Y%m%d_%H%M%S' 2>/dev/null || echo '00000000_000000')"
    export_file="/sdcard/Download/gsi_logs_${ts}.tar.gz"

    mkdir -p "$STAGE_DIR"
    rm -rf "$LOG_EXPORT_TMP"
    mkdir -p "$LOG_EXPORT_TMP/guest_logs"

    echo "[tools] Сбор логов хоста, UI и контейнера GSI..."
    copied=0
    for lf in \
        /data/local/tmp/gsi_switcher.log \
        /data/local/tmp/realme_diag.log \
        /data/local/tmp/gsi_boot_logcat.log \
        /data/local/tmp/gsi_ui_activator.log \
        /data/local/tmp/gsi_home_diag.log \
        /data/local/tmp/gsi_key_watchdog.log \
        /data/local/tmp/gsi_inner.log; do
        if [ -f "$lf" ]; then
            cp -f "$lf" "$LOG_EXPORT_TMP/" 2>/dev/null || true
            copied="$((copied + 1))"
        fi
    done

    # Копирование лога UI-консоли приложения (если передан и читаем)
    if [ -n "$ui_log_path" ] && [ -f "$ui_log_path" ] && [ -r "$ui_log_path" ]; then
        cp -f "$ui_log_path" "$LOG_EXPORT_TMP/ui_console.log" 2>/dev/null || true
        copied="$((copied + 1))"
    fi

    # Копирование гостевых логов из изолированного guest_data
    if [ -d "$GUEST_DATA_DIR/local/tmp" ]; then
        for glf in "$GUEST_DATA_DIR/local/tmp"/gsi_*.log; do
            if [ ! -f "$glf" ]; then
                continue
            fi
            cp -f "$glf" "$LOG_EXPORT_TMP/guest_logs/" 2>/dev/null || true
            copied="$((copied + 1))"
        done
    fi

    # Формирование сводного отчёта о системе и хранилище
    {
        echo "=== Сводка Realme GSI Switcher ==="
        echo "Дата: $(date '+%F %T' 2>/dev/null || echo unknown)"
        echo "Ядро: $(uname -a 2>/dev/null || echo unknown)"
        echo "SELinux: $(getenforce 2>/dev/null || echo unknown)"
        echo "User 0 CE: $(getprop sys.user.0.ce_available 2>/dev/null | tr -d '\r\n' || echo unknown)"
        echo ""
        echo "=== Свободное место /data ==="
        df -h /data 2>/dev/null || true
        echo ""
        echo "=== Состояние gsi_stage ==="
        cmd_storage_info
    } > "$LOG_EXPORT_TMP/stage_summary.txt" 2>/dev/null || true

    mkdir -p /sdcard/Download 2>/dev/null || true
    rm -f "$export_file"

    tar_err=""
    tar_ok=0
    if [ -n "$BB" ]; then
        if tar_err="$("$BB" tar -czf "$export_file" -C "$LOG_EXPORT_TMP" . 2>&1)"; then
            tar_ok=1
        fi
    fi
    if [ "$tar_ok" -ne 1 ]; then
        if tar_err="$(tar -czf "$export_file" -C "$LOG_EXPORT_TMP" . 2>&1)"; then
            tar_ok=1
        fi
    fi
    if [ "$tar_ok" -ne 1 ]; then
        rm -rf "$LOG_EXPORT_TMP"
        echo "[tools] ОШИБКА: не удалось создать архив $export_file" >&2
        if [ -n "$tar_err" ]; then
            echo "[tools] Детали tar: $tar_err" >&2
        fi
        exit 1
    fi

    rm -rf "$LOG_EXPORT_TMP"
    chmod 644 "$export_file" 2>/dev/null || true

    size_bytes="$(file_size_bytes "$export_file")"
    human_size="$(format_bytes_human "$size_bytes")"

    echo "[tools] Архив логов создан ($copied файлов): $export_file ($human_size)"
    echo "EXPORT_PATH=$export_file"
    echo "EXPORT_SIZE=$human_size"
}

# Подкоманда: безопасный сброс только гостевых данных (guest_data) без затрагивания ColorOS и образов
cmd_wipe_guest() {
    echo "=== Безопасный сброс гостевых данных GSI ==="

    # Fail-closed проверка доступности /proc/mounts
    if [ ! -r /proc/mounts ]; then
        echo "[tools] ОШИБКА: /proc/mounts недоступен для чтения. Сброс отменён для безопасности." >&2
        exit 2
    fi

    # Проверка, что контейнер не запущен прямо сейчас
    if is_container_running; then
        echo "[tools] ОШИБКА: контейнер GSI сейчас запущен! Сначала выполните «Безопасный выход», затем повторите сброс." >&2
        exit 2
    fi

    # Если rootfs остался смонтирован после Этапа 2, аккуратно размонтируем перед очисткой
    if is_rootfs_mounted; then
        echo "[tools] Обнаружен смонтированный rootfs — выполняем безопасное размонтирование..."
        if [ -r "$SCRIPT_DIR/return_to_coloros.sh" ]; then
            sh "$SCRIPT_DIR/return_to_coloros.sh" --unmount-only || true
        elif [ -n "$BB" ]; then
            "$BB" umount "$ROOTFS_DIR" 2>/dev/null || "$BB" umount -l "$ROOTFS_DIR" 2>/dev/null || true
        else
            umount "$ROOTFS_DIR" 2>/dev/null || umount -l "$ROOTFS_DIR" 2>/dev/null || true
        fi
        if is_rootfs_mounted; then
            echo "[tools] ОШИБКА: не удалось размонтировать $ROOTFS_DIR. Сброс отменён для безопасности." >&2
            exit 2
        fi
    fi

    # Дополнительная страховка: убеждаемся, что внутри guest_data нет активных точек монтирования
    if has_mount_under "$GUEST_DATA_DIR"; then
        echo "[tools] ОШИБКА: внутри $GUEST_DATA_DIR обнаружены активные точки монтирования. Сброс отменён." >&2
        exit 2
    fi

    before_mb="$(( $(path_kb "$GUEST_DATA_DIR") / 1024 ))"
    rm -rf "$GUEST_DATA_DIR"
    rm -f "$FLAGS_DIR/prepared"
    mkdir -p "$GUEST_DATA_DIR"
    chmod 771 "$GUEST_DATA_DIR"

    echo "[tools] ГОТОВО: очищены гостевые данные ($GUEST_DATA_DIR, освобождено ~${before_mb} МБ) и флаг prepared."
    echo "[tools] Образы в $IMAGES_DIR и данные хостового ColorOS 17 не затронуты."
}

# Проверка, занят ли system_raw.img каким-либо loop-устройством
is_raw_img_attached() {
    if [ -n "$BB" ]; then
        if "$BB" losetup -a 2>/dev/null | grep -q "system_raw.img"; then
            return 0
        fi
    elif command -v losetup >/dev/null 2>&1; then
        if losetup -a 2>/dev/null | grep -q "system_raw.img"; then
            return 0
        fi
    fi
    return 1
}

# Подкоманда: очистка временных файлов распаковки и экспорта внутри gsi_stage
cmd_clean_temp() {
    echo "=== Очистка временных файлов в $STAGE_DIR ==="

    before_kb="$(( $(path_kb "$UNPACK_TMP_DIR") + $(path_kb "$LOG_EXPORT_TMP") + $(path_kb "$RAW_IMG_TMP") ))"

    # Безопасно очищаем временные каталоги распаковки и экспорта логов
    if [ -d "$UNPACK_TMP_DIR" ] && ! has_mount_under "$UNPACK_TMP_DIR"; then
        rm -rf "$UNPACK_TMP_DIR"
        echo "[tools] Удалён временный каталог: $UNPACK_TMP_DIR"
    fi
    if [ -d "$LOG_EXPORT_TMP" ] && ! has_mount_under "$LOG_EXPORT_TMP"; then
        rm -rf "$LOG_EXPORT_TMP"
        echo "[tools] Удалён временный каталог: $LOG_EXPORT_TMP"
    fi

    # Удаляем system_raw.img только если он не используется активным или смонтированным контейнером
    if [ -f "$RAW_IMG_TMP" ]; then
        raw_in_use=0
        if is_container_running; then
            raw_in_use=1
        elif is_rootfs_mounted; then
            prep_path="$(head -n 1 "$FLAGS_DIR/gsi_image_path" 2>/dev/null | tr -d '\r\n' || true)"
            if [ "$prep_path" = "$RAW_IMG_TMP" ]; then
                raw_in_use=1
            fi
        fi
        if [ "$raw_in_use" -eq 0 ] && is_raw_img_attached; then
            raw_in_use=1
        fi
        if [ "$raw_in_use" -eq 1 ]; then
            echo "[tools] Пропущен $RAW_IMG_TMP — используется смонтированным/активным контейнером."
        else
            rm -f "$RAW_IMG_TMP"
            echo "[tools] Удалён временный raw-образ: $RAW_IMG_TMP"
        fi
    fi

    after_kb="$(( $(path_kb "$UNPACK_TMP_DIR") + $(path_kb "$LOG_EXPORT_TMP") + $(path_kb "$RAW_IMG_TMP") ))"
    freed_kb="$((before_kb - after_kb))"
    if [ "$freed_kb" -lt 0 ]; then
        freed_kb=0
    fi
    freed_mb="$((freed_kb / 1024))"
    echo "[tools] ГОТОВО: очистка временных файлов завершена (освобождено ${freed_mb} МБ)."
    echo "FREED_MB=$freed_mb"
}

case "${1:-}" in
    storage_info) cmd_storage_info ;;
    export_logs)  cmd_export_logs "${2:-}" ;;
    wipe_guest)   cmd_wipe_guest ;;
    clean_temp)   cmd_clean_temp ;;
    *)
        echo "Использование: $0 [storage_info|export_logs [ui_log]|wipe_guest|clean_temp]" >&2
        exit 2
        ;;
esac
