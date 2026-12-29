package com.realme.gsiswitcher;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.DialogInterface;
import android.graphics.Color;
import android.graphics.Typeface;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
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
 * Встроенный контроллер вкладки каталога оболочек GSI (tab_rom_catalog.xml).
 * Управляет живым поиском, фильтрацией по категориям, отображением статуса локальных
 * и подготовленных образов, акцентными цветами категорий и 1-tap меню действий.
 */
public final class RomCatalogController {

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

    private final Activity activity;
    private final Listener listener;

    private final TextView txtSubtitle;
    private final Button btnSource;
    private final EditText etSearch;
    private final TextView btnClearSearch;
    private final HorizontalScrollView filterScroll;
    private final TextView pillAll;
    private final TextView pillDownloaded;
    private final TextView pillA17;
    private final TextView pillOem;
    private final TextView pillAosp;
    private final ListView lvRoms;
    private final View emptyState;
    private final TextView txtEmptyTitle;
    private final TextView txtEmptyHint;

    private final List<RomItem> allItems = new ArrayList<>();
    private final List<RomItem> visibleItems = new ArrayList<>();
    private final RomAdapter adapter;

    private int activeCategory = RomCatalog.CAT_ALL;
    private String searchQuery = "";
    private boolean interactiveEnabled = true;
    private AlertDialog activeDialog;

