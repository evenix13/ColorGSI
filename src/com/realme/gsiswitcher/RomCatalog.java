package com.realme.gsiswitcher;

import java.util.Locale;

/**
 * Центральный каталог проверенных ARM64 A/B образов GSI и вспомогательные функции
 * сопоставления с локальными файлами образов.
 */
public final class RomCatalog {

    public static final int CAT_ALL = 0;
    public static final int CAT_A17 = 1;
    public static final int CAT_OEM = 2;
    public static final int CAT_AOSP = 3;
    public static final int CAT_DOWNLOADED = 4;

    public static final class GsiPreset {
        public final String id;
        public final int category;
        public final String title;
        public final String androidVer;
        public final String variant;
        public final String sizeHint;
        public final String description;
        public final String ext;
        public final String url;
        public final boolean recommended;

        public GsiPreset(
                String id,
                int category,
                String title,
                String androidVer,
                String variant,
                String sizeHint,
                String description,
                String ext,
                String url,
                boolean recommended) {
            this.id = id;
            this.category = category;
            this.title = title;
            this.androidVer = androidVer;
            this.variant = variant;
            this.sizeHint = sizeHint;
            this.description = description;
            this.ext = ext;
            this.url = url;
            this.recommended = recommended;
        }
    }

    public static final class LocalImage {
        public final String path;
        public final String fileName;
        public final long sizeBytes;

        public LocalImage(String path, String fileName, long sizeBytes) {
            this.path = path;
            this.fileName = fileName;
            this.sizeBytes = sizeBytes;
        }
    }

