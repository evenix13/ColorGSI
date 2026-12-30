#!/system/bin/sh
# Этап 3 (внутренний скрипт контейнера): bind-монтирование разделов хоста,
# монтирование собственных APEX-модулей GSI, pivot_root в гостевой rootfs,
# запуск гостевых surfaceflinger/bootanimation/vold/wificond/idmap2d,
# вычисление гостевого BOOTCLASSPATH через derive_classpath и запуск zygote_exec.

set -eu

STAGE_DIR="/data/local/tmp/gsi_stage"
ROOTFS_DIR="$STAGE_DIR/rootfs"
GUEST_DATA_DIR="$STAGE_DIR/guest_data"
BIN_DIR="$STAGE_DIR/bin"
APEX_DIR="$STAGE_DIR/apex_payloads"
FLAGS_DIR="$STAGE_DIR/flags"
LOOPS_LIST="$STAGE_DIR/apex_loops.list"
INNER_LOG="/data/local/tmp/gsi_inner.log"

# Поиск busybox (KernelSU / Magisk / APatch / debug_ramdisk / sbin / system)
BB=""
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
if [ -z "$BB" ]; then
    echo "[guest_inner] ОШИБКА: busybox не найден." >&2
    exit 1
fi

log() {
    echo "$(date '+%F %T' 2>/dev/null || echo TIME) [guest_inner] $*"
}

# Определяем хостовую ОС и модель ДО pivot_root (читаем host_info.txt из switch_to_gsi.sh или вычисляем через getprop)
HOST_OS_NAME=""
HOST_DEV_SUBTITLE=""
if [ -r "$STAGE_DIR/host_info.txt" ]; then
    HOST_OS_NAME="$(sed -n '1p' "$STAGE_DIR/host_info.txt" 2>/dev/null | tr -d '\r\n' || true)"
    HOST_DEV_SUBTITLE="$(sed -n '2p' "$STAGE_DIR/host_info.txt" 2>/dev/null | tr -d '\r\n' || true)"
fi
if [ -z "$HOST_OS_NAME" ]; then
    _rel="$(getprop ro.build.version.release 2>/dev/null | tr -d '\r\n' || true)"
    _oplus="$(getprop ro.build.version.oplusrom 2>/dev/null | tr -d '\r\n' || true)"
    _mios="$(getprop ro.mi.os.version.name 2>/dev/null | tr -d '\r\n' || true)"
    _miui="$(getprop ro.miui.ui.version.name 2>/dev/null | tr -d '\r\n' || true)"
    _vivo="$(getprop ro.vivo.os.build.display.id 2>/dev/null | tr -d '\r\n' || true)"
    _mfr="$(getprop ro.product.manufacturer 2>/dev/null | tr -d '\r\n' | tr 'A-Z' 'a-z' || true)"
    _brand="$(getprop ro.product.brand 2>/dev/null | tr -d '\r\n' | tr 'A-Z' 'a-z' || true)"
    _model="$(getprop ro.product.model 2>/dev/null | tr -d '\r\n' || true)"
    _model_low="$(printf '%s' "$_model" | tr 'A-Z' 'a-z')"
    _os="Android"
    case "$_model_low" in
        rmx*) _os="ColorOS" ;;
    esac
    if [ "$_os" = "Android" ]; then
        case "$_brand:$_mfr" in
            *realme*|*oppo*) _os="ColorOS" ;;
            *oneplus*) _os="OxygenOS" ;;
            *)
                if [ -n "$_oplus" ]; then
                    _os="ColorOS"
                elif [ -n "$_mios" ]; then
                    _os="HyperOS"
                elif [ -n "$_miui" ] || [ "$_brand" = "xiaomi" ] || [ "$_brand" = "redmi" ] || [ "$_brand" = "poco" ] || [ "$_mfr" = "xiaomi" ]; then
                    case "$_miui" in
                        V816*|OS*) _os="HyperOS" ;;
                        *) _os="MIUI" ;;
                    esac
                elif [ -n "$_vivo" ] || [ "$_brand" = "vivo" ] || [ "$_brand" = "iqoo" ] || [ "$_mfr" = "vivo" ]; then
                    _os="OriginOS"
                elif [ "$_brand" = "nothing" ] || [ "$_mfr" = "nothing" ]; then
                    _os="Nothing OS"
                elif [ "$_brand" = "google" ] || [ "$_mfr" = "google" ]; then
                    _os="Pixel Android"
                elif [ "$_brand" = "motorola" ] || [ "$_mfr" = "motorola" ]; then
                    _os="HelloUI"
                fi
                ;;
        esac
    fi
    HOST_OS_NAME="${_os}${_rel:+ ${_rel}}"
fi
if [ -z "$HOST_DEV_SUBTITLE" ]; then
    _model="$(getprop ro.product.model 2>/dev/null | tr -d '\r\n' || true)"
    _dev="$(getprop ro.product.device 2>/dev/null | tr -d '\r\n' || true)"
    _soc="$(getprop ro.board.platform 2>/dev/null | tr -d '\r\n' || true)"
    [ -n "$_soc" ] || _soc="$(getprop ro.hardware 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$_model" ] && [ -n "$_dev" ] && [ "$_model" != "$_dev" ]; then
        HOST_DEV_SUBTITLE="${_model} · ${_dev}"
    else
        HOST_DEV_SUBTITLE="${_model:-${_dev:-ARM64}}"
    fi
    if [ -n "$_soc" ] && [ "${#_soc}" -le 16 ] && [ "$_soc" != "$_model" ] && [ "$_soc" != "$_dev" ]; then
        HOST_DEV_SUBTITLE="${HOST_DEV_SUBTITLE} · ${_soc}"
    fi
fi

log "=== Вход в изолированный mount namespace (${HOST_OS_NAME} · ${HOST_DEV_SUBTITLE} -> GSI) ==="

# Делаем все монтирования приватными в этом namespace, чтобы не затронуть хост
"$BB" mount --make-rprivate /

# Создаём рабочую tmpfs-оболочку вокруг read-only rootfs для безопасных bind-точек
NEWROOT="$STAGE_DIR/mnt_pivot"
mkdir -p "$NEWROOT"
"$BB" mount -t tmpfs -o mode=755 tmpfs "$NEWROOT"

