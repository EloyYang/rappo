package app.rappo.android;

// 오늘 · PARA 위젯의 끌어서 넘기는 목록.
// - 안드로이드 12 이상: 줄을 위젯에 바로 담는다 (RemoteCollectionItems, 설정 화면 미리보기에도 그대로 보임).
// - 그 아래: 이 서비스가 마지막으로 받은 내용(cache_오늘/para)으로 줄을 만든다.
import android.appwidget.AppWidgetManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.view.View;
import android.widget.RemoteViews;
import android.widget.RemoteViewsService;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.List;

public final class WidgetList {
    private WidgetList() {}

    static final int MAX = 60;

    static RemoteViews head(Context c, boolean light, String left, String right) {
        RemoteViews v = new RemoteViews(c.getPackageName(), light ? R.layout.widget_li_head_l : R.layout.widget_li_head_d);
        v.setTextViewText(R.id.hl, left);
        v.setTextViewText(R.id.hr, right);
        return v;
    }

    static RemoteViews row(Context c, boolean light) {
        return new RemoteViews(c.getPackageName(), light ? R.layout.widget_li_row_l : R.layout.widget_li_row_d);
    }

    static void open(RemoteViews v, int id, String hash) {
        v.setOnClickFillInIntent(id, new Intent().putExtra("hash", hash).setData(Uri.parse("rappo://open/" + Uri.encode(hash))));
    }

    static RemoteViews event(Context c, boolean light, JSONObject x, boolean tomorrow) {
        RemoteViews v = row(c, light);
        v.setImageViewResource(R.id.dot, tomorrow ? (light ? R.drawable.wi_dot_violet_l : R.drawable.wi_dot_violet_d) : (light ? R.drawable.wi_dot_pink_l : R.drawable.wi_dot_pink_d));
        String tm = x.optString("time");
        v.setTextViewText(R.id.tm, tm.isEmpty() ? "종일" : tm);
        v.setTextViewText(R.id.tx, x.optString("text"));
        open(v, R.id.r, "#view=calendar");
        return v;
    }

    static RemoteViews note(Context c, boolean light, String text) {      // 회색 안내 줄 (일정 없음)
        RemoteViews v = row(c, light);
        v.setViewVisibility(R.id.dot, View.GONE);
        v.setViewVisibility(R.id.tm, View.GONE);
        v.setTextViewText(R.id.tx, text);
        v.setTextColor(R.id.tx, Widgets.Render.col(light, Widgets.Render.MUTED_L, Widgets.Render.MUTED_D));
        open(v, R.id.r, "#view=calendar");
        return v;
    }