    // Проверенный каталог из 18 ARM64 A/B оболочек (только .img.xz / .img.gz / .zip — без внешних архиваторов!)
    private static final GsiPreset[] PRESETS = new GsiPreset[] {
        // === Категория 1: Android 17 (SDK 37 · 1-в-1 под ColorOS 17!) ===
        new GsiPreset(
            "pixelos17_gapps",
            CAT_A17,
            "PixelOS 17.0 (GApps)",
            "Android 17",
            "GApps",
            "~1.6 ГБ",
            "SDK 37 · 1-в-1 под ColorOS 17 · чистый Pixel-интерфейс",
            ".img.xz",
            "https://github.com/Doze-off/PixelOS_GSI_treble/releases/download/2026-12-07/PixelOS-17.0-GSI_treble_arm64-ab-GAPPS-20261207.img.xz",
            true
        ),
        new GsiPreset(
            "evox124_a17",
            CAT_A17,
            "Evolution X 12.4 (GApps)",
            "Android 17",
            "GApps",
            "~1.7 ГБ",
            "SDK 37 · 1-в-1 под ColorOS 17 · расширенная кастомизация",
            ".img.xz",
            "https://github.com/Doze-off/EvoX_treble/releases/download/2026-12-01/Evox-12.4-GSI_treble_arm64-ab-GAPPS-Official-20261201.img.xz",
            true
        ),
        new GsiPreset(
            "infinityx43_a17",
            CAT_A17,
            "Project Infinity-X 4.3 (GApps)",
            "Android 17",
            "GApps",
            "~1.6 ГБ",
            "SDK 37 · 1-в-1 под ColorOS 17 · плавный интерфейс",
            ".img.xz",
            "https://github.com/Doze-off/ProjectInfinity-X_gsi/releases/download/2026-12-05/Infinity-X-4.3-GSI_treble_arm64-ab-GAPPS-Official-20261205.img.xz",
            true
        ),
        new GsiPreset(
            "mistos52_a17",
            CAT_A17,
            "MistOS 5.2 (GApps)",
            "Android 17",
            "GApps",
            "~1.5 ГБ",
            "SDK 37 · 1-в-1 под ColorOS 17 · лёгкий и быстрый",
            ".img.xz",
            "https://github.com/Doze-off/Mist-OS_gsi/releases/download/2026-12-01/Mist-OS-5.2-GSI_treble_arm64-ab-GAPPS-Official-20261201.img.xz",
            true
        ),
        new GsiPreset(
            "pixel17_mystic",
            CAT_A17,
            "Pixel Android 17 (Stock Port)",
            "Android 17",
            "OEM Port",
            "~2.1 ГБ",
            "SDK 37 · 1-в-1 под ColorOS 17 · стоковый порт MysticGSI",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/Generic/Pixel-raven-17-15063635-AB-20260327-MysticGSI.zip/download",
            true
        ),

        // === Категория 2: OEM Оболочки (HyperOS / OriginOS / Nothing / Oxygen / Flyme / RedMagic / MyUI) ===
        new GsiPreset(
            "hyperos3_a16",
            CAT_OEM,
            "HyperOS 3 (Xiaomi)",
            "Android 16",
            "OEM Port",
            "~2.6 ГБ",
            "OS3.0.50.2 · фирменная оболочка Xiaomi (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/HyperOS/Hyperos-pudding-16-OS3.0.50.2.W-AB-20260122-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "originos5_a15",
            CAT_OEM,
            "OriginOS 5 (vivo)",
            "Android 15",
            "OEM Port",
            "~2.5 ГБ",
            "PD2266 · плавная оболочка vivo (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/OriginOS/Originos-PD2266-15-compiler250711173629-AB-20260208-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "nothingos4_a16",
            CAT_OEM,
            "Nothing OS 4.0 (Nothing)",
            "Android 16",
            "OEM Port",
            "~2.2 ГБ",
            "Asteroids · минималистичный стиль Nothing (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/Nothing/Nothing-Asteroids-16-2511181551-AB-20260111-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "oxygenos16_a16",
            CAT_OEM,
            "OxygenOS 16 (OnePlus)",
            "Android 16",
            "OEM Port",
            "~2.5 ГБ",
            "OP595DL1 · быстрая оболочка OnePlus (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/Oxygen/Oxygenos-OP595DL1-16-1763388908922-AB-20260104-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "flyme12_a15",
            CAT_OEM,
            "FlymeOS 12 (Meizu)",
            "Android 15",
            "OEM Port",
            "~2.4 ГБ",
            "Meizu 22 · фирменная оболочка Meizu (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/Flyme/Flyme-Meizu22-15-174583518-AB-20250915-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "redmagic_a14",
            CAT_OEM,
            "RedMagic OS (Nubia Gaming)",
            "Android 14",
            "OEM Port",
            "~2.3 ГБ",
            "NX769J · игровая оболочка Nubia (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/RedMagic/Redmagic-NX769J-14-20240223.140906-AB-20241109-MysticGSI.zip/download",
            false
        ),
        new GsiPreset(
            "myui_a14",
            CAT_OEM,
            "MyUI / HelloUI (Motorola)",
            "Android 14",
            "OEM Port",
            "~2.1 ГБ",
            "eqe · чистая оболочка Motorola (MysticGSI)",
            ".zip",
            "https://sourceforge.net/projects/mystic-gsi-updates/files/MyUI/Myui-eqe-14-ce451-AB-20241205-MysticGSI.zip/download",
            false
        ),

        // === Категория 3: Чистый AOSP / LineageOS / crDroid ===
        new GsiPreset(
            "aosp16_vanilla",
            CAT_AOSP,
            "AOSP 16.0 Vanilla",
            "Android 16",
            "Vanilla",
            "~840 МБ",
            "Чистый AOSP без Google-сервисов · быстрый старт",
            ".img.xz",
            "https://github.com/ponces/treble_aosp/releases/download/v2025.06.25/aosp-arm64-ab-vanilla-16.0-20250625.img.xz",
            false
        ),
        new GsiPreset(
            "aosp16_gapps",
            CAT_AOSP,
            "AOSP 16.0 GApps",
            "Android 16",
            "GApps",
            "~1.4 ГБ",
            "Чистый AOSP с предустановленными Google-сервисами",
            ".img.xz",
            "https://github.com/ponces/treble_aosp/releases/download/v2025.06.25/aosp-arm64-ab-gapps-16.0-20250625.img.xz",
            false
        ),
        new GsiPreset(
            "lineage232_gapps",
            CAT_AOSP,
            "LineageOS 23.2 GApps",
            "Android 16",
            "GApps",
            "~1.5 ГБ",
            "Doze-off · стабильный LineageOS с Google-сервисами",
            ".img.xz",
            "https://github.com/Doze-off/lineage_treble/releases/download/2026-06-03/LineageOS-23.2_GSI_treble_arm64-ab-GAPPS-20260603.img.xz",
            false
        ),
        new GsiPreset(
            "lineage232_vanilla",
            CAT_AOSP,
            "LineageOS 23.2 Vanilla",
            "Android 16",
            "Vanilla",
            "~950 МБ",
            "Doze-off · чистый LineageOS без лишних сервисов",
            ".img.xz",
            "https://github.com/Doze-off/lineage_treble/releases/download/2026-06-03/LineageOS-23.2_GSI_treble_arm64-ab-VANILLA-20260603.img.xz",
            false
        ),
        new GsiPreset(
            "lineage21_td",
            CAT_AOSP,
            "LineageOS 21 TD Vanilla",
            "Android 14",
            "Vanilla",
            "~820 МБ",
            "AndyYan · лёгкий проверенный TrebleDroid образ",
            ".img.gz",
            "https://sourceforge.net/projects/andyyan-gsi/files/lineage-21-td/lineage-21.0-20250621-UNOFFICIAL-arm64_bvS.img.gz/download",
            false
        ),
        new GsiPreset(
            "crdroid10_gapps",
            CAT_AOSP,
            "crDroid 10.13 GApps",
            "Android 14",
            "GApps",
            "~1.5 ГБ",
            "Гибкая кастомизация интерфейса и быстрая работа",
            ".img.xz",
            "https://github.com/naz664/crDroid_gsi/releases/download/v2025.03.08/crDroid-10.13-arm64_bgN-Unofficial.img.xz",
            false
        )
    };

