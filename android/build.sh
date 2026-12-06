#!/bin/bash
# 라포 안드로이드 앱(APK) 빌드 — Gradle 없이 Android SDK 도구만으로.
#   필요: JDK 17+ (java·javac·keytool), Android SDK (platforms/android-35, build-tools)
#   bash android/build.sh          → android/dist/rappo.apk
# 서명 키는 android/.keystore (처음에 만들고, 저장소에는 올리지 않음). 같은 키로 서명해야 폰에서 업데이트 설치가 된다.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
PLAT="$SDK/platforms/android-35/android.jar"
BT="$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)"
[ -f "$PLAT" ] || { echo "Android SDK platforms/android-35 가 없어요 ($SDK)"; exit 1; }
# Homebrew 의 openjdk@17 은 PATH 에 안 걸려 있을 수 있어서 직접 찾는다
for j in "${JAVA_HOME:-}/bin" /opt/homebrew/opt/openjdk@17/bin /opt/homebrew/opt/openjdk/bin /usr/local/opt/openjdk@17/bin; do
  [ -x "$j/javac" ] && { export PATH="$j:$PATH"; break; }
done
javac -version >/dev/null 2>&1 || { echo "JDK(javac) 가 없어요 — brew install openjdk@17"; exit 1; }
OUT="$HERE/build"; DIST="$HERE/dist"
rm -rf "$OUT"; mkdir -p "$OUT/res" "$OUT/gen" "$OUT/classes" "$OUT/dex" "$DIST"

echo "· 리소스"
"$BT/aapt2" compile --dir "$HERE/res" -o "$OUT/res/res.zip"
"$BT/aapt2" link -o "$OUT/base.apk" -I "$PLAT" --manifest "$HERE/AndroidManifest.xml" \
  --java "$OUT/gen" --min-sdk-version 26 --target-sdk-version 35 --version-code 1 --version-name 0.1 \
  "$OUT/res/res.zip" --auto-add-overlay

echo "· 자바 컴파일"
javac -source 17 -target 17 -encoding UTF-8 -Xlint:-options -classpath "$PLAT" -d "$OUT/classes" \
  $(find "$HERE/src" "$OUT/gen" -name '*.java')

echo "· DEX"
"$BT/d8" --release --min-api 26 --lib "$PLAT" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
cp "$OUT/base.apk" "$OUT/unsigned.apk"
(cd "$OUT/dex" && zip -q -j "$OUT/unsigned.apk" classes.dex)

# ---- 오프라인 라포: 앱에 넣는 Python + 서버 (PyService) ----
# python.org 공식 안드로이드용 Python (arm64) — 받은 파일은 SHA-256 으로 확인한다. 연결부(rappopy.c)는 NDK 로 컴파일.
PYVER=3.14.9
PYSHA=e2601ffefb36bd34f49e8743d7ba3dad793bb4478fe879d45773311868b85cc5
NDKVER=27.3.13750724
CACHE="$HERE/.py-cache"
TGZ="$CACHE/python-$PYVER-aarch64-linux-android.tar.gz"
NDK="$SDK/ndk/$NDKVER"
CC="$(ls "$NDK"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android26-clang 2>/dev/null | head -1)"
[ -x "$CC" ] || { echo "Android NDK $NDKVER 가 없어요 — sdkmanager --install \"ndk;$NDKVER\""; exit 1; }
mkdir -p "$CACHE"
if ! [ -f "$TGZ" ] || [ "$(shasum -a 256 "$TGZ" | cut -d' ' -f1)" != "$PYSHA" ]; then
  echo "· Python $PYVER (안드로이드용) 받기"
  curl -sSfL -o "$TGZ.part" "https://www.python.org/ftp/python/$PYVER/python-$PYVER-aarch64-linux-android.tar.gz"
  [ "$(shasum -a 256 "$TGZ.part" | cut -d' ' -f1)" = "$PYSHA" ] || { rm -f "$TGZ.part"; echo "받은 Python 파일의 SHA-256 이 맞지 않아요"; exit 1; }
  mv "$TGZ.part" "$TGZ"
fi
echo "· Python 넣기"
PY="$OUT/py"; mkdir -p "$PY/x" "$PY/lib/arm64-v8a" "$PY/assets/py"
tar -xzf "$TGZ" -C "$PY/x" prefix/lib prefix/include
P="$PY/x/prefix"
STD="$P/lib/python3.14"
# 서버가 쓰지 않는 큰 것들은 뺀다 (시험·그래픽·설치 도구·SSL·SQLite 등)
( cd "$STD" && rm -rf test idlelib tkinter turtledemo turtle.py ensurepip pydoc_data config-3.14-* site-packages venv \
    sqlite3 curses dbm/sqlite3.py _pyrepl __phello__ lib2to3 \
    lib-dynload/_test* lib-dynload/xx* lib-dynload/_ctypes_test* lib-dynload/_sqlite3* lib-dynload/_ssl* \
    lib-dynload/_interp* lib-dynload/_remote_debugging* lib-dynload/_curses* lib-dynload/_tkinter* 2>/dev/null
  find . -name __pycache__ -prune -exec rm -rf {} + ; find . -name "*.pyc" -delete
  zip -q -r -9 "$PY/assets/py/stdlib.zip" . )
# 서버: server.py · vaultfs.py · web (메인 맥과 같은 파일)
( cd "$HERE/.." && zip -q -r -9 "$PY/assets/py/app.zip" server.py vaultfs.py web -x "*/__pycache__/*" "*.DS_Store" )
"$CC" -shared -fPIC -O2 -Wall -Werror -I"$P/include/python3.14" "$HERE/py/rappopy.c" -L"$P/lib" -lpython3.14 -llog \
  -Wl,-z,max-page-size=16384 -o "$PY/lib/arm64-v8a/librappopy.so"
cp "$P/lib/libpython3.14.so" "$P/lib/libcrypto_python.so" "$PY/lib/arm64-v8a/"
"$(dirname "$CC")/llvm-strip" --strip-unneeded "$PY/lib/arm64-v8a/"*.so
(cd "$PY" && zip -q -0 -r "$OUT/unsigned.apk" assets && zip -q -r "$OUT/unsigned.apk" lib)
"$BT/zipalign" -f -p 4 "$OUT/unsigned.apk" "$OUT/aligned.apk"

echo "· 서명"
KS="$HERE/.keystore"
if [ ! -f "$KS" ]; then
  PASS="$(openssl rand -hex 16)"
  keytool -genkeypair -keystore "$KS" -storepass "$PASS" -keypass "$PASS" -alias rappo -keyalg RSA -keysize 3072 \
    -validity 10000 -dname "CN=Rappo" >/dev/null
  printf '%s' "$PASS" >"$KS.pass"; chmod 600 "$KS" "$KS.pass"
fi
"$BT/apksigner" sign --ks "$KS" --ks-key-alias rappo --ks-pass "file:$KS.pass" --out "$DIST/rappo.apk" "$OUT/aligned.apk"
"$BT/apksigner" verify "$DIST/rappo.apk"
echo "✅ $DIST/rappo.apk"
