package app.rappo.android;

// 라포 홈 화면 위젯 5종: 빠른 추가 · 오늘 · 메인 맥 · 라포 홈 · PARA.
// - 30분마다(안드로이드 최소 주기), 앱을 닫을 때, ↻ 를 누를 때 메인 맥에서 새로 받아 그린다.
// - 연결이 안 되면 마지막으로 받은 내용을 '연결 안 됨'과 함께 보여 준다.
// - 배경 투명도·색은 위젯마다 (WidgetConfigActivity). 투명에 가까우면 바탕화면 밝기에 맞춰 글자색을 고른다.
import android.app.PendingIntent;
import android.app.WallpaperColors;
import android.app.WallpaperManager;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.view.View;
import android.widget.RemoteViews;

import org.json.JSONArray;
import org.json.JSONObject;

import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

public final class Widgets {
    private Widgets() {}

    static final String ACT_REFRESH = "app.rappo.android.widget.REFRESH";
    static final String ACT_DONE = "app.rappo.android.widget.DONE";
    static final String ACT_MAC = "app.rappo.android.widget.MAC";
    static final String ACT_CHECK = "app.rappo.android.widget.CHECK";       // 정리 위젯 오른쪽 위 ↻: 상태만 새로 (정리·깨우기는 안 함)
    static final String ACT_RETRY = "app.rappo.android.widget.RETRY";
    static final String ACT_ARM = "app.rappo.android.widget.ARM";      // 잠자기를 한 번 누름: 5초 동안 한 번 더 누르면 '잠자기'로
    static final String ACT_WAKE = "app.rappo.android.widget.WAKE";    // 잠든 메인 맥을 NAS 로 깨우기
    static final String WPREFS = "rappo-widgets";

    public static class Quick extends Base { String kind() { return "quick"; } }
    public static class Today extends Base { String kind() { return "today"; } }
    public static class Mac extends Base { String kind() { return "mac"; } }
    public static class Home extends Base { String kind() { return "home"; } }
    public static class Para extends Base { String kind() { return "para"; } }

    static final Class<?>[] ALL = {Quick.class, Today.class, Mac.class, Home.class, Para.class};

    static SharedPreferences wp(Context c) { return c.getSharedPreferences(WPREFS, Context.MODE_PRIVATE); }

    /** 이 폰에서 맥 잠금 풀기를 쓰는 중인지 → '맥 깨우기'가 지문 확인까지 이어진다. */
    static boolean unlockReady(Context c) {
        if (wp(c).getBoolean("unlockKnown", false)) return true;
        try { return new JSONObject(wp(c).getString("cache_mac", "{}")).optBoolean("unlockReady"); } catch (Exception e) { return false; }
    }

    /** 모든 위젯을 새로 (앱을 닫을 때 · 할 일을 체크한 뒤). */
    static void refreshAll(Context c) {
        for (Class<?> k : ALL) {
            Intent i = new Intent(c, k).setAction(ACT_REFRESH);
            c.sendBroadcast(i);
        }
    }

    static void refreshOne(Context c, Class<?> k) { c.sendBroadcast(new Intent(c, k).setAction(ACT_REFRESH)); }

    public abstract static class Base extends AppWidgetProvider {
        abstract String kind();

        @Override
        public void onUpdate(Context c, AppWidgetManager m, int[] ids) { refresh(c, m, ids); }

        @Override
        public void onDeleted(Context c, int[] ids) {
            SharedPreferences.Editor e = wp(c).edit();
            for (int id : ids) e.remove("a" + id).remove("t" + id);
            e.apply();
        }

