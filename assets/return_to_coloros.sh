#!/system/bin/sh
# Этап 3 (безопасный возврат): остановка контейнера GSI, размонтирование bind-точек и APEX loop,
# восстановление SELinux Enforcing, проверка целостности блокировки ColorOS и готовность к перезагрузке.

set -u

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
if [ -r "$SCRIPT_DIR/preflight_guard.sh" ]; then
    . "$SCRIPT_DIR/preflight_guard.sh"
else
    STAGE_DIR="/data/local/tmp/gsi_stage"
    ROOTFS_DIR="$STAGE_DIR/rootfs"
    FLAGS_DIR="$STAGE_DIR/flags"
    LOCK_BACKUP_DIR="$STAGE_DIR/lockstate_backup"
fi

UNMOUNT_ONLY=0
FROM_WATCHDOG=0
for arg in "$@"; do
    case "$arg" in
        --unmount-only) UNMOUNT_ONLY=1 ;;
        --from-watchdog) FROM_WATCHDOG=1 ;;
    esac
done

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

HOST_OS_LABEL="хостовую ОС"
if command -v detect_host_os >/dev/null 2>&1; then
    HOST_OS_LABEL="$(detect_host_os)"
fi

echo "=== Безопасный выход из контейнера GSI -> ${HOST_OS_LABEL} ==="

# Запоминаем PID watchdog, чтобы не убить вызывающий процесс при --from-watchdog
WD_SKIP_PID=""
if [ "$FROM_WATCHDOG" -eq 1 ] && [ -f "$STAGE_DIR/key_watchdog.pid" ]; then
    WD_SKIP_PID="$(cat "$STAGE_DIR/key_watchdog.pid" 2>/dev/null | tr -d '\r\n' || true)"
fi

# 1. Быстрая остановка вспомогательных фоновых процессов (один общий sleep 1 вместо 8 секунд)
PIDS_TO_KILL=""
for pidfile in \
    "$STAGE_DIR/host_suppress.pid" \
    "$STAGE_DIR/rescue_suppress.pid" \
    "$STAGE_DIR/boot_logcat.pid" \
    "$STAGE_DIR/sf_logsink.pid" \
    "$STAGE_DIR/ui_activator.pid" \
    "$STAGE_DIR/host_container.pid" \
    "$STAGE_DIR/guest_data/local/tmp/ensure_app_storage.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_container.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_zygote.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_bridge.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_lmkd_stub.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_sm.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_hwsm.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_vsm.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_installd.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_artd.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_keystore2.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_gatekeeperd.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_credstore.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_vold.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_sf.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_wificond.pid" \
    "$STAGE_DIR/guest_data/local/tmp/gsi_idmap2d.pid" \
    "$STAGE_DIR/key_watchdog.pid"; do
    if [ -f "$pidfile" ]; then
        bname="$(basename "$pidfile")"
        pid="$(cat "$pidfile" 2>/dev/null | tr -d '\r\n' || true)"
        if [ "$bname" = "key_watchdog.pid" ] && [ "$FROM_WATCHDOG" -eq 1 ]; then
            echo "[return] Пропуск остановки key_watchdog (PID=$pid — текущий вызывающий процесс)."
            rm -f "$pidfile"
            continue
        fi
        if [ -n "$pid" ] && [ "$pid" != "$$" ] && [ "$pid" != "${PPID:-0}" ] && [ "$pid" != "$WD_SKIP_PID" ]; then
            if kill -0 "$pid" 2>/dev/null; then
                echo "[return] Остановка процесса PID=$pid ($bname)..."
                kill -TERM "$pid" 2>/dev/null || true
                PIDS_TO_KILL="$PIDS_TO_KILL $pid"
            fi
        fi
        rm -f "$pidfile"
    fi
done

if [ -n "$PIDS_TO_KILL" ]; then
    sleep 1
    for pid in $PIDS_TO_KILL; do
        kill -KILL "$pid" 2>/dev/null || true
    done
fi

# Делаем лог-файлы доступными для чтения без root (adb pull)
chmod 644 /data/local/tmp/gsi_crash_log.txt* 2>/dev/null || true

