package app.rappo.android;

// 라포 안드로이드 앱 — 메인 맥의 라포 웹(server.py, 기본 8790)을 앱처럼 연다.
// - 처음 한 번 메인 맥 주소를 넣으면 기억한다 (같은 Wi-Fi 의 사설 IP · 맥이름.local · Tailscale 주소만 허용).
// - 로그인은 웹 화면 그대로 (아이디·비밀번호). 쿠키만 이 앱 안에 남고, 노트·메일 같은 데이터는 폰에 저장하지 않는다.
// - 그 서버 밖의 링크는 앱 안에서 열지 않고 폰의 브라우저로 넘긴다. 자바스크립트 ↔ 앱 다리(addJavascriptInterface)는 두지 않는다.
import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.text.InputType;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.webkit.CookieManager;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.URL;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.Locale;
import java.util.regex.Pattern;

public class MainActivity extends Activity {
    static final String PREFS = "rappo";
    static final String KEY_URL = "server";    // 넣어 둔 주소 중 첫 번째 (예전 버전과 같이 씀)
    static final String KEY_URLS = "servers";  // 넣어 둔 주소 목록 (줄바꿈으로 구분, 최대 MAX_URLS)
    static final int MAX_URLS = 4;
    static final String KEY_WAKE = "wake_nas"; // 잠든 메인 맥을 깨워 줄 NAS 주소들 (쉼표로) — 메인 맥이 /api/wake 로 알려 줌
    static final String KEY_HOME = "home";     // 서버가 알려 준 집 와이파이 주소 — 같은 망이면 이것부터 (VPN 없이)
    static final int DEFAULT_PORT = 8790;
    static final int BG = Color.rgb(11, 11, 16), FG = Color.rgb(236, 236, 241), MUTED = Color.rgb(150, 150, 165),
            ACCENT = Color.rgb(142, 107, 240), FIELD = Color.rgb(24, 24, 32), LINE = Color.rgb(44, 44, 56), RED = Color.rgb(240, 100, 100);
    static final Pattern HOST_NAME = Pattern.compile("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$");