        @Override
        public void onReceive(Context c, Intent in) {
            super.onReceive(c, in);
            String a = in.getAction();
            if (a == null) return;
            AppWidgetManager m = AppWidgetManager.getInstance(c);
            int[] ids = m.getAppWidgetIds(new ComponentName(c, getClass()));
            if (Intent.ACTION_MY_PACKAGE_REPLACED.equals(a)) {      // 앱을 새로 설치함: 예전 모양으로 남지 않게 모두 다시 그린다
                refreshAll(c);
            } else if (ACT_REFRESH.equals(a)) {
                if (ids.length > 0) refresh(c, m, ids);
            } else if (ACT_CHECK.equals(a)) {
                long now = System.currentTimeMillis();
                if (now - wp(c).getLong("macCheckAt", 0) < 8_000 && wp(c).getBoolean("macChecking", false)) return;    // 받는 중에 또 누름
                wp(c).edit().putLong("macCheckAt", now).putBoolean("macChecking", true).remove("macMsg").apply();
                if (wp(c).getBoolean("macLost", false)) Net.forget();          // 지난번에 닿지 않았으면 주소를 처음부터 다시 찾는다
                showCached(c, m, ids, wp(c).getBoolean("macLost", false) ? "확인 중…" : null);
                if (ids.length > 0) refresh(c, m, ids);
            } else if (ACT_RETRY.equals(a)) {          // 정리 위젯 '다시 연결': 바로 '확인 중…'으로 바꾸고, 주소를 처음부터 다시 찾는다
                wp(c).edit().putLong("macRetryAt", System.currentTimeMillis()).apply();
                Net.forget();
                if (ids.length > 0) refresh(c, m, ids);
            } else if (ACT_ARM.equals(a)) {          // 5초 안에 한 번 더 누르면 잠자기, 아니면 그대로
                wp(c).edit().putLong("sleepArmAt", System.currentTimeMillis()).apply();
                showCached(c, m, ids, null);
                // goAsync 로 붙잡지 않는다 — 끝날 때까지 다음 누름('잠자기')이 줄을 서서 5초 늦게 닿는다
                final Context app = c.getApplicationContext();
                new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(() -> {
                    if (System.currentTimeMillis() - wp(app).getLong("sleepArmAt", 0) >= 5000) showCached(app, m, ids, null);
                }, 5200);
            } else if (ACT_WAKE.equals(a)) {         // NAS 에 깨우기 신호 → 25초마다 다섯 번 다시 찾아본다
                wp(c).edit().putLong("wakeAt", System.currentTimeMillis()).remove("macMsg").apply();
                showCached(c, m, ids, "연결 안 됨");
                PendingResult pr = goAsync();
                new Thread(() -> {
                    String fail = MainActivity.wakeNow(c);
                    if (fail != null) wp(c).edit().remove("wakeAt").putString("macMsg", fail).putLong("macMsgAt", System.currentTimeMillis()).apply();
                    else {
                        android.app.AlarmManager am = (android.app.AlarmManager) c.getSystemService(Context.ALARM_SERVICE);
                        for (int i = 1; i <= 5; i++) {
                            PendingIntent pi = PendingIntent.getBroadcast(c, 9100 + i, new Intent(c, Mac.class).setAction(ACT_REFRESH)
                                    .setData(Uri.parse("rappo://wake/" + i)), PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
                            if (am != null) am.set(android.app.AlarmManager.ELAPSED_REALTIME, android.os.SystemClock.elapsedRealtime() + i * 25_000L, pi);
                        }
                    }
                    showCached(c, m, ids, "연결 안 됨");
                    pr.finish();
                }).start();
            } else if (ACT_DONE.equals(a)) {
                String key = in.getStringExtra("key");
                if (key == null) return;
                // 바로 '완료'로 보이게 해 두고 서버에 보낸다
                PendingResult pr = goAsync();
                new Thread(() -> {
                    try {
                        String b = Net.base(c);
                        Net.post(c, b, "/api/tasks/" + Uri.encode(key), new JSONObject().put("status", "x"));
                    } catch (Exception ignored) { }
                    refreshAll(c);
                    pr.finish();
                }).start();
            } else if (ACT_MAC.equals(a)) {          // 정리 위젯 버튼: 지금 정리 · 녹취만 · 화면 끄기 · 잠 안 자기 · 잠자기
                String op = in.getStringExtra("op");
                if (op == null) return;
                if (op.startsWith("awake")) {        // 누르자마자 색을 바꿔 둔다 — 맥의 답은 몇 초 걸리고, 안 됐으면 곧 새로 받아 되돌아간다
                    try {
                        JSONObject d = new JSONObject(wp(c).getString("cache_mac", "{}")).put("keepAwake", op.equals("awakeOn"));
                        wp(c).edit().putString("cache_mac", d.toString()).remove("macMsg").apply();
                    } catch (Exception ignored) { }
                    showCached(c, m, ids, null);
                }
                if (op.equals("sleep")) {            // 잠자기는 한 번만: 누르자마자 버튼을 되돌리고, 15초 안에 다시 눌러도 보내지 않는다
                    long now = System.currentTimeMillis();
                    if (now - wp(c).getLong("sleepSentAt", 0) < 15_000) return;
                    wp(c).edit().putLong("sleepSentAt", now).remove("sleepArmAt").putString("macMsg", "잠자기를 보내는 중…").putLong("macMsgAt", now).apply();
                    showCached(c, m, ids, null);
                }
                PendingResult pr = goAsync();
                new Thread(() -> {
                    String msg;
                    try {
                        String b = Net.base(c);
                        JSONObject body = new JSONObject();
                        if (op.equals("sleep")) wp(c).edit().remove("sleepArmAt").apply();
                        if (op.startsWith("awake")) body.put("op", "keepAwake").put("on", op.equals("awakeOn"));
                        else body.put("op", op);
                        JSONObject r = Net.post(c, b, "/api/mac", body);
                        if (op.equals("sleep")) wp(c).edit().putLong("sleptAt", System.currentTimeMillis()).remove("wakeAt").apply();
                        msg = op.startsWith("awake") && r.optBoolean("ok") ? (op.equals("awakeOn") ? "잠 안 자기를 켰어요" : "잠 안 자기를 껐어요") : r.optString("msg", op.equals("displayOff") ? "화면을 껐어요" : op.startsWith("awake") ? (op.equals("awakeOn") ? "잠들지 않게 했어요" : "잠들 수 있게 했어요") : "보냈어요");
                    } catch (Net.Fail f) {
                        msg = f.code == 403 ? "관리자 계정만 할 수 있어요" : f.getMessage();
                    } catch (Exception e) {
                        msg = "보내지 못했어요";
                    }
                    wp(c).edit().putString("macMsg", msg).putLong("macMsgAt", System.currentTimeMillis()).apply();
                    refreshOne(c, Mac.class);
                    try { Thread.sleep(op.equals("sleep") ? 6000 : 3500); } catch (InterruptedException ignored) { }   // 맥 앱이 상태를 다시 쓴 뒤(잠자기는 잠든 뒤) 한 번 더
                    refreshOne(c, Mac.class);
                    pr.finish();
                }).start();
            }
        }

        void refresh(Context c, AppWidgetManager m, int[] ids) {
            if (kind().equals("quick")) {             // 빠른 추가: 받을 데이터 없음
                for (int id : ids) m.updateAppWidget(id, Render.quickViews(c, id));
                return;
            }
            if (kind().equals("mac") && wp(c).getLong("macRetryAt", 0) > 0) {      // 받는 동안 '확인 중…'
                JSONObject old;
                try { old = new JSONObject(wp(c).getString("cache_mac", "{}")); } catch (Exception e) { old = new JSONObject(); }
                for (int id : ids) {
                    try { m.updateAppWidget(id, Render.build(c, "mac", id, old, "확인 중…")); } catch (Exception ignored) { }
                }
            }
            PendingResult pr = goAsync();
            final String k = kind();
            // 받는 일은 따로: 안드로이드는 위젯 새로 고침이 10초를 넘기면 '응답 없음'을 띄우니, 8초가 지나면
            // 마지막 내용으로 먼저 마치고, 늦게라도 받으면 그때 위젯을 바꾼다.
            final Object lock = new Object();
            final boolean[] shown = {false};
            new Thread(() -> {
                JSONObject data = null;
                String err = null;
                try {
                    data = fetch(c, k);
                    wp(c).edit().putString("cache_" + k, data.toString()).putLong("at_" + k, System.currentTimeMillis()).apply();
                } catch (Net.Fail f) {
                    err = f.getMessage();
                } catch (Exception e) {
                    err = "연결 안 됨";
                }
                boolean late;
                synchronized (lock) { late = shown[0]; shown[0] = true; lock.notifyAll(); }
                if (late && data == null) return;            // 늦은 데다 못 받음: 이미 마지막 내용을 보이고 있다
                show(c, m, ids, k, data, err);
                if (!late) pr.finish();
            }, "rappo-widget-" + k).start();
            new Thread(() -> {
                synchronized (lock) {
                    long until = System.currentTimeMillis() + 8000;
                    while (!shown[0] && System.currentTimeMillis() < until) {
                        try { lock.wait(Math.max(1, until - System.currentTimeMillis())); } catch (InterruptedException e) { break; }
                    }
                    if (shown[0]) return;
                    shown[0] = true;
                }
                show(c, m, ids, k, null, "응답이 늦어요");
                pr.finish();
            }, "rappo-widget-wait").start();
        }

        /** 서버에 묻지 않고 마지막 내용으로 바로 다시 그린다 (정리 위젯 버튼을 누른 즉시). */
        void showCached(Context c, AppWidgetManager m, int[] ids, String err) {
            JSONObject d;
            try { d = new JSONObject(wp(c).getString("cache_mac", "{}")); } catch (Exception e) { d = new JSONObject(); }
            for (int id : ids) {
                try { m.updateAppWidget(id, Render.build(c, "mac", id, d, err)); } catch (Exception ignored) { }
            }
        }

        void show(Context c, AppWidgetManager m, int[] ids, String k, JSONObject data, String err) {
            if (data == null) {
                try { data = new JSONObject(wp(c).getString("cache_" + k, "{}")); } catch (Exception e) { data = new JSONObject(); }
            }
            if (k.equals("mac")) {
                SharedPreferences.Editor e = wp(c).edit().remove("macRetryAt").putBoolean("macLost", err != null);
                if (wp(c).getBoolean("macChecking", false)) {                    // ↻ 를 눌러 받은 것: 확인한 시각을 1분 동안
                    e.remove("macChecking");
                    if (err == null) e.putString("macMsg", Render.hm(System.currentTimeMillis() / 1000.0) + " 상태 확인함").putLong("macMsgAt", System.currentTimeMillis());
                }
                e.apply();
            }
            for (int id : ids) {
                try { m.updateAppWidget(id, Render.build(c, k, id, data, err)); } catch (Exception ignored) { }
            }
            if (Build.VERSION.SDK_INT < 31 && (k.equals("today") || k.equals("para")))
                m.notifyAppWidgetViewDataChanged(ids, R.id.list);
        }
    }

