#!/system/bin/sh
# Этап 3 (оркестратор переключения): запуск GSI на ARM64 Android-устройствах
# КРИТИЧНО: перед остановкой хостового zygote скрипт выходит из cgroup приложения
# в корневой cgroup ядра, чтобы Android init не убил его вместе с zygote!

set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
. "$SCRIPT_DIR/preflight_guard.sh"

WATCHDOG_PID_FILE="$STAGE_DIR/key_watchdog.pid"
SF_LOG_SINK_PID="$STAGE_DIR/sf_logsink.pid"
BOOT_LOGCAT_PID="$STAGE_DIR/boot_logcat.pid"
HOST_SUPPRESS_PID="$STAGE_DIR/host_suppress.pid"
RESCUE_SUPPRESS_PID="$STAGE_DIR/rescue_suppress.pid"
CONTAINER_PID_FILE="$STAGE_DIR/host_container.pid"
ACTIVATOR_PID_FILE="$STAGE_DIR/ui_activator.pid"
BOOT_LOGCAT_FILE="/data/local/tmp/gsi_boot_logcat.log"

# Поиск resetprop (через preflight_guard.sh с резервным перебором путей)
RP=""
if command -v find_resetprop >/dev/null 2>&1; then
    RP="$(find_resetprop 2>/dev/null || true)"
fi
if [ -z "$RP" ]; then
    for cand in \
        /data/adb/ksu/bin/resetprop \
        /data/adb/magisk/resetprop \
        /data/adb/ap/bin/resetprop \
        /debug_ramdisk/resetprop \
        /sbin/resetprop \
        "$(command -v resetprop 2>/dev/null || true)"; do
        if [ -n "$cand" ] && [ -x "$cand" ]; then
            RP="$cand"
            break
        fi
    done
fi

