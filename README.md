# ColorGSI (Realme GSI Switcher)

Изолированный userspace-контейнер (`unshare -m` + `pivot_root` + `binder_bridge`) для запуска ARM64 A/B GSI-прошивок прямо поверх **ColorOS 17** на устройствах с заблокированным загрузчиком и root (тестируется на **realme 15 Pro 5G / RMX5101**, Snapdragon 7 Gen 4, Adreno 722, ядро `6.6.118-android15`).

> **Ни один системный раздел телефона не прошивается** — контейнер живёт в памяти и песочнице `/data/local/tmp/gsi_stage/`, а возврат в родную ColorOS 17 происходит одной кнопкой **Back to ColorOS 17** или аппаратным удержанием **VolUp + VolDown (3 сек)**.

---

## Основные возможности

- **Жёсткая изоляция хоста (Defense-in-Depth):**
  - Обязательный приватный `binderfs` + статический C-мост `binder_bridge` (без отката на общий binder хоста): пробрасывает безопасные аппаратные HAL (~236 сервисов), но намертво блокирует хостовые `vold`, `android.system.vold.`, `installd`, `artd`, `keystore2`, `gatekeeper`, `lock_settings`, `weaver`, `authsecret`, `recovery`, `uncrypt`, `update_engine`, `aconfigd`, `dynamic_system`, `oplus_*`.
  - Пустой read-only `/dev/block` и `/dev/bsg`, скрытые `/dev/sg*`, `/dev/watchdog*`, `/dev/dm-*`, `/dev/sd*`, `/dev/loop*`.
  - Приватный `/dev/socket` со строгим белым списком (`logd`, `dnsproxyd`, `fwmarkd`, `mdns`, `property_service`, `tombstoned_*`) + маскировка `/system/bin/uncrypt`.
  - Изолированные `/data` (`guest_data`), `/cache`, `/metadata` (с картой слотов Weaver хоста) и собственные гостевые `servicemanager`, `installd`, `artd`, `keystore2`, `gatekeeperd`, `credstore`, `vold`, `surfaceflinger`, `wificond`, `idmap2d`.
  - Read-only аудит `/data/system/locksettings.db` (без перезаписи файлов хоста) и свойства `resetprop -n` строго в памяти.
- **Встроенное гостевое приложение «Back to ColorOS»:**
  - Автоматически внедряется в лаунчер запущенного GSI (`/system_ext/app/BackToColorOS/BackToColorOS.apk`).
  - Работает без root внутри гостя через защищённый триггер-файл, который отслеживает хостовый `key_watchdog`.
- **Аппаратный аварийный возврат (`key_watchdog`):**
  - Нативный статический `aarch64` watchdog читает `/dev/input/event*`: удержание **VolUp + VolDown 3 сек** запускает безопасную очистку `return_to_coloros.sh`, дожидается отпускания кнопок (чтобы не попасть в Recovery) и выполняет `sync()` + `reboot(RB_AUTOBOOT)`.
- **Современный OneOS-интерфейс (чистая Java, без AndroidX/Gradle/Kotlin):**
  - Полноэкранный каталог из **18 проверенных ARM64 A/B оболочек** с поиском, фильтрами и бейджами:
    - **Android 17 (SDK 37 · 1-в-1 под ColorOS 17):** PixelOS 17.0, Evolution X 12.4, Project Infinity-X 4.3, MistOS 5.2, Pixel Android 17
    - **OEM Оболочки:** HyperOS 3, OriginOS 5, Nothing OS 4.0, OxygenOS 16, FlymeOS 12, RedMagic OS, MyUI / HelloUI
    - **AOSP / Lineage / crDroid:** AOSP 16.0 Vanilla & GApps, LineageOS 23.2 GApps & Vanilla, LineageOS 21 TD, crDroid 10.13
  - Отмена загрузки с живой скоростью (`МБ/с`) и проверкой `Content-Length`, встроенный статический `simg2img` (64-bit, >4 ГБ), экспорт всех логов в `/sdcard/Download/gsi_logs_*.tar.gz`, безопасный сброс `guest_data` и контроль хранилища `gsi_stage`.

---

## Структура проекта

```text
├── build_apk.sh                 # Единый скрипт сборки под ARM64 Linux (без Gradle и NDK)
├── AndroidManifest.xml
├── src/com/realme/gsiswitcher/  # Чистая Java (MainActivity, RomCatalog, RomPickerDialog)
├── res/                         # Тёмный OneOS UI (XML layouts & vector/shape drawables)
├── back_app/                    # Встроенное гостевое приложение BackToColorOS.apk
├── native/
│   ├── binder_bridge.c          # Статический C binder-мост с жёстким DENY[]
│   ├── zygote_launcher.c        # Статический загрузчик zygote64 (fork + FD allowlist + auto-restart)
│   ├── key_watchdog.c           # Watchdog аппаратных кнопок VolUp+VolDown и app-триггера
│   └── simg2img.c               # Потоковый 64-битный конвертер Android sparse -> raw
└── assets/
    ├── preflight_guard.sh       # Проверки безопасности (root, SELinux, CE, lockscreen, место, батарея)
    ├── diag_realme.sh           # Диагностика ColorOS 17 + безопасный dry-run binderfs & pivot_root
    ├── gsi_unpack.sh            # Атомарный распаковщик (.img/.xz/.gz/.zip/.tar/.zst + simg2img)
    ├── guest_prepare.sh         # Извлечение APEX (вкл. OEM), подготовка guest_data и idmap2
    ├── guest_inner.sh           # Монтирование APEX/flattened APEX, VINTF-защита, pivot_root и старт GSI
    ├── switch_to_gsi.sh         # Оркестратор переключения + UI Activator
    ├── return_to_coloros.sh     # Безопасная остановка контейнера, umount, SELinux Enforcing
    └── gsi_tools.sh             # Хранилище gsi_stage, экспорт логов, безопасный сброс guest_data
```

---

## Сборка из исходников (ARM64 Linux, без Gradle/Android Studio)

Требования: `gcc` (статическая сборка `-static`), `jdk17-openjdk`, ARM64 Android SDK build-tools (`aapt2`, `d8`, `zipalign`, `apksigner`) и `platforms/android-34/android.jar`:

```bash
export ANDROID_HOME="$HOME/android-sdk"
./build_apk.sh
```

Готовый подписанный APK собирается в `out/RealmeGSISwitcher.apk`.

---

## Требования и безопасность перед запуском на телефоне

1. Root-доступ (KernelSU / SukiSU / Magisk) и `busybox`.
2. **Обязательно отключите PIN, пароль, графический ключ и биометрию** в настройках ColorOS перед запуском (приложение проверяет это автоматически и блокирует запуск при активной защите экрана).
3. Минимум 20 ГБ свободного места в `/data`, заряд батареи ≥ 30%, температура < 42 °C.

---

## Лицензия и благодарности

Распространяется под лицензией **Apache-2.0** (см. [LICENSE](LICENSE)).
Архитектура userspace `binder_bridge` и контейнера базируется на открытом Apache-2.0 проекте [WeWaffles/OneLineage](https://github.com/WeWaffles/OneLineage).