    /** 위젯마다 필요한 것만 받아 작게 묶는다. */
    static JSONObject fetch(Context c, String kind) throws Exception {
        String b = Net.base(c);
        JSONObject out = new JSONObject();
        switch (kind) {
            case "today": {                       // 캘린더 일정만 (시각 순) + 확인할 메일 수 — 할 일은 라포 홈 위젯에
                JSONObject h = Net.get(c, b, "/api/home");
                out.put("label", h.optString("label"));
                out.put("today", h.optString("today"));
                out.put("mailCount", h.optInt("mailCount"));
                java.util.List<JSONObject> ev = new java.util.ArrayList<>();
                JSONArray it = h.optJSONArray("todayItems");
                if (it != null) for (int i = 0; i < it.length(); i++) {
                    JSONObject x = it.optJSONObject(i);
                    if (x != null && "cal".equals(x.optString("type"))) ev.add(x);
                }
                ev.sort((x, y) -> x.optString("time").compareTo(y.optString("time")));   // 하루 종일("") 먼저, 그다음 시각 순
                JSONArray evs = new JSONArray();
                for (int i = 0; i < Math.min(WidgetList.MAX, ev.size()); i++)
                    evs.put(new JSONObject().put("time", ev.get(i).optString("time")).put("text", ev.get(i).optString("text")));
                out.put("events", evs);
                out.put("eventCount", ev.size());
                JSONArray tm = h.optJSONArray("tomorrowItems"), tms = new JSONArray();     // 내일 일정 (서버가 시각 순으로)
                if (tm != null) for (int i = 0; i < tm.length() && tms.length() < WidgetList.MAX; i++) {
                    JSONObject x = tm.optJSONObject(i);
                    if (x != null) tms.put(new JSONObject().put("time", x.optString("time")).put("text", x.optString("text")));
                }
                if (h.has("tomorrow")) { out.put("tomorrow", h.optString("tomorrow")); out.put("tomorrowEvents", tms); }
                break;
            }
            case "home": {                        // 할 일 (지남 → 오늘 → 마감 순) + 최근 연락
                JSONObject h = Net.get(c, b, "/api/home");
                String today = h.optString("today");
                out.put("today", today);
                JSONArray ts = Net.get(c, b, "/api/tasks").optJSONArray("items");
                java.util.List<JSONObject> l = new java.util.ArrayList<>();
                int late = 0, now = 0;
                if (ts != null) for (int i = 0; i < ts.length(); i++) {
                    JSONObject x = ts.getJSONObject(i);
                    if (!" ".equals(x.optString("status"))) continue;
                    l.add(x);
                    String du = x.optString("due");
                    if (!du.isEmpty() && du.compareTo(today) < 0) late++;
                    else if (du.equals(today)) now++;
                }
                l.sort((x, y) -> {
                    String a = x.optString("due"), d = y.optString("due");
                    if (a.isEmpty() != d.isEmpty()) return a.isEmpty() ? 1 : -1;
                    int k = a.compareTo(d);
                    return k != 0 ? k : x.optString("time").compareTo(y.optString("time"));
                });
                JSONArray open = new JSONArray();
                for (int i = 0; i < Math.min(4, l.size()); i++) {
                    JSONObject x = l.get(i);
                    open.put(new JSONObject().put("key", x.optString("key")).put("text", x.optString("text")).put("due", x.optString("due")));
                }
                out.put("open", open);
                out.put("counts", new JSONObject().put("open", l.size()).put("late", late).put("today", now));
                JSONArray rc = h.optJSONArray("recent"), people = new JSONArray();
                java.util.Set<String> seen = new java.util.HashSet<>();
                if (rc != null) for (int i = 0; i < rc.length() && people.length() < 2; i++) {
                    JSONObject x = rc.getJSONObject(i);
                    String k = x.optString("kind");
                    if (!k.equals("call") && !k.equals("kakao")) continue;        // 사람과 주고받은 것만
                    String name = x.optString("title");
                    if (k.equals("call")) name = name.replaceAll("\\s·\\s[\\d/]+$", "");
                    else name = name.replaceAll("\\s\\d{4}-\\d{2}$", "");
                    if (name.isEmpty() || !seen.add(name)) continue;
                    people.put(new JSONObject().put("name", name).put("kind", k).put("when", x.optString("when")));
                }
                out.put("people", people);
                break;
            }
            case "para": {                        // 노트(진행 중 → 시작 전, 마감 가까운 순) 먼저, 그다음 진행 중 프로젝트
                JSONObject p = Net.get(c, b, "/api/para");
                JSONObject board = p.optJSONObject("board");
                JSONArray notes = new JSONArray();
                int nc = 0;
                for (String st : new String[]{"진행 중", "시작 전"}) {
                    JSONArray arr = board == null ? null : board.optJSONArray(st);
                    if (arr == null) continue;
                    java.util.List<JSONObject> l = new java.util.ArrayList<>();
                    for (int i = 0; i < arr.length(); i++) {
                        JSONObject x = arr.getJSONObject(i);
                        if ("note".equals(x.optString("type"))) l.add(x);
                    }
                    l.sort((x, y) -> {
                        String a = x.optString("end"), d = y.optString("end");
                        if (a.isEmpty() != d.isEmpty()) return a.isEmpty() ? 1 : -1;
                        return a.compareTo(d);
                    });
                    nc += l.size();
                    for (JSONObject x : l) if (notes.length() < WidgetList.MAX)
                        notes.put(new JSONObject().put("name", x.optString("name")).put("path", x.optString("path"))
                                .put("status", st).put("end", x.optString("end")));
                }
                out.put("notes", notes);
                out.put("noteCount", nc);
                JSONArray doing = p.optJSONArray("doing"), pr = new JSONArray();
                int pc = 0;
                if (doing != null) for (int i = 0; i < doing.length(); i++) {
                    JSONObject x = doing.getJSONObject(i);
                    if (!"project".equals(x.optString("type", "project"))) continue;
                    pc++;
                    if (pr.length() < WidgetList.MAX) pr.put(new JSONObject().put("name", x.optString("name")).put("path", x.optString("path"))
                            .put("progress", x.opt("progress")));
                }
                out.put("projects", pr);
                out.put("projectCount", pc);
                out.put("today", p.optString("today"));
                break;
            }
            case "mac": {
                JSONObject w = null;
                try { w = Net.get(c, b, "/api/where"); } catch (Exception ignored) { }
                out.put("name", w == null ? "" : w.optString("mac"));
                try {
                    JSONObject s = Net.get(c, b, "/api/mac");
                    Net.learn(c, s);
                    out.put("admin", true);
                    for (String k : new String[]{"state", "lastRun", "busyReason", "failReason"}) out.put(k, s.optString(k));
                    for (String k : new String[]{"lastRunAt", "nextAt", "failSince", "lastOK", "runStartedAt"}) out.put(k, s.optDouble(k, 0));
                    out.put("failCount", s.optInt("failCount"));
                    out.put("keepAwake", s.optBoolean("keepAwake"));
                    out.put("displayAsleep", s.optBoolean("displayAsleep"));
                    out.put("locked", s.optBoolean("locked"));
                    out.put("unlockReady", s.optBoolean("unlockReady"));
                    out.put("stale", s.optBoolean("stale") || !s.optBoolean("ok", true));   // 앱 상태를 못 받았으면 꺼진 것으로
                    JSONObject ld = s.optJSONObject("load");
                    if (ld != null) out.put("load", ld);
                    JSONArray tail = s.optJSONArray("logTail");
                    out.put("step", step(tail));
                } catch (Net.Fail f) {
                    if (f.code != 403) throw f;
                    out.put("admin", false);
                }
                break;
            }
        }
        return out;
    }