    private RomCatalog() {
    }

    public static GsiPreset[] getAllPresets() {
        return PRESETS.clone();
    }

    public static int getPresetCount() {
        return PRESETS.length;
    }

    public static GsiPreset findPresetForFileName(String fileName) {
        if (fileName == null || fileName.trim().isEmpty()) {
            return null;
        }
        String low = fileName.trim().toLowerCase(Locale.US);

        // 1. Точное совпадение вида <id>.img или <id>
        for (GsiPreset p : PRESETS) {
            String pid = p.id.toLowerCase(Locale.US);
            if (low.equals(pid + ".img") || low.equals(pid)) {
                return p;
            }
        }

        // 2. Совпадение по префиксу (выбираем самый длинный id для исключения коллизий)
        GsiPreset best = null;
        for (GsiPreset p : PRESETS) {
            String pid = p.id.toLowerCase(Locale.US);
            if (low.startsWith(pid)) {
                if (best == null || pid.length() > best.id.length()) {
                    best = p;
                }
            }
        }
        return best;
    }

    public static String prettyNameForImage(String fileName) {
        if (fileName == null || fileName.trim().isEmpty()) {
            return "";
        }
        String trimmed = fileName.trim();
        GsiPreset preset = findPresetForFileName(trimmed);
        if (preset != null) {
            return preset.title;
        }
        if (trimmed.toLowerCase(Locale.US).endsWith(".img") && trimmed.length() > 4) {
            return trimmed.substring(0, trimmed.length() - 4);
        }
        return trimmed;
    }

    public static String formatBytes(long bytes) {
        if (bytes <= 0L) {
            return "0 Б";
        }
        if (bytes >= 1073741824L) {
            return String.format(Locale.US, "%.2f ГБ", bytes / 1073741824.0);
        }
        if (bytes >= 1048576L) {
            long mb = Math.max(1L, Math.round(bytes / 1048576.0));
            return mb + " МБ";
        }
        if (bytes >= 1024L) {
            long kb = Math.max(1L, Math.round(bytes / 1024.0));
            return kb + " КБ";
        }
        return bytes + " Б";
    }
}
