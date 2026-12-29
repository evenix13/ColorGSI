# ColorGSI (Realme GSI Switcher)

**Run ARM64 A/B Generic System Images (GSIs) inside an isolated userspace container (`unshare -m` + `pivot_root` + `binder_bridge`) directly on top of your stock Android OS — without unlocking the bootloader or flashing a single partition.**

> **Zero partition flashing.** The guest OS runs completely from `/data/local/tmp/gsi_stage/` with strict defense-in-depth isolation protecting your host userdata and encryption keys. Returning to your stock OS is always one tap away via the injected **Back to Host OS** app or by holding **VolUp + VolDown for 3 seconds**.

---

## Device Compatibility Matrix

ColorGSI was engineered and battle-tested on a locked-bootloader **realme 15 Pro 5G (RMX5101)** running **ColorOS 17**, and its container scripts and binder bridge have been generalized to support modern rooted ARM64 Android 13–17 devices across OEMs.

| Device / OEM Family | Host OS | Status | Notes |
| :--- | :--- | :--- | :--- |
| **realme 15 Pro 5G (`RMX5101`)** | ColorOS 17 (Android 17 / SDK 37), Snapdragon 7 Gen 4, Adreno 722, kernel `6.6.118-android15`, locked BL + SukiSU/KernelSU temp root | **Tested** | Primary development & daily validation device |
| **OPPO / OnePlus / realme** | ColorOS 14–17, OxygenOS 14–16, Realme UI 5–7 | **Supported — Untested** | Read-only `/my_*` OEM partition binds + Oplus binder deny rules |
| **Xiaomi / Redmi / POCO** | HyperOS 1–3, MIUI 14 | **Supported — Untested** | Read-only `/mi_ext` bind + Xiaomi/MIUI binder deny rules |
| **vivo / iQOO** | OriginOS 4–5, Funtouch OS 14–15 | **Supported — Untested** | Read-only `/vgc` bind + vivo binder deny rules |
| **Google Pixel** | Android 14–17 (Tensor) | **Supported — Untested** | Standard AOSP GKI layout; Tensor GPU/HAL path needs community testing |
| **Nothing / Motorola / Nubia (RedMagic) / Generic GKI** | Nothing OS 2–4, MyUI / HelloUI, RedMagic OS, generic ARM64 GKI 5.15+ / 6.x | **Supported — Untested** | Standard Treble vendor layout + automatic host OS/model detection |
| **Android 12 (`SDK <= 32`) & 32-bit ARM (`armeabi-v7a`)** | Any | **Unsupported** | Requires `minSdkVersion 33`, `aarch64`, and modern `binderfs` |

### Minimum Requirements

- **Architecture:** ARM64 (`aarch64`)
- **Host Android Version:** Android 13+ (`SDK >= 33`)
- **Root & Tools:** Root access (KernelSU / SukiSU / Magisk / APatch) + BusyBox
- **Kernel Features:** `CONFIG_ANDROID_BINDERFS` (`mount -t binder`), mount namespaces (`unshare -m`), and `pivot_root`
- **Storage & Power:** At least **20 GB** free in `/data`, battery >= **30%**, battery temperature < **42.0 °C**
- **Host Lockscreen:** **PIN, password, pattern, and biometrics MUST be disabled** on the host OS before preparing or launching a container (automatically enforced by pre-flight checks to protect host CE encryption keys)

### Known Limitations & Untested Areas

