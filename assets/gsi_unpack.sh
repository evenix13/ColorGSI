#!/system/bin/sh
# Распаковщик загруженных образов GSI (.img, .img.xz, .img.gz, .zip, .7z)
# Размещает готовый raw-образ в /data/local/tmp/gsi_stage/images/ и выводит READY_IMG=<путь>.

set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
. "$SCRIPT_DIR/preflight_guard.sh"

SRC_FILE="${1:-}"
OUT_NAME="${2:-gsi_system}"
IMAGES_DIR="$STAGE_DIR/images"
WORK_DIR="$STAGE_DIR/unpack_tmp"

if [ -z "$SRC_FILE" ] || [ ! -f "$SRC_FILE" ]; then
    echo "[unpack] ОШИБКА: входной файл не найден: $SRC_FILE" >&2
    exit 1
fi

check_root_and_tools

# Проверка свободного места в /data перед распаковкой (минимум 20 ГБ)
free_kb="$(df -Pk /data 2>/dev/null | awk 'NR==2 {print $4}' | tr -d '\r\n' || true)"
[ -n "$free_kb" ] || free_kb="$(df -k /data 2>/dev/null | awk 'END {print $(NF-2)}' | tr -d '\r\n' || echo 0)"
case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
if [ "$free_kb" -lt "$MIN_FREE_KB" ]; then
    echo "[unpack] ОШИБКА: недостаточно места в /data (требуется >= 20 ГБ)." >&2
    exit 1
fi

