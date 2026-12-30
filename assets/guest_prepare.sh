#!/system/bin/sh
# Этап 2. Подготовка userspace-контейнера GSI в /data/local/tmp/gsi_stage
# Разворачивает raw system.img (ARM64 A/B), извлекает APEX-образы гостевого GSI,
# настраивает изолированный /data, SELinux-метки, idmap2 и вспомогательные скрипты.

set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
. "$SCRIPT_DIR/preflight_guard.sh"

GSI_IMG="${1:-}"
BIN_DIR="$STAGE_DIR/bin"
OVERLAY_DIR="$STAGE_DIR/overlays"
APEX_DIR="$STAGE_DIR/apex_payloads"

if [ -z "$GSI_IMG" ]; then
    echo "Использование: $0 /путь/к/system.img" >&2
    exit 2
fi

if [ ! -f "$GSI_IMG" ]; then
    echo "[prepare] ОШИБКА: файл образа GSI не найден: $GSI_IMG" >&2
    exit 1
fi

echo "=== Этап 2: Подготовка контейнера GSI для realme 15 Pro 5G ==="
echo "[prepare] Образ GSI: $GSI_IMG"

# Обязательные pre-flight проверки перед любыми операциями с контейнером
run_full_preflight

# Проверка формата образа (Android sparse image magic 0xed26ff3a требует распаковки в raw)
MAGIC="$("$BB" od -An -tx1 -N4 "$GSI_IMG" 2>/dev/null | tr -d ' \r\n' || true)"
if [ "$MAGIC" = "3aff26ed" ]; then
    echo "[prepare] Обнаружен sparse-образ Android. Конвертируем в raw..."
    RAW_IMG="$STAGE_DIR/system_raw.img"
    SIMG_BIN=""
    if [ -x "$SCRIPT_DIR/simg2img" ]; then
        SIMG_BIN="$SCRIPT_DIR/simg2img"
    elif command -v simg2img >/dev/null 2>&1; then
        SIMG_BIN="$(command -v simg2img)"
    fi
    if [ -n "$SIMG_BIN" ]; then
        "$SIMG_BIN" "$GSI_IMG" "$RAW_IMG"
        GSI_IMG="$RAW_IMG"
        echo "[prepare] Sparse-образ успешно конвертирован ($SIMG_BIN): $GSI_IMG"
    else
        echo "[prepare] ОШИБКА: передан sparse-образ, а simg2img отсутствует. Распакуйте system.img в raw-формат." >&2
        exit 1
    fi
fi

# Создание структуры каталогов контейнера строго внутри /data/local/tmp/gsi_stage
echo "[prepare] Создание каталогов контейнера в $STAGE_DIR..."
mkdir -p "$ROOTFS_DIR" "$GUEST_DATA_DIR" "$BIN_DIR" "$OVERLAY_DIR" "$APEX_DIR" "$FLAGS_DIR"
chmod 755 "$STAGE_DIR" "$BIN_DIR" "$OVERLAY_DIR" "$APEX_DIR"
printf '%s\n' "$GSI_IMG" > "$FLAGS_DIR/gsi_image_path"

# Отключение watchdog/softlockup panic на время тяжёлого монтирования и старта APEX (сбрасывается ребутом)
echo 0 > /proc/sys/kernel/watchdog 2>/dev/null || true
echo 0 > /proc/sys/kernel/softlockup_panic 2>/dev/null || true
echo 0 > /proc/sys/kernel/hung_task_panic 2>/dev/null || true
echo 0 > /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null || true

# Размонтирование старого rootfs при повторной подготовке
if mount | grep -q " $ROOTFS_DIR "; then
    echo "[prepare] Обнаружена предыдущая точка монтирования $ROOTFS_DIR, очищаем..."
    "$SCRIPT_DIR/return_to_coloros.sh" --unmount-only 2>/dev/null || "$BB" umount -l "$ROOTFS_DIR" 2>/dev/null || true
fi

# Монтирование raw-образа GSI (ARM64 A/B) в rootfs контейнера
echo "[prepare] Монтирование образа GSI в $ROOTFS_DIR..."
if ! "$BB" mount -o loop,ro "$GSI_IMG" "$ROOTFS_DIR" 2>/dev/null; then
    if ! mount -t ext4 -o loop,ro "$GSI_IMG" "$ROOTFS_DIR" 2>/dev/null; then
        mount -t erofs -o loop,ro "$GSI_IMG" "$ROOTFS_DIR"
    fi
fi

# Проверка структуры ARM64 A/B (system-as-root)
if [ ! -x "$ROOTFS_DIR/system/bin/app_process64" ]; then
    echo "[prepare] ОШИБКА: в образе не найден /system/bin/app_process64. Убедитесь, что это ARM64 A/B GSI." >&2
    "$BB" umount -l "$ROOTFS_DIR" 2>/dev/null || true
    exit 1
fi
echo "[prepare] OK: обнаружен ARM64 A/B rootfs (app_process64 присутствует)."