- **Non-Qualcomm GPUs (Mali / Immortalis / PowerVR):** Adreno HAL forwarding is validated on Adreno 722; non-Qualcomm vendor graphics stacks have not yet been tested end-to-end and may need vendor-specific GPU library/socket adjustments.
- **Large Android version gaps:** Running an OEM GSI that is more than 1 major Android version away from your host vendor/HAL (for example, Android 14 OEM ports on an Android 17 vendor) can hit VINTF/binder interface mismatches requiring targeted logcat fixes.
- **Android 12 and older hosts:** Unsupported due to APEX/binderfs/SDK 33+ assumptions.
- **Community testing welcome:** If you try ColorGSI on another device, please run the built-in **Diagnostics** dry-run and share an exported log archive via GitHub Issues (see [How to Test on a New Device](#how-to-test-on-a-new-device--report-logs)).

---

## Architecture & Defense-in-Depth Isolation

Running a full Android userspace (Zygote, `system_server`, `surfaceflinger`, OEM frameworks) on top of a live host kernel without risking host userdata corruption requires strict multi-layer boundaries:

1. **Mandatory Private `binderfs` + `binder_bridge` (`native/binder_bridge.c`):**
   - Creates a dedicated `binderfs` instance inside the guest namespace with **no fallback** to the host's `/dev/binder`.
   - Forwards safe hardware HAL services (~236 services such as display, audio, sensors, camera, radio, composer) while hard-blocking sensitive host services via `DENY[]`: `vold`, `android.system.vold.`, `installd`, `artd`, `keystore2`, `android.service.gatekeeper.` (leaving hardware KeyMint/Gatekeeper HALs available to guest `keystore2`/`gatekeeperd`), `lock_settings`, `weaver`, `authsecret`, `recovery`, `uncrypt`, `update_engine`, `aconfigd`, `dynamic_system`, MediaTek NVRAM (`vendor.mediatek.hardware.nvram.`, `nvram_agent_binder`), plus OEM-specific privileged daemons (Oplus, Xiaomi, vivo).
2. **Block Device & Hardware Protection:**
   - Empty read-only `/dev/block` and `/dev/bsg` inside the guest; `/dev/sg*`, `/dev/watchdog*`, `/dev/dm-*`, `/dev/sd*`, and `/dev/loop*` are hidden so guest code cannot reach raw partitions.
3. **Allowlisted `/dev/socket`:**
   - Guest receives a private `/dev/socket` exposing only an explicit allowlist (`logd`, `dnsproxyd`, `fwmarkd`, `mdns`, `property_service`, `tombstoned_*`), while masking `/system/bin/uncrypt`.
4. **Isolated Guest Filesystems & Services:**
   - Private `/data` (`guest_data/`), `/cache`, and `/metadata` (preserving a read-only Weaver slot map where needed) alongside dedicated guest `servicemanager`, `installd`, `artd`, `keystore2`, `gatekeeperd`, `credstore`, `vold`, `surfaceflinger`, `wificond`, and `idmap2d`.
   - Extracts guest APEX payloads (including OEM APEX modules) and protects host VINTF manifests.
5. **Host Integrity Guardrails:**
   - **Read-only** SHA-256 audit of `/data/system/locksettings.db` — host `/data/system/` files are never overwritten or rolled back.
   - `resetprop -n` operates strictly in memory (never persists property edits to host storage).
6. **Dual Safe Return Mechanisms:**
   - **In-Guest Return App (`BackToColorOS.apk`):** Dynamically branded to your detected host OS & device model and injected into the guest launcher (`/system_ext/app/BackToColorOS/`). Works without root inside the guest by writing a trigger file watched by the host daemon.
   - **Hardware Escape Hatch (`native/key_watchdog.c`):** Static `aarch64` watchdog monitoring `/dev/input/event*`. Holding **VolUp + VolDown for 3 seconds** executes `return_to_coloros.sh`, waits for keys to be released (avoiding accidental Recovery boot), and triggers `sync()` + `reboot(RB_AUTOBOOT)`.

---

## Built-in 18-ROM Catalog & App Features

The Android controller app is written in **pure Java** (zero AndroidX, Material libraries, Gradle, or Kotlin) with a dark OneOS-inspired interface and automatic host OS / device model detection.

> **Language note:** The on-device Android app UI is currently in Russian, while repository documentation and the injected `Back to <Host OS>` banner/action are in English.

### Curated 18-GSI Catalog (ARM64 A/B)
- **Android 17 (SDK 37 — 1:1 match for Android 17 hosts):** PixelOS 17.0 (GApps), Evolution X 12.4 (GApps), Project Infinity-X 4.3 (GApps), MistOS 5.2 (GApps), Pixel Android 17 (Stock Port)
- **OEM Skins:** HyperOS 3 (Xiaomi), OriginOS 5 (vivo), Nothing OS 4.0 (Nothing), OxygenOS 16 (OnePlus), FlymeOS 12 (Meizu), RedMagic OS (Nubia), MyUI / HelloUI (Motorola)
- **AOSP / LineageOS / crDroid:** AOSP 16.0 Vanilla & GApps, LineageOS 23.2 GApps & Vanilla, LineageOS 21 TD Vanilla, crDroid 10.13 GApps

### Power Features
- **Full-Screen Searchable ROM Picker:** Filter by category (`All`, `Downloaded`, `Android 17`, `OEM`, `AOSP/LOS`), live search, prepared/downloaded status badges, custom URL downloads, file picker, and manual `.img` path input.
- **Resilient Downloader & Atomic Unpacker:** Live download speed (`MB/s`), instant cancellation with socket/stream teardown, strict `Content-Length` truncation verification, stale download cleanup, and atomic `.img.xz` / `.img.gz` / `.zip` / `.tar` / `.zst` unpacking.
- **Built-in 64-bit `simg2img` (`native/simg2img.c`):** Streaming sparse-to-raw image converter supporting images larger than 4 GB with zero external dependencies.
- **1-Tap Log Export:** Bundles all host logs, app UI console logs, guest logs, and a system/storage summary into `/sdcard/Download/gsi_logs_<timestamp>.tar.gz`.
- **Storage Breakdown & Safe Guest Wipe:** Live `gsi_stage` size telemetry (`images`, `guest_data`, `apex_payloads`, `temp`), 1-tap temp cleanup, and safe guest-only `wipe_guest` that refuses to run while a container is active and never touches downloaded `.img` files or host `/data`.

---

## How to Test on a New Device & Report Logs

1. **Run Diagnostics (Safe Dry-Run):**
   - Install `RealmeGSISwitcher.apk`, grant root, disable host lockscreen PIN/password/biometrics, and tap **Diagnostics**.
   - This checks root, BusyBox, SELinux, kernel `binderfs`, `unshare -m`, `pivot_root`, OEM partitions, and performs a non-destructive container dry-run.
2. **Pick, Prepare & Launch:**
   - Open the ROM catalog, download or select a matching ARM64 A/B GSI (matching your host's Android SDK version gives the highest chance of first-boot success), tap **Prepare**, then **Launch GSI**.
   - If the screen stays black or fails to reach the launcher, hold **VolUp + VolDown for 3 seconds** to return safely to your stock OS.
3. **Export Logs & Open an Issue:**
   - Tap **Export Logs** in the app to generate `/sdcard/Download/gsi_logs_<timestamp>.tar.gz`.
   - Open an issue at [github.com/evenix13/ColorGSI/issues](https://github.com/evenix13/ColorGSI/issues) with your device model, SoC/GPU, host OS & kernel version, tested GSI, and the exported log archive.

---

> Engineers/agents continuing this project: see [AGENT_HANDOFF.md](AGENT_HANDOFF.md).

## Project Structure

```text
├── build_apk.sh                 # Standalone ARM64 Linux build script (no Gradle / no NDK)
├── AndroidManifest.xml
├── src/com/realme/gsiswitcher/  # Pure Java UI (MainActivity, RomCatalog, RomPickerDialog)
├── res/                         # Dark OneOS-style XML layouts & vector/shape drawables
├── back_app/                    # Injected unprivileged guest app (BackToColorOS.apk)
├── native/
│   ├── binder_bridge.c          # Static C binder proxy with strict DENY[] isolation
│   ├── zygote_launcher.c        # Static zygote64 launcher (fork + FD allowlist + auto-restart)
│   ├── key_watchdog.c           # Hardware VolUp+VolDown (3s) & app-trigger watchdog
│   └── simg2img.c               # Streaming 64-bit Android sparse -> raw image converter
└── assets/
    ├── preflight_guard.sh       # Safety checks (root, SELinux, CE, lockscreen, disk, battery, host OS)
    ├── diag_realme.sh           # Multi-device diagnostics & safe binderfs/pivot_root dry-run
    ├── gsi_unpack.sh            # Atomic archive unpacker + automatic sparse -> raw conversion
    ├── guest_prepare.sh         # APEX extraction (incl. OEM), guest_data setup, idmap2
    ├── guest_inner.sh           # APEX/flattened APEX mounts, VINTF protection, pivot_root & GSI boot
    ├── switch_to_gsi.sh         # Container switch orchestrator + UI Activator
    ├── return_to_coloros.sh     # Safe container teardown, unmount, SELinux Enforcing restore
    └── gsi_tools.sh             # Storage telemetry, log archive export, safe wipe_guest & clean_temp
```

---

## Build from Source

ColorGSI compiles directly on an **ARM64 Linux** host with **no Gradle, no Android Studio, and no Android NDK**:

### Prerequisites
- `gcc` with static C library support (`gcc -static`)
- OpenJDK 11+ (tested with `jdk17-openjdk`, compiled with `-source 11 -target 11`)
- ARM64 Android SDK build-tools (`aapt2`, `d8`, `zipalign`, `apksigner`) and `platforms/android-34/android.jar`

### Build Command

```bash
export ANDROID_HOME="$HOME/android-sdk"
./build_apk.sh
```

The signed APK is output to `out/RealmeGSISwitcher.apk` (with all static `aarch64` native binaries and `BackToColorOS.apk` automatically compiled and bundled into `assets/`).

---

## License & Credits

- Licensed under the **Apache License 2.0** — see [LICENSE](LICENSE).
- Container and userspace `binder_bridge` architecture inspired by and built upon the open-source Apache-2.0 project [WeWaffles/OneLineage](https://github.com/WeWaffles/OneLineage).
