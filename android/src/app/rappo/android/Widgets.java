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
    static final String ACT_RUN = "app.rappo.android.widget.RUN";
    static final String WPREFS = "rappo-widgets";

    public static class Quick extends Base { String kind() { return "quick"; } }
    public static class Today extends Base { String kind() { return "today"; } }
    public static class Mac extends Base { String kind() { return "mac"; } }
    public static class Home extends Base { String kind() { return "home"; } }
    public static class Para extends Base { String kind() { return "para"; } }

    static final Class<?>[] ALL = {Quick.class, Today.class, Mac.class, Home.class, Para.class};

    static SharedPreferences wp(Context c) { return c.getSharedPreferences(WPREFS, Context.MODE_PRIVATE); }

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
            if (ACT_REFRESH.equals(a)) {
                if (ids.length > 0) refresh(c, m, ids);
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
            } else if (ACT_RUN.equals(a)) {
                PendingResult pr = goAsync();
                new Thread(() -> {
                    String msg;
                    try {
                        String b = Net.base(c);
                        JSONObject r = Net.post(c, b, "/api/mac", new JSONObject().put("op", "run"));
                        msg = r.optString("msg", "보냈어요");
                    } catch (Net.Fail f) {
                        msg = f.code == 403 ? "관리자 계정만 정리를 시작할 수 있어요" : f.getMessage();
                    } catch (Exception e) {
                        msg = "보내지 못했어요";
                    }
                    wp(c).edit().putString("macMsg", msg).putLong("macMsgAt", System.currentTimeMillis()).apply();
                    refreshOne(c, Mac.class);
                    pr.finish();
                }).start();
            }
        }

        void refresh(Context c, AppWidgetManager m, int[] ids) {
            if (kind().equals("quick")) {             // 빠른 추가: 받을 데이터 없음
                for (int id : ids) m.updateAppWidget(id, Render.build(c, kind(), id, null, null));
                return;
            }
            PendingResult pr = goAsync();
            new Thread(() -> {
                JSONObject data = null;
                String err = null;
                try {
                    data = fetch(c, kind());
                    wp(c).edit().putString("cache_" + kind(), data.toString()).putLong("at_" + kind(), System.currentTimeMillis()).apply();
                } catch (Net.Fail f) {
                    err = f.getMessage();
                } catch (Exception e) {
                    err = "연결 안 됨";
                }
                if (data == null) {
                    try { data = new JSONObject(wp(c).getString("cache_" + kind(), "{}")); } catch (Exception e) { data = new JSONObject(); }
                }
                for (int id : ids) {
                    try { m.updateAppWidget(id, Render.build(c, kind(), id, data, err)); } catch (Exception ignored) { }
                }
                pr.finish();
            }).start();
        }
    }

    /** 위젯마다 필요한 것만 받아 작게 묶는다. */
    static JSONObject fetch(Context c, String kind) throws Exception {
        String b = Net.base(c);
        JSONObject out = new JSONObject();
        switch (kind) {
            case "today":
            case "home": {
                JSONObject h = Net.get(c, b, "/api/home");
                out.put("label", h.optString("label"));
                out.put("today", h.optString("today"));
                out.put("tasks", h.optJSONObject("tasks"));
                out.put("todayItems", h.optJSONArray("todayItems"));
                out.put("mailCount", h.optInt("mailCount"));
                JSONArray rc = h.optJSONArray("recent");
                JSONArray slim = new JSONArray();
                if (rc != null) for (int i = 0; i < Math.min(3, rc.length()); i++) {
                    JSONObject x = rc.getJSONObject(i);
                    slim.put(new JSONObject().put("title", x.optString("title")).put("kind", x.optString("kind")).put("when", x.optString("when")));
                }
                out.put("recent", slim);
                if (kind.equals("home")) {
                    JSONArray ts = Net.get(c, b, "/api/tasks").optJSONArray("items");
                    JSONArray open = new JSONArray();
                    if (ts != null) {
                        java.util.List<JSONObject> l = new java.util.ArrayList<>();
                        for (int i = 0; i < ts.length(); i++) {
                            JSONObject t = ts.getJSONObject(i);
                            if (" ".equals(t.optString("status"))) l.add(t);
                        }
                        // 마감이 있는 것 먼저 (가까운 순), 그다음 나머지
                        l.sort((x, y) -> {
                            String a = x.optString("due"), d = y.optString("due");
                            if (a.isEmpty() != d.isEmpty()) return a.isEmpty() ? 1 : -1;
                            return a.compareTo(d);
                        });
                        for (int i = 0; i < Math.min(4, l.size()); i++) {
                            JSONObject t = l.get(i);
                            open.put(new JSONObject().put("key", t.optString("key")).put("text", t.optString("text"))
                                    .put("due", t.optString("due")).put("time", t.optString("time")));
                        }
                    }
                    out.put("open", open);
                }
                break;
            }
            case "para": {
                JSONObject p = Net.get(c, b, "/api/para");
                JSONArray doing = p.optJSONArray("doing"), backlog = p.optJSONArray("backlog");
                JSONArray pr = new JSONArray();
                for (JSONArray arr : new JSONArray[]{doing, backlog}) {
                    if (arr == null) continue;
                    for (int i = 0; i < arr.length() && pr.length() < 4; i++) {
                        JSONObject x = arr.getJSONObject(i);
                        pr.put(new JSONObject().put("name", x.optString("name")).put("path", x.optString("path"))
                                .put("status", x.optString("status")).put("progress", x.opt("progress")));
                    }
                }
                out.put("projects", pr);
                JSONObject cn = p.optJSONObject("counts");
                out.put("doing", cn == null ? 0 : cn.optInt("doing"));
                out.put("areas", len(p.optJSONArray("areas")));
                out.put("resources", len(p.optJSONArray("resources")));
                out.put("archives", len(p.optJSONArray("archives")));
                break;
            }
            case "mac": {
                JSONObject w = null;
                try { w = Net.get(c, b, "/api/where"); } catch (Exception ignored) { }
                out.put("name", w == null ? "" : w.optString("mac"));
                try {
                    JSONObject s = Net.get(c, b, "/api/mac");
                    out.put("admin", true);
                    out.put("state", s.optString("state"));
                    out.put("lastRun", s.optString("lastRun"));
                    out.put("stale", s.optBoolean("stale") || !s.optBoolean("ok", true));   // 앱 상태를 못 받았으면 꺼진 것으로
                } catch (Net.Fail f) {
                    if (f.code != 403) throw f;
                    out.put("admin", false);
                }
                break;
            }
        }
        return out;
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
                    v.setOnClickPendingIntent(R.id.q_note, quick(c, "note", req + 1));
                    v.setOnClickPendingIntent(R.id.q_meet, quick(c, "meeting", req + 2));
                    v.setOnClickPendingIntent(R.id.q_task, quick(c, "task", req + 3));
                    v.setOnClickPendingIntent(R.id.q_proj, quick(c, "project", req + 4));
                    v.setOnClickPendingIntent(R.id.q_event, quick(c, "event", req + 5));
                    v.setOnClickPendingIntent(R.id.mic, quick(c, "voice", req + 6));
                    break;
                }
                case "today": {
                    String label = d.optString("label", "");
                    v.setTextViewText(R.id.date, shortDate(d.optString("today", ""), label));
                    JSONObject ts = d.optJSONObject("tasks");
                    v.setTextViewText(R.id.count, ts == null ? "–" : String.valueOf(ts.optInt("open")));
                    JSONArray it = d.optJSONArray("todayItems");
                    String next = "오늘 일정 없음";
                    boolean cal = true;
                    if (it != null) for (int i = 0; i < it.length(); i++) {
                        JSONObject x = it.optJSONObject(i);
                        if (x != null) {                       // 라포 홈의 '오늘 일정'과 같게: 캘린더 + 시각 있는 오늘 할 일
                            cal = "cal".equals(x.optString("type"));
                            next = (x.optString("time").isEmpty() ? "" : x.optString("time") + " ") + x.optString("text");
                            break;
                        }
                    }
                    v.setTextViewText(R.id.l1, next);
                    v.setImageViewResource(R.id.dot1, cal ? (light ? R.drawable.wi_dot_pink_l : R.drawable.wi_dot_pink_d) : (light ? R.drawable.wi_dot_blue_l : R.drawable.wi_dot_blue_d));
                    int mc = d.optInt("mailCount", 0);
                    int late = ts == null ? 0 : ts.optInt("late");
                    v.setTextViewText(R.id.l2, mc > 0 ? "확인할 메일 " + mc : late > 0 ? "지난 할 일 " + late : "");
                    v.setViewVisibility(R.id.l2r, mc > 0 || late > 0 ? View.VISIBLE : View.GONE);
                    if (mc == 0 && late > 0) v.setInt(R.id.dot2, "setColorFilter", ORANGE);
                    v.setTextViewText(R.id.st, err != null ? stLine(c, kind, err) : "");
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=home", req + 1));
                    break;
                }
                case "mac": {
                    v.setTextViewText(R.id.name, d.optString("name", ""));
                    boolean admin = d.optBoolean("admin", false);
                    String ms = d.optString("state");
                    String state = err != null ? "● 연결 안 됨" : !admin ? "● 연결" : d.optBoolean("stale") ? "● 앱 꺼짐"
                            : "running".equals(ms) ? "● 정리 중" : "busy".equals(ms) ? "● 바빠서 미룸" : "● 대기 중";
                    v.setTextViewText(R.id.state, state);
                    int sc = err != null ? (light ? 0xFFFF8A8A : 0xFFC62828) : d.optBoolean("stale") && admin ? (light ? 0xFFB0B0BA : 0xFF7A7A86)
                            : "running".equals(ms) ? (light ? 0xFFC4B5FF : 0xFF5B3FD0) : "busy".equals(ms) ? (light ? ORANGE : 0xFFC0661F) : (light ? 0xFF8CD9A8 : 0xFF2E8B57);
                    v.setTextColor(R.id.state, sc);
                    String last = d.optString("lastRun", "");
                    v.setTextViewText(R.id.last, last.isEmpty() ? (admin ? "–" : "관리자만") : last);
                    String msg = wp(c).getString("macMsg", "");
                    boolean fresh = System.currentTimeMillis() - wp(c).getLong("macMsgAt", 0) < 60_000;
                    v.setTextViewText(R.id.run, fresh && !msg.isEmpty() ? msg : "지금 정리");
                    v.setViewVisibility(R.id.run, admin || fresh ? View.VISIBLE : View.GONE);
                    v.setOnClickPendingIntent(R.id.run, bc(c, Mac.class, ACT_RUN, null, req + 1));
                    v.setOnClickPendingIntent(R.id.root, bc(c, Mac.class, ACT_REFRESH, null, req + 2));
                    break;
                }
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
                            v.setTextColor(rows[i][3], du.equals("오늘") ? (light ? ORANGE : 0xFFC0661F) : du.equals("지남") ? (light ? 0xFFFF8A8A : 0xFFC62828) : (light ? 0xFFC9C9D2 : 0xFF5C5C68));
                            v.setOnClickPendingIntent(rows[i][1], bc(c, Home.class, ACT_DONE, t.optString("key"), req + 10 + i));
                            v.setOnClickPendingIntent(rows[i][2], openApp(c, "#view=home", req + 20 + i));
                        } else {
                            v.setViewVisibility(rows[i][0], View.GONE);
                        }
                    }
                    v.setViewVisibility(R.id.empty, n == 0 && err == null ? View.VISIBLE : View.GONE);
                    JSONObject ts = d.optJSONObject("tasks");
                    v.setTextViewText(R.id.lt, "할 일" + (ts == null ? "" : " " + ts.optInt("open")));
                    StringBuilder ev = new StringBuilder();
                    JSONArray it = d.optJSONArray("todayItems");
                    if (it != null) for (int i = 0; i < it.length(); i++) {
                        JSONObject x = it.optJSONObject(i);
                        if (x == null || !"cal".equals(x.optString("type"))) continue;
                        if (ev.length() > 0) ev.append(" · ");
                        ev.append(x.optString("time").isEmpty() ? "" : x.optString("time") + " ").append(x.optString("text"));
                    }
                    v.setTextViewText(R.id.ev, ev.length() == 0 ? "없음" : ev.toString());
                    v.setViewVisibility(R.id.evd, ev.length() == 0 ? View.GONE : View.VISIBLE);
                    JSONArray r = d.optJSONArray("recent");
                    int rn = r == null ? 0 : Math.min(2, r.length());
                    int[][] rcs = {{R.id.rci0, R.id.rc0}, {R.id.rci1, R.id.rc1}};
                    for (int i = 0; i < 2; i++) {
                        JSONObject x = i < rn ? r.optJSONObject(i) : null;
                        v.setViewVisibility(rcs[i][0], x == null ? View.GONE : View.VISIBLE);
                        v.setViewVisibility(rcs[i][1], x == null ? View.GONE : View.VISIBLE);
                        if (x == null) continue;
                        String k = x.optString("kind");
                        boolean call = k.contains("통화") || k.equals("call"), meet = k.contains("회의") || k.equals("meeting");
                        v.setImageViewResource(rcs[i][0], call ? (light ? R.drawable.wi_phone_l : R.drawable.wi_phone_d)
                                : meet ? (light ? R.drawable.wi_users_l : R.drawable.wi_users_d) : (light ? R.drawable.wi_msg_l : R.drawable.wi_msg_d));
                        v.setTextViewText(rcs[i][1], x.optString("title"));
                    }
                    v.setViewVisibility(R.id.rcn, rn == 0 ? View.VISIBLE : View.GONE);
                    v.setTextViewText(R.id.st, stLine(c, kind, err));
                    v.setOnClickPendingIntent(R.id.refresh, bc(c, Home.class, ACT_REFRESH, null, req + 1));
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=home", req + 2));
                    break;
                }
                case "para": {
                    JSONArray ps = d.optJSONArray("projects");
                    int[] icons = {R.id.pi0, R.id.pi1, R.id.pi2, R.id.pi3};
                    int[][] rows = {{R.id.pr0, R.id.pn0, R.id.ps0}, {R.id.pr1, R.id.pn1, R.id.ps1}, {R.id.pr2, R.id.pn2, R.id.ps2}, {R.id.pr3, R.id.pn3, R.id.ps3}};
                    int n = ps == null ? 0 : ps.length();
                    for (int i = 0; i < 4; i++) {
                        if (i < n) {
                            JSONObject p = ps.optJSONObject(i);
                            v.setViewVisibility(rows[i][0], View.VISIBLE);
                            v.setTextViewText(rows[i][1], p.optString("name"));
                            Object pg = p.opt("progress");
                            String st = p.optString("status");
                            v.setTextViewText(rows[i][2], st + (pg instanceof Number ? " · " + ((Number) pg).intValue() + "%" : ""));
                            boolean on = st.contains("진행");
                            v.setInt(rows[i][2], "setBackgroundResource", on ? (light ? R.drawable.wi_pill_on_l : R.drawable.wi_pill_on_d) : (light ? R.drawable.wi_pill_off_l : R.drawable.wi_pill_off_d));
                            v.setTextColor(rows[i][2], on ? (light ? 0xFFE3E0FF : 0xFF4A32B0) : (light ? 0xFFE0E0E6 : 0xFF4A4A55));
                            v.setImageViewResource(icons[i], on ? (light ? R.drawable.wi_target_l : R.drawable.wi_target_d) : (light ? R.drawable.wi_target_m_l : R.drawable.wi_target_m_d));
                            v.setOnClickPendingIntent(rows[i][0], openApp(c, "#note=" + Uri.encode(p.optString("path")), req + 10 + i));
                        } else {
                            v.setViewVisibility(rows[i][0], View.GONE);
                        }
                    }
                    v.setViewVisibility(R.id.pempty, n == 0 && err == null ? View.VISIBLE : View.GONE);
                    v.setTextViewText(R.id.pcount, "진행 중 " + d.optInt("doing", 0));
                    v.setTextViewText(R.id.pc, "영역 " + d.optInt("areas") + " · 자료 " + d.optInt("resources") + " · 보관 " + d.optInt("archives"));
                    v.setTextViewText(R.id.st, err != null ? stLine(c, kind, err) : "");
                    v.setOnClickPendingIntent(R.id.root, openApp(c, "#view=para", req + 1));
                    break;
                }
            }
            return v;
        }
    }
}
