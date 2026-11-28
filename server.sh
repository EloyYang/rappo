#!/bin/zsh
# 메인 맥에서 Rappo 서버 켜기: 다른 맥·아이패드가 브라우저로 접속해서 라포 홈 · 할 일 · 메일 · 검색을 쓴다.
cd "$(dirname "$0")"
[ -f config.sh ] && source config.sh
exec python3 server.py
