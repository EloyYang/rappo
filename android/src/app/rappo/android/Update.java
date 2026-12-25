package app.rappo.android;

// 폰 앱 업데이트: 앱을 열 때 하루 한 번 GitHub 배포 페이지에 최신 버전을 묻고, 있으면 카드로 알린다.
// - 묻기만 한다 (주소·노트·아이디 같은 것은 보내지 않는다). 인터넷이 안 되면 조용히 넘어간다.
// - '업데이트'를 누를 때만 내려받는다. 받은 파일은 SHA-256 · 앱 이름 · 버전 · 서명 키가 지금 앱과 맞는지 보고, 다르면 지운다.
// - 설치 확인은 안드로이드 화면에서 사용자가 직접 누른다.
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

final class Update {
    private Update() {}

    static final String API = "https://api.github.com/repos/EloyYang/rappo/releases/latest";
    static final String RAW = "https://raw.githubusercontent.com/EloyYang/rappo/";
    static final String FILES = "https://github.com/EloyYang/rappo/releases/download/";
    static final long DAY = 24 * 3600_000L, MAX = 80_000_000L;
    static final String K_ON = "upd_on", K_LAST = "upd_last", K_SNOOZE = "upd_snooze", K_FOUND = "upd_found", K_GO = "upd_go";

    enum State { IDLE, CHECKING, DOWNLOADING, READY, INSTALLING }

    // 화면이 다시 만들어져도 이어지게 앱 안에 하나만 둔다. 바꾸는 곳은 모두 메인 스레드.
    static State state = State.IDLE;
    static int percent;
    static String message = "";            // 마지막 결과나 안 된 까닭
    static Runnable changed;               // 화면 다시 그리기
    private static volatile boolean cancel;
    private static long triedAt;
    private static final Handler UI = new Handler(Looper.getMainLooper());

    static final class Info {
        int code;
        long size;
        String name = "", url = "", sha = "", note = "";
    }

    /** 버전 숫자 뒤 조사: 끝 숫자를 읽었을 때 받침이 있으면(영일삼육칠팔) 이·을, 없으면(이사오구) 가·를 */
    static String josa(String name, boolean subject) {
        boolean b = !name.isEmpty() && "013678".indexOf(name.charAt(name.length() - 1)) >= 0;
        return name + (subject ? (b ? "이" : "가") : (b ? "을" : "를"));
    }

    static SharedPreferences p(Context c) { return c.getSharedPreferences(MainActivity.PREFS, Context.MODE_PRIVATE); }
    static boolean on(Context c) { return p(c).getBoolean(K_ON, true); }
    static void setOn(Context c, boolean v) { p(c).edit().putBoolean(K_ON, v).apply(); tell(); }

    static void tell() { if (changed != null) changed.run(); }
    private static void set(State s, String m) { state = s; message = m; tell(); }

    // ---------- 버전 ----------
    static PackageInfo mine(Context c) {
        try { return c.getPackageManager().getPackageInfo(c.getPackageName(), 0); }
        catch (PackageManager.NameNotFoundException e) { throw new IllegalStateException(e); }
    }

    static long codeOf(PackageInfo i) { return Build.VERSION.SDK_INT >= 28 ? i.getLongVersionCode() : i.versionCode; }

    /** 찾아 둔 새 버전. 없거나 이미 설치했으면 null. */
    static Info found(Context c) {
        try {
            JSONObject j = new JSONObject(p(c).getString(K_FOUND, "{}"));
            Info i = new Info();
            i.code = j.optInt("code");
            if (i.code <= codeOf(mine(c))) return null;
            i.size = j.optLong("size");
            i.name = j.optString("name");
            i.url = j.optString("url");
            i.sha = j.optString("sha");
            i.note = j.optString("note");
            return i;
        } catch (Exception e) { return null; }
    }

    /** 첫 화면 위에 카드를 보일 때인지. '나중에'를 누르면 하루 쉰다. 받는 중이면 늘 보인다. */
    static boolean showCard(Context c) {
        if (found(c) == null) return false;
        if (state == State.DOWNLOADING || state == State.READY || state == State.INSTALLING) return true;
        long s = p(c).getLong(K_SNOOZE, 0), now = System.currentTimeMillis();
        return on(c) && !(s > now && s <= now + DAY);
    }

