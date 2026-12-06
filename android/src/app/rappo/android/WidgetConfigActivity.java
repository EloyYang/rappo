package app.rappo.android;

// 위젯 설정: 배경 투명도(0~100%, 기본 0 = 투명)와 배경 색(어둡게/밝게). 위젯마다 따로.
// 위젯을 놓을 때 바로 놓이고(기본값), 위젯을 길게 눌러 '설정' 으로 언제든 바꾼다.
import android.app.Activity;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProviderInfo;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.SeekBar;
import android.widget.TextView;

import org.json.JSONObject;

public class WidgetConfigActivity extends Activity {
    int id = AppWidgetManager.INVALID_APPWIDGET_ID;
    String kind = "home";
    int alpha, alpha0;
    String tone, tone0;
    boolean saved;
    FrameLayout preview;
    TextView alphaLabel;
    Button dark, light;

    int dp(float v) { return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics())); }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        setResult(RESULT_CANCELED);
        Bundle ex = getIntent().getExtras();
        if (ex != null) id = ex.getInt(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID);
        if (id == AppWidgetManager.INVALID_APPWIDGET_ID) { finish(); return; }
        AppWidgetProviderInfo info = AppWidgetManager.getInstance(this).getAppWidgetInfo(id);
        if (info != null) {
            String cls = info.provider.getClassName();
            kind = cls.endsWith("$Quick") ? "quick" : cls.endsWith("$Today") ? "today" : cls.endsWith("$Mac") ? "mac" : cls.endsWith("$Para") ? "para" : "home";
        }
        alpha = Widgets.Render.alpha(this, id);
        tone = Widgets.Render.tone(this, id);
        alpha0 = alpha;
        tone0 = tone;

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(22), dp(22), dp(22), dp(22));
        box.setBackgroundColor(MainActivity.BG);
        box.setOnApplyWindowInsetsListener((v, ins) -> {
            android.graphics.Insets s = ins.getInsets(WindowInsets.Type.systemBars());
            v.setPadding(dp(22) + s.left, dp(22) + s.top, dp(22) + s.right, dp(22) + s.bottom);
            return WindowInsets.CONSUMED;
        });
        box.addView(text("위젯 모양", 20, MainActivity.FG));

        preview = new FrameLayout(this);
        GradientDrawable wall = new GradientDrawable(GradientDrawable.Orientation.TL_BR, new int[]{Color.rgb(74, 107, 138), Color.rgb(120, 98, 150)});
        wall.setCornerRadius(dp(18));
        preview.setBackground(wall);
        preview.setPadding(dp(14), dp(14), dp(14), dp(14));
        LinearLayout.LayoutParams pl = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        pl.topMargin = dp(14);
        box.addView(preview, pl);

        TextView l1 = text("배경 투명도", 14, MainActivity.MUTED);
        l1.setPadding(0, dp(20), 0, dp(4));
        box.addView(l1);
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        SeekBar sb = new SeekBar(this);
        sb.setMax(20);                                  // 5% 단위
        sb.setProgress(alpha / 5);
        row.addView(sb, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        alphaLabel = text("", 15, MainActivity.FG);
        alphaLabel.setMinWidth(dp(64));
        alphaLabel.setGravity(Gravity.END);
        row.addView(alphaLabel);
        box.addView(row);
        sb.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            public void onProgressChanged(SeekBar s, int p, boolean u) { alpha = p * 5; paint(); }
            public void onStartTrackingTouch(SeekBar s) { }
            public void onStopTrackingTouch(SeekBar s) { }
        });

        TextView l2 = text("배경 색", 14, MainActivity.MUTED);
        l2.setPadding(0, dp(16), 0, dp(6));
        box.addView(l2);
        LinearLayout tones = new LinearLayout(this);
        dark = button("어둡게");
        light = button("밝게");
        dark.setOnClickListener(v -> { tone = "dark"; paint(); });
        light.setOnClickListener(v -> { tone = "light"; paint(); });
        tones.addView(dark, new LinearLayout.LayoutParams(0, dp(44), 1));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, dp(44), 1);
        lp.leftMargin = dp(8);
        tones.addView(light, lp);
        box.addView(tones);

        TextView note = text("투명에 가까우면 바탕화면 밝기에 맞춰 글자색을 고르고, 글자에 옅은 그림자를 넣어요.", 13, MainActivity.MUTED);
        note.setPadding(0, dp(14), 0, 0);
        box.addView(note);

        View spacer = new View(this);
        box.addView(spacer, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1));
        Button done = button("완료");
        done.setBackground(round(MainActivity.ACCENT, MainActivity.ACCENT));
        done.setTextColor(Color.WHITE);
        done.setOnClickListener(v -> save());
        box.addView(done, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48)));

        setContentView(box);
        paint();
    }

    void paint() {
        alphaLabel.setText(alpha == 0 ? "투명" : alpha == 100 ? "불투명" : alpha + "%");
        boolean d = tone.equals("dark");
        dark.setBackground(round(d ? MainActivity.ACCENT : MainActivity.FIELD, d ? MainActivity.ACCENT : MainActivity.LINE));
        light.setBackground(round(!d ? MainActivity.ACCENT : MainActivity.FIELD, !d ? MainActivity.ACCENT : MainActivity.LINE));
        dark.setTextColor(d ? Color.WHITE : MainActivity.FG);
        light.setTextColor(!d ? Color.WHITE : MainActivity.FG);
        // 실제 위젯과 같은 그림으로 미리보기 (저장하기 전 값으로)
        Widgets.wp(this).edit().putInt("a" + id, alpha).putString("t" + id, tone).apply();
        JSONObject data;
        try { data = new JSONObject(Widgets.wp(this).getString("cache_" + kind, "{}")); } catch (Exception e) { data = new JSONObject(); }
        try {
            View v = Widgets.Render.build(this, kind, id, data, null).apply(this, preview);
            preview.removeAllViews();
            int h = kind.equals("home") ? 250 : kind.equals("quick") ? 112 : kind.equals("para") ? 210 : kind.equals("mac") ? 170 : 150;
            int w = kind.equals("today") ? 170 : ViewGroup.LayoutParams.MATCH_PARENT;
            preview.addView(v, new FrameLayout.LayoutParams(w == ViewGroup.LayoutParams.MATCH_PARENT ? w : dp(w), dp(h)));
        } catch (Exception ignored) { }
    }

    void save() {
        saved = true;
        Widgets.wp(this).edit().putInt("a" + id, alpha).putString("t" + id, tone).apply();
        Class<?> k = kind.equals("quick") ? Widgets.Quick.class : kind.equals("today") ? Widgets.Today.class
                : kind.equals("mac") ? Widgets.Mac.class : kind.equals("para") ? Widgets.Para.class : Widgets.Home.class;
        Widgets.refreshOne(this, k);
        setResult(RESULT_OK, new Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id));
        finish();
    }

    @Override
    protected void onDestroy() {
        // '완료' 없이 나가면 미리보기로 바꿔 둔 값을 되돌린다
        if (!saved && id != AppWidgetManager.INVALID_APPWIDGET_ID && tone0 != null)
            Widgets.wp(this).edit().putInt("a" + id, alpha0).putString("t" + id, tone0).apply();
        super.onDestroy();
    }

    GradientDrawable round(int fill, int stroke) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(fill);
        g.setStroke(dp(1), stroke);
        g.setCornerRadius(dp(10));
        return g;
    }

    TextView text(String s, int sp, int color) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(sp);
        t.setTextColor(color);
        return t;
    }

    Button button(String s) {
        Button b = new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextColor(MainActivity.FG);
        b.setBackground(round(MainActivity.FIELD, MainActivity.LINE));
        return b;
    }
}