    /** 정리 중일 때 로그 끝줄로 지금 하는 단계. */
    static String step(JSONArray tail) {
        if (tail == null) return "";
        for (int i = tail.length() - 1; i >= Math.max(0, tail.length() - 8); i--) {
            String l = tail.optString(i);
            if (l.startsWith("────────")) break;
            if (l.contains("문자")) return "문자 정리 중…";
            if (l.contains("메일")) return "메일 확인 중…";
            if (l.contains("할 일")) return "할 일 찾는 중…";
            if (l.contains("소비")) return "소비 정리 중…";
            if (l.contains("카카오톡") || l.contains("카톡")) return "카톡 읽는 중…";
            if (l.contains("녹취") || l.contains("통화") || l.contains("요약")) return "녹취 정리 중…";
            if (l.contains("회의")) return "회의 정리 중…";
        }
        return "정리 중…";
    }

    static int len(JSONArray a) { return a == null ? 0 : a.length(); }

    // ---------- 그리기 ----------
    static final class Render {
        private Render() {}

        static int layout(String kind, boolean light) {
            switch (kind) {
                case "quick": return light ? R.layout.widget_quick_l : R.layout.widget_quick_d;
                case "today": return light ? R.layout.widget_today_l : R.layout.widget_today_d;
                case "mac": return light ? R.layout.widget_mac_l : R.layout.widget_mac_d;
                case "home": return light ? R.layout.widget_home_l : R.layout.widget_home_d;
                default: return light ? R.layout.widget_para_l : R.layout.widget_para_d;
            }
        }

        /** 배경 투명도 0~100 (기본 0 = 투명), 배경 색 dark/light (기본 dark). */
        static int alpha(Context c, int id) { return wp(c).getInt("a" + id, 0); }
        static String tone(Context c, int id) { return wp(c).getString("t" + id, "dark"); }

        /** 밝은 글자를 쓸지: 배경이 진하면 배경 색 따라, 투명에 가까우면 바탕화면 밝기 따라. */
        static boolean lightText(Context c, int alpha, String tone) {
            if (alpha >= 35) return tone.equals("dark");
            if (Build.VERSION.SDK_INT >= 27) {
                try {
                    WallpaperColors w = WallpaperManager.getInstance(c).getWallpaperColors(WallpaperManager.FLAG_SYSTEM);
                    if (w != null && Build.VERSION.SDK_INT >= 31) return (w.getColorHints() & WallpaperColors.HINT_SUPPORTS_DARK_TEXT) == 0;
                    if (w != null) {
                        int p = w.getPrimaryColor().toArgb();
                        double lum = 0.299 * Color.red(p) + 0.587 * Color.green(p) + 0.114 * Color.blue(p);
                        return lum < 150;
                    }
                } catch (Exception ignored) { }
            }
            return true;
        }

