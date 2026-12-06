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
import android.widget.TextView;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.InetAddress;
import java.net.URL;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;

public class MainActivity extends Activity {
    static final String PREFS = "rappo";
    static final String KEY_URL = "server";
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
        server = prefs().getString(KEY_URL, null);
        if (server == null || normalize(server) == null) showSetup(null);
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
        TextView sub = text("메인 맥에서 켠 라포 웹에 연결해요.\n메뉴바 Rappo › 다른 기기에서 접속 허용 을 켜면 나오는 주소를 넣어 주세요.\n\n와이파이 밖(LTE·5G)에서도 쓰려면 폰에 Tailscale 을 켜고, 메뉴의 '밖에서 http://100.x.x.x:8790' 주소를 넣으세요. 집에서도 그대로 돼요.", 14, MUTED, false);
        sub.setPadding(0, dp(8), 0, dp(28));
        TextView label = text("메인 맥 주소", 13, MUTED, true);
        EditText in = new EditText(this);
        in.setSingleLine(true);
        in.setHint("예: 100.101.102.103:8790");
        in.setHintTextColor(Color.rgb(95, 95, 110));
        in.setTextColor(FG);
        in.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        in.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        in.setImeOptions(EditorInfo.IME_ACTION_GO);
        in.setPadding(dp(14), dp(12), dp(14), dp(12));
        in.setBackground(round(FIELD, LINE, 10));
        String cur = prefs().getString(KEY_URL, "");
        in.setText(cur);
        TextView err = text(error == null ? "" : error, 13, RED, false);
        err.setPadding(0, dp(10), 0, 0);
        Button go = new Button(this);
        go.setText("연결");
        go.setAllCaps(false);
        go.setTextColor(Color.WHITE);
        go.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16);
        go.setBackground(round(ACCENT, ACCENT, 10));
        TextView note = text("같은 와이파이나 Tailscale 로만 열려요 (공유기 포트를 열지 않아요). 아이디·비밀번호는 메인 맥의 Rappo › 접속 계정 관리 에서 만들어요.", 12, MUTED, false);
        note.setPadding(0, dp(18), 0, 0);

        Runnable submit = () -> {
            String n = normalize(in.getText().toString());
            if (n == null) { err.setText("집·사무실 네트워크 주소(192.168.x.x · 10.x · 172.16~31.x), 맥이름.local, Tailscale 주소만 넣을 수 있어요."); return; }
            prefs().edit().putString(KEY_URL, n).apply();
            server = n;
            InputMethodManager im = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
            if (im != null) im.hideSoftInputFromWindow(in.getWindowToken(), 0);
            root.removeView(setupView);
            setupView = null;
            connect(null);
        };
        go.setOnClickListener(v -> submit.run());
        in.setOnEditorActionListener((v, id, ev) -> { submit.run(); return true; });

        box.addView(logo);
        box.addView(sub);
        box.addView(label);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(8);
        box.addView(in, lp);
        box.addView(err);
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(50));
        bp.topMargin = dp(18);
        box.addView(go, bp);
        box.addView(note);
        setupView = box;
        root.addView(box, new FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        in.requestFocus();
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
    List<String> candidates() {
        List<String> c = new ArrayList<>();
        String home = normalize(prefs().getString(KEY_HOME, null));
        String saved = normalize(prefs().getString(KEY_URL, null));
        if (home != null) c.add(home);
        if (saved != null && !c.contains(saved)) c.add(saved);
        return c;
    }

    String addrList() {
        List<String> c = candidates();
        return c.isEmpty() ? String.valueOf(server) : String.join("\n", c);
    }

    /** 이 주소의 라포 서버가 1.5초 안에 답하면 서버가 알려 준 집 주소(없으면 "")를, 아니면 null. */
    static String probe(String base) {
        HttpURLConnection c = null;
        try {
            c = (HttpURLConnection) new URL(base + "/api/where").openConnection();
            c.setConnectTimeout(1500);
            c.setReadTimeout(2000);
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
            String ok = null, learned = null;
            for (String base : list) {
                String r = probe(base);
                if (r != null) { ok = base; learned = r; break; }
            }
            final String pick = ok, home = learned;
            runOnUiThread(() -> {
                if (my != tries || isFinishing()) return;
                if (waitView != null) { root.removeView(waitView); waitView = null; }
                if (home != null && !home.isEmpty()) prefs().edit().putString(KEY_HOME, home).apply();
                if (pick == null) {
                    if (!list.isEmpty()) server = list.get(list.size() - 1);
                    showError("메인 맥에 연결하지 못했어요", "");
                    return;
                }
                boolean moved = !pick.equals(server);
                if (keep && !moved && errorView == null && web != null && web.getUrl() != null) return;
                if (errorView != null) { root.removeView(errorView); errorView = null; }
                server = pick;
                openWeb(moved ? null : saved);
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
            s.setUserAgentString(s.getUserAgentString() + " RappoAndroid/0.3");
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
        String h = pendingHash;
        pendingHash = null;
        if (h != null) { web.loadUrl(server + "/" + h); return; }
        if (saved != null && web.restoreState(saved) != null) return;
        web.loadUrl(server + "/");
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
        change.setOnClickListener(v -> showSetup(null));
        LinearLayout.LayoutParams bp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(48));
        box.addView(retry, bp);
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

    @Override
    protected void onPause() {
        super.onPause();
        CookieManager.getInstance().flush();
        Widgets.refreshAll(this);                            // 앱에서 바꾼 것을 위젯에도 바로
    }
}
