# ColorGSI — Agent Handoff Guide

Everything a new engineer/agent needs to continue this project. Public repo: https://github.com/evenix13/ColorGSI (owner `evenix13`, Apache-2.0).

## 1. What this is
ColorGSI (`com.realme.gsiswitcher`) boots an ARM64 A/B **GSI inside an isolated userspace container** on a phone with a **locked bootloader** and only temporary root. No flashing: the host OS (ColorOS 17) keeps running its kernel, HALs and modem; only its Zygote / SurfaceFlinger / system_server are stopped and a guest Android framework is started in a private mount namespace (`unshare -m` + `pivot_root`) with a private binderfs bridged to the host via `binder_bridge`.

- Reference device (only **Tested**): realme 15 Pro 5G `RMX5101`, Snapdragon 7 Gen 4, ColorOS 17 / Android 17 (SDK 37), kernel 6.6.118-android15, temp root = Leviathan + SukiSU Nova.
- Build host: iPad Air 2 running Arch Linux ARM (aarch64, 2 GB RAM). Build is pure CLI, no Gradle.
- User language: Russian (chat); repo/docs: English.

## 2. Status (v2.3.7)
| Guest | Result on RMX5101 |
|---|---|
| AOSP 16 vanilla | **Works**: lockscreen, touch, buttons, shade, Wi-Fi, audio, ADB, Back to ColorOS. Camera does not work |
| LineageOS 23.2 (A16) | Fix for APEX name variants added in v2.3.5, **not yet retested** |
| PixelOS 17 (A17) | v2.3.6 failed (`Signature mismatch` from swapping host `tethering`). v2.3.7 keeps guest `tethering` and explicitly bind-mounts `/sys/fs/bpf` so `BpfNetMaps` finds host BPF maps — **needs test** |
| LineageOS 21 (A14) | Fails: `EGL15.EGL_NO_CONTEXT` JNI abort (old framework vs new ART). Unsupported |
| Others in catalog | Untested |

Release history: v2.3.3 (AID_SYSTEM binder_bridge, lmkd_stub), v2.3.4 (AppSearch libicing alias), v2.3.5 (apexdata dirs, APEX name variants), v2.3.6 (reverted host tethering swap), v2.3.7 (explicit `/sys/fs/bpf` bind mount).

## 3. Repository layout
```
AndroidManifest.xml      versionCode/versionName (bump on every release)
build_apk.sh             full build: sh -n scripts, static C, aapt2, javac, d8, zipalign, apksign
src/com/realme/gsiswitcher/
  MainActivity.java      4-tab OLED UI, download, root launch, log console (large file)
  RomCatalog.java        18 verified GSI presets + local image matching
  RomCatalogController.java  Store tab controller
  RomPickerDialog.java   legacy, unused
res/                     layouts/drawables/values (dark theme)
assets/*.sh              root-side scripts (see 5)
native/*.c               static aarch64 helpers (see 6)
back_app/                in-guest "Back to ColorOS" app source -> assets/BackToColorOS.apk
keystore/ build/ out/    ignored; APK ends in out/RealmeGSISwitcher.apk
```
Compiled assets (`assets/zygote_exec key_watchdog binder_bridge simg2img lmkd_stub BackToColorOS.apk`) are git-ignored and built by `build_apk.sh`. `MainActivity.BUNDLED_ASSETS` lists what is extracted to `/data/local/tmp/gsi_stage/scripts/`.

## 4. Build / deploy
```
bash build_apk.sh                     # ~40 s; produces out/RealmeGSISwitcher.apk
adb install -r out/RealmeGSISwitcher.apk
```
Constraints: pure Java 11 (minSdk 33, targetSdk 34), no Gradle/Kotlin/AndroidX/NDK, `-Xmx512m`. Static C must compile warning-free with `gcc -static -O2 -Wall -Wextra -Wshadow -Wformat=2 -Wundef -Wnull-dereference -Wstrict-prototypes` (add `-pthread` for binder_bridge). All scripts must pass `sh -n`. Never mention Samsung / One UI / Knox anywhere.
In the agent sandbox, `adb` and copying to `~/Downloads` need `BypassSandbox: true`. Phone is reached over Wireless ADB (`adb mdns services`; VPN on the phone must be off; Wireless Debugging only visible while ColorOS runs, not while a guest is active).

