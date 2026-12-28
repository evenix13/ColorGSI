#!/system/bin/sh
# Общий модуль проверок безопасности (Pre-flight Guardrails) для realme 15 Pro 5G (ColorOS 17)
# Используется всеми скриптами подготовки и запуска GSI, а также UI-индикаторами приложения.

STAGE_DIR="/data/local/tmp/gsi_stage"
ROOTFS_DIR="$STAGE_DIR/rootfs"
GUEST_DATA_DIR="$STAGE_DIR/guest_data"
FLAGS_DIR="$STAGE_DIR/flags"
LOCK_BACKUP_DIR="$STAGE_DIR/lockstate_backup"
LOG_FILE="/data/local/tmp/gsi_switcher.log"

MIN_FREE_KB=20971520   # Минимум 20 ГБ свободного места в /data
MIN_BATT_PCT=30        # Минимальный заряд батареи 30%
MAX_BATT_TEMP=420      # Максимальная температура батареи 42.0 C (в десятых долях градуса)

# Поиск доступного бинарника busybox (KernelSU / Magisk / system)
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

# Вывод сообщения в stdout и общий лог
pf_log() {
    msg="[preflight] $*"
    echo "$msg"
    if [ -d /data/local/tmp ] && [ -w /data/local/tmp ]; then
        echo "$(date '+%F %T' 2>/dev/null || echo 'TIME') $msg" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

# Проверка 1: права root (uid=0) и наличие базовых утилит контейнеризации
check_root_and_tools() {
    if [ "$(id -u)" != "0" ]; then
        pf_log "ОШИБКА: требуются права root (uid=0), текущий uid=$(id -u)."
        return 1
    fi

    BB="$(find_busybox || true)"
    if [ -z "$BB" ]; then
        pf_log "ОШИБКА: утилита busybox не найдена (/data/adb/ksu/bin/busybox и др.)."
        return 1
    fi
    export BB

    if ! command -v mount >/dev/null 2>&1 && ! "$BB" mount --help >/dev/null 2>&1; then
        pf_log "ОШИБКА: утилита mount недоступна."
        return 1
    fi
    if ! command -v unshare >/dev/null 2>&1 && ! "$BB" unshare --help >/dev/null 2>&1; then
        pf_log "ОШИБКА: утилита unshare недоступна."
        return 1
    fi
    if ! command -v pivot_root >/dev/null 2>&1 && ! "$BB" pivot_root --help >/dev/null 2>&1; then
        pf_log "ОШИБКА: утилита pivot_root недоступна."
        return 1
    fi

    pf_log "OK: uid=0, busybox=$BB, mount/unshare/pivot_root доступны."
    return 0
}

# Проверка 2: перевод SELinux в Permissive и диагностика защитных модулей Oplus
check_and_set_selinux() {
    mode="$(getenforce 2>/dev/null || echo Unknown)"
    if [ "$mode" != "Permissive" ]; then
        setenforce 0 2>/dev/null || true
        mode="$(getenforce 2>/dev/null || echo Unknown)"
    fi

    if [ "$mode" != "Permissive" ]; then
        pf_log "ОШИБКА: не удалось перевести SELinux в Permissive (текущий режим: $mode)."
        pf_log "Диагностика модулей защиты Oplus (lsmod):"
        lsmod 2>/dev/null | grep -iE "oplus_secure|guard|selinux|protect" || pf_log "  (модули не обнаружены в lsmod)"
        pf_log "Подсказка: выгрузите или обойдите oplus_secure_guard_new через KernelSU/SukiSU перед запуском."
        return 1
    fi

    pf_log "OK: SELinux находится в режиме Permissive."
    return 0
}

# Проверка 3: жёсткая проверка отключения защищённой блокировки экрана ColorOS (защита ключей userdata)
# ВАЖНО: на ColorOS 17 в режиме «Свайп» (без пароля/PIN) `locksettings get-disabled` возвращает false,
# поэтому проверяем именно наличие PIN, пароля, графического ключа и биометрии, а не сам экран свайпа.
LOCK_FAIL_REASON=""
check_lockscreen_disabled() {
    LOCK_FAIL_REASON=""

    # Метод 0: убедиться, что ColorOS загрузилась полностью (User 0 CE разблокирован, не Direct Boot)
    ce_ok="$(getprop sys.user.0.ce_available 2>/dev/null | tr -d '\r\n' || true)"
    if [ "$ce_ok" != "true" ]; then
        LOCK_FAIL_REASON="User 0 CE не разблокирован (Direct Boot: ce_available=${ce_ok:-empty})"
        pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON"
        return 1
    fi

    # Метод A: проверка сложности пароля через locksettings (0 / NONE = защиты нет)
    if command -v locksettings >/dev/null 2>&1; then
        comp="$(locksettings get-password-complexity --user 0 2>/dev/null | tr -d '\r\n' || true)"
        case "$comp" in
            ""|*"NONE"*|"0"|*" 0"|*"unknown"*|*"Unknown"*|*"Error"*|*"Exception"*)
                ;;
            *)
                if echo "$comp" | grep -qiE "LOW|MEDIUM|HIGH|65536|196608|327680"; then
                    LOCK_FAIL_REASON="Активен PIN/пароль/ключ (complexity=$comp)"
                    pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON"
                    pf_log "Отключите PIN, пароль, графический ключ и биометрию в настройках ColorOS!"
                    return 1
                fi
                ;;
        esac
    fi

    # Метод B: проверка KeyguardSecure в WindowManager policy
    if dumpsys window policy 2>/dev/null | grep -qE "isKeyguardSecure=true|mKeyguardSecure=true"; then
        LOCK_FAIL_REASON="Активна защита экрана (KeyguardSecure=true)"
        pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON"
        pf_log "Снимите PIN/пароль/графический ключ в ColorOS и повторите проверку."
        return 1
    fi

    # Метод C: проверка dumpsys trust (deviceSecure / hasCredential)
    if dumpsys trust 2>/dev/null | grep -qE "isDeviceSecure=true|hasCredential=true|deviceLocked=1"; then
        LOCK_FAIL_REASON="Обнаружена активная блокировка (dumpsys trust)"
        pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON"
        pf_log "Жёсткий запрет запуска для защиты ключей шифрования userdata!"
        return 1
    fi

    # Метод D: проверка базы locksettings.db (0 = Нет, 65536 = Свайп без защиты, >= 131072 = PIN/пароль/ключ)
    if [ -f /data/system/locksettings.db ] && command -v sqlite3 >/dev/null 2>&1; then
        pw_type="$(sqlite3 /data/system/locksettings.db "SELECT value FROM locksettings WHERE name='lockscreen.password_type' AND user=0;" 2>/dev/null | tr -d '\r\n' || true)"
        case "$pw_type" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$pw_type" -ge 131072 ]; then
                    LOCK_FAIL_REASON="Активен PIN/пароль в locksettings.db ($pw_type)"
                    pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON"
                    return 1
                fi
                ;;
        esac
    fi

    # Метод E: проверка зарегистрированных отпечатков пальцев
    if dumpsys fingerprint 2>/dev/null | grep -qE "enrolled=[1-9]|mEnrolledFingerprints.*size=[1-9]"; then
        LOCK_FAIL_REASON="Есть зарегистрированный отпечаток пальца"
        pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON. Удалите отпечатки в ColorOS."
        return 1
    fi

    # Метод F: проверка разблокировки по лицу
    if dumpsys face 2>/dev/null | grep -qE "enrolled=[1-9]|mEnrolledFaces.*size=[1-9]"; then
        LOCK_FAIL_REASON="Включена разблокировка по лицу"
        pf_log "ОШИБКА БЕЗОПАСНОСТИ: $LOCK_FAIL_REASON. Отключите Face Unlock в ColorOS."
        return 1
    fi

    pf_log "OK: защищённая блокировка ColorOS отключена (PIN/пароль/ключ/биометрия отсутствуют)."
    return 0
}