# Извлечение собственных APEX-образов (ART, runtime, i18n, permission, wifi и др.) из GSI
# Критично для совместимости GSI Android 15/16/17 поверх хостового ColorOS 17 (SDK 37)!
echo "[prepare] Извлечение APEX-модулей из образа GSI в $APEX_DIR..."
IMG_SIG="${GSI_IMG}:$(stat -c %s "$GSI_IMG" 2>/dev/null || echo 0)"
APEX_SIG="v3:${GSI_IMG}:$(stat -c %s "$GSI_IMG" 2>/dev/null || echo 0):$(stat -c %Y "$GSI_IMG" 2>/dev/null || echo 0)"
OLD_SIG="$(cat "$APEX_DIR/.source_img" 2>/dev/null || true)"
if [ "$APEX_SIG" != "$OLD_SIG" ]; then
    rm -f "$APEX_DIR"/*.img "$APEX_DIR"/temp_*.apex 2>/dev/null || true
    printf '%s\n' "$APEX_SIG" > "$APEX_DIR/.source_img"
fi

UNZIP_CMD=""
if "$BB" unzip -h >/dev/null 2>&1; then
    UNZIP_CMD="$BB unzip"
elif command -v unzip >/dev/null 2>&1; then
    UNZIP_CMD="unzip"
fi

extract_apex_payload() {
    short_name="$1"
    target_apex="com.android.${short_name}"
    out_img="$APEX_DIR/${target_apex}.img"
    [ -s "$out_img" ] && return 0

    src_file=""
    for ap_dir in "$ROOTFS_DIR/system/apex" "$ROOTFS_DIR/system/system_ext/apex" "$ROOTFS_DIR/system/product/apex"; do
        [ -d "$ap_dir" ] || continue
        for prefix in com.android com.google.android; do
            for cand in \
                "$ap_dir/${prefix}.${short_name}.capex" \
                "$ap_dir/${prefix}.${short_name}.release.capex" \
                "$ap_dir/${prefix}.${short_name}_compressed.capex" \
                "$ap_dir/${prefix}.${short_name}"@*.capex \
                "$ap_dir/${prefix}.${short_name}.apex" \
                "$ap_dir/${prefix}.${short_name}.release.apex" \
                "$ap_dir/${prefix}.${short_name}_compressed.apex" \
                "$ap_dir/${prefix}.${short_name}"@*.apex; do
                if [ -f "$cand" ]; then
                    src_file="$cand"
                    break 3
                fi
            done
        done
    done

    if [ -n "$src_file" ]; then
        case "$src_file" in
            *.capex|*_compressed.apex)
                ;;
            *)
                $UNZIP_CMD -p "$src_file" apex_payload.img > "$out_img" 2>/dev/null || true
                ;;
        esac
        if [ ! -s "$out_img" ]; then
            tmp_apex="$APEX_DIR/temp_${short_name}.apex"
            if $UNZIP_CMD -p "$src_file" original_apex > "$tmp_apex" 2>/dev/null && [ -s "$tmp_apex" ]; then
                $UNZIP_CMD -p "$tmp_apex" apex_payload.img > "$out_img" 2>/dev/null || true
            fi
            rm -f "$tmp_apex"
        fi
    fi

    if [ -s "$out_img" ]; then
        APEX_OK=$((APEX_OK + 1))
    else
        rm -f "$out_img"
    fi
}

extract_oem_apexes() {
    for ap_dir in "$ROOTFS_DIR/system/apex" "$ROOTFS_DIR/system/system_ext/apex" "$ROOTFS_DIR/system/product/apex"; do
        [ -d "$ap_dir" ] || continue
        for ap_file in "$ap_dir"/com.xiaomi.*.apex "$ap_dir"/com.xiaomi.*.capex \
                       "$ap_dir"/com.miui.*.apex "$ap_dir"/com.miui.*.capex \
                       "$ap_dir"/com.mi.*.apex "$ap_dir"/com.mi.*.capex \
                       "$ap_dir"/com.hyper.*.apex "$ap_dir"/com.hyper.*.capex \
                       "$ap_dir"/com.redmi.*.apex "$ap_dir"/com.redmi.*.capex \
                       "$ap_dir"/com.vivo.*.apex "$ap_dir"/com.vivo.*.capex \
                       "$ap_dir"/com.nothing.*.apex "$ap_dir"/com.nothing.*.capex \
                       "$ap_dir"/com.meizu.*.apex "$ap_dir"/com.meizu.*.capex \
                       "$ap_dir"/com.oplus.*.apex "$ap_dir"/com.oplus.*.capex \
                       "$ap_dir"/com.oneplus.*.apex "$ap_dir"/com.oneplus.*.capex \
                       "$ap_dir"/com.oppo.*.apex "$ap_dir"/com.oppo.*.capex \
                       "$ap_dir"/com.nubia.*.apex "$ap_dir"/com.nubia.*.capex \
                       "$ap_dir"/com.zte.*.apex "$ap_dir"/com.zte.*.capex \
                       "$ap_dir"/com.motorola.*.apex "$ap_dir"/com.motorola.*.capex; do
            [ -f "$ap_file" ] || continue
            bname="$(basename "$ap_file")"
            aname="${bname%.capex}"
            aname="${aname%.apex}"
            aname="${aname%%@*}"
            aname="${aname%_compressed}"
            out_img="$APEX_DIR/${aname}.img"
            [ -s "$out_img" ] && continue
            case "$ap_file" in
                *.capex|*_compressed.apex)
                    ;;
                *)
                    $UNZIP_CMD -p "$ap_file" apex_payload.img > "$out_img" 2>/dev/null || true
                    ;;
            esac
            if [ ! -s "$out_img" ]; then
                tmp_apex="$APEX_DIR/temp_${aname}.apex"
                if $UNZIP_CMD -p "$ap_file" original_apex > "$tmp_apex" 2>/dev/null && [ -s "$tmp_apex" ]; then
                    $UNZIP_CMD -p "$tmp_apex" apex_payload.img > "$out_img" 2>/dev/null || true
                fi
                rm -f "$tmp_apex"
            fi
            if [ -s "$out_img" ]; then
                APEX_OK=$((APEX_OK + 1))
            else
                rm -f "$out_img"
            fi
        done
    done
}

APEX_OK=0
if [ -n "$UNZIP_CMD" ] && [ -d "$ROOTFS_DIR/system/apex" ]; then
    for mod in \
        art i18n runtime sdkext conscrypt tzdata \
        nfcservices nfc tethering crashrecovery cellbroadcast extservices \
        permission wifi appsearch mediaprovider adservices rkpd \
        healthfitness ondevicepersonalization configinfrastructure bt btservices \
        media media.swcodec media.extractor os.statsd profiling scheduling uwb \
        devicelock telephonycore ipsec resolv neuralnetworks adbd compos vndk.current; do
        extract_apex_payload "$mod"
    done
    extract_oem_apexes
    echo "[prepare] OK: подготовлено $APEX_OK гостевых APEX-модулей (ART/Runtime/Framework/OEM)."
else
    echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: unzip или /system/apex недоступны, будут использованы APEX хоста."
fi

# Подготовка изолированной файловой системы гостевого /data (защита хостового /data)
# При смене образа GSI или версии изоляции очищаем старый guest_data, чтобы не было конфликта UID/БД.
DATA_SIG="v2_isolated:${IMG_SIG}"
OLD_DATA_SIG="$(cat "$GUEST_DATA_DIR/.data_sig" 2>/dev/null || true)"
if [ "$DATA_SIG" != "$OLD_DATA_SIG" ]; then
    echo "[prepare] Обнаружена новая версия изоляции или другой образ GSI — пересоздаём чистый $GUEST_DATA_DIR..."
    rm -rf "$GUEST_DATA_DIR"
    mkdir -p "$GUEST_DATA_DIR"
    printf '%s\n' "$DATA_SIG" > "$GUEST_DATA_DIR/.data_sig"
fi

echo "[prepare] Настройка изолированного гостевого /data в $GUEST_DATA_DIR..."
for d in \
    adb anr apex app app-asec app-ephemeral app-lib app-private app-staging \
    backup bbkcore cache dalvik-cache/arm64 flyme incremental local/tmp \
    media/0/Android/data media/0/Android/obb media/0/Android/media \
    media/0/DCIM media/0/Download media/0/Documents media/0/Pictures/Screenshots \
    misc/adb misc/apexdata misc/apexdata/com.android.tethering/netstats misc/bluedroid misc/bluetooth misc/credstore misc/flyme \
    misc/gatekeeper misc/installd misc/keystore misc/miui misc/net misc/nothing \
    misc/profiles/cur/0 misc/profiles/ref/0 misc/shared_relro misc/systemkeys misc/user/0 misc/vivo misc/vold misc/wifi \
    misc_ce/0 misc_de/0 miui property resource-cache rollback ss \
    system/theme system/theme_magic system/users/0 system_ce/0 system_de/0/spblob \
    tombstones user user/0 user_de/0 vcode vendor/hardware vendor_ce/0 vendor_de/0; do
    mkdir -p "$GUEST_DATA_DIR/$d"
done

# Рекурсивное безопасное слияние каталогов без перезаписи и потери данных
migrate_dir_merge() {
    local src="$1"
    local dst="$2"
    local item base
    for item in "$src"/* "$src"/.*; do
        base="$(basename "$item")"
        case "$base" in .|..) continue ;; esac
        [ -e "$item" ] || [ -L "$item" ] || continue
        if [ ! -e "$dst/$base" ] && [ ! -L "$dst/$base" ]; then
            if mv "$item" "$dst/$base" 2>/dev/null; then
                :
            elif "$BB" cp -a "$item" "$dst/$base" 2>/dev/null && rm -rf "$item" 2>/dev/null; then
                :
            else
                MIGRATE_OK=0
            fi
        elif [ -d "$item" ] && [ ! -L "$item" ] && [ -d "$dst/$base" ] && [ ! -L "$dst/$base" ]; then
            migrate_dir_merge "$item" "$dst/$base"
            rmdir "$item" 2>/dev/null || MIGRATE_OK=0
        else
            # Конфликт существующего файла или симлинка — оставляем источник, чтобы не потерять данные
            MIGRATE_OK=0
        fi
    done
}

# Гарантируем, что guest_data/user/0 — РЕАЛЬНЫЙ каталог, а guest_data/data — ОТНОСИТЕЛЬНЫЙ симлинк user/0.
# Это одновременно устраняет ошибку vold_prepare_subdirs (E/cutils: Not a directory: /data/user/0)
# и исключает ошибку EXDEV в гостевом installd (НЕ абсолютный /data/user/0, чтобы не ссылаться на хост).
if [ -L "$GUEST_DATA_DIR/user/0" ]; then
    rm -f "$GUEST_DATA_DIR/user/0"
elif [ -e "$GUEST_DATA_DIR/user/0" ] && [ ! -d "$GUEST_DATA_DIR/user/0" ]; then
    rm -f "$GUEST_DATA_DIR/user/0"
fi
mkdir -p "$GUEST_DATA_DIR/user/0"

if [ -d "$GUEST_DATA_DIR/data" ] && [ ! -L "$GUEST_DATA_DIR/data" ]; then
    echo "[prepare] Миграция каталога $GUEST_DATA_DIR/data -> $GUEST_DATA_DIR/user/0 + симлинк user/0..."
    if awk -v p="$GUEST_DATA_DIR/data" '$2 == p || index($2, p "/") == 1 { found=1 } END { exit !found }' /proc/mounts 2>/dev/null; then
        echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: под $GUEST_DATA_DIR/data обнаружена точка монтирования — каталог не удалён."
    else
        MIGRATE_OK=1
        migrate_dir_merge "$GUEST_DATA_DIR/data" "$GUEST_DATA_DIR/user/0"
        if [ "$MIGRATE_OK" -eq 1 ] && rmdir "$GUEST_DATA_DIR/data" 2>/dev/null; then
            :
        else
            backup_dir="$GUEST_DATA_DIR/data.bak.$$"
            echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: неполная миграция $GUEST_DATA_DIR/data — остаток перемещён в $backup_dir (данные сохранены)."
            mv "$GUEST_DATA_DIR/data" "$backup_dir" 2>/dev/null || true
        fi
    fi
elif [ -L "$GUEST_DATA_DIR/data" ]; then
    cur_data_lnk="$(readlink "$GUEST_DATA_DIR/data" 2>/dev/null || true)"
    if [ "$cur_data_lnk" != "user/0" ]; then
        rm -f "$GUEST_DATA_DIR/data"
    fi
elif [ -e "$GUEST_DATA_DIR/data" ]; then
    rm -f "$GUEST_DATA_DIR/data"
fi
if [ ! -L "$GUEST_DATA_DIR/data" ] && [ ! -e "$GUEST_DATA_DIR/data" ]; then
    ln -s user/0 "$GUEST_DATA_DIR/data"
fi

# Не предсоздаём каталоги SystemUI/Launcher3 с чужим UID 1000 — собственный гостевой installd
# внутри изолированного контейнера сам создаст их с точными UID из PackageManagerService.

# Копирование авторизованных ключей ADB хоста (только чтение, чтобы отладка работала в госте)
if [ -r /data/misc/adb/adb_keys ]; then
    cp -f /data/misc/adb/adb_keys "$GUEST_DATA_DIR/misc/adb/adb_keys" 2>/dev/null || true
    chmod 640 "$GUEST_DATA_DIR/misc/adb/adb_keys" 2>/dev/null || true
fi

# Корректные владельцы и права доступа на структурные каталоги гостевого /data (НЕ рекурсивно поверх данных приложений!)
chown 1000:1000 "$GUEST_DATA_DIR" 2>/dev/null || true
chmod 0771 "$GUEST_DATA_DIR" 2>/dev/null || true
for d in \
    anr app app-staging dalvik-cache dalvik-cache/arm64 incremental property resource-cache rollback ss \
    system system_ce system_ce/0 system_de system_de/0 \
    misc misc/apexdata misc/apexdata/com.android.tethering misc/apexdata/com.android.tethering/netstats \
    misc/profiles misc/profiles/cur misc/profiles/cur/0 misc/profiles/ref misc/profiles/ref/0 \
    misc_ce misc_ce/0 misc_de misc_de/0 user user/0 user_de user_de/0; do
    chown 1000:1000 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
    chmod 0771 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
done
if [ ! -f "$GUEST_DATA_DIR/system/packages.list" ]; then
    chown -R 1000:1000 "$GUEST_DATA_DIR/system" "$GUEST_DATA_DIR/system_ce" "$GUEST_DATA_DIR/system_de" 2>/dev/null || true
fi
chmod 0770 "$GUEST_DATA_DIR/cache" "$GUEST_DATA_DIR/misc/bluedroid" "$GUEST_DATA_DIR/misc/bluetooth" "$GUEST_DATA_DIR/misc/wifi" 2>/dev/null || true
chmod 0700 "$GUEST_DATA_DIR/misc/installd" "$GUEST_DATA_DIR/misc/keystore" "$GUEST_DATA_DIR/misc/gatekeeper" "$GUEST_DATA_DIR/misc/credstore" 2>/dev/null || true
chown 0:0 "$GUEST_DATA_DIR/misc/installd" "$GUEST_DATA_DIR/misc/keystore" "$GUEST_DATA_DIR/misc/gatekeeper" "$GUEST_DATA_DIR/misc/credstore" 2>/dev/null || true
chmod 0777 "$GUEST_DATA_DIR/local/tmp" 2>/dev/null || true
chown 1002:1002 "$GUEST_DATA_DIR/misc/bluedroid" "$GUEST_DATA_DIR/misc/bluetooth" 2>/dev/null || true
chown 1037:1037 "$GUEST_DATA_DIR/misc/shared_relro" 2>/dev/null || true
chmod 0771 "$GUEST_DATA_DIR/misc/shared_relro" 2>/dev/null || true
chown 1000:2000 "$GUEST_DATA_DIR/misc/adb" 2>/dev/null || true
chmod 0750 "$GUEST_DATA_DIR/misc/adb" 2>/dev/null || true
if [ -f "$GUEST_DATA_DIR/misc/adb/adb_keys" ]; then
    chown 1000:2000 "$GUEST_DATA_DIR/misc/adb/adb_keys" 2>/dev/null || true
    chmod 0640 "$GUEST_DATA_DIR/misc/adb/adb_keys" 2>/dev/null || true
fi
chown -R 1023:1023 "$GUEST_DATA_DIR/media" 2>/dev/null || true

# Переразметка SELinux-контекстов внутри гостевого /data (без рекурсии по misc и без перехода по симлинку data)
echo "[prepare] Применение SELinux-меток в гостевом /data..."
if command -v chcon >/dev/null 2>&1; then
    chcon u:object_r:system_data_file:s0 "$GUEST_DATA_DIR" 2>/dev/null || true
    for d in \
        system system_ce system_ce/0 system_de system_de/0 \
        misc misc/apexdata misc/apexdata/com.android.tethering misc/apexdata/com.android.tethering/netstats \
    misc/profiles misc/profiles/cur misc/profiles/cur/0 misc/profiles/ref misc/profiles/ref/0 \
        misc_ce misc_ce/0 misc_de misc_de/0 anr dalvik-cache local resource-cache app rollback incremental \
        user user/0 user_de user_de/0; do
        chcon u:object_r:system_data_file:s0 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
    done
    if [ ! -f "$GUEST_DATA_DIR/system/packages.list" ]; then
        chcon -R u:object_r:system_data_file:s0 "$GUEST_DATA_DIR/system" "$GUEST_DATA_DIR/system_ce" "$GUEST_DATA_DIR/system_de" 2>/dev/null || true
    fi
    for app_sub in "$GUEST_DATA_DIR/user/0"/* "$GUEST_DATA_DIR/user_de/0"/*; do
        [ -d "$app_sub" ] && [ ! -L "$app_sub" ] || continue
        chcon -R u:object_r:app_data_file:s0 "$app_sub" 2>/dev/null || true
    done
    chcon -R u:object_r:dalvikcache_data_file:s0 "$GUEST_DATA_DIR/dalvik-cache" 2>/dev/null || true
    chcon -R u:object_r:bluetooth_data_file:s0 "$GUEST_DATA_DIR/misc/bluedroid" "$GUEST_DATA_DIR/misc/bluetooth" 2>/dev/null || true
    chcon -R u:object_r:apk_data_file:s0 "$GUEST_DATA_DIR/app" 2>/dev/null || true
    chcon -R u:object_r:media_rw_data_file:s0 "$GUEST_DATA_DIR/media" 2>/dev/null || true
    chcon u:object_r:resourcecache_data_file:s0 "$GUEST_DATA_DIR/resource-cache" 2>/dev/null || true
    chcon u:object_r:shared_relro_file:s0 "$GUEST_DATA_DIR/misc/shared_relro" 2>/dev/null || true
fi

# Не рекурсивная настройка владельца, прав и SELinux-меток для каталогов HyperOS/MIUI
for d in miui misc/miui system/theme system/theme_magic; do
    [ -d "$GUEST_DATA_DIR/$d" ] || continue
    chown 1000:1000 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
    chmod 0771 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
    chcon u:object_r:system_data_file:s0 "$GUEST_DATA_DIR/$d" 2>/dev/null || true
done

# Самовосстановление UID уже существующих каталогов приложений и ART-профилей по packages.list
if [ -r "$GUEST_DATA_DIR/system/packages.list" ]; then
    HEALED_UIDS=0
    while read -r pkg uid debug dir seinfo gids; do
        [ -n "$pkg" ] || continue
        [ "$pkg" = "com.android.sdksandbox" ] && continue
        case "$dir" in null|none) continue ;; esac
        case "$uid" in ''|*[!0-9]*) continue ;; esac
        for target in \
            "$GUEST_DATA_DIR/user/0/$pkg" \
            "$GUEST_DATA_DIR/user_de/0/$pkg" \
            "$GUEST_DATA_DIR/misc/profiles/cur/0/$pkg"; do
            if [ -d "$target" ] && [ ! -L "$target" ]; then
                cur_uid="$(stat -c %u "$target" 2>/dev/null || echo '')"
                if [ -n "$cur_uid" ] && [ "$cur_uid" != "$uid" ]; then
                    chown -R "${uid}:${uid}" "$target" 2>/dev/null || true
                    chmod 700 "$target" 2>/dev/null || true
                    if [ "$uid" -ge 10000 ]; then
                        cache_gid=$((uid + 10000))
                        for cdir in "$target/cache" "$target/code_cache"; do
                            if [ -d "$cdir" ] && [ ! -L "$cdir" ]; then
                                chown -R "${uid}:${cache_gid}" "$cdir" 2>/dev/null || true
                                chmod 2771 "$cdir" 2>/dev/null || true
                            fi
                        done
                    fi
                    HEALED_UIDS=$((HEALED_UIDS + 1))
                fi
            fi
        done
    done < "$GUEST_DATA_DIR/system/packages.list"
    [ "$HEALED_UIDS" -gt 0 ] && echo "[prepare] OK: восстановлены UID для $HEALED_UIDS существующих каталогов приложений/профилей."
fi

# Копирование нативных бинарников (zygote_exec, binder_bridge, lmkd_stub) и списка on-demand HAL внутрь stage
# Сначала удаляем старые файлы (rm -f), чтобы избежать ошибки ETXTBSY при обновлении бинарников
if [ -x "$SCRIPT_DIR/zygote_exec" ]; then
    rm -f "$BIN_DIR/zygote_exec"
    cp -f "$SCRIPT_DIR/zygote_exec" "$BIN_DIR/zygote_exec"
    chmod 755 "$BIN_DIR/zygote_exec"
    chcon u:object_r:system_file:s0 "$BIN_DIR/zygote_exec" 2>/dev/null || true
    echo "[prepare] OK: нативный загрузчик zygote_exec установлен в $BIN_DIR/zygote_exec."
else
    echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: бинарник $SCRIPT_DIR/zygote_exec не найден."
fi

if [ -x "$SCRIPT_DIR/binder_bridge" ]; then
    rm -f "$BIN_DIR/binder_bridge"
    cp -f "$SCRIPT_DIR/binder_bridge" "$BIN_DIR/binder_bridge"
    chmod 755 "$BIN_DIR/binder_bridge"
    chcon u:object_r:system_file:s0 "$BIN_DIR/binder_bridge" 2>/dev/null || true
    echo "[prepare] OK: изолирующий binder_bridge установлен в $BIN_DIR/binder_bridge."
else
    echo "[prepare] ОШИБКА: бинарник $SCRIPT_DIR/binder_bridge не найден — изоляция невозможна!" >&2
    exit 1
fi

if [ -x "$SCRIPT_DIR/lmkd_stub" ]; then
    rm -f "$BIN_DIR/lmkd_stub"
    cp -f "$SCRIPT_DIR/lmkd_stub" "$BIN_DIR/lmkd_stub"
    chmod 755 "$BIN_DIR/lmkd_stub"
    chcon u:object_r:system_file:s0 "$BIN_DIR/lmkd_stub" 2>/dev/null || true
    echo "[prepare] OK: гостевая заглушка lmkd_stub установлена в $BIN_DIR/lmkd_stub."
else
    echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: бинарник $SCRIPT_DIR/lmkd_stub не найден."
fi

if [ -x "$SCRIPT_DIR/bpf_map_pin" ]; then
    rm -f "$BIN_DIR/bpf_map_pin"
    cp -f "$SCRIPT_DIR/bpf_map_pin" "$BIN_DIR/bpf_map_pin"
    chmod 755 "$BIN_DIR/bpf_map_pin"
    chcon u:object_r:system_file:s0 "$BIN_DIR/bpf_map_pin" 2>/dev/null || true
    echo "[prepare] OK: утилита bpf_map_pin установлена в $BIN_DIR/bpf_map_pin."
else
    echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: бинарник $SCRIPT_DIR/bpf_map_pin не найден."
fi

if [ -f "$SCRIPT_DIR/BackToColorOS.apk" ]; then
    rm -f "$BIN_DIR/BackToColorOS.apk"
    cp -f "$SCRIPT_DIR/BackToColorOS.apk" "$BIN_DIR/BackToColorOS.apk"
    chmod 644 "$BIN_DIR/BackToColorOS.apk"
    chcon u:object_r:system_file:s0 "$BIN_DIR/BackToColorOS.apk" 2>/dev/null || true
    echo "[prepare] OK: гостевое приложение BackToColorOS.apk подготовлено для инъекции в GSI."
fi

# Список ленивых (on-demand) AIDL-сервисов хоста для проброса аппаратных HAL через binder_bridge
cat /system/etc/init/*.rc /system_ext/etc/init/*.rc /product/etc/init/*.rc \
    /vendor/etc/init/*.rc /odm/etc/init/*.rc 2>/dev/null \
    | sed -n 's/^[[:space:]]*interface aidl \([^[:space:]]*\).*/\1/p' | sort -u \
    > "$BIN_DIR/lazy_services.txt" 2>/dev/null || : > "$BIN_DIR/lazy_services.txt"

