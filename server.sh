#!/bin/bash
# Rappo 서버 켜기 (메인 맥): 다른 맥·아이패드·폰이 브라우저로 접속해서 라포 홈 · 할 일 · PARA · 연락 · AI 를 쓴다.
# 보통은 메뉴바 앱의 '다른 기기에서 접속 허용'이 부른다. 직접:  ./server.sh   (계정 관리: ./server.sh adduser 아이디)
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/config.sh" ]; then . "$HERE/config.sh"
elif [ -n "${RAPPO_CONFIG:-}" ] && [ -f "$RAPPO_CONFIG" ]; then . "$RAPPO_CONFIG"   # 앱이 알려 준 설정 (서버 폴더가 따로일 때)
fi
# Rappo.app 설정 창에서 지정한 값(APP_RAPPO_*)이 있으면 그것이 우선 (run.sh 와 같은 규칙)
for k in VAULT AI AI_MODEL LOCAL_ENGINE MLX_URL; do
  v="APP_RAPPO_$k"
  [ -n "${!v}" ] && export "RAPPO_$k=${!v}"
done
: "${RAPPO_HOME:=$HOME/.venvs/rappo}"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
PY="$RAPPO_HOME/bin/python"
[ -x "$PY" ] || PY="$(command -v python3)"
exec "$PY" -u "$HERE/server.py" "$@"
