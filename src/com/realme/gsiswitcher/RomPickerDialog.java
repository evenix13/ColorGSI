package com.realme.gsiswitcher;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.Dialog;
import android.content.DialogInterface;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.ColorDrawable;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.widget.AdapterView;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.EditText;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Полноэкранный каталог и менеджер образов GSI в стиле OneOS.
 * Поддерживает фильтрацию по категориям, живой поиск, отображение статуса скачанных
 * и подготовленных образов, а также 1-tap меню действий.
 */
public final class RomPickerDialog {

    private static final int ACTION_PREPARE = 1;
    private static final int ACTION_SELECT = 2;
    private static final int ACTION_DELETE = 3;
    private static final int ACTION_REDOWNLOAD = 4;

    public interface Listener {
        void onDownloadPreset(RomCatalog.GsiPreset preset, boolean autoPrepare);
        void onSelectLocalImage(String path, boolean autoPrepare);
        void onDeleteLocalImage(String path);
        void onCustomUrlRequested();
        void onFilePickerRequested();
        void onManualPathRequested();
    }

    private static final class RomItem {
        final RomCatalog.GsiPreset preset;
        final RomCatalog.LocalImage localImage;
        final boolean isPrepared;
        final boolean isSelected;

        RomItem(
                RomCatalog.GsiPreset preset,
                RomCatalog.LocalImage localImage,
                boolean isPrepared,
                boolean isSelected) {
            this.preset = preset;
            this.localImage = localImage;
            this.isPrepared = isPrepared;
            this.isSelected = isSelected;
        }

        String displayTitle() {
            if (preset != null) {
                return preset.title;
            }
            return localImage != null ? RomCatalog.prettyNameForImage(localImage.fileName) : "";
        }

        int accentColor() {
            if (preset == null) {
                return Color.parseColor("#F59E0B");
            }
            if (preset.category == RomCatalog.CAT_A17) {
                return Color.parseColor("#38BDF8");
            }
            if (preset.category == RomCatalog.CAT_OEM) {
                return Color.parseColor("#A855F7");
            }
            return Color.parseColor("#10B981");
        }

        String buildSearchHaystack() {
            StringBuilder sb = new StringBuilder();
            if (preset != null) {
                sb.append(preset.id).append(' ')
                  .append(preset.title).append(' ')
                  .append(preset.androidVer).append(' ')
                  .append(preset.variant).append(' ')
                  .append(preset.description).append(' ')
                  .append(preset.ext).append(' ');
                if (preset.recommended) {
                    sb.append("рекомендуем a17 sdk37 ");
                }
            }
            if (localImage != null) {
                sb.append(localImage.fileName).append(' ')
                  .append(localImage.path).append(' ')
                  .append("скачан локальный ");
            }
            if (isPrepared) {
                sb.append("подготовлен готов ");
            }
            return sb.toString().toLowerCase(Locale.ROOT);
        }
    }

    private RomPickerDialog() {
    }