# Заглушка для маскировки /system/bin/uncrypt внутри контейнера (защита от записи в recovery/misc)
cat > "$BIN_DIR/noop_true" <<'EOF'
#!/system/bin/sh
exit 0
EOF
chmod 755 "$BIN_DIR/noop_true"

# Создание вспомогательного скрипта fix_app_dirs.sh (механика OneLineage для ART)
echo "[prepare] Генерация вспомогательного скрипта fix_app_dirs.sh..."
cat > "$BIN_DIR/fix_app_dirs.sh" <<'EOF'
#!/system/bin/sh
# Быстро создаёт отсутствующие и выравнивает UID/GID всех каталогов приложений и ART-профилей по packages.list
# (с сохранением cache_gid = uid + 10000 на cache/code_cache), а также снимает бит записи (a-w) с .dex/.apk/.jar.

PKGLIST="/data/system/packages.list"
[ -r "$PKGLIST" ] || exit 0

while read -r pkg uid debug dir seinfo gids; do
    [ -n "$pkg" ] || continue
    [ "$pkg" = "com.android.sdksandbox" ] && continue
    case "$dir" in null|none) continue ;; esac
    case "$uid" in ''|*[!0-9]*) continue ;; esac

    for base in /data/user/0 /data/user_de/0; do
        target="$base/$pkg"
        if [ ! -d "$target" ]; then
            mkdir -p "$target" 2>/dev/null || true
            chown "${uid}:${uid}" "$target" 2>/dev/null || true
            chmod 700 "$target" 2>/dev/null || true
        else
            cur_uid="$(stat -c %u "$target" 2>/dev/null || echo '')"
            if [ -n "$cur_uid" ] && [ "$cur_uid" != "$uid" ]; then
                chown -R "${uid}:${uid}" "$target" 2>/dev/null || true
                chmod 700 "$target" 2>/dev/null || true
                if [ "$uid" -ge 10000 ]; then
                    cache_gid=$((uid + 10000))
                    for cdir in "$target/cache" "$target/code_cache"; do
                        if [ -d "$cdir" ] && [ ! -L "$cdir" ]; then
                            chown -R "${uid}:${cache_gid}" "$cdir" 2>/dev/null || true
                            chmod 2771 "$cdir" 2>/dev/null || true
                        fi
                    done
                fi
            fi
        fi
    done

    prof="/data/misc/profiles/cur/0/$pkg"
    if [ -d "$prof" ]; then
        cur_puid="$(stat -c %u "$prof" 2>/dev/null || echo '')"
        if [ -n "$cur_puid" ] && [ "$cur_puid" != "$uid" ]; then
            chown -R "${uid}:${uid}" "$prof" 2>/dev/null || true
            chmod 700 "$prof" 2>/dev/null || true
        fi
    fi

    for kind in data media obb; do
        ext="/data/media/0/Android/$kind/$pkg"
        if [ ! -d "$ext" ]; then
            mkdir -p "$ext" 2>/dev/null || true
            chown "${uid}:1078" "$ext" 2>/dev/null || true
            chmod 770 "$ext" 2>/dev/null || true
        fi
    done
