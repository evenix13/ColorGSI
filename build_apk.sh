#!/usr/bin/env bash
# Единый скрипт сборки RealmeGSISwitcher.apk и нативного загрузчика zygote_exec
# под ARM64 Linux (iPad Air 2, A8X aarch64, 2 ГБ ОЗУ) без Gradle и Android Studio.
# Цепочка: native gcc/musl-gcc -static -> aapt2 -> javac (JDK 17, -J-Xmx512m) -> d8 (-Xmx512m) -> zipalign -> apksigner.

set -euo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$PROJECT_DIR/build"
OUT_DIR="$PROJECT_DIR/out"
OUT_APK="${OUT_APK:-$OUT_DIR/RealmeGSISwitcher.apk}"
KEYSTORE="${KEYSTORE:-$PROJECT_DIR/keystore/debug.keystore}"
KEYSTORE_PASS="${KEYSTORE_PASS:-android}"
KEY_ALIAS="${KEY_ALIAS:-androiddebugkey}"

ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/android-sdk}}"
BUILD_TOOLS_VERSION="${BUILD_TOOLS_VERSION:-34.0.0}"
ANDROID_PLATFORM="${ANDROID_PLATFORM:-android-34}"

SDK_TOOLS="$ANDROID_SDK_ROOT/build-tools/$BUILD_TOOLS_VERSION"
PLATFORM_JAR="$ANDROID_SDK_ROOT/platforms/$ANDROID_PLATFORM/android.jar"
HOST_ARCH="$(uname -m)"

print_arm64_sdk_help() {
    cat >&2 <<'EOF'

======================================================================
ИНСТРУКЦИЯ ПО УСТАНОВКЕ ARM64 ANDROID SDK TOOLS (Linux aarch64):
Официальный Google SDK содержит x86_64-бинарники aapt2/zipalign,
которые не запускаются на aarch64. Установите нативные ARM64-сборки:

  git clone https://github.com/hamza72x/android-sdk-linux-arm64.git
  cd android-sdk-linux-arm64
  export ANDROID_HOME="$HOME/android-sdk"
  ./setup.sh list-versions
  ./setup.sh install-build-tools 35.0.2
  ./setup.sh install-platform-tools 35.0.2

Затем убедитесь, что в $ANDROID_HOME/build-tools/<версия>/ лежат
ARM64-бинарники aapt2 и zipalign, а также Java-утилиты d8 и apksigner,
и $ANDROID_HOME/platforms/android-34/android.jar.
======================================================================
EOF
}

# Проверка наличия и архитектуры нативного бинарника (aapt2 / zipalign) через file
check_native_sdk_tool() {
    local name="$1"
    local bin="$SDK_TOOLS/$name"

    if [[ ! -x "$bin" ]]; then
        echo "[build] ОШИБКА: не найден исполняемый файл $bin" >&2
        print_arm64_sdk_help
        exit 1
    fi

    if ! command -v file >/dev/null 2>&1; then
        echo "[build] ПРЕДУПРЕЖДЕНИЕ: утилита 'file' отсутствует, пропускаем проверку архитектуры $name." >&2
        return 0
    fi

    local info
    info="$(file -bL "$bin")"
    echo "[build] Проверка архитектуры $name: $info"

    if [[ "$HOST_ARCH" == "aarch64" || "$HOST_ARCH" == "arm64" ]]; then
        if grep -qiE "x86-64|x86_64|80386|Intel" <<<"$info"; then
            echo "[build] ОШИБКА: $bin собран под x86/x86_64, а хост сборки — $HOST_ARCH!" >&2
            print_arm64_sdk_help
            exit 1
        fi
        if ! grep -qiE "aarch64|ARM aarch64" <<<"$info"; then
            echo "[build] ОШИБКА: $bin не является ELF aarch64 ($info)." >&2
            print_arm64_sdk_help
            exit 1
        fi
    fi
}

echo "=== 0. Проверка хоста сборки ($HOST_ARCH) и инструментов ==="
for cmd in javac java keytool sh; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[build] ОШИБКА: не найдена команда '$cmd' (установите jdk17-openjdk)." >&2
        exit 1
    fi
done

# Проверка наличия Android SDK и нативных ARM64 утилит
check_native_sdk_tool "aapt2"
check_native_sdk_tool "zipalign"

D8="$SDK_TOOLS/d8"
APKSIGNER="$SDK_TOOLS/apksigner"
if [[ ! -x "$D8" ]] || [[ ! -x "$APKSIGNER" ]]; then
    echo "[build] ОШИБКА: не найдены d8 или apksigner в $SDK_TOOLS" >&2
    print_arm64_sdk_help
    exit 1
fi
if [[ ! -f "$PLATFORM_JAR" ]]; then
    echo "[build] ОШИБКА: отсутствует $PLATFORM_JAR" >&2
    print_arm64_sdk_help
    exit 1