# Привязываем все верхние каталоги и ссылки из смонтированного GSI rootfs
log "Сборка корневого дерева нового rootfs из $ROOTFS_DIR..."
for item in "$ROOTFS_DIR"/*; do
    base="$(basename "$item")"
    case "$base" in
        proc|sys|dev|data|data_mirror|mnt|storage|vendor|odm|vendor_dlkm|system_dlkm|apex|bootstrap-apex|linkerconfig|metadata|cache|postinstall|tmp|my_*|mi_ext|vgc|oem|cust)
            continue
            ;;
    esac
    if [ -L "$item" ]; then
        cp -P "$item" "$NEWROOT/$base"
    elif [ -d "$item" ]; then
        mkdir -p "$NEWROOT/$base"
        "$BB" mount --bind "$item" "$NEWROOT/$base"
    elif [ -f "$item" ]; then
        touch "$NEWROOT/$base"
        "$BB" mount --bind "$item" "$NEWROOT/$base"
    fi
done

# Обязательные каталоги контейнера и точка для старого корня (postinstall)
for d in proc sys dev data data_mirror mnt storage vendor odm vendor_dlkm system_dlkm apex bootstrap-apex linkerconfig metadata cache postinstall tmp; do
    mkdir -p "$NEWROOT/$d"
done

# Изолированный /cache (гость физически не может записать /cache/recovery/command на хост)
"$BB" mount -t tmpfs -o mode=755 tmpfs "$NEWROOT/cache" 2>/dev/null || true

# Изолированный /metadata (гость не имеет доступа к хостовым слотам Weaver / lockstate)
"$BB" mount -t tmpfs -o mode=755 tmpfs "$NEWROOT/metadata" 2>/dev/null || true
if [ -s "$STAGE_DIR/guest_slot_map" ]; then
    mkdir -p "$NEWROOT/metadata/password_slots"
    cp -f "$STAGE_DIR/guest_slot_map" "$NEWROOT/metadata/password_slots/slot_map" 2>/dev/null || true
    chown 1000:1000 "$NEWROOT/metadata/password_slots" "$NEWROOT/metadata/password_slots/slot_map" 2>/dev/null || true
    chmod 700 "$NEWROOT/metadata/password_slots" 2>/dev/null || true
    chmod 600 "$NEWROOT/metadata/password_slots/slot_map" 2>/dev/null || true
fi

# Проброс системных виртуальных ФС (/dev, /sys, /sys/fs/bpf, /sys/fs/selinux) и аппаратных разделов хоста (Adreno 722 / Qualcomm HAL)
log "Bind-монтирование /dev, /sys, /sys/fs/bpf (+подмонтирования), /sys/fs/selinux, /vendor, /odm, Oplus /my_* (RO), linkerconfig и bootstrap-apex..."
"$BB" mount --rbind /dev "$NEWROOT/dev"
"$BB" mount --rbind /sys "$NEWROOT/sys"
# Явно привязываем /sys/fs/bpf и ВСЕ его подмонтирования (например /sys/fs/bpf/netd_shared):
# BusyBox mount --rbind часто не переносит подмонтированные ФС, из-за чего BpfNetMaps падает с NPE!
BPF_BOUND=0
BPF_MOUNTS="$("$BB" awk '$2 == "/sys/fs/bpf" || index($2, "/sys/fs/bpf/") == 1 { print $2 }' /proc/mounts 2>/dev/null | sort -u || true)"
for mp in $BPF_MOUNTS; do
    [ -d "$mp" ] || continue
    mkdir -p "$NEWROOT$mp" 2>/dev/null || true
    if "$BB" mount --bind "$mp" "$NEWROOT$mp" 2>/dev/null; then
        BPF_BOUND=$((BPF_BOUND + 1))
        log "OK: bind $mp -> $NEWROOT$mp"
    fi
done
if [ "$BPF_BOUND" -eq 0 ] && [ -d /sys/fs/bpf ]; then
    mkdir -p "$NEWROOT/sys/fs/bpf" 2>/dev/null || true
    if "$BB" mount --bind /sys/fs/bpf "$NEWROOT/sys/fs/bpf" 2>/dev/null; then
        BPF_BOUND=1
        log "OK: bind /sys/fs/bpf -> $NEWROOT/sys/fs/bpf"
    fi
fi
if [ -d /sys/fs/selinux ]; then
    mkdir -p "$NEWROOT/sys/fs/selinux" 2>/dev/null || true
    if "$BB" mount --bind /sys/fs/selinux "$NEWROOT/sys/fs/selinux" 2>/dev/null; then
        log "OK: bind /sys/fs/selinux -> $NEWROOT/sys/fs/selinux"
    fi
fi

for hdir in /vendor /odm /vendor_dlkm /system_dlkm /bootstrap-apex /linkerconfig; do
    if [ -d "$hdir" ]; then
        "$BB" mount --rbind "$hdir" "$NEWROOT$hdir" 2>/dev/null || "$BB" mount --bind "$hdir" "$NEWROOT$hdir" || true
    fi
done

# Проброс OEM-разделов (/my_* для Oplus, /mi_ext для Xiaomi, /vgc для vivo, /oem, /cust) ТОЛЬКО В READ-ONLY:
# симлинки из /odm/etc и /vendor/etc (например media_profiles_V1_0.xml, конфиги камеры и аудио)
# часто ведут в OEM-разделы; без них libmedia.so падает в MediaProfiles.cpp!
MY_BOUND=0
for mdir in \
    /my_product /my_stock /my_region /my_heytap /my_carrier /my_company /my_engineering /my_preload /my_bigball /my_manifest \
    /mi_ext /vgc /oem /cust; do
    if [ -d "$mdir" ]; then
        if [ -L "$NEWROOT$mdir" ]; then
            rm -f "$NEWROOT$mdir"
        fi
        mkdir -p "$NEWROOT$mdir"
        if "$BB" mount --bind "$mdir" "$NEWROOT$mdir" 2>/dev/null; then
            "$BB" mount -o remount,ro,bind "$NEWROOT$mdir" 2>/dev/null || true
            MY_BOUND=$((MY_BOUND + 1))
        fi
    fi
done
log "Подключено OEM-разделов (read-only): $MY_BOUND."

# Настройка /apex: свежий tmpfs + собственные APEX-модули GSI (ART/Runtime/Framework) + добор с хоста
log "Настройка /apex: подключение извлечённых APEX-модулей GSI..."
"$BB" mount -t tmpfs -o mode=755 tmpfs "$NEWROOT/apex"
if [ -f /apex/apex-info-list.xml ]; then
    cp -f /apex/apex-info-list.xml "$NEWROOT/apex/apex-info-list.xml" 2>/dev/null || true
    chmod 644 "$NEWROOT/apex/apex-info-list.xml" 2>/dev/null || true
fi

# Функция безопасного выделения loop-устройства (с автосозданием узлов при нехватке)
alloc_loop() {
    ldev="$("$BB" losetup -f 2>/dev/null || true)"
    if [ -n "$ldev" ] && [ -b "$ldev" ]; then
        echo "$ldev"
        return 0
    fi
    maxp="$(cat /sys/module/loop/parameters/max_part 2>/dev/null | tr -d '\r\n' || echo 0)"
    case "$maxp" in ''|*[!0-9]*) maxp=0 ;; esac
    step=$((maxp + 1))
    i=50
    while [ "$i" -lt 130 ]; do
        cand="/dev/block/loop$i"
        if [ ! -b "$cand" ]; then
            mknod "$cand" b 7 $((i * step)) 2>/dev/null || true
        fi
        i=$((i + 1))
    done
    "$BB" losetup -f 2>/dev/null || true
}

: > "$LOOPS_LIST" 2>/dev/null || true
MOUNTED_GSI_APEX=0
if [ -d "$APEX_DIR" ]; then
    for img in "$APEX_DIR"/*.img; do
        [ -s "$img" ] || continue
        apex_name="$(basename "$img" .img)"
        dest="$NEWROOT/apex/$apex_name"
        mkdir -p "$dest"
        loop_dev="$(alloc_loop || true)"
        if [ -n "$loop_dev" ] && "$BB" losetup "$loop_dev" "$img" 2>/dev/null; then
            if mount -t ext4 -o ro "$loop_dev" "$dest" 2>/dev/null || \
               mount -t erofs -o ro "$loop_dev" "$dest" 2>/dev/null || \
               "$BB" mount -o ro "$loop_dev" "$dest" 2>/dev/null; then
                echo "$loop_dev" >> "$LOOPS_LIST"
                MOUNTED_GSI_APEX=$((MOUNTED_GSI_APEX + 1))
            else
                "$BB" losetup -d "$loop_dev" 2>/dev/null || true
            fi
        fi
    done
fi
log "Подключено гостевых APEX-модулей через loop: $MOUNTED_GSI_APEX."

# Поддержка flattened APEX-каталогов внутри OEM/кастомных GSI (HyperOS, OriginOS, Flyme, NothingOS, LineageOS):
# многие порты содержат распакованные каталоги /system/apex/com.android.* вместо .apex/.capex.
FLAT_GSI_APEX=0
for flat_src in "$ROOTFS_DIR"/system/apex/* "$ROOTFS_DIR"/system/system_ext/apex/* "$ROOTFS_DIR"/system/product/apex/*; do
    [ -d "$flat_src" ] && [ ! -L "$flat_src" ] || continue
    if [ ! -e "$flat_src/apex_manifest.pb" ] && [ ! -e "$flat_src/apex_manifest.json" ]; then
        continue
    fi
    flat_name="$(basename "$flat_src")"
    flat_clean="${flat_name%%@*}"
    # Нормализуем com.google.android.* -> com.android.* если внутри нет отдельного имени
    case "$flat_clean" in
        com.google.android.*)
            flat_short="${flat_clean#com.google.android.}"
            case "$flat_short" in
                art|i18n|runtime|sdkext|conscrypt|tzdata|permission|wifi|tethering|mediaprovider|bt|btservices|nfcservices|extservices|cellbroadcast|adservices|appsearch|configinfrastructure|crashrecovery|devicelock|healthfitness|ipsec|media|media.swcodec|media.extractor|adbd|compos|vndk.current|nfc|neuralnetworks|ondevicepersonalization|os.statsd|profiling|resolv|rkpd|scheduling|uwb)
                    flat_clean="com.android.${flat_short}"
                    ;;
            esac
            ;;
    esac
    if [ ! -e "$NEWROOT/apex/$flat_clean/apex_manifest.pb" ] && [ ! -e "$NEWROOT/apex/$flat_clean/apex_manifest.json" ]; then
        mkdir -p "$NEWROOT/apex/$flat_clean"
        if "$BB" mount --bind "$flat_src" "$NEWROOT/apex/$flat_clean" 2>/dev/null; then
            "$BB" mount -o remount,ro,bind "$NEWROOT/apex/$flat_clean" 2>/dev/null || true
            FLAT_GSI_APEX=$((FLAT_GSI_APEX + 1))
        fi
    fi
done
[ "$FLAT_GSI_APEX" -gt 0 ] && log "Подключено гостевых flattened APEX-каталогов: $FLAT_GSI_APEX."

# Подключение оставшихся APEX хоста (пропуская Oplus/Realme и уже смонтированные гостевые APEX)
HOST_APEX_BOUND=0
for a in /apex/*; do
    [ -d "$a" ] || continue
    base="$(basename "$a")"
    case "$base" in
        *oplus*|*oppo*|*realme*|*heytap*|*xiaomi*|*miui*|*vivo*|*iqoo*|*nothing*|*meizu*|*motorola*|com.android.cellbroadcast*|com.google.android.cellbroadcast*)
            continue
            ;;
    esac
    # Если уже смонтирован из GSI (loop или flattened), то и базовое имя, и хостовые @version-ветки
    # привязываем к гостевому APEX, чтобы исключить смешивание ART/библиотек ColorOS 17 с GSI!
    base_clean="${base%%@*}"
    base_norm="$base_clean"
    case "$base_norm" in
        com.google.android.*)
            host_short="${base_norm#com.google.android.}"
            case "$host_short" in
                art|i18n|runtime|sdkext|conscrypt|tzdata|permission|wifi|tethering|mediaprovider|bt|btservices|nfcservices|extservices|cellbroadcast|adservices|appsearch|configinfrastructure|crashrecovery|devicelock|healthfitness|ipsec|media|media.swcodec|media.extractor|adbd|compos|vndk.current|nfc|neuralnetworks|ondevicepersonalization|os.statsd|profiling|resolv|rkpd|scheduling|uwb)
                    base_norm="com.android.${host_short}"
                    ;;
            esac
            ;;
    esac
    if [ "$base_norm" != "$base_clean" ] && \
       { [ -e "$NEWROOT/apex/$base_norm/apex_manifest.pb" ] || [ -e "$NEWROOT/apex/$base_norm/apex_manifest.json" ]; }; then
        log "ИНФО: пропуск хостового APEX $base (гостевой $base_norm уже смонтирован)"
        continue
    fi
    if [ -e "$NEWROOT/apex/$base_clean/apex_manifest.pb" ] || [ -e "$NEWROOT/apex/$base_clean/apex_manifest.json" ]; then
        if [ "$base" = "$base_clean" ]; then
            continue
        fi
        mkdir -p "$NEWROOT/apex/$base"
        if "$BB" mount --bind "$NEWROOT/apex/$base_clean" "$NEWROOT/apex/$base" 2>/dev/null; then
            "$BB" mount -o remount,ro,bind "$NEWROOT/apex/$base" 2>/dev/null || true
            HOST_APEX_BOUND=$((HOST_APEX_BOUND + 1))
        fi
        continue
    fi
    if [ ! -e "$NEWROOT/apex/$base/apex_manifest.pb" ] && [ ! -e "$NEWROOT/apex/$base/apex_manifest.json" ]; then
        mkdir -p "$NEWROOT/apex/$base"
        if "$BB" mount --bind "$a" "$NEWROOT/apex/$base" 2>/dev/null; then
            HOST_APEX_BOUND=$((HOST_APEX_BOUND + 1))
        fi
    fi
done
log "Доподключено хостовых APEX-каталогов: $HOST_APEX_BOUND."

# Общая защита от дублей VINTF-манифестов между /apex/*/etc/vintf/*.xml и /system/etc/vintf/manifest/*.xml:
# любой конфликт FqInstance в libvintf роняет загрузку всего framework-манифеста в servicemanager!
EMPTY_VINTF="$STAGE_DIR/empty_vintf_manifest.xml"
printf '<manifest version="1.0" type="framework"/>\n' > "$EMPTY_VINTF"
chmod 644 "$EMPTY_VINTF" 2>/dev/null || true
VINTF_MASKED=0
SYS_VINTF_FQNS=""
for sv in "$NEWROOT"/system/etc/vintf/manifest/*.xml \
          "$NEWROOT"/system/system_ext/etc/vintf/manifest/*.xml \
          "$NEWROOT"/system/product/etc/vintf/manifest/*.xml \
          "$NEWROOT"/system_ext/etc/vintf/manifest/*.xml \
          "$NEWROOT"/product/etc/vintf/manifest/*.xml; do
    [ -f "$sv" ] || continue
    SYS_VINTF_FQNS="$SYS_VINTF_FQNS $(sed -n 's/.*<fqname>\([^<]*\)<\/fqname>.*/\1/p' "$sv" 2>/dev/null || true)"
done
for av in "$NEWROOT"/apex/*/etc/vintf/*.xml; do
    [ -f "$av" ] || continue
    av_base="$(basename "$av")"
    conflict=0
    if [ -f "$NEWROOT/system/etc/vintf/manifest/$av_base" ] || \
       [ -f "$NEWROOT/system/system_ext/etc/vintf/manifest/$av_base" ] || \
       [ -f "$NEWROOT/system/product/etc/vintf/manifest/$av_base" ] || \
       [ -f "$NEWROOT/system_ext/etc/vintf/manifest/$av_base" ] || \
       [ -f "$NEWROOT/product/etc/vintf/manifest/$av_base" ]; then
        conflict=1
    elif [ -n "$SYS_VINTF_FQNS" ]; then
        for afq in $(sed -n 's/.*<fqname>\([^<]*\)<\/fqname>.*/\1/p' "$av" 2>/dev/null || true); do
            case " $SYS_VINTF_FQNS " in
                *" $afq "*) conflict=1; break ;;
            esac
        done
    fi
    if [ "$conflict" -eq 1 ]; then
        if "$BB" mount --bind "$EMPTY_VINTF" "$av" 2>/dev/null; then
            "$BB" mount -o remount,ro,bind "$av" 2>/dev/null || true
            VINTF_MASKED=$((VINTF_MASKED + 1))
            log "OK [VINTF]: замаскирован дублирующий фрагмент APEX -> ${av#$NEWROOT}"
        fi
    fi
done
[ "$VINTF_MASKED" -gt 0 ] && log "Всего замаскировано конфликтующих VINTF-фрагментов APEX: $VINTF_MASKED."

