package app.rappo.android;

// 위젯의 빠른 추가: 홈 화면 위에 작은 창을 띄워 바로 적고 메인 맥에 저장한다 (앱을 열지 않음).
// 노트(기본 상태 '시작 전') · 회의 노트 · 할 일(마감: 없음/오늘/내일) · 프로젝트 · 캘린더 일정(오늘/내일 + 시각).
// 마이크는 폰의 음성 입력으로 받아 적는다. 종류 칸은 위젯과 같은 선 아이콘·색 (고른 칸은 보라 테두리).
import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.speech.RecognizerIntent;
import android.text.InputType;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONObject;

import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Calendar;
import java.util.Date;
import java.util.List;
import java.util.Locale;

public class QuickAddActivity extends Activity {
    static final String[] KINDS = {"note", "meeting", "task", "project", "event"};
    static final String[] LABELS = {"노트", "회의", "할 일", "프로젝트", "일정"};
    static final int[] ICONS = {R.drawable.wi_note_l, R.drawable.wi_users_l, R.drawable.wi_checkbox_l, R.drawable.wi_target_l, R.drawable.wi_calplus_l};
    static final int VOICE = 7;

    String kind = "note";
    int day = 0;                 // 할 일 마감 / 일정 날짜: -1 없음, 0 오늘, 1 내일
    EditText text, time;
    TextView err;
    Button save;
    final List<TextView> kindChips = new ArrayList<>(), dayChips = new ArrayList<>();
    LinearLayout dayRow;