    static void later(Context c) {
        p(c).edit().putLong(K_SNOOZE, System.currentTimeMillis() + DAY).apply();
        set(State.IDLE, "");
    }

    // ---------- 확인 ----------
    /** 앱을 열 때. 알림이 켜져 있고 하루가 지났을 때만 묻는다. */
    static void auto(MainActivity a) {
        long now = System.currentTimeMillis(), last = p(a).getLong(K_LAST, 0), go = p(a).getLong(K_GO, 0);
        if (state == State.IDLE) clean(a);
        if (go > 0) {                                // 설치 허용 화면에 다녀온 뒤 (허용하면 안드로이드가 앱을 다시 켜기도 한다)
            p(a).edit().remove(K_GO).apply();
            if (now - go < 10 * 60_000 && found(a) != null && a.getPackageManager().canRequestPackageInstalls()) { start(a); return; }
        }
        if (!on(a) || (last <= now && now - last < DAY) || now - triedAt < 10 * 60_000) return;
        check(a, false);
    }

    /** byHand: 설정의 '확인' — 결과를 글로 알려 준다. */
    static void check(Context ctx, boolean byHand) {
        if (state != State.IDLE) return;
        final Context c = ctx.getApplicationContext();
        triedAt = System.currentTimeMillis();
        set(State.CHECKING, "");
        new Thread(() -> {
            String m = "";
            try {
                Info i = latest();
                JSONObject j = new JSONObject().put("code", i.code).put("size", i.size).put("name", i.name).put("url", i.url).put("sha", i.sha).put("note", i.note);
                Info old = found(c);
                SharedPreferences.Editor e = p(c).edit().putString(K_FOUND, j.toString()).putLong(K_LAST, System.currentTimeMillis());
                if (old == null || old.code != i.code || byHand) e.remove(K_SNOOZE);
                e.commit();
                m = i.code > codeOf(mine(c)) ? "" : "최신 버전이에요";
            } catch (Exception e) {
                Log.w("Rappo", "새 버전을 확인하지 못했어요: " + e);
                if (byHand) m = "확인하지 못했어요. 인터넷 연결을 봐 주세요";
            }
            final String msg = m;
            UI.post(() -> set(State.IDLE, msg));
        }).start();
    }

    private static final Pattern CODE = Pattern.compile("android:versionCode=\"(\\d{1,9})\""), NAME = Pattern.compile("android:versionName=\"([0-9A-Za-z.\\-]{1,20})\"");

    private static Info latest() throws Exception {
        JSONObject r = new JSONObject(text(API));
        String tag = r.getString("tag_name");
        if (!tag.matches("v[0-9A-Za-z.\\-]{1,40}")) throw new Exception("태그 " + tag);
        JSONArray as = r.getJSONArray("assets");
        Info i = new Info();
        for (int k = 0; k < as.length(); k++) {
            JSONObject a = as.getJSONObject(k);
            if (!"rappo.apk".equals(a.optString("name"))) continue;
            i.url = a.getString("browser_download_url");
            i.size = a.optLong("size");
            String d = a.optString("digest", "");
            if (d.matches("sha256:[0-9a-fA-F]{64}")) i.sha = d.substring(7).toLowerCase(Locale.ROOT);
        }
        if (!i.url.equals(FILES + tag + "/rappo.apk")) throw new Exception("배포 파일이 없어요");
        // 폰 앱의 버전 번호는 그 배포의 AndroidManifest.xml 에 있다
        String mf = text(RAW + tag + "/android/AndroidManifest.xml");
        Matcher m = CODE.matcher(mf), n = NAME.matcher(mf);
        if (!m.find() || !n.find()) throw new Exception("버전을 못 읽었어요");
        i.code = Integer.parseInt(m.group(1));
        i.name = n.group(1);
        i.note = note(r.optString("body", ""));
        return i;
    }

    /** 배포 글에서 한 줄: '폰'이 든 제목 아래 첫 항목, 없으면 맨 처음 항목. */
    static String note(String body) {
        String first = "", phone = "";
        boolean in = false;
        for (String l : body.split("\\r?\\n")) {
            String s = l.trim();
            if (s.startsWith("#")) { in = s.contains("폰"); continue; }
            if (!s.startsWith("- ") && !s.startsWith("* ")) continue;
            s = s.substring(2).replace("**", "").replace("`", "").trim();
            if (first.isEmpty()) first = s;
            if (in && phone.isEmpty()) phone = s;
        }
        String s = phone.isEmpty() ? first : phone;
        return s.length() > 120 ? s.substring(0, 119) + "…" : s;
    }