done < "$PKGLIST"

# ART в Android 14+ отказывается загружать доступные на запись .dex/.apk/.jar файлы
for scan_dir in /data/app /data/dalvik-cache; do
    [ -d "$scan_dir" ] || continue
    find "$scan_dir" -maxdepth 4 -type f \( -name '*.dex' -o -name '*.apk' -o -name '*.jar' \) \
        -exec chmod a-w {} + 2>/dev/null || true
done
EOF
chmod 755 "$BIN_DIR/fix_app_dirs.sh"

# Создание фонового скрипта ensure_app_storage.sh (подстраховка гостевого installd по UID и профилям)
echo "[prepare] Генерация фонового скрипта ensure_app_storage.sh..."
cat > "$BIN_DIR/ensure_app_storage.sh" <<'EOF'
#!/system/bin/sh
# Фоновый сторож каталогов приложений: в первые 60 секунд загрузки проверяет packages.list
# каждые 10 секунд (пропуская скан, если размер/mtime файла не изменились после прошлого прохода),
# затем каждые 15 секунд выравнивает /data/user/0/<pkg>, /data/user_de/0/<pkg> и /data/misc/profiles/cur/0/<pkg>.

PID_FILE="/data/local/tmp/ensure_app_storage.pid"
PKGLIST="/data/system/packages.list"
echo "$$" > "$PID_FILE"

