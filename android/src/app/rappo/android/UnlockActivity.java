package app.rappo.android;

// 맥 잠금 풀기: 지문을 대야만 쓸 수 있는 열쇠(Android Keystore, P-256)로 맥이 준 한 번짜리 숫자에 서명해 보낸다.
// 비밀번호는 폰에 없다 — 맥 앱이 서명을 확인하고 자기 키체인의 비밀번호로 푼다 (app/Unlock.swift).
// 처음 한 번은 등록: 폰과 맥 설정 창의 6자리 코드가 같은지 보고 맥에서 '허용'을 누른다.
import android.app.Activity;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.util.TypedValue;
import android.view.Gravity;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import org.json.JSONObject;

import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.Signature;
import java.security.spec.ECGenParameterSpec;
import java.util.Locale;

public class UnlockActivity extends Activity {
    static final String ALIAS = "rappo-unlock";
    TextView title, msg;
    Button again;
    CancellationSignal cancel;

    int dp(float v) { return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics())); }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20), dp(18), dp(20), dp(12));
        GradientDrawable g = new GradientDrawable();
        g.setColor(MainActivity.BG); g.setStroke(dp(1), MainActivity.LINE); g.setCornerRadius(dp(18));
        box.setBackground(g);
        title = new TextView(this);
        title.setTextSize(16); title.setTextColor(MainActivity.FG);
        msg = new TextView(this);
        msg.setTextSize(14); msg.setTextColor(0xFFC9C9D2); msg.setPadding(0, dp(8), 0, dp(10)); msg.setMinWidth(dp(260));
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.END);
        again = new Button(this, null, android.R.attr.borderlessButtonStyle);
        again.setText("다시"); again.setOnClickListener(v -> start());
        Button close = new Button(this, null, android.R.attr.borderlessButtonStyle);
        close.setText("닫기"); close.setOnClickListener(v -> finish());
        row.addView(again); row.addView(close);
        box.addView(title); box.addView(msg); box.addView(row);
        setContentView(box);
        if (getWindow() != null) getWindow().setBackgroundDrawableResource(android.R.color.transparent);
        if (Build.VERSION.SDK_INT < 30) { say("맥 잠금 풀기", "안드로이드 11 이상에서만 쓸 수 있어요", false); return; }
        if (getSystemService(BiometricManager.class).canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) != BiometricManager.BIOMETRIC_SUCCESS) {
            say("맥 잠금 풀기", "폰 설정에서 지문을 먼저 등록해 주세요", false);
            return;
        }
        setFinishOnTouchOutside(false);                    // 지문을 댄 뒤 기다리는 동안 바깥을 스쳐 닫히지 않게
        getWindow().addFlags(android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        title.post(this::start);
    }

    @Override
    protected void onDestroy() {
        round++;
        if (cancel != null) cancel.cancel();
        super.onDestroy();
    }

    void say(String t, String m, boolean retry) {
        runOnUiThread(() -> {
            if (isFinishing()) return;
            title.setText(t); msg.setText(m);
            again.setVisibility(retry ? android.view.View.VISIBLE : android.view.View.GONE);
        });
    }

    static KeyStore store() throws Exception { KeyStore k = KeyStore.getInstance("AndroidKeyStore"); k.load(null); return k; }

    /** 이 폰의 공개 열쇠 (없으면 새로). 개인 열쇠는 폰 밖으로 나갈 수 없고 쓸 때마다 지문이 필요하다. */
    static byte[] pub() throws Exception {
        KeyStore k = store();
        if (!k.containsAlias(ALIAS)) {
            KeyPairGenerator g = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");
            g.initialize(new KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                    .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
                    .setDigests(KeyProperties.DIGEST_SHA256)
                    .setUserAuthenticationRequired(true)
                    .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
                    .setInvalidatedByBiometricEnrollment(true)          // 지문을 새로 넣으면 다시 등록
                    .build());
            g.generateKeyPair();
            k = store();
        }
        return k.getCertificate(ALIAS).getPublicKey().getEncoded();
    }

    static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for (byte x : b) s.append(String.format(Locale.ROOT, "%02x", x)); return s.toString(); }

    static String code(byte[] hash) {
        long n = ((hash[0] & 255L) << 24 | (hash[1] & 255L) << 16 | (hash[2] & 255L) << 8 | (hash[3] & 255L)) % 1_000_000L;
        String s = String.format(Locale.ROOT, "%06d", n);
        return s.substring(0, 3) + " " + s.substring(3);
    }

    JSONObject send(JSONObject body) throws Exception { return Net.post(this, Net.base(this), "/api/mac", body); }

    /** 맥에 닿는지 보고, 자고 있으면 NAS 로 깨운 뒤 켜질 때까지(최대 1분 남짓) 기다린다. */
    boolean reach() {
        Net.forget();                                      // 1분 동안 기억한 주소는 맥이 잠들기 전 것일 수 있다
        try { Net.base(this); return true; } catch (Net.Fail f) {
            if (MainActivity.wakeList(this).isEmpty()) { say("맥 잠금 풀기", "맥에 닿지 않아요", true); return false; }
        }
        say("맥 깨우는 중", "30초쯤 걸려요. 깨어나면 바로 지문을 물어봐요.", false);
        String err = MainActivity.wakeNow(this);
        if (err != null) { say("맥을 깨우지 못했어요", err, true); return false; }
        sendBroadcast(new android.content.Intent(this, Widgets.Mac.class).setAction(Widgets.ACT_WAKE));      // 위젯도 '깨우는 중'으로
        long until = System.currentTimeMillis() + 75_000;
        while (System.currentTimeMillis() < until && !isFinishing()) {
            try { Net.base(this); return true; } catch (Net.Fail ignored) { }
            try { Thread.sleep(1500); } catch (InterruptedException e) { return false; }
        }
        say("맥이 아직 안 깼어요", "조금 뒤 '다시'를 눌러 주세요.", true);
        return false;
    }

    // ---- 등록한 폰: 누르는 즉시 지문 → 맥은 켜지는 대로 잠금 풀기 ----
    // 지문으로 풀린 서명 도구(Signature)를 들고 기다리다가, 맥이 닿으면 그때 받은 한 번짜리 숫자에 서명한다 (맥이 하는 확인은 그대로).
    volatile int round;                                    // '다시'를 누르거나 닫으면 앞의 기다림은 그만
    private Signature ready;                               // 지문까지 확인된 서명 도구
    private boolean up;                                    // 맥에 닿음

    void start() { if (Widgets.unlockReady(this)) fast(); else begin(); }

    void fast() {
        final int me = ++round;
        synchronized (this) { ready = null; up = false; }
        final Signature s;
        final String key;
        try {
            if (!store().containsAlias(ALIAS)) { begin(); return; }
            key = hex(MessageDigest.getInstance("SHA-256").digest(pub()));
            s = Signature.getInstance("SHA256withECDSA");
            s.initSign((PrivateKey) store().getKey(ALIAS, null));
        } catch (Exception e) { begin(); return; }          // 지문이 바뀜 등 → 등록부터
        say("맥 잠금 풀기", "지문을 대면 맥이 켜지는 대로 잠금을 풀어요.", false);
        new Thread(() -> waitMac(me, key)).start();
        cancel = new CancellationSignal();
        prompt("맥을 깨우고 있어요 — 지문을 대면 켜지는 대로 잠금을 풀어요", s, g -> {
            if (me != round) return;
            boolean go;
            synchronized (this) { ready = g; go = up; }
            if (go) unlockNow(me, key); else say("지문을 확인했어요", "맥이 켜지는 대로 잠금을 풀어요… 30초쯤 걸려요.", false);
        });
    }

    /** 깨우기 신호를 바로 보내고, 맥에 닿을 때까지 모든 주소로 찾는다 (최대 2분). */
    void waitMac(int me, String key) {
        long t0 = System.currentTimeMillis(), sent = 0;
        boolean nas = !MainActivity.wakeList(this).isEmpty(), told = false;
        Net.forget();
        while (me == round && !isFinishing() && System.currentTimeMillis() - t0 < 120_000) {
            if (nas && System.currentTimeMillis() - sent > 25_000) {      // 신호를 놓쳤을 수 있어 25초마다 다시
                boolean first = sent == 0;
                sent = System.currentTimeMillis();
                new Thread(() -> {
                    String err = MainActivity.wakeNow(this);
                    android.util.Log.i("Rappo", "깨우기 신호 " + (err == null ? "보냄" : "실패"));
                    if (err != null && first && me == round) runOnUiThread(() -> msg.setText(err));
                }).start();
            }
            try {
                String b = Net.base(this);
                android.util.Log.i("Rappo", "맥에 닿음 " + (System.currentTimeMillis() - t0) + "ms · 길 " + Net.routes(this).indexOf(b));
                boolean go;
                synchronized (this) { up = true; go = ready != null; }
                if (me == round && go) unlockNow(me, key);
                return;
            } catch (Net.Fail f) {
                if (!told) { told = true; sendBroadcast(new android.content.Intent(this, Widgets.Mac.class).setAction(Widgets.ACT_WAKE)); }   // 위젯도 '깨우는 중'으로
            }
            try { Thread.sleep(700); } catch (InterruptedException e) { return; }
        }
        if (me == round) { if (cancel != null) cancel.cancel(); say("맥에 닿지 않아요", "맥이 아직 안 켜졌거나 폰의 Tailscale 이 꺼져 있어요. 조금 뒤 '다시'를 눌러 주세요.", true); }
    }

    /** 지문도 맥도 준비됨 → 숫자를 받아 서명해 보낸다. */
    void unlockNow(int me, String key) {
        final Signature s;
        synchronized (this) { s = ready; ready = null; }
        if (s == null) return;                             // 이미 다른 쪽이 시작함
        say("맥 잠금 풀기", "맥이 켜졌어요. 잠금을 푸는 중이에요…", false);
        new Thread(() -> {
            long until = System.currentTimeMillis() + 25_000;
            while (me == round && !isFinishing()) {
                try {
                    JSONObject r = send(new JSONObject().put("op", "unlockBegin").put("key", key));
                    String m = r.optString("msg");
                    if (r.optBoolean("ok") && m.matches("[0-9a-f]{64}")) { known(true); finishUnlock(s, key, m); return; }
                    if (r.optBoolean("queued") && System.currentTimeMillis() < until) continue;      // 막 깬 맥이 늦게 답함
                    if ("NEED_ENROLL".equals(m)) { known(false); runOnUiThread(this::begin); return; }
                    boolean open = m.contains("이미 잠금이 풀려");
                    say(open ? "맥이 켜져 있어요" : "맥 잠금 풀기", m, !open);
                    Widgets.refreshOne(this, Widgets.Mac.class);
                    if (open) runOnUiThread(() -> title.postDelayed(this::finish, 2000));
                    return;
                } catch (Exception e) {
                    boolean gone = !(e instanceof Net.Fail) || ((Net.Fail) e).code == 0 || ((Net.Fail) e).code == 503;
                    if (!gone || System.currentTimeMillis() > until) {
                        say("맥 잠금 풀기", e instanceof Net.Fail && ((Net.Fail) e).code == 403 ? "관리자 계정만 할 수 있어요" : e instanceof Net.Fail ? e.getMessage() : "맥에 닿지 않아요 — 다시 눌러 주세요", true);
                        return;
                    }
                    try { Thread.sleep(800); } catch (InterruptedException x) { return; }
                }
            }
        }).start();
    }

    void known(boolean on) { Widgets.wp(this).edit().putBoolean("unlockKnown", on).apply(); }

    void begin() {
        say("맥 잠금 풀기", "맥에 물어보는 중…", false);
        new Thread(() -> {
            try {
                if (!reach()) return;
                byte[] pub = pub();
                byte[] hash = MessageDigest.getInstance("SHA-256").digest(pub);
                Signature s = Signature.getInstance("SHA256withECDSA");
                try { s.initSign((PrivateKey) store().getKey(ALIAS, null)); }
                catch (KeyPermanentlyInvalidatedException e) {           // 지문이 바뀜 → 새 열쇠로 다시 등록
                    store().deleteEntry(ALIAS);
                    pub = pub();
                    hash = MessageDigest.getInstance("SHA-256").digest(pub);
                    s.initSign((PrivateKey) store().getKey(ALIAS, null));
                }
                String key = hex(hash);
                JSONObject r = send(new JSONObject().put("op", "unlockBegin").put("key", key));
                String m = r.optString("msg");
                if (r.optBoolean("ok") && m.matches("[0-9a-f]{64}")) { known(true); runOnUiThread(() -> ask(s, key, m)); return; }
                if (m.contains("이미 잠금이 풀려")) {
                    say("맥이 켜져 있어요", m, false);
                    Widgets.refreshOne(this, Widgets.Mac.class);
                    runOnUiThread(() -> title.postDelayed(this::finish, 2000));
                    return;
                }
                known(false);
                if (!"NEED_ENROLL".equals(m)) { say("맥 잠금 풀기", r.optBoolean("queued") ? "맥이 늦게 답했어요 — 다시 눌러 주세요" : m, true); return; }
                r = send(new JSONObject().put("op", "unlockEnroll").put("pub", Base64.encodeToString(pub, Base64.NO_WRAP)).put("name", Build.MODEL));
                if (r.optBoolean("ok")) say("이 폰 등록 · " + code(hash), "맥에서 라포 설정 › 기본 › 등록한 폰에 같은 코드가 보이면 '허용'을 눌러 주세요. 그다음부터 지문으로 풀 수 있어요.", true);
                else say("이 폰 등록", r.optString("msg"), true);
            } catch (Net.Fail f) {
                say("맥 잠금 풀기", f.code == 403 ? "관리자 계정만 할 수 있어요" : f.code == 0 ? "맥에 닿지 않아요 — 먼저 맥을 깨워 주세요" : f.getMessage(), true);
            } catch (Exception e) {
                android.util.Log.w("Rappo", "잠금 풀기: " + e);
                say("맥 잠금 풀기", "하지 못했어요 — 다시 눌러 주세요", true);
            }
        }).start();
    }

    void ask(Signature s, String key, String nonce) {
        if (isFinishing()) return;
        cancel = new CancellationSignal();
        prompt("지문을 대면 메인 맥의 잠금 화면을 풀어요", s, g -> finishUnlock(g, key, nonce));
    }

    void prompt(String sub, Signature s, java.util.function.Consumer<Signature> ok) {
        new BiometricPrompt.Builder(this).setTitle("맥 잠금 풀기").setSubtitle(sub)
                .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
                .setNegativeButton("취소", getMainExecutor(), (d, w) -> finish())
                .build()
                .authenticate(new BiometricPrompt.CryptoObject(s), cancel, getMainExecutor(), new BiometricPrompt.AuthenticationCallback() {
                    @Override public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult r) { ok.accept(r.getCryptoObject().getSignature()); }
                    @Override public void onAuthenticationError(int c, CharSequence m) { if (c != BiometricPrompt.BIOMETRIC_ERROR_CANCELED) { round++; say("지문을 확인하지 못했어요", m + "\n맥은 깨우고 있어요. 잠금까지 풀려면 '다시'를 눌러 주세요.", true); } }
                });
    }

    void finishUnlock(Signature s, String key, String nonce) {
        say("맥 잠금 풀기", "잠금을 푸는 중이에요…", false);
        new Thread(() -> {
            String sig;
            try {
                s.update(("rappo-unlock:" + nonce).getBytes("UTF-8"));
                sig = Base64.encodeToString(s.sign(), Base64.NO_WRAP);
            } catch (Exception e) {                        // 오래 기다려 지문 확인이 풀림 → 이번엔 맥이 켜져 있으니 한 번만 더
                android.util.Log.w("Rappo", "서명 다시: " + e);
                runOnUiThread(this::begin);
                return;
            }
            try {
                JSONObject r = send(new JSONObject().put("op", "unlock").put("key", key).put("sig", sig));
                String m = r.optString("msg");
                boolean ok = r.optBoolean("ok");
                for (int i = 0; ok && i < 14; i++) {                    // 맥이 다 풀었는지 (최대 20초쯤)
                    Thread.sleep(1200);
                    JSONObject st;
                    try { st = Net.get(this, Net.base(this), "/api/mac"); } catch (Exception e) { if (i < 12) continue; throw e; }
                    Net.learn(this, st);
                    if (st.optBoolean("unlockBusy")) continue;
                    ok = !st.optBoolean("locked", true);
                    m = ok ? "맥 잠금을 풀었어요" : st.optString("unlockMsg");
                    break;
                }
                say("맥 잠금 풀기", m.isEmpty() ? "풀렸는지 확인하지 못했어요" : m, !ok);
                Widgets.refreshOne(this, Widgets.Mac.class);
                if (ok) runOnUiThread(() -> title.postDelayed(this::finish, 1500));
            } catch (Exception e) {
                say("맥 잠금 풀기", e instanceof Net.Fail ? e.getMessage() : "하지 못했어요 — 다시 눌러 주세요", true);
            }
        }).start();
    }
}