    int dp(float v) { return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics())); }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        String k = getIntent().getStringExtra("kind");
        boolean voice = "voice".equals(k);
        if (k != null) for (String x : KINDS) if (x.equals(k)) kind = k;
        if (kind.equals("task")) day = -1;

        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(18), dp(16), dp(18), dp(14));
        box.setBackground(round(MainActivity.BG, MainActivity.LINE, 18));

        TextView title = label("라포에 추가", 16, MainActivity.FG);
        box.addView(title);

        LinearLayout kinds = new LinearLayout(this);
        kinds.setPadding(0, dp(10), 0, dp(8));
        for (int i = 0; i < KINDS.length; i++) {
            final String kk = KINDS[i];
            TextView c = chip(LABELS[i]);
            android.graphics.drawable.Drawable ic = getDrawable(ICONS[i]);
            ic.setBounds(0, 0, dp(17), dp(17));
            c.setCompoundDrawablesRelative(ic, null, null, null);
            c.setCompoundDrawablePadding(dp(6));
            c.setGravity(Gravity.CENTER_VERTICAL);
            c.setPadding(dp(11), dp(7), dp(13), dp(7));
            c.setOnClickListener(v -> { kind = kk; if (kk.equals("task")) day = -1; else if (day < 0) day = 0; paint(); });
            kindChips.add(c);
            kinds.addView(c, chipLp());
        }
        android.widget.HorizontalScrollView hs = new android.widget.HorizontalScrollView(this);
        hs.setHorizontalScrollBarEnabled(false);
        hs.addView(kinds);
        box.addView(hs);

        LinearLayout inRow = new LinearLayout(this);
        inRow.setGravity(Gravity.CENTER_VERTICAL);
        text = new EditText(this);
        text.setTextColor(MainActivity.FG);
        text.setHintTextColor(MainActivity.MUTED);
        text.setTextSize(16);
        text.setBackground(round(MainActivity.FIELD, MainActivity.LINE, 10));
        text.setPadding(dp(12), dp(10), dp(12), dp(10));
        text.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES);
        text.setImeOptions(EditorInfo.IME_ACTION_DONE);
        text.setOnEditorActionListener((v, a, e) -> { submit(); return true; });
        inRow.addView(text, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        android.widget.ImageView mic = new android.widget.ImageView(this);
        mic.setImageResource(R.drawable.wi_mic_l);
        mic.setPadding(dp(12), dp(8), dp(4), dp(8));
        mic.setContentDescription("음성으로 입력");
        mic.setOnClickListener(v -> listen());
        inRow.addView(mic, new LinearLayout.LayoutParams(dp(42), dp(42)));
        box.addView(inRow);

        dayRow = new LinearLayout(this);
        dayRow.setGravity(Gravity.CENTER_VERTICAL);
        dayRow.setPadding(0, dp(10), 0, 0);
        String[] dl = {"없음", "오늘", "내일"};
        for (int i = 0; i < 3; i++) {
            final int dd = i - 1;
            TextView c = chip(dl[i]);
            c.setOnClickListener(v -> { day = dd; paint(); });
            dayChips.add(c);
            dayRow.addView(c, chipLp());
        }
        time = new EditText(this);
        time.setHint("시각 14:00");
        time.setTextColor(MainActivity.FG);
        time.setHintTextColor(MainActivity.MUTED);
        time.setTextSize(14);
        time.setBackground(round(MainActivity.FIELD, MainActivity.LINE, 10));
        time.setPadding(dp(10), dp(6), dp(10), dp(6));
        time.setInputType(InputType.TYPE_CLASS_DATETIME | InputType.TYPE_DATETIME_VARIATION_TIME);
        dayRow.addView(time, new LinearLayout.LayoutParams(dp(110), ViewGroup.LayoutParams.WRAP_CONTENT));
        box.addView(dayRow);

        err = label("", 13, MainActivity.RED);
        err.setPadding(0, dp(6), 0, 0);
        err.setVisibility(View.GONE);
        box.addView(err);

        LinearLayout btns = new LinearLayout(this);
        btns.setGravity(Gravity.END);
        btns.setPadding(0, dp(12), 0, 0);
        Button cancel = button("취소", false);
        cancel.setOnClickListener(v -> finish());
        save = button("저장", true);
        save.setOnClickListener(v -> submit());
        btns.addView(cancel);
        LinearLayout.LayoutParams sp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(42));
        sp.leftMargin = dp(8);
        btns.addView(save, sp);
        box.addView(btns);

        setContentView(box);
        getWindow().setLayout((int) (getResources().getDisplayMetrics().widthPixels * 0.92), ViewGroup.LayoutParams.WRAP_CONTENT);
        getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        paint();
        text.requestFocus();
        if (voice) listen();
    }

    void paint() {
        for (int i = 0; i < KINDS.length; i++) {           // 종류: 고른 칸은 보라 테두리 (아이콘 색은 그대로)
            boolean on = KINDS[i].equals(kind);
            GradientDrawable g = round(MainActivity.FIELD, on ? MainActivity.ACCENT : MainActivity.LINE, 16);
            if (on) g.setStroke(dp(1.5f), MainActivity.ACCENT);
            kindChips.get(i).setBackground(g);
            kindChips.get(i).setTextColor(MainActivity.FG);
        }
        String[] hints = {"노트 이름 (비우면 오늘 날짜)", "회의 이름", "할 일", "프로젝트 이름", "일정 제목"};
        for (int i = 0; i < KINDS.length; i++) if (KINDS[i].equals(kind)) text.setHint(hints[i]);
        boolean dated = kind.equals("task") || kind.equals("event");
        dayRow.setVisibility(dated ? View.VISIBLE : View.GONE);
        dayChips.get(0).setVisibility(kind.equals("task") ? View.VISIBLE : View.GONE);
        for (int i = 0; i < 3; i++) chipOn(dayChips.get(i), day == i - 1);
        time.setVisibility(dated && day >= 0 ? View.VISIBLE : View.GONE);
        err.setVisibility(View.GONE);
    }

    void listen() {
        Intent i = new Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
                .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                .putExtra(RecognizerIntent.EXTRA_LANGUAGE, "ko-KR")
                .putExtra(RecognizerIntent.EXTRA_PROMPT, "말하면 적어요");
        try { startActivityForResult(i, VOICE); }
        catch (ActivityNotFoundException e) { showErr("이 폰에는 음성 입력이 없어요"); }
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (req != VOICE || res != RESULT_OK || data == null) return;
        ArrayList<String> r = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS);
        if (r != null && !r.isEmpty()) { text.setText(r.get(0)); text.setSelection(text.length()); }
    }

    void showErr(String m) { err.setText(m); err.setVisibility(View.VISIBLE); }

    void submit() {
        String t = text.getText().toString().trim();
        String tm = time.getText().toString().trim().replace('.', ':');
        if (tm.matches("\\d{1,2}")) tm = tm + ":00";
        if (tm.matches("\\d:\\d{2}")) tm = "0" + tm;
        if (!tm.isEmpty() && !tm.matches("([01]\\d|2[0-3]):[0-5]\\d")) { showErr("시각은 14:00 처럼 적어 주세요"); return; }
        if (t.isEmpty() && !kind.equals("note") && !kind.equals("meeting")) { showErr("내용을 적어 주세요"); return; }
        Calendar cal = Calendar.getInstance();
        if (day > 0) cal.add(Calendar.DAY_OF_MONTH, day);
        String date = new SimpleDateFormat("yyyy-MM-dd", Locale.KOREA).format(cal.getTime());
        String now = new SimpleDateFormat("yyyy-MM-dd HHmm", Locale.KOREA).format(new Date());
        String path;
        JSONObject body = new JSONObject();
        try {
            switch (kind) {
                case "task":
                    path = "/api/tasks";
                    body.put("text", t).put("prio", "보통");
                    if (day >= 0) body.put("due", date);
                    if (day >= 0 && !tm.isEmpty()) body.put("time", tm);
                    break;
                case "event": {
                    path = "/api/calendar/edit";
                    body.put("op", "add").put("title", t);
                    if (tm.isEmpty()) {
                        body.put("allDay", true).put("start", date + "T00:00").put("end", date + "T23:59");
                    } else {
                        int h = Integer.parseInt(tm.substring(0, 2)), m = Integer.parseInt(tm.substring(3));
                        String end = String.format(Locale.KOREA, "%02d:%02d", Math.min(h + 1, 23), h + 1 > 23 ? 59 : m);
                        body.put("allDay", false).put("start", date + "T" + tm).put("end", date + "T" + end);
                    }
                    break;
                }
                case "project":
                    path = "/api/note/new";
                    body.put("kind", "project").put("name", t).put("status", "시작 안 함");
                    break;
                case "meeting":
                    path = "/api/note/new";
                    body.put("kind", "note").put("name", "회의 " + (t.isEmpty() ? now : t)).put("auto", true).put("status", "진행 중");
                    break;
                default:
                    path = "/api/note/new";
                    body.put("kind", "note").put("name", t.isEmpty() ? now : t).put("auto", true).put("status", "시작 전");
            }
        } catch (Exception e) { showErr("내용이 맞지 않아요"); return; }
        save.setEnabled(false);
        save.setText("저장 중…");
        final String p = path;
        new Thread(() -> {
            String fail = null;
            try {
                String b = Net.base(this);
                Net.post(this, b, p, body);
            } catch (Net.Fail f) {
                fail = f.getMessage();
            } catch (Exception e) {
                fail = "메인 맥에 닿지 않아요";
            }
            final String ff = fail;
            runOnUiThread(() -> {
                if (isFinishing()) return;
                if (ff != null) {
                    save.setEnabled(true);
                    save.setText("저장");
                    showErr(ff);
                    return;
                }
                Toast.makeText(this, kind.equals("event") ? "일정을 넣었어요" : "라포에 저장했어요", Toast.LENGTH_SHORT).show();
                Widgets.refreshAll(this);
                finish();
            });
        }).start();
    }

    // ---------- 모양 ----------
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

    TextView chip(String s) {
        TextView c = label(s, 13, MainActivity.FG);
        c.setPadding(dp(12), dp(7), dp(12), dp(7));
        return c;
    }

    LinearLayout.LayoutParams chipLp() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.rightMargin = dp(6);
        return lp;
    }

    void chipOn(TextView c, boolean on) {
        c.setBackground(round(on ? MainActivity.ACCENT : MainActivity.FIELD, on ? MainActivity.ACCENT : MainActivity.LINE, 16));
        c.setTextColor(on ? Color.WHITE : MainActivity.FG);
    }

    Button button(String s, boolean primary) {
        Button b = new Button(this);
        b.setText(s);
        b.setAllCaps(false);
        b.setTextColor(primary ? Color.WHITE : MainActivity.FG);
        b.setBackground(round(primary ? MainActivity.ACCENT : MainActivity.FIELD, primary ? MainActivity.ACCENT : MainActivity.LINE, 10));
        b.setPadding(dp(18), 0, dp(18), 0);
        return b;
    }
}