# Проверка 4: активация строгого режима изоляции данных гостя по умолчанию
ensure_isolation_flag() {
    mkdir -p "$FLAGS_DIR"
    chmod 700 "$STAGE_DIR" "$FLAGS_DIR" 2>/dev/null || true
    if [ ! -f "$FLAGS_DIR/isolate_guest" ]; then
        printf '1\n' > "$FLAGS_DIR/isolate_guest"
    fi
    pf_log "OK: строгий режим изоляции гостевых данных активен ($FLAGS_DIR/isolate_guest)."
    return 0
}

# Проверка 5: свободное место в /data (>= 20 ГБ), заряд батареи (>= 30%), температура (< 42 C)
check_resources() {
    # Свободное место в /data в килобайтах (устойчиво к переносу длинного имени устройства)
    free_kb="$(df -Pk /data 2>/dev/null | awk 'NR==2 {print $4}' | tr -d '\r\n' || true)"
    [ -n "$free_kb" ] || free_kb="$(df -k /data 2>/dev/null | awk 'END {print $(NF-2)}' | tr -d '\r\n' || echo 0)"
    case "$free_kb" in
        ''|*[!0-9]*) free_kb=0 ;;
    esac
    free_gb="$((free_kb / 1048576))"
    if [ "$free_kb" -lt "$MIN_FREE_KB" ]; then
        pf_log "ОШИБКА: недостаточно места в /data (доступно ${free_gb} ГБ, требуется минимум 20 ГБ)."
        return 1
    fi

    # Заряд и температура батареи из sysfs (или dumpsys battery в качестве резерва)
    batt_pct=""
    batt_temp=""
    for bdir in /sys/class/power_supply/battery /sys/class/power_supply/bms; do
        if [ -r "$bdir/capacity" ] && [ -z "$batt_pct" ]; then
            batt_pct="$(cat "$bdir/capacity" 2>/dev/null | tr -d '\r\n' || true)"
        fi
        if [ -r "$bdir/temp" ] && [ -z "$batt_temp" ]; then
            batt_temp="$(cat "$bdir/temp" 2>/dev/null | tr -d '\r\n' || true)"
        fi
    done

    if [ -z "$batt_pct" ] || [ -z "$batt_temp" ]; then
        batt_dump="$(dumpsys battery 2>/dev/null || true)"
        [ -z "$batt_pct" ] && batt_pct="$(echo "$batt_dump" | awk '/level:/ {print $2; exit}' | tr -d '\r\n')"
        [ -z "$batt_temp" ] && batt_temp="$(echo "$batt_dump" | awk '/temperature:/ {print $2; exit}' | tr -d '\r\n')"
    fi

    case "$batt_pct" in
        ''|*[!0-9]*)
            pf_log "ОШИБКА: не удалось прочитать уровень заряда батареи."
            return 1
            ;;
    esac
    case "$batt_temp" in
        ''|*[!0-9-]*)
            pf_log "ОШИБКА: не удалось прочитать температуру батареи."
            return 1
            ;;
    esac

    if [ "$batt_pct" -lt "$MIN_BATT_PCT" ]; then
        pf_log "ОШИБКА: низкий заряд батареи (${batt_pct}%, требуется не ниже ${MIN_BATT_PCT}%)."
        return 1
    fi
    if [ "$batt_temp" -ge "$MAX_BATT_TEMP" ]; then
        temp_whole="$((batt_temp / 10))"
        temp_frac="$((batt_temp % 10))"
        pf_log "ОШИБКА: высокая температура батареи (${temp_whole}.${temp_frac} C, лимит < 42.0 C)."
        return 1
    fi

    temp_whole="$((batt_temp / 10))"
    temp_frac="$((batt_temp % 10))"
    pf_log "OK: /data свободно ${free_gb} ГБ, батарея ${batt_pct}%, температура ${temp_whole}.${temp_frac} C."
    return 0
}

