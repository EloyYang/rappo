package app.rappo.android;

// 폰 오프라인 라포 (설정, 기본 꺼짐).
// 메인 맥에 닿지 않을 때, NAS 동기화 앱이 폰에 맞춰 두는 옵시디언 볼트 폴더로 라포를 이 폰 안에서 띄운다.
// 서버(PyService)는 앱 화면을 보고 있는 동안만 켜 두고, 앱을 떠나 3분이 지나거나 메인 맥에 다시 닿으면 끈다.
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Build;
import android.os.Environment;

import java.io.File;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.SecureRandom;

public final class Offline {
    private Offline() {}

    static final int PORT = 8793;
    static final String BASE = "http://127.0.0.1:" + PORT;
    static final String DEFAULT_VAULT = "/storage/emulated/0/obsidian";
    static final String K_ON = "offline_on", K_VAULT = "offline_vault", K_KEY = "offline_key";

    static SharedPreferences p(Context c) { return c.getSharedPreferences(MainActivity.PREFS, Context.MODE_PRIVATE); }

    static boolean on(Context c) { return p(c).getBoolean(K_ON, false); }
    static void setOn(Context c, boolean v) { p(c).edit().putBoolean(K_ON, v).apply(); if (!v) stop(c); }
    static String vault(Context c) { return p(c).getString(K_VAULT, DEFAULT_VAULT); }
    static void setVault(Context c, String v) { p(c).edit().putString(K_VAULT, v.trim()).apply(); stop(c); }

    /** 폴더를 읽고 쓸 권한 ('모든 파일 접근') */
    static boolean access() { return Build.VERSION.SDK_INT < 30 || Environment.isExternalStorageManager(); }

    /** 고른 폴더가 옵시디언 볼트인지 (.obsidian 이 있어야) */
    static boolean isVault(String v) { return v != null && !v.isEmpty() && new File(v, ".obsidian").isDirectory(); }

    static boolean ready(Context c) { return on(c) && access() && isVault(vault(c)); }

    /** 설정 화면에 보일 지금 상태 */
    static String status(Context c) {
        if (!access()) return "파일 접근 권한이 필요해요";
        String v = vault(c);
        if (!new File(v).isDirectory()) return "폴더가 없어요";
        if (!isVault(v)) return "옵시디언 볼트가 아니에요 (.obsidian 이 없어요)";
        return "준비됐어요";
    }

    /** 서버를 켤 때마다 바꾸는 열쇠 — 같은 폰의 다른 앱이 127.0.0.1 로 들어와 노트를 읽지 못하게 */
    static String key(Context c) {
        String k = p(c).getString(K_KEY, null);
        if (k == null) {
            byte[] b = new byte[24];
            new SecureRandom().nextBytes(b);
            StringBuilder s = new StringBuilder();
            for (byte x : b) s.append(String.format("%02x", x));
            k = s.toString();
            p(c).edit().putString(K_KEY, k).commit();
        }
        return k;
    }

    /** 켜져서 대답하는지 (/api/where 가 offline 이라고 하는지) */
    static boolean alive() {
        HttpURLConnection h = null;
        try {
            h = (HttpURLConnection) new URL(BASE + "/api/where").openConnection();
            h.setConnectTimeout(500);
            h.setReadTimeout(1500);
            return h.getResponseCode() == 200;
        } catch (Exception e) {
            return false;
        } finally {
            if (h != null) h.disconnect();
        }
    }

    /** 서버를 켜고 대답할 때까지 기다린다 (처음엔 Python 을 푸느라 30초쯤). 화면 스레드에서 부르지 말 것. */
    static boolean start(Context c) {
        if (alive()) return true;
        Intent i = new Intent(c, PyService.class).putExtra("key", key(c)).putExtra("vault", vault(c))
                .putExtra("user", p(c).getString("offline_user", ""))
                .putExtra("wake", String.join(",", MainActivity.wakeList(c)));
        try { c.startService(i); } catch (Exception e) { return false; }
        long until = System.currentTimeMillis() + 90_000;
        while (System.currentTimeMillis() < until) {
            if (alive()) return true;
            try { Thread.sleep(400); } catch (InterruptedException e) { return false; }
        }
        return false;
    }

    /** 서버를 끈다 — :py 프로세스째 내려서 메모리를 돌려준다. 다음에 켤 때는 새 열쇠. */
    static void stop(Context c) {
        try { c.stopService(new Intent(c, PyService.class)); } catch (Exception ignored) { }
        p(c).edit().remove(K_KEY).apply();
    }
}