mkdir -p "$IMAGES_DIR" "$WORK_DIR"
rm -rf "$WORK_DIR"/*

OUT_IMG="$IMAGES_DIR/${OUT_NAME}.img"
PART_IMG="${OUT_IMG}.part"
RAW_TMP="${OUT_IMG}.raw"

# Гарантированная очистка временных и неполных файлов при любом исходе (успех или сбой)
cleanup_unpack() {
    rm -rf "$WORK_DIR" "$PART_IMG" "$RAW_TMP"
}
trap cleanup_unpack EXIT

rm -f "$PART_IMG" "$RAW_TMP"

echo "[unpack] Обработка файла: $SRC_FILE"

# Определение формата архива по расширению и распаковка во временный файл .part
case "$SRC_FILE" in
    *.img.xz|*.xz)
        echo "[unpack] Распаковка XZ-архива через busybox unxz..."
        "$BB" unxz -c "$SRC_FILE" > "$PART_IMG"
        ;;
    *.img.gz|*.gz)
        echo "[unpack] Распаковка GZIP-архива через busybox gunzip..."
        "$BB" gunzip -c "$SRC_FILE" > "$PART_IMG"
        ;;
    *.zip)
        echo "[unpack] Распаковка ZIP-архива (OEM / GSI)..."
        UNZIP_OK=0
        if command -v unzip >/dev/null 2>&1 && unzip -o "$SRC_FILE" -d "$WORK_DIR"; then
            UNZIP_OK=1
        elif "$BB" unzip -o "$SRC_FILE" -d "$WORK_DIR"; then
            UNZIP_OK=1
        else
            SEVENZ="$(command -v 7zz 2>/dev/null || command -v 7z 2>/dev/null || true)"
            if [ -n "$SEVENZ" ] && "$SEVENZ" x -y -o"$WORK_DIR" "$SRC_FILE"; then
                UNZIP_OK=1
            fi
        fi
        if [ "$UNZIP_OK" -ne 1 ]; then
            echo "[unpack] ОШИБКА: не удалось распаковать ZIP-архив (возможно, повреждён или Zip64)." >&2
            exit 1
        fi
        # Ищем самый крупный .img (или .img.xz/.img.gz) внутри ZIP
        FOUND_IMG="$(find "$WORK_DIR" -type f -iname '*.img' -exec ls -S {} + 2>/dev/null | head -n 1 || true)"
        if [ -n "$FOUND_IMG" ]; then
            mv -f "$FOUND_IMG" "$PART_IMG"
        else
            FOUND_XZ="$(find "$WORK_DIR" -type f -iname '*.img.xz' 2>/dev/null | head -n 1 || true)"
            FOUND_GZ="$(find "$WORK_DIR" -type f -iname '*.img.gz' 2>/dev/null | head -n 1 || true)"
            if [ -n "$FOUND_XZ" ]; then
                "$BB" unxz -c "$FOUND_XZ" > "$PART_IMG"
            elif [ -n "$FOUND_GZ" ]; then
                "$BB" gunzip -c "$FOUND_GZ" > "$PART_IMG"
            else
                echo "[unpack] ОШИБКА: внутри ZIP не найден файл .img." >&2
                exit 1
            fi
        fi
        ;;
    *.tar.gz|*.tgz|*.tar.xz)
        echo "[unpack] Распаковка TAR-архива..."
        "$BB" tar -xf "$SRC_FILE" -C "$WORK_DIR"
        FOUND_IMG="$(find "$WORK_DIR" -type f -iname '*.img' -exec ls -S {} + 2>/dev/null | head -n 1 || true)"
        if [ -z "$FOUND_IMG" ]; then
            echo "[unpack] ОШИБКА: внутри TAR не найден файл .img." >&2
            exit 1
        fi
        mv -f "$FOUND_IMG" "$PART_IMG"
        ;;
    *.zst|*.img.zst)
        if command -v zstd >/dev/null 2>&1; then
            echo "[unpack] Распаковка ZSTD-архива..."
            zstd -d -f "$SRC_FILE" -o "$PART_IMG"
        else
            echo "[unpack] ОШИБКА: утилита zstd не найдена на устройстве." >&2
            exit 1
        fi
        ;;
    *.7z)
        echo "[unpack] Распаковка 7Z-архива..."
        SEVENZ="$(command -v 7zz 2>/dev/null || command -v 7z 2>/dev/null || true)"
        if [ -z "$SEVENZ" ]; then
            echo "[unpack] ОШИБКА: на устройстве не найден 7z/7zz. Выберите образ в формате .img.xz, .img.gz или .zip." >&2
            exit 1
        fi
        "$SEVENZ" x -y -o"$WORK_DIR" "$SRC_FILE"
        FOUND_IMG="$(find "$WORK_DIR" -type f -iname '*.img' -exec ls -S {} + 2>/dev/null | head -n 1 || true)"
        if [ -z "$FOUND_IMG" ]; then
            echo "[unpack] ОШИБКА: внутри 7z-архива не найден файл .img." >&2
            exit 1
        fi
        mv -f "$FOUND_IMG" "$PART_IMG"
        ;;
    *.img)
        echo "[unpack] Копирование готового .img во временный файл..."
        cp -f "$SRC_FILE" "$PART_IMG"
        ;;
    *)
        echo "[unpack] Неизвестное расширение, пробуем использовать файл как raw .img..."
        cp -f "$SRC_FILE" "$PART_IMG"
        ;;
esac

rm -rf "$WORK_DIR"

if [ ! -s "$PART_IMG" ]; then
    echo "[unpack] ОШИБКА: итоговый образ пуст или не создан." >&2
    exit 1
fi

# Сразу освобождаем место от временного скачанного архива ДО конвертации sparse -> raw (экономия 3-4 ГБ!)
case "$SRC_FILE" in
    *"/gsi_downloads/"*|*"/gsi_stage/downloads/"*)
        rm -f "$SRC_FILE" 2>/dev/null || true
        ;;
esac

# Проверка Android sparse-формата и автоматическая конвертация встроенным статическим simg2img
MAGIC="$("$BB" od -An -tx1 -N4 "$PART_IMG" 2>/dev/null | tr -d ' \r\n' || true)"
if [ "$MAGIC" = "3aff26ed" ]; then
    echo "[unpack] Обнаружен sparse-образ Android — конвертируем в raw..."
    SIMG_BIN=""
    if [ -x "$SCRIPT_DIR/simg2img" ]; then
        SIMG_BIN="$SCRIPT_DIR/simg2img"
    elif command -v simg2img >/dev/null 2>&1; then
        SIMG_BIN="$(command -v simg2img)"
    fi
    if [ -n "$SIMG_BIN" ]; then
        "$SIMG_BIN" "$PART_IMG" "$RAW_TMP"
        mv -f "$RAW_TMP" "$PART_IMG"
        echo "[unpack] OK: sparse-образ успешно конвертирован в raw ($SIMG_BIN)."
    else
        echo "[unpack] ОШИБКА: образ в формате sparse, а simg2img не найден." >&2
        exit 1
    fi
fi

# Перед атомарной заменой проверяем, не смонтирован ли целевой OUT_IMG прямо сейчас
TARGET_MOUNTED=0
CUR_PREP_PATH=""
if [ -r "$FLAGS_DIR/gsi_image_path" ]; then
    CUR_PREP_PATH="$(head -n 1 "$FLAGS_DIR/gsi_image_path" 2>/dev/null | tr -d '\r\n' || true)"
fi
if [ "$CUR_PREP_PATH" = "$OUT_IMG" ] && grep -q " $ROOTFS_DIR " /proc/mounts 2>/dev/null; then
    TARGET_MOUNTED=1
fi
if [ "$TARGET_MOUNTED" -eq 0 ]; then
    if "$BB" losetup -a 2>/dev/null | grep -Fq "$OUT_IMG"; then
        TARGET_MOUNTED=1
    elif command -v losetup >/dev/null 2>&1 && losetup -a 2>/dev/null | grep -Fq "$OUT_IMG"; then
        TARGET_MOUNTED=1
    fi
fi

if [ "$TARGET_MOUNTED" -eq 1 ]; then
    # Если контейнер GSI сейчас запущен, нельзя подменять смонтированный образ на лету
    if [ -f "$FLAGS_DIR/running" ] \
        || pidof binder_bridge >/dev/null 2>&1 \
        || pidof zygote_exec >/dev/null 2>&1 \
        || "$BB" pidof binder_bridge >/dev/null 2>&1 \
        || "$BB" pidof zygote_exec >/dev/null 2>&1 \
        || ls -l /proc/[0-9]*/root /proc/[0-9]*/exe 2>/dev/null | grep -q "$STAGE_DIR"; then
        echo "[unpack] ОШИБКА: целевой образ $OUT_IMG используется запущенным контейнером GSI! Сначала выполните «Безопасный выход»." >&2
        exit 2
    fi
    echo "[unpack] Целевой образ смонтирован после Этапа 2 — размонтируем rootfs перед обновлением..."
    if [ -r "$SCRIPT_DIR/return_to_coloros.sh" ]; then
        sh "$SCRIPT_DIR/return_to_coloros.sh" --unmount-only || true
    fi
    rm -f "$FLAGS_DIR/prepared"
elif [ "$CUR_PREP_PATH" = "$OUT_IMG" ]; then
    # Сбрасываем устаревший флаг prepared при перезаписи ранее подготовленного файла
    rm -f "$FLAGS_DIR/prepared"
fi

mv -f "$PART_IMG" "$OUT_IMG"

SIZE_BYTES="$("$BB" stat -c %s "$OUT_IMG" 2>/dev/null | tr -d '\r\n' || stat -c %s "$OUT_IMG" 2>/dev/null | tr -d '\r\n' || echo 0)"
case "$SIZE_BYTES" in ''|*[!0-9]*) SIZE_BYTES=0 ;; esac
SIZE_MB="$((SIZE_BYTES / 1048576))"
echo "[unpack] ГОТОВО: $OUT_IMG (${SIZE_MB} МБ)"
echo "READY_IMG=$OUT_IMG"