        static PendingIntent bc(Context c, Class<?> k, String action, String extra, int req) {
            Intent i = new Intent(c, k).setAction(action);
            if (extra != null) i.putExtra("key", extra).setData(Uri.parse("rappo://done/" + Uri.encode(extra)));
            return PendingIntent.getBroadcast(c, req, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        static PendingIntent openApp(Context c, String hash, int req) {
            Intent i = new Intent(c, MainActivity.class).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            if (hash != null) i.putExtra("hash", hash).setData(Uri.parse("rappo://open/" + Uri.encode(hash)));
            return PendingIntent.getActivity(c, req, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        static PendingIntent quick(Context c, String kind, int req) {
            Intent i = new Intent(c, QuickAddActivity.class).putExtra("kind", kind)
                    .setData(Uri.parse("rappo://quick/" + kind))
                    .setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS);
            return PendingIntent.getActivity(c, req, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        static String stLine(Context c, String kind, String err) {
            long at = wp(c).getLong("at_" + kind, 0);
            String t = at == 0 ? "" : new SimpleDateFormat("HH:mm", Locale.KOREA).format(new Date(at));
            if (err != null) return "⚠ " + err + (t.isEmpty() ? "" : " · " + t + " 기준");
            return t.isEmpty() ? "" : t + " 업데이트";
        }

        static final int ORANGE = 0xFFFFB27A;

        /** "2026-12-06" → "12/6 일" (요일은 서버가 준 label 의 첫 글자를 쓰고, 없으면 날짜로 계산). */
        static String shortDate(String today, String label) {
            if (today == null || today.length() < 10) return label.replaceAll("요일$", "");
            try {
                int m = Integer.parseInt(today.substring(5, 7)), dd = Integer.parseInt(today.substring(8, 10));
                java.util.Calendar cal = java.util.Calendar.getInstance();
                cal.set(Integer.parseInt(today.substring(0, 4)), m - 1, dd);
                String wd = "일월화수목금토".substring(cal.get(java.util.Calendar.DAY_OF_WEEK) - 1, cal.get(java.util.Calendar.DAY_OF_WEEK));
                return m + "/" + dd + " " + wd;
            } catch (Exception e) { return label.replaceAll("요일$", ""); }
        }

        static String shortDue(String due, String today) {
            if (due == null || due.isEmpty()) return "";
            if (due.equals(today)) return "오늘";
            if (due.compareTo(today) < 0) return "지남";
            return due.length() >= 10 ? Integer.parseInt(due.substring(5, 7)) + "/" + Integer.parseInt(due.substring(8, 10)) : due;
        }

        static PendingIntent unlockPage(Context c, int req) {
            return PendingIntent.getActivity(c, req, new Intent(c, UnlockActivity.class).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK),
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        static PendingIntent macOp(Context c, String op, int req) {
            Intent i = new Intent(c, Mac.class).setAction(ACT_MAC).putExtra("op", op).setData(Uri.parse("rappo://mac/" + op));
            return PendingIntent.getBroadcast(c, req, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        static PendingIntent search(Context c, int req) {
            Intent i = new Intent(c, SearchActivity.class).setData(Uri.parse("rappo://search"))
                    .setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS);
            return PendingIntent.getActivity(c, req, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }

        /** 빠른 추가: 높이가 낮으면(한 줄 높이로 놓은 위젯) 칸 이름을 빼서 잘리지 않게. */
        static RemoteViews quickViews(Context c, int id) {
            RemoteViews full = build(c, "quick", id, null, null);
            if (Build.VERSION.SDK_INT < 31) return full;
            RemoteViews compact = build(c, "quick", id, null, null);
            for (int l : new int[]{R.id.q_notet, R.id.q_meett, R.id.q_taskt, R.id.q_projt, R.id.q_eventt}) compact.setViewVisibility(l, View.GONE);
            for (int q : new int[]{R.id.q_note, R.id.q_meet, R.id.q_task, R.id.q_proj, R.id.q_event}) compact.setViewPadding(q, 0, 0, 0, 0);
            float dn = c.getResources().getDisplayMetrics().density;
            compact.setViewPadding(R.id.qrow, 0, Math.round(4 * dn), 0, 0);
            compact.setViewLayoutHeight(R.id.search, 34, android.util.TypedValue.COMPLEX_UNIT_DIP);
            java.util.Map<android.util.SizeF, RemoteViews> m = new java.util.HashMap<>();
            m.put(new android.util.SizeF(200f, 60f), compact);
            m.put(new android.util.SizeF(200f, 125f), full);
            return new RemoteViews(m);
        }

        static String hm(double sec) { return new SimpleDateFormat("HH:mm", Locale.KOREA).format(new Date((long) (sec * 1000))); }

        /** 오늘이면 14:10, 어제면 '어제', 아니면 12/4 — "2026-12-06 14:10" 꼴에서. */
        static String ago(String when, String today) {
            if (when == null || when.length() < 10) return "";
            String day = when.substring(0, 10);
            if (day.equals(today)) return when.length() >= 16 ? when.substring(11, 16) : "오늘";
            try {
                SimpleDateFormat f = new SimpleDateFormat("yyyy-MM-dd", Locale.KOREA);
                long diff = f.parse(today).getTime() - f.parse(day).getTime();
                if (diff > 0 && diff <= 86_400_000L + 3_600_000L) return "어제";
            } catch (Exception ignored) { }
            return Integer.parseInt(day.substring(5, 7)) + "/" + Integer.parseInt(day.substring(8, 10));
        }

        static String mdhm(double sec) {
            if (sec <= 0) return "";
            Date d = new Date((long) (sec * 1000));
            boolean today = new SimpleDateFormat("yyyyMMdd", Locale.KOREA).format(d).equals(new SimpleDateFormat("yyyyMMdd", Locale.KOREA).format(new Date()));
            return new SimpleDateFormat(today ? "HH:mm" : "M/d HH:mm", Locale.KOREA).format(d);
        }

        static int col(boolean light, int onDark, int onLight) { return light ? onDark : onLight; }
        static final int RED_L = 0xFFFF8A8A, RED_D = 0xFFC62828, OR_D = 0xFFC0661F, GREEN_L = 0xFF8CD9A8, GREEN_D = 0xFF2E8B57,
                ACC_L = 0xFFC4B5FF, ACC_D = 0xFF5B3FD0, MUTED_L = 0xFFC9C9D2, MUTED_D = 0xFF5C5C68, MAIN_L = 0xFFF4F4F6, MAIN_D = 0xFF1D1D22,
                PON_L = 0xFFE3E0FF, PON_D = 0xFF4A32B0, POFF_L = 0xFFE0E0E6, POFF_D = 0xFF4A4A55;

        static int dueColor(String du, boolean light) {
            return du.equals("오늘") ? col(light, ORANGE, OR_D) : du.equals("지남") ? col(light, RED_L, RED_D) : col(light, MUTED_L, MUTED_D);
        }

        static RemoteViews build(Context c, String kind, int id, JSONObject d, String err) {
            int a = alpha(c, id);
            String tone = tone(c, id);
            boolean light = lightText(c, a, tone);
            RemoteViews v = new RemoteViews(c.getPackageName(), layout(kind, light));
            v.setInt(R.id.bg, "setColorFilter", tone.equals("dark") ? Color.rgb(28, 28, 34) : Color.rgb(250, 250, 252));
            v.setInt(R.id.bg, "setImageAlpha", Math.round(a * 255 / 100f));
            if (d == null) d = new JSONObject();
            int req = id * 100;
            switch (kind) {
                case "quick": {
                    v.setOnClickPendingIntent(R.id.search, search(c, req + 7));
                    v.setOnClickPendingIntent(R.id.q_note, quick(c, "note", req + 1));
                    v.setOnClickPendingIntent(R.id.q_meet, quick(c, "meeting", req + 2));
                    v.setOnClickPendingIntent(R.id.q_task, quick(c, "task", req + 3));
                    v.setOnClickPendingIntent(R.id.q_proj, quick(c, "project", req + 4));
                    v.setOnClickPendingIntent(R.id.q_event, quick(c, "event", req + 5));
                    v.setOnClickPendingIntent(R.id.mic, quick(c, "voice", req + 6));
                    break;
                }
                case "today": {
                    v.setTextViewText(R.id.date, shortDate(d.optString("today", ""), d.optString("label", "")));
                    boolean has = d.has("eventCount");
                    int n = d.optInt("eventCount", 0);
                    v.setTextViewText(R.id.count, has ? String.valueOf(n) : "–");
                    WidgetList.attach(c, v, kind, id, d, light, req);
                    v.setTextViewText(R.id.st, err != null ? stLine(c, kind, err) : "");
                    v.setViewVisibility(R.id.st, err != null ? View.VISIBLE : View.GONE);
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=calendar", req + 1));
                    break;
                }
                case "mac": buildMac(c, v, d, err, light, req); break;
                case "home": {
                    String today = d.optString("today", "");
                    JSONArray open = d.optJSONArray("open");
                    int[][] rows = {{R.id.row0, R.id.ck0, R.id.tx0, R.id.du0}, {R.id.row1, R.id.ck1, R.id.tx1, R.id.du1},
                            {R.id.row2, R.id.ck2, R.id.tx2, R.id.du2}, {R.id.row3, R.id.ck3, R.id.tx3, R.id.du3}};
                    int n = open == null ? 0 : open.length();
                    for (int i = 0; i < 4; i++) {
                        if (i < n) {
                            JSONObject t = open.optJSONObject(i);
                            v.setViewVisibility(rows[i][0], View.VISIBLE);
                            v.setTextViewText(rows[i][2], t.optString("text"));
                            String du = shortDue(t.optString("due"), today);
                            v.setTextViewText(rows[i][3], du);
                            v.setTextColor(rows[i][3], dueColor(du, light));
                            v.setOnClickPendingIntent(rows[i][1], bc(c, Home.class, ACT_DONE, t.optString("key"), req + 10 + i));
                            v.setOnClickPendingIntent(rows[i][2], openApp(c, "#view=tasks", req + 20 + i));
                        } else {
                            v.setViewVisibility(rows[i][0], View.GONE);
                        }
                    }
                    v.setViewVisibility(R.id.empty, n == 0 && err == null && d.has("counts") ? View.VISIBLE : View.GONE);
                    JSONObject cn = d.optJSONObject("counts");
                    android.text.SpannableStringBuilder sb = new android.text.SpannableStringBuilder();
                    if (cn != null) {
                        span(sb, "할 일 " + cn.optInt("open"), col(light, MAIN_L, MAIN_D));
                        if (cn.optInt("late") > 0) { sb.append(" · "); span(sb, "지남 " + cn.optInt("late"), col(light, RED_L, RED_D)); }
                        if (cn.optInt("today") > 0) { sb.append(" · "); span(sb, "오늘 " + cn.optInt("today"), col(light, ORANGE, OR_D)); }
                    }
                    v.setTextViewText(R.id.counts, sb);
                    JSONArray pp = d.optJSONArray("people");
                    int rn = pp == null ? 0 : Math.min(2, pp.length());
                    int[][] rcs = {{R.id.rcr0, R.id.rci0, R.id.rc0, R.id.rct0}, {R.id.rcr1, R.id.rci1, R.id.rc1, R.id.rct1}};
                    for (int i = 0; i < 2; i++) {
                        JSONObject x = i < rn ? pp.optJSONObject(i) : null;
                        v.setViewVisibility(rcs[i][0], x == null ? (i == 1 && rn == 1 ? View.INVISIBLE : View.GONE) : View.VISIBLE);
                        if (x == null) continue;
                        boolean call = "call".equals(x.optString("kind"));
                        v.setImageViewResource(rcs[i][1], call ? (light ? R.drawable.wi_phone_l : R.drawable.wi_phone_d) : (light ? R.drawable.wi_msg_l : R.drawable.wi_msg_d));
                        v.setTextViewText(rcs[i][2], x.optString("name"));
                        v.setTextViewText(rcs[i][3], ago(x.optString("when"), today));
                    }
                    v.setViewVisibility(R.id.rcn, rn == 0 ? View.VISIBLE : View.GONE);
                    v.setTextViewText(R.id.st, err != null ? stLine(c, kind, err) : "");
                    v.setViewVisibility(R.id.st, err != null ? View.VISIBLE : View.GONE);
                    v.setOnClickPendingIntent(R.id.refresh, bc(c, Home.class, ACT_REFRESH, null, req + 1));
                    v.setOnClickPendingIntent(R.id.counts, openApp(c, "#view=tasks", req + 3));
                    v.setOnClickPendingIntent(R.id.tasks, openApp(c, "#view=tasks", req + 4));
                    v.setOnClickPendingIntent(R.id.people, openApp(c, "#view=people", req + 5));
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=home", req + 2));
                    break;
                }
                case "para": {
                    String today = d.optString("today", "");
                    JSONArray ns = d.optJSONArray("notes"), ps = d.optJSONArray("projects");
                    int nn = ns == null ? 0 : ns.length(), pn = ps == null ? 0 : ps.length();
                    WidgetList.attach(c, v, kind, id, d, light, req);
                    v.setViewVisibility(R.id.pempty, nn == 0 && pn == 0 && err == null && d.has("notes") ? View.VISIBLE : View.GONE);
                    v.setTextViewText(R.id.pcount, d.has("notes") ? "노트 " + d.optInt("noteCount") + " · 프로젝트 " + d.optInt("projectCount") : "");
                    v.setTextViewText(R.id.st, err != null ? stLine(c, kind, err) : "");
                    v.setViewVisibility(R.id.st, err != null ? View.VISIBLE : View.GONE);
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=para", req + 1));
                    break;
                }
            }
            return v;
        }

        static void span(android.text.SpannableStringBuilder sb, String s, int color) {
            int at = sb.length();
            sb.append(s);
            sb.setSpan(new android.text.style.ForegroundColorSpan(color), at, sb.length(), android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        }

        static void pillOn(RemoteViews v, int id, String text, boolean on, boolean light) {
            v.setTextViewText(id, text);
            v.setInt(id, "setBackgroundResource", on ? (light ? R.drawable.wi_pill_on_l : R.drawable.wi_pill_on_d) : (light ? R.drawable.wi_pill_off_l : R.drawable.wi_pill_off_d));
            v.setTextColor(id, on ? col(light, PON_L, PON_D) : col(light, POFF_L, POFF_D));
        }

        /** 정리 위젯: 대기 중(다음 정리·부하) / 정리 중(단계·걸린 시간) / 실패(언제부터 몇 번·이유). */
        static void buildMac(Context c, RemoteViews v, JSONObject d, String err, boolean light, int req) {
            String name = d.optString("name", "");
            v.setTextViewText(R.id.name, name.isEmpty() ? "정리" : "정리 · " + name);
            boolean admin = d.optBoolean("admin", false), stale = d.optBoolean("stale");
            String ms = d.optString("state");
            int fails = d.optInt("failCount", 0);
            boolean running = "running".equals(ms), failed = fails > 0 && !running && !stale && err == null && admin;
            String state, big, sub, sub2 = "";
            int sc;
            boolean showLoad = admin && err == null && !stale && !failed && d.has("load"), acts = admin && err == null && !stale;
            long nowS = System.currentTimeMillis() / 1000, nowMs = System.currentTimeMillis();
            SharedPreferences wpp = wp(c);
            long sleptAt = wpp.getLong("sleptAt", 0), wakeAt = wpp.getLong("wakeAt", 0);
            if (err == null && (sleptAt > 0 || wakeAt > 0) && nowMs - Math.max(sleptAt, wakeAt) > 20_000)   // 다시 닿음: 잠·깨우기 표시를 지운다
                { wpp.edit().remove("sleptAt").remove("wakeAt").apply(); sleptAt = wakeAt = 0; }
            boolean canWake = err != null && !"확인 중…".equals(err) && !MainActivity.wakeList(c).isEmpty();
            boolean asleep = err != null && !MainActivity.wakeList(c).isEmpty();      // 닿지 않고 깨울 NAS 가 있음: 버튼 자리는 그대로, 맨 끝이 '깨우기'
            boolean waking = canWake && nowMs - wakeAt < 130_000;
            boolean armed = acts && nowMs - wpp.getLong("sleepArmAt", 0) < 5000;
            if ("확인 중…".equals(err)) {
                state = "● 확인 중"; sc = col(light, 0xFFB0B0BA, 0xFF7A7A86);
                big = "메인 맥을 찾는 중…"; sub = "";
            } else if (waking) {
                state = "● 깨우는 중"; sc = col(light, ACC_L, ACC_D);
                big = "맥을 깨우는 중…"; sub = "30초쯤 걸려요 · 켜지면 저절로 바뀌어요";
            } else if (canWake && sleptAt > 0) {
                state = "● 잠자는 중"; sc = col(light, 0xFFB0B0BA, 0xFF7A7A86);
                big = "메인 맥이 자고 있어요"; sub = hm(sleptAt / 1000.0) + "부터 · " + (unlockReady(c) ? "깨우면 지문으로 잠금까지 풀어요" : "NAS 가 깨워 줘요");
            } else if (err != null) {
                state = "● 연결 안 됨"; sc = col(light, RED_L, RED_D);
                big = "메인 맥에 닿지 않아요"; sub = stLine(c, "mac", err).replace("⚠ ", "");
            } else if (!admin) {
                state = "● 연결"; sc = col(light, GREEN_L, GREEN_D);
                big = "관리자 계정만 볼 수 있어요"; sub = "";
            } else if (stale) {
                state = "● 앱 꺼짐"; sc = col(light, 0xFFB0B0BA, 0xFF7A7A86);
                big = "라포 앱이 꺼져 있어요"; sub = d.optString("lastRun").isEmpty() ? "" : "마지막 정리 " + d.optString("lastRun");
            } else if (running) {
                state = "● 정리 중"; sc = col(light, ACC_L, ACC_D);
                big = d.optString("step", "정리 중…");
                double st = d.optDouble("runStartedAt", 0);
                long min = st > 0 ? (nowS - (long) st) / 60 : -1;
                sub = st <= 0 ? "" : hm(st) + " 시작 · " + (min < 1 ? "방금" : min + "분째");
            } else if (failed) {
                state = "● 정리 실패"; sc = col(light, RED_L, RED_D);
                String since = mdhm(d.optDouble("failSince", 0));
                big = (since.isEmpty() ? "" : since + "부터 ") + fails + "번 실패";
                sub = d.optString("failReason").isEmpty() ? "로그를 확인해 주세요" : d.optString("failReason");
                String ok = mdhm(d.optDouble("lastOK", 0));
                sub2 = ok.isEmpty() ? "" : "마지막 성공 " + ok;
            } else if ("busy".equals(ms)) {
                state = "● 바빠서 미룸"; sc = col(light, ORANGE, OR_D);
                big = "맥이 바빠서 잠시 미뤘어요"; sub = d.optString("busyReason");
            } else {
                state = "● 대기 중"; sc = col(light, GREEN_L, GREEN_D);
                double next = d.optDouble("nextAt", 0), last = d.optDouble("lastRunAt", 0);
                big = next > nowS ? "다음 정리 " + hm(next) : "deferred".equals(ms) ? "정해진 시간에 몰아서 정리" : "카톡이 바뀌면 정리";
                if (last > 0) {
                    long min = (nowS - (long) last) / 60;
                    sub = "마지막 " + mdhm(last) + " · " + (min < 1 ? "방금" : min < 60 ? min + "분 전" : (min / 60) + "시간 전") + " · 문제 없음";
                } else sub = d.optString("lastRun").isEmpty() ? "" : "마지막 " + d.optString("lastRun");
            }
            String msg = wp(c).getString("macMsg", "");
            if (System.currentTimeMillis() - wp(c).getLong("macMsgAt", 0) < 60_000 && !msg.isEmpty()) sub = msg;
            boolean refreshing = wpp.getBoolean("macChecking", false) && nowMs - wpp.getLong("macCheckAt", 0) < 12_000;
            if (refreshing && !armed) {
                state = "● 확인 중"; sc = col(light, 0xFFB0B0BA, 0xFF7A7A86);
                sub = "맥 상태를 새로 받는 중…"; sub2 = "";
            }
            v.setInt(R.id.b_refi, "setImageAlpha", refreshing ? 90 : 255);
            v.setOnClickPendingIntent(R.id.b_ref, bc(c, Mac.class, ACT_CHECK, null, req + 10));
            if (armed) {
                state = "● 확인"; sc = col(light, ORANGE, OR_D);
                big = "한 번 더 누르면 잠자기"; sub = "5초 지나면 그대로 깨어 있어요"; sub2 = "";
            }
            v.setTextViewText(R.id.state, state);
            v.setTextColor(R.id.state, sc);
            v.setTextViewText(R.id.big, big);
            v.setTextColor(R.id.big, failed ? col(light, RED_L, RED_D) : col(light, MAIN_L, MAIN_D));
            v.setTextViewText(R.id.sub, sub);
            v.setViewVisibility(R.id.sub, sub.isEmpty() ? View.GONE : View.VISIBLE);
            v.setTextViewText(R.id.sub2, sub2);
            v.setViewVisibility(R.id.sub2, sub2.isEmpty() ? View.GONE : View.VISIBLE);
            v.setViewVisibility(R.id.alert, failed ? View.VISIBLE : View.GONE);
            JSONObject ld = d.optJSONObject("load");
            // 맥이 잠겨 있고 잠금 풀기를 켜 두었으면: 부하 대신 '잠금 풀기' (누르면 지문 확인)
            boolean unlock = acts && d.optBoolean("locked") && d.optBoolean("unlockReady");
            v.setViewVisibility(R.id.b_unlock, unlock ? View.VISIBLE : View.GONE);
            v.setOnClickPendingIntent(R.id.b_unlock, unlockPage(c, req + 8));
            v.setViewVisibility(R.id.load, showLoad && ld != null && !unlock ? View.VISIBLE : View.GONE);
            if (ld != null) {
                loadBar(v, R.id.cput, R.id.cpug, R.id.cpuo, "CPU", ld.optDouble("cpu", -1), ld.optDouble("cpuMax", 50));
                loadBar(v, R.id.gput, R.id.gpug, R.id.gpuo, "GPU", ld.optDouble("gpu", -1), ld.optDouble("gpuMax", 40));
            }
            v.setViewVisibility(R.id.acts, acts || asleep ? View.VISIBLE : View.GONE);
            // 라포 앱이 꺼져 있거나 깨울 NAS 를 모르면 '다시 연결' (맥이 잘 때는 위젯 빈 곳을 누르면 다시 찾는다)
            boolean retry = err != null || stale;
            boolean checking = System.currentTimeMillis() - wp(c).getLong("macRetryAt", 0) < 30_000;
            v.setViewVisibility(R.id.b_retry, retry && !asleep ? View.VISIBLE : View.GONE);
            v.setTextViewText(R.id.b_retryt, checking ? "확인 중…" : "다시 연결");
            v.setOnClickPendingIntent(R.id.b_retry, bc(c, Mac.class, ACT_RETRY, null, req + 6));
            // 버튼: 지금 정리(실패면 '다시 정리', 정리 중이면 흐리게) · 녹취만(실패면 '로그 보기') · 화면 끄기 · 잠 안 자기 · 잠자기/깨우기
            v.setTextViewText(R.id.b_runt, running ? "정리 중" : failed ? "다시 정리" : "지금 정리");
            v.setTextColor(R.id.b_runt, running ? col(light, MUTED_L, MUTED_D) : col(light, ACC_L, ACC_D));
            v.setImageViewResource(R.id.b_runi, running ? (light ? R.drawable.wi_refresh_l : R.drawable.wi_refresh_d) : (light ? R.drawable.wi_refresh_a_l : R.drawable.wi_refresh_a_d));
            v.setOnClickPendingIntent(R.id.b_run, running ? bc(c, Mac.class, ACT_REFRESH, null, req + 1) : macOp(c, "run", req + 1));
            v.setTextViewText(R.id.b_rect, failed ? "로그 보기" : "녹취만");
            v.setImageViewResource(R.id.b_reci, failed ? (light ? R.drawable.wi_logs_l : R.drawable.wi_logs_d) : (light ? R.drawable.wi_mic_l : R.drawable.wi_mic_d));
            v.setOnClickPendingIntent(R.id.b_rec, failed ? openApp(c, "#view=mac", req + 2) : macOp(c, "runRecord", req + 2));
            // 메인 맥 화면이 실제로 꺼져 있으면 보라색 '화면 꺼짐' (잠 안 자기 켜짐과 같은 색)
            boolean dz = d.optBoolean("displayAsleep");
            v.setInt(R.id.b_off, "setBackgroundResource", dz ? (light ? R.drawable.wi_btn_on_l : R.drawable.wi_btn_on_d) : (light ? R.drawable.wi_btn_l : R.drawable.wi_btn_d));
            v.setImageViewResource(R.id.b_offi, dz ? (light ? R.drawable.wi_screenoff_on_l : R.drawable.wi_screenoff_on_d) : (light ? R.drawable.wi_screenoff_l : R.drawable.wi_screenoff_d));
            v.setTextViewText(R.id.b_offt, dz ? "화면 꺼짐" : "화면 끄기");
            v.setTextColor(R.id.b_offt, dz ? col(light, PON_L, PON_D) : col(light, MUTED_L, MUTED_D));
            v.setOnClickPendingIntent(R.id.b_off, macOp(c, "displayOff", req + 3));
            // 잠 안 자기: 누를 때마다 켜짐(보라) ↔ 꺼짐(회색)
            boolean aw = d.optBoolean("keepAwake");
            v.setInt(R.id.b_awake, "setBackgroundResource", aw && !asleep ? (light ? R.drawable.wi_btn_on_l : R.drawable.wi_btn_on_d) : (light ? R.drawable.wi_btn_l : R.drawable.wi_btn_d));
            v.setImageViewResource(R.id.b_awakei, aw && !asleep ? (light ? R.drawable.wi_coffee_on_l : R.drawable.wi_coffee_on_d) : (light ? R.drawable.wi_coffee_l : R.drawable.wi_coffee_d));
            v.setTextColor(R.id.b_awaket, aw ? col(light, PON_L, PON_D) : col(light, MUTED_L, MUTED_D));
            v.setOnClickPendingIntent(R.id.b_awake, macOp(c, aw ? "awakeOff" : "awakeOn", req + 4));
            // 잠자기 · 깨우기 한 자리: 켜져 있으면 잠자기(5초 안에 두 번), 자고 있으면 깨우기(등록한 폰은 지문으로 잠금까지)
            v.setInt(R.id.b_sleep, "setBackgroundResource", asleep ? (light ? R.drawable.wi_btn_on_l : R.drawable.wi_btn_on_d) : (light ? R.drawable.wi_btn_l : R.drawable.wi_btn_d));
            v.setImageViewResource(R.id.b_sleepi, asleep ? (light ? R.drawable.wi_alarm_l : R.drawable.wi_alarm_d) : armed ? (light ? R.drawable.wi_moon_l : R.drawable.wi_moon_d)
                    : (light ? R.drawable.wi_moon_m_l : R.drawable.wi_moon_m_d));
            v.setTextViewText(R.id.b_sleept, asleep ? (waking ? "깨우는 중" : "깨우기") : armed ? "한 번 더" : "잠자기");
            v.setTextColor(R.id.b_sleept, asleep ? col(light, PON_L, PON_D) : armed ? col(light, ORANGE, OR_D) : col(light, MUTED_L, MUTED_D));
            v.setOnClickPendingIntent(R.id.b_sleep, asleep ? (unlockReady(c) ? unlockPage(c, req + 9) : bc(c, Mac.class, ACT_WAKE, null, req + 7))
                    : armed ? macOp(c, "sleep", req + 7) : bc(c, Mac.class, ACT_ARM, null, req + 7));
            // 맥이 잘 때 나머지 버튼은 흐리게 — 누르면 명령 대신 맥을 다시 찾는다
            int[][] rest = {{R.id.b_run, R.id.b_runi, R.id.b_runt}, {R.id.b_rec, R.id.b_reci, R.id.b_rect}, {R.id.b_off, R.id.b_offi, R.id.b_offt}, {R.id.b_awake, R.id.b_awakei, R.id.b_awaket}};
            for (int[] x : rest) {
                v.setInt(x[1], "setImageAlpha", asleep ? 80 : 255);
                if (!asleep) continue;
                v.setTextColor(x[2], col(light, 0x55C9C9D2, 0x665C5C68));
                v.setInt(x[0], "setBackgroundResource", light ? R.drawable.wi_btn_l : R.drawable.wi_btn_d);
                v.setOnClickPendingIntent(x[0], bc(c, Mac.class, ACT_RETRY, null, req + 6));
            }
            v.setOnClickPendingIntent(R.id.root, err != null ? bc(c, Mac.class, ACT_RETRY, null, req + 6)
                    : admin ? openApp(c, "#view=mac", req + 5) : bc(c, Mac.class, ACT_REFRESH, null, req + 5));
        }

        static void loadBar(RemoteViews v, int text, int g, int o, String label, double val, double max) {
            boolean ok = val >= 0;
            int p = ok ? (int) Math.round(Math.min(100, val)) : 0;
            v.setTextViewText(text, label + (ok ? " " + p + "%" : " –"));
            boolean high = ok && val >= max;
            v.setViewVisibility(g, high ? View.GONE : View.VISIBLE);
            v.setViewVisibility(o, high ? View.VISIBLE : View.GONE);
            v.setProgressBar(high ? o : g, 100, p, false);
        }
    }
}
