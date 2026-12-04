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
