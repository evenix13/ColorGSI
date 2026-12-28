#!/system/bin/sh
# Этап 1. Универсальный скрипт диагностики ARM64 Android-устройства перед запуском GSI
# Собирает состояние системы в /data/local/tmp/realme_diag.log и выполняет
# безопасный dry-run тест unshare + mount --bind + pivot_root без затрагивания UI.

set -u

DIAG_LOG="/data/local/tmp/realme_diag.log"
DRYRUN_ROOT="/data/local/tmp/gsi_dryrun_test"
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"

# Подключаем общий модуль проверок, если он находится рядом
if [ -r "$SCRIPT_DIR/preflight_guard.sh" ]; then
    . "$SCRIPT_DIR/preflight_guard.sh"
fi

# Поиск busybox для безопасного dry-run теста
BB=""
if command -v find_busybox >/dev/null 2>&1; then
    BB="$(find_busybox 2>/dev/null || true)"
fi
if [ -z "$BB" ]; then
    for c in \
        /data/adb/ksu/bin/busybox \
        /data/adb/magisk/busybox \
        /data/adb/ap/bin/busybox \
        /debug_ramdisk/.magisk/busybox \
        /debug_ramdisk/busybox \
        /sbin/busybox \
        /system/bin/busybox \
        /system/xbin/busybox \
        "$(command -v busybox 2>/dev/null || true)"; do
        if [ -n "$c" ] && [ -x "$c" ]; then
            BB="$c"
            break
        fi
    done
fi

# Сбор базовых характеристик устройства, OEM-разделов, binderfs и подсветки
DEV_MFR="$(getprop ro.product.manufacturer 2>/dev/null | tr -d '\r\n' || echo '?')"
DEV_MODEL="$(getprop ro.product.model 2>/dev/null | tr -d '\r\n' || echo '?')"
DEV_CODE="$(getprop ro.product.device 2>/dev/null | tr -d '\r\n' || echo '?')"
DEV_SOC_PLAT="$(getprop ro.board.platform 2>/dev/null | tr -d '\r\n' || true)"
DEV_SOC_HW="$(getprop ro.hardware 2>/dev/null | tr -d '\r\n' || true)"
DEV_SOC="${DEV_SOC_PLAT:-${DEV_SOC_HW:-?}}"
ANDROID_REL="$(getprop ro.build.version.release 2>/dev/null | tr -d '\r\n' || echo '?')"
ANDROID_SDK="$(getprop ro.build.version.sdk 2>/dev/null | tr -d '\r\n' || echo '?')"
KERNEL_VER="$(uname -r 2>/dev/null || echo '?')"
if command -v detect_host_os >/dev/null 2>&1; then
    HOST_OS="$(detect_host_os)"
else
    HOST_OS="Android ${ANDROID_REL}"
fi

OEM_PARTS=""
for pdir in /my_product /my_stock /my_region /my_heytap /my_carrier /my_company /my_engineering /my_preload /my_bigball /my_manifest /mi_ext /vgc /oem /cust; do
    if [ -d "$pdir" ]; then
        OEM_PARTS="${OEM_PARTS:+$OEM_PARTS }$pdir"
    fi
done
[ -n "$OEM_PARTS" ] || OEM_PARTS="(нет)"

BINDERFS_STATUS="нет"
if grep -qw binder /proc/filesystems 2>/dev/null; then
    if [ -e /dev/binderfs/binder ]; then
        BINDERFS_STATUS="поддерживается (/dev/binderfs/binder активен)"
    elif [ -e /dev/binder ]; then
        BINDERFS_STATUS="поддерживается (legacy /dev/binder)"
    else
        BINDERFS_STATUS="в /proc/filesystems, но узел не найден"
    fi
elif [ -e /dev/binder ]; then
    BINDERFS_STATUS="только /dev/binder (без binderfs)"
fi

BL_PATH="(не найден)"
if [ -r /sys/class/backlight/panel0-backlight/brightness ]; then
    BL_PATH="/sys/class/backlight/panel0-backlight"