round=0
last_sig=""
while true; do
    if [ -r "$PKGLIST" ]; then
        cur_sig="$(stat -c '%s:%Y' "$PKGLIST" 2>/dev/null || echo '')"
        if [ -z "$last_sig" ] || [ -z "$cur_sig" ] || [ "$cur_sig" != "$last_sig" ]; then
            last_sig="$cur_sig"
            while read -r pkg uid debug dir seinfo gids; do
                [ -n "$pkg" ] || continue
                [ "$pkg" = "com.android.sdksandbox" ] && continue
                case "$dir" in null|none) continue ;; esac
                case "$uid" in ''|*[!0-9]*) continue ;; esac

                for base in /data/user/0 /data/user_de/0; do
                    target="$base/$pkg"
                    if [ ! -d "$target" ]; then
                        mkdir -p "$target" 2>/dev/null || true
                        chown "${uid}:${uid}" "$target" 2>/dev/null || true
                        chmod 700 "$target" 2>/dev/null || true
                    else
                        cur_uid="$(stat -c %u "$target" 2>/dev/null || echo '')"
                        if [ -n "$cur_uid" ] && [ "$cur_uid" != "$uid" ]; then
                            chown -R "${uid}:${uid}" "$target" 2>/dev/null || true
                            chmod 700 "$target" 2>/dev/null || true
                            if [ "$uid" -ge 10000 ]; then
                                cache_gid=$((uid + 10000))
                                for cdir in "$target/cache" "$target/code_cache"; do
                                    if [ -d "$cdir" ] && [ ! -L "$cdir" ]; then
                                        chown -R "${uid}:${cache_gid}" "$cdir" 2>/dev/null || true
                                        chmod 2771 "$cdir" 2>/dev/null || true
                                    fi
                                done
                            fi
                        fi
                    fi
                done

                prof="/data/misc/profiles/cur/0/$pkg"
                if [ -d "$prof" ]; then
                    cur_puid="$(stat -c %u "$prof" 2>/dev/null || echo '')"
                    if [ -n "$cur_puid" ] && [ "$cur_puid" != "$uid" ]; then
                        chown -R "${uid}:${uid}" "$prof" 2>/dev/null || true
                        chmod 700 "$prof" 2>/dev/null || true
                    fi
                fi
            done < "$PKGLIST"
        fi
    fi
    round=$((round + 1))
    if [ "$round" -lt 6 ]; then
        sleep 10
    else
        sleep 15
    fi