    private static HttpURLConnection open(String url) throws Exception {
        HttpURLConnection h = (HttpURLConnection) new URL(url).openConnection();   // https 만 쓰고, http 로 바뀌는 이동은 따라가지 않는다
        h.setConnectTimeout(10_000);
        h.setReadTimeout(20_000);
        h.setUseCaches(false);
        h.setRequestProperty("User-Agent", "Rappo-Android");
        if (h.getResponseCode() != 200) { int code = h.getResponseCode(); h.disconnect(); throw new Exception("답 " + code); }
        return h;
    }

    private static String text(String url) throws Exception {
        HttpURLConnection h = open(url);
        try (InputStream in = h.getInputStream()) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] b = new byte[8192];
            int n;
            while ((n = in.read(b)) > 0) { out.write(b, 0, n); if (out.size() > 1_000_000) throw new Exception("너무 커요"); }
            return out.toString("UTF-8");
        } finally { h.disconnect(); }
    }

    // ---------- 내려받기 ----------
    private static File file(Context c) { return new File(new File(c.getCacheDir(), "update"), "rappo.apk"); }
    private static void clean(Context c) { File f = file(c); if (f.exists() && !f.delete()) Log.w("Rappo", "받은 파일을 못 지웠어요"); }

    static void start(MainActivity a) {
        if (state == State.READY) { install(a); return; }
        final Info i = found(a);
        if (state != State.IDLE || i == null) return;
        if (!a.getPackageManager().canRequestPackageInstalls()) {        // 처음 한 번: '이 출처의 앱 설치' 허용
            p(a).edit().putLong(K_GO, System.currentTimeMillis()).commit();
            message = "열린 화면에서 라포의 앱 설치를 허용한 뒤 돌아와 주세요";
            tell();
            try { a.startActivity(new Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:" + a.getPackageName()))); }
            catch (Exception e) { message = "폰 설정에서 라포의 앱 설치를 허용해 주세요"; tell(); }
            return;
        }
        final Context c = a.getApplicationContext();
        cancel = false;
        percent = 0;
        set(State.DOWNLOADING, "");
        new Thread(() -> {
            String err = null;
            try { download(c, i); }
            catch (Bad e) { err = e.getMessage(); }
            catch (Exception e) { Log.w("Rappo", "내려받지 못했어요: " + e); err = "내려받지 못했어요. 다시 눌러 주세요"; }
            final boolean stop = cancel;
            if (err != null || stop) clean(c);
            final String m = err;
            UI.post(() -> {
                if (stop) { set(State.IDLE, ""); return; }
                if (m != null) { set(State.IDLE, m); return; }
                set(State.READY, "");
                install(c);
            });
        }).start();
    }

    static void stop() { cancel = true; }

    private static class Bad extends Exception { Bad(String m) { super(m); } }

    private static void download(Context c, Info i) throws Exception {
        File f = file(c);
        File dir = f.getParentFile();
        if (!dir.isDirectory() && !dir.mkdirs()) throw new Exception("폴더");
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        HttpURLConnection h = open(i.url);
        long got = 0, all = i.size > 0 ? i.size : h.getContentLengthLong();
        try (InputStream in = h.getInputStream(); OutputStream out = new FileOutputStream(f)) {
            byte[] b = new byte[65536];
            int n;
            while (!cancel && (n = in.read(b)) > 0) {
                out.write(b, 0, n);
                md.update(b, 0, n);
                got += n;
                if (got > MAX) throw new Bad("파일이 너무 커서 멈췄어요");
                final int pc = all > 0 ? (int) Math.min(100, got * 100 / all) : 0;
                if (pc != percent) UI.post(() -> { percent = pc; if (state == State.DOWNLOADING) tell(); });
            }
        } finally { h.disconnect(); }
        if (cancel) return;
        StringBuilder s = new StringBuilder();
        for (byte x : md.digest()) s.append(String.format("%02x", x));
        if (!i.sha.isEmpty() && !i.sha.contentEquals(s)) throw new Bad("받은 파일이 배포한 것과 달라서 지웠어요");
        verify(c, f, i);
    }

    /** 받은 파일이 지금 앱과 같은 키로 서명한, 더 새로운 라포인지 */
    private static void verify(Context c, File f, Info i) throws Bad {
        PackageManager pm = c.getPackageManager();
        int flags = PackageManager.GET_SIGNATURES | (Build.VERSION.SDK_INT >= 28 ? PackageManager.GET_SIGNING_CERTIFICATES : 0);
        PackageInfo n = pm.getPackageArchiveInfo(f.getPath(), flags), me;
        try { me = pm.getPackageInfo(c.getPackageName(), flags); } catch (PackageManager.NameNotFoundException e) { throw new Bad("앱 정보를 못 읽었어요"); }
        if (n == null || !c.getPackageName().equals(n.packageName)) throw new Bad("받은 파일이 라포가 아니라서 지웠어요");
        Set<Signature> a = signers(n), b = signers(me);
        if (a.isEmpty() || !a.equals(b)) throw new Bad("라포의 서명 키가 아니라서 지웠어요");
        if (codeOf(n) != i.code || codeOf(n) <= codeOf(me)) throw new Bad("받은 파일의 버전이 달라서 지웠어요");
    }

    private static Set<Signature> signers(PackageInfo i) {
        Signature[] s = null;
        if (Build.VERSION.SDK_INT >= 28 && i.signingInfo != null) s = i.signingInfo.getApkContentsSigners();
        if (s == null || s.length == 0) s = i.signatures;
        return s == null ? new HashSet<>() : new HashSet<>(Arrays.asList(s));
    }

    // ---------- 설치 ----------
    private static void install(Context ctx) {
        final Context c = ctx.getApplicationContext();
        if (state != State.READY) return;
        set(State.INSTALLING, "");
        new Thread(() -> {
            PackageInstaller pi = c.getPackageManager().getPackageInstaller();
            int id = -1;
            try {
                for (PackageInstaller.SessionInfo o : pi.getMySessions()) try { pi.abandonSession(o.getSessionId()); } catch (Exception ignored) { }
                File f = file(c);
                PackageInstaller.SessionParams sp = new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL);
                sp.setAppPackageName(c.getPackageName());
                sp.setSize(f.length());
                id = pi.createSession(sp);
                try (PackageInstaller.Session s = pi.openSession(id)) {
                    try (InputStream in = new FileInputStream(f); OutputStream out = s.openWrite("rappo.apk", 0, f.length())) {
                        byte[] b = new byte[65536];
                        int n;
                        while ((n = in.read(b)) > 0) out.write(b, 0, n);
                        s.fsync(out);
                    }
                    Intent done = new Intent(c, Done.class).setPackage(c.getPackageName());
                    s.commit(PendingIntent.getBroadcast(c, id, done, PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 31 ? PendingIntent.FLAG_MUTABLE : 0)).getIntentSender());
                }
            } catch (Exception e) {
                Log.w("Rappo", "설치를 시작하지 못했어요: " + e);
                if (id >= 0) try { pi.abandonSession(id); } catch (Exception ignored) { }
                UI.post(() -> { clean(c); set(State.IDLE, "설치를 시작하지 못했어요. 다시 눌러 주세요"); });
            }
        }).start();
    }

    /** 안드로이드 설치기가 알려 주는 결과 (다른 앱은 부를 수 없음: exported=false) */
    public static class Done extends BroadcastReceiver {
        @Override
        public void onReceive(Context c, Intent in) {
            int st = in.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
            if (st == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                Intent ask = in.getParcelableExtra(Intent.EXTRA_INTENT);
                try { c.startActivity(ask.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); if (state == State.INSTALLING) set(State.READY, "설치 화면에서 업데이트를 눌러 주세요"); }
                catch (Exception e) { if (state == State.INSTALLING) set(State.READY, "설치 화면을 열지 못했어요. 다시 눌러 주세요"); }
                return;
            }
            if (st == PackageInstaller.STATUS_SUCCESS || (state != State.READY && state != State.INSTALLING)) return;
            if (st == PackageInstaller.STATUS_FAILURE_ABORTED) { set(State.READY, "설치를 취소했어요"); return; }
            Log.w("Rappo", "설치하지 못했어요: " + st + " " + in.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE));
            clean(c);
            set(State.IDLE, st == PackageInstaller.STATUS_FAILURE_STORAGE ? "폰에 빈 공간이 모자라요" : "설치하지 못했어요. 다시 눌러 주세요");
        }
    }
}
