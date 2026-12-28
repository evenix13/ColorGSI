package com.realme.gsiswitcher;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.Dialog;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.res.AssetManager;
import android.database.Cursor;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.text.InputType;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.BufferedInputStream;
import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.net.HttpURLConnection;
import java.net.URL;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Приложение управления изолированным userspace-контейнером GSI на realme 15 Pro 5G (ColorOS 17).
 * Чистая Java (без AndroidX/Gradle), современный карточный интерфейс в стиле OneOS,
 * каталог оболочек RomCatalog/RomPickerDialog, контроль хранилища и безопасные утилиты gsi_tools.sh.
 */
public class MainActivity extends Activity {

    private static final int REQ_PICK_IMG = 1001;
    private static final String STAGE_SCRIPTS = "/data/local/tmp/gsi_stage/scripts";
    private static final String STAGE_IMAGES = "/data/local/tmp/gsi_stage/images";
    private static final String STAGE_FLAGS = "/data/local/tmp/gsi_stage/flags";
    private static final String LOG_PATH = "/data/local/tmp/gsi_switcher.log";
    private static final String UI_CONSOLE_LOG_NAME = "ui_console.log";
    private static final long MAX_UI_LOG_BYTES = 1048576L;

    private static final String[] BUNDLED_ASSETS = new String[] {
        "preflight_guard.sh",
        "diag_realme.sh",
        "guest_prepare.sh",
        "guest_inner.sh",
        "switch_to_gsi.sh",
        "return_to_coloros.sh",
        "gsi_unpack.sh",
        "gsi_tools.sh",
        "zygote_exec",
        "key_watchdog",
        "binder_bridge",
        "simg2img",
        "BackToColorOS.apk"
    };

    private TextView txtHostOsBadge;
    private TextView txtDeviceModel;
    private TextView indRoot;
    private TextView indSelinux;
    private TextView indLock;
    private TextView indDisk;
    private TextView indBattery;
    private TextView indStageStorage;
    private TextView txtPreparedBadge;
    private TextView txtActiveTitle;
    private TextView txtImgPath;
    private TextView txtProgressLabel;
    private TextView txtLog;
    private TextView btnClearLog;
    private LinearLayout layoutProgress;
    private ProgressBar dlProgress;
    private ScrollView logScroll;

    private Button btnRefresh;
    private Button btnCancelDl;
    private Button btnOpenCatalog;
    private Button btnCatDownloaded;
    private Button btnCatA17;
    private Button btnCatOem;
    private Button btnCatAosp;
    private Button btnDiag;
    private Button btnExportLogs;
    private Button btnWipeGuest;
    private Button btnPrepare;
    private Button btnSwitch;
    private Button btnReturn;

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final StringBuilder logBuffer = new StringBuilder();
    private final Object storageLock = new Object();
    private final Object uiLogLock = new Object();

    private final List<RomCatalog.LocalImage> cachedLocalImages = new ArrayList<>();
    private final Map<String, Long> localImageSizes = new HashMap<>();

    private final AtomicBoolean busy = new AtomicBoolean(false);
    private final AtomicBoolean downloadCancelled = new AtomicBoolean(false);
    private volatile HttpURLConnection activeConn = null;
    private volatile InputStream activeStream = null;

    private Dialog activePickerDialog = null;

    private volatile String hostOsName = "ColorOS 17";
    private volatile String hostDeviceLabel = "RMX5101";
    private volatile String selectedImgPath = "";
    private volatile String preparedImagePath = "";
    private volatile boolean stagePrepared = false;
    private volatile boolean rootfsMounted = false;
    private volatile boolean lockDisabledOk = false;

