package cc.rekindle.launcher;

import android.app.Activity;
import android.app.Dialog;
import android.app.WallpaperManager;
import android.content.ActivityNotFoundException;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.RadialGradient;
import android.graphics.RectF;
import android.graphics.Shader;
import android.graphics.Typeface;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.SystemClock;
import android.text.TextPaint;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Scroller;
import android.widget.TextView;
import android.widget.Toast;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.FileWriter;
import java.io.IOException;
import java.text.Collator;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

public final class MainActivity extends Activity {
    static final String APPEARANCE_CHANGED = "cc.rekindle.launcher.APPEARANCE_CHANGED";

    private static final String COMPATIBILITY_PACKAGE = "com.netease.dhxy.qihoo";
    private static final String SESSION_PENDING = "pending";
    private static final String SESSION_READY = "ready";
    private static final String SESSION_ACTIVE = "active";
    private static final long COMPATIBILITY_TIMEOUT_MS = 10_000;
    private static final long COMPATIBILITY_POLL_MS = 200;

    private LauncherView launcherView;
    private BroadcastReceiver appearanceReceiver;
    private final Handler compatibilityHandler = new Handler();
    private String waitingCompatibilityPackage;
    private long compatibilityDeadline;
    private final Runnable compatibilityLaunchRunnable = new Runnable() {
        @Override
        public void run() {
            continueCompatibilityLaunch();
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().setFlags(
                WindowManager.LayoutParams.FLAG_FULLSCREEN,
                WindowManager.LayoutParams.FLAG_FULLSCREEN);
        launcherView = new LauncherView(this);
        getWindow().setStatusBarColor(launcherView.backgroundColor);
        getWindow().setNavigationBarColor(launcherView.backgroundColor);
        setContentView(launcherView);
        appearanceReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (APPEARANCE_CHANGED.equals(intent.getAction())) {
                    launcherView.reloadAppearance();
                }
            }
        };
        registerReceiver(appearanceReceiver, new IntentFilter(APPEARANCE_CHANGED));
        hideSystemBars();
    }

    @Override
    protected void onResume() {
        super.onResume();
        hideSystemBars();
        launcherView.reloadAppearance();
        launcherView.reloadWallpaper();
        launcherView.refreshApps();
        launcherView.startClock();
        resumeCompatibilityLaunch();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        launcherView.reloadAppearance();
        launcherView.reloadWallpaper();
        launcherView.refreshApps();
    }

    @Override
    protected void onPause() {
        launcherView.stopClock();
        compatibilityHandler.removeCallbacks(compatibilityLaunchRunnable);
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        compatibilityHandler.removeCallbacks(compatibilityLaunchRunnable);
        waitingCompatibilityPackage = null;
        compatibilityDeadline = 0;
        if (appearanceReceiver != null) {
            unregisterReceiver(appearanceReceiver);
            appearanceReceiver = null;
        }
        super.onDestroy();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            hideSystemBars();
        }
    }

    private void beginCompatibilityLaunch(String packageName) {
        compatibilityHandler.removeCallbacks(compatibilityLaunchRunnable);
        waitingCompatibilityPackage = packageName;
        compatibilityDeadline = SystemClock.uptimeMillis() + COMPATIBILITY_TIMEOUT_MS;
        if (!writeCompatibilitySession(SESSION_PENDING, packageName)) {
            waitingCompatibilityPackage = null;
            launchPackage(packageName);
            return;
        }
        Toast.makeText(this, "正在准备游戏显示…", Toast.LENGTH_SHORT).show();
        continueCompatibilityLaunch();
    }

    private void resumeCompatibilityLaunch() {
        String[] session = readCompatibilitySession();
        compatibilityHandler.removeCallbacks(compatibilityLaunchRunnable);
        if (session == null || SESSION_ACTIVE.equals(session[0])) {
            waitingCompatibilityPackage = null;
            compatibilityDeadline = 0;
            return;
        }
        if (!session[1].equals(waitingCompatibilityPackage) || compatibilityDeadline == 0) {
            waitingCompatibilityPackage = session[1];
            compatibilityDeadline = SystemClock.uptimeMillis() + COMPATIBILITY_TIMEOUT_MS;
        }
        compatibilityHandler.post(compatibilityLaunchRunnable);
    }

    private void continueCompatibilityLaunch() {
        String[] session = readCompatibilitySession();
        if (session == null || SESSION_ACTIVE.equals(session[0])
                || !session[1].equals(waitingCompatibilityPackage)) {
            waitingCompatibilityPackage = null;
            compatibilityDeadline = 0;
            return;
        }
        String packageName = session[1];
        if (SESSION_READY.equals(session[0])
                && writeCompatibilitySession(SESSION_ACTIVE, packageName)) {
            waitingCompatibilityPackage = null;
            compatibilityDeadline = 0;
            compatibilityHandler.removeCallbacks(compatibilityLaunchRunnable);
            launchPackage(packageName);
            return;
        }
        if (SystemClock.uptimeMillis() >= compatibilityDeadline) {
            waitingCompatibilityPackage = null;
            compatibilityDeadline = 0;
            clearCompatibilitySession();
            Toast.makeText(this, "显示准备超时，按当前分辨率启动", Toast.LENGTH_SHORT).show();
            launchPackage(packageName);
            return;
        }
        compatibilityHandler.postDelayed(compatibilityLaunchRunnable, COMPATIBILITY_POLL_MS);
    }

    private void launchPackage(String packageName) {
        Intent intent = getPackageManager().getLaunchIntentForPackage(packageName);
        String label = packageName;
        try {
            label = getPackageManager().getApplicationLabel(
                    getPackageManager().getApplicationInfo(packageName, 0)).toString();
        } catch (PackageManager.NameNotFoundException ignored) {
        }
        if (intent == null) {
            clearCompatibilitySession();
            Toast.makeText(this, "无法打开“" + label + "”", Toast.LENGTH_SHORT).show();
            return;
        }
        try {
            startActivity(intent);
        } catch (ActivityNotFoundException | SecurityException exception) {
            clearCompatibilitySession();
            Toast.makeText(this, "无法打开“" + label + "”", Toast.LENGTH_SHORT).show();
        }
    }

    private File compatibilitySessionFile() {
        return new File(getFilesDir(), "compatibility_session.txt");
    }

    private String[] readCompatibilitySession() {
        File file = compatibilitySessionFile();
        if (file == null || !file.isFile()) {
            return null;
        }
        try (BufferedReader reader = new BufferedReader(new FileReader(file))) {
            String line = reader.readLine();
            if (line == null) {
                return null;
            }
            String[] parts = line.trim().split(" ");
            if (parts.length != 2 || !COMPATIBILITY_PACKAGE.equals(parts[1])
                    || (!SESSION_PENDING.equals(parts[0]) && !SESSION_READY.equals(parts[0])
                    && !SESSION_ACTIVE.equals(parts[0]))) {
                return null;
            }
            return parts;
        } catch (IOException ignored) {
            return null;
        }
    }

    private boolean writeCompatibilitySession(String state, String packageName) {
        File file = compatibilitySessionFile();
        if (file == null) {
            return false;
        }
        File directory = file.getParentFile();
        if (directory == null || (!directory.isDirectory() && !directory.mkdirs())) {
            return false;
        }
        File temporary = new File(file.getPath() + ".tmp");
        try (FileWriter writer = new FileWriter(temporary, false)) {
            writer.write(state + " " + packageName + "\n");
        } catch (IOException exception) {
            temporary.delete();
            return false;
        }
        if (!temporary.renameTo(file)) {
            temporary.delete();
            return false;
        }
        return true;
    }

    private void clearCompatibilitySession() {
        File file = compatibilitySessionFile();
        if (file != null) {
            file.delete();
            new File(file.getPath() + ".tmp").delete();
        }
    }

    private void hideSystemBars() {
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                        | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_FULLSCREEN);
    }

    private static final class AppEntry {
        final String packageName;
        final String label;
        final Intent launchIntent;
        final Bitmap icon;
        final boolean systemApp;
        final RectF bounds = new RectF();

        AppEntry(String packageName, String label, Intent launchIntent, Bitmap icon,
                 boolean systemApp) {
            this.packageName = packageName;
            this.label = label;
            this.launchIntent = launchIntent;
            this.icon = icon;
            this.systemApp = systemApp;
        }
    }

    private static final class LauncherView extends View {
        private static final int BACKGROUND = Color.rgb(7, 20, 35);
        private static final int BACKGROUND_TOP = Color.rgb(11, 29, 48);
        private static final int ACCENT = Color.rgb(255, 153, 69);
        private static final int TEXT = Color.rgb(250, 250, 248);
        private static final int MUTED = Color.rgb(224, 231, 238);
        private static final int DIALOG_BACKGROUND = Color.rgb(17, 26, 38);
        private static final int DIALOG_SECONDARY = Color.rgb(38, 48, 62);
        private static final String PREFS_NAME = "launcher_state";
        private static final String KEY_APP_ORDER = "app_order";
        private static final String KEY_HIDDEN_APPS = "hidden_apps";
        private static final int HEADER_NONE = 0;
        private static final int HEADER_MANAGE_HIDDEN = 1;
        private static final int HEADER_DONE = 2;

        private final MainActivity activity;
        private final TextPaint paint = new TextPaint(Paint.ANTI_ALIAS_FLAG | Paint.SUBPIXEL_TEXT_FLAG);
        private final Handler handler = new Handler();
        private final SimpleDateFormat timeFormat = new SimpleDateFormat("HH:mm", Locale.CHINA);
        private final SimpleDateFormat dateFormat = new SimpleDateFormat("M月d日  EEEE", Locale.CHINA);
        private final Typeface regular = Typeface.create("sans-serif", Typeface.NORMAL);
        private final Typeface medium = Typeface.create("sans-serif-medium", Typeface.NORMAL);
        private final Typeface light = Typeface.create("sans-serif-light", Typeface.NORMAL);
        private final int touchSlop;
        private final Scroller scroller;
        private final SharedPreferences preferences;
        private final List<AppEntry> allApps = new ArrayList<>();
        private final List<AppEntry> apps = new ArrayList<>();
        private final List<AppEntry> hiddenApps = new ArrayList<>();
        private final Set<String> hiddenPackages = new LinkedHashSet<>();
        private final RectF manageHiddenBounds = new RectF();
        private final RectF doneBounds = new RectF();

        int backgroundColor = BACKGROUND;
        private int backgroundTopColor = BACKGROUND_TOP;
        private int accentColor = ACCENT;
        private int textColor = TEXT;
        private int mutedColor = MUTED;
        private String time = "";
        private String date = "";
        private boolean clockRunning;
        private Bitmap wallpaper;
        private long wallpaperVersion = Long.MIN_VALUE;
        private int firstPageCapacity;
        private int otherPageCapacity;
        private int pageCount = 1;
        private int currentPage;
        private int pagerScrollX;
        private int downScrollX;
        private float downX;
        private float downY;
        private boolean dragging;
        private boolean longPressHandled;
        private boolean editMode;
        private boolean dragInProgress;
        private float dragX;
        private float dragY;
        private int pressedHeaderAction = HEADER_NONE;
        private AppEntry pressedApp;
        private AppEntry draggedApp;

        private static final class GridGeometry {
            float left;
            float top;
            float right;
            float bottom;
            float headerY;
            float cellWidth;
            float rowHeight;
            int columns;
            int rows;
        }

        private final Runnable clockTick = new Runnable() {
            @Override
            public void run() {
                refreshTime();
                if (clockRunning) {
                    handler.postDelayed(this, delayUntilNextMinute());
                }
            }
        };

        private final Runnable longPressRunnable = new Runnable() {
            @Override
            public void run() {
                if (dragging || pressedApp == null) {
                    return;
                }
                longPressHandled = true;
                editMode = true;
                dragInProgress = true;
                draggedApp = pressedApp;
                dragX = downX;
                dragY = downY;
                invalidate();
            }
        };

        LauncherView(MainActivity activity) {
            super(activity);
            this.activity = activity;
            touchSlop = ViewConfiguration.get(activity).getScaledTouchSlop();
            scroller = new Scroller(activity);
            preferences = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
            setFocusable(true);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                setDefaultFocusHighlightEnabled(false);
            }
            reloadAppearance();
        }

        void startClock() {
            clockRunning = true;
            refreshTime();
            handler.removeCallbacks(clockTick);
            handler.postDelayed(clockTick, delayUntilNextMinute());
        }

        void stopClock() {
            clockRunning = false;
            handler.removeCallbacks(clockTick);
            handler.removeCallbacks(longPressRunnable);
            if (dragInProgress) {
                persistState();
            }
            pressedApp = null;
            draggedApp = null;
            dragInProgress = false;
            dragging = false;
            pressedHeaderAction = HEADER_NONE;
        }

        private long delayUntilNextMinute() {
            return 60000L - (System.currentTimeMillis() % 60000L) + 50L;
        }

        private void refreshTime() {
            Date now = new Date();
            time = timeFormat.format(now);
            date = dateFormat.format(now);
            invalidate();
        }

        void reloadAppearance() {
            String appearance = null;
            File source = new File(activity.getFilesDir(), "appearance.txt");
            if (source.isFile()) {
                try (BufferedReader reader = new BufferedReader(new FileReader(source))) {
                    appearance = reader.readLine();
                } catch (IOException ignored) {
                    // Keep the dark defaults when the appearance file is unavailable.
                }
            }

            if (appearance != null && "light".equalsIgnoreCase(appearance.trim())) {
                backgroundColor = Color.rgb(239, 237, 231);
                backgroundTopColor = Color.rgb(250, 249, 245);
                accentColor = Color.rgb(178, 85, 28);
                textColor = Color.rgb(31, 38, 45);
                mutedColor = Color.rgb(102, 110, 116);
            } else {
                backgroundColor = BACKGROUND;
                backgroundTopColor = BACKGROUND_TOP;
                accentColor = ACCENT;
                textColor = TEXT;
                mutedColor = MUTED;
            }
            activity.getWindow().setStatusBarColor(backgroundColor);
            activity.getWindow().setNavigationBarColor(backgroundColor);
            invalidate();
        }

        void reloadWallpaper() {
            File source = new File(activity.getFilesDir(), "wallpaper.png");
            long version = source.isFile() ? source.lastModified() ^ source.length() : -1;
            if (version == wallpaperVersion) {
                invalidate();
                return;
            }
            wallpaperVersion = version;
            wallpaper = source.isFile() ? BitmapFactory.decodeFile(source.getAbsolutePath()) : null;
            if (wallpaper != null) {
                try {
                    WallpaperManager.getInstance(activity).setBitmap(wallpaper);
                } catch (IOException | SecurityException ignored) {
                    // Keep the Launcher wallpaper even if the system wallpaper cannot be updated.
                }
            }
            invalidate();
        }

        void refreshApps() {
            PackageManager packageManager = activity.getPackageManager();
            Intent query = new Intent(Intent.ACTION_MAIN);
            query.addCategory(Intent.CATEGORY_LAUNCHER);
            List<ResolveInfo> resolved = packageManager.queryIntentActivities(query, 0);
            Map<String, AppEntry> uniqueApps = new LinkedHashMap<>();

            for (ResolveInfo info : resolved) {
                if (info.activityInfo == null) {
                    continue;
                }
                String packageName = info.activityInfo.packageName;
                if (activity.getPackageName().equals(packageName) || uniqueApps.containsKey(packageName)) {
                    continue;
                }

                CharSequence rawLabel = info.loadLabel(packageManager);
                String label = localizedLabel(packageName, rawLabel);
                Intent launchIntent = new Intent(Intent.ACTION_MAIN);
                launchIntent.setClassName(packageName, info.activityInfo.name);
                launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
                Drawable drawable = info.loadIcon(packageManager);
                if (drawable == null) {
                    drawable = packageManager.getDefaultActivityIcon();
                }
                ApplicationInfo applicationInfo = info.activityInfo.applicationInfo;
                boolean systemApp = applicationInfo != null
                        && (applicationInfo.flags & (ApplicationInfo.FLAG_SYSTEM
                        | ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0;
                uniqueApps.put(packageName, new AppEntry(packageName, label, launchIntent,
                        iconBitmap(drawable), systemApp));
            }

            Set<String> savedHiddenApps = preferences.getStringSet(KEY_HIDDEN_APPS, null);
            hiddenPackages.clear();
            if (savedHiddenApps != null) {
                hiddenPackages.addAll(savedHiddenApps);
            }

            allApps.clear();
            String savedOrder = preferences.getString(KEY_APP_ORDER, "");
            for (String packageName : savedOrder.split("\\n")) {
                AppEntry app = uniqueApps.remove(packageName);
                if (app != null) {
                    allApps.add(app);
                }
            }
            List<AppEntry> newApps = new ArrayList<>(uniqueApps.values());
            final Collator collator = Collator.getInstance(Locale.CHINA);
            Collections.sort(newApps, new Comparator<AppEntry>() {
                @Override
                public int compare(AppEntry first, AppEntry second) {
                    return collator.compare(first.label, second.label);
                }
            });
            allApps.addAll(newApps);
            refreshVisibleApps();
            persistState();

            handler.removeCallbacks(longPressRunnable);
            scroller.abortAnimation();
            currentPage = 0;
            pagerScrollX = 0;
            downScrollX = 0;
            dragging = false;
            dragInProgress = false;
            longPressHandled = false;
            pressedHeaderAction = HEADER_NONE;
            pressedApp = null;
            draggedApp = null;
            invalidate();
        }

        private void refreshVisibleApps() {
            apps.clear();
            hiddenApps.clear();
            for (AppEntry app : allApps) {
                if (hiddenPackages.contains(app.packageName)) {
                    hiddenApps.add(app);
                } else {
                    apps.add(app);
                }
            }
        }

        private void persistState() {
            List<String> orderedPackages = new ArrayList<>();
            for (AppEntry app : allApps) {
                orderedPackages.add(app.packageName);
            }
            preferences.edit()
                    .putString(KEY_APP_ORDER, TextUtils.join("\n", orderedPackages))
                    .putStringSet(KEY_HIDDEN_APPS, new LinkedHashSet<>(hiddenPackages))
                    .apply();
        }

        private static String localizedLabel(String packageName, CharSequence rawLabel) {
            if ("com.android.settings".equals(packageName)) return "设置";
            if ("com.android.browser".equals(packageName)) return "浏览器";
            if ("com.android.chrome".equals(packageName)) return "谷歌浏览器";
            if ("com.android.camera".equals(packageName)
                    || "com.android.camera2".equals(packageName)
                    || "com.google.android.GoogleCamera".equals(packageName)) return "相机";
            if ("com.android.contacts".equals(packageName)) return "联系人";
            if ("com.android.dialer".equals(packageName)) return "电话";
            if ("com.android.messaging".equals(packageName)
                    || "com.android.mms".equals(packageName)) return "信息";
            if ("com.android.calendar".equals(packageName)) return "日历";
            if ("com.android.deskclock".equals(packageName)) return "时钟";
            if ("com.android.calculator2".equals(packageName)) return "计算器";
            if ("com.android.documentsui".equals(packageName)) return "文件";
            if ("com.android.gallery3d".equals(packageName)) return "图库";
            if ("com.android.email".equals(packageName)) return "电子邮件";
            if ("com.android.music".equals(packageName)) return "音乐";
            if ("com.android.soundrecorder".equals(packageName)) return "录音机";
            return rawLabel == null || rawLabel.length() == 0 ? "应用" : rawLabel.toString();
        }

        private static Bitmap iconBitmap(Drawable drawable) {
            Bitmap bitmap = Bitmap.createBitmap(144, 144, Bitmap.Config.ARGB_8888);
            Canvas canvas = new Canvas(bitmap);
            drawable.setBounds(0, 0, 144, 144);
            drawable.draw(canvas);
            return bitmap;
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            float width = getWidth();
            float height = getHeight();
            if (width <= 0f || height <= 0f) {
                return;
            }

            updatePagination(width, height);
            float scale = Math.min(width / 1024f, height / 768f);
            float padding = 52f * scale;
            boolean landscape = width >= height * 1.12f;
            float leftWidth = landscape ? width * 0.42f : width;
            drawBackdrop(canvas, width, height, scale, landscape, leftWidth, padding);

            int firstVisiblePage = clampInt((int) Math.floor(pagerScrollX / width),
                    0, pageCount - 1);
            int lastVisiblePage = Math.min(pageCount - 1, firstVisiblePage + 1);
            for (int page = firstVisiblePage; page <= lastVisiblePage; page++) {
                float translation = page * width - pagerScrollX;
                if (translation >= width || translation <= -width) {
                    continue;
                }
                int saveCount = canvas.save();
                canvas.clipRect(0f, 0f, width, height);
                canvas.translate(translation, 0f);
                if (page == 0) {
                    drawTime(canvas, width, height, scale, landscape, padding);
                }
                drawApps(canvas, page, width, height, scale);
                canvas.restoreToCount(saveCount);
            }
            drawPageIndicator(canvas, width, height, scale, padding);
            drawDraggedApp(canvas, scale);
        }

        private void updatePagination(float width, float height) {
            GridGeometry firstGrid = gridForPage(0, width, height);
            GridGeometry otherGrid = gridForPage(1, width, height);
            firstPageCapacity = Math.max(1, firstGrid.columns * firstGrid.rows);
            otherPageCapacity = Math.max(1, otherGrid.columns * otherGrid.rows);
            int remaining = Math.max(0, apps.size() - firstPageCapacity);
            pageCount = 1 + (remaining + otherPageCapacity - 1) / otherPageCapacity;
            currentPage = clampInt(currentPage, 0, pageCount - 1);
            pagerScrollX = clampInt(pagerScrollX, 0,
                    Math.round((pageCount - 1) * width));
        }

        private GridGeometry gridForPage(int page, float width, float height) {
            float scale = Math.min(width / 1024f, height / 768f);
            float padding = 52f * scale;
            boolean landscape = width >= height * 1.12f;
            float leftWidth = landscape ? width * 0.42f : width;
            GridGeometry grid = new GridGeometry();
            grid.left = page == 0 && landscape ? leftWidth + 18f * scale : padding;
            grid.right = width - padding;
            grid.headerY = page == 0 && !landscape
                    ? height * 0.435f : padding + 27f * scale;
            grid.top = grid.headerY + 39f * scale;
            grid.bottom = height - padding * 0.65f;
            float availableWidth = grid.right - grid.left;
            grid.columns = landscape && page > 0 ? 6 : 3;
            grid.cellWidth = availableWidth / grid.columns;
            if (landscape) {
                grid.rowHeight = (page == 0 ? 140f : 132f) * scale;
                grid.rows = Math.max(1, (int) ((grid.bottom - grid.top) / grid.rowHeight));
            } else {
                float firstPageTop = height * 0.435f + 39f * scale;
                grid.rowHeight = Math.max(1f, (grid.bottom - firstPageTop) / 4f);
                grid.rows = page == 0
                        ? 4 : Math.max(1, (int) ((grid.bottom - grid.top) / grid.rowHeight));
            }
            return grid;
        }

        private int pageStart(int page) {
            return page == 0 ? 0 : firstPageCapacity + (page - 1) * otherPageCapacity;
        }

        private void drawPageIndicator(Canvas canvas, float width, float height,
                                       float scale, float padding) {
            if (pageCount <= 1) {
                return;
            }
            float radius = 3f * scale;
            float spacing = 16f * scale;
            float totalWidth = pageCount * radius * 2f + (pageCount - 1) * spacing;
            float x = (width - totalWidth) / 2f + radius;
            float y = height - padding * 0.28f;
            paint.setShader(null);
            paint.setStyle(Paint.Style.FILL);
            for (int page = 0; page < pageCount; page++) {
                paint.setColor(page == currentPage ? accentColor : mutedColor);
                paint.setAlpha(page == currentPage ? 230 : 110);
                canvas.drawCircle(x, y, radius, paint);
                x += radius * 2f + spacing;
            }
            paint.setAlpha(255);
        }

        private void drawBackdrop(Canvas canvas, float width, float height, float scale,
                                  boolean landscape, float leftWidth, float padding) {
            if (wallpaper != null && !wallpaper.isRecycled()) {
                float wallpaperScale = Math.max(width / wallpaper.getWidth(),
                        height / wallpaper.getHeight());
                float scaledWidth = wallpaper.getWidth() * wallpaperScale;
                float scaledHeight = wallpaper.getHeight() * wallpaperScale;
                float left = (width - scaledWidth) / 2f;
                float top = (height - scaledHeight) / 2f;
                paint.setShader(null);
                paint.setStyle(Paint.Style.FILL);
                paint.setAlpha(255);
                paint.setFilterBitmap(true);
                canvas.drawBitmap(wallpaper, null,
                        new RectF(left, top, left + scaledWidth, top + scaledHeight), paint);
                return;
            }

            paint.setStyle(Paint.Style.FILL);
            paint.setShader(new LinearGradient(0f, 0f, 0f, height,
                    backgroundTopColor, backgroundColor, Shader.TileMode.CLAMP));
            canvas.drawRect(0f, 0f, width, height, paint);
            paint.setShader(null);

            float horizonY = landscape ? height * 0.72f : height * 0.36f;
            float centerX = leftWidth * 0.53f;
            float glowRadius = Math.min(leftWidth * 0.62f, height * 0.43f);
            paint.setShader(new RadialGradient(centerX, horizonY, glowRadius,
                    withAlpha(accentColor, 34), Color.TRANSPARENT, Shader.TileMode.CLAMP));
            canvas.drawRect(0f, 0f, leftWidth, height, paint);
            paint.setShader(null);

            paint.setColor(accentColor);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeWidth(Math.max(1f, scale));
            paint.setAlpha(24);
            canvas.drawCircle(centerX, horizonY, 142f * scale, paint);
            paint.setAlpha(42);
            canvas.drawCircle(centerX, horizonY, 96f * scale, paint);
            paint.setStyle(Paint.Style.FILL);
            paint.setAlpha(220);
            canvas.drawCircle(centerX, horizonY, 35f * scale, paint);
            paint.setAlpha(74);
            canvas.drawRect(padding, horizonY, leftWidth - padding, horizonY + Math.max(1f, scale), paint);
            paint.setAlpha(255);
        }

        private void drawTime(Canvas canvas, float width, float height, float scale,
                              boolean landscape, float padding) {
            float brandY = padding + 30f * scale;
            paint.setTextAlign(Paint.Align.LEFT);
            paint.setTypeface(medium);
            paint.setTextSize(34f * scale);
            paint.setColor(primaryTextColor());
            drawShadowedText(canvas, "拾光", padding, brandY, scale);
            float englishX = padding + paint.measureText("拾光") + 18f * scale;
            paint.setTextSize(15f * scale);
            paint.setColor(withAlpha(primaryTextColor(), 238));
            drawTrackedText(canvas, "REKINDLE", englishX, brandY, 2.8f * scale, scale);

            float clockY = landscape ? height * 0.36f : height * 0.215f;
            paint.setTypeface(light);
            paint.setTextSize(96f * scale);
            paint.setColor(primaryTextColor());
            drawShadowedText(canvas, time, padding, clockY, scale);
            paint.setTypeface(regular);
            paint.setTextSize(17f * scale);
            paint.setColor(secondaryTextColor());
            drawShadowedText(canvas, date, padding + 3f * scale, clockY + 43f * scale, scale);
        }

        private void drawTrackedText(Canvas canvas, String text, float x, float y,
                                     float tracking, float scale) {
            float cursor = x;
            for (int index = 0; index < text.length(); index++) {
                String character = String.valueOf(text.charAt(index));
                drawShadowedText(canvas, character, cursor, y, scale);
                cursor += paint.measureText(character) + tracking;
            }
        }

        private void drawShadowedText(Canvas canvas, String text, float x, float y, float scale) {
            paint.setShadowLayer(Math.max(2f, 4f * scale), 0f,
                    Math.max(1f, 1.5f * scale), Color.argb(190, 0, 0, 0));
            canvas.drawText(text, x, y, paint);
            paint.clearShadowLayer();
        }

        private void drawApps(Canvas canvas, int page, float width, float height, float scale) {
            GridGeometry grid = gridForPage(page, width, height);
            paint.setShader(null);
            paint.setStyle(Paint.Style.FILL);
            paint.setAlpha(255);
            paint.setTypeface(medium);
            paint.setTextAlign(Paint.Align.LEFT);
            paint.setTextSize(18f * scale);
            paint.setColor(primaryTextColor());
            drawShadowedText(canvas, editMode ? "编辑应用 · 拖动排序" : "应用 · " + apps.size(),
                    grid.left, grid.headerY, scale);

            paint.setTypeface(regular);
            paint.setTextAlign(Paint.Align.RIGHT);
            paint.setTextSize(12f * scale);
            paint.setColor(secondaryTextColor());
            doneBounds.setEmpty();
            manageHiddenBounds.setEmpty();
            float doneWidth = 0f;
            if (editMode) {
                String doneLabel = "完成";
                drawShadowedText(canvas, doneLabel, grid.right, grid.headerY, scale);
                doneWidth = paint.measureText(doneLabel) + 28f * scale;
                doneBounds.set(grid.right - doneWidth, grid.headerY - 28f * scale,
                        grid.right + 4f * scale, grid.headerY + 14f * scale);
            }
            String manageLabel = "隐藏管理(" + hiddenApps.size() + ")";
            float manageRight = editMode ? grid.right - doneWidth - 12f * scale : grid.right;
            drawShadowedText(canvas, manageLabel, manageRight, grid.headerY, scale);
            float manageWidth = paint.measureText(manageLabel) + 28f * scale;
            manageHiddenBounds.set(manageRight - manageWidth, grid.headerY - 28f * scale,
                    manageRight + 4f * scale, grid.headerY + 14f * scale);

            if (apps.isEmpty()) {
                paint.setTextAlign(Paint.Align.CENTER);
                paint.setTextSize(15f * scale);
                drawShadowedText(canvas,
                        hiddenApps.isEmpty() ? "暂无可启动应用" : "可在隐藏管理中恢复应用",
                        (grid.left + grid.right) / 2f, (grid.top + grid.bottom) / 2f, scale);
                return;
            }

            int start = pageStart(page);
            int end = Math.min(apps.size(), start + grid.columns * grid.rows);
            int saveCount = canvas.save();
            canvas.clipRect(grid.left, grid.top, grid.right, grid.bottom);
            float iconScale = Math.min(Math.max(width, height) / 1024f,
                    Math.min(width, height) / 768f);
            float iconSize = 72f * iconScale;
            for (int index = start; index < end; index++) {
                AppEntry app = apps.get(index);
                int pageIndex = index - start;
                int row = pageIndex / grid.columns;
                int column = pageIndex % grid.columns;
                float tileLeft = grid.left + column * grid.cellWidth;
                float tileTop = grid.top + row * grid.rowHeight;
                app.bounds.set(tileLeft + 4f * scale, tileTop + 2f * scale,
                        tileLeft + grid.cellWidth - 4f * scale,
                        tileTop + grid.rowHeight - 4f * scale);

                if (app == pressedApp && !dragging && !dragInProgress) {
                    paint.setColor(accentColor);
                    paint.setAlpha(24);
                    canvas.drawRoundRect(app.bounds, 12f * scale, 12f * scale, paint);
                    paint.setAlpha(255);
                }

                float centerX = tileLeft + grid.cellWidth / 2f;
                float iconTop = tileTop + 15f * scale;
                RectF iconBounds = new RectF(centerX - iconSize / 2f, iconTop,
                        centerX + iconSize / 2f, iconTop + iconSize);
                paint.setAlpha(app == draggedApp && dragInProgress ? 70 : 255);
                canvas.drawBitmap(app.icon, null, iconBounds, paint);
                paint.setAlpha(255);

                paint.setTypeface(regular);
                paint.setTextAlign(Paint.Align.CENTER);
                paint.setTextSize(15f * scale);
                paint.setColor(primaryTextColor());
                CharSequence label = TextUtils.ellipsize(app.label, paint,
                        grid.cellWidth - 14f * scale, TextUtils.TruncateAt.END);
                drawShadowedText(canvas, label.toString(), centerX,
                        iconTop + iconSize + 29f * scale, scale);
            }
            canvas.restoreToCount(saveCount);
        }

        private void drawDraggedApp(Canvas canvas, float scale) {
            if (!dragInProgress || draggedApp == null) {
                return;
            }
            float iconSize = 88f * scale;
            paint.setShader(null);
            paint.setStyle(Paint.Style.FILL);
            paint.setAlpha(230);
            canvas.drawBitmap(draggedApp.icon, null,
                    new RectF(dragX - iconSize / 2f, dragY - iconSize / 2f,
                            dragX + iconSize / 2f, dragY + iconSize / 2f), paint);
            paint.setAlpha(255);
            paint.setTypeface(regular);
            paint.setTextAlign(Paint.Align.CENTER);
            paint.setTextSize(15f * scale);
            paint.setColor(primaryTextColor());
            CharSequence label = TextUtils.ellipsize(draggedApp.label, paint,
                    150f * scale, TextUtils.TruncateAt.END);
            drawShadowedText(canvas, label.toString(), dragX,
                    dragY + iconSize / 2f + 24f * scale, scale);
        }

        @Override
        protected void onSizeChanged(int width, int height, int oldWidth, int oldHeight) {
            super.onSizeChanged(width, height, oldWidth, oldHeight);
            scroller.abortAnimation();
            pagerScrollX = currentPage * width;
            downScrollX = pagerScrollX;
        }

        @Override
        public void computeScroll() {
            super.computeScroll();
            if (scroller.computeScrollOffset()) {
                pagerScrollX = scroller.getCurrX();
                postInvalidateOnAnimation();
            } else if (!dragging && getWidth() > 0) {
                int settledScrollX = currentPage * getWidth();
                if (pagerScrollX != settledScrollX) {
                    pagerScrollX = settledScrollX;
                    invalidate();
                }
            }
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN: {
                    if (!scroller.isFinished()) {
                        scroller.abortAnimation();
                        pagerScrollX = currentPage * getWidth();
                    }
                    downX = event.getX();
                    downY = event.getY();
                    downScrollX = pagerScrollX;
                    dragging = false;
                    dragInProgress = false;
                    draggedApp = null;
                    longPressHandled = false;
                    handler.removeCallbacks(longPressRunnable);
                    pressedHeaderAction = headerActionAt(downX, downY);
                    pressedApp = pressedHeaderAction == HEADER_NONE ? appAt(downX, downY) : null;
                    if (pressedApp != null && !editMode) {
                        handler.postDelayed(longPressRunnable,
                                ViewConfiguration.getLongPressTimeout());
                    }
                    invalidate();
                    return true;
                }
                case MotionEvent.ACTION_MOVE: {
                    if (pressedHeaderAction != HEADER_NONE) {
                        return true;
                    }
                    float deltaX = event.getX() - downX;
                    float deltaY = event.getY() - downY;
                    if (!dragInProgress && editMode && pressedApp != null
                            && (Math.abs(deltaX) > touchSlop || Math.abs(deltaY) > touchSlop)) {
                        dragInProgress = true;
                        draggedApp = pressedApp;
                    }
                    if (dragInProgress) {
                        dragX = event.getX();
                        dragY = event.getY();
                        moveDraggedApp(dragX, dragY);
                        invalidate();
                        return true;
                    }
                    if (!dragging && (Math.abs(deltaX) > touchSlop
                            || Math.abs(deltaY) > touchSlop)) {
                        handler.removeCallbacks(longPressRunnable);
                        pressedApp = null;
                        if (Math.abs(deltaX) > touchSlop
                                && Math.abs(deltaX) > Math.abs(deltaY)) {
                            dragging = true;
                        }
                    }
                    if (dragging) {
                        int maxScrollX = (pageCount - 1) * getWidth();
                        pagerScrollX = clampInt(Math.round(downScrollX - deltaX), 0, maxScrollX);
                        invalidate();
                    }
                    return true;
                }
                case MotionEvent.ACTION_UP: {
                    handler.removeCallbacks(longPressRunnable);
                    if (pressedHeaderAction != HEADER_NONE) {
                        int action = pressedHeaderAction;
                        pressedHeaderAction = HEADER_NONE;
                        pressedApp = null;
                        if (action == headerActionAt(event.getX(), event.getY())) {
                            performClick();
                            if (action == HEADER_DONE) {
                                editMode = false;
                            } else if (action == HEADER_MANAGE_HIDDEN) {
                                showHiddenApps();
                            }
                        }
                        invalidate();
                        return true;
                    }
                    boolean reordering = dragInProgress;
                    if (reordering) {
                        persistState();
                    } else if (dragging) {
                        int width = getWidth();
                        int startPage = width > 0 ? downScrollX / width : currentPage;
                        int targetPage = startPage;
                        float deltaX = event.getX() - downX;
                        float threshold = width * 0.2f;
                        if (deltaX <= -threshold) {
                            targetPage++;
                        } else if (deltaX >= threshold) {
                            targetPage--;
                        }
                        animateToPage(targetPage);
                    } else if (!longPressHandled && pressedApp != null
                            && pressedApp == appAt(event.getX(), event.getY())) {
                        performClick();
                        if (editMode) {
                            showAppActions(pressedApp);
                        } else {
                            launch(pressedApp);
                        }
                    }
                    pressedApp = null;
                    draggedApp = null;
                    dragging = false;
                    dragInProgress = false;
                    longPressHandled = false;
                    invalidate();
                    return true;
                }
                case MotionEvent.ACTION_CANCEL: {
                    handler.removeCallbacks(longPressRunnable);
                    if (dragInProgress) {
                        persistState();
                    }
                    if (dragging && getWidth() > 0) {
                        animateToPage(downScrollX / getWidth());
                    }
                    pressedApp = null;
                    draggedApp = null;
                    pressedHeaderAction = HEADER_NONE;
                    dragging = false;
                    dragInProgress = false;
                    longPressHandled = false;
                    invalidate();
                    return true;
                }
                default:
                    return super.onTouchEvent(event);
            }
        }

        private int headerActionAt(float x, float y) {
            if (editMode && doneBounds.contains(x, y)) {
                return HEADER_DONE;
            }
            if (manageHiddenBounds.contains(x, y)) {
                return HEADER_MANAGE_HIDDEN;
            }
            return HEADER_NONE;
        }

        private void moveDraggedApp(float x, float y) {
            AppEntry target = appAt(x, y);
            if (target == null || target == draggedApp) {
                return;
            }
            int fromIndex = allApps.indexOf(draggedApp);
            int targetIndex = allApps.indexOf(target);
            if (fromIndex < 0 || targetIndex < 0 || fromIndex == targetIndex) {
                return;
            }
            allApps.remove(fromIndex);
            allApps.add(targetIndex, draggedApp);
            refreshVisibleApps();
        }

        private void animateToPage(int page) {
            int width = getWidth();
            if (width <= 0) {
                return;
            }
            currentPage = clampInt(page, 0, pageCount - 1);
            int targetScrollX = currentPage * width;
            int distance = targetScrollX - pagerScrollX;
            if (distance == 0) {
                pagerScrollX = targetScrollX;
                invalidate();
                return;
            }
            int duration = Math.min(360, 180 + Math.abs(distance) / 4);
            scroller.startScroll(pagerScrollX, 0, distance, 0, duration);
            postInvalidateOnAnimation();
        }

        private AppEntry appAt(float x, float y) {
            float width = getWidth();
            float height = getHeight();
            if (width <= 0f || height <= 0f
                    || Math.abs(pagerScrollX - currentPage * width) > 1f) {
                return null;
            }
            GridGeometry grid = gridForPage(currentPage, width, height);
            if (x < grid.left || x >= grid.right || y < grid.top || y >= grid.bottom) {
                return null;
            }
            int column = (int) ((x - grid.left) / grid.cellWidth);
            int row = (int) ((y - grid.top) / grid.rowHeight);
            if (column < 0 || column >= grid.columns || row < 0 || row >= grid.rows) {
                return null;
            }
            int start = pageStart(currentPage);
            int index = start + row * grid.columns + column;
            int end = Math.min(apps.size(), start + grid.columns * grid.rows);
            return index >= start && index < end ? apps.get(index) : null;
        }

        private void showAppActions(final AppEntry app) {
            final Dialog dialog = new Dialog(activity);
            LinearLayout content = createDialogContent(dialog, app.label,
                    "选择要执行的操作。隐藏后可随时在“隐藏管理”中恢复。", app.icon);

            Button hideButton = createDialogButton("隐藏应用", true);
            hideButton.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View view) {
                    dialog.dismiss();
                    hideApp(app);
                }
            });
            addDialogButton(content, hideButton, 20);

            if (!app.systemApp) {
                Button uninstallButton = createDialogButton("卸载应用", false);
                uninstallButton.setOnClickListener(new View.OnClickListener() {
                    @Override
                    public void onClick(View view) {
                        dialog.dismiss();
                        uninstall(app);
                    }
                });
                addDialogButton(content, uninstallButton, 10);
            }

            Button cancelButton = createDialogButton("取消", false);
            cancelButton.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View view) {
                    dialog.dismiss();
                }
            });
            addDialogButton(content, cancelButton, 10);
            showDialog(dialog);
        }

        private void showHiddenApps() {
            if (hiddenApps.isEmpty()) {
                final Dialog dialog = new Dialog(activity);
                LinearLayout content = createDialogContent(dialog, "隐藏管理",
                        "暂无隐藏应用。隐藏后的应用会显示在这里，可随时恢复。", null);
                Button closeButton = createDialogButton("关闭", true);
                closeButton.setOnClickListener(new View.OnClickListener() {
                    @Override
                    public void onClick(View view) {
                        dialog.dismiss();
                    }
                });
                addDialogButton(content, closeButton, 22);
                showDialog(dialog);
                return;
            }

            final Dialog dialog = new Dialog(activity);
            final List<AppEntry> appsToRestore = new ArrayList<>(hiddenApps);
            LinearLayout content = createDialogContent(dialog, "恢复隐藏应用",
                    "共 " + appsToRestore.size() + " 个隐藏应用。选择“恢复”即可重新显示在桌面。", null);

            ScrollView scrollView = new ScrollView(activity);
            scrollView.setClipToPadding(false);
            LinearLayout list = new LinearLayout(activity);
            list.setOrientation(LinearLayout.VERTICAL);
            scrollView.addView(list, new ScrollView.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
            for (int index = 0; index < appsToRestore.size(); index++) {
                final AppEntry app = appsToRestore.get(index);
                LinearLayout row = new LinearLayout(activity);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setGravity(Gravity.CENTER_VERTICAL);
                row.setPadding(dpInt(12), 0, dpInt(12), 0);
                row.setBackground(roundedDrawable(DIALOG_SECONDARY, 16,
                        withAlpha(Color.WHITE, 18)));

                ImageView icon = createDialogIcon(app.icon);
                row.addView(icon, new LinearLayout.LayoutParams(dpInt(44), dpInt(44)));

                TextView label = new TextView(activity);
                label.setText(app.label);
                label.setTextColor(TEXT);
                label.setTextSize(16);
                label.setTypeface(regular);
                label.setSingleLine(true);
                label.setEllipsize(TextUtils.TruncateAt.END);
                LinearLayout.LayoutParams labelParams = new LinearLayout.LayoutParams(
                        0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
                labelParams.leftMargin = dpInt(12);
                labelParams.rightMargin = dpInt(12);
                row.addView(label, labelParams);

                Button restoreButton = createDialogButton("恢复", true);
                restoreButton.setTextSize(14);
                restoreButton.setOnClickListener(new View.OnClickListener() {
                    @Override
                    public void onClick(View view) {
                        dialog.dismiss();
                        restoreApp(app);
                    }
                });
                row.addView(restoreButton, new LinearLayout.LayoutParams(dpInt(84), dpInt(44)));

                LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT, dpInt(68));
                rowParams.bottomMargin = dpInt(8);
                list.addView(row, rowParams);
            }

            int contentHeight = dpInt(appsToRestore.size() * 76);
            int availableHeight = activity.getResources().getDisplayMetrics().heightPixels - dpInt(280);
            int listHeight = Math.max(dpInt(76), Math.min(dpInt(288),
                    Math.min(contentHeight, availableHeight)));
            LinearLayout.LayoutParams listParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, listHeight);
            listParams.topMargin = dpInt(16);
            content.addView(scrollView, listParams);

            Button closeButton = createDialogButton("关闭", false);
            closeButton.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View view) {
                    dialog.dismiss();
                }
            });
            addDialogButton(content, closeButton, 12);
            showDialog(dialog);
        }

        private LinearLayout createDialogContent(Dialog dialog, String title,
                                                 String description, Bitmap appIcon) {
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
            dialog.setCancelable(true);
            dialog.setCanceledOnTouchOutside(true);

            LinearLayout content = new LinearLayout(activity);
            content.setOrientation(LinearLayout.VERTICAL);
            content.setPadding(dpInt(24), dpInt(22), dpInt(24), dpInt(24));
            content.setBackground(roundedDrawable(DIALOG_BACKGROUND, 24,
                    withAlpha(Color.WHITE, 32)));

            TextView brand = new TextView(activity);
            brand.setText("REKINDLE · 拾光");
            brand.setTextColor(ACCENT);
            brand.setTextSize(11);
            brand.setTypeface(medium);
            brand.setLetterSpacing(0.12f);
            content.addView(brand);

            if (appIcon != null && !appIcon.isRecycled()) {
                ImageView icon = createDialogIcon(appIcon);
                LinearLayout.LayoutParams iconParams = new LinearLayout.LayoutParams(
                        dpInt(64), dpInt(64));
                iconParams.topMargin = dpInt(18);
                content.addView(icon, iconParams);
            }

            TextView titleView = new TextView(activity);
            titleView.setText(title);
            titleView.setTextColor(TEXT);
            titleView.setTextSize(22);
            titleView.setTypeface(medium);
            LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            titleParams.topMargin = dpInt(appIcon == null ? 16 : 12);
            content.addView(titleView, titleParams);

            TextView descriptionView = new TextView(activity);
            descriptionView.setText(description);
            descriptionView.setTextColor(MUTED);
            descriptionView.setTextSize(14);
            descriptionView.setTypeface(regular);
            descriptionView.setLineSpacing(dp(3), 1f);
            LinearLayout.LayoutParams descriptionParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            descriptionParams.topMargin = dpInt(8);
            content.addView(descriptionView, descriptionParams);

            dialog.setContentView(content);
            Window window = dialog.getWindow();
            if (window != null) {
                window.setBackgroundDrawable(new ColorDrawable(Color.TRANSPARENT));
                window.addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
                window.setDimAmount(0.62f);
            }
            return content;
        }

        private ImageView createDialogIcon(Bitmap iconBitmap) {
            ImageView icon = new ImageView(activity);
            icon.setImageBitmap(iconBitmap);
            icon.setScaleType(ImageView.ScaleType.FIT_CENTER);
            icon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            return icon;
        }

        private Button createDialogButton(String label, boolean primary) {
            Button button = new Button(activity);
            button.setText(label);
            button.setTextSize(16);
            button.setTypeface(medium);
            button.setTextColor(primary ? Color.rgb(39, 25, 14) : TEXT);
            button.setAllCaps(false);
            button.setGravity(Gravity.CENTER);
            button.setMinWidth(0);
            button.setMinimumWidth(0);
            button.setMinHeight(0);
            button.setMinimumHeight(0);
            button.setPadding(dpInt(16), 0, dpInt(16), 0);
            button.setStateListAnimator(null);
            GradientDrawable background = roundedDrawable(primary ? ACCENT : DIALOG_SECONDARY, 14,
                    withAlpha(Color.WHITE, primary ? 30 : 40));
            int rippleColor = withAlpha(primary ? Color.BLACK : Color.WHITE, 34);
            button.setBackground(new RippleDrawable(ColorStateList.valueOf(rippleColor),
                    background, null));
            return button;
        }

        private void addDialogButton(LinearLayout content, Button button, int topMarginDp) {
            LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, dpInt(50));
            params.topMargin = dpInt(topMarginDp);
            content.addView(button, params);
        }

        private GradientDrawable roundedDrawable(int color, float radiusDp, int strokeColor) {
            GradientDrawable drawable = new GradientDrawable();
            drawable.setColor(color);
            drawable.setCornerRadius(dp(radiusDp));
            drawable.setStroke(Math.max(1, dpInt(1)), strokeColor);
            return drawable;
        }

        private void showDialog(Dialog dialog) {
            dialog.show();
            Window window = dialog.getWindow();
            if (window != null) {
                int screenWidth = activity.getResources().getDisplayMetrics().widthPixels;
                int width = Math.min(dpInt(460), screenWidth - dpInt(40));
                window.setLayout(width, ViewGroup.LayoutParams.WRAP_CONTENT);
                window.setGravity(Gravity.CENTER);
            }
        }

        private float dp(float value) {
            return value * activity.getResources().getDisplayMetrics().density;
        }

        private int dpInt(float value) {
            return Math.round(dp(value));
        }

        private void hideApp(AppEntry app) {
            hiddenPackages.add(app.packageName);
            refreshVisibleApps();
            persistState();
            settleAfterContentChange();
            Toast.makeText(activity, "已隐藏“" + app.label + "”", Toast.LENGTH_SHORT).show();
        }

        private void restoreApp(AppEntry app) {
            hiddenPackages.remove(app.packageName);
            refreshVisibleApps();
            persistState();
            settleAfterContentChange();
            Toast.makeText(activity, "已恢复“" + app.label + "”", Toast.LENGTH_SHORT).show();
        }

        private void settleAfterContentChange() {
            scroller.abortAnimation();
            if (getWidth() > 0 && getHeight() > 0) {
                updatePagination(getWidth(), getHeight());
                pagerScrollX = currentPage * getWidth();
                downScrollX = pagerScrollX;
            }
            invalidate();
        }

        private void launch(AppEntry app) {
            if (COMPATIBILITY_PACKAGE.equals(app.packageName)) {
                activity.beginCompatibilityLaunch(app.packageName);
                return;
            }
            try {
                activity.startActivity(app.launchIntent);
            } catch (ActivityNotFoundException | SecurityException exception) {
                Toast.makeText(activity, "无法打开“" + app.label + "”", Toast.LENGTH_SHORT).show();
            }
        }

        private void uninstall(AppEntry app) {
            Intent intent = new Intent(Intent.ACTION_DELETE,
                    Uri.parse("package:" + app.packageName));
            try {
                activity.startActivity(intent);
            } catch (ActivityNotFoundException | SecurityException exception) {
                Toast.makeText(activity, "无法卸载“" + app.label + "”", Toast.LENGTH_SHORT).show();
            }
        }

        @Override
        public boolean performClick() {
            super.performClick();
            return true;
        }

        private int primaryTextColor() {
            return wallpaper == null || wallpaper.isRecycled() ? textColor : TEXT;
        }

        private int secondaryTextColor() {
            return wallpaper == null || wallpaper.isRecycled() ? mutedColor : MUTED;
        }

        private static int withAlpha(int color, int alpha) {
            return Color.argb(alpha, Color.red(color), Color.green(color), Color.blue(color));
        }

        private static int clampInt(int value, int minimum, int maximum) {
            return Math.max(minimum, Math.min(maximum, value));
        }
    }
}