fi

echo "=== 1. Проверка синтаксиса всех shell-скриптов (sh -n) ==="
for script in "$PROJECT_DIR"/assets/*.sh; do
    echo "[build] sh -n $(basename "$script")"
    sh -n "$script"
done

echo "=== 2. Статическая компиляция native/zygote_launcher.c и native/key_watchdog.c ==="
CC_BIN=""
if command -v gcc >/dev/null 2>&1; then
    CC_BIN="gcc"
elif command -v clang >/dev/null 2>&1; then
    CC_BIN="clang"
else
    echo "[build] ОШИБКА: не найден системный компилятор C (gcc / clang)." >&2
    exit 1
fi

echo "[build] Компиляция $CC_BIN -static -O2 native/zygote_launcher.c -> assets/zygote_exec"
"$CC_BIN" -static -O2 -Wall -Wextra \
    -o "$PROJECT_DIR/assets/zygote_exec" \
    "$PROJECT_DIR/native/zygote_launcher.c"
strip "$PROJECT_DIR/assets/zygote_exec" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/zygote_exec"
file -b "$PROJECT_DIR/assets/zygote_exec"

echo "[build] Компиляция $CC_BIN -static -O2 native/key_watchdog.c -> assets/key_watchdog"
"$CC_BIN" -static -O2 -Wall -Wextra \
    -o "$PROJECT_DIR/assets/key_watchdog" \
    "$PROJECT_DIR/native/key_watchdog.c"
strip "$PROJECT_DIR/assets/key_watchdog" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/key_watchdog"
file -b "$PROJECT_DIR/assets/key_watchdog"

echo "[build] Компиляция $CC_BIN -static -O2 -pthread native/binder_bridge.c -> assets/binder_bridge"
"$CC_BIN" -static -O2 -Wall -Wextra -pthread \
    -o "$PROJECT_DIR/assets/binder_bridge" \
    "$PROJECT_DIR/native/binder_bridge.c"
strip "$PROJECT_DIR/assets/binder_bridge" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/binder_bridge"
file -b "$PROJECT_DIR/assets/binder_bridge"

echo "[build] Компиляция $CC_BIN -static -O2 native/simg2img.c -> assets/simg2img"
"$CC_BIN" -static -O2 -Wall -Wextra \
    -o "$PROJECT_DIR/assets/simg2img" \
    "$PROJECT_DIR/native/simg2img.c"
strip "$PROJECT_DIR/assets/simg2img" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/simg2img"
file -b "$PROJECT_DIR/assets/simg2img"

echo "[build] Компиляция $CC_BIN -static -O2 native/lmkd_stub.c -> assets/lmkd_stub"
"$CC_BIN" -static -O2 -Wall -Wextra \
    -o "$PROJECT_DIR/assets/lmkd_stub" \
    "$PROJECT_DIR/native/lmkd_stub.c"
strip "$PROJECT_DIR/assets/lmkd_stub" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/lmkd_stub"
file -b "$PROJECT_DIR/assets/lmkd_stub"

echo "[build] Компиляция $CC_BIN -static -O2 native/bpf_map_pin.c -> assets/bpf_map_pin"
"$CC_BIN" -static -O2 -Wall -Wextra \
    -o "$PROJECT_DIR/assets/bpf_map_pin" \
    "$PROJECT_DIR/native/bpf_map_pin.c"
strip "$PROJECT_DIR/assets/bpf_map_pin" 2>/dev/null || true
chmod 755 "$PROJECT_DIR/assets/bpf_map_pin"
file -b "$PROJECT_DIR/assets/bpf_map_pin"

echo "=== 3. Подготовка каталогов сборки и keystore ==="
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/gen" "$BUILD_DIR/classes" "$BUILD_DIR/dex" \
         "$BUILD_DIR/back/gen" "$BUILD_DIR/back/classes" "$BUILD_DIR/back/dex" \
         "$OUT_DIR" "$(dirname -- "$KEYSTORE")"

if [[ ! -f "$KEYSTORE" ]]; then
    echo "[build] Генерация отладочного keystore: $KEYSTORE"
    keytool -genkeypair -v \
        -keystore "$KEYSTORE" \
        -storepass "$KEYSTORE_PASS" \
        -alias "$KEY_ALIAS" \
        -keypass "$KEYSTORE_PASS" \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=RealmeGSISwitcher, OU=Dev, O=RealmeGSI, L=Local, ST=Local, C=RU" >/dev/null 2>&1
fi

cd "$PROJECT_DIR"

echo "=== 3.5. Сборка встроенного гостевого приложения BackToColorOS.apk ==="
"$SDK_TOOLS/aapt2" compile --dir back_app/res -o "$BUILD_DIR/back/compiled_res.zip"
"$SDK_TOOLS/aapt2" link \
    -I "$PLATFORM_JAR" \
    --manifest back_app/AndroidManifest.xml \
    -o "$BUILD_DIR/back/base.apk" \
    --java "$BUILD_DIR/back/gen" \
    "$BUILD_DIR/back/compiled_res.zip"
javac -J-Xmx512m -encoding UTF-8 -source 11 -target 11 \
    -cp "$PLATFORM_JAR" \
    -d "$BUILD_DIR/back/classes" \
    back_app/src/com/realme/backtocoloros/BackActivity.java \
    "$BUILD_DIR/back/gen/com/realme/backtocoloros/R.java"
JAVA_OPTS="-Xmx512m" "$D8" \
    --min-api 31 \
    --lib "$PLATFORM_JAR" \
    --output "$BUILD_DIR/back/dex" \
    "$BUILD_DIR/back/classes/com/realme/backtocoloros"/*.class
cp "$BUILD_DIR/back/base.apk" "$BUILD_DIR/back/unaligned.apk"
(cd "$BUILD_DIR/back/dex" && zip -q -u "$BUILD_DIR/back/unaligned.apk" classes.dex)
"$SDK_TOOLS/zipalign" -f -p 4 "$BUILD_DIR/back/unaligned.apk" "$BUILD_DIR/back/aligned.apk"
JAVA_OPTS="-Xmx512m" "$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias "$KEY_ALIAS" \
    --ks-pass "pass:$KEYSTORE_PASS" \
    --key-pass "pass:$KEYSTORE_PASS" \
    --out "$PROJECT_DIR/assets/BackToColorOS.apk" \
    "$BUILD_DIR/back/aligned.apk"
echo "[build] OK: встроенный assets/BackToColorOS.apk ($(du -h "$PROJECT_DIR/assets/BackToColorOS.apk" | awk '{print $1}'))"

echo "=== 4. Компиляция и линковка ресурсов (aapt2) ==="
"$SDK_TOOLS/aapt2" compile --dir res -o "$BUILD_DIR/compiled_res.zip"
"$SDK_TOOLS/aapt2" link \
    -I "$PLATFORM_JAR" \
    --manifest AndroidManifest.xml \
    -o "$BUILD_DIR/base.apk" \
    --java "$BUILD_DIR/gen" \
    "$BUILD_DIR/compiled_res.zip" \
    -A assets

echo "=== 5. Компиляция Java (JDK 17, лимит памяти -J-Xmx512m) ==="
javac -J-Xmx512m -encoding UTF-8 -source 11 -target 11 \
    -cp "$PLATFORM_JAR" \
    -d "$BUILD_DIR/classes" \
    src/com/realme/gsiswitcher/*.java \
    "$BUILD_DIR/gen/com/realme/gsiswitcher/R.java"

echo "=== 6. Сборка DEX (d8, лимит памяти -Xmx512m) ==="
JAVA_OPTS="-Xmx512m" "$D8" \
    --min-api 33 \
    --lib "$PLATFORM_JAR" \
    --output "$BUILD_DIR/dex" \
    "$BUILD_DIR/classes/com/realme/gsiswitcher"/*.class

echo "=== 7. Упаковка classes.dex, выравнивание (zipalign) и подпись (apksigner) ==="
cp "$BUILD_DIR/base.apk" "$BUILD_DIR/unaligned.apk"
(cd "$BUILD_DIR/dex" && zip -q -u "$BUILD_DIR/unaligned.apk" classes.dex)

"$SDK_TOOLS/zipalign" -f -p 4 "$BUILD_DIR/unaligned.apk" "$BUILD_DIR/aligned.apk"

if [[ ! -f "$KEYSTORE" ]]; then
    echo "[build] Генерация отладочного keystore: $KEYSTORE"
    keytool -genkeypair -v \
        -keystore "$KEYSTORE" \
        -storepass "$KEYSTORE_PASS" \
        -alias "$KEY_ALIAS" \
        -keypass "$KEYSTORE_PASS" \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=RealmeGSISwitcher, OU=Dev, O=RealmeGSI, L=Local, ST=Local, C=RU" >/dev/null 2>&1
fi

JAVA_OPTS="-Xmx512m" "$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias "$KEY_ALIAS" \
    --ks-pass "pass:$KEYSTORE_PASS" \
    --key-pass "pass:$KEYSTORE_PASS" \
    --out "$OUT_APK" \
    "$BUILD_DIR/aligned.apk"

echo "=== 8. Верификация подписи APK ==="
JAVA_OPTS="-Xmx512m" "$APKSIGNER" verify --print-certs "$OUT_APK"

echo "=== ГОТОВО: $OUT_APK ($(du -h "$OUT_APK" | awk '{print $1}')) ==="
