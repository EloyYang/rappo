#!/bin/bash
# 다른 사람에게 줄 맥 설치 파일 만들기:  bash make_dmg.sh [버전]  →  dist/Rappo.dmg
#   버전은 릴리스 태그에서 v 를 뺀 것 (예: 3.8.0-beta.3) — 앱에 RappoTag(v3.8.0-beta.3)로 적혀서
#   다른 맥의 자동 업데이트(app/Update.swift)가 이 값으로 새 버전인지 판단한다. 태그와 꼭 같게!
# - 앱(Rappo.app) 안에 프로그램 코드를 넣는다 (Contents/Resources/code).
#   처음 열면 설치 창이 떠서 녹취 폴더·볼트·로컬 AI 를 고르면 install.sh 를 대신 돌린다.
# - 내 맥 전용 설정(config.sh)·내 목소리/카톡 캐시(state/)·.git 은 넣지 않는다 (make_dist.sh 와 같은 기준).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"
VER="${1:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}"
VER="${VER:-0.0.0}"
SHORT="${VER%%-*}"          # 앱 정보에 보이는 버전은 숫자만 (3.8.0)
STAMP="$VER-$(git rev-parse --short HEAD 2>/dev/null || date +%s)$(git diff --quiet 2>/dev/null || echo "-dev$(date +%s)")"
ID="${RAPPO_DMG_ID:-app.rappo.mac}"
OUT="$HERE/dist"
TMP="$(mktemp -d)"
APP="$TMP/dmg/Rappo.app"
mkdir -p "$OUT" "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "앱 컴파일 중… (버전 $VER)"
swiftc -O -o "$APP/Contents/MacOS/Rappo" app/main.swift app/Rappo.swift app/Notch.swift app/Role.swift app/Update.swift app/KakaoFind.swift app/Failover.swift app/Offline.swift app/DeskWidgets.swift app/Unlock.swift app/SleepKey.swift
cp app/icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# 프로그램 코드 (배포 zip 과 같은 기준으로 개인 파일 제외)
rsync -a \
  --exclude config.sh --exclude state/ --exclude dist/ --exclude __pycache__/ --exclude .git --exclude .claude/ \
  --exclude .DS_Store --exclude '*.pyc' --exclude '._*' --exclude '/Rappo-server-mode/' \
  "$HERE/" "$APP/Contents/Resources/code/"
printf '%s\n' "$STAMP" >"$APP/Contents/Resources/code/.bundle-stamp"

cat >"$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleName</key><string>Rappo</string>
  <key>CFBundleDisplayName</key><string>Rappo</string>
  <key>CFBundleExecutable</key><string>Rappo</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$SHORT</string>
  <key>CFBundleVersion</key><string>$SHORT</string>
  <key>RappoTag</key><string>v$VER</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>챙길 날과 대화에서 정한 일정을 캘린더에 넣어요.</string>
  <key>NSCalendarsUsageDescription</key><string>챙길 날과 대화에서 정한 일정을 캘린더에 넣어요.</string>
  <key>CNInterval</key><string>1800</string>
</dict></plist>
EOF
# 한글 파일 이름은 NFD 로 맞춘 뒤 서명 (HFS+·Synology 가 NFC↔NFD 로 바꾸면 서명이 깨져 "손상됨"으로 뜨고, 자동 업데이트도 거부됨)
python3 - "$APP" <<'PYX'
import os, sys, unicodedata
for root, dirs, files in os.walk(sys.argv[1], topdown=False):
    for n in dirs + files:
        d = unicodedata.normalize("NFD", n)
        if d != n: os.rename(os.path.join(root, n), os.path.join(root, d))
PYX
xattr -cr "$APP"
# 'Rappo Local Signing' 인증서가 이 맥에 있으면 그것으로 서명 → 버전이 바뀌어도 서명 주체가 같아서
# 받는 맥의 전체 디스크 접근 권한이 업데이트 뒤에도 유지된다. 없으면 임시(ad-hoc) 서명 (업데이트마다 권한을 다시 줘야 할 수 있음)
SIGN="$(security find-certificate -c "Rappo Local Signing" -Z 2>/dev/null | awk '/SHA-1 hash:/{print $3; exit}')"
codesign --force --deep --sign "${SIGN:--}" --identifier "$ID" "$APP"
codesign --verify --deep --strict "$APP"

# 개인 경로가 들어갔으면 멈춤
if grep -rIl "$HOME" "$APP/Contents/Resources/code" >/dev/null 2>&1; then
  echo "⚠️  아래 파일에 내 맥 경로가 들어 있어 만들지 않았어요:"; grep -rIl "$HOME" "$APP/Contents/Resources/code"; rm -rf "$TMP"; exit 1
fi

# dmg: 앱 + 응용 프로그램 폴더 바로가기
ln -s /Applications "$TMP/dmg/Applications"
rm -f "$OUT/Rappo.dmg"
hdiutil create -quiet -volname "Rappo $VER" -srcfolder "$TMP/dmg" -fs APFS -format UDZO -ov "$OUT/Rappo.dmg"
# dmg 안의 앱 서명이 멀쩡한지 확인 (깨졌으면 배포하지 않음)
MNT="$(mktemp -d)"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MNT" "$OUT/Rappo.dmg"
if ! codesign --verify --deep --strict "$MNT/Rappo.app"; then
  hdiutil detach -quiet "$MNT"; rm -f "$OUT/Rappo.dmg"; echo "⚠️  dmg 안의 앱 서명이 깨졌어요. 만들지 않았어요."; exit 1
fi
hdiutil detach -quiet "$MNT"
rm -rf "$TMP"
echo "만듦: $OUT/Rappo.dmg"
echo "받는 사람: dmg 를 열고 Rappo 를 Applications 로 끌어다 놓은 뒤, 응용 프로그램에서 Rappo 열기"