    public RomCatalogController(Activity activity, View rootView, Listener listener) {
        this.activity = activity;
        this.listener = listener;

        this.txtSubtitle = rootView.findViewById(R.id.txtCatalogSubtitle);
        this.btnSource = rootView.findViewById(R.id.btnCatalogSource);
        this.etSearch = rootView.findViewById(R.id.etCatalogSearch);
        this.btnClearSearch = rootView.findViewById(R.id.btnCatalogClearSearch);
        this.filterScroll = rootView.findViewById(R.id.filterScroll);
        this.pillAll = rootView.findViewById(R.id.pillCatalogAll);
        this.pillDownloaded = rootView.findViewById(R.id.pillCatalogDownloaded);
        this.pillA17 = rootView.findViewById(R.id.pillCatalogA17);
        this.pillOem = rootView.findViewById(R.id.pillCatalogOem);
        this.pillAosp = rootView.findViewById(R.id.pillCatalogAosp);
        this.lvRoms = rootView.findViewById(R.id.lvCatalogRoms);
        this.emptyState = rootView.findViewById(R.id.emptyCatalogState);
        this.txtEmptyTitle = rootView.findViewById(R.id.txtCatalogEmptyTitle);
        this.txtEmptyHint = rootView.findViewById(R.id.txtCatalogEmptyHint);

        this.adapter = new RomAdapter(activity, visibleItems);
        this.lvRoms.setAdapter(this.adapter);

        View.OnClickListener pillClick = new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                int id = v.getId();
                if (id == R.id.pillCatalogAll) {
                    selectCategory(RomCatalog.CAT_ALL);
                } else if (id == R.id.pillCatalogDownloaded) {
                    selectCategory(RomCatalog.CAT_DOWNLOADED);
                } else if (id == R.id.pillCatalogA17) {
                    selectCategory(RomCatalog.CAT_A17);
                } else if (id == R.id.pillCatalogOem) {
                    selectCategory(RomCatalog.CAT_OEM);
                } else if (id == R.id.pillCatalogAosp) {
                    selectCategory(RomCatalog.CAT_AOSP);
                }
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
                searchQuery = text;
                btnClearSearch.setVisibility(text.isEmpty() ? View.GONE : View.VISIBLE);
                applyFilter();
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

        btnSource.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (!interactiveEnabled) {
                    return;
                }
                showSourceChooserDialog();
            }
        });

        lvRoms.setOnItemClickListener(new AdapterView.OnItemClickListener() {
            @Override
            public void onItemClick(AdapterView<?> parent, View view, int position, long id) {
                if (!interactiveEnabled) {
                    return;
                }
                if (position < 0 || position >= visibleItems.size()) {
                    return;
                }
                RomItem item = visibleItems.get(position);
                if (item.localImage != null) {
                    showLocalItemActionSheet(item);
                } else if (item.preset != null) {
                    showPresetDownloadDialog(item.preset);
                }
            }
        });

        updateData(Collections.<RomCatalog.LocalImage>emptyList(), "", "");
    }

    public void updateData(
            List<RomCatalog.LocalImage> localImages,
            String currentSelectedPath,
            String preparedImagePath) {
        List<RomCatalog.LocalImage> safeLocals =
                localImages != null ? localImages : Collections.<RomCatalog.LocalImage>emptyList();

        allItems.clear();
        allItems.addAll(buildItems(safeLocals, currentSelectedPath, preparedImagePath));

        int localCount = safeLocals.size();
        txtSubtitle.setText(RomCatalog.getPresetCount() + " проверенных · " + localCount + " скачано");
        pillDownloaded.setText("★ Скачанные (" + localCount + ")");
        applyFilter();
    }

    public void selectCategory(int category) {
        activeCategory = normalizeCategory(category);
        applyFilter();
        scrollToActivePill();
    }

    public void setInteractiveEnabled(boolean enabled) {
        interactiveEnabled = enabled;
        btnSource.setEnabled(enabled);
        btnSource.setAlpha(enabled ? 1.0f : 0.45f);
        lvRoms.setAlpha(enabled ? 1.0f : 0.6f);
    }

    public void dismissActiveDialog() {
        if (activeDialog != null) {
            try {
                if (activeDialog.isShowing()) {
                    activeDialog.dismiss();
                }
            } catch (Exception ignored) {
            }
            activeDialog = null;
        }
    }

    private void showTrackedDialog(AlertDialog.Builder builder) {
        if (!canShowDialog()) {
            return;
        }
        dismissActiveDialog();
        final AlertDialog dlg = builder.create();
        dlg.setOnDismissListener(new DialogInterface.OnDismissListener() {
            @Override
            public void onDismiss(DialogInterface dialog) {
                if (activeDialog == dlg) {
                    activeDialog = null;
                }
            }
        });
        activeDialog = dlg;
        dlg.show();
    }

    private boolean canShowDialog() {
        return activity != null && !activity.isFinishing() && !activity.isDestroyed();
    }

    private void applyFilter() {
        updateFilterPill(pillAll, activeCategory == RomCatalog.CAT_ALL);
        updateFilterPill(pillDownloaded, activeCategory == RomCatalog.CAT_DOWNLOADED);
        updateFilterPill(pillA17, activeCategory == RomCatalog.CAT_A17);
        updateFilterPill(pillOem, activeCategory == RomCatalog.CAT_OEM);
        updateFilterPill(pillAosp, activeCategory == RomCatalog.CAT_AOSP);

        String rawQuery = searchQuery != null ? searchQuery.trim().toLowerCase(Locale.ROOT) : "";
        String[] tokens = rawQuery.isEmpty() ? new String[0] : rawQuery.split("\\s+");

        visibleItems.clear();
        for (RomItem item : allItems) {
            if (!matchesCategory(item, activeCategory)) {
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
            if (activeCategory == RomCatalog.CAT_DOWNLOADED && rawQuery.isEmpty()) {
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

    private void scrollToActivePill() {
        if (filterScroll == null) {
            return;
        }
        final TextView target = pillForCategory(activeCategory);
        if (target != null) {
            filterScroll.post(new Runnable() {
                @Override
                public void run() {
                    int targetX = target.getLeft() - (filterScroll.getWidth() / 4);
                    filterScroll.smoothScrollTo(Math.max(0, targetX), 0);
                }
            });
        }
    }

    private TextView pillForCategory(int category) {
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

    private void showSourceChooserDialog() {
        if (!canShowDialog()) {
            return;
        }
        String[] options = new String[] {
            "Скачать по своей ссылке (URL)",
            "Выбрать .img через проводник",
            "Ввести путь к .img вручную"
        };
        AlertDialog.Builder builder =
                new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Добавить свой образ GSI")
            .setItems(options, new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    if (listener == null) {
                        return;
                    }
                    if (which == 0) {
                        listener.onCustomUrlRequested();
                    } else if (which == 1) {
                        listener.onFilePickerRequested();
                    } else if (which == 2) {
                        listener.onManualPathRequested();
                    }
                }
            })
            .setNegativeButton("Отмена", null);
        showTrackedDialog(builder);
    }

    private void showLocalItemActionSheet(final RomItem item) {
        if (!canShowDialog()) {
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
                        if (listener != null) {
                            listener.onSelectLocalImage(item.localImage.path, true);
                        }
                    } else if (code == ACTION_SELECT) {
                        if (listener != null) {
                            listener.onSelectLocalImage(item.localImage.path, false);
                        }
                    } else if (code == ACTION_DELETE) {
                        showDeleteConfirmDialog(item);
                    } else if (code == ACTION_REDOWNLOAD && item.preset != null) {
                        showPresetDownloadDialog(item.preset);
                    }
                }
            })
            .setNegativeButton("Отмена", null);
        showTrackedDialog(builder);
    }

    private void showDeleteConfirmDialog(final RomItem item) {
        if (!canShowDialog()) {
            return;
        }

        String sizeStr = RomCatalog.formatBytes(item.localImage.sizeBytes);
        String msg = "Удалить локальный файл образа?\n\n"
                + item.localImage.fileName + " (" + sizeStr + ")\n"
                + item.localImage.path;

        AlertDialog.Builder builder =
                new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle("Подтверждение удаления")
            .setMessage(msg)
            .setPositiveButton("Удалить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    if (listener != null) {
                        listener.onDeleteLocalImage(item.localImage.path);
                    }
                }
            })
            .setNegativeButton("Отмена", null);
        showTrackedDialog(builder);
    }

    private void showPresetDownloadDialog(final RomCatalog.GsiPreset preset) {
        if (!canShowDialog()) {
            return;
        }

        StringBuilder msg = new StringBuilder();
        msg.append("Версия: ").append(preset.androidVer).append('\n')
           .append("Сборка: ").append(preset.variant).append('\n')
           .append("Размер архива: ").append(preset.sizeHint).append('\n')
           .append("Формат: ").append(preset.ext).append('\n')
           .append("Описание: ").append(preset.description);

        if (preset.recommended) {
            msg.append("\n\n★ Рекомендуется для Android 17 / ColorOS 17 (SDK 37 · совпадение 1-в-1).");
        }
        msg.append("\n\nАрхив будет скачан и автоматически распакован в .img (sparse → raw).");

        AlertDialog.Builder builder =
                new AlertDialog.Builder(activity, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle(preset.title)
            .setMessage(msg.toString())
            .setPositiveButton("Скачать + подготовить", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    if (listener != null) {
                        listener.onDownloadPreset(preset, true);
                    }
                }
            })
            .setNeutralButton("Только скачать", new DialogInterface.OnClickListener() {
                @Override
                public void onClick(DialogInterface dialog, int which) {
                    if (listener != null) {
                        listener.onDownloadPreset(preset, false);
                    }
                }
            })
            .setNegativeButton("Отмена", null);
        showTrackedDialog(builder);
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

        for (RomCatalog.GsiPreset p : presets) {
            RomCatalog.LocalImage loc = presetToLocal.get(p.id);
            boolean prepared = loc != null && samePath(loc.path, preparedImagePath);
            boolean selected = loc != null && samePath(loc.path, currentSelectedPath);
            result.add(new RomItem(p, loc, prepared, selected));
        }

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