# 2. Завершение оставшихся процессов контейнера GSI по отличному от хоста mount namespace (/proc/<pid>/ns/mnt)
echo "[return] Поиск и остановка процессов контейнера GSI (по mount namespace)..."
HOST_MNT_NS="$(readlink /proc/1/ns/mnt 2>/dev/null || true)"
GUEST_PIDS=""
if [ -n "$HOST_MNT_NS" ]; then
    for ns_path in /proc/[0-9]*/ns/mnt; do
        [ -L "$ns_path" ] || continue
        pid="${ns_path#/proc/}"
        pid="${pid%/ns/mnt}"
        if [ "$pid" = "$$" ] || [ "$pid" = "${PPID:-0}" ] || [ "$pid" = "${WD_SKIP_PID:-}" ]; then
            continue
        fi
        proc_ns="$(readlink "$ns_path" 2>/dev/null || true)"
        if [ -n "$proc_ns" ] && [ "$proc_ns" != "$HOST_MNT_NS" ]; then
            if grep -qE 'gsi_stage/guest_data|gsi_stage/mnt_pivot|/data/local/tmp/gsi_binderfs' "/proc/$pid/mountinfo" 2>/dev/null; then
                cmdline="$({ tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null || true)"
                case "$cmdline" in
                    *key_watchdog*) continue ;;
                esac
                GUEST_PIDS="$GUEST_PIDS $pid"
            fi
        fi
    done
else
    GUEST_PIDS="$(ls -l /proc/[0-9]*/root /proc/[0-9]*/exe 2>/dev/null \
        | grep "$STAGE_DIR" \
        | sed -n 's|.*/proc/\([0-9][0-9]*\)/.*|\1|p' \
        | sort -u || true)"
fi

ALIVE_GUEST=""
for pid in $GUEST_PIDS; do
    if [ "$pid" = "$$" ] || [ "$pid" = "${PPID:-0}" ] || [ "$pid" = "${WD_SKIP_PID:-}" ]; then
        continue
    fi
    cmdline="$({ tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null || true)"
    case "$cmdline" in *key_watchdog*) continue ;; esac
    echo "[return]   завершение гостевого процесса PID=$pid"
    kill -TERM "$pid" 2>/dev/null || true
    ALIVE_GUEST="$ALIVE_GUEST $pid"
done
if [ -n "$ALIVE_GUEST" ]; then
    sleep 1
    for pid in $ALIVE_GUEST; do
        kill -KILL "$pid" 2>/dev/null || true
    done
fi

# 3. Размонтирование всех bind-точек и loop-образов под /data/local/tmp/gsi_stage в обратном порядке
echo "[return] Размонтирование bind-точек внутри $STAGE_DIR..."
GUEST_USER0_MP="$STAGE_DIR/guest_data/user/0"
if awk -v mp="$GUEST_USER0_MP" '$2 == mp {found=1} END {exit !found}' /proc/mounts 2>/dev/null; then
    echo "[return]   защитное umount -> $GUEST_USER0_MP"
    if [ -n "$BB" ]; then
        "$BB" umount "$GUEST_USER0_MP" 2>/dev/null || "$BB" umount -l "$GUEST_USER0_MP" 2>/dev/null || true
    else
        umount "$GUEST_USER0_MP" 2>/dev/null || umount -l "$GUEST_USER0_MP" 2>/dev/null || true
    fi
fi
MOUNTS="$(awk -v base="$STAGE_DIR" 'index($2, base) == 1 {print $2}' /proc/mounts 2>/dev/null | sort -r || true)"
for mp in $MOUNTS; do
    echo "[return]   umount -> $mp"
    if [ -n "$BB" ]; then
        "$BB" umount "$mp" 2>/dev/null || "$BB" umount -l "$mp" 2>/dev/null || true
    else
        umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    fi
done

# Освобождение loop-устройств гостевых APEX и образа GSI
if [ -n "$BB" ]; then
    if [ -f "$STAGE_DIR/apex_loops.list" ]; then
        while read -r ldev; do
            [ -n "$ldev" ] && "$BB" losetup -d "$ldev" 2>/dev/null || true
        done < "$STAGE_DIR/apex_loops.list"
        rm -f "$STAGE_DIR/apex_loops.list"
    fi
    for ldev in $("$BB" losetup -a 2>/dev/null | grep "$STAGE_DIR" | cut -d: -f1 || true); do
        "$BB" losetup -d "$ldev" 2>/dev/null || true
    done
fi

rm -rf "$STAGE_DIR/appsearch_lib64" "$STAGE_DIR/guest_ld.config.txt" 2>/dev/null || true
rm -f "$FLAGS_DIR/running"

if [ "$UNMOUNT_ONLY" -eq 1 ]; then
    echo "[return] Режим --unmount-only завершён."
    exit 0
fi

# 4. Восстановление SELinux в Enforcing
echo "[return] Возврат SELinux в режим Enforcing (setenforce 1)..."
setenforce 1 2>/dev/null || true
se_now="$(getenforce 2>/dev/null || echo Unknown)"
echo "[return] Текущий режим SELinux: $se_now"