    FrameLayout root;
    WebView web;
    View setupView, errorView, waitView;
    String pendingHash;       // 위젯에서 눌러 들어온 화면 (예: #view=para, #note=경로)
    String server;            // 지금 연결한 주소. 예: http://192.168.0.10:8790
    int tries;                // 연결 시도 번호 — 늦게 끝난 예전 시도는 무시
    boolean offline;          // 지금 폰 안의 오프라인 라포(Offline.BASE)를 보고 있는지
    boolean pinned;           // 설정에서 '지금 폰 폴더로 열어 보기'로 연 것 — 메인 맥이 닿아도 저절로 돌아가지 않는다
    TextView offStatus;       // 설정 화면의 오프라인 상태 줄
    Runnable offSave;         // 설정 화면의 볼트 폴더 저장 + 상태 다시 쓰기
    final android.os.Handler ui = new android.os.Handler(android.os.Looper.getMainLooper());
    /** 앱을 떠나 3분이 지나면 오프라인 서버를 끈다 (메모리·배터리) */
    final Runnable stopLater = () -> { if (offline) Offline.stop(this); };
    /** 오프라인으로 보는 동안 1분마다 메인 맥을 다시 찾고, 닿으면 메인 맥으로 돌아간다 */
    final Runnable checkMain = new Runnable() {
        public void run() {
            if (!offline || pinned) return;
            final List<String> list = candidates();
            new Thread(() -> {
                String[] w = probeAny(MainActivity.this, list);
                if (w != null) runOnUiThread(() -> { if (offline && !isFinishing()) connect(null); });
            }).start();
            ui.postDelayed(this, 60_000);
        }
    };

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        pendingHash = hashFrom(getIntent());
        WebView.setWebContentsDebuggingEnabled(false);
        root = new FrameLayout(this);
        root.setBackgroundColor(BG);
        // 안드로이드 15(타깃 35)는 화면 끝까지 그린다 — 상태바·내비게이션바·키보드만큼 비워 둔다
        root.setOnApplyWindowInsetsListener((v, ins) -> {
            android.graphics.Insets s = ins.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.ime() | WindowInsets.Type.displayCutout());
            v.setPadding(s.left, s.top, s.right, s.bottom);
            return WindowInsets.CONSUMED;
        });
        setContentView(root);
        Update.changed = updDraw;
        List<String> urls = savedUrls(this);
        server = urls.isEmpty() ? null : urls.get(0);
        if (server == null) showSetup(null);
        else connect(saved);
    }

    SharedPreferences prefs() { return getSharedPreferences(PREFS, Context.MODE_PRIVATE); }

    int dp(float v) { return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics())); }

    // ---------- 주소 검사 ----------
    /** 사용자가 넣은 주소를 http(s)://호스트:포트 로 맞춘다. 사설망·Tailscale·.local 이 아니면 null. */
    static String normalize(String raw) {
        if (raw == null) return null;
        String s = raw.trim();
        if (s.isEmpty()) return null;
        if (!s.matches("(?i)^https?://.*")) s = "http://" + s;
        Uri u;
        try { u = Uri.parse(s); } catch (Exception e) { return null; }
        String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase(Locale.ROOT);
        String host = u.getHost();
        if (!(scheme.equals("http") || scheme.equals("https")) || host == null || u.getUserInfo() != null) return null;
        host = host.toLowerCase(Locale.ROOT);
        if (!isPrivateHost(host)) return null;
        int port = u.getPort() > 0 ? u.getPort() : (scheme.equals("https") && raw.matches("(?i)^https://.*") ? 443 : DEFAULT_PORT);
        if (port < 1 || port > 65535) return null;
        String h = host.contains(":") ? "[" + host + "]" : host;
        return scheme + "://" + h + ":" + port;
    }

    /** 같은 Wi-Fi 의 사설 IP, Tailscale(100.64/10, *.ts.net), 맥이름.local 만. 공인 인터넷 주소는 받지 않는다. */
    static boolean isPrivateHost(String host) {
        if (host.endsWith(".local") || host.endsWith(".ts.net")) return HOST_NAME.matcher(host).matches();
        if (host.matches("^\\d{1,3}(\\.\\d{1,3}){3}$")) {
            String[] p = host.split("\\.");
            int a = Integer.parseInt(p[0]), b = Integer.parseInt(p[1]);
            for (String x : p) if (Integer.parseInt(x) > 255) return false;
            return a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31) || (a == 100 && b >= 64 && b <= 127);
        }
        if (host.contains(":")) {                   // IPv6: 사설(fc00::/7)·Tailscale(fd7a:115c:a1e0::/48)
            try {
                byte[] b = InetAddress.getByName(host).getAddress();
                return b.length == 16 && (b[0] & 0xfe) == 0xfc;
            } catch (Exception e) { return false; }
        }
        return false;
    }

    boolean sameOrigin(Uri u) {
        Uri s = Uri.parse(server);
        String sc = u.getScheme() == null ? "" : u.getScheme().toLowerCase(Locale.ROOT);
        int up = u.getPort() > 0 ? u.getPort() : (sc.equals("https") ? 443 : 80);
        return sc.equals(s.getScheme()) && u.getHost() != null && u.getHost().equalsIgnoreCase(s.getHost()) && up == s.getPort();
    }

    // ---------- 처음: 메인 맥 주소 넣기 ----------
    void showSetup(String error) {
        if (web != null) { root.removeView(web); }
        if (errorView != null) { root.removeView(errorView); errorView = null; }
        if (setupView != null) root.removeView(setupView);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(28), dp(48), dp(28), dp(28));

        TextView logo = text("라포", 30, FG, true);
        TextView sub = text("메인 맥에서 켠 라포 웹에 연결해요.\n메뉴바 Rappo › 다른 기기에서 접속 허용 을 켜면 나오는 주소를 넣어 주세요.\n\n주소를 여러 개 넣어 두면 그중 지금 닿는 주소로 연결해요. 예: 집 와이파이 주소와 WireGuard·Tailscale 주소를 함께.", 14, MUTED, false);
        sub.setPadding(0, dp(8), 0, dp(24));
        TextView label = text("메인 맥 주소", 13, MUTED, true);
        LinearLayout rows = new LinearLayout(this);
        rows.setOrientation(LinearLayout.VERTICAL);
        TextView err = text(error == null ? "" : error, 13, RED, false);
        err.setPadding(0, dp(6), 0, 0);
        Button add = new Button(this);
        add.setText("＋ 주소 추가");
        add.setAllCaps(false);
        add.setTextColor(FG);
        add.setBackground(round(FIELD, LINE, 10));
        Button go = new Button(this);
        go.setText("연결");
        go.setAllCaps(false);
        go.setTextColor(Color.WHITE);
        go.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        go.setBackground(round(ACCENT, ACCENT, 10));
        TextView note = text("최대 " + MAX_URLS + "개 · 같은 와이파이, WireGuard, Tailscale 주소만 받아요 (공유기 포트를 열지 않아요). 아이디·비밀번호는 메인 맥의 Rappo › 접속 계정 관리 에서 만들어요.", 12, MUTED, false);
        note.setPadding(0, dp(18), 0, 0);

        Runnable submit = () -> {
            List<String> out = new ArrayList<>();
            for (int i = 0; i < rows.getChildCount(); i++) {
                EditText e = (EditText) ((ViewGroup) rows.getChildAt(i)).getChildAt(0);
                String raw = e.getText().toString().trim();
                if (raw.isEmpty()) continue;
                String n = normalize(raw);
                if (n == null) { err.setText(raw + " — 집·사무실 네트워크 주소(192.168.x.x · 10.x · 172.16~31.x), 맥이름.local, Tailscale 주소만 넣을 수 있어요."); e.requestFocus(); return; }
                if (!out.contains(n)) out.add(n);
            }
            if (out.isEmpty()) { err.setText("주소를 하나 이상 넣어 주세요."); return; }
            if (offSave != null) offSave.run();                 // 볼트 폴더 칸에 쓴 것도 저장
            saveUrls(this, out);
            server = out.get(0);
            InputMethodManager im = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
            if (im != null) im.hideSoftInputFromWindow(rows.getWindowToken(), 0);
            root.removeView(setupView);
            setupView = null;
            connect(null);
        };
        Runnable[] refreshAdd = new Runnable[1];
        java.util.function.Consumer<String> addRow = val -> {
            LinearLayout row = new LinearLayout(this);
            row.setGravity(Gravity.CENTER_VERTICAL);
            EditText in = new EditText(this);
            in.setSingleLine(true);
            in.setHint(rows.getChildCount() == 0 ? "예: 192.168.0.10:8790" : "예: 10.0.0.1:8790");
            in.setHintTextColor(Color.rgb(95, 95, 110));
            in.setTextColor(FG);
            in.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
            in.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
            in.setImeOptions(EditorInfo.IME_ACTION_GO);
            in.setPadding(dp(14), dp(12), dp(14), dp(12));
            in.setBackground(round(FIELD, LINE, 10));
            in.setText(val == null ? "" : val.replaceFirst("^http://", ""));
            in.setOnEditorActionListener((v, id, ev) -> { submit.run(); return true; });
            in.addTextChangedListener(new android.text.TextWatcher() {
                public void beforeTextChanged(CharSequence c, int a, int b, int d) { }
                public void onTextChanged(CharSequence c, int a, int b, int d) { err.setText(""); }
                public void afterTextChanged(android.text.Editable e) { }
            });
            row.addView(in, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
            Button del = new Button(this);
            del.setText("✕");
            del.setTextColor(MUTED);
            del.setBackground(null);
            del.setContentDescription("이 주소 지우기");
            del.setOnClickListener(v -> {
                if (rows.getChildCount() > 1) rows.removeView(row); else in.setText("");
                refreshAdd[0].run();
            });
            row.addView(del, new LinearLayout.LayoutParams(dp(48), dp(48)));
            LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            rp.topMargin = dp(8);
            rows.addView(row, rp);
        };
        refreshAdd[0] = () -> add.setVisibility(rows.getChildCount() < MAX_URLS ? View.VISIBLE : View.GONE);
        add.setOnClickListener(v -> {
            addRow.accept("");
            refreshAdd[0].run();
            ((ViewGroup) rows.getChildAt(rows.getChildCount() - 1)).getChildAt(0).requestFocus();
        });
        go.setOnClickListener(v -> submit.run());
        // 넣어 둔 주소 + 메인 맥이 알려 준 집 주소
        List<String> cur = new ArrayList<>(savedUrls(this));
        String home = normalize(prefs().getString(KEY_HOME, null));
        if (home != null && !cur.contains(home) && cur.size() < MAX_URLS) cur.add(0, home);
        if (cur.isEmpty()) cur.add("");
        for (String u : cur) addRow.accept(u);
        refreshAdd[0].run();

        android.widget.ScrollView sv = new android.widget.ScrollView(this);
        sv.setFillViewport(true);
        sv.setBackgroundColor(BG);
        box.addView(logo);
        box.addView(sub);
        box.addView(label);
        box.addView(rows);
        box.addView(err);
        LinearLayout.LayoutParams ap = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(46));
        ap.topMargin = dp(10);
        box.addView(add, ap);
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(50));
        bp.topMargin = dp(18);
        box.addView(go, bp);
        box.addView(note);
        updateSection(box);
        offlineSection(box);
        sv.addView(box);
        setupView = sv;
        root.addView(sv, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        ((ViewGroup) rows.getChildAt(0)).getChildAt(0).requestFocus();
    }

    /** 설정 화면 아래: 메인 맥이 꺼져 있을 때 폰의 동기화 폴더로 쓰기 */
    void offlineSection(LinearLayout box) {
        TextView h = text("오프라인", 13, MUTED, true);
        h.setPadding(0, dp(32), 0, dp(6));
        box.addView(h);
        Switch sw = new Switch(this);
        sw.setText("메인 맥에 닿지 않으면 폰의 폴더로 쓰기");
        sw.setTextColor(FG);
        sw.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        sw.setChecked(Offline.on(this));
        box.addView(sw, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48)));
        TextView vl = text("볼트 폴더 (NAS 동기화 앱이 맞춰 두는 옵시디언 폴더)", 12, MUTED, false);
        vl.setPadding(0, dp(8), 0, dp(4));
        box.addView(vl);
        EditText path = new EditText(this);
        path.setSingleLine(true);
        path.setText(Offline.vault(this));
        path.setTextColor(FG);
        path.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        path.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        path.setPadding(dp(14), dp(10), dp(14), dp(10));
        path.setBackground(round(FIELD, LINE, 10));
        box.addView(path);
        offStatus = text(Offline.status(this), 13, MUTED, false);
        offStatus.setPadding(0, dp(8), 0, dp(4));
        box.addView(offStatus);
        Button perm = new Button(this);
        perm.setText("파일 접근 허용하기");
        perm.setAllCaps(false);
        perm.setTextColor(FG);
        perm.setBackground(round(FIELD, LINE, 10));
        perm.setOnClickListener(v -> {
            try {
                startActivity(new Intent(android.provider.Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:" + getPackageName())));
            } catch (Exception e) {
                startActivity(new Intent(android.provider.Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION));
            }
        });
        perm.setVisibility(Offline.access() ? View.GONE : View.VISIBLE);
        box.addView(perm, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(46)));
        Button tryIt = new Button(this);
        tryIt.setText("지금 폰 폴더로 열어 보기");
        tryIt.setAllCaps(false);
        tryIt.setTextColor(FG);
        tryIt.setBackground(round(FIELD, LINE, 10));
        tryIt.setOnClickListener(v -> {
            offSave.run();
            if (!Offline.access() || !Offline.isVault(Offline.vault(this))) return;
            if (!Offline.on(this)) { Offline.setOn(this, true); sw.setChecked(true); }
            root.removeView(setupView);
            setupView = null;
            pinned = true;
            openOffline(false);
        });
        LinearLayout.LayoutParams tp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(46));
        tp.topMargin = dp(8);
        box.addView(tryIt, tp);
        TextView n = text("메인 맥이 꺼져 있거나 닿지 않을 때 이 폴더로 라포를 폰 안에서 열어요. 고친 내용은 폴더에 저장되고, NAS 동기화 앱이 메인 맥과 맞춰 줘요. 정리·AI·맥 관리는 메인 맥이 켜지면 돼요.\n\n앱을 보고 있을 때만 돌고, 앱을 떠나 3분이 지나면 꺼져요. 처음 열 때는 30초쯤 걸려요.", 12, MUTED, false);
        n.setPadding(0, dp(10), 0, 0);
        box.addView(n);
        Runnable save = () -> {
            String v = path.getText().toString().trim();
            if (!v.isEmpty() && !v.equals(Offline.vault(this))) Offline.setVault(this, v);
            offStatus.setText(Offline.status(this));
            perm.setVisibility(Offline.access() ? View.GONE : View.VISIBLE);
        };
        path.setOnFocusChangeListener((v, f) -> { if (!f) save.run(); });
        path.setOnEditorActionListener((v, id, ev) -> { save.run(); return false; });
        sw.setOnCheckedChangeListener((b, on) -> {
            save.run();
            Offline.setOn(this, on);
            if (on && !Offline.access()) perm.performClick();
        });
        offSave = save;
    }

    /** 넣어 둔 주소 목록. 예전 버전이 남긴 주소 하나(KEY_URL)도 읽는다. */
    static List<String> savedUrls(Context c) {
        SharedPreferences p = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        List<String> out = new ArrayList<>();
        String all = p.getString(KEY_URLS, null);
        if (all == null) all = p.getString(KEY_URL, "");
        for (String x : all.split("\n")) {
            String n = normalize(x);
            if (n != null && !out.contains(n) && out.size() < MAX_URLS) out.add(n);
        }
        return out;
    }

    static void saveUrls(Context c, List<String> urls) {
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_URLS, String.join("\n", urls))
                .putString(KEY_URL, urls.get(0)).apply();
    }

    TextView text(String s, float sp, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        t.setLineSpacing(0, 1.2f);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }

    GradientDrawable round(int fill, int stroke, int r) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(fill);
        g.setStroke(dp(1), stroke);
        g.setCornerRadius(dp(r));
        return g;
    }

    // ---------- 연결: 집 와이파이 주소 먼저, 안 되면 넣어 둔 주소 (WireGuard·Tailscale) ----------
    List<String> candidates() { return candidates(this); }

    /** 메인 맥이 알려 준 집 주소 + 넣어 둔 주소들 (겹치는 것 빼고). 위젯·빠른 추가도 이것을 쓴다. */
    static List<String> candidates(Context ctx) {
        List<String> c = new ArrayList<>();
        String home = normalize(ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_HOME, null));
        if (home != null) c.add(home);
        for (String u : savedUrls(ctx)) if (!c.contains(u)) c.add(u);
        return c;
    }

    /** 주소들에 한꺼번에 물어보고 답한 것 중 하나: {주소, 서버가 알려 준 집 주소}. 아무도 안 되면 null.
     *  첫 답이 오면 0.4초 더 기다렸다가, 로그인해 둔(쿠키가 있는) 주소 → 목록 순서로 고른다.
     *  (주소마다 로그인이 따로라, 아무거나 고르면 로그인 화면이 다시 뜰 수 있다) */
    static String[] probeAny(Context ctx, List<String> list) {
        if (list.isEmpty()) return null;
        String[] w = probeOnce(ctx, list);
        if (w != null) return w;
        // 한동안 조용하던 Tailscale 은 첫 연결을 새로 맺느라 늦을 수 있다: 3초 뒤 한 번 더 묻고 나서야 '닿지 않음'
        try { Thread.sleep(3000); } catch (InterruptedException e) { return null; }
        return probeOnce(ctx, list);
    }

    private static String[] probeOnce(Context ctx, List<String> list) {
        String[] got = new String[list.size()];
        CountDownLatch done = new CountDownLatch(list.size());
        CountDownLatch first = new CountDownLatch(1);
        for (int i = 0; i < list.size(); i++) {
            final int k = i;
            new Thread(() -> {
                String r = probe(list.get(k));
                if (r != null) { synchronized (got) { got[k] = r; } first.countDown(); }
                done.countDown();
            }).start();
        }
        try {
            long until = System.currentTimeMillis() + 11000;
            while (first.getCount() > 0 && done.getCount() > 0 && System.currentTimeMillis() < until) first.await(100, TimeUnit.MILLISECONDS);
            if (first.getCount() == 0) done.await(400, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ignored) { }
        List<String> ok = new ArrayList<>();
        String[] snap;
        synchronized (got) { snap = got.clone(); }
        for (int i = 0; i < list.size(); i++) if (snap[i] != null) ok.add(list.get(i));
        if (ok.isEmpty()) return null;
        String pick = ok.get(0);
        for (String b : ok) if (Net.hasCookie(ctx, b)) { pick = b; break; }
        return new String[]{pick, snap[list.indexOf(pick)]};
    }

    String addrList() {
        List<String> c = candidates();
        return c.isEmpty() ? String.valueOf(server) : String.join("\n", c);
    }

    /** 이 주소의 라포 서버가 5초 안에 답하면 서버가 알려 준 집 주소(없으면 "")를, 아니면 null. */
    static String probe(String base) {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(base + "/api/where").openConnection();
            c.setConnectTimeout(5000);   // 중계(DERP)를 거쳐 새로 연결을 맺으면 1.5초를 넘기기도 한다
            c.setReadTimeout(5000);
            c.setUseCaches(false);
            c.setInstanceFollowRedirects(false);
            if (c.getResponseCode() == 404) return "";          // 예전 서버 — 주소만 맞으면 됨
            if (c.getResponseCode() != 200) return null;
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            try (InputStream in = c.getInputStream()) {
                byte[] b = new byte[4096];
                int n;
                while ((n = in.read(b)) > 0 && out.size() < 16384) out.write(b, 0, n);
            }
            JSONObject j = new JSONObject(out.toString("UTF-8"));
            String lan = j.optString("lan", "");
            int port = j.optInt("port", DEFAULT_PORT);
            if (lan.isEmpty()) return "";
            String n = normalize("http://" + lan + ":" + port);
            return n == null ? "" : n;
        } catch (Exception e) {
            return null;
        } finally {
            if (c != null) c.disconnect();
        }
    }

    void connect(Bundle saved) { connect(saved, false); }

    /** keep: 앱으로 돌아왔을 때 — 지금 주소가 그대로 되면 화면을 다시 불러오지 않는다. */
    void connect(Bundle saved, boolean keep) {
        if (!keep && errorView != null) { root.removeView(errorView); errorView = null; }
        if (waitView != null) root.removeView(waitView);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER);
        box.setBackgroundColor(BG);
        box.setClickable(true);
        box.addView(text("연결하는 중…", 15, MUTED, false));
        waitView = keep ? null : box;
        if (!keep) root.addView(box, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        final int my = ++tries;
        final List<String> list = candidates();
        new Thread(() -> {
            String[] w = probeAny(this, list);
            final String pick = w == null ? null : w[0], home = w == null ? null : w[1];
            runOnUiThread(() -> {
                if (my != tries || isFinishing()) return;
                if (waitView != null) { root.removeView(waitView); waitView = null; }
                if (home != null && !home.isEmpty()) prefs().edit().putString(KEY_HOME, home).apply();
                if (pick != null) learnWake(pick);
                if (pick == null) {
                    if (Offline.ready(this)) { openOffline(keep); return; }
                    if (!list.isEmpty()) server = list.get(list.size() - 1);
                    offline = false;
                    showError("메인 맥에 연결하지 못했어요", Offline.on(this) ? "오프라인: " + Offline.status(this) : "");
                    return;
                }
                if (offline) {                        // 메인 맥에 다시 닿았다 — 폰 안의 서버는 끈다
                    offline = false;
                    pinned = false;
                    ui.removeCallbacks(checkMain);
                    Offline.stop(this);
                }
                boolean moved = !pick.equals(server);
                if (keep && !moved && errorView == null && web != null && web.getUrl() != null) return;
                if (errorView != null) { root.removeView(errorView); errorView = null; }
                server = pick;
                openWeb(moved ? null : saved);
            });
        }).start();
    }

    // ---------- 오프라인: 폰의 동기화 폴더로 ----------
    /** keep: 이미 오프라인 화면을 보고 있으면 서버가 살아 있는지만 확인한다. */
    void openOffline(boolean keep) {
        boolean showing = keep && offline && web != null && errorView == null && web.getUrl() != null;
        if (!showing) {
            if (errorView != null) { root.removeView(errorView); errorView = null; }
            if (waitView != null) root.removeView(waitView);
            LinearLayout box = new LinearLayout(this);
            box.setOrientation(LinearLayout.VERTICAL);
            box.setGravity(Gravity.CENTER);
            box.setBackgroundColor(BG);
            box.setClickable(true);
            box.addView(text("메인 맥에 닿지 않아요 · 폰의 폴더로 여는 중…", 15, MUTED, false));
            waitView = box;
            root.addView(box, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        }
        final int my = ++tries;
        new Thread(() -> {
            boolean was = Offline.alive();
            boolean ok = was || Offline.start(this);
            runOnUiThread(() -> {
                if (my != tries || isFinishing()) return;
                if (waitView != null) { root.removeView(waitView); waitView = null; }
                if (!ok) {
                    offline = false;
                    showError("오프라인 라포를 띄우지 못했어요", "볼트: " + Offline.vault(this) + " · " + Offline.status(this));
                    return;
                }
                CookieManager cm = CookieManager.getInstance();
                cm.setCookie(Offline.BASE, "rappo_session=" + Offline.key(this) + "; Path=/; HttpOnly; SameSite=Strict");
                cm.flush();
                boolean already = showing && was;
                offline = true;
                server = Offline.BASE;
                ui.removeCallbacks(checkMain);
                ui.postDelayed(checkMain, 60_000);
                if (!already) openWeb(null);
            });
        }).start();
    }

    // ---------- 라포 웹 ----------
    void openWeb(Bundle saved) {
        if (web == null) {
            web = new WebView(this);
            web.setBackgroundColor(BG);
            WebSettings s = web.getSettings();
            s.setJavaScriptEnabled(true);                 // 라포 웹은 자바스크립트 화면 (서버 CSP 로 그 서버 파일만 실행)
            s.setDomStorageEnabled(true);
            s.setAllowFileAccess(false);                  // 폰의 파일·콘텐츠에는 손대지 않음
            s.setAllowContentAccess(false);
            s.setGeolocationEnabled(false);
            s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
            s.setSafeBrowsingEnabled(true);
            s.setSupportMultipleWindows(false);
            s.setJavaScriptCanOpenWindowsAutomatically(false);
            s.setMediaPlaybackRequiresUserGesture(true);
            s.setUserAgentString(s.getUserAgentString() + " RappoAndroid/0.19");
            CookieManager cm = CookieManager.getInstance();
            cm.setAcceptCookie(true);
            cm.setAcceptThirdPartyCookies(web, false);
            web.setWebChromeClient(new WebChromeClient());   // 확인 창(confirm) · 알림(alert)
            web.setWebViewClient(new WebViewClient() {
                @Override
                public boolean shouldOverrideUrlLoading(WebView v, WebResourceRequest req) {
                    Uri u = req.getUrl();
                    if (sameOrigin(u)) return false;
                    String sc = u.getScheme() == null ? "" : u.getScheme().toLowerCase(Locale.ROOT);
                    if (sc.equals("rappo") && "settings".equals(u.getHost())) { showSetup(null); return true; }   // 웹 위 톱니 → 앱 설정
                    if (sc.equals("rappo") && "unlock".equals(u.getHost())) { startActivity(new Intent(MainActivity.this, UnlockActivity.class)); return true; }   // 맥 관리 › 잠금 풀기 (지문)
                    if (sc.equals("rappo") && "wake".equals(u.getHost())) { wakeFromApp(null); return true; }      // 오프라인 › 맥 깨우기: 누르는 즉시 지문
                    if (sc.equals("rappo") && "woke".equals(u.getHost())) { waitForMain(24); unlockAfterWake(); return true; }      // 오프라인에서 맥 깨우기를 보냈다 → 곧 돌아가기
                    if (sc.equals("http") || sc.equals("https") || sc.equals("mailto") || sc.equals("tel")) {
                        try { startActivity(new Intent(Intent.ACTION_VIEW, u).addCategory(Intent.CATEGORY_BROWSABLE)); }
                        catch (ActivityNotFoundException ignored) { }
                    }
                    return true;                              // intent:, javascript:, file:, message: 등은 막음
                }

                @Override
                public void onReceivedError(WebView v, WebResourceRequest req, WebResourceError e) {
                    if (req.isForMainFrame()) showError("메인 맥에 연결하지 못했어요", e.getDescription() == null ? "" : e.getDescription().toString());
                }

                @Override
                public void onPageFinished(WebView v, String url) {
                    CookieManager.getInstance().flush();
                }
            });
            root.addView(web, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        }
        if (web.getParent() == null) root.addView(web, 0, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        drawUpdate();
        String h = pendingHash;
        pendingHash = null;
        if (h != null) { web.loadUrl(server + "/" + h); return; }
        if (saved != null && web.restoreState(saved) != null) return;
        web.loadUrl(server + "/");
    }

    // ---------- 새 버전 알림 (Update) ----------
    View updCard;             // 라포 화면 위의 카드
    Runnable updSettings;     // 설정 화면의 '앱 버전' 다시 쓰기
    final Runnable updDraw = () -> { if (!isFinishing()) { drawUpdate(); if (updSettings != null && setupView != null) updSettings.run(); } };

    Button smallButton(String s, boolean main, View.OnClickListener f) {
        Button b = new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        b.setTextColor(main ? Color.WHITE : FG);
        b.setBackground(round(main ? ACCENT : FIELD, main ? ACCENT : LINE, 10));
        b.setMinWidth(0);
        b.setMinimumWidth(0);
        b.setPadding(dp(16), 0, dp(16), 0);
        b.setStateListAnimator(null);
        b.setOnClickListener(f);
        return b;
    }

    /** 카드는 라포 화면을 가리지 않게 맨 위에 두고, 웹을 그만큼 아래로 내린다. */
    void drawUpdate() {
        if (updCard != null) { root.removeView(updCard); updCard = null; }
        if (web == null || web.getParent() != root) return;
        Update.Info i = Update.found(this);
        if (i == null || !Update.showCard(this)) { pushWeb(0); return; }
        boolean down = Update.state == Update.State.DOWNLOADING, inst = Update.state == Update.State.INSTALLING, ready = Update.state == Update.State.READY;
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(16), dp(12), dp(16), dp(12));
        card.setBackground(round(FIELD, LINE, 12));
        card.addView(text(down ? "내려받는 중 " + Update.percent + "%" : inst ? "설치 화면을 여는 중…" : ready ? "새 버전 " + Update.josa(i.name, false) + " 받았어요" : "새 버전 " + Update.josa(i.name, true) + " 있어요", 15, FG, true));
        if (down) {
            android.widget.ProgressBar bar = new android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
            bar.setProgress(Update.percent);
            card.addView(bar, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(20)));
        } else if (!inst && !ready) {
            card.addView(text("지금 " + Update.mine(this).versionName + (i.size > 0 ? String.format(Locale.ROOT, " · %.1fMB", i.size / 1048576.0) : ""), 12, MUTED, false));
        }
        String m = down ? "다 받으면 라포가 맞는지 확인하고 설치 화면을 열어요." : !Update.message.isEmpty() ? Update.message : ready || inst ? "" : i.note;
        if (!m.isEmpty()) { TextView t = text(m, 13, down ? MUTED : FG, false); t.setPadding(0, dp(4), 0, 0); card.addView(t); }
        if (!inst) {
            LinearLayout row = new LinearLayout(this);
            row.setGravity(Gravity.END);
            row.setPadding(0, dp(10), 0, 0);
            row.addView(down ? smallButton("취소", false, v -> Update.stop()) : smallButton("나중에", false, v -> Update.later(this)), new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(40)));
            if (!down) {
                LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(40));
                lp.leftMargin = dp(8);
                row.addView(smallButton(ready ? "설치" : "업데이트", true, v -> Update.start(this)), lp);
            }
            card.addView(row);
        }
        FrameLayout.LayoutParams cp = new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP);
        cp.setMargins(dp(12), dp(8), dp(12), 0);
        updCard = card;
        root.addView(card, root.indexOfChild(web) + 1, cp);
        card.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> { if (v == updCard) v.post(() -> { if (v == updCard) pushWeb(v.getHeight() + dp(16)); }); });
    }

    void pushWeb(int top) {
        FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) web.getLayoutParams();
        if (lp.topMargin == top) return;
        lp.topMargin = top;
        web.setLayoutParams(lp);
    }

    /** 설정 화면: 지금 버전 · 확인 · 알림 켜고 끄기 */
    void updateSection(LinearLayout box) {
        TextView h = text("앱 버전", 13, MUTED, true);
        h.setPadding(0, dp(32), 0, dp(6));
        box.addView(h);
        box.addView(text("지금 버전 " + Update.mine(this).versionName, 15, FG, false));
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(0, dp(6), 0, dp(2));
        TextView st = text("", 13, MUTED, false);
        row.addView(st, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        Button b = smallButton("확인", false, v -> {
            if (Update.state == Update.State.DOWNLOADING) Update.stop();
            else if (Update.found(this) != null) Update.start(this);
            else Update.check(this, true);
        });
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(42));
        lp.leftMargin = dp(10);
        row.addView(b, lp);
        box.addView(row);
        Switch sw = new Switch(this);
        sw.setText("새 버전 알림");
        sw.setTextColor(FG);
        sw.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        sw.setChecked(Update.on(this));
        sw.setOnCheckedChangeListener((x, on) -> Update.setOn(this, on));
        box.addView(sw, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48)));
        updSettings = () -> {
            Update.Info i = Update.found(this);
            Update.State s = Update.state;
            boolean busy = s == Update.State.CHECKING || s == Update.State.INSTALLING;
            st.setText(s == Update.State.CHECKING ? "확인하는 중…" : s == Update.State.DOWNLOADING ? "내려받는 중 " + Update.percent + "%" : s == Update.State.INSTALLING ? "설치 화면을 여는 중…"
                    : !Update.message.isEmpty() ? Update.message : i != null ? "새 버전 " + Update.josa(i.name, true) + " 있어요" : "하루에 한 번, 앱을 열 때 확인해요");
            b.setText(s == Update.State.DOWNLOADING ? "취소" : s == Update.State.READY ? "설치" : i != null ? "업데이트" : "확인");
            b.setEnabled(!busy);
        };
        updSettings.run();
    }

    // 위젯이 넘겨준 화면 이름 — 라포 웹 안의 화면(#view=…)과 노트(#note=…)만 받는다
    static String hashFrom(Intent i) {
        String h = i == null ? null : i.getStringExtra("hash");
        if (h == null || h.length() > 600) return null;
        return h.matches("#(view=[a-z]{1,12}|note=[^\\s#]+)") ? h : null;
    }

    @Override
    protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        setIntent(i);
        String h = hashFrom(i);
        if (h == null) return;
        if (web != null && server != null && errorView == null && setupView == null) web.loadUrl(server + "/" + h);
        else pendingHash = h;
    }

    /** 메인 맥에 닿으면: 깨워 줄 NAS 주소를 물어 기억해 둔다 (관리자로 로그인했을 때만 알려 줌) */
    void learnWake(String base) {
        new Thread(() -> {
            try {
                org.json.JSONArray a = Net.get(this, base, "/api/wake").optJSONArray("nas");
                if (a == null) return;
                List<String> l = new ArrayList<>();
                for (int i = 0; i < a.length() && i < 4; i++) {
                    String u = a.optString(i, "");
                    if (u.matches("http://[0-9.]{7,15}:[0-9]{2,5}")) l.add(u);
                }
                if (!l.isEmpty()) prefs().edit().putString(KEY_WAKE, String.join(",", l)).apply();
            } catch (Exception ignored) { }          // 예전 서버 · 로그인 전 · 관리자 아님 — 그냥 둔다
        }).start();
    }

    static List<String> wakeList(Context c) {
        List<String> l = new ArrayList<>();
        for (String u : c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_WAKE, "").split(","))
            if (u.matches("http://[0-9.]{7,15}:[0-9]{2,5}")) l.add(u);
        return l;
    }

    /** NAS 에 '맥 깨우기'를 부탁한다 (먼저 답한 곳). 화면 스레드에서 부르지 말 것. 결과 글을 돌려준다. */
    static String wakeNow(Context c) {
        for (String u : wakeList(c)) {
            HttpURLConnection h = null;
            try {
                h = (HttpURLConnection) new URL(u + "/wake").openConnection();
                h.setConnectTimeout(3000);
                h.setReadTimeout(5000);
                h.setRequestMethod("POST");
                h.setRequestProperty("X-Rappo", "1");
                h.setRequestProperty("Content-Type", "application/json");
                h.setDoOutput(true);
                h.getOutputStream().write("{}".getBytes());
                if (h.getResponseCode() == 200) return null;
            } catch (Exception ignored) {
            } finally {
                if (h != null) h.disconnect();
            }
        }
        return "NAS 에 닿지 않았어요 — 폰의 Tailscale 이 켜져 있는지 봐 주세요";
    }

    /** 깨우기 신호를 보낸 뒤: 맥이 서버를 다시 켤 때까지 5초마다 찾아본다 (최대 2분) */
    /** 잠금 풀기를 등록한 폰이면, 깨운 다음 지문을 물어 잠금까지 푼다 */
    void unlockAfterWake() { if (!isFinishing() && Widgets.unlockReady(this)) startActivity(new Intent(this, UnlockActivity.class)); }

    /** 맥 깨우기. 등록한 폰이면 지문 창을 바로 띄우고(깨우기 신호도 거기서 보낸다), 아니면 신호만. fail: 못 보냈을 때 할 일 */
    void wakeFromApp(java.util.function.Consumer<String> fail) {
        if (Widgets.unlockReady(this)) { unlockAfterWake(); waitForMain(48); return; }
        new Thread(() -> {
            String err = wakeNow(this);
            runOnUiThread(() -> {
                if (isFinishing()) return;
                if (err == null) { waitForMain(48); if (fail == null) android.widget.Toast.makeText(this, "맥을 깨우는 중이에요 (30초쯤 걸려요)", android.widget.Toast.LENGTH_LONG).show(); }
                else if (fail != null) fail.accept(err);
                else android.widget.Toast.makeText(this, err, android.widget.Toast.LENGTH_LONG).show();
            });
        }).start();
    }

    void waitForMain(int left) {
        if (left <= 0 || isFinishing()) return;
        final List<String> list = candidates();
        new Thread(() -> {
            String[] w = probeAny(this, list);
            runOnUiThread(() -> {
                if (isFinishing()) return;
                if (w != null) { pinned = false; connect(null); }
                else ui.postDelayed(() -> waitForMain(left - 1), 5_000);
            });
        }).start();
    }

    void showError(String title, String detail) {
        if (errorView != null) root.removeView(errorView);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setGravity(Gravity.CENTER_VERTICAL);
        box.setBackgroundColor(BG);
        box.setPadding(dp(28), dp(28), dp(28), dp(28));
        box.setClickable(true);
        box.addView(text(title, 20, FG, true));
        TextView t = text(addrList() + "\n\n· 메인 맥이 켜져 있고 메뉴바 Rappo › 다른 기기에서 접속 허용 이 켜져 있는지\n· 집에서는 폰이 같은 와이파이에 있는지\n· 밖에서는 폰의 WireGuard·Tailscale 이 켜져 있는지 확인해 주세요."
                + (detail.isEmpty() ? "" : "\n\n(" + detail + ")"), 14, MUTED, false);
        t.setPadding(0, dp(10), 0, dp(24));
        box.addView(t);
        Button retry = new Button(this);
        retry.setText("다시 시도");
        retry.setAllCaps(false);
        retry.setTextColor(Color.WHITE);
        retry.setBackground(round(ACCENT, ACCENT, 10));
        retry.setOnClickListener(v -> connect(null));
        Button change = new Button(this);
        change.setText("주소 바꾸기");
        change.setAllCaps(false);
        change.setTextColor(FG);
        change.setBackground(round(FIELD, LINE, 10));
        change.setText(Offline.on(this) ? "주소 · 오프라인 설정" : "주소 바꾸기 · 오프라인 설정");
        change.setOnClickListener(v -> showSetup(null));
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48));
        box.addView(retry, bp);
        if (!wakeList(this).isEmpty()) {
            Button wake = new Button(this);
            wake.setText("⏰ 메인 맥 깨우기");
            wake.setAllCaps(false);
            wake.setTextColor(FG);
            wake.setBackground(round(FIELD, LINE, 10));
            wake.setOnClickListener(v -> {
                wake.setEnabled(false);
                wake.setText("깨우는 중… (30초쯤 걸려요)");
                ui.postDelayed(() -> { wake.setEnabled(true); wake.setText("⏰ 메인 맥 깨우기"); }, 30_000);
                wakeFromApp(err -> { wake.setEnabled(true); wake.setText("⏰ 메인 맥 깨우기"); t.setText(err); });
            });
            LinearLayout.LayoutParams wp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48));
            wp.topMargin = dp(10);
            box.addView(wake, wp);
        }
        LinearLayout.LayoutParams cp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48));
        cp.topMargin = dp(10);
        box.addView(change, cp);
        errorView = box;
        root.addView(box, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
    }

    @Override
    public boolean onKeyDown(int code, KeyEvent ev) {
        if (code == KeyEvent.KEYCODE_BACK && setupView == null && errorView == null && web != null && web.canGoBack()) {
            web.goBack();
            return true;
        }
        if (code == KeyEvent.KEYCODE_BACK && pinned && setupView == null && errorView == null && web != null && !web.canGoBack()) {
            pinned = false;                                    // 열어 본 오프라인에서 뒤로 = 메인 맥으로
            connect(null);
            return true;
        }
        if (code == KeyEvent.KEYCODE_BACK && setupView != null && web != null && server != null && prefs().getString(KEY_URL, null) != null) {
            root.removeView(setupView);                       // 주소 바꾸기에서 뒤로 = 원래 주소로
            setupView = null;
            connect(null);
            return true;
        }
        return super.onKeyDown(code, ev);
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        if (web != null) web.saveState(out);
    }

    @Override
    protected void onRestart() {
        super.onRestart();                                   // 집 ↔ 밖을 오가면 맞는 주소로 다시 붙는다
        if (setupView == null && server != null) connect(null, true);
    }

    long widgetsAt;

    @Override
    protected void onPause() {
        super.onPause();
        CookieManager.getInstance().flush();
        if (web != null) { web.onPause(); web.pauseTimers(); }   // 앱을 닫으면 라포 웹도 쉬게 (30초마다 묻기·맥 화면 5초 갱신 멈춤)
        if (System.currentTimeMillis() - widgetsAt > 60_000) {   // 앱에서 바꾼 것을 위젯에도 — 들락날락할 때마다는 말고 1분에 한 번
            widgetsAt = System.currentTimeMillis();
            Widgets.refreshAll(this);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        Update.auto(this);
        if (web != null) { web.onResume(); web.resumeTimers(); }
        if (offSave != null && setupView != null) offSave.run();     // 권한 화면에서 돌아오면 상태를 다시
        if (offline) { ui.removeCallbacks(checkMain); ui.postDelayed(checkMain, 5_000); }
    }

    @Override
    protected void onStart() {
        super.onStart();
        ui.removeCallbacks(stopLater);
    }

    @Override
    protected void onStop() {
        super.onStop();
        ui.removeCallbacks(checkMain);
        if (offline) ui.postDelayed(stopLater, 180_000);
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        if (Update.changed == updDraw) Update.changed = null;
        ui.removeCallbacksAndMessages(null);
        if (offline) Offline.stop(this);
    }
}
