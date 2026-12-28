package com.realme.backtocoloros;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.os.Bundle;
import android.view.View;
import android.widget.Button;
import android.widget.TextView;

import java.io.File;
import java.io.FileOutputStream;

/**
 * Приложение быстрого возврата из гостевого GSI-контейнера обратно в ColorOS 17.
 * Не требует root внутри гостя: записывает маркер в /data/local/tmp/gsi_return/trigger,
 * который отслеживает хостовый key_watchdog, после чего корректно размонтирует контейнер и перезагружает устройство.
 */
public class BackActivity extends Activity {

    private static final String TRIGGER_DIR = "/data/local/tmp/gsi_return";
    private static final String TRIGGER_FILE = TRIGGER_DIR + "/trigger";
    private static final String TRIGGER_MAGIC = "BACK_TO_COLOROS_17\n";

    private Button btnBack;
    private TextView txtStatus;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_back);

        btnBack = findViewById(R.id.btnBackColorOS);
        txtStatus = findViewById(R.id.txtStatus);

        btnBack.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                new AlertDialog.Builder(BackActivity.this)
                    .setTitle("Вернуться в ColorOS 17?")
                    .setMessage("Контейнер GSI будет корректно остановлен и размонтирован, затем телефон перезагрузится в ColorOS 17.")
                    .setPositiveButton("Back to ColorOS 17", new DialogInterface.OnClickListener() {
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

    private void triggerReturn() {
        btnBack.setEnabled(false);
        txtStatus.setText("Отправка сигнала хосту...\nРазмонтирование контейнера и перезагрузка в ColorOS 17...");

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
            txtStatus.setText("Сигнал принят! Выполняется безопасный возврат и перезагрузка в ColorOS 17...");
        } catch (Exception e) {
            btnBack.setEnabled(true);
            txtStatus.setText("Не удалось записать триггер (" + e.getMessage() + ").\nИспользуйте аппаратный возврат: VolUp + VolDown на 3 секунды.");
        }
    }
}