done
EOF
chmod 755 "$BIN_DIR/ensure_app_storage.sh"

# Генерация overlay idmap для жестовой навигации (NavigationBarModeGestural)
echo "[prepare] Генерация overlay idmap (idmap2 --ignore-overlayable) для жестов навигации..."
IDMAP_BIN="$(command -v idmap2 2>/dev/null || echo /system/bin/idmap2)"
FRAMEWORK_RES="$ROOTFS_DIR/system/framework/framework-res.apk"
GESTURE_APK="$(find "$ROOTFS_DIR/system/product/overlay" "$ROOTFS_DIR/product/overlay" "$ROOTFS_DIR/system/overlay" \
    -type f -iname '*NavigationBarModeGestural*.apk' 2>/dev/null | head -n 1 || true)"

if [ -x "$IDMAP_BIN" ] && [ -f "$FRAMEWORK_RES" ] && [ -n "$GESTURE_APK" ]; then
    IDMAP_OUT="$GUEST_DATA_DIR/resource-cache/system@product@overlay@NavigationBarModeGestural@NavigationBarModeGesturalOverlay.apk@idmap"
    if "$IDMAP_BIN" create \
        --target-apk-path "$FRAMEWORK_RES" \
        --overlay-apk-path "$GESTURE_APK" \
        --idmap-path "$IDMAP_OUT" \
        --ignore-overlayable 2>/dev/null; then
        chmod 644 "$IDMAP_OUT"
        chown 1000:1000 "$IDMAP_OUT" 2>/dev/null || true
        chcon u:object_r:resourcecache_data_file:s0 "$IDMAP_OUT" 2>/dev/null || true
        echo "[prepare] OK: idmap для жестов навигации создан ($IDMAP_OUT)."
    else
        echo "[prepare] ПРЕДУПРЕЖДЕНИЕ: idmap2 вернул ошибку, жесты будут инициализированы при старте GSI."
    fi