    public static Dialog show(
            final Activity activity,
            int initialCategory,
            List<RomCatalog.LocalImage> localImages,
            String currentSelectedPath,
            String preparedImagePath,
            final Listener listener) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return null;
        }

        final List<RomCatalog.LocalImage> safeLocals =
                localImages != null ? localImages : Collections.<RomCatalog.LocalImage>emptyList();

        final List<RomItem> allItems = buildItems(safeLocals, currentSelectedPath, preparedImagePath);

        final Dialog dialog = new Dialog(activity, android.R.style.Theme_Material_NoActionBar);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
        dialog.setContentView(R.layout.dialog_rom_picker);
        dialog.setCancelable(true);

        Window win = dialog.getWindow();
        if (win != null) {
            int darkBg = Color.parseColor("#05070C");
            win.setLayout(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
            win.setBackgroundDrawable(new ColorDrawable(darkBg));
            win.setStatusBarColor(darkBg);
            win.setNavigationBarColor(Color.parseColor("#090D16"));
            win.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN);
            WindowInsetsController insetsController = win.getInsetsController();
            if (insetsController != null) {
                insetsController.setSystemBarsAppearance(
                        0,
                        WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                                | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS);
            }
        }

        TextView txtSubtitle = dialog.findViewById(R.id.txtPickerSubtitle);
        Button btnClose = dialog.findViewById(R.id.btnPickerClose);
        final EditText etSearch = dialog.findViewById(R.id.etPickerSearch);
        final TextView btnClearSearch = dialog.findViewById(R.id.btnPickerClearSearch);

        final HorizontalScrollView filterScroll = dialog.findViewById(R.id.filterScroll);
        final TextView pillAll = dialog.findViewById(R.id.pillFilterAll);
        final TextView pillDownloaded = dialog.findViewById(R.id.pillFilterDownloaded);
        final TextView pillA17 = dialog.findViewById(R.id.pillFilterA17);
        final TextView pillOem = dialog.findViewById(R.id.pillFilterOem);
        final TextView pillAosp = dialog.findViewById(R.id.pillFilterAosp);

        ListView lvRoms = dialog.findViewById(R.id.lvPickerRoms);
        final View emptyState = dialog.findViewById(R.id.emptyPickerState);
        final TextView txtEmptyTitle = dialog.findViewById(R.id.txtPickerEmptyTitle);
        final TextView txtEmptyHint = dialog.findViewById(R.id.txtPickerEmptyHint);

        Button btnUrl = dialog.findViewById(R.id.btnPickerUrl);
        Button btnFile = dialog.findViewById(R.id.btnPickerFile);
        Button btnPath = dialog.findViewById(R.id.btnPickerPath);

        int localCount = safeLocals.size();
        txtSubtitle.setText(RomCatalog.getPresetCount() + " проверенных · " + localCount + " скачано");
        pillDownloaded.setText("★ Скачанные (" + localCount + ")");

        final int[] activeCategory = new int[] { normalizeCategory(initialCategory) };
        final String[] searchQuery = new String[] { "" };
        final List<RomItem> visibleItems = new ArrayList<>();
        final RomAdapter adapter = new RomAdapter(activity, visibleItems);
        lvRoms.setAdapter(adapter);

        final Runnable applyFilter = new Runnable() {
            @Override
            public void run() {
                updateFilterPill(pillAll, activeCategory[0] == RomCatalog.CAT_ALL);
                updateFilterPill(pillDownloaded, activeCategory[0] == RomCatalog.CAT_DOWNLOADED);
                updateFilterPill(pillA17, activeCategory[0] == RomCatalog.CAT_A17);
                updateFilterPill(pillOem, activeCategory[0] == RomCatalog.CAT_OEM);
                updateFilterPill(pillAosp, activeCategory[0] == RomCatalog.CAT_AOSP);

                String rawQuery = searchQuery[0] != null ? searchQuery[0].trim().toLowerCase(Locale.ROOT) : "";
                String[] tokens = rawQuery.isEmpty() ? new String[0] : rawQuery.split("\\s+");

                visibleItems.clear();
                for (RomItem item : allItems) {
                    if (!matchesCategory(item, activeCategory[0])) {
                        continue;
                    }
                    if (tokens.length > 0 && !matchesTokens(item, tokens)) {
                        continue;
                    }
                    visibleItems.add(item);
                }
                adapter.notifyDataSetChanged();

                if (visibleItems.isEmpty()) {
                    emptyState.setVisibility(View.VISIBLE);
                    if (activeCategory[0] == RomCatalog.CAT_DOWNLOADED && rawQuery.isEmpty()) {
                        txtEmptyTitle.setText("Нет скачанных образов");
                        txtEmptyHint.setText("Откройте «Android 17» или «Все», чтобы скачать проверенный образ GSI.");
                    } else {
                        txtEmptyTitle.setText("Образы не найдены");
                        txtEmptyHint.setText("Попробуйте изменить фильтр или очистить строку поиска.");
                    }
                } else {
                    emptyState.setVisibility(View.GONE);
                }
            }
        };

        View.OnClickListener pillClick = new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                int id = v.getId();
                if (id == R.id.pillFilterAll) {
                    activeCategory[0] = RomCatalog.CAT_ALL;
                } else if (id == R.id.pillFilterDownloaded) {
                    activeCategory[0] = RomCatalog.CAT_DOWNLOADED;
                } else if (id == R.id.pillFilterA17) {
                    activeCategory[0] = RomCatalog.CAT_A17;
                } else if (id == R.id.pillFilterOem) {
                    activeCategory[0] = RomCatalog.CAT_OEM;
                } else if (id == R.id.pillFilterAosp) {
                    activeCategory[0] = RomCatalog.CAT_AOSP;
                }
                applyFilter.run();
            }
        };

        pillAll.setOnClickListener(pillClick);
        pillDownloaded.setOnClickListener(pillClick);
        pillA17.setOnClickListener(pillClick);
        pillOem.setOnClickListener(pillClick);
        pillAosp.setOnClickListener(pillClick);

        etSearch.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {
            }

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                String text = s != null ? s.toString() : "";
                searchQuery[0] = text;
                btnClearSearch.setVisibility(text.isEmpty() ? View.GONE : View.VISIBLE);
                applyFilter.run();
            }

            @Override
            public void afterTextChanged(Editable s) {
            }
        });

        btnClearSearch.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                etSearch.setText("");
            }
        });

        btnClose.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                dialog.dismiss();
            }
        });

        btnUrl.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                dialog.dismiss();
                if (listener != null) {
                    listener.onCustomUrlRequested();
                }
            }
        });

        btnFile.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                dialog.dismiss();
                if (listener != null) {
                    listener.onFilePickerRequested();
                }
            }
        });

        btnPath.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                dialog.dismiss();
                if (listener != null) {
                    listener.onManualPathRequested();
                }
            }
        });

        lvRoms.setOnItemClickListener(new AdapterView.OnItemClickListener() {
            @Override
            public void onItemClick(AdapterView<?> parent, View view, int position, long id) {
                if (position < 0 || position >= visibleItems.size()) {
                    return;
                }
                RomItem item = visibleItems.get(position);
                if (item.localImage != null) {
                    showLocalItemActionSheet(activity, dialog, item, listener);
                } else if (item.preset != null) {
                    showPresetDownloadDialog(activity, dialog, item.preset, listener);
                }
            }
        });

        applyFilter.run();
        dialog.show();

        // Прокрутка ленты фильтров к изначально выбранной категории (для узких экранов)
        if (filterScroll != null) {
            final TextView initialPill = pillForCategory(
                    activeCategory[0], pillAll, pillDownloaded, pillA17, pillOem, pillAosp);
            if (initialPill != null) {
                filterScroll.post(new Runnable() {
                    @Override
                    public void run() {
                        int targetX = initialPill.getLeft() - (filterScroll.getWidth() / 4);
                        filterScroll.smoothScrollTo(Math.max(0, targetX), 0);
                    }
                });
            }
        }

        return dialog;
    }

    private static TextView pillForCategory(
            int category,
            TextView pillAll,
            TextView pillDownloaded,
            TextView pillA17,
            TextView pillOem,
            TextView pillAosp) {
        if (category == RomCatalog.CAT_DOWNLOADED) {
            return pillDownloaded;
        }
        if (category == RomCatalog.CAT_A17) {
            return pillA17;
        }
        if (category == RomCatalog.CAT_OEM) {
            return pillOem;
        }
        if (category == RomCatalog.CAT_AOSP) {
            return pillAosp;
        }
        return pillAll;
    }

    private static int normalizeCategory(int category) {
        if (category == RomCatalog.CAT_ALL
                || category == RomCatalog.CAT_A17
                || category == RomCatalog.CAT_OEM
                || category == RomCatalog.CAT_AOSP
                || category == RomCatalog.CAT_DOWNLOADED) {
            return category;
        }
        return RomCatalog.CAT_ALL;
    }

    private static List<RomItem> buildItems(
            List<RomCatalog.LocalImage> localImages,
            String currentSelectedPath,
            String preparedImagePath) {
        RomCatalog.GsiPreset[] presets = RomCatalog.getAllPresets();
        Map<String, RomCatalog.LocalImage> presetToLocal = new HashMap<>();
        Set<String> claimedPaths = new HashSet<>();

        // Сначала привязываем точные совпадения <id>.img
        for (RomCatalog.LocalImage img : localImages) {
            if (img == null || img.fileName == null) {
                continue;
            }
            String lowName = img.fileName.trim().toLowerCase(Locale.US);
            for (RomCatalog.GsiPreset p : presets) {
                String exact = p.id.toLowerCase(Locale.US) + ".img";
                if (lowName.equals(exact) && !presetToLocal.containsKey(p.id)) {
                    presetToLocal.put(p.id, img);
                    if (img.path != null) {
                        claimedPaths.add(img.path);
                    }
                    break;
                }
            }
        }

        // Затем привязываем оставшиеся совпадения по префиксу каталога
        for (RomCatalog.LocalImage img : localImages) {
            if (img == null || img.fileName == null) {
                continue;
            }
            if (img.path != null && claimedPaths.contains(img.path)) {
                continue;
            }
            RomCatalog.GsiPreset matched = RomCatalog.findPresetForFileName(img.fileName);
            if (matched != null && !presetToLocal.containsKey(matched.id)) {
                presetToLocal.put(matched.id, img);
                if (img.path != null) {
                    claimedPaths.add(img.path);
                }
            }
        }

        List<RomItem> result = new ArrayList<>(presets.length + localImages.size());

        // 1. Все 18 проверенных пресетов из каталога
        for (RomCatalog.GsiPreset p : presets) {
            RomCatalog.LocalImage loc = presetToLocal.get(p.id);
            boolean prepared = loc != null && samePath(loc.path, preparedImagePath);
            boolean selected = loc != null && samePath(loc.path, currentSelectedPath);
            result.add(new RomItem(p, loc, prepared, selected));
        }

        // 2. Пользовательские локальные .img файлы, не входящие в каталог
        for (RomCatalog.LocalImage img : localImages) {
            if (img == null) {
                continue;
            }
            if (img.path != null && claimedPaths.contains(img.path)) {
                continue;
            }
            boolean prepared = samePath(img.path, preparedImagePath);
            boolean selected = samePath(img.path, currentSelectedPath);
            result.add(new RomItem(null, img, prepared, selected));
        }

        return result;
    }

    private static boolean samePath(String a, String b) {
        if (a == null || b == null) {
            return false;
        }
        String ta = a.trim();
        String tb = b.trim();
        return !ta.isEmpty() && ta.equals(tb);
    }

    private static boolean matchesCategory(RomItem item, int category) {
        if (category == RomCatalog.CAT_ALL) {
            return true;
        }
        if (category == RomCatalog.CAT_DOWNLOADED) {
            return item.localImage != null;
        }
        return item.preset != null && item.preset.category == category;
    }

    private static boolean matchesTokens(RomItem item, String[] tokens) {
        String haystack = item.buildSearchHaystack();
        for (String token : tokens) {
            if (!token.isEmpty() && !haystack.contains(token)) {
                return false;
            }
        }
        return true;
    }

    private static void updateFilterPill(TextView pill, boolean active) {
        pill.setBackgroundResource(active ? R.drawable.pill_filter_active : R.drawable.pill_filter_idle);
        pill.setTextColor(active ? Color.WHITE : Color.parseColor("#CBD5E1"));
    }

    private static void showLocalItemActionSheet(
            final Activity activity,
            final Dialog pickerDialog,
            final RomItem item,
            final Listener listener) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return;
        }

        final List<String> actions = new ArrayList<>();
        final List<Integer> actionCodes = new ArrayList<>();

        actions.add("Выбрать и подготовить (Этап 2)");
        actionCodes.add(ACTION_PREPARE);

        actions.add("Только выбрать");
        actionCodes.add(ACTION_SELECT);

        if (!item.isPrepared) {
            actions.add("Удалить локальный .img");
            actionCodes.add(ACTION_DELETE);
        }

        if (item.preset != null) {
            actions.add("Скачать заново");
            actionCodes.add(ACTION_REDOWNLOAD);
        }

        String title = item.displayTitle();
        String[] labels = actions.toArray(new String[0]);

        AlertDialog.Builder builder =
                new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert);

        if (item.isPrepared) {
            builder.setCustomTitle(buildPreparedActionHeader(activity, title));
        } else {
            builder.setTitle(title);
        }

        builder.setItems(labels, new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    if (which < 0 || which >= actionCodes.size()) {
                        return;
                    }
                    int code = actionCodes.get(which);
                    if (code == ACTION_PREPARE) {
                        pickerDialog.dismiss();
                        if (listener != null) {
                            listener.onSelectLocalImage(item.localImage.path, true);
                        }
                    } else if (code == ACTION_SELECT) {
                        pickerDialog.dismiss();
                        if (listener != null) {
                            listener.onSelectLocalImage(item.localImage.path, false);
                        }
                    } else if (code == ACTION_DELETE) {
                        showDeleteConfirmDialog(activity, pickerDialog, item, listener);
                    } else if (code == ACTION_REDOWNLOAD && item.preset != null) {
                        showPresetDownloadDialog(activity, pickerDialog, item.preset, listener);
                    }
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private static View buildPreparedActionHeader(Activity activity, String title) {
        float density = activity.getResources().getDisplayMetrics().density;
        int padH = Math.round(24 * density);
        int padTop = Math.round(18 * density);
        int padBottom = Math.round(8 * density);

        LinearLayout header = new LinearLayout(activity);
        header.setOrientation(LinearLayout.VERTICAL);
        header.setPadding(padH, padTop, padH, padBottom);

        TextView tvTitle = new TextView(activity);
        tvTitle.setText(title);
        tvTitle.setTextColor(Color.parseColor("#F8FAFC"));
        tvTitle.setTextSize(18f);
        tvTitle.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(tvTitle);

        TextView tvNote = new TextView(activity);
        tvNote.setText("⚡ Образ активно подготовлен/смонтирован. Чтобы удалить файл, сначала выполните безопасный выход или сброс контейнера.");
        tvNote.setTextColor(Color.parseColor("#FBBF24"));
        tvNote.setTextSize(12f);
        tvNote.setPadding(0, Math.round(6 * density), 0, 0);
        header.addView(tvNote);

        return header;
    }

    private static void showDeleteConfirmDialog(
            Activity activity,
            final Dialog pickerDialog,
            final RomItem item,
            final Listener listener) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return;
        }

        String sizeStr = RomCatalog.formatBytes(item.localImage.sizeBytes);
        String msg = "Удалить локальный файл образа?\n\n"
                + item.localImage.fileName + " (" + sizeStr + ")\n"
                + item.localImage.path;

        new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Подтверждение удаления")
            .setMessage(msg)
            .setPositiveButton("Удалить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    pickerDialog.dismiss();
                    if (listener != null) {
                        listener.onDeleteLocalImage(item.localImage.path);
                    }
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private static void showPresetDownloadDialog(
            Activity activity,
            final Dialog pickerDialog,
            final RomCatalog.GsiPreset preset,
            final Listener listener) {
        if (activity == null || activity.isFinishing() || activity.isDestroyed()) {
            return;
        }

        StringBuilder msg = new StringBuilder();
        msg.append("Версия: ").append(preset.androidVer).append('\n')
           .append("Сборка: ").append(preset.variant).append('\n')
           .append("Размер архива: ").append(preset.sizeHint).append('\n')
           .append("Формат: ").append(preset.ext).append('\n')
           .append("Описание: ").append(preset.description);

        if (preset.recommended) {
            msg.append("\n\n★ Рекомендуется для ColorOS 17 (SDK 37 · совпадение 1-в-1).");
        }
        msg.append("\n\nАрхив будет скачан и автоматически распакован в .img (sparse → raw).");

        new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle(preset.title)
            .setMessage(msg.toString())
            .setPositiveButton("Скачать + подготовить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    pickerDialog.dismiss();
                    if (listener != null) {
                        listener.onDownloadPreset(preset, true);
                    }
                }
            })
            .setNeutralButton("Только скачать", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    pickerDialog.dismiss();
                    if (listener != null) {
                        listener.onDownloadPreset(preset, false);
                    }
                }
            })
            .setNegativeButton("Отмена", null)
            .show();
    }

    private static final class RomAdapter extends BaseAdapter {
        private final LayoutInflater inflater;
        private final List<RomItem> items;

        RomAdapter(Activity activity, List<RomItem> items) {
            this.inflater = LayoutInflater.from(activity);
            this.items = items;
        }

        @Override
        public int getCount() {
            return items.size();
        }

        @Override
        public Object getItem(int position) {
            return items.get(position);
        }

        @Override
        public long getItemId(int position) {
            return position;
        }

        @Override
        public View getView(int position, View convertView, ViewGroup parent) {
            ViewHolder vh;
            if (convertView == null) {
                convertView = inflater.inflate(R.layout.item_rom_card, parent, false);
                vh = new ViewHolder(convertView);
                convertView.setTag(vh);
            } else {
                vh = (ViewHolder) convertView.getTag();
            }

            RomItem item = items.get(position);
            vh.root.setBackgroundResource(
                    item.isSelected ? R.drawable.item_card_selected_bg : R.drawable.item_card_bg);
            if (vh.viewAccent != null) {
                vh.viewAccent.setBackgroundColor(item.accentColor());
            }

            vh.txtTitle.setText(item.displayTitle());

            if (item.preset != null) {
                vh.txtDesc.setText(item.preset.description);
            } else if (item.localImage != null) {
                vh.txtDesc.setText("Локальный файл: " + item.localImage.fileName);
            } else {
                vh.txtDesc.setText("");
            }

            // Правый статус-бейдж
            if (item.isPrepared) {
                vh.txtStatus.setText("⚡ Готов");
                vh.txtStatus.setBackgroundResource(R.drawable.badge_downloaded);
                vh.txtStatus.setTextColor(Color.parseColor("#6EE7B7"));
            } else if (item.localImage != null) {
                vh.txtStatus.setText("✔ " + RomCatalog.formatBytes(item.localImage.sizeBytes));
                vh.txtStatus.setBackgroundResource(R.drawable.badge_downloaded);
                vh.txtStatus.setTextColor(Color.parseColor("#34D399"));
            } else if (item.preset != null) {
                vh.txtStatus.setText(item.preset.sizeHint);
                vh.txtStatus.setBackgroundResource(R.drawable.pill_bg);
                vh.txtStatus.setTextColor(Color.parseColor("#94A3B8"));
            } else {
                vh.txtStatus.setText("");
            }

            // Бейджи Android / Вариант / Формат
            if (item.preset != null) {
                if (item.preset.recommended) {
                    vh.badgeAndroid.setText("★ A17 · SDK 37");
                    vh.badgeAndroid.setBackgroundResource(R.drawable.badge_recommended);
                    vh.badgeAndroid.setTextColor(Color.parseColor("#38BDF8"));
                } else {
                    vh.badgeAndroid.setText(item.preset.androidVer);
                    vh.badgeAndroid.setBackgroundResource(R.drawable.badge_variant);
                    vh.badgeAndroid.setTextColor(Color.parseColor("#CBD5E1"));
                }
                vh.badgeVariant.setVisibility(View.VISIBLE);
                vh.badgeVariant.setText(item.preset.variant);
                vh.badgeExt.setVisibility(View.VISIBLE);
                vh.badgeExt.setText(item.preset.ext);
            } else {
                vh.badgeAndroid.setText("Локальный .img");
                vh.badgeAndroid.setBackgroundResource(R.drawable.badge_variant);
                vh.badgeAndroid.setTextColor(Color.parseColor("#CBD5E1"));
                vh.badgeVariant.setVisibility(View.VISIBLE);
                vh.badgeVariant.setText("Свой образ");
                vh.badgeExt.setVisibility(View.VISIBLE);
                vh.badgeExt.setText(".img");
            }

            vh.txtSelectedHint.setVisibility(item.isSelected ? View.VISIBLE : View.GONE);
            return convertView;
        }
    }

    private static final class ViewHolder {
        final View root;
        final View viewAccent;
        final TextView txtTitle;
        final TextView txtStatus;
        final TextView txtDesc;
        final TextView badgeAndroid;
        final TextView badgeVariant;
        final TextView badgeExt;
        final TextView txtSelectedHint;

        ViewHolder(View v) {
            this.root = v.findViewById(R.id.romCardRoot);
            this.viewAccent = v.findViewById(R.id.viewRomAccent);
            this.txtTitle = v.findViewById(R.id.txtRomTitle);
            this.txtStatus = v.findViewById(R.id.txtRomStatus);
            this.txtDesc = v.findViewById(R.id.txtRomDesc);
            this.badgeAndroid = v.findViewById(R.id.badgeRomAndroid);
            this.badgeVariant = v.findViewById(R.id.badgeRomVariant);
            this.badgeExt = v.findViewById(R.id.badgeRomExt);
            this.txtSelectedHint = v.findViewById(R.id.txtRomSelectedHint);
        }
    }
}
