package com.realme.backtocoloros;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.os.Build;
import android.os.Bundle;
import android.view.View;
import android.widget.Button;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStreamReader;

/**
 * Приложение быстрого возврата из гостевого GSI-контейнера обратно в основную систему хоста.
 * Не требует root внутри гостя: записывает маркер в /data/local/tmp/gsi_return/trigger,
 * который отслеживает хостовый key_watchdog, после чего корректно размонтирует контейнер и перезагружает устройство.
 */
public class BackActivity extends Activity {

    private static final String TRIGGER_DIR = "/data/local/tmp/gsi_return";
    private static final String TRIGGER_FILE = TRIGGER_DIR + "/trigger";
    private static final String HOST_INFO_FILE = TRIGGER_DIR + "/host_info.txt";
    private static final String TRIGGER_MAGIC = "BACK_TO_COLOROS_17\n";

    private Button btnBack;
    private TextView txtStatus;
    private TextView txtHostOsTitle;
    private TextView txtHostDeviceSubtitle;

    private String hostOsName = "Host OS";
    private String hostDeviceLabel = "Android ARM64";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_back);

        btnBack = findViewById(R.id.btnBackColorOS);
        txtStatus = findViewById(R.id.txtStatus);
        txtHostOsTitle = findViewById(R.id.txtHostOsTitle);
        txtHostDeviceSubtitle = findViewById(R.id.txtHostDeviceSubtitle);

        loadHostInfo();
        applyHostBranding();

        btnBack.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                new AlertDialog.Builder(BackActivity.this, android.R.style.Theme_Material_Dialog_Alert)
                    .setTitle("Вернуться в " + hostOsName + "?")
                    .setMessage("Контейнер GSI будет корректно остановлен и размонтирован, затем телефон перезагрузится в " + hostOsName + ".")
                    .setPositiveButton("Back to " + hostOsName, new DialogInterface.OnClickListener() {
                        @Override
                        public void onClick(DialogInterface dialog, int which) {
                            triggerReturn();
                        }
                    })
                    .setNegativeButton("Отмена", null)
                    .show();
            }
        });
    }

    private void loadHostInfo() {
        String fallbackModel = (Build.MODEL != null && !Build.MODEL.trim().isEmpty())
            ? Build.MODEL.trim()
            : "Android ARM64";
        hostOsName = "Host OS";
        hostDeviceLabel = fallbackModel;

        File infoFile = new File(HOST_INFO_FILE);
        if (!infoFile.isFile() || !infoFile.canRead()) {
            return;
        }
        try (BufferedReader br = new BufferedReader(new InputStreamReader(new FileInputStream(infoFile), "UTF-8"))) {
            String line1 = br.readLine();
            String line2 = br.readLine();
            if (line1 != null && !line1.trim().isEmpty()) {
                hostOsName = line1.trim();
            }
            if (line2 != null && !line2.trim().isEmpty()) {
                hostDeviceLabel = line2.trim();
            }
        } catch (Exception ignored) {
        }
    }

    private void applyHostBranding() {
        if (txtHostOsTitle != null) {
            txtHostOsTitle.setText(hostOsName);
        }
        if (txtHostDeviceSubtitle != null) {
            txtHostDeviceSubtitle.setText(hostDeviceLabel);
        }
        if (txtStatus != null) {
            txtStatus.setText("Вы находитесь в изолированном контейнере GSI.\nНажмите кнопку ниже для безопасного возврата в " + hostOsName + ".");
        }
        if (btnBack != null) {
            btnBack.setText("↩  Back to " + hostOsName);
        }
    }

    private void triggerReturn() {
        btnBack.setEnabled(false);
        txtStatus.setText("Отправка сигнала хосту...\nРазмонтирование контейнера и перезагрузка в " + hostOsName + "...");

        try {
            File dir = new File(TRIGGER_DIR);
            if (!dir.exists()) {
                dir.mkdirs();
            }
            File f = new File(TRIGGER_FILE);
            try (FileOutputStream fos = new FileOutputStream(f)) {
                fos.write(TRIGGER_MAGIC.getBytes("UTF-8"));
                fos.flush();
            }
            f.setReadable(true, false);
            txtStatus.setText("Сигнал принят! Выполняется безопасный возврат и перезагрузка в " + hostOsName + "...");
        } catch (Exception e) {
            btnBack.setEnabled(true);
            txtStatus.setText("Не удалось записать триггер (" + e.getMessage() + ").\nИспользуйте аппаратный возврат: VolUp + VolDown на 3 секунды.");
        }
    }
}