# Поиск каталога управления подсветкой экрана (panel0-backlight, backlight/*, leds/lcd-backlight)
find_backlight_dir() {
    if [ -w /sys/class/backlight/panel0-backlight/brightness ]; then
        echo "/sys/class/backlight/panel0-backlight"
        return 0
    fi
    for bl_br in /sys/class/backlight/*/brightness; do
        if [ -w "$bl_br" ]; then
            dirname "$bl_br"
            return 0
        fi
    done
    if [ -w /sys/class/leds/lcd-backlight/brightness ]; then
        echo "/sys/class/leds/lcd-backlight"
        return 0
    fi
    return 1
}

set_mem_prop() {
    if [ -n "$RP" ]; then
        "$RP" -n "$1" "$2" 2>/dev/null || "$RP" "$1" "$2" 2>/dev/null || true
    else
        setprop "$1" "$2" 2>/dev/null || true
    fi
}

# Функция вывода с записью в общий лог /data/local/tmp/gsi_switcher.log
sw_log() {
    line="[switch] $*"
    echo "$line"
    echo "$(date '+%F %T' 2>/dev/null || echo TIME) $line" >> "$LOG_FILE" 2>/dev/null || true
}

# Выход процесса из cgroup Android-приложения (иначе init убьёт его при ctl.stop zygote)
escape_app_cgroup() {
    pid="${1:-$$}"
    for cg in \
        /sys/fs/cgroup/cgroup.procs \
        /dev/cpuctl/tasks \
        /dev/cpuset/tasks \
        /dev/blkio/tasks \
        /dev/freezer/tasks; do
        if [ -w "$cg" ]; then
            echo "$pid" > "$cg" 2>/dev/null || true
        fi
    done
}

# Игнорируем HUP/TERM, чтобы скрипт пережил завершение хостового UI/приложения
trap '' HUP TERM

# Сразу переносим себя в корневые cgroup
escape_app_cgroup "$$"

HOST_OS_NAME="$(detect_host_os)"
HOST_DEV_LABEL="$(detect_device_label)"
sw_log "=== Этап 3: Переключение ${HOST_OS_NAME} (${HOST_DEV_LABEL}) -> userspace-контейнер GSI (PID=$$) ==="

# 1. Обязательные проверки безопасности (включая жёсткий запрет при активном PIN/пароле)
run_full_preflight

# Сохраняем информацию о хостовой ОС для guest_inner.sh и приложения возврата
printf '%s\n%s\n' "$HOST_OS_NAME" "$HOST_DEV_LABEL" > "$STAGE_DIR/host_info.txt"
chmod 644 "$STAGE_DIR/host_info.txt" 2>/dev/null || true

# Проверка, что контейнер подготовлен на Этапе 2
if [ ! -f "$FLAGS_DIR/prepared" ] || [ ! -x "$ROOTFS_DIR/system/bin/app_process64" ]; then
    sw_log "ОШИБКА: контейнер GSI не подготовлен. Сначала выполните Этап 2 (guest_prepare.sh)."
    exit 1
fi

# 2. Снимок состояния блокировки хоста перед переключением
backup_host_lockstate

# 3. Разрешение privapp-permissions, защита FBE/Weaver хоста и отключение RescueParty (только в памяти!)
sw_log "Настройка свойств совместимости GSI (privapp, FBE-защита, RescueParty, аудио, DNS)..."
set_mem_prop ro.control_privapp_permissions log
if [ -n "$RP" ]; then
    # Только через resetprop -n (строго в памяти), чтобы не сохранять в /data/property хоста!
    ORIG_CTYPE="$(getprop ro.crypto.type 2>/dev/null || echo file)"
    ORIG_CSTATE="$(getprop ro.crypto.state 2>/dev/null || echo encrypted)"
    printf '%s %s\n' "${ORIG_CTYPE:-file}" "${ORIG_CSTATE:-encrypted}" > "$FLAGS_DIR/orig_crypto_props"
    # Гостевой /data изолирован в guest_data без ключей FBE в гостевом vold:
    # без этого LockSettingsService падает в IVold.setCeStorageProtection ("EncryptionOptions not initialized")
    set_mem_prop ro.crypto.type none
    set_mem_prop ro.crypto.state unencrypted
    set_mem_prop persist.sys.disable_rescue true
    set_mem_prop persist.device_config.configuration.disable_rescue_party true
    set_mem_prop persist.sys.enable_rescue_party false
    sw_log "OK: в памяти (-n) выставлены ro.crypto.type=none, ro.crypto.state=unencrypted и отключён RescueParty (было: $ORIG_CTYPE/$ORIG_CSTATE)."

    # Очищаем ro.frp.pst строго в памяти (-n), чтобы SystemServer безопасно пропустил
    # PersistentDataBlockService на phase 500 (без касания реального FRP-раздела и без ENOTTY на BLKGETSIZE64).
    ORIG_FRP="$(getprop ro.frp.pst 2>/dev/null | tr -d ' \t\r\n' || true)"
    if [ -n "$ORIG_FRP" ]; then
        printf '%s\n' "$ORIG_FRP" > "$FLAGS_DIR/orig_frp_prop"
        "$RP" -n ro.frp.pst "" 2>/dev/null || "$RP" -n --delete ro.frp.pst 2>/dev/null || true
        sw_log "OK: в памяти (-n) очищен ro.frp.pst (было: $ORIG_FRP) — PersistentDataBlockService будет безопасно пропущен."
    fi
fi
set_mem_prop sys.rescue_boot_count 0
set_mem_prop audio.offload.disable 1
set_mem_prop audio.deep_buffer.media false
chmod 666 /dev/socket/dnsproxyd 2>/dev/null || true
chmod 666 /dev/socket/fwmarkd 2>/dev/null || true
if ip link show tun0 >/dev/null 2>&1; then
    sw_log "ВНИМАНИЕ: на хосте активен VPN (tun0) — может блокировать интернет в госте!"
fi

# Изоляция аппаратных слотов Weaver хоста: создаём для гостя частную карту /metadata/password_slots/slot_map,
# помечая слоты ColorOS (0..15 + все используемые хостом) как занятые другой ОС.
SLOT_MAP="$STAGE_DIR/guest_slot_map"
{
    if [ -r /metadata/password_slots/slot_map ]; then
        sed -n 's/^\([0-9][0-9]*\)=.*/\1/p' /metadata/password_slots/slot_map 2>/dev/null || true
    fi
    for wf in /data/system_de/*/spblob/*.weaver; do
        [ -r "$wf" ] || continue
        set -- $("$BB" od -An -tu1 -j1 -N4 "$wf" 2>/dev/null || true)
        if [ $# -eq 4 ]; then
            echo $(( ($1 << 24) | ($2 << 16) | ($3 << 8) | $4 ))
        fi
    done
    i=0
    while [ "$i" -lt 16 ]; do
        echo "$i"
        i=$((i + 1))
    done
} | grep -E '^[0-9]+$' | sort -un | while read -r slot_id; do
    echo "${slot_id}=coloros"
done > "$SLOT_MAP"
chmod 600 "$SLOT_MAP" 2>/dev/null || true
sw_log "OK: аппаратные слоты Weaver хоста защищены в $SLOT_MAP."

# Фоновый сброс счётчика RescueParty, чтобы хостовый init не инициировал перезагрузку при рестарте zygote
(
    escape_app_cgroup "$$"
    trap '' HUP TERM
    while true; do
        setprop sys.rescue_boot_count 0 2>/dev/null || true
        sleep 15
    done
) </dev/null >/dev/null 2>&1 &
echo "$!" > "$RESCUE_SUPPRESS_PID"

# Очистка старых сетей хоста в netd (netId >= 100) пока хостовый system_server ещё отвечает
if command -v dumpsys >/dev/null 2>&1 && command -v ndc >/dev/null 2>&1; then
    net_ids="$(timeout 5 dumpsys netd 2>/dev/null | awk '$2 == "PHYSICAL" || $2 == "VIRTUAL" { if ($1 ~ /^[0-9]+$/) print $1 }' || true)"
    for nid in $net_ids; do
        [ "$nid" -ge 100 ] 2>/dev/null && timeout 2 ndc network destroy "$nid" >/dev/null 2>&1 || true
    done
fi

# 4. Подавление шумных логов SurfaceFlinger/Parcel и запуск ограниченного сбора boot logcat
sw_log "Подавление логов SurfaceFlinger и запуск диагностического boot logcat ($BOOT_LOGCAT_FILE)..."
for tag in SurfaceFlinger AString libbinder.Parcel MediaCodecList AidlConversionCppNdk; do
    setprop "log.tag.$tag" S 2>/dev/null || true
done

if command -v logcat >/dev/null 2>&1; then
    logcat -G 512K >/dev/null 2>&1 || true
    logcat -c >/dev/null 2>&1 || true
    (
        escape_app_cgroup "$$"
        trap '' HUP TERM
        logcat -v time \
            Zygote:V Zygote64:V AndroidRuntime:E SystemServer:I PackageManager:W ActivityManager:I \
            Watchdog:I SystemUI:W WindowManager:W DisplayManagerService:W linker:E art:W \
            ConnectivityService:I NetworkMonitor:I NetworkStack:I DnsResolver:I \
            SurfaceFlinger:S AString:S libbinder.Parcel:S MediaCodecList:S ArtService:S Parcel:S \
            SQLiteLog:S SQLiteDatabase:S \
            AudioSystem:E AudioSystem-JNI:E \
            ExternalCaptureStateTracker:V SoundTriggerMiddlewareService:I \
            ANDR-PERF-LM:S HWCLightSensor:S RadioServiceIndication:S horae:S qsap_server:S \
            bms_heating:S BTAudioLeAudioAIDL:S HyperOSCustFeatureResolve:S '*:E' \
            2>&1 | head -n 25000 > "$BOOT_LOGCAT_FILE"
    ) </dev/null >/dev/null 2>&1 &
    echo "$!" > "$BOOT_LOGCAT_PID"
fi

# 5. Очищаем возможный старый триггер BackToColorOS и запускаем нативный watchdog
rm -rf "$STAGE_DIR/guest_data/local/tmp/gsi_return"
mkdir -p "$STAGE_DIR/guest_data/local/tmp/gsi_return"
chmod 777 "$STAGE_DIR/guest_data/local/tmp/gsi_return" 2>/dev/null || true

RETURN_SCRIPT="$SCRIPT_DIR/return_to_coloros.sh"
[ -x "$RETURN_SCRIPT" ] || RETURN_SCRIPT="$STAGE_DIR/bin/return_to_coloros.sh"

KEY_WD_BIN="$SCRIPT_DIR/key_watchdog"
[ -x "$KEY_WD_BIN" ] || KEY_WD_BIN="$STAGE_DIR/bin/key_watchdog"

if [ -x "$KEY_WD_BIN" ]; then
    sw_log "Запуск нативного watchdog кнопок ($KEY_WD_BIN)..."
    "$KEY_WD_BIN" "$RETURN_SCRIPT" </dev/null >/dev/null 2>&1 &
    WD_PID="$!"
    escape_app_cgroup "$WD_PID"
    echo "$WD_PID" > "$WATCHDOG_PID_FILE"
    sw_log "OK: нативный watchdog запущен (PID=$WD_PID)."
fi

# 6. Остановка хостовых zygote/surfaceflinger/wificond/media.codec и UI ColorOS
# КАТЕГОРИЧЕСКИ НЕ ТРОГАЕМ: audioserver, cameraserver, netd, mediaserver, модем и vendor HAL!
sw_log "Остановка хостовых zygote, surfaceflinger, wificond и интерфейса ColorOS (HAL/аудио/камера/сеть работают)..."
for svc in zygote zygote64 zygote_next surfaceflinger wificond media.codec media.metrics; do
    st="$(getprop "init.svc.$svc" 2>/dev/null || true)"
    if [ "$st" = "running" ] || [ "$st" = "restarting" ]; then
        sw_log "  ctl.stop -> $svc"
        setprop ctl.stop "$svc" 2>/dev/null || true
    fi
done

for ui_proc in \
    com.android.systemui \
    com.android.launcher \
    com.oplus.launcher \
    com.miui.home \
    com.bbk.launcher2 \
    com.android.launcher3 \
    com.google.android.apps.nexuslauncher \
    com.nothing.launcher \
    com.motorola.launcher3; do
    pids="$(pidof "$ui_proc" 2>/dev/null || true)"
    if [ -n "$pids" ]; then
        sw_log "  завершение UI-процесса хоста: $ui_proc ($pids)"
        kill -TERM $pids 2>/dev/null || true
    fi
done

sleep 1

# Зачистка оставшихся хостовых процессов zygote/surfaceflinger/bootanimation до старта гостя
for hproc in surfaceflinger bootanimation app_process64 zygote64 zygote_next system_server wificond media.codec media.metrics; do
    hpids="$(pidof "$hproc" 2>/dev/null || true)"
    [ -n "$hpids" ] && kill -9 $hpids 2>/dev/null || true
done
sleep 1

# Фоновый подавитель хостового init: не даёт ColorOS воскрешать zygote/surfaceflinger/media.codec
(
    escape_app_cgroup "$$"
    trap '' HUP TERM
    while true; do
        for svc in zygote zygote64 zygote_next surfaceflinger media.codec media.metrics; do
            if [ "$(getprop "init.svc.$svc" 2>/dev/null || true)" = "running" ]; then
                setprop ctl.stop "$svc" 2>/dev/null || true
            fi
        done
        sleep 2
    done
) </dev/null >/dev/null 2>&1 &
echo "$!" > "$HOST_SUPPRESS_PID"

# 7. Вход в изолированный mount namespace и запуск гостевого контейнера через pivot_root
INNER_SCRIPT="$SCRIPT_DIR/guest_inner.sh"
[ -x "$INNER_SCRIPT" ] || INNER_SCRIPT="$STAGE_DIR/bin/guest_inner.sh"

UNSHARE_BIN="$(command -v unshare 2>/dev/null || echo "$BB unshare")"
sw_log "Запуск контейнера GSI через $UNSHARE_BIN -m $INNER_SCRIPT ..."
date '+%F %T' > "$FLAGS_DIR/running"

"$BB" setsid $UNSHARE_BIN -m /system/bin/sh "$INNER_SCRIPT" </dev/null >> "$LOG_FILE" 2>&1 &
CONTAINER_PID="$!"
escape_app_cgroup "$CONTAINER_PID"
echo "$CONTAINER_PID" > "$CONTAINER_PID_FILE"
sw_log "Контейнер GSI запущен (host PID=$CONTAINER_PID)."

# 8. Фоновый UI Activator: ждёт реальной готовности SystemUI (mStatusBar),
# выравнивает права каталогов приложений, включает подсветку и запускает Home GSI!
(
    escape_app_cgroup "$$"
    trap '' HUP TERM
    ACT_LOG="/data/local/tmp/gsi_ui_activator.log"
    DIAG_LOG="/data/local/tmp/gsi_home_diag.log"
    echo "$(date '+%F %T') [activator] Ожидание готовности гостевого system_server и SystemUI (mStatusBar)..." > "$ACT_LOG"
    tries=0
    fixed_once=0
    fallback_disabled=0
    ss_seen_ticks=0
    while [ "$tries" -lt 120 ]; do
        sleep 2
        tries=$((tries + 1))
        HOST_MNT_NS="$(readlink /proc/1/ns/mnt 2>/dev/null || true)"
        SS_PID=""
        if [ -n "$HOST_MNT_NS" ]; then
            for cand_ss in $(pidof system_server 2>/dev/null || true); do
                SS_MNT_NS="$(readlink "/proc/$cand_ss/ns/mnt" 2>/dev/null || true)"
                if [ -n "$SS_MNT_NS" ] && [ "$SS_MNT_NS" != "$HOST_MNT_NS" ]; then
                    SS_PID="$cand_ss"
                    break
                fi
            done
        fi

        # Как только system_server создал packages.list — сразу выравниваем UID каталогов (для SystemUI/Launcher3)
        if [ -n "$SS_PID" ] && [ "$fixed_once" -eq 0 ] && [ -s "$STAGE_DIR/guest_data/system/packages.list" ]; then
            echo "$(date '+%F %T') [activator] Обнаружен packages.list -> запуск fix_app_dirs.sh..." >> "$ACT_LOG"
            timeout 20 "$BB" nsenter -t "$SS_PID" -m /system/bin/sh /data/local/tmp/gsi_bin/fix_app_dirs.sh 2>/dev/null || true
            fixed_once=1
        fi

        # Раннее отключение FallbackHome на HyperOS до появления mStatusBar,
        # чтобы com.miui.home не успел запустить com.android.settings/.FallbackHome
        if [ -n "$SS_PID" ] && [ "$fallback_disabled" -eq 0 ] && [ -s "$STAGE_DIR/guest_data/system/packages.list" ]; then
            fb_res="$("$BB" nsenter -t "$SS_PID" -m /system/bin/sh -c '
                [ -f /data/local/tmp/gsi_bridge_ready ] || exit 10
                [ -z "$(ls -A /dev/block 2>/dev/null)" ] || exit 10
                if [ -s /data/local/tmp/gsi_classpath.rc ]; then
                    while read -r kw k v; do
                        [ "$kw" = "export" ] && [ -n "$k" ] && [ -n "$v" ] && export "$k=$v"
                    done < /data/local/tmp/gsi_classpath.rc
                fi
                svc_out="$(timeout 2 /system/bin/service check package 2>/dev/null || true)"
                case "$svc_out" in
                    *"not found"*|"") exit 11 ;;
                    *"found"*) ;;
                    *) exit 11 ;;
                esac
                pm_out="$(timeout 3 /system/bin/pm list packages com.miui.home 2>/dev/null)" || exit 11
                if echo "$pm_out" | grep -qx "package:com.miui.home"; then
                    if timeout 3 /system/bin/pm disable --user 0 com.android.settings/.FallbackHome >/dev/null 2>&1; then
                        echo "disabled"
                        exit 0
                    fi
                    exit 12
                fi
                android_out="$(timeout 3 /system/bin/pm list packages android 2>/dev/null)" || exit 11
                echo "$android_out" | grep -qx "package:android" || exit 11
                echo "not_hyperos"
                exit 0
            ' 2>/dev/null || echo "rc:$?")"
            case "$fb_res" in
                disabled)
                    echo "$(date '+%F %T') [activator] Раннее отключение FallbackHome выполнено успешно" >> "$ACT_LOG"
                    fallback_disabled=1
                    ;;
                not_hyperos)
                    echo "$(date '+%F %T') [activator] Пакет com.miui.home не обнаружен, раннее отключение FallbackHome пропущено" >> "$ACT_LOG"
                    fallback_disabled=1
                    ;;
                *)
                    echo "$(date '+%F %T') [activator] Раннее отключение FallbackHome отложено ($fb_res)" >> "$ACT_LOG"
                    ;;
            esac
        fi

        # Проверяем, не завершился ли zygote_exec / фреймворк досрочно (даже если фоновые демоны ещё живы)
        if [ "$tries" -ge 15 ] && ! kill -0 "$CONTAINER_PID" 2>/dev/null \
            && ! pidof zygote64 >/dev/null 2>&1; then
            echo "$(date '+%F %T') [activator] ВНИМАНИЕ: zygote_exec / фреймворк завершился досрочно (PID=$CONTAINER_PID мёртв, zygote64 отсутствует; проверьте gsi_bridge.log и gsi_inner.log)!" >> "$ACT_LOG"
            for glog in gsi_bridge.log gsi_installd.log gsi_sm.log gsi_keystore2.log gsi_inner.log gsi_lmkd_stub.log; do
                if [ -f "$STAGE_DIR/guest_data/local/tmp/$glog" ]; then
                    cp -f "$STAGE_DIR/guest_data/local/tmp/$glog" "/data/local/tmp/$glog" 2>/dev/null || true
                    chmod 644 "/data/local/tmp/$glog" 2>/dev/null || true
                fi
            done
            if [ -f "$BOOT_LOGCAT_PID" ]; then
                bl_pid="$(cat "$BOOT_LOGCAT_PID" 2>/dev/null | tr -d '\r\n' || true)"
                [ -n "$bl_pid" ] && kill -TERM "$bl_pid" 2>/dev/null || true
                rm -f "$BOOT_LOGCAT_PID"
            fi
            echo "$(date '+%F %T') [activator] Автоматический возврат и перезагрузка в хостовую ОС после ошибки запуска..." >> "$ACT_LOG"
            sw_log "[activator] Автоматический возврат и перезагрузка в хостовую ОС после ошибки запуска..."
            rm -f "$ACTIVATOR_PID_FILE"
            sleep 1
            if [ -n "${RETURN_SCRIPT:-}" ] && [ -x "$RETURN_SCRIPT" ]; then
                if command -v timeout >/dev/null 2>&1; then
                    timeout 15 "$RETURN_SCRIPT" --from-watchdog >> "$LOG_FILE" 2>&1 || true
                else
                    "$RETURN_SCRIPT" --from-watchdog >> "$LOG_FILE" 2>&1 || true
                fi
            fi
            sync
            reboot 2>/dev/null || /system/bin/reboot 2>/dev/null || "$BB" reboot -f 2>/dev/null || true
            exit 1
        fi

        # Каждые 16 секунд пишем телеметрию живых процессов гостя
        if [ $((tries % 8)) -eq 0 ]; then
            Z_PID="$(pidof zygote64 2>/dev/null || pidof app_process64 2>/dev/null || echo none)"
            SF_PID="$(pidof surfaceflinger 2>/dev/null || echo none)"
            SUI_PID="$(pidof com.android.systemui 2>/dev/null || echo none)"
            echo "$(date '+%F %T') [activator] Тик $tries/120: zygote=$Z_PID, system_server=${SS_PID:-none}, systemui=$SUI_PID, sf=$SF_PID" >> "$ACT_LOG"
        fi

        if [ -n "$SS_PID" ]; then
            ss_seen_ticks=$((ss_seen_ticks + 1))
            # Ждём именно появления mStatusBar (SystemUI готов!) или 65 тиков (~130 с для тяжёлых OEM GSI)
            WIN_DUMP="$(timeout 5 "$BB" nsenter -t "$SS_PID" -m /system/bin/dumpsys window 2>/dev/null || true)"
            if echo "$WIN_DUMP" | grep -q "mStatusBar" || [ "$ss_seen_ticks" -ge 65 ]; then
                echo "$(date '+%F %T') [activator] Готово к активации UI (PID=$SS_PID, ss_ticks=$ss_seen_ticks)! Выравниваем права и снимаем bootanimation..." >> "$ACT_LOG"
                timeout 20 "$BB" nsenter -t "$SS_PID" -m /system/bin/sh /data/local/tmp/gsi_bin/fix_app_dirs.sh 2>/dev/null || true

                # Гарантируем включённую подсветку панели (~50% от max_brightness, резерв 2048)
                BL_DIR="$(find_backlight_dir || true)"
                if [ -n "$BL_DIR" ] && [ -w "$BL_DIR/brightness" ]; then
                    max_bl="$(cat "$BL_DIR/max_brightness" 2>/dev/null | tr -d '\r\n' || true)"
                    case "$max_bl" in
                        ''|*[!0-9]*) max_bl=0 ;;
                    esac
                    if [ "$max_bl" -ge 16 ]; then
                        target_bl="$((max_bl / 2))"
                        low_bl="$((max_bl / 8))"
                    else
                        target_bl=2048
                        low_bl=500
                    fi
                    cur_bl="$(cat "$BL_DIR/brightness" 2>/dev/null | tr -d '\r\n' || echo 0)"
                    case "$cur_bl" in
                        ''|*[!0-9]*) cur_bl=0 ;;
                    esac
                    if [ "$cur_bl" -lt "$low_bl" ]; then
                        echo "$target_bl" > "$BL_DIR/brightness" 2>/dev/null || true
                    fi
                fi

                setprop service.bootanim.exit 1 2>/dev/null || true
                BA_PID="$(pidof bootanimation 2>/dev/null || true)"
                [ -n "$BA_PID" ] && kill -9 $BA_PID 2>/dev/null || true
                sleep 1

                # Выполняем команды внутри гостя с ЕГО собственным BOOTCLASSPATH (а не хостовым ColorOS 17!)
                "$BB" nsenter -t "$SS_PID" -m /system/bin/sh -c '
                    [ -f /data/local/tmp/gsi_bridge_ready ] || exit 1
                    [ -z "$(ls -A /dev/block 2>/dev/null)" ] || exit 1
                    if [ -s /data/local/tmp/gsi_classpath.rc ]; then
                        while read -r kw k v; do
                            [ "$kw" = "export" ] && [ -n "$k" ] && [ -n "$v" ] && export "$k=$v"
                        done < /data/local/tmp/gsi_classpath.rc
                    fi
                    /system/bin/svc power stayon true 2>/dev/null || true
                    /system/bin/settings put global device_provisioned 1 2>/dev/null || true
                    /system/bin/settings put secure user_setup_complete 1 2>/dev/null || true
                    timeout 5 /system/bin/settings put system screen_brightness_mode 0 2>/dev/null || true
                    timeout 5 /system/bin/settings put system screen_brightness_adaptive_sleep 0 2>/dev/null || true
                    cur_sb="$(timeout 5 /system/bin/settings get system screen_brightness 2>/dev/null | tr -d "\r\n")"
                    case "$cur_sb" in
                        ""|*[!0-9]*)
                            timeout 5 /system/bin/settings put system screen_brightness 180 2>/dev/null || true
                            timeout 5 /system/bin/settings put system screen_brightness_float 0.7 2>/dev/null || true
                            ;;
                        *)
                            if [ "$cur_sb" -lt 30 ]; then
                                timeout 5 /system/bin/settings put system screen_brightness 180 2>/dev/null || true
                                timeout 5 /system/bin/settings put system screen_brightness_float 0.7 2>/dev/null || true
                            fi
                            ;;
                    esac
                    /system/bin/settings put system screen_off_timeout 1800000 2>/dev/null || true
                    if timeout 5 /system/bin/pm list packages com.miui.home 2>/dev/null | grep -qx "package:com.miui.home"; then
                        # Выдаём разрешение INPUT_CONSUMER; жесты включаем только при успехе, иначе защита от краш-лупа NavStubView
                        ic_rc=0
                        ic_out="$(timeout 5 /system/bin/pm grant com.miui.home android.permission.INPUT_CONSUMER 2>&1)" || ic_rc=$?
                        if [ "$ic_rc" -eq 0 ]; then
                            timeout 5 /system/bin/cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.gestural 2>/dev/null || true
                            timeout 5 /system/bin/settings put global force_fsg_nav_bar 1 2>/dev/null || true
                            timeout 5 /system/bin/settings put secure navigation_mode 2 2>/dev/null || true
                            echo "[activator] HyperOS: INPUT_CONSUMER выдан, жест-навигация включена"
                        else
                            timeout 5 /system/bin/cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.threebutton 2>/dev/null || timeout 5 /system/bin/cmd overlay disable com.android.internal.systemui.navbar.gestural 2>/dev/null || true
                            timeout 5 /system/bin/settings put global force_fsg_nav_bar 0 2>/dev/null || true
                            timeout 5 /system/bin/settings put secure navigation_mode 0 2>/dev/null || true
                            echo "[activator] ВНИМАНИЕ: HyperOS: не удалось выдать INPUT_CONSUMER (rc=${ic_rc}, ${ic_out:-empty}), оставлена кнопочная навигация"
                        fi
                        # Отключаем FallbackHome, чтобы окно «Just a sec...» не перекрывало рабочий стол HyperOS
                        timeout 5 /system/bin/pm disable --user 0 com.android.settings/.FallbackHome 2>/dev/null || true
                        timeout 5 /system/bin/cmd package set-home-activity com.miui.home/.launcher.Launcher 2>/dev/null || true
                        # Явно запускаем лаунчер, чтобы сразу заменить FallbackHome после настройки навигации
                        timeout 5 /system/bin/am start -n com.miui.home/.launcher.Launcher 2>/dev/null || true
                    else
                        /system/bin/cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.gestural 2>/dev/null || true
                        /system/bin/settings put secure navigation_mode 2 2>/dev/null || true
                    fi
                    if ! timeout 5 /system/bin/pm list packages com.realme.backtocoloros 2>/dev/null | grep -qx "package:com.realme.backtocoloros"; then
                        if [ -s /data/local/tmp/gsi_bin/BackToColorOS.apk ]; then
                            echo "[activator] BackToColorOS отсутствует, выполняем резервную установку..."
                            timeout 15 /system/bin/pm install -r --user 0 /data/local/tmp/gsi_bin/BackToColorOS.apk 2>&1 || true
                        else
                            echo "[activator] ВНИМАНИЕ: BackToColorOS отсутствует и APK не найден в /data/local/tmp/gsi_bin/"
                        fi
                    fi
                    /system/bin/settings put global adb_enabled 1 2>/dev/null || true
                    /system/bin/locksettings set-disabled true 2>/dev/null || true
                    /system/bin/wm dismiss-keyguard 2>/dev/null || true
                    /system/bin/input keyevent 224 2>/dev/null || true
                    /system/bin/input keyevent 82 2>/dev/null || true
                    /system/bin/am unlock-user 0 2>/dev/null || true
                    sleep 1
                    /system/bin/am start -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null || true
                    /system/bin/sm mount "emulated;0" 2>/dev/null || true
                    # Пробуждение экрана и снятие экрана блокировки сразу после активации Home
                    timeout 5 /system/bin/cmd power wakeup 2>/dev/null || timeout 5 /system/bin/input keyevent 224 2>/dev/null || true
                    timeout 5 /system/bin/settings put system screen_brightness_mode 0 2>/dev/null || true
                    timeout 5 /system/bin/wm dismiss-keyguard 2>/dev/null || true
                ' >> "$ACT_LOG" 2>&1 || true

                # Прямое восстановление подсветки в sysfs-узле хоста через find_backlight_dir
                HOST_BL_DIR="$(find_backlight_dir || true)"
                if [ -n "$HOST_BL_DIR" ] && [ -r "$HOST_BL_DIR/brightness" ] && [ -w "$HOST_BL_DIR/brightness" ]; then
                    max_bl="$(cat "$HOST_BL_DIR/max_brightness" 2>/dev/null | tr -d '\r\n' || echo 0)"
                    case "$max_bl" in
                        ''|*[!0-9]*) max_bl=0 ;;
                    esac
                    if [ "$max_bl" -ge 400 ]; then
                        low_bl="$((max_bl / 8))"
                        [ "$low_bl" -lt 200 ] && low_bl=200
                        target_bl="$((max_bl * 7 / 10))"
                    elif [ "$max_bl" -ge 16 ]; then
                        low_bl="$((max_bl / 8))"
                        target_bl="$((max_bl * 7 / 10))"
                    else
                        low_bl=200
                        target_bl=1800
                    fi
                    cur_bl="$(cat "$HOST_BL_DIR/brightness" 2>/dev/null | tr -d '\r\n' || echo 0)"
                    case "$cur_bl" in
                        ''|*[!0-9]*) cur_bl=0 ;;
                    esac
                    if [ "$cur_bl" -lt "$low_bl" ]; then
                        echo "$target_bl" > "$HOST_BL_DIR/brightness" 2>/dev/null || true
                        echo "$(date '+%F %T') [activator] Подсветка восстановлена ($HOST_BL_DIR): ${cur_bl} -> ${target_bl} (max=${max_bl}, low=${low_bl})" >> "$ACT_LOG"
                    fi
                fi
                echo "$(date '+%F %T') [activator] Готово: Home активирован! Собираем снимок UI-диагностики..." >> "$ACT_LOG"

                # Спустя 10 секунд сохраняем снимок окон, подсветки, процессов и свежих ошибок SystemUI/Launcher
                sleep 10
                if [ -f "$STAGE_DIR/guest_data/local/tmp/gsi_bridge.log" ]; then
                    cp -f "$STAGE_DIR/guest_data/local/tmp/gsi_bridge.log" /data/local/tmp/gsi_bridge.log 2>/dev/null || true
                    chmod 644 /data/local/tmp/gsi_bridge.log 2>/dev/null || true
                fi
                {
                    echo "=== $(date '+%F %T') HOME DIAGNOSTICS ==="
                    if [ -n "${BL_DIR:-}" ] && [ -d "$BL_DIR" ]; then
                        echo "Backlight ($BL_DIR): $(cat "$BL_DIR/brightness" 2>/dev/null || echo N/A) / $(cat "$BL_DIR/max_brightness" 2>/dev/null || echo N/A)"
                    else
                        echo "Backlight: N/A"
                    fi
                    echo "--- Key processes ---"
                    ps -A 2>/dev/null | grep -E 'zygote|system_server|surfaceflinger|systemui|launcher|trebuchet|nexuslauncher|miui\.home|bbk\.launcher|flyme\.launcher|nothing|settings|installd|binder_bridge|lmkd_stub' || true
                    echo "--- Focused windows ---"
                    timeout 5 "$BB" nsenter -t "$SS_PID" -m /system/bin/dumpsys window windows 2>/dev/null | grep -E 'Window #|mCurrentFocus|mFocusedApp|mStatusBar|isOnScreen|mViewVisibility' | head -n 60 || true
                    echo "--- Recent crashes / ActivityManager / SystemUI ---"
                    logcat -d -v time AndroidRuntime:E SystemUI:W ActivityManager:I WindowManager:W '*:E' ArtService:S Parcel:S SurfaceFlinger:S AudioSystem:S AudioSystem-JNI:S ANDR-PERF-LM:S bms_heating:S HWCLightSensor:S RadioServiceIndication:S horae:S qsap_server:S BTAudioLeAudioAIDL:S 2>/dev/null | tail -n 120 || true
                    echo "--- Network diagnostics (read-only) ---"
                    timeout 5 ip addr show wlan0 2>/dev/null || true
                    timeout 5 ip route show table all 2>/dev/null | head -n 40 || true
                    timeout 5 ip rule show 2>/dev/null | head -n 40 || true
                    ls -l /dev/socket/dnsproxyd /dev/socket/fwmarkd 2>/dev/null || true
                    echo "net.dns1=$(timeout 5 getprop net.dns1 2>/dev/null || true)"
                    echo "net.dns2=$(timeout 5 getprop net.dns2 2>/dev/null || true)"
                    echo "captive_portal_mode=$(timeout 5 "$BB" nsenter -t "$SS_PID" -m /system/bin/sh -c 'if [ -s /data/local/tmp/gsi_classpath.rc ]; then while read -r kw k v; do [ "$kw" = "export" ] && [ -n "$k" ] && [ -n "$v" ] && export "$k=$v"; done < /data/local/tmp/gsi_classpath.rc; fi; /system/bin/settings get global captive_portal_mode' 2>/dev/null || timeout 5 settings get global captive_portal_mode 2>/dev/null || true)"
                    echo "--- Connectivity service ---"
                    (timeout 5 "$BB" nsenter -t "$SS_PID" -m /system/bin/dumpsys connectivity 2>/dev/null || timeout 5 dumpsys connectivity 2>/dev/null || true) | head -n 60 || true
                    echo "--- Navigation / Brightness / BackToColorOS ---"
                    timeout 10 "$BB" nsenter -t "$SS_PID" -m /system/bin/sh -c '
                        [ -f /data/local/tmp/gsi_bridge_ready ] || exit 1
                        [ -z "$(ls -A /dev/block 2>/dev/null)" ] || exit 1
                        if [ -s /data/local/tmp/gsi_classpath.rc ]; then
                            while read -r kw k v; do
                                [ "$kw" = "export" ] && [ -n "$k" ] && [ -n "$v" ] && export "$k=$v"
                            done < /data/local/tmp/gsi_classpath.rc
                        fi
                        echo "force_fsg_nav_bar=$(timeout 5 /system/bin/settings get global force_fsg_nav_bar 2>/dev/null || true)"
                        echo "navigation_mode=$(timeout 5 /system/bin/settings get secure navigation_mode 2>/dev/null || true)"
                        echo "screen_brightness_mode=$(timeout 5 /system/bin/settings get system screen_brightness_mode 2>/dev/null || true)"
                        echo "screen_brightness_adaptive_sleep=$(timeout 5 /system/bin/settings get system screen_brightness_adaptive_sleep 2>/dev/null || true)"
                        echo "screen_brightness=$(timeout 5 /system/bin/settings get system screen_brightness 2>/dev/null || true)"
                        echo "screen_brightness_float=$(timeout 5 /system/bin/settings get system screen_brightness_float 2>/dev/null || true)"
                        echo "pkg_backtocoloros=$(timeout 5 /system/bin/pm list packages com.realme.backtocoloros 2>/dev/null || true)"
                        echo "resolve_backtocoloros=$(timeout 5 /system/bin/pm resolve-activity --brief com.realme.backtocoloros 2>/dev/null || true)"
                        echo "miui_home_perm=$(timeout 5 /system/bin/dumpsys package com.miui.home 2>/dev/null | grep -E "INPUT_CONSUMER|pkgFlags" | head -n 10 || true)"
                        echo "--- Display brightness state ---"
                        timeout 5 /system/bin/dumpsys display 2>/dev/null | grep -E "mScreenBrightness|mBrightnessState|mActualBrightness|mDisplayBrightnessController" | head -n 20 || true
                    ' 2>/dev/null || true
                } > "$DIAG_LOG" 2>&1

                # Останавливаем фоновый сбор boot logcat после снимка
                if [ -f "$BOOT_LOGCAT_PID" ]; then
                    bl_pid="$(cat "$BOOT_LOGCAT_PID" 2>/dev/null | tr -d '\r\n' || true)"
                    [ -n "$bl_pid" ] && kill -TERM "$bl_pid" 2>/dev/null || true
                    rm -f "$BOOT_LOGCAT_PID"
                fi
                # Лёгкий ограниченный вотчер крашей (клавиатура, SystemUI, WM, AndroidRuntime)
                if command -v logcat >/dev/null 2>&1; then
                    rm -f /data/local/tmp/gsi_crash_log.txt /data/local/tmp/gsi_crash_log.txt.1 2>/dev/null || true
                    : > /data/local/tmp/gsi_crash_log.txt 2>/dev/null || true
                    chmod 644 /data/local/tmp/gsi_crash_log.txt 2>/dev/null || true
                    logcat -v time -r 1024 -n 1 -f /data/local/tmp/gsi_crash_log.txt \
                        AndroidRuntime:E libc:F DEBUG:F art:F \
                        'InputMethod*:W' InputMethodManagerService:W \
                        SystemUI:E WindowManager:E '*:F' \
                        </dev/null >/dev/null 2>&1 &
                    echo "$!" > "$BOOT_LOGCAT_PID"
                fi
                exit 0
            fi
        fi
    done
    if [ -f "$STAGE_DIR/guest_data/local/tmp/gsi_bridge.log" ]; then
        cp -f "$STAGE_DIR/guest_data/local/tmp/gsi_bridge.log" /data/local/tmp/gsi_bridge.log 2>/dev/null || true
        chmod 644 /data/local/tmp/gsi_bridge.log 2>/dev/null || true
    fi
    echo "$(date '+%F %T') [activator] Таймаут ожидания WindowManager (240 с). Проверьте $BOOT_LOGCAT_FILE." >> "$ACT_LOG"
) </dev/null >/dev/null 2>&1 &
echo "$!" > "$ACTIVATOR_PID_FILE"

sw_log "=== Переключение инициировано. Аварийный выход: VolUp + VolDown на 3 сек ==="