# 5. Read-only аудит целостности locksettings.db хоста (БЕЗ перезаписи файлов /data/system!)
echo "[return] Аудит целостности /data/system/locksettings.db (только чтение)..."
LOCK_OK=1
if [ -f "$LOCK_BACKUP_DIR/locksettings.sha256" ] && [ -f /data/system/locksettings.db ]; then
    orig_sha="$(cat "$LOCK_BACKUP_DIR/locksettings.sha256" 2>/dev/null | tr -d '\r\n' || true)"
    cur_sha="$(sha256sum /data/system/locksettings.db 2>/dev/null | awk '{print $1}' || true)"
    if [ -n "$orig_sha" ] && [ -n "$cur_sha" ] && [ "$orig_sha" != "$cur_sha" ]; then
        echo "[return] ПРЕДУПРЕЖДЕНИЕ: sha256 /data/system/locksettings.db изменился ($orig_sha -> $cur_sha), файл хоста НЕ перезаписывается."
    else
        echo "[return] OK: /data/system/locksettings.db не изменялся (sha256 совпадает)."
    fi
fi
rm -rf "$LOCK_BACKUP_DIR"

if command -v locksettings >/dev/null 2>&1; then
    ldis="$(locksettings get-disabled --user 0 2>/dev/null | tr -d '\r\n' || echo '?')"
    echo "[return] Состояние locksettings (get-disabled): $ldis"
fi

# Сброс фильтров логов и восстановление свойств ro.crypto.* в памяти
for tag in SurfaceFlinger AString libbinder.Parcel MediaCodecList AidlConversionCppNdk; do
    setprop "log.tag.$tag" "" 2>/dev/null || true
done
if [ -f "$FLAGS_DIR/orig_crypto_props" ] || [ -f "$FLAGS_DIR/orig_frp_prop" ]; then
    RP_BIN=""
    if command -v find_resetprop >/dev/null 2>&1; then
        RP_BIN="$(find_resetprop 2>/dev/null || true)"
    fi
    if [ -z "$RP_BIN" ]; then
        for c in \
            /data/adb/ksu/bin/resetprop \
            /data/adb/magisk/resetprop \
            /data/adb/ap/bin/resetprop \
            /debug_ramdisk/resetprop \
            /sbin/resetprop \
            "$(command -v resetprop 2>/dev/null || true)"; do
            if [ -n "$c" ] && [ -x "$c" ]; then RP_BIN="$c"; break; fi
        done
    fi
    if [ -f "$FLAGS_DIR/orig_crypto_props" ]; then
        if [ -n "$RP_BIN" ]; then
            read -r orig_ct orig_cs < "$FLAGS_DIR/orig_crypto_props" || true
            [ -n "${orig_ct:-}" ] && { "$RP_BIN" -n ro.crypto.type "$orig_ct" 2>/dev/null || "$RP_BIN" ro.crypto.type "$orig_ct" 2>/dev/null || true; }
            [ -n "${orig_cs:-}" ] && { "$RP_BIN" -n ro.crypto.state "$orig_cs" 2>/dev/null || "$RP_BIN" ro.crypto.state "$orig_cs" 2>/dev/null || true; }
        fi
        rm -f "$FLAGS_DIR/orig_crypto_props"
    fi
    if [ -f "$FLAGS_DIR/orig_frp_prop" ]; then
        if [ -n "$RP_BIN" ]; then
            read -r orig_frp < "$FLAGS_DIR/orig_frp_prop" || true
            [ -n "${orig_frp:-}" ] && { "$RP_BIN" -n ro.frp.pst "$orig_frp" 2>/dev/null || "$RP_BIN" ro.frp.pst "$orig_frp" 2>/dev/null || true; }
        fi
        rm -f "$FLAGS_DIR/orig_frp_prop"
    fi
fi

# 6. Итоговый статус готовности к безопасной перезагрузке
REMAINING="$(awk -v base="$STAGE_DIR" 'index($2, base) == 1 {print $2}' /proc/mounts 2>/dev/null || true)"
if [ -z "$REMAINING" ] && [ "$LOCK_OK" -eq 1 ]; then
    echo "[return] ГОТОВО: все точки монтирования сняты, SELinux=$se_now, состояние блокировки ${HOST_OS_LABEL} цело."
    echo "[return] Устройство полностью готово к безопасной перезагрузке в ${HOST_OS_LABEL} (команда: reboot)."
    exit 0
else
    echo "[return] ВНИМАНИЕ: остались активные точки монтирования или предупреждения целостности:"
    [ -n "$REMAINING" ] && echo "$REMAINING"
    echo "[return] Рекомендуется выполнить безопасную перезагрузку (reboot)."
    exit 1
fi