    private volatile int storageImagesCount = 0;
    private volatile int storageImagesMb = 0;
    private volatile int storageGuestDataMb = 0;
    private volatile int storageApexMb = 0;
    private volatile int storageTempMb = 0;
    private volatile int storageTotalMb = 0;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);

        txtHostOsBadge = findViewById(R.id.txtHostOsBadge);
        txtDeviceModel = findViewById(R.id.txtDeviceModel);
        indRoot = findViewById(R.id.indRoot);
        indSelinux = findViewById(R.id.indSelinux);
        indLock = findViewById(R.id.indLock);
        indDisk = findViewById(R.id.indDisk);
        indBattery = findViewById(R.id.indBattery);
        indStageStorage = findViewById(R.id.indStageStorage);
        txtPreparedBadge = findViewById(R.id.txtPreparedBadge);
        txtActiveTitle = findViewById(R.id.txtActiveTitle);
        txtImgPath = findViewById(R.id.txtImgPath);
        layoutProgress = findViewById(R.id.layoutProgress);
        dlProgress = findViewById(R.id.dlProgress);
        txtProgressLabel = findViewById(R.id.txtProgressLabel);
        btnCancelDl = findViewById(R.id.btnCancelDl);
        txtLog = findViewById(R.id.txtLog);
        btnClearLog = findViewById(R.id.btnClearLog);
        logScroll = findViewById(R.id.logScroll);

        btnRefresh = findViewById(R.id.btnRefresh);
        btnOpenCatalog = findViewById(R.id.btnOpenCatalog);
        btnCatDownloaded = findViewById(R.id.btnCatDownloaded);
        btnCatA17 = findViewById(R.id.btnCatA17);
        btnCatOem = findViewById(R.id.btnCatOem);
        btnCatAosp = findViewById(R.id.btnCatAosp);
        btnDiag = findViewById(R.id.btnDiag);
        btnExportLogs = findViewById(R.id.btnExportLogs);
        btnWipeGuest = findViewById(R.id.btnWipeGuest);
        btnPrepare = findViewById(R.id.btnPrepare);
        btnSwitch = findViewById(R.id.btnSwitch);
        btnReturn = findViewById(R.id.btnReturn);

        btnOpenCatalog.setText("📦 Открыть каталог образов (" + RomCatalog.getPresetCount() + " GSI)");

        btnRefresh.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                refreshPreflightIndicators(false);
            }
        });

        btnCancelDl.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                cancelActiveDownload();
            }
        });

        btnOpenCatalog.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRomPicker(RomCatalog.CAT_ALL);
            }
        });

        btnCatDownloaded.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRomPicker(RomCatalog.CAT_DOWNLOADED);
            }
        });

        btnCatA17.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRomPicker(RomCatalog.CAT_A17);
            }
        });

        btnCatOem.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRomPicker(RomCatalog.CAT_OEM);
            }
        });

        btnCatAosp.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRomPicker(RomCatalog.CAT_AOSP);
            }
        });

        indStageStorage.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showStorageBreakdownDialog();
            }
        });

        btnDiag.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                runStageScript("diag_realme.sh", "", "Диагностика " + hostOsName);
            }
        });

        btnExportLogs.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                exportLogs();
            }
        });

        btnWipeGuest.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showWipeGuestConfirmDialog();
            }
        });

        btnPrepare.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (selectedImgPath == null || selectedImgPath.trim().isEmpty()) {
                    appendLog("[UI] Сначала выберите или скачайте оболочку из каталога ниже.");
                    return;
                }
                if (!lockDisabledOk) {
                    showBlockedByLockDialog();
                    return;
                }
                runStageScript("guest_prepare.sh", shellQuote(selectedImgPath), "Этап 2: Подготовка контейнера");
            }
        });

        btnSwitch.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (!lockDisabledOk) {
                    showBlockedByLockDialog();
                    return;
                }
                StringBuilder msg = new StringBuilder();
                if (!stagePrepared) {
                    msg.append("ВНИМАНИЕ: контейнер сейчас не помечен как подготовленный. Рекомендуется сначала нажать «Подготовить».\n\n");
                } else if (selectedImgPath != null && !selectedImgPath.isEmpty()
                        && !selectedImgPath.equals(preparedImagePath)) {
                    msg.append("ВНИМАНИЕ: выбранный образ отличается от последнего подготовленного. Нажмите «Подготовить», чтобы переключиться на новый образ.\n\n");
                }
                msg.append("Контейнер запустится в строгой изоляции (binder_bridge + приватный /data + скрытый /dev/block).\n\n")
                    .append("Аварийный возврат в ").append(hostOsName).append(": удерживайте VolUp + VolDown 3 секунды.\n\n")
                    .append("Продолжить?");

                newAlertBuilder()
                    .setTitle("Запуск контейнера GSI")
                    .setMessage(msg.toString())
                    .setPositiveButton("Запустить", new DialogInterface.OnClickListener() {
                        @Override
                        public void onClick(DialogInterface dialog, int which) {
                            launchDetachedSwitch();
                        }
                    })
                    .setNegativeButton("Отмена", null)
                    .show();
            }
        });

        btnReturn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                runStageScript("return_to_coloros.sh", "", "Безопасный выход");
            }
        });

        btnClearLog.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                logBuffer.setLength(0);
                txtLog.setText("");
            }
        });

        hostOsName = detectInitialHostOs();
        hostDeviceLabel = detectInitialDeviceLabel();
        updateHostInfoHeaderUi();

        trimUiConsoleLogIfOversized();
        appendLog("=== Realme GSI Switcher v2.2.0 (OneOS UI · " + hostDeviceLabel + " / " + hostOsName + ") ===");
        appendLog("Изоляция: binder_bridge + приватный /data + VINTF-защита");
        updatePreparedBadgeUi();
        refreshPreflightIndicators(true);
    }

    private static String detectInitialHostOs() {
        String rel = (Build.VERSION.RELEASE != null && !Build.VERSION.RELEASE.trim().isEmpty())
            ? Build.VERSION.RELEASE.trim()
            : ("SDK " + Build.VERSION.SDK_INT);
        String combined = ((Build.MANUFACTURER != null ? Build.MANUFACTURER : "") + " "
            + (Build.BRAND != null ? Build.BRAND : "") + " "
            + (Build.MODEL != null ? Build.MODEL : "")).toLowerCase(Locale.US);
        if (combined.contains("oneplus")) {
            return "OxygenOS " + rel;
        }
        if (combined.contains("realme") || combined.contains("oppo") || combined.contains("rmx")) {
            return "ColorOS " + rel;
        }
        if (combined.contains("xiaomi") || combined.contains("redmi") || combined.contains("poco")) {
            return "HyperOS " + rel;
        }
        if (combined.contains("vivo") || combined.contains("iqoo")) {
            return "OriginOS " + rel;
        }
        if (combined.contains("nothing")) {
            return "Nothing OS " + rel;
        }
        if (combined.contains("google")) {
            return "Pixel Android " + rel;
        }
        if (combined.contains("motorola") || combined.contains("moto")) {
            return "HelloUI " + rel;
        }
        return "Android " + rel;
    }

    private static String detectInitialDeviceLabel() {
        if (Build.MODEL != null && !Build.MODEL.trim().isEmpty()) {
            return Build.MODEL.trim();
        }
        if (Build.DEVICE != null && !Build.DEVICE.trim().isEmpty()) {
            return Build.DEVICE.trim();
        }
        return "Android ARM64";
    }

    private void updateHostInfoHeaderUi() {
        final String osLabel = hostOsName + " · Isolated";
        final String devLabel = hostDeviceLabel;
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                if (txtHostOsBadge != null) {
                    txtHostOsBadge.setText(osLabel);
                }
                if (txtDeviceModel != null) {
                    txtDeviceModel.setText(devLabel);
                }
            }
        });
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        if (activePickerDialog != null) {
            try {
                if (activePickerDialog.isShowing()) {
                    activePickerDialog.dismiss();
                }
            } catch (Exception ignored) {
            }
            activePickerDialog = null;
        }
        downloadCancelled.set(true);
        closeActiveDownloadHandlesAsync();
        executor.shutdownNow();
    }

    private AlertDialog.Builder newAlertBuilder() {
        return new AlertDialog.Builder(MainActivity.this, android.R.style.Theme_Material_Dialog_Alert);
    }

    private boolean isUiSafe() {
        return !isFinishing() && !isDestroyed();
    }

    private File getUiConsoleLogFile() {
        return new File(getFilesDir(), UI_CONSOLE_LOG_NAME);
    }

    private void trimUiConsoleLogIfOversized() {
        synchronized (uiLogLock) {
            try {
                File f = getUiConsoleLogFile();
                if (f.isFile() && f.length() > MAX_UI_LOG_BYTES) {
                    f.delete();
                }
            } catch (Exception ignored) {
            }
        }
    }

    private long sweepStaleDownloads() {
        long freedBytes = 0L;
        try {
            File dlDir = new File(getFilesDir(), "gsi_downloads");
            if (dlDir.isDirectory()) {
                File[] files = dlDir.listFiles();
                if (files != null) {
                    for (File f : files) {
                        if (f != null && f.isFile()) {
                            long len = f.length();
                            if (f.delete()) {
                                freedBytes += len;
                            }
                        }
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return freedBytes;
    }

    private void setButtonsEnabled(final boolean enabled) {
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                btnRefresh.setEnabled(enabled);
                btnOpenCatalog.setEnabled(enabled);
                btnCatDownloaded.setEnabled(enabled);
                btnCatA17.setEnabled(enabled);
                btnCatOem.setEnabled(enabled);
                btnCatAosp.setEnabled(enabled);
                btnDiag.setEnabled(enabled);
                btnExportLogs.setEnabled(enabled);
                btnWipeGuest.setEnabled(enabled);
                btnPrepare.setEnabled(enabled);
                btnSwitch.setEnabled(enabled);
                btnReturn.setEnabled(enabled);
                indStageStorage.setEnabled(enabled);
            }
        });
    }

    private void setSelectedImageUi(final String path) {
        selectedImgPath = (path != null) ? path.trim() : "";
        final String curPath = selectedImgPath;
        final long knownBytes = lookupImageSizeBytes(curPath);
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                if (curPath.isEmpty()) {
                    txtActiveTitle.setText("Образ не выбран");
                    txtImgPath.setText(getString(R.string.no_img_selected));
                } else {
                    String base = new File(curPath).getName();
                    txtActiveTitle.setText(RomCatalog.prettyNameForImage(base));
                    if (knownBytes > 0) {
                        txtImgPath.setText(curPath + " · " + RomCatalog.formatBytes(knownBytes));
                    } else {
                        txtImgPath.setText(curPath);
                    }
                }
                updatePreparedBadgeUi();
            }
        });
    }

    private long lookupImageSizeBytes(String path) {
        if (path == null || path.isEmpty()) return 0L;
        synchronized (storageLock) {
            Long cached = localImageSizes.get(path);
            if (cached != null && cached > 0L) {
                return cached;
            }
        }
        try {
            File f = new File(path);
            if (f.isFile()) return f.length();
        } catch (Exception ignored) {
        }
        return 0L;
    }

    private void updatePreparedBadgeUi() {
        final String curPath = selectedImgPath != null ? selectedImgPath : "";
        final boolean ready = stagePrepared && !curPath.isEmpty() && curPath.equals(preparedImagePath);
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                if (curPath.isEmpty()) {
                    txtPreparedBadge.setText("○ Не выбран");
                    txtPreparedBadge.setTextColor(Color.parseColor("#94A3B8"));
                    txtPreparedBadge.setBackgroundResource(R.drawable.pill_bg);
                } else if (ready) {
                    txtPreparedBadge.setText("● Готов к запуску");
                    txtPreparedBadge.setTextColor(Color.parseColor("#34D399"));
                    txtPreparedBadge.setBackgroundResource(R.drawable.badge_downloaded);
                } else {
                    txtPreparedBadge.setText("▲ Нужна подготовка");
                    txtPreparedBadge.setTextColor(Color.parseColor("#FBBF24"));
                    txtPreparedBadge.setBackgroundResource(R.drawable.badge_warn);
                }
            }
        });
    }

    private void setProgressUi(final boolean visible, final int pct, final String label, final boolean showCancel) {
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                if (visible && showCancel && downloadCancelled.get()) {
                    return;
                }
                layoutProgress.setVisibility(visible ? View.VISIBLE : View.GONE);
                if (visible) {
                    dlProgress.setIndeterminate(pct < 0);
                    if (pct >= 0) dlProgress.setProgress(Math.min(100, pct));
                    txtProgressLabel.setText(label != null ? label : "");
                    btnCancelDl.setVisibility(showCancel ? View.VISIBLE : View.GONE);
                    btnCancelDl.setEnabled(showCancel && !downloadCancelled.get());
                }
            }
        });
    }

    private void cancelActiveDownload() {
        if (downloadCancelled.compareAndSet(false, true)) {
            appendLog("[download] Запрошена отмена загрузки пользователем...");
            btnCancelDl.setEnabled(false);
            txtProgressLabel.setText("Отмена загрузки...");
            closeActiveDownloadHandlesAsync();
        }
    }

    private void closeActiveDownloadHandlesAsync() {
        final InputStream streamToClose = activeStream;
        final HttpURLConnection connToClose = activeConn;
        if (streamToClose != null || connToClose != null) {
            Thread t = new Thread(new Runnable() {
                @Override
                public void run() {
                    if (streamToClose != null) {
                        try {
                            streamToClose.close();
                        } catch (Exception ignored) {
                        }
                    }
                    if (connToClose != null) {
                        try {
                            connToClose.disconnect();
                        } catch (Exception ignored) {
                        }
                    }
                }
            }, "dl-cancel");
            t.setDaemon(true);
            t.start();
        }
    }

    private void openRomPicker(int initialCategory) {
        if (busy.get()) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        if (activePickerDialog != null && activePickerDialog.isShowing()) {
            return;
        }
        final List<RomCatalog.LocalImage> snapshot;
        synchronized (storageLock) {
            snapshot = new ArrayList<>(cachedLocalImages);
        }
        String activePrepared = stagePrepared ? preparedImagePath : "";
        final Dialog dlg = RomPickerDialog.show(
            this,
            initialCategory,
            snapshot,
            selectedImgPath,
            activePrepared,
            new RomPickerDialog.Listener() {
                @Override
                public void onDownloadPreset(RomCatalog.GsiPreset preset, boolean autoPrepare) {
                    if (preset == null) return;
                    downloadAndUnpackGsi(preset.id, preset.title, preset.url, preset.ext, autoPrepare);
                }

                @Override
                public void onSelectLocalImage(String path, boolean autoPrepare) {
                    if (path == null || path.trim().isEmpty()) return;
                    setSelectedImageUi(path);
                    appendLog("[UI] Выбран локальный образ: " + path);
                    if (autoPrepare) {
                        if (!lockDisabledOk) {
                            showBlockedByLockDialog();
                        } else {
                            runStageScript("guest_prepare.sh", shellQuote(path), "Этап 2: Подготовка контейнера");
                        }
                    }
                }

                @Override
                public void onDeleteLocalImage(String path) {
                    requestDeleteLocalImage(path);
                }

                @Override
                public void onCustomUrlRequested() {
                    showCustomUrlDialog();
                }

                @Override
                public void onFilePickerRequested() {
                    launchFilePicker();
                }

                @Override
                public void onManualPathRequested() {
                    showManualPathDialog();
                }
            }
        );
        activePickerDialog = dlg;
        if (dlg != null) {
            dlg.setOnDismissListener(new DialogInterface.OnDismissListener() {
                @Override
                public void onDismiss(DialogInterface d) {
                    if (activePickerDialog == dlg) {
                        activePickerDialog = null;
                    }
                }
            });
        }
    }

    private void launchFilePicker() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        try {
            startActivityForResult(intent, REQ_PICK_IMG);
        } catch (Exception e) {
            appendLog("[UI] Ошибка открытия проводника: " + e.getMessage());
            showManualPathDialog();
        }
    }

    private void requestDeleteLocalImage(final String path) {
        if (path == null || path.trim().isEmpty()) return;
        if (!path.startsWith(STAGE_IMAGES + "/") || path.contains("..")) {
            appendLog("[БЕЗОПАСНОСТЬ] Удаление отклонено: путь вне " + STAGE_IMAGES + "/ (" + path + ")");
            return;
        }
        if (rootfsMounted && path.equals(preparedImagePath)) {
            newAlertBuilder()
                .setTitle("Образ используется")
                .setMessage("Этот образ сейчас смонтирован в rootfs контейнера. Сначала выполните «Безопасный выход», затем повторите удаление.")
                .setPositiveButton("Понятно", null)
                .show();
            return;
        }
        deleteLocalImage(path);
    }

    private void deleteLocalImage(final String path) {
        if (path == null || !path.startsWith(STAGE_IMAGES + "/") || path.contains("..")) {
            appendLog("[БЕЗОПАСНОСТЬ] Запрещённый путь для удаления: " + path);
            return;
        }
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    String qPath = shellQuote(path);
                    String cmd = "rm -f " + qPath
                        + " && if [ -r " + STAGE_FLAGS + "/gsi_image_path ] "
                        + "&& [ \"$(head -n 1 " + STAGE_FLAGS + "/gsi_image_path | tr -d '\\r\\n')\" = " + qPath + " ]; then "
                        + "rm -f " + STAGE_FLAGS + "/gsi_image_path " + STAGE_FLAGS + "/prepared; fi";
                    int rc = runRootCommandRaw(cmd, true);
                    if (rc == 0) {
                        appendLog("[UI] Удалён образ: " + path);
                        if (path.equals(selectedImgPath)) {
                            setSelectedImageUi("");
                        }
                    } else {
                        appendLog("[UI] Не удалось удалить образ (rc=" + rc + ")");
                    }
                } finally {
                    refreshPreflightIndicatorsSync();
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private void showBlockedByLockDialog() {
        appendLog("[БЕЗОПАСНОСТЬ] Запуск заблокирован: проверьте блокировку экрана и разблокировку User 0 CE!");
        newAlertBuilder()
            .setTitle("Запуск запрещён")
            .setMessage("Обнаружена активная защита экрана " + hostOsName + " (PIN/пароль/ключ/биометрия) или неразблокированный User 0 CE.\n\nОтключите PIN/пароль и биометрию в настройках " + hostOsName + ", затем нажмите «↻ Обновить».")
            .setPositiveButton("Понятно", null)
            .show();
    }

    private void showStorageBreakdownDialog() {
        if (busy.get()) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        StringBuilder sb = new StringBuilder();
        sb.append("Образы GSI (.img): ").append(storageImagesCount).append(" шт. · ").append(formatMb(storageImagesMb)).append('\n');
        sb.append("Данные гостя (guest_data): ").append(formatMb(storageGuestDataMb)).append('\n');
        sb.append("Кэш APEX (apex_payloads): ").append(formatMb(storageApexMb)).append('\n');
        sb.append("Временные файлы (temp): ").append(formatMb(storageTempMb)).append('\n');
        sb.append("──────────────────────────\n");
        sb.append("Всего в gsi_stage: ").append(formatMb(storageTotalMb)).append('\n');
        sb.append("Состояние rootfs: ").append(rootfsMounted ? "смонтирован" : "размонтирован");

        newAlertBuilder()
            .setTitle("Хранилище контейнера GSI")
            .setMessage(sb.toString())
            .setPositiveButton("Очистить временные файлы", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    cleanTempStorage();
                }
            })
            .setNeutralButton("Обновить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    refreshPreflightIndicators(false);
                }
            })
            .setNegativeButton("Закрыть", null)
            .show();
    }

    private void cleanTempStorage() {
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    appendLog("\n=== Очистка временных файлов (clean_temp) ===");
                    long sweptBytes = sweepStaleDownloads();
                    if (sweptBytes > 0L) {
                        appendLog("[cleanup] Удалены незавершённые загрузки: " + RomCatalog.formatBytes(sweptBytes));
                    }
                    if (!extractAssetsToStage()) {
                        appendLog("[ОШИБКА] Не удалось подготовить скрипты (проверьте root-права).");
                        return;
                    }
                    int rc = runRootCommandRaw("sh " + STAGE_SCRIPTS + "/gsi_tools.sh clean_temp", true);
                    appendLog("=== Завершено (код возврата: " + rc + ") ===");
                } finally {
                    refreshPreflightIndicatorsSync();
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private void showWipeGuestConfirmDialog() {
        if (busy.get()) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        newAlertBuilder()
            .setTitle("Сброс данных гостя GSI")
            .setMessage("Будет очищена только изолированная папка гостя (guest_data) и флаг подготовки (prepared).\n\n"
                + "Скачанные образы GSI (.img) и все данные хостовой " + hostOsName + " останутся полностью нетронутыми.\n\n"
                + "После сброса потребуется повторно нажать «Подготовить». Продолжить?")
            .setPositiveButton("Сбросить гостя", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    runStageScript("gsi_tools.sh", "wipe_guest", "Сброс данных гостя (wipe_guest)");
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private void exportLogs() {
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                String exportPath = "";
                String exportSize = "";
                int rc = -1;
                try {
                    appendLog("\n=== Экспорт диагностических логов ===");
                    if (!extractAssetsToStage()) {
                        appendLog("[ОШИБКА] Не удалось подготовить скрипты (проверьте root-права).");
                        return;
                    }
                    File uiLog = getUiConsoleLogFile();
                    String uiLogArg = uiLog.isFile() ? (" " + shellQuote(uiLog.getAbsolutePath())) : "";
                    ProcessBuilder pb = new ProcessBuilder(
                        "su", "-c", "sh " + STAGE_SCRIPTS + "/gsi_tools.sh export_logs" + uiLogArg
                    );
                    pb.redirectErrorStream(true);
                    Process proc = pb.start();
                    try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream()))) {
                        String line;
                        while ((line = br.readLine()) != null) {
                            appendLog(line);
                            if (line.startsWith("EXPORT_PATH=")) {
                                exportPath = line.substring("EXPORT_PATH=".length()).trim();
                            } else if (line.startsWith("EXPORT_SIZE=")) {
                                exportSize = line.substring("EXPORT_SIZE=".length()).trim();
                            }
                        }
                    }
                    rc = proc.waitFor();
                    appendLog("=== Экспорт завершён (код возврата: " + rc + ") ===");
                } catch (Exception e) {
                    appendLog("[export] Исключение: " + e.getMessage());
                } finally {
                    busy.set(false);
                    setButtonsEnabled(true);
                }

                final int finalRc = rc;
                final String finalPath = exportPath;
                final String finalSize = exportSize;
                uiHandler.post(new Runnable() {
                    @Override
                    public void run() {
                        if (!isUiSafe()) return;
                        if (finalRc == 0 && !finalPath.isEmpty()) {
                            newAlertBuilder()
                                .setTitle("Логи экспортированы")
                                .setMessage("Архив успешно сохранён:\n\n" + finalPath
                                    + (finalSize.isEmpty() ? "" : ("\nРазмер: " + finalSize)))
                                .setPositiveButton("OK", null)
                                .show();
                        } else {
                            newAlertBuilder()
                                .setTitle("Ошибка экспорта логов")
                                .setMessage("Не удалось создать архив логов (код " + finalRc + "). Подробности смотрите в консоли.")
                                .setPositiveButton("OK", null)
                                .show();
                        }
                    }
                });
            }
        });
    }

    private EditText createDarkDialogEditText(String hint, String initialText) {
        EditText input = new EditText(this);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        input.setTextColor(Color.parseColor("#F8FAFC"));
        input.setHintTextColor(Color.parseColor("#64748B"));
        if (hint != null) input.setHint(hint);
        if (initialText != null) input.setText(initialText);
        return input;
    }

    private void showCustomUrlDialog() {
        final EditText input = createDarkDialogEditText("https://.../system.img.xz", null);
        newAlertBuilder()
            .setTitle("Прямая ссылка на образ GSI")
            .setView(input)
            .setPositiveButton("Далее", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    String url = input.getText().toString().trim();
                    if (!url.startsWith("http://") && !url.startsWith("https://")) {
                        appendLog("[UI] Некорректная ссылка: требуется http:// или https://");
                        return;
                    }
                    String ext = guessExtensionFromUrl(url);
                    String slug = deriveCustomSlugFromUrl(url);
                    askDownloadAndPrepare(slug, "Пользовательский GSI (" + slug + ")", url, ext);
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private static String deriveCustomSlugFromUrl(String url) {
        String clean = url;
        int q = clean.indexOf('?');
        if (q >= 0) clean = clean.substring(0, q);
        int hash = clean.indexOf('#');
        if (hash >= 0) clean = clean.substring(0, hash);
        while (clean.endsWith("/")) {
            clean = clean.substring(0, clean.length() - 1);
        }

        String[] segments = clean.split("/");
        String candidate = "";
        for (int i = segments.length - 1; i >= 0; i--) {
            String seg = segments[i].trim();
            if (seg.isEmpty() || "download".equalsIgnoreCase(seg)) {
                continue;
            }
            candidate = seg;
            break;
        }

        String low = candidate.toLowerCase(Locale.US);
        String[] exts = new String[] {
            ".img.xz", ".img.gz", ".tar.gz", ".tar.xz", ".img.zst",
            ".img", ".xz", ".gz", ".zip", ".7z", ".zst"
        };
        for (String e : exts) {
            if (low.endsWith(e)) {
                candidate = candidate.substring(0, candidate.length() - e.length());
                break;
            }
        }

        StringBuilder sb = new StringBuilder();
        boolean lastUnderscore = false;
        for (int i = 0; i < candidate.length(); i++) {
            char ch = candidate.charAt(i);
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) {
                sb.append(Character.toLowerCase(ch));
                lastUnderscore = false;
            } else if (!lastUnderscore && sb.length() > 0) {
                sb.append('_');
                lastUnderscore = true;
            }
        }
        String sanitized = sb.toString();
        while (sanitized.endsWith("_")) {
            sanitized = sanitized.substring(0, sanitized.length() - 1);
        }
        if (sanitized.isEmpty()) {
            String ts = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
            return "custom_gsi_" + ts;
        }
        String full = "custom_" + sanitized;
        if (full.length() > 32) {
            full = full.substring(0, 32);
            while (full.endsWith("_")) {
                full = full.substring(0, full.length() - 1);
            }
        }
        return full.length() > 7 ? full : ("custom_gsi_" + new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date()));
    }

    private void askDownloadAndPrepare(final String id, final String title, final String url, final String ext) {
        newAlertBuilder()
            .setTitle(title)
            .setMessage("Образ будет скачан и автоматически распакован в " + STAGE_IMAGES + "/ (sparse → raw конвертируется автоматически).\n\nСразу подготовить контейнер (Этап 2)?")
            .setPositiveButton("Скачать + подготовить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    downloadAndUnpackGsi(id, title, url, ext, true);
                }
            })
            .setNeutralButton("Только скачать", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    downloadAndUnpackGsi(id, title, url, ext, false);
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private void downloadAndUnpackGsi(final String id, final String title, final String urlStr,
                                      final String ext, final boolean autoPrepare) {
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        downloadCancelled.set(false);
        setButtonsEnabled(false);
        setProgressUi(true, -1, "Подключение к серверу...", true);

        executor.execute(new Runnable() {
            @Override
            public void run() {
                File dlFile = null;
                try {
                    appendLog("\n=== Автоустановка GSI: " + title + " ===");
                    if (!extractAssetsToStage()) {
                        appendLog("[ОШИБКА] Не удалось подготовить root-скрипты.");
                        return;
                    }

                    File dlDir = new File(getFilesDir(), "gsi_downloads");
                    if (!dlDir.exists()) dlDir.mkdirs();
                    dlFile = new File(dlDir, id + ext);
                    if (dlFile.exists()) dlFile.delete();

                    appendLog("[download] Загрузка: " + urlStr);
                    if (!downloadWithRedirects(urlStr, dlFile)) {
                        if (downloadCancelled.get()) {
                            appendLog("[download] Загрузка отменена пользователем, временный файл удалён.");
                        } else {
                            appendLog("[download] ОШИБКА загрузки образа.");
                        }
                        return;
                    }
                    if (downloadCancelled.get()) {
                        appendLog("[download] Загрузка отменена пользователем, временный файл удалён.");
                        return;
                    }
                    dlFile.setReadable(true, false);

                    setProgressUi(true, -1, "Распаковка образа (gsi_unpack.sh)...", false);
                    appendLog("[unpack] Распаковка образа через root (gsi_unpack.sh)...");
                    String unpackCmd = "sh " + STAGE_SCRIPTS + "/gsi_unpack.sh "
                        + shellQuote(dlFile.getAbsolutePath()) + " " + shellQuote(id);

                    final String[] readyPathHolder = new String[] { "" };
                    ProcessBuilder pb = new ProcessBuilder("su", "-c", unpackCmd);
                    pb.redirectErrorStream(true);
                    Process proc = pb.start();
                    try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream()))) {
                        String line;
                        while ((line = br.readLine()) != null) {
                            appendLog(line);
                            if (line.startsWith("READY_IMG=")) {
                                readyPathHolder[0] = line.substring("READY_IMG=".length()).trim();
                            }
                        }
                    }
                    int rc = proc.waitFor();
                    if (dlFile.exists()) dlFile.delete();

                    if (rc != 0 || readyPathHolder[0].isEmpty()) {
                        appendLog("[unpack] ОШИБКА распаковки (код " + rc + ").");
                        return;
                    }

                    setSelectedImageUi(readyPathHolder[0]);
                    appendLog("[UI] Образ готов и выбран: " + readyPathHolder[0]);

                    if (autoPrepare) {
                        if (!lockDisabledOk) {
                            appendLog("[БЕЗОПАСНОСТЬ] Автоподготовка отменена: активна блокировка экрана " + hostOsName + "!");
                            return;
                        }
                        setProgressUi(true, -1, "Подготовка контейнера (Этап 2)...", false);
                        appendLog("\n=== Автоматический запуск Этапа 2: Подготовка контейнера ===");
                        int prepRc = runRootCommandRaw(
                            "sh " + STAGE_SCRIPTS + "/guest_prepare.sh " + shellQuote(selectedImgPath),
                            true
                        );
                        appendLog("=== Подготовка завершена (код возврата: " + prepRc + ") ===");
                    }
                } catch (Exception e) {
                    if (downloadCancelled.get()) {
                        appendLog("[download] Загрузка отменена пользователем.");
                    } else {
                        appendLog("[download] Исключение: " + e.getMessage());
                    }
                } finally {
                    activeStream = null;
                    activeConn = null;
                    if (dlFile != null && dlFile.exists()) dlFile.delete();
                    setProgressUi(false, 0, "", false);
                    refreshPreflightIndicatorsSync();
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private boolean downloadWithRedirects(String urlStr, File destFile) {
        String currentUrl = urlStr;
        HttpURLConnection conn = null;
        try {
            for (int hop = 0; hop < 12; hop++) {
                if (downloadCancelled.get()) {
                    return false;
                }
                URL url = new URL(currentUrl);
                conn = (HttpURLConnection) url.openConnection();
                activeConn = conn;
                if (downloadCancelled.get()) {
                    conn.disconnect();
                    return false;
                }
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(25000);
                conn.setReadTimeout(60000);
                conn.setRequestProperty("User-Agent", "curl/8.5.0 RealmeGSISwitcher/2.2");

                int code = conn.getResponseCode();
                if (downloadCancelled.get()) {
                    conn.disconnect();
                    return false;
                }
                if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                    String next = conn.getHeaderField("Location");
                    conn.disconnect();
                    activeConn = null;
                    if (next == null || next.isEmpty()) {
                        appendLog("[download] Пустой заголовок Location при редиректе " + code);
                        return false;
                    }
                    if (!next.startsWith("http")) {
                        URL base = new URL(currentUrl);
                        next = new URL(base, next).toString();
                    }
                    currentUrl = next;
                    continue;
                }
                if (code != 200) {
                    appendLog("[download] HTTP ошибка: " + code + " (" + conn.getResponseMessage() + ")");
                    conn.disconnect();
                    return false;
                }

                String ctype = conn.getContentType();
                if (ctype != null && ctype.toLowerCase(Locale.US).startsWith("text/html")) {
                    appendLog("[download] ОШИБКА: сервер вернул HTML вместо файла образа (" + ctype + ").");
                    conn.disconnect();
                    return false;
                }

                long total = conn.getContentLengthLong();
                long totalMb = total > 0 ? (total / 1048576L) : 0;
                appendLog("[download] Начата загрузка" + (total > 0 ? " (" + totalMb + " МБ)" : "") + "...");

                byte[] buf = new byte[65536];
                long done = 0;
                long lastLoggedMb = -1;
                long startMs = System.currentTimeMillis();
                long lastUiMs = startMs;
                long lastSpeedMs = startMs;
                long lastSpeedBytes = 0;
                double smoothedMbps = 0.0;

                try (InputStream rawIn = conn.getInputStream();
                     InputStream in = new BufferedInputStream(rawIn);
                     FileOutputStream fos = new FileOutputStream(destFile)) {
                    activeStream = rawIn;
                    if (downloadCancelled.get()) {
                        return false;
                    }
                    int n;
                    while ((n = in.read(buf)) > 0) {
                        if (downloadCancelled.get()) {
                            return false;
                        }
                        fos.write(buf, 0, n);
                        done += n;
                        long mb = done / 1048576L;
                        long now = System.currentTimeMillis();
                        if (now - lastUiMs >= 400) {
                            long dtMs = Math.max(1L, now - lastSpeedMs);
                            double instMbps = ((done - lastSpeedBytes) / 1048576.0) / (dtMs / 1000.0);
                            smoothedMbps = smoothedMbps <= 0.0 ? instMbps : (smoothedMbps * 0.6 + instMbps * 0.4);
                            lastUiMs = now;
                            lastSpeedMs = now;
                            lastSpeedBytes = done;

                            String speedStr = String.format(Locale.US, "%.1f МБ/с", Math.max(0.0, smoothedMbps));
                            if (total > 0) {
                                int pct = (int) Math.min(100L, (done * 100L) / total);
                                setProgressUi(true, pct,
                                    "Загрузка: " + mb + " / " + totalMb + " МБ (" + pct + "%) · " + speedStr, true);
                            } else {
                                setProgressUi(true, -1,
                                    "Загрузка: " + mb + " МБ · " + speedStr, true);
                            }
                        }
                        if (mb >= lastLoggedMb + 50) {
                            lastLoggedMb = mb;
                            if (total > 0) {
                                int pct = (int) Math.min(100L, (done * 100L) / total);
                                appendLog("[download] Загружено: " + mb + " / " + totalMb + " МБ (" + pct + "%)");
                            } else {
                                appendLog("[download] Загружено: " + mb + " МБ...");
                            }
                        }
                    }
                } finally {
                    activeStream = null;
                }
                conn.disconnect();
                if (downloadCancelled.get()) {
                    return false;
                }
                if (total > 0 && done < total) {
                    appendLog("[download] ОШИБКА: загрузка прервана (" + (done / 1048576L) + " / " + totalMb + " МБ).");
                    return false;
                }
                appendLog("[download] Загрузка завершена: " + (done / 1048576L) + " МБ.");
                return done > 1048576L;
            }
            appendLog("[download] Слишком много редиректов.");
            return false;
        } catch (Exception e) {
            if (!downloadCancelled.get()) {
                appendLog("[download] Сбой сети: " + e.getMessage());
            }
            if (conn != null) {
                try {
                    conn.disconnect();
                } catch (Exception ignored) {
                }
            }
            return false;
        } finally {
            activeStream = null;
            activeConn = null;
        }
    }

    private static String guessExtensionFromUrl(String url) {
        String low = url.toLowerCase(Locale.US);
        if (low.contains(".img.xz")) return ".img.xz";
        if (low.contains(".img.gz")) return ".img.gz";
        if (low.contains(".tar.gz")) return ".tar.gz";
        if (low.contains(".tar.xz")) return ".tar.xz";
        if (low.contains(".img.zst")) return ".img.zst";
        if (low.contains(".7z")) return ".7z";
        if (low.contains(".zip")) return ".zip";
        if (low.contains(".xz")) return ".xz";
        if (low.contains(".gz")) return ".gz";
        return ".img";
    }

    private void showManualPathDialog() {
        final EditText input = createDarkDialogEditText(
            "/sdcard/Download/system.img",
            selectedImgPath.isEmpty() ? "/sdcard/Download/system.img" : selectedImgPath
        );
        newAlertBuilder()
            .setTitle("Путь к raw-образу GSI (.img)")
            .setView(input)
            .setPositiveButton("Выбрать", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    String path = input.getText().toString().trim();
                    if (!path.isEmpty()) {
                        setSelectedImageUi(path);
                        appendLog("[UI] Выбран образ GSI: " + path);
                    }
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_PICK_IMG && resultCode == RESULT_OK && data != null) {
            Uri uri = data.getData();
            if (uri != null) {
                String resolved = resolveUriToPath(uri);
                if (resolved != null && !resolved.isEmpty()) {
                    setSelectedImageUi(resolved);
                    appendLog("[UI] Выбран образ GSI: " + resolved);
                } else {
                    appendLog("[UI] Не удалось автоматически получить абсолютный путь из URI: " + uri);
                    showManualPathDialog();
                }
            }
        }
    }

    private String resolveUriToPath(Uri uri) {
        if ("file".equalsIgnoreCase(uri.getScheme())) {
            return uri.getPath();
        }
        try {
            if (DocumentsContract.isDocumentUri(this, uri)) {
                String docId = DocumentsContract.getDocumentId(uri);
                if ("com.android.externalstorage.documents".equals(uri.getAuthority())) {
                    String[] parts = docId.split(":");
                    if (parts.length == 2 && "primary".equalsIgnoreCase(parts[0])) {
                        return "/sdcard/" + parts[1];
                    }
                }
            }
        } catch (Exception ignored) {
        }
        try (Cursor c = getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String name = c.getString(0);
                if (name != null && !name.isEmpty()) {
                    File candidate = new File("/sdcard/Download", name);
                    if (candidate.exists()) {
                        return candidate.getAbsolutePath();
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return null;
    }

    private boolean extractAssetsToStage() {
        File cacheDir = new File(getFilesDir(), "stage_assets");
        if (!cacheDir.exists() && !cacheDir.mkdirs()) {
            appendLog("[assets] ОШИБКА: не удалось создать " + cacheDir.getAbsolutePath());
            return false;
        }
        AssetManager am = getAssets();
        byte[] buf = new byte[16384];
        for (String name : BUNDLED_ASSETS) {
            File out = new File(cacheDir, name);
            try (InputStream in = am.open(name); FileOutputStream fos = new FileOutputStream(out)) {
                int n;
                while ((n = in.read(buf)) > 0) {
                    fos.write(buf, 0, n);
                }
                out.setReadable(true, false);
                out.setExecutable(true, false);
            } catch (Exception e) {
                appendLog("[assets] ОШИБКА извлечения " + name + ": " + e.getMessage());
                return false;
            }
        }

        String cmd = "mkdir -p " + STAGE_SCRIPTS
            + " && rm -f " + STAGE_SCRIPTS + "/*"
            + " && cp -f " + shellQuote(cacheDir.getAbsolutePath()) + "/* " + STAGE_SCRIPTS + "/"
            + " && chmod 755 " + STAGE_SCRIPTS + "/*";
        int rc = runRootCommandRaw(cmd, false);
        if (rc != 0) {
            appendLog("[assets] ОШИБКА копирования скриптов в " + STAGE_SCRIPTS + " (rc=" + rc + ")");
            return false;
        }
        return true;
    }

    private void refreshPreflightIndicators(final boolean sweepDownloads) {
        if (!busy.compareAndSet(false, true)) return;
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    if (sweepDownloads) {
                        long swept = sweepStaleDownloads();
                        if (swept > 0L) {
                            appendLog("[cleanup] Удалены незавершённые загрузки после прерывания: " + RomCatalog.formatBytes(swept));
                        }
                    }
                    refreshPreflightIndicatorsSync();
                } finally {
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private void refreshPreflightIndicatorsSync() {
        try {
            if (!extractAssetsToStage()) {
                updateIndicator(indRoot, "Root", "FAIL", "Нет доступа");
                updateIndicator(indSelinux, "SELinux", "FAIL", "Неизвестно");
                updateIndicator(indLock, "Блокировка", "FAIL", "Не проверено");
                updateIndicator(indDisk, "Диск", "FAIL", "Не проверено");
                updateIndicator(indBattery, "Батарея", "FAIL", "Не проверено");
                lockDisabledOk = false;
                return;
            }
            ProcessBuilder pb = new ProcessBuilder("su", "-c", "sh " + STAGE_SCRIPTS + "/preflight_guard.sh status");
            pb.redirectErrorStream(true);
            Process proc = pb.start();
            boolean lockOk = false;
            try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream()))) {
                String line;
                while ((line = br.readLine()) != null) {
                    int eq = line.indexOf('=');
                    int bar = line.indexOf('|');
                    if (eq > 0 && bar > eq) {
                        String key = line.substring(0, eq);
                        String st = line.substring(eq + 1, bar);
                        String detail = line.substring(bar + 1);
                        if ("ROOT".equals(key)) updateIndicator(indRoot, "Root", st, detail);
                        else if ("SELINUX".equals(key)) updateIndicator(indSelinux, "SELinux", st, detail);
                        else if ("LOCK".equals(key)) {
                            lockOk = "OK".equals(st);
                            updateIndicator(indLock, "Блокировка", st, detail);
                        } else if ("DISK".equals(key)) updateIndicator(indDisk, "Диск", st, detail);
                        else if ("BATTERY".equals(key)) updateIndicator(indBattery, "Батарея", st, detail);
                        else if ("HOST_OS".equals(key) && "OK".equals(st) && !detail.trim().isEmpty()) {
                            hostOsName = detail.trim();
                            updateHostInfoHeaderUi();
                        } else if ("DEVICE_INFO".equals(key) && "OK".equals(st) && !detail.trim().isEmpty()) {
                            hostDeviceLabel = detail.trim();
                            updateHostInfoHeaderUi();
                        }
                    }
                }
            }
            proc.waitFor();
            lockDisabledOk = lockOk;

            refreshStorageAndState();
            appendLog("[preflight] Проверки обновлены (защита экрана отключена: " + lockDisabledOk + ").");
        } catch (Exception e) {
            lockDisabledOk = false;
            appendLog("[preflight] Ошибка проверки: " + e.getMessage());
        }
    }

    private void refreshStorageAndState() {
        int imgCount = 0;
        int imgMb = 0;
        int guestMb = 0;
        int apexMb = 0;
        int tempMb = 0;
        int totalMb = 0;
        boolean prepared = false;
        String prepPath = "";
        boolean mounted = false;

        List<RomCatalog.LocalImage> foundImages = new ArrayList<>();
        Map<String, Long> foundSizes = new HashMap<>();
        String newestImgPath = "";

        try {
            ProcessBuilder pb = new ProcessBuilder("su", "-c", "sh " + STAGE_SCRIPTS + "/gsi_tools.sh storage_info");
            pb.redirectErrorStream(true);
            Process proc = pb.start();
            try (BufferedReader br = new BufferedReader(new InputStreamReader(proc.getInputStream()))) {
                String line;
                while ((line = br.readLine()) != null) {
                    int eq = line.indexOf('=');
                    if (eq <= 0) continue;
                    String key = line.substring(0, eq).trim();
                    String val = line.substring(eq + 1).trim();
                    if ("IMAGES_COUNT".equals(key)) imgCount = parseIntSafe(val);
                    else if ("IMAGES_MB".equals(key)) imgMb = parseIntSafe(val);
                    else if ("GUEST_DATA_MB".equals(key)) guestMb = parseIntSafe(val);
                    else if ("APEX_MB".equals(key)) apexMb = parseIntSafe(val);
                    else if ("TEMP_MB".equals(key)) tempMb = parseIntSafe(val);
                    else if ("TOTAL_STAGE_MB".equals(key)) totalMb = parseIntSafe(val);
                    else if ("PREPARED".equals(key)) prepared = "1".equals(val);
                    else if ("PREPARED_PATH".equals(key)) prepPath = val;
                    else if ("ROOTFS_MOUNTED".equals(key)) mounted = "1".equals(val);
                    else if ("IMG_ENTRY".equals(key)) {
                        int bar = val.lastIndexOf('|');
                        if (bar > 0) {
                            String p = val.substring(0, bar).trim();
                            long sz = parseLongSafe(val.substring(bar + 1).trim());
                            if (p.startsWith("/")) {
                                String fname = new File(p).getName();
                                foundImages.add(new RomCatalog.LocalImage(p, fname, sz));
                                foundSizes.put(p, sz);
                                if (newestImgPath.isEmpty()) {
                                    newestImgPath = p;
                                }
                            }
                        }
                    }
                }
            }
            proc.waitFor();
        } catch (Exception e) {
            appendLog("[storage] Ошибка чтения состояния хранилища: " + e.getMessage());
        }

        synchronized (storageLock) {
            cachedLocalImages.clear();
            cachedLocalImages.addAll(foundImages);
            localImageSizes.clear();
            localImageSizes.putAll(foundSizes);
        }

        storageImagesCount = imgCount;
        storageImagesMb = imgMb;
        storageGuestDataMb = guestMb;
        storageApexMb = apexMb;
        storageTempMb = tempMb;
        storageTotalMb = totalMb;
        stagePrepared = prepared;
        preparedImagePath = prepPath;
        rootfsMounted = mounted;

        if (selectedImgPath == null || selectedImgPath.trim().isEmpty()) {
            String autoPick = "";
            if (prepPath.startsWith("/")) {
                autoPick = prepPath;
            } else if (!newestImgPath.isEmpty()) {
                autoPick = newestImgPath;
            }
            if (!autoPick.isEmpty()) {
                setSelectedImageUi(autoPick);
                appendLog("[UI] Подхвачен образ: " + autoPick);
            } else {
                updatePreparedBadgeUi();
            }
        } else {
            setSelectedImageUi(selectedImgPath);
        }

        final int fCount = imgCount;
        final int fTotalMb = totalMb;
        final int fTempMb = tempMb;
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                String tempPart = fTempMb > 0 ? (", temp: " + formatMb(fTempMb)) : "";
                indStageStorage.setText("💾 Хранилище GSI: " + formatMb(fTotalMb)
                    + " · образы: " + fCount + tempPart + "  ▸");
                btnCatDownloaded.setText(fCount > 0 ? ("★ Мои (" + fCount + ")") : "★ Мои");
            }
        });
    }

    private static String formatMb(int mb) {
        if (mb >= 1024) {
            return String.format(Locale.US, "%.1f ГБ", mb / 1024.0);
        }
        return mb + " МБ";
    }

    private static int parseIntSafe(String s) {
        try {
            return Integer.parseInt(s);
        } catch (Exception ignored) {
            return 0;
        }
    }

    private static long parseLongSafe(String s) {
        try {
            return Long.parseLong(s);
        } catch (Exception ignored) {
            return 0L;
        }
    }

    private void updateIndicator(final TextView view, final String label, final String status, final String detail) {
        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                String icon;
                int color;
                if ("OK".equals(status)) {
                    icon = "●";
                    color = Color.parseColor("#34D399");
                } else if ("WARN".equals(status)) {
                    icon = "▲";
                    color = Color.parseColor("#FBBF24");
                } else {
                    icon = "✖";
                    color = Color.parseColor("#F87171");
                }
                view.setText(icon + " " + label + ": " + detail);
                view.setTextColor(color);
            }
        });
    }

    private void launchDetachedSwitch() {
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    appendLog("\n=== Этап 3: Запуск GSI (вне cgroup приложения) ===");
                    if (!extractAssetsToStage()) {
                        appendLog("[ОШИБКА] Не удалось подготовить скрипты (проверьте root-права).");
                        return;
                    }
                    String detachedCmd = ". " + STAGE_SCRIPTS + "/preflight_guard.sh; "
                        + "BB=\"$(find_busybox || true)\"; "
                        + "if [ -z \"$BB\" ]; then "
                        + "echo '[switch] ОШИБКА: busybox не найден (проверьте KernelSU/Magisk/APatch)!' >&2; exit 1; "
                        + "fi; "
                        + "\"$BB\" nohup \"$BB\" setsid /system/bin/sh " + STAGE_SCRIPTS + "/switch_to_gsi.sh "
                        + "</dev/null >>" + LOG_PATH + " 2>&1 &";
                    int rc = runRootCommandRaw(detachedCmd, true);
                    if (rc != 0) {
                        appendLog("[ОШИБКА] Не удалось передать команду переключения (rc=" + rc + ").");
                    } else {
                        appendLog("[UI] Команда переключения передана (rc=" + rc + "). Ожидайте запуска GSI...");
                    }
                } finally {
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private void runStageScript(final String scriptName, final String args, final String title) {
        if (!busy.compareAndSet(false, true)) {
            appendLog("[UI] Дождитесь завершения текущей операции.");
            return;
        }
        setButtonsEnabled(false);
        executor.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    appendLog("\n=== " + title + " ===");
                    if (!extractAssetsToStage()) {
                        appendLog("[ОШИБКА] Не удалось подготовить скрипты (проверьте root-права).");
                        return;
                    }
                    String fullCmd = "sh " + STAGE_SCRIPTS + "/" + scriptName + (args.isEmpty() ? "" : " " + args);
                    int rc = runRootCommandRaw(fullCmd, true);
                    appendLog("=== Завершено (код возврата: " + rc + ") ===");
                } finally {
                    refreshPreflightIndicatorsSync();
                    busy.set(false);
                    setButtonsEnabled(true);
                }
            }
        });
    }

    private int runRootCommandRaw(String cmd, boolean streamOutput) {
        try {
            ProcessBuilder pb = new ProcessBuilder("su", "-c", cmd);
            pb.redirectErrorStream(true);
            Process proc = pb.start();
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(proc.getInputStream()))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (streamOutput) {
                        appendLog(line);
                    }
                }
            }
            return proc.waitFor();
        } catch (Exception e) {
            appendLog("[su] Исключение запуска: " + e.getMessage());
            return -1;
        }
    }

    private void appendLog(final String line) {
        final String ts = new SimpleDateFormat("HH:mm:ss", Locale.US).format(new Date());
        final String formatted = "[" + ts + "] " + line;

        persistLogLine(formatted);

        uiHandler.post(new Runnable() {
            @Override
            public void run() {
                if (logBuffer.length() > 65536) {
                    logBuffer.delete(0, 16384);
                }
                logBuffer.append(formatted).append('\n');
                txtLog.setText(logBuffer.toString());
                logScroll.post(new Runnable() {
                    @Override
                    public void run() {
                        logScroll.fullScroll(View.FOCUS_DOWN);
                    }
                });
            }
        });
    }

    private void persistLogLine(String formattedLine) {
        synchronized (uiLogLock) {
            File uiLog = getUiConsoleLogFile();
            try (FileOutputStream fos = new FileOutputStream(uiLog, true)) {
                fos.write((formattedLine + "\n").getBytes("UTF-8"));
            } catch (Exception ignored) {
            }
            try {
                uiLog.setReadable(true, false);
            } catch (Exception ignored) {
            }
        }
        try (FileOutputStream fos = new FileOutputStream(LOG_PATH, true)) {
            fos.write((formattedLine + "\n").getBytes("UTF-8"));
        } catch (Exception ignored) {
        }
    }

    private static String shellQuote(String s) {
        return "'" + s.replace("'", "'\"'\"'") + "'";
    }
}