## 5. Runtime flow (assets/)
1. **Stage 1 `gsi_unpack.sh`**: `.img.xz/.gz/.zip` -> raw `.img` (sparse via `simg2img`), atomic `.part`.
2. **Stage 2 `guest_prepare.sh`**: mounts the image to `gsi_stage/rootfs`, extracts guest APEXes to `apex_payloads/*.img` (name variants `.release`, `_compressed`, `@ver`; `.apex` and `.capex`), builds `guest_data` (private /data; wipes only when image signature changes), installs helper binaries to `gsi_stage/bin`, generates `fix_app_dirs.sh`, `ensure_app_storage.sh`, `lazy_services.txt`. `/data/user/0` is a **relative symlink `../data`** (never absolute!).
3. **Stage 3 `switch_to_gsi.sh`** (root, detached): preflight, in-memory `resetprop -n` (`ro.crypto.*`, `ro.frp.pst=""`, RescueParty off), logcat to `/data/local/tmp/gsi_boot_logcat.log`, starts `key_watchdog`, stops host zygote/surfaceflinger/wificond, runs `unshare -m guest_inner.sh`, spawns the UI activator (waits for guest system_server, fixes app dirs, wakes screen, dismisses keyguard, starts HOME, writes `gsi_home_diag.log`).
4. **`guest_inner.sh`** (inside new mount ns): builds tmpfs root from rootfs, binds /dev /sys /vendor /odm and OEM partitions RO, mounts guest + host APEXes (skips host `com.android.tethering` replaced by guest unless SDKs match, in which case host tethering is used), masks conflicting VINTF fragments, exposes missing APEX APKs (Bluetooth; NFC skipped on purpose), AppSearch `libicing` alias + private linkerconfig tweak, injects Back to ColorOS APK, binds `guest_data` as /data, **empty read-only /dev/block**, allowlisted /dev/socket, private binderfs + `binder_bridge` + guest servicemanager/hwservicemanager, `lmkd_stub`, `/mnt` tree incl. `/mnt/expand` and `/mnt/pass_through`, guest keystore2/gatekeeperd/installd/artd/surfaceflinger/vold/wificond/idmap2d, computes BOOTCLASSPATH via `derive_classpath`, then `exec zygote_exec`.
5. **`return_to_coloros.sh`**: stops guest processes, umounts, SELinux enforcing, restores props, read-only sha256 audit of host `locksettings.db`. Triggered by `key_watchdog` (VolUp+VolDown 3 s) or by the in-guest app writing `/data/local/tmp/gsi_return/trigger`; ends with reboot.
Other: `preflight_guard.sh` (shared lib: root, battery, lockscreen must be off, SELinux, host OS detection), `diag_realme.sh`, `gsi_tools.sh` (storage info, export logs, wipe guest, clean temp).

## 6. Native helpers (native/)
- `binder_bridge.c`: bridges host and guest binder. Drops to uid/gid 1000 (AID_SYSTEM) keeping only CAP_CHOWN **before** opening binder (kernel latches creds at open; uid 0 breaks host netd/resolv checks). `DENY[]` blocks storage/security/OTA/OEM services (vold, installd, keystore2, lock_settings, weaver, ...). Mirrors host HALs to guest; guest `permission*`/`appops` etc. replace dead host entries via a strict allowlist. Logs to `gsi_bridge.log`.
- `lmkd_stub.c`: passive `/dev/socket/lmkd` (SEQPACKET) that answers GETKILLCNT/UPDATE_PROPS and ignores the rest. Never touches /proc or kill().
- `zygote_launcher.c` (-> `zygote_exec`), `key_watchdog.c`, `simg2img.c`.

## 7. Safety invariants (never break)
- Host data protection: guest sees only `gsi_stage/guest_data`; `/dev/block` is an empty RO tmpfs; `/dev/socket` allowlist only; binder_bridge is mandatory (fail closed, no fallback to host binder).
- Never write/roll back `/data/system/locksettings.db` (a stale restore once locked the user out). Props only via `resetprop -n` (memory).
- Do not stop host audioserver/cameraserver/netd/modem/vendor HALs. There is **no PID namespace**: never expose host lmkd, never run real lmkd.
- Any `nsenter -t $SS_PID` must verify the target mount namespace differs from PID 1 and the guest markers (`gsi_bridge_ready`, empty `/dev/block`).
- Emergency exit must keep working (VolUp+VolDown 3 s).

## 8. Debugging playbook
Pull after each run (phone back in ColorOS, Wireless ADB up): `/data/local/tmp/gsi_{boot_logcat,switcher,ui_activator,home_diag,bridge,key_watchdog}.log`. Typical triage:
1. `gsi_ui_activator.log`: tick lines show zygote/system_server/systemui PIDs; zygote `none` again = crash.
2. `grep -nE "FATAL EXCEPTION|Caused by|Fatal signal|JNI FatalError"` in `gsi_boot_logcat.log` (capped 25000 lines).
3. `gsi_bridge.log` should show `running as ruid=1000 ... cap_chown=yes` and `permission ... registered`.
Past failures and their fixes are the best reference: `/mnt/expand` missing, lmkd stalls, installd EXDEV/UID, host netd UID 0 check, AppSearch libicing, apexdata perms, BPF maps vs tethering module.

## 9. Open work
1. Test PixelOS 17 on v2.3.6; if ConnectivityService still fails check BPF maps (`ls /sys/fs/bpf` on host) and whether other mainline modules (resolv, os.statsd) also need host copies when SDK matches.
2. Retest LineageOS 23.2, then Evolution X 12.4 / MistOS / Infinity-X.
3. Camera in guest (cameraserver/Oplus camera HAL, vendor extensions).
4. Wireless ADB inside guest; battery/charging state propagation is stale after unplugging.
5. Remove unused `RomPickerDialog.java` / `dialog_rom_picker.xml`.

## 10. Workflow rules the user set
- Every code edit used a 5-subagent team (Analyst, 2 Coders, Reviewer, Critic) — **the user later asked to stop using subagents because of quota**; make small, careful edits directly and keep verification (`build_apk.sh`) tight.
- Publish releases with `gh release create vX.Y.Z out/RealmeGSISwitcher.apk` (gh is authenticated outside the sandbox). The signing keystore is never committed.
- Be concise; reply to the user in Russian; keep GitHub text in English.