# Фиксация контрольной суммы locksettings.db хоста (ТОЛЬКО для read-only аудита текущей сессии).
# ВАЖНО: НИКОГДА не сохраняем и не откатываем бинарную копию locksettings.db — откат устаревшего
# снимка после смены spblob ломает расшифровку User 0 CE (Direct Boot). Защита обеспечивается
# жёсткой изоляцией binder_bridge + приватным /data гостя.
backup_host_lockstate() {
    rm -rf "$LOCK_BACKUP_DIR"
    mkdir -p "$LOCK_BACKUP_DIR"
    chmod 700 "$LOCK_BACKUP_DIR"
    if [ -f /data/system/locksettings.db ]; then
        sha256sum /data/system/locksettings.db 2>/dev/null | awk '{print $1}' > "$LOCK_BACKUP_DIR/locksettings.sha256" || true
    fi
    date '+%F %T' > "$LOCK_BACKUP_DIR/session_started"
    pf_log "OK: зафиксирована контрольная сумма locksettings.db хоста (только аудит, без перезаписи)."
    return 0
}

# Режим быстрого статуса для UI-индикаторов Android-приложения (формат KEY=STATUS|DETAIL)
print_ui_status() {
    # 1. Root & tools
    if [ "$(id -u)" = "0" ] && [ -n "$(find_busybox || true)" ]; then
        echo "ROOT=OK|uid=0, busybox найден"
    else
        echo "ROOT=FAIL|Нет root или busybox"
    fi

    # 2. SELinux (без принудительного переключения в режиме пассивного статуса)
    se="$(getenforce 2>/dev/null || echo Unknown)"
    if [ "$se" = "Permissive" ]; then
        echo "SELINUX=OK|Permissive"
    else
        echo "SELINUX=WARN|${se} (переключится при запуске)"
    fi

    # 3. Блокировка экрана
    if check_lockscreen_disabled >/dev/null 2>&1; then
        echo "LOCK=OK|Отключена (без PIN/пароля)"
    else
        echo "LOCK=FAIL|${LOCK_FAIL_REASON:-Активна! Отключите PIN/пароль}"
    fi

    # 4. Место на диске (/data >= 20 ГБ)
    free_kb="$(df -Pk /data 2>/dev/null | awk 'NR==2 {print $4}' | tr -d '\r\n' || true)"
    [ -n "$free_kb" ] || free_kb="$(df -k /data 2>/dev/null | awk 'END {print $(NF-2)}' | tr -d '\r\n' || echo 0)"
    case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
    free_gb="$((free_kb / 1048576))"
    if [ "$free_kb" -ge "$MIN_FREE_KB" ]; then
        echo "DISK=OK|${free_gb} ГБ свободно"
    else
        echo "DISK=FAIL|${free_gb} ГБ (< 20 ГБ)"
    fi

    # 5. Батарея (>= 30%, < 42 C)
    batt_pct="$(cat /sys/class/power_supply/battery/capacity 2>/dev/null | tr -d '\r\n' || true)"
    batt_temp="$(cat /sys/class/power_supply/battery/temp 2>/dev/null | tr -d '\r\n' || true)"
    if [ -z "$batt_pct" ]; then
        batt_pct="$(dumpsys battery 2>/dev/null | awk '/level:/ {print $2; exit}' | tr -d '\r\n')"
    fi
    if [ -z "$batt_temp" ]; then
        batt_temp="$(dumpsys battery 2>/dev/null | awk '/temperature:/ {print $2; exit}' | tr -d '\r\n')"
    fi
    case "$batt_pct" in ''|*[!0-9]*) batt_pct=0 ;; esac
    case "$batt_temp" in ''|*[!0-9-]*) batt_temp=999 ;; esac
    tw="$((batt_temp / 10))"
    tf="$((batt_temp % 10))"
    if [ "$batt_pct" -ge "$MIN_BATT_PCT" ] && [ "$batt_temp" -lt "$MAX_BATT_TEMP" ]; then
        echo "BATTERY=OK|${batt_pct}%, ${tw}.${tf}°C"
    else
        echo "BATTERY=FAIL|${batt_pct}%, ${tw}.${tf}°C"
    fi
}

# Полная обязательная проверка перед переключением в GSI
run_full_preflight() {
    pf_log "=== Запуск обязательных проверок безопасности (Pre-flight Guardrails) ==="
    check_root_and_tools || return 1
    check_lockscreen_disabled || return 1
    check_resources || return 1
    check_and_set_selinux || return 1
    ensure_isolation_flag || return 1
    pf_log "=== Все проверки безопасности пройдены успешно ==="
    return 0
}

# Прямой запуск скрипта (например, из Android-приложения)
if [ "${0##*/}" = "preflight_guard.sh" ]; then
    case "${1:-full}" in
        status) print_ui_status ;;
        full)   run_full_preflight ;;
        lock)   check_lockscreen_disabled ;;
        *)
            echo "Использование: $0 [status|full|lock]" >&2
            exit 2
            ;;
    esac
fi
