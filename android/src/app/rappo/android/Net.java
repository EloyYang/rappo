package app.rappo.android;

// 위젯·빠른 추가가 메인 맥 라포 서버와 주고받는 곳.
// - 주소는 앱이 기억한 것 그대로 (집 와이파이 주소 먼저, 안 되면 넣어 둔 주소).
// - 로그인은 앱(웹 화면)에서 한 그 세션 쿠키를 그대로 쓴다 — 위젯이 따로 비밀번호를 갖지 않는다.
// - 받은 내용은 위젯을 다시 그릴 때만 쓰고, 마지막 것 하나만 앱 설정에 남긴다 (연결이 안 될 때 보여 주려고).
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.webkit.CookieManager;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

final class Net {
    private Net() {}

    static class Fail extends Exception {
        final int code;
        Fail(String m, int code) { super(m); this.code = code; }
    }

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences(MainActivity.PREFS, Context.MODE_PRIVATE); }

    static List<String> candidates(Context c) { return MainActivity.candidates(c); }

    /** 넣어 둔 주소 + 맥이 알려 준 다른 주소(Wi-Fi · Tailscale). 잠에서 깬 직후엔 유선 주소가 1~2분 안 닿을 때가 있어
     *  위젯·잠금 풀기는 다른 길로도 함께 찾는다. (앱 화면은 주소마다 로그인이 따로라 candidates 만 쓴다) */
    static List<String> routes(Context c) {
        List<String> l = new ArrayList<>(candidates(c));
        for (String u : prefs(c).getString("alts", "").split(","))
            if (PRIVATE.matcher(u).matches() && !l.contains(u)) l.add(u);
        return l;
    }
    private static final java.util.regex.Pattern PRIVATE = java.util.regex.Pattern.compile(
            "http://(10\\.|192\\.168\\.|172\\.(1[6-9]|2\\d|3[01])\\.|100\\.(6[4-9]|[7-9]\\d|1[01]\\d|12[0-7])\\.)[0-9.]{3,7}:[0-9]{2,5}");

    /** 맥 상태(/api/mac)에 실려 온 맥의 주소들을 기억한다. */
    static void learn(Context c, JSONObject mac) {
        org.json.JSONArray a = mac.optJSONArray("addrs");
        int port = mac.optInt("port", MainActivity.DEFAULT_PORT);
        if (a == null || a.length() == 0) return;
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < a.length() && i < 6; i++) s.append(i > 0 ? "," : "").append("http://").append(a.optString(i)).append(":").append(port);
        prefs(c).edit().putString("alts", s.toString()).apply();
    }

    // 마지막으로 닿은 주소를 1분 동안 다시 쓴다 — 위젯 다섯 개가 한꺼번에 새로 고칠 때 주소마다 매번 묻지 않게
    private static String lastBase;
    private static long lastAt;

    static synchronized void forget() { lastBase = null; }

    /** 지금 닿는 메인 맥 주소. 없으면 Fail. */
    static synchronized String base(Context c) throws Fail {
        if (lastBase != null && System.currentTimeMillis() - lastAt < 60_000 && routes(c).contains(lastBase)) return lastBase;
        List<String> list = routes(c);
        if (list.isEmpty()) throw new Fail("라포 앱에서 먼저 메인 맥에 연결해 주세요", 0);
        String[] w = MainActivity.probeAny(c, list);           // 넣어 둔 주소들에 한꺼번에 물어보고 먼저 답한 것
        if (w != null) {
            if (!w[1].isEmpty() && candidates(c).contains(w[0])) prefs(c).edit().putString(MainActivity.KEY_HOME, w[1]).apply();
            lastBase = w[0];
            lastAt = System.currentTimeMillis();
            return w[0];
        }
        throw new Fail("연결 안 됨", 0);
    }

    /** 앱(웹 화면)이 로그인할 때 받은 세션 쿠키. 웹뷰 쿠키 저장소는 메인 스레드에서 열어야 해서 거기서 읽어 온다. */
    static String cookie(Context c) {
        if (Looper.myLooper() == Looper.getMainLooper()) return cookieNow(c);
        final String[] out = {null};
        CountDownLatch done = new CountDownLatch(1);
        new Handler(Looper.getMainLooper()).post(() -> {
            try { out[0] = cookieNow(c); } finally { done.countDown(); }
        });
        try { done.await(5, TimeUnit.SECONDS); } catch (InterruptedException ignored) { }
        return out[0];
    }

    /** 이 주소로 로그인해 둔 세션 쿠키가 있는지 (메인 스레드에서 읽어 옴). */
    static boolean hasCookie(Context c, String base) {
        String k = onMain(() -> {
            try { return CookieManager.getInstance().getCookie(base); } catch (Exception e) { return null; }
        });
        return k != null && k.contains("rappo_session=");
    }

    private static String onMain(java.util.concurrent.Callable<String> f) {
        if (Looper.myLooper() == Looper.getMainLooper()) { try { return f.call(); } catch (Exception e) { return null; } }
        final String[] out = {null};
        CountDownLatch done = new CountDownLatch(1);
        new Handler(Looper.getMainLooper()).post(() -> {
            try { out[0] = f.call(); } catch (Exception ignored) { } finally { done.countDown(); }
        });
        try { done.await(5, TimeUnit.SECONDS); } catch (InterruptedException ignored) { }
        return out[0];
    }

    private static String cookieNow(Context c) {
        try {
            CookieManager cm = CookieManager.getInstance();
            for (String b : candidates(c)) {
                String k = cm.getCookie(b);
                if (k != null && k.contains("rappo_session=")) return k;
            }
        } catch (Exception e) {
            Log.w("Rappo", "쿠키를 못 읽었어요: " + e);
        }
        return null;
    }

    static JSONObject get(Context c, String base, String path) throws Exception { return call(c, base, "GET", path, null); }

    static JSONObject post(Context c, String base, String path, JSONObject body) throws Exception { return call(c, base, "POST", path, body); }

    static JSONObject call(Context c, String base, String method, String path, JSONObject body) throws Exception {
        String ck = cookie(c);
        if (ck == null) throw new Fail("라포 앱에서 로그인해 주세요", 401);
        HttpURLConnection h = (HttpURLConnection) new URL(base + path).openConnection();
        boolean ok = false;
        try {
            h.setConnectTimeout(3000);
            h.setReadTimeout(15000);
            h.setUseCaches(false);
            h.setInstanceFollowRedirects(false);
            h.setRequestMethod(method);
            h.setRequestProperty("Cookie", ck);
            h.setRequestProperty("X-Rappo", "1");
            if (body != null) {
                h.setDoOutput(true);
                h.setRequestProperty("Content-Type", "application/json");
                try (OutputStream o = h.getOutputStream()) { o.write(body.toString().getBytes(StandardCharsets.UTF_8)); }
            }
            int code = h.getResponseCode();
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            try (InputStream in = code >= 400 ? h.getErrorStream() : h.getInputStream()) {
                if (in != null) {
                    byte[] b = new byte[8192];
                    int n;
                    while ((n = in.read(b)) > 0 && out.size() < 2_000_000) out.write(b, 0, n);
                }
            }
            String text = out.toString("UTF-8");
            JSONObject j;
            try { j = new JSONObject(text.isEmpty() ? "{}" : text); } catch (Exception e) { j = new JSONObject(); }
            if (code == 401) throw new Fail("라포 앱에서 다시 로그인해 주세요", 401);
            if (code >= 400) throw new Fail(j.optString("error", "메인 맥이 거절했어요 (" + code + ")"), code);
            ok = true;
            return j;
        } catch (Fail f) {
            ok = true;                                     // 서버는 닿았음 (로그인·권한 문제)
            throw f;
        } finally {
            if (!ok) forget();                             // 닿지 않았으면 다음엔 주소를 다시 찾는다
            h.disconnect();
        }
    }
}