else
    for bl_cand in /sys/class/backlight/*/brightness; do
        if [ -r "$bl_cand" ]; then
            BL_PATH="$(dirname "$bl_cand")"
            break
        fi
    done
    if [ "$BL_PATH" = "(не найден)" ] && [ -r /sys/class/leds/lcd-backlight/brightness ]; then
        BL_PATH="/sys/class/leds/lcd-backlight"
    fi
fi

echo "=== Этап 1: Диагностика устройства (${HOST_OS}) ==="
echo "Устройство: ${DEV_MFR} ${DEV_MODEL} (codename=${DEV_CODE}, SoC=${DEV_SOC})"
echo "Система: ${HOST_OS} · Android ${ANDROID_REL} (SDK ${ANDROID_SDK}) · Kernel ${KERNEL_VER}"
echo "OEM-разделы: ${OEM_PARTS}"
echo "BinderFS: ${BINDERFS_STATUS}"
echo "Подсветка (sysfs): ${BL_PATH}"
echo "Сохранение отчёта в: $DIAG_LOG"

# Сбор системных данных в диагностический файл
{
    echo "=== TIMESTAMP ==="
    date '+%F %T %Z' 2>/dev/null || true

    echo "=== DEVICE & HOST OS SUMMARY ==="
    echo "manufacturer=${DEV_MFR}"
    echo "model=${DEV_MODEL}"
    echo "device=${DEV_CODE}"
    echo "soc_platform=${DEV_SOC_PLAT:-?}"
    echo "soc_hardware=${DEV_SOC_HW:-?}"
    echo "android_release=${ANDROID_REL}"
    echo "android_sdk=${ANDROID_SDK}"
    echo "detected_host_os=${HOST_OS}"
    echo "kernel=${KERNEL_VER}"
    echo "oem_partitions=${OEM_PARTS}"
    echo "binderfs_status=${BINDERFS_STATUS}"
    echo "backlight_sysfs=${BL_PATH}"
    if [ -d "$BL_PATH" ]; then
        echo "backlight_brightness=$(cat "$BL_PATH/brightness" 2>/dev/null || echo '?') / $(cat "$BL_PATH/max_brightness" 2>/dev/null || echo '?')"
    fi

    echo "=== KERNEL & SELINUX ==="
    uname -a 2>/dev/null || true
    getenforce 2>/dev/null || echo "getenforce недоступен"
    echo "--- Модули ядра (lsmod) ---"
    lsmod 2>/dev/null || true
    echo "--- Защитные модули ядра (OEM/guard/selinux) ---"
    lsmod 2>/dev/null | grep -iE "oplus_secure|guard|protect|dfr|sec" || echo "(совпадений нет)"

    echo "=== TOOLS ==="
    echo "uid=$(id -u)"
    echo "busybox=${BB:-НЕ НАЙДЕН}"
    command -v unshare 2>/dev/null || echo "unshare: НЕ НАЙДЕН"
    command -v mount 2>/dev/null || echo "mount: НЕ НАЙДЕН"
    command -v pivot_root 2>/dev/null || echo "pivot_root: через busybox"
    command -v idmap2 2>/dev/null || echo "idmap2: НЕ НАЙДЕН"
    [ -n "$BB" ] && ls -la "$BB" 2>/dev/null || true

    echo "=== PROPS & SERVICES ==="
    echo "--- Активные сервисы init (init.svc) ---"
    getprop 2>/dev/null | grep '\[init\.svc\.' | sort || true
    echo "--- Основные свойства системы (getprop) ---"
    getprop 2>/dev/null | grep -E '\[ro\.(build|product|board\.platform|oplus|mi\.os|miui|vivo|vendor\.display|hardware|zygote)' | sort || true

    echo "=== MOUNTS & APEX ==="
    mount 2>/dev/null || true
    echo "--- /system/apex ---"
    ls -la /system/apex 2>/dev/null || echo "/system/apex отсутствует"
    echo "--- /system_ext/apex ---"
    ls -la /system_ext/apex 2>/dev/null || echo "/system_ext/apex отсутствует"
    echo "--- /apex ---"
    ls -la /apex 2>/dev/null || echo "/apex отсутствует"

    echo "=== STORAGE & BATTERY & LOCK ==="
    df -h /data 2>/dev/null || true
    if command -v read_battery_info >/dev/null 2>&1; then
        read_battery_info
        echo "battery_capacity=${BATT_PCT:-?}"
        echo "battery_temp=${BATT_TEMP:-?}"
    else
        echo "battery_capacity=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null || echo '?')"
        echo "battery_temp=$(cat /sys/class/power_supply/battery/temp 2>/dev/null || echo '?')"
    fi
    if command -v locksettings >/dev/null 2>&1; then
        echo "locksettings_disabled=$(locksettings get-disabled --user 0 2>/dev/null || echo '?')"
    fi
} > "$DIAG_LOG" 2>&1

echo "[diag] Базовый снимок системы записан в $DIAG_LOG ($(wc -l < "$DIAG_LOG" 2>/dev/null || echo '?') строк)."

# Безопасный dry-run тест mount namespace + mount --bind + pivot_root
echo "[diag] Запуск безопасного dry-run теста (unshare -m + mount --bind + pivot_root)..."

if [ "$(id -u)" != "0" ]; then
    echo "[diag] ПРОПУСК dry-run: требуются права root (uid=0)."
    echo "DRYRUN=SKIPPED_NO_ROOT" >> "$DIAG_LOG"
    exit 1
fi

if [ -z "$BB" ] || [ ! -x "$BB" ]; then
    echo "[diag] ОШИБКА dry-run: busybox не найден."
    echo "DRYRUN=FAIL_NO_BUSYBOX" >> "$DIAG_LOG"
    exit 1
fi

UNSHARE_BIN="$(command -v unshare 2>/dev/null || echo "$BB unshare")"

rm -rf "$DRYRUN_ROOT"
mkdir -p "$DRYRUN_ROOT/newroot/oldroot" "$DRYRUN_ROOT/newroot/bind_target" "$DRYRUN_ROOT/bind_src"
echo "dryrun_ok" > "$DRYRUN_ROOT/bind_src/marker.txt"

# Выполняем тест строго в изолированном mount namespace: хост и экран не затрагиваются
DRYRUN_OUT="$($UNSHARE_BIN -m /system/bin/sh -c "
    set -e
    BB='$BB'
    ROOT='$DRYRUN_ROOT'
    \$BB mount --make-rprivate /
    \$BB mount -t tmpfs tmpfs \"\$ROOT/newroot\"
    mkdir -p \"\$ROOT/newroot/oldroot\" \"\$ROOT/newroot/bind_target\" \"\$ROOT/newroot/test_binderfs\"
    if \$BB mount -t binder binder \"\$ROOT/newroot/test_binderfs\" 2>/dev/null && [ -e \"\$ROOT/newroot/test_binderfs/binder\" ]; then
        echo 'DRYRUN_BINDERFS_OK'
        \$BB umount -l \"\$ROOT/newroot/test_binderfs\" 2>/dev/null || true
    else
        echo 'DRYRUN_BINDERFS_FAIL'
    fi
    \$BB mount --bind \"\$ROOT/bind_src\" \"\$ROOT/newroot/bind_target\"
    cd \"\$ROOT/newroot\"
    \$BB pivot_root . oldroot
    if [ \"\$(/oldroot\$BB cat /bind_target/marker.txt 2>/dev/null)\" = 'dryrun_ok' ]; then
        echo 'DRYRUN_PIVOT_OK'
    else
        echo 'DRYRUN_MARKER_FAIL'
        exit 1
    fi
" 2>&1)"
DRYRUN_RC=$?

# Удаляем временную директорию после завершения изолированного процесса
rm -rf "$DRYRUN_ROOT"

{
    echo "=== DRY-RUN NAMESPACE & PIVOT_ROOT TEST ==="
    echo "exit_code=$DRYRUN_RC"
    echo "$DRYRUN_OUT"
} >> "$DIAG_LOG"

echo "[diag] Результат dry-run (rc=$DRYRUN_RC): $DRYRUN_OUT"
if [ "$DRYRUN_RC" -eq 0 ]; then
    echo "[diag] УСПЕХ: ядро поддерживает unshare -m, mount --bind и pivot_root. Готово к Этапу 2."
    exit 0
else
    echo "[diag] ОШИБКА: dry-run тест завершился с кодом $DRYRUN_RC. Подробности в $DIAG_LOG."
    exit 1
fi