# Критично для PackageManagerService (scanApexPackages): /system/apex, /system_ext/apex и /product/apex
# должны полностью совпадать с тем, что видит хостовый apexd.
# В ARM64 A/B GSI /system_ext и /product обычно являются симлинками на /system/system_ext и /system/product,
# а подкаталог apex/ внутри RO-образа может отсутствовать — поэтому используем безопасную tmpfs-обёртку.
bind_host_subapex() {
    host_apex="$1"
    src_parent="$2"
    dst_parent="$3"
    [ -d "$host_apex" ] || return 0
    [ -d "$src_parent" ] && [ -d "$dst_parent" ] && [ ! -L "$dst_parent" ] || return 0

    if [ -d "$dst_parent/apex" ] && [ ! -L "$dst_parent/apex" ]; then
        "$BB" mount --bind "$host_apex" "$dst_parent/apex" 2>/dev/null && \
            log "OK: bind $host_apex -> $dst_parent/apex" || true
        return 0
    fi

    # В read-only образе нет каталога apex/ — собираем лёгкую tmpfs-обёртку поверх dst_parent
    if "$BB" mount -t tmpfs -o mode=755 tmpfs "$dst_parent" 2>/dev/null; then
        for sub in "$src_parent"/*; do
            [ -e "$sub" ] || [ -L "$sub" ] || continue
            sbase="$(basename "$sub")"
            [ "$sbase" = "apex" ] && continue
            if [ -L "$sub" ]; then
                cp -P "$sub" "$dst_parent/$sbase"
            elif [ -d "$sub" ]; then
                mkdir -p "$dst_parent/$sbase"
                "$BB" mount --bind "$sub" "$dst_parent/$sbase" 2>/dev/null || true
            elif [ -f "$sub" ]; then
                touch "$dst_parent/$sbase"
                "$BB" mount --bind "$sub" "$dst_parent/$sbase" 2>/dev/null || true
            fi
        done
        mkdir -p "$dst_parent/apex"
        if "$BB" mount --bind "$host_apex" "$dst_parent/apex" 2>/dev/null; then
            log "OK: bind (через tmpfs-обёртку) $host_apex -> $dst_parent/apex"
        fi
    fi
}

# /system/apex
bind_host_subapex /system/apex "$ROOTFS_DIR/system" "$NEWROOT/system"

# /system_ext/apex (учитываем и /system/system_ext, и отдельный /system_ext)
if [ -d "$NEWROOT/system/system_ext" ] && [ ! -L "$NEWROOT/system/system_ext" ]; then
    bind_host_subapex /system_ext/apex "$ROOTFS_DIR/system/system_ext" "$NEWROOT/system/system_ext"
elif [ -d "$NEWROOT/system_ext" ] && [ ! -L "$NEWROOT/system_ext" ]; then
    bind_host_subapex /system_ext/apex "$ROOTFS_DIR/system_ext" "$NEWROOT/system_ext"
fi

# /product/apex (учитываем и /system/product, и отдельный /product)
if [ -d "$NEWROOT/system/product" ] && [ ! -L "$NEWROOT/system/product" ]; then
    bind_host_subapex /product/apex "$ROOTFS_DIR/system/product" "$NEWROOT/system/product"
elif [ -d "$NEWROOT/product" ] && [ ! -L "$NEWROOT/product" ]; then
    bind_host_subapex /product/apex "$ROOTFS_DIR/product" "$NEWROOT/product"
fi

# Проброс APK из гостевых APEX, которых нет в хостовом apexd ColorOS 17 (например, com.android.bt):
# хостовый apexd не сообщает PackageManagerService про com.android.bt, из-за чего пропадает com.android.bluetooth
# и BluetoothManagerService роняет system_server ("No services can handle intent android.bluetooth.IBluetooth").
# Подключаем такие APK (+ их .so в lib/arm64) в /system/system_ext/{app,priv-app} через лёгкую tmpfs-обёртку.
ensure_writable_sysdir() {
    src_dir="$1"
    dst_dir="$2"
    [ -d "$src_dir" ] && [ -d "$dst_dir" ] || return 1
    # Если уже смонтирован наш tmpfs поверх dst_dir — повторно не монтируем
    if grep -q " $dst_dir tmpfs " /proc/mounts 2>/dev/null; then
        return 0
    fi
    "$BB" mount -t tmpfs -o mode=755 tmpfs "$dst_dir" 2>/dev/null || return 1
    for item in "$src_dir"/*; do
        [ -e "$item" ] || [ -L "$item" ] || continue
        ib="$(basename "$item")"
        if [ -L "$item" ]; then
            cp -P "$item" "$dst_dir/$ib"
        elif [ -d "$item" ]; then
            mkdir -p "$dst_dir/$ib"
            "$BB" mount --bind "$item" "$dst_dir/$ib" 2>/dev/null || true
        elif [ -f "$item" ]; then
            touch "$dst_dir/$ib"
            "$BB" mount --bind "$item" "$dst_dir/$ib" 2>/dev/null || true
        fi
    done
    return 0
}

expose_missing_apex_apks() {
    apex_name="$1"
    case "$apex_name" in
        com.android.nfcservices|com.android.nfc|com.google.android.nfcservices|com.google.android.nfc)
            log "ИНФО: пропуск APEX $apex_name (не требуется для запуска и требует APEX-подпись)"
            return 0
            ;;
        com.android.cellbroadcast|com.google.android.cellbroadcast|com.android.cellbroadcastservice|com.google.android.cellbroadcastservice)
            log "ИНФО: пропуск APEX $apex_name (может конфликтовать по подписи с android.uid.networkstack)"
            return 0
            ;;
    esac
    apex_root="$NEWROOT/apex/$apex_name"
    # Пропускаем, если этот APEX есть у хоста (тогда apexd сам передаст его в PackageManagerService)
    [ -d "/apex/$apex_name" ] && return 0
    [ -d "$apex_root" ] || return 0

    chosen_bp=""
    chosen_rp=""
    for bucket in priv-app app; do
        [ -d "$apex_root/$bucket" ] || continue
        for app_dir in "$apex_root/$bucket"/*; do
            [ -d "$app_dir" ] || continue
            app_base="$(basename "$app_dir")"
            # Ищем основной APK внутри каталога приложения APEX
            apk_file=""
            for cand in "$app_dir"/*.apk; do
                if [ -f "$cand" ]; then
                    apk_file="$cand"
                    break
                fi
            done
            [ -n "$apk_file" ] || continue

            src_bucket=""
            dst_bucket=""
            rel_bucket=""
            for base_pair in "system/system_ext:/system_ext" "system/product:/product" "system_ext:/system_ext" "product:/product" "system:/system"; do
                bp="${base_pair%%:*}"
                rp="${base_pair##*:}"
                if [ -d "$ROOTFS_DIR/$bp/$bucket" ] && [ -d "$NEWROOT/$bp/$bucket" ]; then
                    src_bucket="$ROOTFS_DIR/$bp/$bucket"
                    dst_bucket="$NEWROOT/$bp/$bucket"
                    rel_bucket="$rp/$bucket"
                    if [ -z "$chosen_bp" ]; then
                        chosen_bp="$bp"
                        chosen_rp="$rp"
                    fi
                    break
                fi
            done
            if [ -n "$src_bucket" ] && ensure_writable_sysdir "$src_bucket" "$dst_bucket"; then
                clean_name="${app_base%%@*}"
                target_app="$dst_bucket/$clean_name"
                [ -e "$target_app" ] && continue
                mkdir -p "$target_app/lib/arm64"
                apk_name="$(basename "$apk_file")"
                touch "$target_app/$apk_name"
                "$BB" mount --bind "$apk_file" "$target_app/$apk_name" 2>/dev/null || cp -f "$apk_file" "$target_app/$apk_name"
                chmod 644 "$target_app/$apk_name" 2>/dev/null || true

                # Подключаем нативные .so из lib/arm64 приложения и из lib64 самого APEX
                for lib_src in "$app_dir"/lib/arm64/*.so "$apex_root"/lib64/*.so; do
                    [ -f "$lib_src" ] || continue
                    lb="$(basename "$lib_src")"
                    if [ ! -e "$target_app/lib/arm64/$lb" ]; then
                        touch "$target_app/lib/arm64/$lb"
                        "$BB" mount --bind "$lib_src" "$target_app/lib/arm64/$lb" 2>/dev/null || true
                    fi
                done
                log "OK: проброшен APK из гостевого APEX ($apex_name) -> $rel_bucket/$clean_name/$apk_name"
            fi
        done
    done

    # Пробрасываем etc/permissions/*.xml и etc/sysconfig/*.xml из этого гостевого APEX строго в тот же раздел ($chosen_bp),
    # чтобы Android SystemConfig корректно сопоставил <privapp-permissions> с APK (например, com.android.bluetooth)
    for etc_sub in permissions sysconfig; do
        [ -d "$apex_root/etc/$etc_sub" ] || continue
        has_xml=0
        for xprobe in "$apex_root/etc/$etc_sub"/*.xml; do
            if [ -f "$xprobe" ]; then
                has_xml=1
                break
            fi
        done
        [ "$has_xml" -eq 1 ] || continue

        dst_etc=""
        rel_etc=""
        etc_ready=0
        if [ -n "$chosen_bp" ]; then
            if [ -d "$ROOTFS_DIR/$chosen_bp/etc/$etc_sub" ] && [ -d "$NEWROOT/$chosen_bp/etc/$etc_sub" ]; then
                if ensure_writable_sysdir "$ROOTFS_DIR/$chosen_bp/etc/$etc_sub" "$NEWROOT/$chosen_bp/etc/$etc_sub"; then
                    dst_etc="$NEWROOT/$chosen_bp/etc/$etc_sub"
                    rel_etc="$chosen_rp/etc/$etc_sub"
                    etc_ready=1
                fi
            elif [ -d "$ROOTFS_DIR/$chosen_bp/etc" ] && [ -d "$NEWROOT/$chosen_bp/etc" ]; then
                if ensure_writable_sysdir "$ROOTFS_DIR/$chosen_bp/etc" "$NEWROOT/$chosen_bp/etc"; then
                    mkdir -p "$NEWROOT/$chosen_bp/etc/$etc_sub"
                    chmod 755 "$NEWROOT/$chosen_bp/etc/$etc_sub" 2>/dev/null || true
                    dst_etc="$NEWROOT/$chosen_bp/etc/$etc_sub"
                    rel_etc="$chosen_rp/etc/$etc_sub"
                    etc_ready=1
                fi
            fi
        fi

        if [ "$etc_ready" -ne 1 ]; then
            for base_pair in "system/system_ext:/system_ext" "system/product:/product" "system_ext:/system_ext" "product:/product" "system:/system"; do
                bp="${base_pair%%:*}"
                rp="${base_pair##*:}"
                if [ -d "$ROOTFS_DIR/$bp/etc/$etc_sub" ] && [ -d "$NEWROOT/$bp/etc/$etc_sub" ]; then
                    if ensure_writable_sysdir "$ROOTFS_DIR/$bp/etc/$etc_sub" "$NEWROOT/$bp/etc/$etc_sub"; then
                        dst_etc="$NEWROOT/$bp/etc/$etc_sub"
                        rel_etc="$rp/etc/$etc_sub"
                        etc_ready=1
                        break
                    fi
                elif [ -d "$ROOTFS_DIR/$bp/etc" ] && [ -d "$NEWROOT/$bp/etc" ]; then
                    if ensure_writable_sysdir "$ROOTFS_DIR/$bp/etc" "$NEWROOT/$bp/etc"; then
                        mkdir -p "$NEWROOT/$bp/etc/$etc_sub"
                        chmod 755 "$NEWROOT/$bp/etc/$etc_sub" 2>/dev/null || true
                        dst_etc="$NEWROOT/$bp/etc/$etc_sub"
                        rel_etc="$rp/etc/$etc_sub"
                        etc_ready=1
                        break
                    fi
                fi
            done
        fi

        if [ "$etc_ready" -eq 1 ] && [ -n "$dst_etc" ]; then
            xml_exposed=0
            for xml_src in "$apex_root/etc/$etc_sub"/*.xml; do
                [ -f "$xml_src" ] || continue
                xml_dst="$dst_etc/apex_${apex_name}_$(basename "$xml_src")"
                [ -e "$xml_dst" ] && continue
                touch "$xml_dst"
                "$BB" mount --bind "$xml_src" "$xml_dst" 2>/dev/null || cp -f "$xml_src" "$xml_dst" 2>/dev/null || true
                chmod 644 "$xml_dst" 2>/dev/null || true
                xml_exposed=$((xml_exposed + 1))
            done
            if [ "$xml_exposed" -gt 0 ]; then
                log "OK: проброшено $xml_exposed XML из гостевого APEX ($apex_name/etc/$etc_sub) -> $rel_etc"
            fi
        fi
    done
}

# Пробрасываем APK из ВСЕХ гостевых APEX, которых нет в хостовом /apex/ ColorOS 17
for gapex in "$NEWROOT"/apex/*; do
    [ -d "$gapex" ] || continue
    gname="$(basename "$gapex")"
    case "$gname" in *@*) continue ;; esac
    expose_missing_apex_apks "$gname"
done

# Фикс AppSearch (libicing.so <-> libicing_anywhere.so): на Android 17 библиотека может называться libicing_anywhere.so
# или libicing.so, а в linkerconfig хоста /apex/com.android.appsearch/${LIB} отсутствует в namespace.default.search.paths —
# без этого AppSearchManagerService роняет system_server при разблокировке пользователя 0!
APPSEARCH_LIB_DIR="$NEWROOT/apex/com.android.appsearch/lib64"
if [ -d "$APPSEARCH_LIB_DIR" ]; then
    APPSEARCH_ALIAS_SRC=""
    APPSEARCH_ALIAS_DST=""
    if [ ! -e "$APPSEARCH_LIB_DIR/libicing.so" ] && [ -f "$APPSEARCH_LIB_DIR/libicing_anywhere.so" ]; then
        APPSEARCH_ALIAS_SRC="libicing_anywhere.so"
        APPSEARCH_ALIAS_DST="libicing.so"
    elif [ ! -e "$APPSEARCH_LIB_DIR/libicing_anywhere.so" ] && [ -f "$APPSEARCH_LIB_DIR/libicing.so" ]; then
        APPSEARCH_ALIAS_SRC="libicing.so"
        APPSEARCH_ALIAS_DST="libicing_anywhere.so"
    fi
    if [ -n "$APPSEARCH_ALIAS_SRC" ]; then
        rm -rf "$STAGE_DIR/appsearch_lib64"
        mkdir -p "$STAGE_DIR/appsearch_lib64"
        cp -a "$APPSEARCH_LIB_DIR"/. "$STAGE_DIR/appsearch_lib64/" 2>/dev/null || true
        if [ -f "$STAGE_DIR/appsearch_lib64/$APPSEARCH_ALIAS_SRC" ]; then
            ln -sf "$APPSEARCH_ALIAS_SRC" "$STAGE_DIR/appsearch_lib64/$APPSEARCH_ALIAS_DST"
            chmod 755 "$STAGE_DIR/appsearch_lib64" 2>/dev/null || true
            if "$BB" mount --bind "$STAGE_DIR/appsearch_lib64" "$APPSEARCH_LIB_DIR" 2>/dev/null; then
                "$BB" mount -o remount,ro,bind "$APPSEARCH_LIB_DIR" 2>/dev/null || true
                log "OK [AppSearch]: создан алиас ${APPSEARCH_ALIAS_DST} -> ${APPSEARCH_ALIAS_SRC} в /apex/com.android.appsearch/lib64"
            fi
        else
            log "ПРЕДУПРЕЖДЕНИЕ [AppSearch]: не удалось скопировать $APPSEARCH_ALIAS_SRC в $STAGE_DIR/appsearch_lib64, bind пропущен"
            rm -rf "$STAGE_DIR/appsearch_lib64"
        fi
    fi
fi

# Добавляем /apex/com.android.appsearch/${LIB} в гостевой linkerconfig/ld.config.txt (строго в приватном namespace, по секциям без дублей)
if [ -r /linkerconfig/ld.config.txt ] && [ -f "$NEWROOT/linkerconfig/ld.config.txt" ]; then
    GUEST_LD_CFG="$STAGE_DIR/guest_ld.config.txt"
    if "$BB" awk '
        function flush_section(    i, search_done, perm_done) {
            search_done = has_search_appsearch
            perm_done = has_perm_appsearch
            for (i = 0; i < n; i++) {
                print lines[i]
                if (!search_done && lines[i] ~ /^namespace\.default\.search\.paths[[:space:]]*=/) {
                    print "namespace.default.search.paths += /apex/com.android.appsearch/${LIB}"
                    search_done = 1
                }
                if (!perm_done && lines[i] ~ /^namespace\.default\.permitted\.paths[[:space:]]*[+]?=/) {
                    print "namespace.default.permitted.paths += /apex/com.android.appsearch/${LIB}"
                    perm_done = 1
                }
            }
            n = 0
            has_search_appsearch = 0
            has_perm_appsearch = 0
        }
        /^\[.*\]$/ {
            flush_section()
            print
            next
        }
        {
            lines[n++] = $0
            if ($0 ~ /^namespace\.default\.search\.paths[[:space:]]*[+]?=.*\/apex\/com\.android\.appsearch\//) {
                has_search_appsearch = 1
            }
            if ($0 ~ /^namespace\.default\.permitted\.paths[[:space:]]*[+]?=.*\/apex\/com\.android\.appsearch\//) {
                has_perm_appsearch = 1
            }
        }
        END {
            flush_section()
        }
    ' /linkerconfig/ld.config.txt > "$GUEST_LD_CFG" 2>/dev/null && [ -s "$GUEST_LD_CFG" ]; then
        chmod 644 "$GUEST_LD_CFG" 2>/dev/null || true
        if "$BB" mount --bind "$GUEST_LD_CFG" "$NEWROOT/linkerconfig/ld.config.txt" 2>/dev/null; then
            "$BB" mount -o remount,ro,bind "$NEWROOT/linkerconfig/ld.config.txt" 2>/dev/null || true
            log "OK [linkerconfig]: добавлен /apex/com.android.appsearch/\${LIB} в namespace.default"
        fi
    fi
fi

# Инъекция системного приложения «Back to ColorOS» прямо в лаунчер гостевого GSI
BACK_APK="$STAGE_DIR/scripts/BackToColorOS.apk"
[ -s "$BACK_APK" ] || BACK_APK="$BIN_DIR/BackToColorOS.apk"
BACK_INJECTED=0
if [ -s "$BACK_APK" ]; then
    for base_pair in "system/system_ext:/system_ext" "system/product:/product" "system_ext:/system_ext" "product:/product" "system:/system"; do
        bp="${base_pair%%:*}"
        rp="${base_pair##*:}"
        if [ -d "$ROOTFS_DIR/$bp/app" ] && [ -d "$NEWROOT/$bp/app" ]; then
            if ensure_writable_sysdir "$ROOTFS_DIR/$bp/app" "$NEWROOT/$bp/app"; then
                if mkdir -p "$NEWROOT/$bp/app/BackToColorOS" 2>/dev/null \
                    && cp -f "$BACK_APK" "$NEWROOT/$bp/app/BackToColorOS/BackToColorOS.apk" 2>/dev/null \
                    && [ -s "$NEWROOT/$bp/app/BackToColorOS/BackToColorOS.apk" ]; then
                    chmod 755 "$NEWROOT/$bp/app/BackToColorOS" 2>/dev/null || true
                    chmod 644 "$NEWROOT/$bp/app/BackToColorOS/BackToColorOS.apk" 2>/dev/null || true
                    BACK_INJECTED=1
                    log "OK: приложение Back to ColorOS внедрено -> $rp/app/BackToColorOS/BackToColorOS.apk"
                    break
                else
                    log "WARN: не удалось скопировать BackToColorOS.apk в $rp/app/BackToColorOS, пробуем следующий каталог"
                fi
            else
                log "WARN: каталог $rp/app недоступен для записи, пробуем следующий"
            fi
        fi
    done
    if [ "$BACK_INJECTED" -ne 1 ]; then
        log "WARN: не удалось внедрить BackToColorOS.apk ни в один системный каталог app"
    fi
else
    log "WARN: BackToColorOS.apk не найден или пуст ($STAGE_DIR/scripts/BackToColorOS.apk, $BIN_DIR/BackToColorOS.apk)"
fi

# Строгая изоляция данных гостя (по умолчанию активна): монтируем исключительно $GUEST_DATA_DIR в /data
if [ -f "$FLAGS_DIR/isolate_guest" ]; then
    log "Строгий режим изоляции данных активен: /data -> $GUEST_DATA_DIR."
fi
"$BB" mount --bind "$GUEST_DATA_DIR" "$NEWROOT/data"

# Только чтение (RO) для /data/apex хоста, чтобы apexd-ссылки не ломались при сохранении изоляции
if [ -d /data/apex ]; then
    mkdir -p "$NEWROOT/data/apex"
    if "$BB" mount --bind /data/apex "$NEWROOT/data/apex" 2>/dev/null; then
        "$BB" mount -o remount,ro,bind "$NEWROOT/data/apex" 2>/dev/null || true
    fi
fi

# Копируем бинарники контейнера (с предварительным rm -f для защиты от ETXTBSY)
mkdir -p "$NEWROOT/data/local/tmp/gsi_bin"
rm -f "$NEWROOT/data/local/tmp/gsi_bin/busybox" "$NEWROOT/data/local/tmp/gsi_bin/resetprop"
cp -f "$BB" "$NEWROOT/data/local/tmp/gsi_bin/busybox"
chmod 755 "$NEWROOT/data/local/tmp/gsi_bin/busybox"
for rp_cand in \
    /data/adb/ksu/bin/resetprop \
    /data/adb/magisk/resetprop \
    /data/adb/ap/bin/resetprop \
    /debug_ramdisk/resetprop \
    /sbin/resetprop \
    "$(command -v resetprop 2>/dev/null || true)"; do
    if [ -n "$rp_cand" ] && [ -x "$rp_cand" ]; then
        cp -f "$rp_cand" "$NEWROOT/data/local/tmp/gsi_bin/resetprop"
        chmod 755 "$NEWROOT/data/local/tmp/gsi_bin/resetprop"
        break
    fi
done
for helper in zygote_exec binder_bridge lmkd_stub bpf_map_pin; do
    src_helper="$STAGE_DIR/scripts/$helper"
    [ -f "$src_helper" ] || src_helper="$BIN_DIR/$helper"
    if [ -f "$src_helper" ]; then
        rm -f "$NEWROOT/data/local/tmp/gsi_bin/$helper"
        cp -f "$src_helper" "$NEWROOT/data/local/tmp/gsi_bin/$helper"
        chmod 755 "$NEWROOT/data/local/tmp/gsi_bin/$helper"
    fi
done
for helper in lazy_services.txt noop_true fix_app_dirs.sh ensure_app_storage.sh; do
    if [ -f "$BIN_DIR/$helper" ]; then
        rm -f "$NEWROOT/data/local/tmp/gsi_bin/$helper"
        cp -f "$BIN_DIR/$helper" "$NEWROOT/data/local/tmp/gsi_bin/$helper"
        chmod 755 "$NEWROOT/data/local/tmp/gsi_bin/$helper"
    fi
done
# Резервная копия BackToColorOS.apk для fallback-установки через pm install в switch_to_gsi.sh
if [ -s "$BACK_APK" ]; then
    mkdir -p "$NEWROOT/data/local/tmp/gsi_bin"
    rm -f "$NEWROOT/data/local/tmp/gsi_bin/BackToColorOS.apk"
    if cp -f "$BACK_APK" "$NEWROOT/data/local/tmp/gsi_bin/BackToColorOS.apk" 2>/dev/null \
        && [ -s "$NEWROOT/data/local/tmp/gsi_bin/BackToColorOS.apk" ]; then
        chmod 644 "$NEWROOT/data/local/tmp/gsi_bin/BackToColorOS.apk" 2>/dev/null || true
        log "OK: резервная копия BackToColorOS.apk сохранена в /data/local/tmp/gsi_bin/BackToColorOS.apk"
    else
        log "WARN: не удалось сохранить резервную копию BackToColorOS.apk в /data/local/tmp/gsi_bin/"
    fi
fi

# ЖЁСТКАЯ ЗАЩИТА РАЗДЕЛОВ ХОСТА И СОКЕТОВ:
# 1) Перекрываем /dev/block и /dev/bsg полностью пустым read-only tmpfs (гость не видит misc, userdata, dm-*, UFS;
#    ro.frp.pst очищается в памяти через resetprop -n в switch_to_gsi.sh, чтобы PersistentDataBlockService был безопасно пропущен)
mkdir -p "$NEWROOT/dev/block"
"$BB" mount -t tmpfs -o mode=555,ro tmpfs "$NEWROOT/dev/block"
if [ -d "$NEWROOT/dev/bsg" ]; then
    "$BB" mount -t tmpfs -o mode=555,ro tmpfs "$NEWROOT/dev/bsg" 2>/dev/null || true
fi

# 2) Маскируем сырые блочные/UFS/watchdog-устройства напрямую в /dev/ через /dev/null
for rawdev in "$NEWROOT"/dev/sg* "$NEWROOT"/dev/watchdog* "$NEWROOT"/dev/mem "$NEWROOT"/dev/kmem \
              "$NEWROOT"/dev/mtd* "$NEWROOT"/dev/sd[a-z]* "$NEWROOT"/dev/dm-* "$NEWROOT"/dev/loop*; do
    [ -e "$rawdev" ] && [ ! -d "$rawdev" ] || continue
    "$BB" mount --bind /dev/null "$rawdev" 2>/dev/null || true
done

# 3) Приватный /dev/socket tmpfs со строгим белым списком безопасных сокетов хоста:
# полностью отрезаем хостовые /dev/socket/uncrypt, vold, cryptd, installd, recovery, otapreopt!
mkdir -p "$NEWROOT/dev/socket"
"$BB" mount -t tmpfs -o mode=755 tmpfs "$NEWROOT/dev/socket"
SOCK_ALLOWED=0
for sname in logd logdr logdw dnsproxyd fwmarkd mdns property_service \
             tombstoned_crash tombstoned_java_trace tombstoned_intercept; do
    if [ -S "/dev/socket/$sname" ]; then
        touch "$NEWROOT/dev/socket/$sname"
        if "$BB" mount --bind "/dev/socket/$sname" "$NEWROOT/dev/socket/$sname" 2>/dev/null; then
            SOCK_ALLOWED=$((SOCK_ALLOWED + 1))
        fi
    fi
done
log "OK [БЕЗОПАСНОСТЬ]: /dev/block (RO пуст), сырые /dev/sg*|watchdog* скрыты, /dev/socket изолирован (белый список: $SOCK_ALLOWED сокетов)."

# 4) Маскируем /system/bin/uncrypt заглушкой noop_true (защита от записи команд сброса)
if [ -f "$NEWROOT/system/bin/uncrypt" ] && [ -x "$BIN_DIR/noop_true" ]; then
    "$BB" mount --bind "$BIN_DIR/noop_true" "$NEWROOT/system/bin/uncrypt" 2>/dev/null || true
fi

# Выполняем pivot_root в новый корень гостя
log "Выполнение pivot_root в новый корень..."
cd "$NEWROOT"
if ! "$BB" pivot_root . postinstall; then
    log "Резервный путь: bind-монтирование корня на себя перед pivot_root..."
    "$BB" mount --bind . .
    "$BB" pivot_root . postinstall
fi

# Переключаем busybox, PATH и базовые переменные Android внутрь нового корня
# (нужно ДО запуска гостевых installd, artd, keystore2, gatekeeperd и vold!)
BB="/data/local/tmp/gsi_bin/busybox"
export PATH="/product/bin:/apex/com.android.runtime/bin:/apex/com.android.art/bin:/system_ext/bin:/system/bin:/system/xbin:/odm/bin:/vendor/bin:/data/local/tmp/gsi_bin"
export ANDROID_ROOT="/system"
export ANDROID_DATA="/data"
export ANDROID_STORAGE="/storage"
export ANDROID_ART_ROOT="/apex/com.android.art"
export ANDROID_I18N_ROOT="/apex/com.android.i18n"
export ANDROID_TZDATA_ROOT="/apex/com.android.tzdata"
export ANDROID_ASSETS="/system/app"
export EXTERNAL_STORAGE="/sdcard"

# Монтируем /proc внутри гостя
"$BB" mount -t proc proc /proc

# С этого момента пишем лог прямо в гостевой /data/local/tmp/gsi_inner.log (на хосте это guest_data/local/tmp/gsi_inner.log)
exec >> "$INNER_LOG" 2>&1
log "=== pivot_root выполнен успешно, /proc смонтирован ==="
log "Проверка APEX-каталогов после pivot: system=$(ls /system/apex 2>/dev/null | wc -l), system_ext=$(ls /system_ext/apex 2>/dev/null | wc -l), product=$(ls /product/apex 2>/dev/null | wc -l)"
BPF_TOP="$(ls /sys/fs/bpf 2>/dev/null | tr '\n' ' ' || true)"
BPF_NETD="$(ls /sys/fs/bpf/netd_shared 2>/dev/null | tr '\n' ' ' || true)"
BPF_PERM_MAP="нет"
if [ -e /sys/fs/bpf/netd_shared/map_netd_uid_permission_map ]; then
    BPF_PERM_MAP="есть"
fi
log "Диагностика BPF: /sys/fs/bpf=[${BPF_TOP:-пусто}]; netd_shared=[${BPF_NETD:-пусто}]; map_netd_uid_permission_map=${BPF_PERM_MAP}"

# Логируем DAC-права каталога и целевых карт хоста ДО наложения гостевого оверлея
for bp_path in /sys/fs/bpf/netd_shared \
               /sys/fs/bpf/netd_shared/map_netd_configuration_map \
               /sys/fs/bpf/netd_shared/map_netd_iface_index_name_map \
               /sys/fs/bpf/netd_shared/map_netd_l4s_accecn_enabled_map \
               /sys/fs/bpf/netd_shared/map_netd_data_saver_enabled_map; do
    if [ -e "$bp_path" ] || [ -L "$bp_path" ]; then
        BP_STAT="$(stat -c '%a %u:%g %n' "$bp_path" 2>/dev/null || "$BB" stat -c '%a %u:%g %n' "$bp_path" 2>/dev/null || echo "ошибка stat $bp_path")"
        log "DAC BPF: $BP_STAT"
    else
        log "DAC BPF: отсутствует $bp_path"
    fi
done

# Приватный оверлей /sys/fs/bpf/netd_shared для гостя (хост никогда не затрагивается):
# создаём приватный bpffs и подменяем только отсутствующие на хосте карты (ENOENT)
# или карты с закрытым битом чтения для others (EACCES, например 0460/0060/000/400),
# сохраняя живые читаемые карты хоста в tmpfs-обёртке для BpfNetMaps/BpfInterfaceMapHelper.
if [ -d /sys/fs/bpf/netd_shared ] && [ -x /data/local/tmp/gsi_bin/bpf_map_pin ]; then
    BPF_PRIV="/data/local/tmp/gsi_bpf"
    BPF_STAGE="/data/local/tmp/gsi_netd_shared"
    "$BB" mkdir -p "$BPF_PRIV" 2>/dev/null || true
    if BPF_MNT_ERR="$("$BB" mount -t bpf -o nodev,noexec,nosuid bpf "$BPF_PRIV" 2>&1)"; then
        BPF_PRIV_MAPS=""
        BPF_KEPT_LIVE=""
        for spec in \
            "map_netd_uid_permission_map:4:1:5000:1" \
            "map_netd_configuration_map:4:4:2:2" \
            "map_netd_iface_index_name_map:4:16:1000:1" \
            "map_netd_l4s_accecn_enabled_map:4:1:1:2" \
            "map_netd_local_net_blocked_uid_map:4:1:5000:1" \
            "map_netd_data_saver_enabled_map:4:1:1:2" \
            "map_netd_uid_owner_map:4:8:4000:1" \
            "map_netd_uid_counterset_map:4:1:2000:1" \
            "map_netd_ingress_discard_map:16:8:100:1" \
            "map_netd_cookie_tag_map:8:8:10000:1" \
            "map_netd_app_uid_stats_map:4:32:10000:1" \
            "map_netd_stats_map_A:16:32:5000:1" \
            "map_netd_stats_map_B:16:32:5000:1" \
            "map_netd_iface_stats_map:4:32:1000:1"; do
            mname="${spec%%:*}"
            mrest="${spec#*:}"
            mk="${mrest%%:*}"
            mrest="${mrest#*:}"
            mv="${mrest%%:*}"
            mrest="${mrest#*:}"
            me="${mrest%%:*}"
            mt="${mrest#*:}"
            host_map="/sys/fs/bpf/netd_shared/$mname"
            need_priv=0
            if [ ! -e "$host_map" ]; then
                need_priv=1
            else
                host_mode="$(stat -c '%a' "$host_map" 2>/dev/null || "$BB" stat -c '%a' "$host_map" 2>/dev/null || echo "")"
                case "$host_mode" in
                    *[4567])
                        need_priv=0
                        ;;
                    *)
                        need_priv=1
                        ;;
                esac
            fi
            if [ "$need_priv" -eq 0 ]; then
                BPF_KEPT_LIVE="${BPF_KEPT_LIVE:+$BPF_KEPT_LIVE }$mname"
                continue
            fi
            mpin="$BPF_PRIV/$mname"
            if BPF_PIN_ERR="$(/data/local/tmp/gsi_bin/bpf_map_pin "$mpin" "$mk" "$mv" "$me" "$mt" 2>&1)" && [ -e "$mpin" ]; then
                chown 0:1000 "$mpin" 2>/dev/null || true
                chmod 0666 "$mpin" 2>/dev/null || true
                BPF_PRIV_MAPS="${BPF_PRIV_MAPS:+$BPF_PRIV_MAPS }$mname"
            else
                log "ПРЕДУПРЕЖДЕНИЕ [BPF]: bpf_map_pin не смог создать $mpin: ${BPF_PIN_ERR:-ошибка}"
            fi
        done
        log "Статус BPF-карт: kept_live=[${BPF_KEPT_LIVE:-нет}]; priv_created=[${BPF_PRIV_MAPS:-нет}]"
        if [ -n "$BPF_PRIV_MAPS" ]; then
            "$BB" mkdir -p "$BPF_STAGE" 2>/dev/null || true
            if BPF_STAGE_ERR="$("$BB" mount -t tmpfs -o mode=755 tmpfs "$BPF_STAGE" 2>&1)"; then
                for bentry in /sys/fs/bpf/netd_shared/*; do
                    [ -e "$bentry" ] || [ -L "$bentry" ] || continue
                    bname="$(basename "$bentry")"
                    case " $BPF_PRIV_MAPS " in
                        *" $bname "*) continue ;;
                    esac
                    if [ -d "$bentry" ]; then
                        "$BB" mkdir -p "$BPF_STAGE/$bname" 2>/dev/null || true
                    else
                        touch "$BPF_STAGE/$bname" 2>/dev/null || true
                    fi
                    "$BB" mount --bind "$bentry" "$BPF_STAGE/$bname" 2>/dev/null || true
                done
                BPF_MOUNTED_MAPS=""
                for mname in $BPF_PRIV_MAPS; do
                    mpin="$BPF_PRIV/$mname"
                    if touch "$BPF_STAGE/$mname" 2>/dev/null && \
                       BPF_MAP_BIND_ERR="$("$BB" mount --bind "$mpin" "$BPF_STAGE/$mname" 2>&1)"; then
                        BPF_MOUNTED_MAPS="${BPF_MOUNTED_MAPS:+$BPF_MOUNTED_MAPS }$mname"
                    else
                        log "ПРЕДУПРЕЖДЕНИЕ [BPF]: не удалось привязать $mpin в staging-каталог: ${BPF_MAP_BIND_ERR:-ошибка}"
                    fi
                done
                if [ -n "$BPF_MOUNTED_MAPS" ]; then
                    chmod 0755 "$BPF_STAGE" 2>/dev/null || true
                    if BPF_OVL_ERR="$("$BB" mount --rbind "$BPF_STAGE" /sys/fs/bpf/netd_shared 2>&1)"; then
                        log "OK [BPF]: оверлей /sys/fs/bpf/netd_shared активен (rbind, kept_live=[${BPF_KEPT_LIVE:-нет}], priv_created=[${BPF_MOUNTED_MAPS}])."
                        log "DAC BPF [после]: $(stat -c '%a %u:%g %n' /sys/fs/bpf/netd_shared/map_netd_configuration_map 2>/dev/null || echo N/A)"
                    else
                        log "ПРЕДУПРЕЖДЕНИЕ [BPF]: не удалось смонтировать оверлей /sys/fs/bpf/netd_shared: ${BPF_OVL_ERR:-ошибка}"
                        for mname in $BPF_MOUNTED_MAPS; do
                            "$BB" umount "$BPF_STAGE/$mname" 2>/dev/null || true
                        done
                        "$BB" umount -l "$BPF_STAGE" 2>/dev/null || true
                    fi
                else
                    log "ПРЕДУПРЕЖДЕНИЕ [BPF]: ни одна приватная карта не привязана в staging-каталог."
                    "$BB" umount -l "$BPF_STAGE" 2>/dev/null || true
                fi
            else
                log "ПРЕДУПРЕЖДЕНИЕ [BPF]: не удалось смонтировать tmpfs $BPF_STAGE: ${BPF_STAGE_ERR:-ошибка}"
            fi
        else
            log "OK [BPF]: все целевые карты хоста доступны на чтение; оверлей не требуется (kept_live=[${BPF_KEPT_LIVE:-нет}])."
            "$BB" umount -l "$BPF_PRIV" 2>/dev/null || true
        fi
    else
        log "ПРЕДУПРЕЖДЕНИЕ [BPF]: не удалось смонтировать приватный bpffs $BPF_PRIV: ${BPF_MNT_ERR:-ошибка}"
    fi
fi

# Отмонтируем старый хостовый корень в режиме строгой изоляции (гость не видит /postinstall/data)
"$BB" umount -l /postinstall 2>/dev/null || true

# ПРОВЕРКА ИЗОЛЯЦИИ №1: /dev/block ОБЯЗАН существовать и быть полностью пустым (0 узлов внутри),
# а опасные хостовые сокеты отсутствовать!
if ! "$BB" find /dev/block -maxdepth 0 >/dev/null 2>&1; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: /dev/block недоступен для проверки! Аварийная остановка запуска."
    exit 1
fi
DEV_BLOCK_ENTRIES="$("$BB" find /dev/block -mindepth 1 2>/dev/null || true)"
if [ -n "$DEV_BLOCK_ENTRIES" ]; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: /dev/block не пуст ($DEV_BLOCK_ENTRIES)! Аварийная остановка запуска для защиты хоста."
    exit 1
fi
for bad_sock in uncrypt vold cryptd installd recovery otapreopt; do
    if [ -e "/dev/socket/$bad_sock" ]; then
        log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: обнаружен хостовый сокет /dev/socket/$bad_sock! Аварийная остановка."
        exit 1
    fi
done
log "OK [БЕЗОПАСНОСТЬ]: /dev/block пуст, опасные сокеты хоста отсутствуют, /cache и /metadata изолированы."

# Запуск гостевой заглушки lmkd_stub (устраняет 15–24 с зависания блокировки ActivityManager и Watchdog kill)
if [ -x /data/local/tmp/gsi_bin/lmkd_stub ]; then
    rm -f /dev/socket/lmkd 2>/dev/null || true
    /data/local/tmp/gsi_bin/lmkd_stub /dev/socket/lmkd > /data/local/tmp/gsi_lmkd_stub.log 2>&1 &
    LMKD_PID="$!"
    echo "$LMKD_PID" > /data/local/tmp/gsi_lmkd_stub.pid
    li=0
    while [ ! -S /dev/socket/lmkd ] && kill -0 "$LMKD_PID" 2>/dev/null && [ "$li" -lt 10 ]; do
        "$BB" usleep 200000 2>/dev/null || sleep 1
        li=$((li + 1))
    done
    if [ -S /dev/socket/lmkd ]; then
        log "OK: гостевой lmkd_stub запущен (PID=$LMKD_PID, /dev/socket/lmkd готов)."
    else
        log "ПРЕДУПРЕЖДЕНИЕ: гостевой lmkd_stub запущен (PID=$LMKD_PID), но /dev/socket/lmkd не появился."
    fi
fi

# ПРОВЕРКА ИЗОЛЯЦИИ №2 (ОБЯЗАТЕЛЬНАЯ, БЕЗ ОТКАТА НА ОБЩИЙ BINDER ХОСТА!):
# Поднимаем собственный приватный экземпляр binderfs + binder_bridge + гостевой servicemanager.
# Хостовые vold, installd, artd, keystore2, gatekeeperd, weaver, recovery физически недоступны гостю!
log "Настройка обязательного приватного binderfs и binder_bridge..."
BINDER_PRIV="/data/local/tmp/gsi_binderfs"
BRIDGE_BIN="/data/local/tmp/gsi_bin/binder_bridge"
BRIDGE_READY="/data/local/tmp/gsi_bridge_ready"
LAZY_FILE="/data/local/tmp/gsi_bin/lazy_services.txt"

if [ ! -x "$BRIDGE_BIN" ]; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: $BRIDGE_BIN отсутствует! Запуск без изоляции binder ЗАПРЕЩЁН."
    [ -n "${LMKD_PID:-}" ] && kill -9 "$LMKD_PID" 2>/dev/null || true
    exit 1
fi

mkdir -p "$BINDER_PRIV"
rm -f "$BRIDGE_READY"
if ! "$BB" mount -t binder binder "$BINDER_PRIV" 2>/dev/null; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: ядро отклонило mount -t binder (приватный binderfs)! Отмена запуска."
    [ -n "${LMKD_PID:-}" ] && kill -9 "$LMKD_PID" 2>/dev/null || true
    exit 1
fi
chmod 666 "$BINDER_PRIV/binder" "$BINDER_PRIV/hwbinder" "$BINDER_PRIV/vndbinder" 2>/dev/null || true
chmod 0771 /data 2>/dev/null || true
chmod 755 /data/local "$BINDER_PRIV" /data/local/tmp/gsi_bin 2>/dev/null || true
chmod 1777 /data/local/tmp 2>/dev/null || chmod 777 /data/local/tmp 2>/dev/null || true
[ -f "$LAZY_FILE" ] && chmod 644 "$LAZY_FILE" 2>/dev/null || true

# Запускаем binder_bridge ДО перекрытия /dev/binderfs/*, чтобы мост открыл HOST binder и GUEST $BINDER_PRIV/binder
HOST_BINDER="/dev/binderfs/binder"
[ -e "$HOST_BINDER" ] || HOST_BINDER="/dev/binder"
rm -f /data/local/tmp/gsi_bridge.log
# Определяем гостя HyperOS/MIUI по путям корневой ФС после pivot_root (без getprop)
IS_MIUI_GUEST=0
if [ -d /system/priv-app/MiuiSystemUI ] || \
   [ -d /system_ext/priv-app/MiuiSystemUI ] || \
   [ -d /product/priv-app/MiuiSystemUI ] || \
   [ -d /system/priv-app/MiuiHome ] || \
   [ -d /system_ext/priv-app/MiuiHome ] || \
   [ -d /product/priv-app/MiuiHome ] || \
   grep -qiE '^ro\.(mi\.os|miui)\.version' /system/build.prop 2>/dev/null; then
    IS_MIUI_GUEST=1
fi
if [ "$IS_MIUI_GUEST" -eq 1 ]; then
    log "Обнаружен гость HyperOS/MIUI: включаем --deny-camera для binder_bridge."
    if [ -f "$LAZY_FILE" ]; then
        "$BRIDGE_BIN" "$HOST_BINDER" "$BINDER_PRIV/binder" "$BRIDGE_READY" "$LAZY_FILE" --deny-camera > /data/local/tmp/gsi_bridge.log 2>&1 &
    else
        "$BRIDGE_BIN" "$HOST_BINDER" "$BINDER_PRIV/binder" "$BRIDGE_READY" --deny-camera > /data/local/tmp/gsi_bridge.log 2>&1 &
    fi
else
    log "Гость не HyperOS/MIUI: запускаем binder_bridge без --deny-camera (media.camera доступен)."
    if [ -f "$LAZY_FILE" ]; then
        "$BRIDGE_BIN" "$HOST_BINDER" "$BINDER_PRIV/binder" "$BRIDGE_READY" "$LAZY_FILE" > /data/local/tmp/gsi_bridge.log 2>&1 &
    else
        "$BRIDGE_BIN" "$HOST_BINDER" "$BINDER_PRIV/binder" "$BRIDGE_READY" > /data/local/tmp/gsi_bridge.log 2>&1 &
    fi
fi
BRIDGE_PID="$!"
echo "$BRIDGE_PID" > /data/local/tmp/gsi_bridge.pid
# Ждём, пока binder_bridge откроет хостовый binder (строка "host context:"), до его перекрытия приватным binderfs
bhi=0
while [ "$bhi" -lt 25 ]; do
    if grep -q "host context:" /data/local/tmp/gsi_bridge.log 2>/dev/null; then
        break
    fi
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
        break
    fi
    "$BB" usleep 200000 2>/dev/null || sleep 1
    bhi=$((bhi + 1))
done
if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: binder_bridge завершился до инициализации host context (см. /data/local/tmp/gsi_bridge.log)!"
    [ -n "${LMKD_PID:-}" ] && kill -9 "$LMKD_PID" 2>/dev/null || true
    exit 1
fi

# Перекрываем системный binder и hwbinder нашим приватным binderfs.
# ВАЖНО: /dev/binderfs/vndbinder ОСТАВЛЯЕМ ХОСТОВЫМ, т.к. там работают исключительно
# аппаратные vendor HAL без опасных сервисов! Fail-closed: каждый существующий узел binder обязан быть перекрыт.
BINDER_MOUNTED=0
BINDER_FAILED=0
for bdev in binder hwbinder; do
    if [ -e "$BINDER_PRIV/$bdev" ] && [ -e "/dev/binderfs/$bdev" ]; then
        if "$BB" mount --bind "$BINDER_PRIV/$bdev" "/dev/binderfs/$bdev" 2>/dev/null; then
            if [ "$bdev" = "binder" ]; then
                BINDER_MOUNTED=1
            fi
        elif [ "$bdev" = "binder" ]; then
            BINDER_FAILED=1
        fi
    fi
    if [ -e "$BINDER_PRIV/$bdev" ] && [ -e "/dev/$bdev" ] && [ ! -L "/dev/$bdev" ]; then
        if "$BB" mount --bind "$BINDER_PRIV/$bdev" "/dev/$bdev" 2>/dev/null; then
            if [ "$bdev" = "binder" ]; then
                BINDER_MOUNTED=1
            fi
        elif [ "$bdev" = "binder" ]; then
            BINDER_FAILED=1
        fi
    fi
done
if [ "$BINDER_MOUNTED" -ne 1 ] || [ "$BINDER_FAILED" -ne 0 ]; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: не удалось надёжно перекрыть все узлы /dev/binderfs/binder и /dev/binder приватным binderfs! Отмена запуска."
    kill -9 "$BRIDGE_PID" 2>/dev/null || true
    [ -n "${LMKD_PID:-}" ] && kill -9 "$LMKD_PID" 2>/dev/null || true
    exit 1
fi

# Запускаем собственные менеджеры сервисов гостя на приватном binder/hwbinder
/system/bin/servicemanager > /data/local/tmp/gsi_sm.log 2>&1 &
SM_PID="$!"
echo "$SM_PID" > /data/local/tmp/gsi_sm.pid

if [ -x /system/bin/hwservicemanager ]; then
    /system/bin/hwservicemanager > /data/local/tmp/gsi_hwsm.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_hwsm.pid
fi

# Ждём готовности binder_bridge (до 30 секунд). Без него — ЖЁСТКИЙ ОТКАЗ запуска!
bi=0
while [ ! -f "$BRIDGE_READY" ] && kill -0 "$BRIDGE_PID" 2>/dev/null && [ "$bi" -lt 60 ]; do
    sleep 1
    bi=$((bi + 1))
done

if [ ! -f "$BRIDGE_READY" ]; then
    log "ФАТАЛЬНО [БЕЗОПАСНОСТЬ]: binder_bridge не вышел на готовность (см. /data/local/tmp/gsi_bridge.log)!"
    log "Откат на общий binder хоста ЗАПРЕЩЁН. Завершаем контейнер без запуска zygote."
    kill -9 "$BRIDGE_PID" "$SM_PID" 2>/dev/null || true
    [ -n "${LMKD_PID:-}" ] && kill -9 "$LMKD_PID" 2>/dev/null || true
    exit 1
fi
log "OK [БЕЗОПАСНОСТЬ]: приватный binderfs + binder_bridge активны ($(grep 'sync:' /data/local/tmp/gsi_bridge.log 2>/dev/null | tail -n 1 || echo ready))."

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

# Настройка /data_mirror, /data/data и /data/user/0 (ОБА реальные каталоги + mount --bind /data/data /data/user/0).
# Это повторяет схему хоста и одновременно устраняет:
# - ошибку vold_prepare_subdirs (ENOTDIR: Not a directory: /data/user/0) из r48;
# - ошибку Zygote/webview_zygote (ELOOP: Too many symbolic links encountered: /data/data) из r49.
log "Настройка /data_mirror, /data/data и /data/user/0 (bind-mount /data/data -> /data/user/0)..."
if [ -L /data/data ] || { [ -e /data/data ] && [ ! -d /data/data ]; }; then
    rm -f /data/data
fi
mkdir -p /data/data

if [ -L /data/user/0 ] || { [ -e /data/user/0 ] && [ ! -d /data/user/0 ]; }; then
    rm -f /data/user/0
fi
mkdir -p /data/user /data/user/0 /data/user_de/0 /data/misc_ce/0 /data/misc_de/0 /data/misc/profiles/cur /data/misc/profiles/ref
chown 1000:1000 /data/data /data/user /data/user/0 2>/dev/null || true
chmod 0771 /data/data /data/user /data/user/0 2>/dev/null || true

if awk -v p="/data/user/0" '$2 == p || index($2, p "/") == 1 { found=1 } END { exit !found }' /proc/mounts 2>/dev/null; then
    log "ИНФО: /data/user/0 уже смонтирован — миграция и повторный bind-mount пропущены."
else
    if [ -n "$(ls -A /data/user/0 2>/dev/null || true)" ]; then
        log "Обратная миграция содержимого каталога /data/user/0 -> /data/data..."
        MIGRATE_OK=1
        migrate_dir_merge /data/user/0 /data/data
        if [ "$MIGRATE_OK" -ne 1 ]; then
            backup_dir="/data/user_0.bak.$$"
            log "ПРЕДУПРЕЖДЕНИЕ: неполная миграция /data/user/0 — остаток перемещён в $backup_dir (данные сохранены)."
            mv /data/user/0 "$backup_dir" 2>/dev/null || true
            mkdir -p /data/user/0
            chown 1000:1000 /data/user/0 2>/dev/null || true
            chmod 0771 /data/user/0 2>/dev/null || true
        fi
    fi
    if BIND_ERR="$("$BB" mount --bind /data/data /data/user/0 2>&1)"; then
        log "OK: bind-mount /data/data -> /data/user/0 выполнен."
    else
        log "ОШИБКА: не удалось выполнить bind-mount /data/data -> /data/user/0: ${BIND_ERR:-ошибка}"
    fi
fi

"$BB" mount -t tmpfs -o mode=755 tmpfs /data_mirror 2>/dev/null || true
mkdir -p /data_mirror/data_de/null/0 /data_mirror/data_ce/null/0 \
    /data_mirror/misc_ce/null/0 /data_mirror/misc_de/null/0 \
    /data_mirror/cur_profiles /data_mirror/ref_profiles
chmod -R 777 /data_mirror
"$BB" mount --bind /data/user_de/0 /data_mirror/data_de/null/0 2>/dev/null || true
"$BB" mount --bind /data/data /data_mirror/data_ce/null/0 2>/dev/null || true
"$BB" mount --bind /data/misc_ce/0 /data_mirror/misc_ce/null/0 2>/dev/null || true
"$BB" mount --bind /data/misc_de/0 /data_mirror/misc_de/null/0 2>/dev/null || true
"$BB" mount --bind /data/misc/profiles/cur /data_mirror/cur_profiles 2>/dev/null || true
"$BB" mount --bind /data/misc/profiles/ref /data_mirror/ref_profiles 2>/dev/null || true

# Настройка эмулируемого хранилища /storage/emulated/0 и полного дерева /mnt (Android 15/16/17 Zygote MountEmulatedStorage)
log "Настройка /storage/emulated/0 и /mnt/{expand,runtime,user,installer,androidwritable,pass_through}..."
mkdir -p /data/media/0/Android/data /data/media/0/Android/obb /data/media/0/Android/media \
    /data/media/0/Download /data/media/0/DCIM /data/media/0/Documents /data/media/0/Pictures/Screenshots
chown -R 1023:1023 /data/media 2>/dev/null || true
chmod -R 775 /data/media 2>/dev/null || true

"$BB" mount -t tmpfs -o mode=755 tmpfs /storage 2>/dev/null || true
mkdir -p /storage/emulated/0 /storage/self
"$BB" mount --bind /data/media/0 /storage/emulated/0 2>/dev/null || true
ln -sf /storage/emulated/0 /storage/self/primary 2>/dev/null || true

# Канал возврата для гостевого приложения возврата в хостовую ОС (без root внутри гостя!)
rm -rf /data/local/tmp/gsi_return
mkdir -p /data/local/tmp/gsi_return
chmod 777 /data/local/tmp/gsi_return 2>/dev/null || true
printf '%s\n%s\n' "$HOST_OS_NAME" "$HOST_DEV_SUBTITLE" > /data/local/tmp/gsi_return/host_info.txt
chmod 644 /data/local/tmp/gsi_return/host_info.txt 2>/dev/null || true

"$BB" mount -t tmpfs -o mode=755 tmpfs /mnt 2>/dev/null || true
mkdir -p \
    /mnt/expand /mnt/asec /mnt/obb /mnt/media_rw /mnt/secure/asec \
    /mnt/runtime/default /mnt/runtime/read /mnt/runtime/write /mnt/runtime/full \
    /mnt/user/0/emulated /mnt/user/0/self \
    /mnt/installer /mnt/androidwritable /mnt/pass_through
chown 1000:1000 /mnt/expand 2>/dev/null || true
chmod 0771 /mnt/expand 2>/dev/null || true
chmod 0755 /mnt/asec /mnt/obb /mnt/runtime /mnt/runtime/default /mnt/runtime/read /mnt/runtime/write /mnt/runtime/full 2>/dev/null || true
chmod 0750 /mnt/media_rw 2>/dev/null || true
chmod 0700 /mnt/secure /mnt/secure/asec 2>/dev/null || true

# Монтируем /data/media (НЕ /data/media/0!), чтобы /mnt/user/0/emulated/0/Android/{data,obb} резолвился в Zygote
"$BB" mount --bind /data/media /mnt/user/0/emulated 2>/dev/null || true
ln -sf /storage/emulated/0 /mnt/user/0/self/primary 2>/dev/null || true
ln -sf /storage/emulated/0 /mnt/user/0/primary 2>/dev/null || true

if "$BB" mount --make-shared /mnt 2>/dev/null; then
    for mdir in installer androidwritable pass_through; do
        if "$BB" mount --rbind /mnt/user "/mnt/$mdir" 2>/dev/null || "$BB" mount --bind /mnt/user "/mnt/$mdir" 2>/dev/null; then
            if [ ! -d "/mnt/$mdir/0/emulated/0" ]; then
                mkdir -p "/mnt/$mdir/0/emulated"
                "$BB" mount --bind /data/media "/mnt/$mdir/0/emulated" 2>/dev/null || true
            fi
            "$BB" mount --make-slave "/mnt/$mdir" 2>/dev/null || true
        fi
    done
fi

# Инициализация aconfig-хранилища флагов (требуется в Android 15/16/17 для прав и фич фреймворка)
mkdir -p /metadata/aconfig/flags /metadata/aconfig/maps /metadata/aconfig/boot
chown 0:1000 /metadata/aconfig /metadata/aconfig/flags /metadata/aconfig/maps /metadata/aconfig/boot 2>/dev/null || true
chmod 775 /metadata/aconfig /metadata/aconfig/maps /metadata/aconfig/boot 2>/dev/null || true
chmod 770 /metadata/aconfig/flags 2>/dev/null || true
if [ -x /system/bin/aconfigd-system ]; then
    log "Инициализация aconfigd-system platform-init..."
    if timeout 20 /system/bin/aconfigd-system platform-init > /data/local/tmp/gsi_aconfigd.log 2>&1; then
        chown -R 1000:1000 /metadata/aconfig/flags /metadata/aconfig/maps /metadata/aconfig/boot 2>/dev/null || true
        log "OK: aconfigd-system готов."
    else
        log "ПРЕДУПРЕЖДЕНИЕ: aconfigd-system вернул ошибку (не фатально)."
    fi
fi

# Запуск собственных изолированных демонов безопасности и хранилища гостя (работают строго внутри guest_data!)
mkdir -p \
    /data/misc/installd \
    /data/misc/keystore \
    /data/misc/gatekeeper \
    /data/misc/credstore \
    /data/misc/vold \
    /data/misc/shared_relro \
    /data/misc/adb \
    /data/misc/apexdata \
    /data/misc/apexdata/com.android.tethering/netstats \
    /data/misc/apexdata/com.android.wifi \
    /data/misc/apexdata/com.android.permission \
    /data/misc/apexdata/com.android.appsearch \
    /data/misc/apexdata/com.android.art \
    /data/misc/profiles/cur/0 \
    /data/misc/profiles/ref \
    /data/dalvik-cache/arm64 \
    /data/app /data/app-private /data/app-ephemeral /data/app-asec /data/app-lib /data/app-staging \
    /data/incremental /data/preloads /data/system /data/system/theme /data/system/theme_magic \
    /data/system_ce/0 /data/system_de/0 /data/miui /data/misc/miui /data/bbkcore /data/vcode /data/misc/vivo \
    /data/flyme /data/misc/flyme /data/misc/nothing \
    /data/misc_ce/0 /data/misc_de/0 /data/vendor_ce/0 /data/vendor_de/0 \
    /data/user /data/user/0 /data/user_de/0 /data/anr /data/tombstones
chmod 700 /data/misc/keystore /data/misc/gatekeeper /data/misc/credstore /data/misc/installd 2>/dev/null || true
chmod 771 /data/app /data/dalvik-cache /data/dalvik-cache/arm64 /data/system /data/anr \
    /data/misc/apexdata /data/misc/apexdata/com.android.tethering /data/misc/apexdata/com.android.tethering/netstats \
    /data/misc/apexdata/com.android.wifi /data/misc/apexdata/com.android.permission \
    /data/misc/apexdata/com.android.appsearch /data/misc/apexdata/com.android.art 2>/dev/null || true
chown 1000:1000 /data/anr /data/system /data/system_ce/0 /data/system_de/0 2>/dev/null || true
chown 1000:1000 /data/miui /data/misc/miui /data/system/theme /data/system/theme_magic 2>/dev/null || true
chmod 0771 /data/miui /data/misc/miui /data/system/theme /data/system/theme_magic 2>/dev/null || true
chown -R 1000:1000 /data/misc/apexdata 2>/dev/null || true
chown 1037:1037 /data/misc/shared_relro 2>/dev/null || true
chmod 0771 /data/misc/shared_relro 2>/dev/null || true
chown 1000:2000 /data/misc/adb 2>/dev/null || true
chmod 0750 /data/misc/adb 2>/dev/null || true
if [ -f /data/misc/adb/adb_keys ]; then
    chown 1000:2000 /data/misc/adb/adb_keys 2>/dev/null || true
    chmod 0640 /data/misc/adb/adb_keys 2>/dev/null || true
fi
if [ -x /system/bin/keystore2 ]; then
    /system/bin/keystore2 /data/misc/keystore > /data/local/tmp/gsi_keystore2.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_keystore2.pid
    log "Гостевой keystore2 PID=$!"
fi
if [ -x /system/bin/gatekeeperd ]; then
    /system/bin/gatekeeperd /data/misc/gatekeeper > /data/local/tmp/gsi_gatekeeperd.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_gatekeeperd.pid
    log "Гостевой gatekeeperd PID=$!"
fi
if [ -x /system/bin/credstore ]; then
    /system/bin/credstore /data/misc/credstore > /data/local/tmp/gsi_credstore.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_credstore.pid
    log "Гостевой credstore PID=$!"
fi

# Собственный гостевой installd и artd (хостовые заблокированы в binder_bridge — хост /data в 100% безопасности!)
if [ -x /system/bin/installd ]; then
    /system/bin/installd > /data/local/tmp/gsi_installd.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_installd.pid
    log "Гостевой installd PID=$!"
fi
if [ -x /apex/com.android.art/bin/artd ]; then
    /apex/com.android.art/bin/artd > /data/local/tmp/gsi_artd.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_artd.pid
    log "Гостевой artd PID=$!"
fi
sleep 1

# Запуск гостевого SurfaceFlinger с логированием в /data/local/tmp/gsi_sf.log и ожиданием регистрации
if [ -x /system/bin/surfaceflinger ]; then
    log "Запуск гостевого /system/bin/surfaceflinger (вывод -> /data/local/tmp/gsi_sf.log)..."
    /system/bin/surfaceflinger > /data/local/tmp/gsi_sf.log 2>&1 &
    SF_PID="$!"
    echo "$SF_PID" > /data/local/tmp/gsi_sf.pid
    log "Гостевой SurfaceFlinger PID=$SF_PID"

    # Ожидаем регистрации гостевого SurfaceFlinger в servicemanager (без ложного срабатывания на "not found")
    SF_READY=0
    if [ -x /system/bin/service ]; then
        SF_USE_USLEEP=0
        if [ -n "${BB:-}" ] && [ -x "$BB" ]; then
            SF_USE_USLEEP=1
        fi
        i=0
        while [ "$i" -lt 10 ]; do
            if ! kill -0 "$SF_PID" 2>/dev/null; then
                break
            fi
            SVC_SF="$(/system/bin/service check SurfaceFlinger 2>/dev/null || true)"
            case "$SVC_SF" in
                *"not found"*) ;;
                *"found"*)
                    SF_READY=1
                    break
                    ;;
            esac
            i=$((i + 1))
            if [ "$SF_USE_USLEEP" -eq 1 ]; then
                if ! "$BB" usleep 200000 2>/dev/null; then
                    SF_USE_USLEEP=0
                    sleep 1
                fi
            else
                sleep 1
            fi
        done
    else
        sleep 2
        if kill -0 "$SF_PID" 2>/dev/null; then
            SF_READY=1
        fi
    fi
    if [ "$SF_READY" -eq 1 ]; then
        log "OK: гостевой SurfaceFlinger зарегистрирован в servicemanager."
    else
        log "ПРЕДУПРЕЖДЕНИЕ: гостевой SurfaceFlinger (PID=$SF_PID) не готов (не фатально)."
    fi
fi

# Запуск гостевой загрузочной анимации (чтобы сразу видеть старт GSI вместо лого ColorOS)
if [ -x /system/bin/bootanimation ]; then
    setprop service.bootanim.exit 0 2>/dev/null || true
    /system/bin/bootanimation > /data/local/tmp/gsi_bootanim.log 2>&1 &
    log "Гостевой bootanimation PID=$!"
    sleep 1
fi

# Запуск гостевых vold, wificond и idmap2d
if [ -x /system/bin/vold ]; then
    /system/bin/vold \
        --blkid_context=u:r:blkid:s0 \
        --blkid_untrusted_context=u:r:blkid_untrusted:s0 \
        --fsck_context=u:r:fsck:s0 \
        --fsck_untrusted_context=u:r:fsck_untrusted:s0 \
        > /data/local/tmp/gsi_vold.log 2>&1 &
    VOLD_PID="$!"
    echo "$VOLD_PID" > /data/local/tmp/gsi_vold.pid
    log "Гостевой vold PID=$VOLD_PID"

    # Ожидаем регистрации гостевого vold в servicemanager (без ложного срабатывания на "not found")
    VOLD_READY=0
    if [ -x /system/bin/service ]; then
        VOLD_MAX_ITER=5
        VOLD_USE_USLEEP=0
        if [ -n "${BB:-}" ] && [ -x "$BB" ]; then
            VOLD_MAX_ITER=25
            VOLD_USE_USLEEP=1
        fi
        i=0
        while [ "$i" -lt "$VOLD_MAX_ITER" ]; do
            if ! kill -0 "$VOLD_PID" 2>/dev/null; then
                break
            fi
            SVC_VOLD="$(/system/bin/service check vold 2>/dev/null || true)"
            case "$SVC_VOLD" in
                *"not found"*) ;;
                *"found"*)
                    VOLD_READY=1
                    break
                    ;;
            esac
            i=$((i + 1))
            if [ "$VOLD_USE_USLEEP" -eq 1 ]; then
                if ! "$BB" usleep 200000 2>/dev/null; then
                    VOLD_USE_USLEEP=0
                    VOLD_MAX_ITER=5
                    sleep 1
                fi
            else
                sleep 1
            fi
        done
    else
        sleep 1
        if kill -0 "$VOLD_PID" 2>/dev/null; then
            VOLD_READY=1
        fi
    fi

    # Безопасная проверка checkpoint-подсистемы (без вызова prepareCheckpoint)
    if [ "$VOLD_READY" -eq 1 ] && [ -x /system/bin/vdc ] && kill -0 "$VOLD_PID" 2>/dev/null; then
        VDC_RC=0
        if command -v timeout >/dev/null 2>&1; then
            VDC_CP_OUT="$(timeout 5 /system/bin/vdc checkpoint needsCheckpoint 2>&1)" || VDC_RC=$?
        else
            VDC_CP_OUT="$(/system/bin/vdc checkpoint needsCheckpoint 2>&1)" || VDC_RC=$?
        fi
        if [ "$VDC_RC" -eq 0 ]; then
            log "OK: vdc checkpoint needsCheckpoint -> ${VDC_CP_OUT:-ok}"
        else
            log "ПРЕДУПРЕЖДЕНИЕ: vdc checkpoint needsCheckpoint вернул ошибку (код $VDC_RC, не фатально): ${VDC_CP_OUT:-err}"
        fi
    elif [ "$VOLD_READY" -ne 1 ]; then
        log "ПРЕДУПРЕЖДЕНИЕ: гостевой vold (PID=$VOLD_PID) не зарегистрировался в servicemanager."
    fi
fi

if [ -x /system/bin/wificond ]; then
    /system/bin/wificond > /data/local/tmp/gsi_wificond.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_wificond.pid
    log "Гостевой wificond PID=$!"
fi

if [ -x /system/bin/idmap2d ]; then
    /system/bin/idmap2d > /data/local/tmp/gsi_idmap2d.log 2>&1 &
    echo "$!" > /data/local/tmp/gsi_idmap2d.pid
    log "Гостевой idmap2d PID=$!"
fi

# Вычисление гостевого BOOTCLASSPATH и SYSTEMSERVERCLASSPATH (чтобы не наследовать Oplus-джарники от хоста!)
log "Вычисление гостевого BOOTCLASSPATH / SYSTEMSERVERCLASSPATH..."
BOOTCLASSPATH=""
SYSTEMSERVERCLASSPATH=""
STANDALONE_SYSTEMSERVER_JARS=""
DEX2OATBOOTCLASSPATH=""

CP_FILE="/data/local/tmp/gsi_classpath.rc"
rm -f "$CP_FILE" 2>/dev/null || true
if [ -x /apex/com.android.sdkext/bin/derive_classpath ]; then
    /apex/com.android.sdkext/bin/derive_classpath "$CP_FILE" 2>&1 || true
fi

if [ -s "$CP_FILE" ] && grep -q '^export BOOTCLASSPATH ' "$CP_FILE" 2>/dev/null; then
    # Преобразуем строки формата "export KEY VALUE" в shell-присваивания
    while read -r kw key val; do
        if [ "$kw" = "export" ] && [ -n "$key" ] && [ -n "$val" ]; then
            export "$key=$val"
        fi
    done < "$CP_FILE"
    log "OK: classpath загружен через derive_classpath (BOOTCLASSPATH=${#BOOTCLASSPATH} байт, SYSTEMSERVER=${#SYSTEMSERVERCLASSPATH} байт)."
elif [ -r /system/etc/init/hw/init.environ.rc ] || [ -r /init.environ.rc ]; then
    ENV_RC="/system/etc/init/hw/init.environ.rc"
    [ -r "$ENV_RC" ] || ENV_RC="/init.environ.rc"
    while read -r kw key val; do
        if [ "$kw" = "export" ] && [ -n "$key" ] && [ -n "$val" ]; then
            export "$key=$val"
        fi
    done < "$ENV_RC"
    log "OK: classpath загружен из $ENV_RC (BOOTCLASSPATH=${#BOOTCLASSPATH} байт)."
else
    log "ПРЕДУПРЕЖДЕНИЕ: derive_classpath и init.environ.rc не найдены!"
fi

# Проверка и защита media_profiles XML (иначе libmedia.so в MediaProfiles.cpp роняет zygote64 через CHECK(fopen))
log "Проверка читаемости MediaProfiles XML..."
MP_PROP="$(getprop media.settings.xml 2>/dev/null | tr -d '\r\n' || true)"
MP_VALID=""
for mp_cand in \
    "$MP_PROP" \
    /odm/etc/media_profiles_V1_0.xml \
    /odm/etc/media_profiles.xml \
    /vendor/etc/media_profiles_V1_0.xml \
    /vendor/etc/media_profiles_vendor.xml \
    /my_product/etc/media_profiles_V1_0.xml \
    /mi_ext/etc/media_profiles_V1_0.xml \
    /vgc/etc/media_profiles_V1_0.xml \
    /oem/etc/media_profiles_V1_0.xml \
    /cust/etc/media_profiles_V1_0.xml \
    /vendor/etc/media_profiles.xml \
    /system/etc/media_profiles.xml; do
    if [ -n "$mp_cand" ] && [ -r "$mp_cand" ] && head -c 16 "$mp_cand" >/dev/null 2>&1; then
        MP_VALID="$mp_cand"
        break
    fi
done

if [ -z "$MP_VALID" ]; then
    MP_FALLBACK="/data/local/tmp/gsi_media_profiles.xml"
    cat > "$MP_FALLBACK" <<'MPXML'
<?xml version="1.0" encoding="utf-8"?>
<MediaSettings>
    <CamcorderProfiles cameraId="0">
        <EncoderProfile quality="720p" fileFormat="mp4" duration="60">
            <Video codec="h264" bitRate="8000000" width="1280" height="720" frameRate="30" />
            <Audio codec="aac" bitRate="128000" sampleRate="48000" channels="2" />
        </EncoderProfile>
        <EncoderProfile quality="low" fileFormat="mp4" duration="60">
            <Video codec="h264" bitRate="2000000" width="640" height="480" frameRate="30" />
            <Audio codec="aac" bitRate="96000" sampleRate="44100" channels="1" />
        </EncoderProfile>
        <EncoderProfile quality="high" fileFormat="mp4" duration="60">
            <Video codec="h264" bitRate="16000000" width="1920" height="1080" frameRate="30" />
            <Audio codec="aac" bitRate="128000" sampleRate="48000" channels="2" />
        </EncoderProfile>
        <ImageEncoding quality="90" />
        <ImageEncoding quality="80" />
        <ImageEncoding quality="70" />
        <ImageDecoding memCap="20000000" />
    </CamcorderProfiles>
    <EncoderOutputFileFormat name="3gp" />
    <EncoderOutputFileFormat name="mp4" />
    <VideoEncoderCap name="h264" enabled="true" minBitRate="64000" maxBitRate="40000000" minFrameWidth="176" maxFrameWidth="3840" minFrameHeight="144" maxFrameHeight="2160" minFrameRate="1" maxFrameRate="60" />
    <AudioEncoderCap name="aac" enabled="true" minBitRate="8000" maxBitRate="512000" minSampleRate="8000" maxSampleRate="48000" minChannels="1" maxChannels="2" />
    <VideoDecoderCap name="wmv" enabled="false" />
    <AudioDecoderCap name="wma" enabled="false" />
</MediaSettings>
MPXML
    chmod 644 "$MP_FALLBACK"
    MP_VALID="$MP_FALLBACK"
    log "ВНИМАНИЕ: штатный media_profiles XML недоступен, создан резервный $MP_VALID."
else
    log "OK: MediaProfiles XML читается -> $MP_VALID (prop media.settings.xml='${MP_PROP:-пусто}')."
fi

if [ "$MP_PROP" != "$MP_VALID" ]; then
    if [ -x /data/local/tmp/gsi_bin/resetprop ]; then
        /data/local/tmp/gsi_bin/resetprop -n media.settings.xml "$MP_VALID" 2>/dev/null || \
            /data/local/tmp/gsi_bin/resetprop media.settings.xml "$MP_VALID" 2>/dev/null || true
    else
        setprop media.settings.xml "$MP_VALID" 2>/dev/null || true
    fi
    log "Установлено media.settings.xml=$MP_VALID (в памяти)."
fi

# Заполнение только пустых свойств pm.dexopt.* значениями по умолчанию в памяти (без перезаписи значений хоста и без persist.*)
DEXOPT_SET_COUNT=0
DEXOPT_SET_KEYS=""
for _dx_pair in \
    "pm.dexopt.first-use:speed-profile" \
    "pm.dexopt.baseline:speed-profile" \
    "pm.dexopt.secondary:verify" \
    "pm.dexopt.install-create-dm:speed-profile" \
    "pm.dexopt.first-boot:verify" \
    "pm.dexopt.boot-after-ota:verify" \
    "pm.dexopt.boot-after-mainline-update:verify" \
    "pm.dexopt.post-boot:verify" \
    "pm.dexopt.install:speed-profile" \
    "pm.dexopt.install-fast:verify" \
    "pm.dexopt.install-bulk:speed-profile" \
    "pm.dexopt.install-bulk-secondary:verify" \
    "pm.dexopt.install-bulk-downgraded:verify" \
    "pm.dexopt.install-bulk-secondary-downgraded:verify" \
    "pm.dexopt.bg-dexopt:speed-profile" \
    "pm.dexopt.ab-ota:speed-profile" \
    "pm.dexopt.inactive:verify" \
    "pm.dexopt.shared:speed" \
    "pm.dexopt.cmdline:verify"
do
    _dx_key="${_dx_pair%%:*}"
    _dx_val="${_dx_pair#*:}"
    _dx_cur="$(getprop "$_dx_key" 2>/dev/null || true)"
    if [ -z "$_dx_cur" ]; then
        _dx_ok=0
        if [ -x /data/local/tmp/gsi_bin/resetprop ]; then
            if /data/local/tmp/gsi_bin/resetprop -n "$_dx_key" "$_dx_val" 2>/dev/null || \
               /data/local/tmp/gsi_bin/resetprop "$_dx_key" "$_dx_val" 2>/dev/null || \
               setprop "$_dx_key" "$_dx_val" 2>/dev/null; then
                _dx_ok=1
            fi
        else
            if setprop "$_dx_key" "$_dx_val" 2>/dev/null; then
                _dx_ok=1
            fi
        fi
        if [ "$_dx_ok" -eq 1 ]; then
            DEXOPT_SET_COUNT=$((DEXOPT_SET_COUNT + 1))
            if [ -z "$DEXOPT_SET_KEYS" ]; then
                DEXOPT_SET_KEYS="$_dx_key"
            else
                DEXOPT_SET_KEYS="$DEXOPT_SET_KEYS,$_dx_key"
            fi
        fi
    fi
done
if [ "$DEXOPT_SET_COUNT" -gt 0 ]; then
    log "OK: заполнено пустых свойств pm.dexopt.* в памяти: $DEXOPT_SET_COUNT ($DEXOPT_SET_KEYS)."
else
    log "OK: все свойства pm.dexopt.* уже заданы, значения по умолчанию не потребовались."
fi

# Для HyperOS/MIUI задаём ro.miui.product.home в памяти (только если пусто), чтобы включился MiuiHomeLauncherResOverlay.apk
if [ "${IS_MIUI_GUEST:-0}" -eq 1 ]; then
    _miui_home_cur="$(getprop ro.miui.product.home 2>/dev/null | tr -d '\r\n' || true)"
    if [ -z "$_miui_home_cur" ]; then
        if [ -x /data/local/tmp/gsi_bin/resetprop ]; then
            /data/local/tmp/gsi_bin/resetprop -n ro.miui.product.home com.miui.home 2>/dev/null || \
                resetprop -n ro.miui.product.home com.miui.home 2>/dev/null || true
        else
            resetprop -n ro.miui.product.home com.miui.home 2>/dev/null || true
        fi
        log "OK: установлено ro.miui.product.home=com.miui.home в памяти (для MiuiHomeLauncherResOverlay)."
    fi
fi

# Удаление устаревших сокетов zygote/usap перед запуском гостевого zygote_exec
log "Очистка устаревших сокетов /dev/socket/zygote и usap_pool_primary..."
rm -f /dev/socket/zygote /dev/socket/usap_pool_primary 2>/dev/null || true

# Запуск быстрого исправления прав каталогов приложений (в фоне, чтобы не задерживать старт zygote64)
if [ -x /data/local/tmp/gsi_bin/fix_app_dirs.sh ]; then
    log "Запуск fix_app_dirs.sh в фоне..."
    /data/local/tmp/gsi_bin/fix_app_dirs.sh >/dev/null 2>&1 &
fi

if [ -x /data/local/tmp/gsi_bin/ensure_app_storage.sh ]; then
    log "Запуск фонового ensure_app_storage.sh (интервал 15 с)..."
    /data/local/tmp/gsi_bin/ensure_app_storage.sh >/dev/null 2>&1 &
fi

# Запуск гостевого zygote и system_server через нативный статический загрузчик zygote_exec
ZYGOTE_LOADER="/data/local/tmp/gsi_bin/zygote_exec"
if [ ! -x "$ZYGOTE_LOADER" ]; then
    log "ОШИБКА: нативный загрузчик $ZYGOTE_LOADER не найден или не исполняем."
    exit 1
fi

log "Запуск гостевого zygote + system_server через $ZYGOTE_LOADER..."
echo "$$" > /data/local/tmp/gsi_container.pid
exec "$ZYGOTE_LOADER"
