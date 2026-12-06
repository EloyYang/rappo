package app.rappo.android;

// 빠른 추가 위젯의 '노트 검색': 홈 화면 위에 작은 창을 띄워 메인 맥 라포에서 바로 찾는다.
// - 적는 대로 찾고(0.3초 쉬면), 누르면 라포 앱에서 그 노트가 열린다.
// - 최근 검색어 5개를 폰에만 기억한다 (비우면 보여 줌, 길게 누르면 지움).
import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;

public class SearchActivity extends Activity {
    static final String KEY_RECENT = "recentSearch";
    EditText q;
    LinearLayout list;
    TextView msg;
    final Handler ui = new Handler(Looper.getMainLooper());
    Runnable pending;
    int seq;

    int dp(float v) { return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics())); }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(16), dp(14), dp(16), dp(12));
        box.setBackground(round(MainActivity.BG, MainActivity.LINE, 18));

        LinearLayout bar = new LinearLayout(this);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.setBackground(round(MainActivity.FIELD, MainActivity.LINE, 12));
        bar.setPadding(dp(12), 0, dp(6), 0);
        ImageView si = new ImageView(this);
        si.setImageResource(R.drawable.wi_search_l);
        bar.addView(si, new LinearLayout.LayoutParams(dp(18), dp(18)));
        q = new EditText(this);
        q.setHint("노트 검색");
        q.setTextColor(MainActivity.FG);
        q.setHintTextColor(MainActivity.MUTED);
        q.setTextSize(16);
        q.setBackground(null);
        q.setPadding(dp(10), dp(10), dp(6), dp(10));
        q.setSingleLine(true);
        q.setInputType(InputType.TYPE_CLASS_TEXT);
        q.setImeOptions(EditorInfo.IME_ACTION_SEARCH);
        q.setOnEditorActionListener((v, a, e) -> { remember(q.getText().toString()); run(0); return true; });
        q.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int c, int d) { }
            public void onTextChanged(CharSequence s, int a, int c, int d) { }
            public void afterTextChanged(Editable s) { run(300); }
        });
        bar.addView(q, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        box.addView(bar, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        msg = label("", 13, MainActivity.MUTED);
        msg.setPadding(dp(4), dp(10), 0, dp(2));
        box.addView(msg);

        ScrollView sv = new ScrollView(this);
        list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        sv.addView(list);
        int maxH = (int) (getResources().getDisplayMetrics().heightPixels * 0.5);
        box.addView(sv, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        sv.addOnLayoutChangeListener((v, l, t, r, bt, ol, ot, or, ob) -> {
            if (bt - t > maxH) { ViewGroup.LayoutParams p = v.getLayoutParams(); p.height = maxH; v.setLayoutParams(p); }
        });

        TextView foot = label("누르면 라포 앱에서 그 노트가 열려요", 12, MainActivity.MUTED);
        foot.setPadding(dp(4), dp(8), 0, 0);
        box.addView(foot);

        setContentView(box);
        getWindow().setLayout((int) (getResources().getDisplayMetrics().widthPixels * 0.92), ViewGroup.LayoutParams.WRAP_CONTENT);
        getWindow().setGravity(Gravity.TOP);
        getWindow().getAttributes().y = dp(56);
        getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        q.requestFocus();
        showRecent();
    }

    // ---------- 최근 검색어 ----------
    List<String> recent() {
        List<String> out = new ArrayList<>();
        try {
            JSONArray a = new JSONArray(Net.prefs(this).getString(KEY_RECENT, "[]"));
            for (int i = 0; i < a.length(); i++) out.add(a.getString(i));
        } catch (Exception ignored) { }
        return out;
    }

    void remember(String s) {
        s = s.trim();
        if (s.length() < 2) return;
        List<String> l = recent();
        l.remove(s);
        l.add(0, s);
        JSONArray a = new JSONArray();
        for (int i = 0; i < Math.min(5, l.size()); i++) a.put(l.get(i));
        Net.prefs(this).edit().putString(KEY_RECENT, a.toString()).apply();
    }

    void forget(String s) {
        List<String> l = recent();
        l.remove(s);
        Net.prefs(this).edit().putString(KEY_RECENT, new JSONArray(l).toString()).apply();
        showRecent();
    }

    void showRecent() {
        list.removeAllViews();
        List<String> l = recent();
        msg.setVisibility(View.VISIBLE); msg.setText(l.isEmpty() ? "두 글자 넘게 적으면 찾아요" : "최근 검색");
        if (l.isEmpty()) return;
        LinearLayout row = new LinearLayout(this);
        row.setPadding(0, dp(4), 0, dp(4));
        android.widget.HorizontalScrollView hs = new android.widget.HorizontalScrollView(this);
        hs.setHorizontalScrollBarEnabled(false);
        for (String s : l) {
            TextView c = label(s, 13, MainActivity.FG);
            c.setPadding(dp(12), dp(6), dp(12), dp(6));
            c.setBackground(round(MainActivity.FIELD, MainActivity.LINE, 14));
            c.setOnClickListener(v -> { q.setText(s); q.setSelection(q.length()); });
            c.setOnLongClickListener(v -> { forget(s); return true; });
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            lp.rightMargin = dp(6);
            row.addView(c, lp);
        }
        hs.addView(row);
        list.addView(hs);
    }

    // ---------- 찾기 ----------
    void run(int delay) {
        if (pending != null) ui.removeCallbacks(pending);
        String s = q.getText().toString().trim();
        if (s.length() < 2) { seq++; showRecent(); return; }
        final int my = ++seq;
        pending = () -> {
            msg.setVisibility(View.VISIBLE); msg.setText("찾는 중…");
            new Thread(() -> {
                JSONArray items = null;
                String fail = null;
                try {
                    String b = Net.base(this);
                    items = Net.get(this, b, "/api/search?q=" + Uri.encode(s)).optJSONArray("items");
                } catch (Net.Fail f) {
                    fail = f.getMessage();
                } catch (Exception e) {
                    fail = "메인 맥에 닿지 않아요";
                }
                final JSONArray it = items;
                final String ff = fail;
                ui.post(() -> { if (my == seq && !isFinishing()) show(s, it, ff); });
            }).start();
        };
        ui.postDelayed(pending, delay);
    }

    void show(String s, JSONArray items, String fail) {
        list.removeAllViews();
        if (fail != null) { msg.setVisibility(View.VISIBLE); msg.setText(fail); return; }
        int n = items == null ? 0 : items.length();
        msg.setText(n == 0 ? "찾은 게 없어요" : "");
        msg.setVisibility(n == 0 ? View.VISIBLE : View.GONE);
        for (int i = 0; i < Math.min(30, n); i++) {
            JSONObject x = items.optJSONObject(i);
            if (x != null) list.addView(row(s, x));
        }
    }

    static int iconFor(String kind) {
        switch (kind) {
            case "call": return R.drawable.wi_phone_l;
            case "kakao": case "mail": return R.drawable.wi_msg_l;
            case "meeting": return R.drawable.wi_users_l;
            case "project": return R.drawable.wi_target_l;
            default: return R.drawable.wi_note_m_l;
        }
    }

    static String kindName(String kind) {
        switch (kind) {
            case "call": return "통화";
            case "kakao": return "카톡";
            case "meeting": return "회의";
            case "contact": return "연락처";
            case "mail": return "메일";
            case "project": return "프로젝트";
            case "area": return "영역";
            case "resource": return "리소스";
            case "archive": return "아카이브";
            case "spend": return "소비";
            default: return "노트";
        }
    }

    View row(String s, JSONObject x) {
        LinearLayout r = new LinearLayout(this);
        r.setGravity(Gravity.CENTER_VERTICAL);
        r.setPadding(dp(4), dp(10), dp(4), dp(10));
        ImageView ic = new ImageView(this);
        ic.setImageResource(iconFor(x.optString("kind")));
        LinearLayout.LayoutParams ip = new LinearLayout.LayoutParams(dp(18), dp(18));
        ip.rightMargin = dp(12);
        r.addView(ic, ip);
        LinearLayout tx = new LinearLayout(this);
        tx.setOrientation(LinearLayout.VERTICAL);
        TextView t = label(x.optString("title"), 15, MainActivity.FG);
        t.setSingleLine(true);
        t.setEllipsize(android.text.TextUtils.TruncateAt.END);
        tx.addView(t);
        String sn = plain(x.optString("snippet"));
        if (!sn.isEmpty()) {
            TextView st = label(sn, 12, MainActivity.MUTED);
            st.setMaxLines(2);
            st.setEllipsize(android.text.TextUtils.TruncateAt.END);
            tx.addView(st);
        }
        r.addView(tx, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        TextView k = label(kindName(x.optString("kind")), 11, MainActivity.MUTED);
        k.setPadding(dp(8), 0, 0, 0);
        r.addView(k);
        String path = x.optString("path");
        r.setOnClickListener(v -> {
            remember(s);
            Intent i = new Intent(this, MainActivity.class).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP)
                    .putExtra("hash", "#note=" + Uri.encode(path));
            startActivity(i);
            finish();
        });
        return r;
    }

    /** 웹의 plain() 과 같게: 태그·[[링크]]·굵게 표시를 걷어 낸 한 줄. */
    static String plain(String s) {
        return s.replaceAll("<[^>]{0,400}>", " ").replaceAll("<[^>]*$", "").replace("&nbsp;", " ").replace("&amp;", "&")
                .replaceAll("\\[\\[(?:[^\\]|]+\\|)?([^\\]]+)\\]\\]", "$1").replaceAll("\\*\\*|__|`", "").replaceAll("\\s+", " ").trim();
    }

    GradientDrawable round(int fill, int stroke, int r) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(fill);
        g.setStroke(dp(1), stroke);
        g.setCornerRadius(dp(r));
        return g;
    }

    TextView label(String s, int sp, int color) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(sp);
        t.setTextColor(color);
        return t;
    }
}