    /** 위젯 종류별 줄들. */
    static List<RemoteViews> items(Context c, String kind, JSONObject d, boolean light) {
        List<RemoteViews> out = new ArrayList<>();
        if (d == null) return out;
        if (kind.equals("today")) {
            if (!d.has("events")) return out;
            JSONArray ev = d.optJSONArray("events");
            if (ev == null || ev.length() == 0) out.add(note(c, light, "오늘 일정 없음"));
            else for (int i = 0; i < ev.length() && out.size() < MAX; i++) out.add(event(c, light, ev.optJSONObject(i), false));
            JSONArray tm = d.optJSONArray("tomorrowEvents");
            if (d.has("tomorrow")) {
                int n = tm == null ? 0 : tm.length();
                out.add(head(c, light, n > 0 ? "내일 · " + n : "내일", Widgets.Render.shortDate(d.optString("tomorrow"), "")));
                if (n == 0) out.add(note(c, light, "내일 일정 없음"));
                else for (int i = 0; i < n && out.size() < MAX; i++) out.add(event(c, light, tm.optJSONObject(i), true));
            }
            int mc = d.optInt("mailCount", 0);
            if (mc > 0) {
                RemoteViews v = row(c, light);
                v.setImageViewResource(R.id.dot, light ? R.drawable.wi_dot_blue_l : R.drawable.wi_dot_blue_d);
                v.setViewVisibility(R.id.tm, View.GONE);
                v.setTextViewText(R.id.tx, "확인할 메일 " + mc);
                open(v, R.id.r, "#view=home");
                out.add(v);
            }
        } else if (kind.equals("para")) {
            String today = d.optString("today", "");
            JSONArray ns = d.optJSONArray("notes"), ps = d.optJSONArray("projects");
            int nn = ns == null ? 0 : ns.length(), pn = ps == null ? 0 : ps.length();
            if (nn > 0) out.add(head(c, light, "노트", ""));
            for (int i = 0; i < nn; i++) {
                JSONObject x = ns.optJSONObject(i);
                RemoteViews v = row(c, light);
                v.setViewVisibility(R.id.ic, View.VISIBLE);
                v.setImageViewResource(R.id.ic, light ? R.drawable.wi_note_m_l : R.drawable.wi_note_m_d);
                v.setViewVisibility(R.id.dot, View.GONE);
                v.setViewVisibility(R.id.tm, View.GONE);
                v.setTextViewText(R.id.tx, x.optString("name"));
                v.setTextViewTextSize(R.id.tx, android.util.TypedValue.COMPLEX_UNIT_SP, 13);
                String du = Widgets.Render.shortDue(x.optString("end"), today);
                if (!du.isEmpty()) {
                    v.setViewVisibility(R.id.rt, View.VISIBLE);
                    v.setTextViewText(R.id.rt, du);
                    v.setTextColor(R.id.rt, Widgets.Render.dueColor(du, light));
                }
                v.setViewVisibility(R.id.pl, View.VISIBLE);
                Widgets.Render.pillOn(v, R.id.pl, x.optString("status"), x.optString("status").contains("진행"), light);
                open(v, R.id.r, "#note=" + Uri.encode("vault:" + x.optString("path")));      // PARA 경로는 볼트 기준
                out.add(v);
            }
            if (pn > 0) out.add(head(c, light, "프로젝트", ""));
            for (int i = 0; i < pn; i++) {
                JSONObject x = ps.optJSONObject(i);
                RemoteViews v = row(c, light);
                v.setViewVisibility(R.id.ic, View.VISIBLE);
                v.setImageViewResource(R.id.ic, light ? R.drawable.wi_target_l : R.drawable.wi_target_d);
                v.setViewVisibility(R.id.dot, View.GONE);
                v.setViewVisibility(R.id.tm, View.GONE);
                v.setTextViewText(R.id.tx, x.optString("name"));
                v.setTextViewTextSize(R.id.tx, android.util.TypedValue.COMPLEX_UNIT_SP, 13);
                Object pg = x.opt("progress");
                v.setViewVisibility(R.id.pl, View.VISIBLE);
                Widgets.Render.pillOn(v, R.id.pl, pg instanceof Number ? ((Number) pg).intValue() + "%" : "진행 중", true, light);
                open(v, R.id.r, "#note=" + Uri.encode("vault:" + x.optString("path")));      // PARA 경로는 볼트 기준
                out.add(v);
            }
        }
        return out;
    }

    /** 위젯의 목록 칸에 줄을 붙이고, 줄을 누르면 앱의 그 화면이 열리게. */
    static void attach(Context c, RemoteViews v, String kind, int id, JSONObject d, boolean light, int req) {
        Intent t = new Intent(c, MainActivity.class).setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        int fl = android.app.PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 31 ? android.app.PendingIntent.FLAG_MUTABLE : 0);
        v.setPendingIntentTemplate(R.id.list, android.app.PendingIntent.getActivity(c, req + 50, t, fl));
        if (Build.VERSION.SDK_INT >= 31) {
            RemoteViews.RemoteCollectionItems.Builder b = new RemoteViews.RemoteCollectionItems.Builder().setViewTypeCount(4);
            List<RemoteViews> l = items(c, kind, d, light);
            for (int i = 0; i < l.size(); i++) b.addItem(i, l.get(i));
            v.setRemoteAdapter(R.id.list, b.build());
        } else {
            Intent s = new Intent(c, Service.class).putExtra("kind", kind).putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id);
            s.setData(Uri.parse("rappo://list/" + kind + "/" + id + "/" + (light ? "l" : "d")));
            v.setRemoteAdapter(R.id.list, s);
        }
    }

    /** 안드로이드 11 이하용: 마지막으로 받은 내용으로 줄을 만든다. */
    public static class Service extends RemoteViewsService {
        @Override
        public RemoteViewsFactory onGetViewFactory(Intent in) {
            final String kind = in.getStringExtra("kind") == null ? "today" : in.getStringExtra("kind");
            final int id = in.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, 0);
            final Context c = getApplicationContext();
            return new RemoteViewsFactory() {
                List<RemoteViews> l = new ArrayList<>();
                public void onCreate() { }
                public void onDataSetChanged() {
                    JSONObject d;
                    try { d = new JSONObject(Widgets.wp(c).getString("cache_" + kind, "{}")); } catch (Exception e) { d = new JSONObject(); }
                    boolean light = Widgets.Render.lightText(c, Widgets.Render.alpha(c, id), Widgets.Render.tone(c, id));
                    l = items(c, kind, d, light);
                }
                public void onDestroy() { l.clear(); }
                public int getCount() { return l.size(); }
                public RemoteViews getViewAt(int i) { return i < l.size() ? l.get(i) : null; }
                public RemoteViews getLoadingView() { return null; }
                public int getViewTypeCount() { return 4; }
                public long getItemId(int i) { return i; }
                public boolean hasStableIds() { return false; }
            };
        }
    }
}
