package app.rappo.android;

// 폰 오프라인 라포의 서버: 앱에 넣은 Python 으로 server.py 를 이 폰 안(127.0.0.1)에서만 돌린다.
// - 따로 떨어진 프로세스(:py)라, 끌 때 그 프로세스째 내려서 메모리를 모두 돌려준다.
// - 앱 화면을 보고 있고 메인 맥에 닿지 않을 때만 켠다 (Offline 이 켜고 끈다). 상시 실행·알림·깨우기 없음.
// - 표준 라이브러리와 서버 파일은 처음 한 번(또는 앱을 업데이트했을 때) 앱 안 저장소에 푼다.
import android.app.Service;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.os.IBinder;
import android.system.Os;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

public class PyService extends Service {
    static final String TAG = "RappoPy";
    static volatile boolean started;

    static native int run(String home, String[] args);

    @Override
    public IBinder onBind(Intent i) { return null; }

    @Override
    public int onStartCommand(Intent in, int flags, int id) {
        if (in == null || started) return START_NOT_STICKY;      // 시스템이 내렸으면 다시 띄우지 않는다
        started = true;
        final String key = in.getStringExtra("key"), vault = in.getStringExtra("vault"), user = in.getStringExtra("user"), wake = in.getStringExtra("wake");
        new Thread(() -> {
            try {
                File base = new File(getFilesDir(), "py");
                prepare(base);
                File state = new File(getFilesDir(), "pystate"), bridge = new File(getFilesDir(), "pybridge"), tmp = getCacheDir();
                state.mkdirs();
                bridge.mkdirs();
                Os.setenv("RAPPO_VAULT", vault, true);
                Os.setenv("RAPPO_STATE", state.getPath(), true);
                Os.setenv("RAPPO_BRIDGE", bridge.getPath(), true);
                Os.setenv("RAPPO_SERVER_PORT", String.valueOf(Offline.PORT), true);
                Os.setenv("RAPPO_SERVER_BIND", "127.0.0.1", true);
                Os.setenv("RAPPO_OFFLINE", "1", true);
                Os.setenv("RAPPO_OFFLINE_KEY", key, true);
                Os.setenv("RAPPO_OFFLINE_USER", user == null ? "" : user, true);
                Os.setenv("RAPPO_WAKE_NAS", wake == null ? "" : wake, true);   // 오프라인에서 '맥 깨우기'
                Os.setenv("RAPPO_WARM_SEC", "600", true);          // 미리 읽기는 10분에 한 번만 (배터리)
                Os.setenv("RAPPO_MAC_NAME", "폰", true);
                Os.setenv("HOME", getFilesDir().getPath(), true);
                Os.setenv("TMPDIR", tmp.getPath(), true);
                Os.setenv("PYTHONPYCACHEPREFIX", new File(base, "pyc").getPath(), true);
                System.loadLibrary("rappopy");
                Log.i(TAG, "서버를 켜요: " + vault);
                int code = run(base.getPath(), new String[]{"-u", "-X", "utf8", new File(base, "app/server.py").getPath()});
                Log.i(TAG, "서버가 끝났어요: " + code);
            } catch (Throwable t) {
                Log.e(TAG, "서버를 띄우지 못했어요", t);
            }
            stopSelf();
        }, "rappo-py").start();
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        super.onDestroy();
        // Python 은 한 프로세스에서 다시 띄울 수 없고, 메모리를 다 돌려주려면 프로세스째 내린다
        android.os.Process.killProcess(android.os.Process.myPid());
    }

    /** assets/py/{stdlib,app}.zip 을 base 아래에 푼다. 앱 버전이 같으면 건너뛴다. */
    void prepare(File base) throws Exception {
        PackageInfo pi = getPackageManager().getPackageInfo(getPackageName(), 0);
        String ver = pi.versionCode + ":" + pi.lastUpdateTime;
        File stamp = new File(base, ".ver");
        if (stamp.exists() && ver.equals(new String(java.nio.file.Files.readAllBytes(stamp.toPath()), "UTF-8"))) return;
        Log.i(TAG, "Python 을 푸는 중…");
        deleteTree(base);
        unzip("py/stdlib.zip", new File(base, "lib/python3.14"));
        unzip("py/app.zip", new File(base, "app"));
        try (FileOutputStream o = new FileOutputStream(stamp)) { o.write(ver.getBytes("UTF-8")); }
    }

    void unzip(String asset, File dest) throws Exception {
        String root = dest.getCanonicalPath() + File.separator;
        byte[] b = new byte[65536];
        try (InputStream in = getAssets().open(asset); ZipInputStream z = new ZipInputStream(in)) {
            ZipEntry e;
            while ((e = z.getNextEntry()) != null) {
                File f = new File(dest, e.getName());
                if (!f.getCanonicalPath().startsWith(root)) continue;   // ../ 막기
                if (e.isDirectory()) { f.mkdirs(); continue; }
                f.getParentFile().mkdirs();
                try (FileOutputStream o = new FileOutputStream(f)) {
                    int n;
                    while ((n = z.read(b)) > 0) o.write(b, 0, n);
                }
            }
        }
    }

    static void deleteTree(File f) {
        File[] k = f.listFiles();
        if (k != null) for (File x : k) deleteTree(x);
        f.delete();
    }
}