else
    echo "[prepare] ИНФО: idmap2 или overlay жестов не найдены на этапе подготовки (не критично)."
fi

# Проверка доступности хостовых разделов для bind-монтирования в контейнер (APEX, Vendor, ODM, Adreno 722 HAL)
echo "[prepare] Проверка хостовых разделов для bind-монтирования в контейнер (APEX, Vendor, ODM, Adreno 722 HAL)..."
for hpath in /system/apex /system_ext/apex /apex /bootstrap-apex /vendor /odm /vendor_dlkm /system_dlkm /linkerconfig; do
    if [ -d "$hpath" ]; then
        echo "[prepare]   + найден хостовый каталог: $hpath"
    else
        echo "[prepare]   - отсутствует (будет пропущен): $hpath"
    fi
done

# Проверка наличия библиотек GPU Adreno 722 (Qualcomm EGL/Vulkan HAL)
if ls /vendor/lib64/egl/libEGL_adreno.so /vendor/lib64/hw/vulkan.adreno.so >/dev/null 2>&1; then
    echo "[prepare] OK: обнаружены нативные библиотеки GPU Adreno 722 в /vendor/lib64."
else
    echo "[prepare] ИНФО: библиотеки Adreno будут проброшены целиком вместе с /vendor и /odm."
fi

# Сохраняем копию вспомогательных скриптов в /data/local/tmp/gsi_stage/bin для доступа после pivot_root
cp -f "$SCRIPT_DIR/preflight_guard.sh" "$BIN_DIR/" 2>/dev/null || true
cp -f "$SCRIPT_DIR/guest_inner.sh" "$BIN_DIR/" 2>/dev/null || true
cp -f "$SCRIPT_DIR/return_to_coloros.sh" "$BIN_DIR/" 2>/dev/null || true
chmod 755 "$BIN_DIR"/*.sh 2>/dev/null || true

# Отметка успешной подготовки контейнера
date '+%F %T' > "$FLAGS_DIR/prepared"
echo "=== Этап 2 завершён: контейнер GSI готов к запуску (Этап 3) ==="
