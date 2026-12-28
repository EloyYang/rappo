"""Rappo 서버 모드: 메인 맥이 볼트를 들고 있고, 다른 맥·아이패드는 브라우저로 접속해서 쓴다 (노션처럼).

  메인 맥   ./server.sh            → http://<메인 맥 주소>:8790 (처음엔 이 맥에서 계정 만들기)
  다른 기기  브라우저로 그 주소 → 로그인 → 라포 홈 · 할 일 · PARA · 연락 · 메일 · 검색 · AI

볼트 파일은 메인 맥에만 있으면 된다. 다른 기기는 화면만 받아 보고, 할 일을 고치면 메인 맥의 '할 일.md' 가 바뀐다
(옵시디언 플러그인과 같은 한 줄 형식이라 메인 맥 옵시디언에서도 그대로 보인다).

보안
- NAS 처럼 아이디 · 비밀번호. 첫 계정은 메인 맥(127.0.0.1)에서만 만들 수 있다. 비밀번호는 PBKDF2 해시로만 저장.
- 같은 집·사무실 네트워크와 Tailscale(100.64.0.0/10) 주소에서 온 요청만 받는다. 공인 IP 에서 온 요청은 거절.
  (공유기 포트포워딩을 하지 않는 한 밖에서는 닿지도 않는다.)
- 로그인을 여러 번 틀리면 그 주소는 잠시 막는다. 로그인 쿠키는 HttpOnly · SameSite=Strict.

환경 변수 (config.sh 와 같은 이름)
  RAPPO_VAULT, RAPPO_BASE      볼트와 그 안의 저장 폴더
  RAPPO_SERVER_PORT            기본 8790
  RAPPO_SERVER_BIND            기본 0.0.0.0 (이 맥에서만 쓰려면 127.0.0.1)
"""
from __future__ import annotations

import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
import unicodedata
from datetime import date, datetime, timedelta
from http import HTTPStatus
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

from vaultfs import real

HERE = Path(__file__).resolve().parent
VAULT = Path(os.path.expanduser(os.environ.get("RAPPO_VAULT", ""))).resolve() if os.environ.get("RAPPO_VAULT") else None
if VAULT:
    VAULT = real(VAULT)      # 디스크에 있는 이름으로 — NAS 는 한글 NFC/NFD 를 다른 이름으로 봐서, 아니면 목록의 파일이 안 열림
BASE = os.environ.get("RAPPO_BASE", "").strip() or "2. Areas/통화기록"
PORT = int(os.environ.get("RAPPO_SERVER_PORT", "8790"))
BIND = os.environ.get("RAPPO_SERVER_BIND", "0.0.0.0")
# 오프라인 모드: 접속 맥이 메인 맥에 닿지 않을 때, 이 맥의 동기화 폴더(NAS 가 맞춰 주는 볼트)로 띄우는 라포.
# 이 맥 안(127.0.0.1)에서만, 접속 맥에 로그인해 둔 계정으로 열고, 정리·AI·맥 명령은 메인 맥이 켜질 때까지 쉰다.
OFFLINE = os.environ.get("RAPPO_OFFLINE") == "1"
OFFLINE_USER = os.environ.get("RAPPO_OFFLINE_USER", "")
# 메뉴바 앱(맥 위젯)이 이 맥 안에서 부를 때 쓰는 열쇠 — 앱이 켤 때마다 새로 만들어 알려 준다
APP_KEY = os.environ.get("RAPPO_APP_KEY", "")
OFFLINE_KEY = os.environ.get("RAPPO_OFFLINE_KEY", "")     # 폰 오프라인: 앱이 띄울 때마다 새로 만든 열쇠 (같은 폰의 다른 앱이 127.0.0.1 로 못 들어오게)
WARM_SEC = max(30, int(os.environ.get("RAPPO_WARM_SEC", "120") or 120))
OFFLINE_MSG = "오프라인이에요 — 메인 맥이 켜지면 할 수 있어요"
# 맥 깨우기: NAS 의 nas/wake.py 주소들. 메인 맥은 state/wake.json {"nas": [...]} 에, 폰 오프라인은 앱이 RAPPO_WAKE_NAS 로 넘김
WAKE_NAS = [x.strip() for x in os.environ.get("RAPPO_WAKE_NAS", "").split(",") if x.strip()]
OFFLINE_BLOCK = {"/api/mac", "/api/ai", "/api/convsum", "/api/mailsum", "/api/handover", "/api/setup", "/api/password"}
STATE = Path(os.environ.get("RAPPO_STATE", str(HERE / "state")))
# 메뉴바 앱과 주고받는 곳 (앱이 RAPPO_BRIDGE 로 알려 줌). 명령은 app-cmd/*.json, 상태는 app-status.json
BRIDGE = Path(os.environ.get("RAPPO_BRIDGE") or os.path.expanduser("~/Library/Application Support/Rappo/bridge"))
WEB = HERE / "web"
WEEK = "월화수목금토일"

# ---------- 접속 보안 ----------
PRIVATE_NETS = [ipaddress.ip_network(n) for n in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16",
    "100.64.0.0/10",                       # Tailscale
    "::1/128", "fc00::/7", "fe80::/10", "fd7a:115c:a1e0::/48")]
FAILS: dict[str, list[float]] = {}
FAIL_MAX, FAIL_WINDOW = 8, 600              # 10분에 8번 틀리면 그 주소는 10분 쉼
COOKIE = "rappo_session"
SESSION_DAYS = 365           # '로그인 상태 유지': 1년, 쓸 때마다 다시 1년 (사실상 다시 로그인할 일 없음)
SHORT_HOURS = 12             # 유지 안 함: 브라우저를 닫거나 12시간이면 끝
PBKDF2_ITER = 300_000
ID_RE = re.compile(r"[A-Za-z0-9._-]{2,32}")
ACC_LOCK = threading.Lock()


# ---------- 계정 (NAS 처럼 아이디 · 비밀번호) ----------
# state/server-users.json    아이디 → 소금·PBKDF2 해시 (비밀번호 자체는 어디에도 남기지 않음), 권한 600
# state/server-sessions.json 로그인 쿠키의 해시 → 아이디·만료 (서버를 다시 켜도 로그인 유지)
def _rw(name: str, data=None):
    p = STATE / name
    if data is None:
        try:
            return json.loads(p.read_text(encoding="utf-8"))
        except Exception:
            return {}
    STATE.mkdir(parents=True, exist_ok=True)
    os.chmod(STATE, 0o700)                    # 계정·로그인 폴더는 이 맥 사용자만
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")
    os.chmod(tmp, 0o600)
    tmp.replace(p)


def _hash(pw: str, salt: bytes, it: int = PBKDF2_ITER) -> str:
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, it).hex()


def users() -> dict:
    return _rw("server-users.json").get("users", {})


def check_new(uid: str, pw: str):
    if not ID_RE.fullmatch(uid or ""):
        raise ValueError("아이디는 영문·숫자·._- 로 2~32자예요")
    if len(pw or "") < 8:
        raise ValueError("비밀번호는 8자 이상으로 해 주세요")


def set_password(uid: str, pw: str, admin: bool | None = None):
    check_new(uid, pw)
    with ACC_LOCK:
        d = _rw("server-users.json") or {}
        us = d.setdefault("users", {})
        u = us.get(uid, {"created": datetime.now().isoformat(timespec="seconds"), "admin": False})
        salt = secrets.token_bytes(16)
        u.update(salt=salt.hex(), hash=_hash(pw, salt), iter=PBKDF2_ITER)
        if admin is not None:
            u["admin"] = admin
        us[uid] = u
        _rw("server-users.json", d)


def verify(uid: str, pw: str) -> bool:
    u = users().get(uid)
    if not u:
        _hash(pw or "", b"rappo-dummy-salt")          # 없는 아이디도 같은 시간이 걸리게
        return False
    return hmac.compare_digest(_hash(pw or "", bytes.fromhex(u["salt"]), u.get("iter", PBKDF2_ITER)), u["hash"])


def _sid_key(sid: str) -> str:
    return hashlib.sha256(sid.encode()).hexdigest()


def new_session(uid: str, keep: bool = True) -> str:
    sid = secrets.token_urlsafe(32)
    with ACC_LOCK:
        ss = _rw("server-sessions.json")
        now = time.time()
        ss = {k: v for k, v in ss.items() if v.get("exp", 0) > now}
        ss[_sid_key(sid)] = {"user": uid, "keep": keep, "exp": now + (SESSION_DAYS * 86400 if keep else SHORT_HOURS * 3600)}
        _rw("server-sessions.json", ss)
    return sid


def session_info(sid: str) -> dict:
    if not sid:
        return {}
    v = _rw("server-sessions.json").get(_sid_key(sid))
    if not v or v.get("exp", 0) < time.time() or v.get("user") not in users():
        return {}
    return v


def session_user(sid: str) -> str:
    return session_info(sid).get("user", "")


def renew_session(sid: str) -> bool:
    """'로그인 상태 유지'면 쓸 때마다 만료를 다시 1년 뒤로 (파일은 하루에 한 번만 고침)."""
    now = time.time()
    with ACC_LOCK:
        ss = _rw("server-sessions.json")
        v = ss.get(_sid_key(sid))
        if not v or not v.get("keep", True) or v.get("exp", 0) < now:
            return False
        if v["exp"] - now < SESSION_DAYS * 86400 - 86400:
            v["exp"] = now + SESSION_DAYS * 86400
            _rw("server-sessions.json", ss)
    return True


def end_sessions(sid: str = "", user: str = ""):
    with ACC_LOCK:
        ss = _rw("server-sessions.json")
        ss = {k: v for k, v in ss.items() if k != _sid_key(sid) and (not user or v.get("user") != user)}
        _rw("server-sessions.json", ss)


def allowed_ip(ip: str) -> bool:
    try:
        a = ipaddress.ip_address(ip.split("%")[0])
    except ValueError:
        return False
    if getattr(a, "ipv4_mapped", None):
        a = a.ipv4_mapped
    return any(a in n for n in PRIVATE_NETS)


def lan_address() -> str:
    """이 맥의 집·사무실 와이파이(사설망) 주소. VPN·Tailscale 주소는 빼고, 없으면 빈 문자열."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as so:
            so.connect(("192.0.2.1", 9))       # 패킷은 안 나감 — 기본 경로의 내 주소만 알아냄
            ip = so.getsockname()[0]
        a = ipaddress.ip_address(ip)
        if a.is_private and a not in ipaddress.ip_network("100.64.0.0/10") and not a.is_loopback:
            return ip
    except OSError:
        pass
    return ""


def allowed_host(host: str) -> bool:
    """Host 머리글 검사 — DNS 리바인딩 막기. 남의 도메인(evil.example)이 이 맥 주소로 바뀌어 들어와도
    브라우저가 보내는 Host 는 그 도메인이라 여기서 거절된다. 허용: 사설 IP 숫자 주소 · localhost · 이 맥 이름(.local) ·
    Tailscale 이름(*.ts.net) · RAPPO_SERVER_HOSTS 에 적은 이름."""
    h = (host or "").strip().lower()
    if not h:
        return False
    if h.startswith("["):
        name = h[1:h.find("]")] if "]" in h else ""
    else:
        name = h.rsplit(":", 1)[0] if h.count(":") == 1 else h
    if not name or len(name) > 253:
        return False
    try:
        ipaddress.ip_address(name.split("%")[0])
        return allowed_ip(name)              # 숫자 주소면 사설망 주소만
    except ValueError:
        pass
    me = socket.gethostname().lower()
    extra = {x.strip().lower() for x in os.environ.get("RAPPO_SERVER_HOSTS", "").split(",") if x.strip()}
    return (name in ("localhost", me, me.split(".")[0], me.split(".")[0] + ".local") or name in extra
            or name.endswith(".ts.net") or (name.endswith(".local") and re.fullmatch(r"[a-z0-9-]+\.local", name) is not None))


def locked(ip: str) -> bool:
    now = time.time()
    FAILS[ip] = [t for t in FAILS.get(ip, []) if now - t < FAIL_WINDOW]
    return len(FAILS[ip]) >= FAIL_MAX


# ---------- 할 일 (<base>/할 일.md — 옵시디언 플러그인과 같은 형식) ----------
TASK_LINE = re.compile(r"^(\s*)-\s+\[(.)\]\s+(.*)$")
TASK_MARK = re.compile(r"\s*(⏫|🔼|🔽|📅|⏰|👤|💬|🔗|📝|🆔)\s*")
PRIO_SYM = {"높음": "⏫", "보통": "🔼", "낮음": "🔽"}
PRIO_OF = {v: k for k, v in PRIO_SYM.items()}
FIELD = {"📅": "due", "⏰": "time", "👤": "who", "💬": "ctx", "🔗": "link", "📝": "note", "🆔": "id"}
TASKS_HEAD = """---
tags: [할일]
---
# ✅ 할 일

Rappo 가 통화·카톡에서 **내가 하기로 정한 일**과 확정된 약속을 모아요. 대시보드의 ✅ 할 일 칸에서 우선순위를 바꾸거나 고치고 지울 수 있어요.
직접 적어도 돼요: `- [ ] 할 일 🔼 📅 2026-12-03 👤 홍길동 💬 메모` (⏫ 높음 · 🔼 보통 · 🔽 낮음)

## 목록
"""
LOCK = threading.Lock()


def root() -> Path:
    return real(VAULT / BASE)          # 디스크에 있는 이름으로 (NAS 가 한글 NFC/NFD 를 다르게 볼 때)


def vp(*parts: str) -> Path:
    """통화기록 폴더 아래 경로 — 이름은 디스크에 실제로 있는 것으로."""
    return real(root().joinpath(*parts))


def tasks_path() -> Path:
    return vp("할 일.md")


def parse_task(raw: str, line: int) -> dict | None:
    m = TASK_LINE.match(raw)
    if not m:
        return None
    t = {"line": line, "raw": raw, "status": m.group(2), "text": "", "prio": "", "due": "", "time": "",
         "who": "", "ctx": "", "link": "", "note": "", "id": ""}
    body = m.group(3)
    marks = list(TASK_MARK.finditer(body))
    t["text"] = (body[:marks[0].start()] if marks else body).strip()
    for i, k in enumerate(marks):
        v = body[k.end():marks[i + 1].start() if i + 1 < len(marks) else len(body)].strip()
        s = k.group(1)
        if s in PRIO_OF:
            t["prio"] = PRIO_OF[s]
        else:
            t[FIELD[s]] = v
    t["src"] = "call" if "통화" in t["link"] else "kakao" if "카톡" in t["link"] else "mail" if "메일" in t["link"] else "me"
    t["key"] = t["id"] or "L" + hashlib.sha1(raw.encode()).hexdigest()[:8]
    return t


def task_line(t: dict) -> str:
    p = [f"- [{t.get('status') or ' '}] {t['text'].strip()}"]
    if t.get("prio"):
        p.append(PRIO_SYM[t["prio"]])
    if t.get("due"):
        p.append(f"📅 {t['due']}")
        if t.get("time"):
            p.append(f"⏰ {t['time']}")
    for sym, f in (("👤", "who"), ("💬", "ctx"), ("🔗", "link"), ("📝", "note"), ("🆔", "id")):
        if t.get(f):
            p.append(f"{sym} {t[f]}")
    return " ".join(p)


def load_tasks() -> list[dict]:
    p = tasks_path()
    if not p.exists():
        return []
    out = []
    for i, l in enumerate(p.read_text(encoding="utf-8").split("\n")):
        t = parse_task(l, i)
        if t:
            out.append(t)
    return out


def clean_task(d: dict) -> dict:
    """브라우저에서 온 값 — 줄바꿈·형식 기호를 지워 한 줄을 깨뜨리지 못하게."""
    def s(v, n=200):
        return TASK_MARK.sub(" ", re.sub(r"[\r\n\t]+", " ", str(v or ""))).strip()[:n]
    out = {"text": s(d.get("text"), 120)}
    if d.get("prio") in PRIO_SYM:
        out["prio"] = d["prio"]
    due = str(d.get("due") or "")
    out["due"] = due if re.fullmatch(r"\d{4}-\d{2}-\d{2}", due) else ""
    tm = str(d.get("time") or "")
    out["time"] = tm if re.fullmatch(r"\d{2}:\d{2}", tm) else ""
    out["who"], out["ctx"] = s(d.get("who"), 40), s(d.get("ctx"), 120)
    return out


def add_task(d: dict) -> dict:
    t = clean_task(d)
    if not t["text"]:
        raise ValueError("할 일을 적어 주세요")
    t.update(status=" ", prio=t.get("prio") or "보통", id=secrets.token_hex(3), link="", note="")
    try:
        nm = make_task_note(t)
        if nm:
            t["note"] = f"[[{nm}]]"
    except Exception:
        pass
    line = task_line(t)
    with LOCK:
        p = tasks_path()
        text = p.read_text(encoding="utf-8") if p.exists() else TASKS_HEAD
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text.rstrip("\n") + "\n" + line + "\n", encoding="utf-8")
    return parse_task(line, -1)


def update_task(key: str, d: dict) -> dict:
    with LOCK:
        p = tasks_path()
        ls = p.read_text(encoding="utf-8").split("\n")
        for i, l in enumerate(ls):
            t = parse_task(l, i)
            if t and t["key"] == key:
                break
        else:
            raise KeyError(key)
        ch = {}
        if d.get("status") in (" ", "x", "-"):
            ch["status"] = d["status"]
        if any(k in d for k in ("text", "prio", "due", "time", "who", "ctx")):
            c = clean_task({**t, **d})
            if not c["text"]:
                raise ValueError("할 일을 적어 주세요")
            ch.update({k: c[k] for k in ("text", "due", "time", "who", "ctx")})
            if "prio" in d:
                ch["prio"] = c.get("prio", "")
        ls[i] = task_line({**t, **ch})
        p.write_text("\n".join(ls), encoding="utf-8")
        if "status" in ch:
            try:
                note_follows(t, ch["status"])
            except Exception as e:
                print(f"할 일 노트 상태를 바꾸지 못함: {e}", file=sys.stderr)
        return parse_task(ls[i], i)


# ---------- 할 일 줄 ↔ 이어진 노트(📝)의 상태 ----------
# 라포 홈 '지금 할 것'은 노트를 보고 그린다. 그래서 한쪽을 바꾸면 다른 쪽도 따라가야 한다 (옵시디언 플러그인과 같은 규칙).
def note_key(t: dict) -> str:
    m = re.search(r"\[\[([^\]|#]+)", t.get("note") or "")
    return unicodedata.normalize("NFC", m.group(1).strip()) if m else ""


def line_status(t: dict, note_st: str) -> str:
    """노트 상태가 이럴 때 할 일 줄의 상태: 완료 → x · 중단 → - · 시작 전/진행 중으로 되돌리면 다시 빈칸."""
    if note_st == "완료" and t["status"] == " ":
        return "x"
    if note_st == "중단" and t["status"] != "-":
        return "-"
    if note_st in TODO_ST and t["status"] in "xX":
        return " "
    return t["status"]


def note_follows(t: dict, status: str):
    """할 일을 끝냄·지움·되돌림 → 노트도 완료·중단·시작 전. (LOCK 을 쥔 채로 부른다)"""
    p = find_note(note_key(t)) if note_key(t) else None
    if not p:
        return
    cur = str(frontmatter(p)[0].get("status") or "")
    if not cur:                                  # 상태를 쓰지 않는 노트는 그대로
        return
    new = {"x": "완료", "-": "중단"}.get(status) or ("시작 전" if cur in ("완료", "중단") else cur)
    if new != cur:
        with WRITE_LOCK:
            p.write_text(fm_set(p.read_text(encoding="utf-8"), {"status": new}), encoding="utf-8")


def lines_follow(notes: dict):
    """노트 {이름: 경로} 의 지금 상태대로 할 일.md 의 이어진 줄을 맞춘다."""
    with LOCK:
        tp = tasks_path()
        if not notes or not tp.exists():
            return
        ls, hit = tp.read_text(encoding="utf-8").split("\n"), False
        for i, l in enumerate(ls):
            t = parse_task(l, i)
            p = notes.get(note_key(t)) if t else None
            if p:
                st = line_status(t, str(frontmatter(p)[0].get("status") or ""))
                if st != t["status"]:
                    ls[i], hit = task_line({**t, "status": st}), True
        if hit:
            tp.write_text("\n".join(ls), encoding="utf-8")


def follow_note(p: Path):
    """라포에서 노트 상태를 바꾼 뒤 (노트는 이미 저장됨 — 여기서 실패해도 다음에 읽을 때 맞춰진다)"""
    try:
        lines_follow({unicodedata.normalize("NFC", p.stem): p})
    except Exception as e:
        print(f"할 일 상태를 바꾸지 못함: {e}", file=sys.stderr)


# ---------- 메일 · 캘린더 (Rappo 가 플러그인 폴더에 써 둔 JSON) ----------
def plugin_dir() -> Path:
    return VAULT / ".obsidian/plugins/rappo"


def read_json(p: Path, default):
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return default


def _mail(m: dict) -> dict:
    nm = str(m.get("name") or m.get("from") or "")
    return {"id": str(m.get("id", "")), "when": str(m.get("when", ""))[:16], "name": nm.split("<")[0].strip() or nm,
            "subject": str(m.get("subject", "")), "why": str(m.get("why", "")), "snippet": str(m.get("snippet", ""))[:600],
            "task": str(m.get("task", "")), "due": str(m.get("due", "")), "bulk": bool(m.get("bulk")),
            "read": bool(m.get("read", True)), "replied": bool(m.get("replied")),
            "link": str(m.get("link", "")) if str(m.get("link", "")).startswith("message://") else ""}


PROMO_RE = re.compile(r"이벤트|할인|쿠폰|혜택|프로모션|광고|뉴스레터|특가|무료|세일|적립|포인트|당첨|구독|웨비나|webinar|newsletter|"
                      r"\bsale\b|discount|offer|promo|introducing|announcing|what'?s new|give your|try |upgrade|기회|런칭|오픈 기념|신규 기능", re.I)
NOTICE_RE = re.compile(r"고객센터|센터|공단|정보|은행|카드|보험|증권|주식회사|\(주\)|㈜|코리아|공사|청$|서비스|알림|안내|team|support|no-?reply|notification", re.I)


def _mail_kind(x: dict, todo_ids: set, people: set) -> str:
    """사람 · 알림 · 광고 나누기: 답장했거나 AI 가 챙길 메일로 고른 것, 연락처에 있는 사람, 사람 이름처럼 보이면 '사람'."""
    nm = (x.get("name") or "").strip()
    text = f"{x.get('subject', '')} {x.get('snippet', '')[:300]}"
    if x.get("replied") or x["id"] in todo_ids or nm in people:
        return "person"
    if x.get("bulk") or PROMO_RE.search(text) or re.search(r"수신\s*거부|unsubscribe|\(광고\)|\[광고\]", text, re.I):
        return "promo"
    if NOTICE_RE.search(nm):
        return "notice"
    if re.fullmatch(r"[가-힣]{2,4}", nm) or re.fullmatch(r"[A-Z][a-z]+(?: [A-Z][a-z]+)+", nm):
        return "person"
    return "notice"


def mails() -> dict:
    """확인할 메일(items) + 최근 받은 메일(recent) — Rappo 가 플러그인 폴더에 써 둔 mail-inbox.json."""
    d = read_json(plugin_dir() / "mail-inbox.json", {})
    done = set(read_json(plugin_dir() / "data.json", {}).get("mailDone") or [])
    items = [_mail(m) for m in d.get("items", []) if m.get("id") not in done]
    recent = [_mail(m) for m in d.get("recent", [])]
    ids = {x["id"] for x in items}
    cdir = vp("연락처")
    people = set()
    for p in (cdir.glob("*.md") if cdir.exists() else []):
        nm = str(frontmatter(p)[0].get("name") or "").strip()
        if nm and nm != "정보 없음":
            people.add(nm)
    for x in items + recent:
        x["kind"] = _mail_kind(x, ids, people)
    return {"items": items, "recent": recent, "updated": d.get("updated", "")}


# ---------- 메일 본문 · 요약 ----------
# 본문은 메인 맥의 메일 앱 데이터에서 그때그때 읽는다 (전체 디스크 접근 권한이 있는 Rappo 가 서버를 켰을 때만 됨).
# 못 읽으면 앞부분 + '메일 앱에서 열기'(message:// 링크 — 같은 계정이 있는 맥·아이폰의 메일 앱에서 열림).
BODY_CACHE: dict[str, dict] = {}
MAIL_LOCK = threading.Lock()


def _clean_full(body: str, mx: int = 20000) -> str:
    sys.path.insert(0, str(HERE))
    import mail as M
    out = []
    for line in (body or "").replace("\r", "").split("\n"):
        if M.QUOTE_START.match(line) or line.strip() in ("--", "-- "):
            break
        out.append(line.rstrip())
    return re.sub(r"\n{3,}", "\n\n", "\n".join(out)).strip()[:mx]


def mail_body(mid: str) -> dict:
    """{"ok": True, "body": …} 또는 {"ok": False, "why": …}"""
    if mid in BODY_CACHE:
        return BODY_CACHE[mid]
    sys.path.insert(0, str(HERE))
    try:
        import mail as M
    except Exception as e:
        return {"ok": False, "why": f"메일 모듈을 불러오지 못했어요: {e}"}
    with MAIL_LOCK:
        try:
            db = M.envelope_index()
        except Exception:
            db = None
        if not db:
            return {"ok": False, "why": "이 서버는 메일 앱 데이터를 읽을 권한이 없어요 (Rappo 메뉴바에서 서버를 켜면 읽을 수 있어요)."}
        try:
            rows = M.list_recent(db, datetime.now() - timedelta(days=60))
            m = next((r for r in rows if M._key(r) == mid), None)
            if not m:
                return {"ok": False, "why": "메일 앱에서 이 메일을 찾지 못했어요 (지워졌거나 60일보다 오래됨)."}
            files = M._emlx_index(db, {m["id"]})
            if m["id"] not in files:
                body = m.get("summary") or ""
                res = {"ok": bool(body), "body": body, "partial": True,
                       "why": "" if body else "본문 파일이 아직 내려받아지지 않았어요."}
            else:
                info = M.read_emlx(files[m["id"]])
                res = {"ok": True, "body": _clean_full(info.get("body") or ""), "to": info.get("to", [])}
        except Exception as e:
            return {"ok": False, "why": f"메일을 읽다가 문제가 생겼어요: {str(e)[:120]}"}
    if res.get("ok"):
        BODY_CACHE[mid] = res
    return res


def mail_summary(mid: str) -> dict:
    """로컬 AI 요약 (한 번 만든 것은 state/mail-summaries.json 에 두고 다시 씀)."""
    cache = _rw("mail-summaries.json")
    if mid in cache:
        return {"summary": cache[mid], "cached": True}
    m = next((x for x in mails()["items"] + mails()["recent"] if x["id"] == mid), None)
    if not m:
        raise KeyError(mid)
    b = mail_body(mid)
    text = b["body"] if b.get("ok") else m["snippet"]
    if not text.strip():
        return {"summary": "", "cached": False}
    sys.path.insert(0, str(HERE))
    import llm
    if not llm.local_up():
        raise RuntimeError("메인 맥의 로컬 AI 가 준비되지 않았어요.")
    prompt = ("다음 메일을 한국어로 요약해. 형식:\n- 핵심: 한두 문장\n- 요청·할 일: 나에게 바라는 것 (없으면 '없음')\n- 날짜·마감: 있으면 적기 (없으면 '없음')\n"
              "추측하지 말고 메일에 있는 것만. 설명 없이 위 형식만.\n\n"
              f"보낸 사람: {m['name']}\n제목: {m['subject']}\n받은 때: {m['when']}\n\n{text[:4000]}")
    with AI_LOCK:
        out = llm.local(prompt, max_tokens=400, temperature=0.1, timeout=300)
    out = re.sub(r"\*\*(.+?)\*\*", r"\1", out).strip()
    if out:
        with ACC_LOCK:
            c = _rw("mail-summaries.json")
            c[mid] = out
            _rw("mail-summaries.json", c)
    return {"summary": out, "cached": False}


def mail_hits(q: str, n: int = 10) -> list[dict]:
    """메일에서 찾기 (제목 · 보낸 사람 · 앞부분)."""
    ql = q.strip().lower()
    ws = [w.lower() for w in _words(q)] or [ql]
    m = mails()
    seen, out = set(), []
    for x in m["items"] + m["recent"]:
        if x["id"] in seen:
            continue
        seen.add(x["id"])
        text = f'{x["subject"]} {x["name"]} {x["snippet"]} {x["why"]}'.lower()
        got = [w for w in ws if w in text]
        if ql in text or (got and len(got) >= max(1, len(ws) - 1)):
            key = ql if ql in text else got[0]
            sn = f'{x["snippet"]}'
            i = sn.lower().find(key)
            snip = (sn[max(0, i - 40):i + 100] if i >= 0 else sn[:120]).replace("\n", " ")
            out.append((2 if ql in text else len(got), x["when"], {"path": "mail:" + x["id"], "title": f'{x["name"]} · {x["subject"]}',
                                                                   "kind": "mail", "snippet": snip}))
    out.sort(key=lambda t: (t[0], t[1]), reverse=True)
    return [h for _, _, h in out[:n]]


def cal_today(td: str) -> list[dict]:
    d = read_json(plugin_dir() / "calendar-events.json", {})
    out = []
    for e in d.get("events", []):
        if str(e.get("start", ""))[:10] == td and not str(e.get("title", "")).startswith("✅ "):
            out.append({"time": "" if e.get("allDay") else str(e["start"])[11:16], "text": str(e.get("title", "")), "type": "cal",
                        "calId": str(e.get("calId") or "")})
    return out


# ---------- 최근 기록 · 검색 (저장 폴더 안 노트) ----------
SKIP = {"할 일.md", "라포 홈.md"}


def rel_of(p: Path) -> str:
    """볼트 안 경로 — 동기화 폴더는 한글을 풀어 쓴 형태(NFD)로 두기도 해서 NFC 로 맞춘다."""
    return unicodedata.normalize("NFC", p.relative_to(root()).as_posix())


# 시놀로지 드라이브가 두 기기에서 동시에 바뀐 파일에 남기는 사본: 「이름_기기_Jan-01-0900-2026_1.md」
COPY_RE = re.compile(r"_[^_/]+_[A-Z][a-z]{2}-\d{2}-\d{4}-\d{4}(?:_\w+)?$")


def is_copy(p: Path) -> bool:
    """동기화 충돌 사본인지. 옛 내용인데 이름순으로 원본 뒤에 와서 '가장 새 노트'로 보이던 것 — 화면에서는 뺀다 (파일은 그대로 둠)."""
    return bool(COPY_RE.search(p.stem))


def md_files(d: Path) -> list[Path]:
    """폴더 안 노트 (충돌 사본 빼고, 이름순)."""
    return sorted((p for p in d.glob("*.md") if not is_copy(p)), key=lambda p: unicodedata.normalize("NFC", p.name))


def notes():
    r = root()
    for p in r.rglob("*.md"):
        if is_copy(p):
            continue
        rel = rel_of(p)
        if rel.split("/")[-1] in SKIP or any(part.startswith(".") for part in rel.split("/")):
            continue
        yield p


def kind_of(rel: str) -> str:
    top = rel.split("/")[0]
    return {"통화": "call", "카톡": "kakao", "회의": "meeting", "연락처": "contact", "소비": "spend", "메일": "mail"}.get(top, "note")


FM_WHEN = re.compile(r"^(?:datetime|last_message|date|created):\s*\"?(\d{4}-\d{2}-\d{2})[T ]?(\d{2}:\d{2})?", re.M)
FM_NAME = re.compile(r'^name:\s*"?([^"\n]+)"?', re.M)
NAME_WHEN = re.compile(r"(\d{4}-\d{2}-\d{2})(?: (\d{2})(\d{2}))?")


_FC: dict = {}


def _fcached(tag: str, p: Path, fn):
    """파일이 그대로(수정 시각·크기)면 지난번 결과를 다시 쓴다 — NAS 에서 노트 수백 개를 매번 여는 게 앱을 느리게 했다."""
    try:
        st = os.stat(p)
    except OSError:
        return fn()
    k, sig = (tag, str(p)), (st.st_mtime_ns, st.st_size)
    hit = _FC.get(k)
    if hit and hit[0] == sig:
        return json.loads(hit[1])
    v = fn()
    _FC[k] = (sig, json.dumps(v, ensure_ascii=False))      # 꺼내 쓰는 쪽이 고쳐도 저장본은 그대로
    return v


def note_info(p: Path) -> dict:
    return _fcached("info", p, lambda: _note_info(p))


def _note_info(p: Path) -> dict:
    """노트의 날짜(파일 수정 시각은 동기화로 바뀌니 노트에 적힌 날짜 먼저)와 보여 줄 이름."""
    try:
        with open(p, encoding="utf-8") as f:
            head = f.read(1500)
    except Exception:
        head = ""
    m = FM_WHEN.search(head)
    mo = re.search(r'^month:\s*"?(\d{4}-\d{2})', head, re.M)
    if not m and mo:
        # 카톡 월별 노트: 날짜 칸(### YYYY-MM-DD)은 최신이 위일 수도 아래일 수도 있어서 전체에서 가장 늦은 날 · 그날의 가장 늦은 시각
        try:
            full = p.read_text(encoding="utf-8")
        except Exception:
            full = ""
        secs = re.split(r"^### (\d{4}-\d{2}-\d{2})[^\n]*$", full, flags=re.M)
        best = ""
        for i in range(1, len(secs) - 1, 2):
            dd, body = secs[i], secs[i + 1]
            ts = re.findall(r"`(\d{2}:\d{2})`", body)
            cand = f"{dd} {max(ts) if ts else '00:00'}"
            best = max(best, cand)
        when = best or (mo.group(1) + "-01 00:00")
    elif m:
        when = m.group(1) + " " + (m.group(2) or "00:00")
    else:
        n = NAME_WHEN.search(p.stem)
        when = (n.group(1) + " " + (f"{n.group(2)}:{n.group(3)}" if n.group(2) else "00:00")) if n \
            else datetime.fromtimestamp(p.stat().st_mtime).strftime("%Y-%m-%d %H:%M")
    rel = rel_of(p)
    title = unicodedata.normalize("NFC", p.stem)
    nm = FM_NAME.search(head)
    if rel.startswith("통화/"):
        who = nm.group(1).strip() if nm else ""
        if who in ("정보 없음", ""):
            ph = re.search(r'^phone:\s*"?([^"\n]+)', head, re.M)
            who = "모르는 번호 " + (ph.group(1).strip() if ph else re.sub(r"^\d{4}-\d{2}-\d{2} \d{4} ", "", title))
        title = f"{who} · {when[5:10].replace('-', '/')}"
    return {"path": rel, "title": title, "kind": kind_of(rel), "when": when}


def newest_part(text: str, limit: int = 4000) -> str:
    """카톡처럼 '### 날짜' 칸이 있는 노트: 날짜가 늦은 칸부터 모아 limit 글자까지 (칸 안 순서는 그대로)."""
    secs = re.split(r"^(### \d{4}-\d{2}-\d{2}[^\n]*)$", text, flags=re.M)
    if len(secs) < 3:
        return text[-limit:]
    parts = sorted(((secs[i][4:14], secs[i] + secs[i + 1]) for i in range(1, len(secs) - 1, 2)), reverse=True)
    out, n = [], 0
    for _, part in parts:
        if n + len(part) > limit and out:
            break
        out.append(part[-limit:])
        n += len(part)
    return "\n".join(reversed(out))


def conv_gist(p: Path, kind: str) -> str:
    return _fcached("gist:" + kind, p, lambda: _conv_gist(p, kind))


def _conv_gist(p: Path, kind: str) -> str:
    """한 줄 요약: 통화·회의는 노트의 summary, 카톡은 마지막 말 두 개."""
    fm, _ = frontmatter(p)
    if fm.get("summary"):
        return re.sub(r"\s+", " ", str(fm["summary"]))[:120]
    try:
        if kind == "kakao" and p.stat().st_size < 3_000_000:
            tail = newest_part(p.read_text(encoding="utf-8"), 4000)
        else:
            with open(p, "rb") as f:
                f.seek(max(0, p.stat().st_size - 4000))
                tail = f.read().decode("utf-8", "ignore")
    except Exception:
        return ""
    clean = lambda t: re.sub(r"\s+", " ", re.sub(r"\[\[(?:[^\]|]+\|)?([^\]]+)\]\]", r"\1", re.sub(r"<br\s*/?>|\*\*|`", " ", t))).strip()
    msgs = re.findall(r"\*\*([^*]+)\*\*\s*:\s*(.+)", tail)
    if msgs:
        out = [f"{clean(w)}: {clean(t)[:50]}" for w, t in msgs[-2:]]
        return " / ".join(out)[:130]
    body = [l.strip() for l in re.sub(r"^---[\s\S]*?\n---\n", "", tail).split("\n")
            if l.strip() and not l.lstrip().startswith(("#", "|", "[[", "```", "<!--", "-->"))]
    return clean(body[-1])[:120] if body else ""


def recent(n: int = 8) -> list[dict]:
    items = [(note_info(p), p) for p in notes() if rel_of(p).split("/")[0] in ("통화", "카톡", "회의")]
    items.sort(key=lambda x: x[0]["when"], reverse=True)
    out = []
    for info, p in items[:n]:
        info["summary"] = conv_gist(p, info["kind"])
        out.append(info)
    return out


def conv_summary(path: str) -> dict:
    """로컬 AI 로 최근 대화 요약 (파일이 그대로면 저장해 둔 것)."""
    p = real(root() / path).resolve()
    if root().resolve() not in p.parents or p.suffix != ".md" or not p.exists():
        raise KeyError(path)
    key = f"{path}|{p.stat().st_mtime:.0f}"
    cache = _rw("conv-summaries.json")
    if key in cache:
        return {"summary": cache[key], "cached": True}
    text = p.read_text(encoding="utf-8")
    body = newest_part(re.sub(r"^---\n[\s\S]*?\n---\n?", "", text), 4000)
    sys.path.insert(0, str(HERE))
    import llm
    if not llm.local_up():
        raise RuntimeError("메인 맥의 로컬 AI 가 준비되지 않았어요.")
    prompt = ("다음은 '나'의 통화·카톡 기록의 최근 부분이야. 최근에 무슨 이야기를 했는지 한국어로 3줄 안에 짧게 요약해. "
              "정한 일·약속이 있으면 꼭 넣고, 없는 내용은 지어내지 마. 설명 없이 요약만.\n\n" + body)
    with AI_LOCK:
        out = llm.local(prompt, max_tokens=300, temperature=0.1, timeout=300)
    out = re.sub(r"\*\*(.+?)\*\*", r"\1", out).strip()
    if out:
        with ACC_LOCK:
            c = _rw("conv-summaries.json")
            c = {k: v for k, v in c.items() if not k.startswith(path + "|")}
            c[key] = out
            _rw("conv-summaries.json", c)
    return {"summary": out, "cached": False}


def search(q: str, n: int = 30) -> list[dict]:
    """찾기: 통화·카톡·회의 노트 + PARA 노트·프로젝트·영역·리소스·아카이브 + 메일.
    문장 그대로 있으면 맨 앞, 아니면 낱말(조사 뗀)이 많이 들어간 순. 제목에 있으면 더 위로."""
    q = q.strip()
    if len(q) < 2:
        return []
    ql = q.lower()
    ws = [w.lower() for w in _words(q)] or [ql]
    hits = []
    for p, path, kind in all_docs():
        try:
            text = p.read_text(encoding="utf-8")
        except Exception:
            continue
        low, name = text.lower(), unicodedata.normalize("NFC", p.stem).lower()
        exact = ql in low or ql in name
        got = [w for w in ws if w in low or w in name]
        if not exact and (not got or (len(ws) > 1 and len(got) < max(1, len(ws) - 1))):
            continue
        # 미리보기는 속성(---) 밖 본문에서
        body = re.sub(r"^---\n[\s\S]*?\n---\n?", "", text)
        blow = body.lower()
        key = ql if ql in blow else next((w for w in got if w in blow), "")
        i = blow.find(key) if key else -1
        snip = re.sub(r"\s+", " ", body[max(0, i - 40):i + len(key) + 80] if i >= 0 else body[:120]).strip()
        if path.startswith("vault:"):
            fm, _ = frontmatter(p)
            when = _cts(fm, p)
            title = unicodedata.normalize("NFC", p.stem)
            where = path[6:].rsplit("/", 1)[0]
        else:
            info = note_info(p)
            when, title, where = info["when"], info["title"], ""
        score = (3 if ql in name else 0) + (2 if exact else 0) + len(got) + sum(2 for w in got if w in name)
        hits.append((score, when, {"path": path, "title": title, "kind": kind, "snippet": snip, "where": where}))
    hits.sort(key=lambda x: (x[0], x[1]), reverse=True)
    notes_ = [h for _, _, h in hits[:n]]
    return mail_hits(q, 8) + notes_


def read_note(rel: str) -> dict:
    """노트 읽기: 보통은 저장 폴더 기준, 'vault:' 로 시작하면 볼트 전체 기준 (PARA 노트). 숨김·밑줄 폴더는 안 됨."""
    base = VAULT if rel.startswith("vault:") else root()
    rel = rel[6:] if rel.startswith("vault:") else rel
    p = real(base / rel).resolve()          # 디스크에 있는 이름으로 (NAS 가 한글 NFC/NFD 를 다르게 볼 때 — 안 하면 '없어요')
    if base.resolve() not in p.parents or p.suffix != ".md" or not p.exists():
        raise KeyError(rel)
    if any(part.startswith(IGNORE_TOP) for part in p.relative_to(VAULT.resolve()).parts[:-1]):
        raise KeyError(rel)
    fm, _ = frontmatter(p)
    keep = {k: (", ".join(link_names(v)) if isinstance(v, list) else str(v)) for k, v in fm.items()
            if k in ("type", "status", "area", "project", "end", "name", "datetime", "duration", "phone", "with", "memo")}
    raw = p.read_text(encoding="utf-8")
    edit = {"type": str(fm.get("type") or ""), "status": str(fm.get("status") or ""), "end": str(fm.get("end") or "")[:10],
            "area": link_names(fm.get("area")), "project": link_names(fm.get("project")), "with": link_names(fm.get("with"), alias=True)}
    return {"path": rel, "title": unicodedata.normalize("NFC", p.stem), "props": keep, "hash": text_hash(raw), "fm": edit,
            "vault": base == VAULT, "vpath": unicodedata.normalize("NFC", p.relative_to(VAULT.resolve()).as_posix()), "body": re.sub(r"^---\n[\s\S]*?\n---\n?", "", raw)[:200000],
            "text": re.sub(r"^---\n[\s\S]*?\n---\n?", "", p.read_text(encoding="utf-8"))[:60000]}


# ---------- 볼트 전체 읽기 (속성 · PARA · 연락 · 소비 · 챙길 날) ----------
FM_CACHE: dict[str, tuple[float, dict, list]] = {}
IGNORE_TOP = (".", "_", "attachments")


def _val(v: str):
    v = v.strip()
    if v.startswith("[") and v.endswith("]"):
        return [x.strip().strip('"\'') for x in v[1:-1].split(",") if x.strip()]
    return v.strip('"\'')


def frontmatter(p: Path) -> tuple[dict, list]:
    """노트 앞 속성(간단한 YAML)과 체크박스 [(상태, 글)] — 파일이 바뀌었을 때만 다시 읽는다."""
    try:
        mt = p.stat().st_mtime
    except OSError:
        return {}, []
    k = str(p)
    c = FM_CACHE.get(k)
    if c and c[0] == mt:
        return c[1], c[2]
    try:
        text = p.read_text(encoding="utf-8")
    except Exception:
        return {}, []
    fm, body = {}, text
    if text.startswith("---\n"):
        end = text.find("\n---", 4)
        if end > 0:
            body = text[end + 4:]
            last = None
            for line in text[4:end].split("\n"):
                m = re.match(r"^([A-Za-z_][\w-]*):\s*(.*)$", line)
                if m:
                    last = m.group(1)
                    fm[last] = _val(m.group(2)) if m.group(2).strip() else []
                elif last and re.match(r"^\s+-\s+", line):
                    if not isinstance(fm[last], list):
                        fm[last] = [fm[last]] if fm[last] else []
                    fm[last].append(_val(re.sub(r"^\s+-\s+", "", line)))
    todos = [(m.group(1), re.sub(r"\[\[(?:[^\]|]+\|)?([^\]]+)\]\]", r"\1", m.group(2)).strip())
             for m in re.finditer(r"^\s*[-*+]\s+\[(.)\]\s+(.+)$", body, re.M)]
    FM_CACHE[k] = (mt, fm, todos)
    return fm, todos


def link_names(v, alias: bool = False) -> list[str]:
    out = []
    for x in (v if isinstance(v, list) else [v] if v else []):
        x = str(x).strip()
        m = re.match(r"^\[\[([^\]|#]+)(?:\|([^\]]+))?", x)
        x = ((m.group(2) if alias and m.group(2) else m.group(1)) if m else x).split("/")[-1].strip()
        if x:
            out.append(unicodedata.normalize("NFC", x))
    return out


def vault_notes():
    for p in VAULT.rglob("*.md"):
        if is_copy(p):
            continue
        rel = unicodedata.normalize("NFC", p.relative_to(VAULT).as_posix())
        if rel.split("/")[0].startswith(IGNORE_TOP):
            continue
        yield p, rel


# ---------- 맥 관리 (관리자만): 메뉴바 앱의 상태 보기 · 정리하기 · 설정 · 화면 끄기 · 잠자기 막기 ----------
# server.py 는 앱 설정(UserDefaults)을 직접 건드리지 않고, 셸 명령도 돌리지 않는다. 허용된 명령을 파일로 두면 앱이 확인하고 한다.
MAC_INT = {"recordMode": (0, 3), "pollMin": (1, 120), "intervalMin": (5, 1440), "kakaoMode": (0, 2), "runMode": (0, 2),
           "winStart": (0, 23), "winEnd": (0, 23), "busyCpu": (10, 100), "busyGpu": (10, 100)}
MAC_BOOL = {"kakaoOn", "summary", "busyCheck", "hotkeyOn"}


def is_admin(uid: str) -> bool:
    return bool(users().get(uid, {}).get("admin"))


def mac_status() -> dict:
    try:
        st = json.loads((BRIDGE / "app-status.json").read_text(encoding="utf-8"))
    except Exception:
        return {"ok": False, "error": "Rappo 앱의 상태를 아직 못 받았어요 — 메인 맥에서 Rappo 앱이 켜져 있는지 확인해 주세요"}
    age = time.time() - float(st.get("at") or 0)
    st["ok"] = True
    st["stale"] = age > 40                      # 앱은 10초마다 씀 — 40초 넘게 그대로면 앱이 멈췄거나 꺼짐
    st["age"] = int(age)
    st.pop("pid", None)
    st["port"] = PORT
    return st


def wake_list() -> list[str]:
    """맥을 깨워 줄 NAS 주소들 (http://IP:포트). 사설망·Tailscale 주소만."""
    raw = WAKE_NAS or (_rw("wake.json").get("nas") or [])
    out = []
    for u in raw if isinstance(raw, list) else []:
        m = re.fullmatch(r"(?:http://)?([0-9.]+):(\d{2,5})/?", str(u).strip())
        if m and allowed_ip(m.group(1)) and not m.group(1).startswith("127."):
            out.append(f"http://{m.group(1)}:{m.group(2)}")
    return out[:4]


def wake_mac() -> dict:
    """폰 오프라인 라포에서 '맥 깨우기': NAS 에 부탁해 매직 패킷을 보낸다 (먼저 답한 곳 하나)."""
    import urllib.request
    errs = []
    for u in wake_list():
        try:
            req = urllib.request.Request(u + "/wake", data=b"{}", method="POST", headers={"X-Rappo": "1", "Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=4) as r:
                j = json.loads(r.read(4096) or b"{}")
            if j.get("ok"):
                return {"ok": True, "msg": "맥을 깨우는 중이에요 — 30초쯤 뒤 다시 연결돼요"}
            errs.append(str(j.get("error") or j.get("msg") or "거절"))
        except Exception as e:
            errs.append(type(e).__name__)
    if not wake_list():
        return {"ok": False, "msg": "깨워 줄 NAS 를 아직 몰라요 — 메인 맥이 켜져 있을 때 앱을 한 번 열어 주세요"}
    return {"ok": False, "msg": "NAS 에 닿지 않았어요 — 폰의 Tailscale 이 켜져 있는지 봐 주세요"}


def mac_command(d: dict) -> dict:
    op = str(d.get("op") or "")
    cmd = {"op": op, "id": secrets.token_hex(8)}
    if op in ("run", "runRecord", "displayOff", "cancelYield", "sleep"):
        pass
    elif op == "unlockEnroll":             # 폰에서 잠금 풀기: 서버는 나르기만, 서명 확인은 맥 앱이 (app/Unlock.swift)
        cmd["pub"] = re.sub(r"[^A-Za-z0-9+/=]", "", str(d.get("pub") or ""))[:400]
        cmd["name"] = re.sub(r"[^\w .\-가-힣]", "", str(d.get("name") or ""))[:40]
    elif op in ("unlockBegin", "unlock"):
        cmd["key"] = re.sub(r"[^a-f0-9]", "", str(d.get("key") or ""))[:64]
        cmd["sig"] = re.sub(r"[^A-Za-z0-9+/=]", "", str(d.get("sig") or ""))[:200]
    elif op == "release":                  # 넘겨주기 끝: 이 맥은 접속 모드로 (새 메인에 붙을 로그인 토큰을 함께 받음)
        cmd["token"] = re.sub(r"[^A-Za-z0-9_\-]", "", str(d.get("token") or ""))[:100]
    elif op == "yield":                    # 다른 맥이 메인이 되려 함: 정리를 끝내고 넘겨줄 준비
        to = d.get("to") if isinstance(d.get("to"), dict) else {}
        cmd["to"] = {k: re.sub(r"[^\w .:\-가-힣]", "", str(to.get(k) or ""))[:80] for k in ("id", "name", "lan", "ts")}
    elif op == "keepAwake":
        if not isinstance(d.get("on"), bool):
            raise ValueError("on 값이 필요해요")
        cmd["on"] = d["on"]
    elif op == "set":
        key, v = str(d.get("key") or ""), d.get("value")
        if key in MAC_INT and isinstance(v, int) and not isinstance(v, bool) and MAC_INT[key][0] <= v <= MAC_INT[key][1]:
            cmd.update(key=key, value=v)
        elif key in MAC_BOOL and isinstance(v, bool):
            cmd.update(key=key, value=v)
        else:
            raise ValueError("바꿀 수 없는 설정이거나 값이 맞지 않아요")
    else:
        raise ValueError("모르는 명령이에요")
    st0 = mac_status()
    if not st0.get("ok") or st0.get("stale"):
        raise RuntimeError("Rappo 앱이 응답하지 않아요 — 메인 맥에서 앱이 켜져 있는지 확인해 주세요")
    q = BRIDGE / "app-cmd"
    q.mkdir(parents=True, exist_ok=True)
    tmp = q / f".{cmd['id']}.tmp"
    tmp.write_text(json.dumps(cmd, ensure_ascii=False), encoding="utf-8")
    os.chmod(tmp, 0o600)
    tmp.replace(q / f"{time.time():.3f}-{cmd['id']}.json")
    # 앱은 2초마다 읽는다 — 6초까지 결과를 기다림
    for _ in range(30):
        time.sleep(0.2)
        st = mac_status()
        for a in st.get("acks") or []:
            if a.get("id") == cmd["id"]:
                return {"ok": bool(a.get("ok")), "msg": a.get("msg", ""), "status": st}
    return {"ok": True, "queued": True, "msg": "보냈어요 — 앱이 곧 처리해요"}


# 지금 이 메인에 붙어 있는 접속 맥들 (접속 맥 앱이 30초마다 /api/me 를 부르며 X-Rappo-Mac-Id·Name 을 보냄)
# → bridge/clients.json 에 적어 두면, 메인 맥 앱이 '접속 모드로' 바꿀 때 새 메인으로 고를 수 있게 보여 준다
_CLIENTS: dict = {}
_CLIENTS_LOCK = threading.Lock()


def note_client(mac_id: str, name: str, ip: str, uid: str) -> None:
    mac_id = re.sub(r"[^A-Za-z0-9\-]", "", mac_id)[:64]
    if not mac_id or mac_id == os.environ.get("RAPPO_MAC_ID", ""):
        return
    name = re.sub(r"[\x00-\x1f]", "", name)[:60] or "이름 없는 맥"
    with _CLIENTS_LOCK:
        now = time.time()
        _CLIENTS[mac_id] = {"id": mac_id, "name": name, "ip": ip.split("%")[0].replace("::ffff:", ""),
                            "user": uid, "admin": is_admin(uid), "at": now}
        for k in [k for k, v in _CLIENTS.items() if now - v["at"] > 600]:
            _CLIENTS.pop(k, None)
        try:
            BRIDGE.mkdir(parents=True, exist_ok=True)
            tmp = BRIDGE / ".clients.json.tmp"
            tmp.write_text(json.dumps({"clients": list(_CLIENTS.values()), "at": now}, ensure_ascii=False), encoding="utf-8")
            os.chmod(tmp, 0o600)
            tmp.replace(BRIDGE / "clients.json")
        except Exception:
            pass


def offered_to(mac_id: str) -> bool:
    """메인 맥 앱이 '이 맥을 새 메인으로' 고른 접속 맥인가 (app-status.json 의 offer, 5분 안)."""
    if not mac_id:
        return False
    try:
        st = json.loads((BRIDGE / "app-status.json").read_text(encoding="utf-8"))
    except Exception:
        return False
    o = st.get("offer") or {}
    return o.get("id") == mac_id and time.time() - float(o.get("at") or 0) < 300


_STAMP = {"t": 0.0, "v": ""}
_STAMP_LOCK = threading.Lock()


def data_stamp(wait: bool = True) -> str:
    """바로 반영용 표시: 볼트 노트(개수·가장 늦은 수정 시각)와 Rappo 앱·플러그인이 쓰는 JSON 의 수정 시각.
    화면이 30초마다 물어보고, 바뀌었으면 다시 그린다. 20초 동안은 같은 값을 돌려준다(여러 기기가 물어도 가볍게).
    wait=False: 오래됐으면 뒤에서 새로 재고 지금은 아는 값을 바로 (볼트 훑기를 기다리지 않게)."""
    now = time.time()
    if now - _STAMP["t"] < 20:          # 볼트 전체를 훑으니(NAS) 20초 동안은 같은 값
        return _STAMP["v"]
    if not _STAMP_LOCK.acquire(blocking=False):          # 다른 요청이 재는 중 — 겹쳐 훑지 않는다
        if _STAMP["v"] or not wait:
            return _STAMP["v"]
        with _STAMP_LOCK:
            return _STAMP["v"]
    if not wait and _STAMP["v"]:
        threading.Thread(target=_stamp_bg, daemon=True).start()
        return _STAMP["v"]
    try:
        return _stamp_now(now)
    finally:
        _STAMP_LOCK.release()


def _stamp_bg():
    try:
        _stamp_now(time.time())
    except Exception:
        pass
    finally:
        _STAMP_LOCK.release()


def _stamp_now(now: float) -> str:
    n, latest = 0, 0.0
    for p, _ in vault_notes():
        try:
            m = p.stat().st_mtime
        except OSError:
            continue
        n += 1
        latest = max(latest, m)
    js = []
    for name in ("mail-inbox.json", "calendar-events.json", "calendar-done.json", "data.json"):
        try:
            js.append(str(int((plugin_dir() / name).stat().st_mtime)))
        except OSError:
            js.append("-")
    v = hashlib.sha1(f"{n}:{latest:.3f}:{'/'.join(js)}".encode()).hexdigest()[:12]
    _STAMP.update(t=now, v=v)
    return v


# ---------- 기억해 둔 화면 데이터 (홈 · PARA · 할 일) ----------
# 여러 기기·위젯이 한꺼번에 물어도 볼트는 한 번만 읽는다. 볼트가 밖에서 바뀌었으면 기억한 것을 먼저 주고
# 뒤에서 한 번 새로 읽는다(화면은 다음 차례에 새것을 받음). 이 서버로 쓴 직후에는 새로 읽어서 준다.
_MEMO: dict = {}
_MEMO_LOCKS: dict = {}
_MEMO_GEN = {"n": 0}            # 이 서버로 쓸 때마다 +1


def memo_dirty():
    """이 서버로 썼다: 기억해 둔 화면 데이터를 바로 뒤에서 새로 읽어 둔다 (다음 화면이 기다리지 않게 — 볼트 전체 훑기는 하지 않음)."""
    _MEMO_GEN["n"] += 1
    def bg():
        for name, fn in (("home", home), ("tasks", tasks_with_notes), ("para", para)):
            try:
                memo(name, fn)
            except Exception:
                pass
    threading.Thread(target=bg, daemon=True).start()


def memo(name: str, fn):
    lk = _MEMO_LOCKS.setdefault(name, threading.Lock())
    key = (data_stamp(wait=False), date.today().isoformat(), _MEMO_GEN["n"])
    m = _MEMO.get(name)
    if m and m[0] == key:
        return m[1]
    if m and m[0][1:] == key[1:]:          # 밖에서 바뀜: 새로 읽기는 뒤에서 한 번만, 1.5초 안에 끝나면 새것을 · 아니면 있는 것을 먼저
        if lk.acquire(blocking=False):
            done = threading.Event()
            def bg():
                try:
                    _MEMO[name] = (key, fn())
                except Exception:
                    pass
                finally:
                    lk.release()
                    done.set()
            threading.Thread(target=bg, daemon=True).start()
            done.wait(1.5)
        return _MEMO[name][1]
    with lk:                                 # 처음 · 날짜가 바뀜 · 쓴 직후: 새로 읽어서 (같이 기다린 요청은 그 결과를)
        m = _MEMO.get(name)
        if m and m[0] == key:
            return m[1]
        v = fn()
        _MEMO[name] = (key, v)
        return v


PARA_KIND = {"project": "project", "area": "area", "resource": "resource", "note": "pnote", "archive": "archive"}


def all_docs():
    """검색·AI 가 보는 노트 전부: (파일, API 경로, 종류). 통화기록 폴더 + 볼트의 PARA 노트."""
    for p in notes():
        rel = rel_of(p)
        yield p, rel, kind_of(rel)
    for p, rel in vault_notes():
        if rel.startswith(BASE + "/"):
            continue
        fm, _ = frontmatter(p)
        t = str(fm.get("type") or "")
        kind = "archive" if rel.startswith("4. Archive/") else PARA_KIND.get(t, "note")
        yield p, "vault:" + rel, kind


def _cts(fm: dict, p: Path) -> str:
    c = str(fm.get("created") or "")[:10]
    return c if re.fullmatch(r"\d{4}-\d{2}-\d{2}", c) else datetime.fromtimestamp(p.stat().st_mtime).strftime("%Y-%m-%d")


TODO_ST, CLOSED_ST = ("시작 전", "진행 중"), ("완료", "중단", "아카이브")


def para_items() -> list[dict]:
    items = []
    for p, rel in vault_notes():
        if rel.startswith(BASE + "/"):
            continue
        fm, todos = frontmatter(p)
        dash = str(fm.get("dashboard", "")).lower() == "true"
        items.append({"path": rel, "name": unicodedata.normalize("NFC", p.stem), "type": str(fm.get("type") or ""),
                      "status": str(fm.get("status") or ""), "end": str(fm.get("end") or "")[:10],
                      "created": _cts(fm, p), "areas": link_names(fm.get("area")), "projects": link_names(fm.get("project")),
                      "with": link_names(fm.get("with"), alias=True),
                      "open": sum(1 for st, _ in todos if st == " "), "done": sum(1 for st, _ in todos if st != " "),
                      "next": next((t for st, t in todos if st == " "), ""), "dashboard": dash,
                      "pins": [t.replace("#대시보드", "").strip() for st, t in todos if st == " " and (dash or "#대시보드" in t)][:12]})
    return items


def para() -> dict:
    """PARA 대시보드 — 옵시디언 PARA 대시보드와 같은 순서·같은 기준:
    숫자 칸 5개 → 할 일 보드 | 최근 추가 · 마감 일정 · 체크리스트 → 진행 중 프로젝트 → 영역 · 리소스 · 아카이브."""
    items = para_items()
    td = date.today()
    tds = td.isoformat()
    dd = lambda d: (date.fromisoformat(d) - td).days if re.fullmatch(r"\d{4}-\d{2}-\d{2}", d or "") else None
    notes = [i for i in items if i["type"] == "note"]
    projects = [i for i in items if i["type"] == "project" and not i["path"].startswith("4. Archive/")]
    for pr in projects:
        mine = [n for n in notes if pr["name"] in n["projects"]]
        tracked = [n for n in mine if n["status"] and n["status"] != "메모용"]
        total = len(tracked) + pr["open"] + pr["done"] + sum(n["open"] + n["done"] for n in mine)
        done = sum(1 for n in tracked if n["status"] == "완료") + pr["done"] + sum(n["done"] for n in mine)
        pr["progress"] = round(done / total * 100) if total else None
        pr["noteCount"] = len(mine)
        pr["openTasks"] = pr["open"] + sum(n["open"] for n in mine)
        nx = sorted((n for n in mine if n["status"] in TODO_ST), key=lambda n: n["end"] or "9999")
        pr["nextTodo"] = nx[0]["name"] if nx else pr["next"]
        pr["last"] = max([pr["created"]] + [n["created"] for n in mine])
    doing = sorted((x for x in projects if x["status"] == "진행 중"), key=lambda x: x["last"], reverse=True)
    backlog = sorted((x for x in projects if x["status"] == "시작 안 함"), key=lambda x: x["last"], reverse=True)
    todos = [n for n in notes if n["status"] in TODO_ST]
    two_weeks = (td - timedelta(days=14)).isoformat()
    board = {
        "시작 전": sorted((n for n in notes if n["status"] == "시작 전"), key=lambda n: n["end"] or "9999"),
        "진행 중": sorted((n for n in notes if n["status"] == "진행 중"), key=lambda n: n["end"] or "9999"),
        "완료": sorted((n for n in notes if n["status"] == "완료" and (n["end"] or n["created"]) >= two_weeks),
                     key=lambda n: n["end"] or n["created"], reverse=True),
    }
    dated = [i for i in items if i["type"] in ("note", "project") and i["end"] and i["status"] not in CLOSED_ST and i["status"] != "메모용"]
    for i in dated:
        i["d"] = dd(i["end"])
    dated = [i for i in dated if i["d"] is not None]
    overdue = sorted((i for i in dated if i["d"] < 0), key=lambda i: i["d"])
    soon7 = sorted((i for i in dated if 0 <= i["d"] <= 7), key=lambda i: i["d"])
    upcoming = sorted((i for i in dated if 0 <= i["d"] <= 14), key=lambda i: i["d"])
    inbox = sorted((i for i in items if i["path"].startswith("0. Inbox/")), key=lambda i: i["created"], reverse=True)
    recent = sorted((i for i in items if i["type"] in ("note", "project")), key=lambda i: i["created"], reverse=True)[:8]

    # 영역 · 리소스 · 아카이브: 이어진 노트 수와 최근 입력 (같은 이름 폴더 안 노트 포함)
    def linked(x):
        folder = x["path"].rsplit("/", 1)[0] if "/" in x["path"] else ""
        own = folder.split("/")[-1] == x["name"]
        return [n for n in items if n is not x and n["type"] in ("note", "subpage") and
                (x["name"] in n["areas"] or x["name"] in n["projects"] or (own and n["path"].startswith(folder + "/")))]
    def fill(x):
        ln = linked(x)
        x["noteCount"] = len(ln)
        x["lastInput"] = max([x["created"]] + [n["created"] for n in ln])
    areas = [i for i in items if i["type"] == "area" and not i["path"].startswith("4. Archive/")]
    resources = [i for i in items if i["type"] == "resource" and not i["path"].startswith("4. Archive/")]
    archives = [i for i in items if i["path"].startswith("4. Archive/") and i["type"] in ("project", "area", "resource", "archive")]
    for x in areas + resources + archives:
        fill(x)
    for a in areas:
        a["active"] = sum(1 for x in projects if a["name"] in x["areas"] and x["status"] not in CLOSED_ST)
    by_recent = lambda xs: sorted(xs, key=lambda x: x["lastInput"], reverse=True)

    checklist = [{"path": i["path"], "name": i["name"], "tasks": i["pins"]} for i in items if i["pins"]]

    keys = ("path", "name", "type", "status", "end", "created", "areas", "projects", "with", "progress", "noteCount",
            "nextTodo", "active", "open", "openTasks", "lastInput", "d")
    slim = lambda xs, n=60: [{k: x.get(k) for k in keys if k in x} for x in xs[:n]]
    return {"today": tds,
            "counts": {"todos": len(todos), "todoDoing": sum(1 for n in todos if n["status"] == "진행 중"),
                       "todoWait": sum(1 for n in todos if n["status"] == "시작 전"), "doing": len(doing),
                       "overdue": len(overdue), "soon7": len(soon7), "backlog": len(backlog), "inbox": len(inbox)},
            "board": {k: slim(v) for k, v in board.items()}, "recent": slim(recent), "overdue": slim(overdue, 10),
            "upcoming": slim(upcoming), "checklist": checklist[:12], "doing": slim(doing), "backlog": slim(backlog, 30),
            "inbox": slim(inbox, 30), "areas": slim(by_recent(areas)), "resources": slim(by_recent(resources)),
            "archives": slim(by_recent(archives))}


def contacts_all(kind: str) -> dict:
    """연락 대시보드 '전체 보기': 통화 전부 · 카톡방 전부 (요약은 노트에 적힌 것만 — AI 를 부르지 않음)."""
    if kind == "calls":
        out = []
        cdir = vp("통화")
        for p in (cdir.glob("*.md") if cdir.exists() else []):
            info = note_info(p)
            fm, _ = frontmatter(p)
            info["summary"] = re.sub(r"\s+", " ", str(fm.get("summary") or ""))[:120]
            info["duration"] = str(fm.get("duration") or "")
            out.append(info)
        out.sort(key=lambda x: x["when"], reverse=True)
        return {"items": out}
    if kind == "rooms":
        kdir, out = vp("카톡"), []
        for d in (kdir.iterdir() if kdir.exists() else []):
            ms = md_files(d) if d.is_dir() else []
            if ms:
                out.append({"room": unicodedata.normalize("NFC", d.name), "months": len(ms), "last": note_info(ms[-1])["when"], "path": rel_of(ms[-1])})
        out.sort(key=lambda r: r["last"], reverse=True)
        return {"items": out}
    raise ValueError("kind")


def contacts() -> dict:
    """연락 대시보드: 연락처 노트(통화 수·마지막 통화·카톡) + 최근 연락 순."""
    out = []
    cdir = vp("연락처")
    for p in (cdir.glob("*.md") if cdir.exists() else []):
        fm, _ = frontmatter(p)
        name = str(fm.get("name") or "").strip()
        if name in ("", "정보 없음"):
            name = str(fm.get("phone") or "").strip() or unicodedata.normalize("NFC", p.stem)
        lc, lk = str(fm.get("last_call") or "")[:16], str(fm.get("last_kakao") or "")[:16]
        out.append({"name": name, "file": unicodedata.normalize("NFC", p.stem), "path": rel_of(p),
                    "calls": int(str(fm.get("call_count") or 0) or 0) if str(fm.get("call_count") or "0").isdigit() else 0,
                    "lastCall": lc, "lastKakao": lk, "last": max(lc, lk), "memo": str(fm.get("memo") or "")[:80]})
    out.sort(key=lambda c: c["last"], reverse=True)
    # 연락처 노트가 없는 카톡방도 (최근 대화 순)
    kdir = vp("카톡")
    rooms = []
    for d in (kdir.iterdir() if kdir.exists() else []):
        if d.is_dir():
            ms = md_files(d)
            if ms:
                rooms.append({"room": unicodedata.normalize("NFC", d.name), "months": len(ms), "last": note_info(ms[-1])["when"]})
    rooms.sort(key=lambda r: r["last"], reverse=True)
    td = date.today()
    wk = (td - timedelta(days=7)).isoformat()
    calls = []
    cdir2 = vp("통화")
    for p in (cdir2.glob("*.md") if cdir2.exists() else []):
        calls.append((p, note_info(p)))
    calls.sort(key=lambda x: x[1]["when"], reverse=True)
    recent_calls = []
    for p, info in calls[:15]:
        fm, _ = frontmatter(p)
        info["summary"] = re.sub(r"\s+", " ", str(fm.get("summary") or ""))[:120]
        info["duration"] = str(fm.get("duration") or "")
        recent_calls.append(info)
    for r in rooms[:40]:
        d0 = kdir / r["room"]
        ms = md_files(d0) if d0.exists() else []
        if not ms:
            ms = sorted(x for x in kdir.iterdir() if x.is_dir() and unicodedata.normalize("NFC", x.name) == r["room"] for x in md_files(x))
        r["path"] = rel_of(ms[-1]) if ms else ""
        r["summary"] = conv_gist(ms[-1], "kakao") if ms else ""
    return {"contacts": out, "rooms": rooms[:40], "calls": recent_calls,
            "counts": {"contacts": len(out), "rooms": len(rooms), "week": sum(1 for c in out if c["last"] >= wk),
                       "mailTodo": len(mails()["items"]), "mailRecent": sum(1 for x in mails()["recent"] if x.get("kind") == "person"),
                       "calls": sum(c["calls"] for c in out)}}


def person(name: str) -> dict:
    name = unicodedata.normalize("NFC", name.strip())
    if not name:
        raise KeyError(name)
    info = next((c for c in contacts()["contacts"] if c["name"] == name or c["file"] == name), None)
    calls, talks = [], []
    for p in notes():
        rel = rel_of(p)
        if rel.startswith("통화/"):
            fm, _ = frontmatter(p)
            keys = {name} | ({info["file"]} if info else set())
            if any(k and (k in str(fm.get("name", "")) or k in str(fm.get("contact", "")) or k == str(fm.get("phone", ""))) for k in keys):
                ni = note_info(p)
                calls.append({**ni, "summary": str(fm.get("summary") or "")[:160], "duration": str(fm.get("duration") or "")})
        elif rel.startswith("카톡/") and name in rel.split("/")[1]:
            ti = note_info(p)
            ti["summary"] = conv_gist(p, "kakao")
            talks.append(ti)
    calls.sort(key=lambda x: x["when"], reverse=True)
    talks.sort(key=lambda x: x["when"], reverse=True)
    tasks_ = [t for t in load_tasks() if name in t["who"]]
    m = mails()
    ml = [x for x in m["items"] + m["recent"] if name and (name in x["name"] or x["name"] in (name,))]
    uniq = list({x["id"]: x for x in ml}.values())
    cf = _contact_file(name) or (_contact_file(info["file"]) if info else None)
    notes_txt = _memo_section(cf.read_text(encoding="utf-8")) if cf else ""
    memo1 = str(frontmatter(cf)[0].get("memo") or "") if cf else ""
    return {"name": name, "info": info, "calls": calls[:40], "talks": talks[:24], "tasks": tasks_, "memo": memo1, "notes": notes_txt, "hasContact": bool(cf),
            "mails": sorted(uniq, key=lambda x: x["when"], reverse=True)[:20]}


def spend() -> dict:
    """이번 달 소비 (라포 홈 칸) — 소비 대시보드와 같은 규칙(분류 · 메모 · 결제 취소 짝)."""
    ym = date.today().strftime("%Y-%m")
    rows = pair_cancels([p for p in pays() if p["date"].startswith(ym)])
    total = sum(r["amount"] for r in rows)
    allp = pays()
    cats = SPEND_CATS + sorted({p["cat"] for p in allp} - set(SPEND_CATS))
    by = {}
    for r in rows:
        by[r["cat"]] = by.get(r["cat"], 0) + r["amount"]
    return {"month": ym, "total": total, "count": sum(1 for r in rows if r["amount"] > 0 and not r.get("canceledBy")), "cats": cats,
            "byCat": sorted(([k, v] for k, v in by.items() if v > 0), key=lambda x: -x[1]),
            "recent": sorted(rows, key=lambda r: r["date"] + r["time"], reverse=True)[:12]}

def upcoming_days() -> list[dict]:
    d = read_json(plugin_dir() / "upcoming.json", {})
    td = date.today().isoformat()
    return [e for e in d.get("events", []) if str(e.get("date", "")) >= td][:10]


# ---------- 쓰기: 새 노트 · 노트 고치기 · 속성 바꾸기 (끌어다 놓기) ----------
# 메인 맥의 볼트 파일을 바로 고친다 → 옵시디언(PARA Auto Mover 포함)이 그대로 받아서 정리한다.
WRITE_LOCK = threading.Lock()
NOTE_ST = ["메모용", "시작 전", "진행 중", "완료", "중단"]
PROJECT_ST = ["시작 안 함", "진행 중", "완료", "중단"]


def safe_name(s: str) -> str:
    s = re.sub(r'[\\/:*?"<>|#^\[\]\r\n\t]', " ", str(s or ""))
    return re.sub(r"\s+", " ", s).strip(" .")[:80].strip()


def vault_file(rel: str, must_exist: bool = True) -> Path:
    """볼트 안 .md 파일만 (숨김·밑줄 폴더, 볼트 밖은 안 됨)."""
    rel = rel[6:] if rel.startswith("vault:") else rel
    p = real(VAULT / rel).resolve()
    if VAULT.resolve() not in p.parents or p.suffix != ".md":
        raise PermissionError(rel)
    parts = p.relative_to(VAULT.resolve()).parts
    if any(x.startswith(IGNORE_TOP) for x in parts[:-1]) or parts[-1].startswith("."):
        raise PermissionError(rel)
    if must_exist and not p.exists():
        raise KeyError(rel)
    return p


def text_hash(t: str) -> str:
    return hashlib.sha1(t.encode("utf-8")).hexdigest()[:16]


def _yaml_val(v) -> str:
    if isinstance(v, list):
        return "\n" + "".join(f'  - "{str(x).replace(chr(34), "")}"\n' for x in v) if v else " []\n"
    v = str(v)
    return f' "{v}"\n' if re.search(r'[:#\[\]{}]|^\s|\s$', v) else f" {v}\n"


def fm_set(text: str, updates: dict) -> str:
    """앞 속성(---) 의 키만 바꾸고 나머지 줄은 그대로. 값이 None 이면 키를 지운다."""
    if text.startswith("---\n") and "\n---" in text[4:]:
        end = text.index("\n---", 4)
        head, rest = text[4:end], text[end + 4:]
    else:
        head, rest = "", "\n" + text
    lines = head.split("\n") if head else []
    def kv(k, v):
        return f"{k}:{_yaml_val(v)}" if isinstance(v, list) and v else f"{k}:{_yaml_val(v).rstrip(chr(10))}\n"
    body, skip, done = "", False, set()
    for line in lines:
        m = re.match(r"^([A-Za-z_][\w-]*):", line)
        if m:
            k = m.group(1)
            skip = k in updates
            if skip:
                done.add(k)
                if updates[k] is not None:
                    body += kv(k, updates[k])        # 같은 자리에 새 값
                continue
            body += line + "\n"
        elif skip and re.match(r"^\s+-\s", line):
            continue
        else:
            skip = False
            body += line + "\n"
    for k, v in updates.items():
        if k not in done and v is not None:
            body += kv(k, v)
    return "---\n" + body + "---" + (rest if rest.startswith("\n") else "\n" + rest)


def wiki(names) -> list:
    return [f"[[{safe_name(n)}]]" for n in names if safe_name(n)]


def _fill_tpl(t: str, title: str) -> str:
    now = datetime.now()
    def date_fmt(m):
        f = (m.group(1) or ":YYYY-MM-DD")[1:]
        return f.replace("YYYY", f"{now:%Y}").replace("MM", f"{now:%m}").replace("DD", f"{now:%d}").replace("HH", f"{now:%H}").replace("mm", f"{now:%M}")
    t = re.sub(r"\{\{date(:[^}]*)?\}\}", date_fmt, t)
    return t.replace("{{title}}", title).replace("{{time}}", f"{now:%H:%M}")


def new_item(d: dict) -> dict:
    kind = d.get("kind") if d.get("kind") in ("note", "project", "area") else "note"
    name = safe_name(d.get("name"))
    if not name:
        raise ValueError("이름을 적어 주세요")
    folder = {"project": f"1. Projects/{name}", "area": f"2. Areas/{name}"}.get(kind, "0. Inbox")
    p = vault_file(f"{folder}/{name}.md", must_exist=False)
    if p.exists() and d.get("auto"):          # 이름 없이 만든 것: 「… (2)」 처럼 뒤에 번호
        base, n = name, 2
        while p.exists():
            name = f"{base} ({n})"
            folder = {"project": f"1. Projects/{name}", "area": f"2. Areas/{name}"}.get(kind, "0. Inbox")
            p, n = vault_file(f"{folder}/{name}.md", must_exist=False), n + 1
    if p.exists():
        raise ValueError(f"같은 이름이 이미 있어요: {folder}/{name}.md")
    tpl = real(VAULT / "_Templates" / {"project": "프로젝트.md", "area": "영역.md"}.get(kind, "노트.md"))
    text = _fill_tpl(tpl.read_text(encoding="utf-8"), name) if tpl.exists() else f"---\ntype: {kind}\ncreated: {date.today()}\n---\n"
    up = {"type": kind}
    st = str(d.get("status") or "")
    if st in (NOTE_ST if kind == "note" else PROJECT_ST) or (kind == "area" and st == "영역"):
        up["status"] = st
    if kind != "area" and d.get("area"):
        up["area"] = wiki(d["area"] if isinstance(d["area"], list) else [d["area"]])
    if kind in ("note", "project") and d.get("with"):
        ws = d["with"] if isinstance(d["with"], list) else [d["with"]]
        up["with"] = [contact_link(safe_name(w)) or f"[[{safe_name(w)}]]" for w in ws if safe_name(w)]
    if kind == "note" and d.get("project"):
        up["project"] = wiki(d["project"] if isinstance(d["project"], list) else [d["project"]])
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(d.get("end") or "")):
        up["end"] = d["end"]
    text = fm_set(text, up)
    body = str(d.get("body") or "").strip()
    if body:
        text = text.rstrip("\n") + "\n\n" + body[:100000] + "\n"
    if kind == "note" and d.get("task"):
        head = text.split("\n---", 1)[0]
        if not re.search(r"^tags:", head, re.M) or re.search(r"^tags:\s*(\[\s*\])?\s*$", head, re.M):
            text = fm_set(text, {"tags": ["할일"]})          # 비어 있으면 할일 태그 (플러그인 할 일 노트와 같게)
    with WRITE_LOCK:
        p.parent.mkdir(parents=True, exist_ok=True)
        if p.exists():
            raise ValueError("같은 이름이 이미 있어요")
        p.write_text(text, encoding="utf-8")
    if kind == "note" and d.get("task"):
        # 라포 홈 '+ 할 일': 노트와 함께 할 일 목록(할 일.md)에도 — 📝 로 이어서 (플러그인과 같은 방식)
        ws = d.get("with") or []
        t = {"text": name, "status": " ", "prio": "보통", "due": up.get("end", ""), "time": "",
             "who": ", ".join(safe_name(w) for w in (ws if isinstance(ws, list) else [ws]) if safe_name(w)),
             "ctx": "", "link": "", "note": f"[[{name}]]", "id": secrets.token_hex(3)}
        with LOCK:
            tp = tasks_path()
            cur = tp.read_text(encoding="utf-8") if tp.exists() else TASKS_HEAD
            tp.parent.mkdir(parents=True, exist_ok=True)
            tp.write_text(cur.rstrip("\n") + "\n" + task_line(t) + "\n", encoding="utf-8")
    return {"path": "vault:" + unicodedata.normalize("NFC", p.relative_to(VAULT.resolve()).as_posix())}


def save_note(d: dict) -> dict:
    """노트 고치기: 본문 + 속성(status·end·area·project). 그사이 옵시디언에서 바뀌었으면 덮어쓰지 않고 알린다."""
    p = vault_file(str(d.get("path", "")))
    with WRITE_LOCK:
        cur = p.read_text(encoding="utf-8")
        if d.get("base") and d["base"] != text_hash(cur):
            raise FileExistsError("그사이 메인 맥에서 이 노트가 바뀌었어요. 다시 열어서 고쳐 주세요.")
        new = cur
        if "body" in d:
            m = re.match(r"^---\n[\s\S]*?\n---\n?", cur)
            new = (m.group(0) if m else "") + str(d["body"])[:200000]
            if not new.endswith("\n"):
                new += "\n"
        props = d.get("props") or {}
        up = {}
        if "status" in props:
            up["status"] = str(props["status"])[:20] or None
        if "end" in props:
            up["end"] = props["end"] if re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(props["end"] or "")) else None
        for k in ("area", "project"):
            if k in props:
                v = props[k] if isinstance(props[k], list) else [x for x in re.split(r"\s*,\s*", str(props[k] or "")) if x]
                up[k] = wiki(v)
        if up:
            new = fm_set(new, up)
        if new != cur:
            p.write_text(new, encoding="utf-8")
    if new != cur:
        follow_note(p)
    return {"ok": True, "hash": text_hash(new)}


def set_props(d: dict) -> dict:
    """끌어다 놓기: 상태 바꾸기, 영역·프로젝트에 넣기 (맨 앞에 넣고 나머지는 그대로 — PARA 대시보드와 같게)."""
    p = vault_file(str(d.get("path", "")))
    with WRITE_LOCK:
        cur = p.read_text(encoding="utf-8")
        fm, _ = frontmatter(p)
        up = {}
        if d.get("status") is not None:
            st = str(d["status"])
            if st not in NOTE_ST + PROJECT_ST + ["영역", "자원", "아카이브"]:
                raise ValueError("알 수 없는 상태예요")
            up["status"] = st
        for k in ("area", "project"):
            if d.get(k):
                name = safe_name(d[k])
                now = link_names(fm.get(k))
                up[k] = wiki([name] + [n for n in now if n != name])
        # 바꾸기(set): 목록을 통째로 — 화면의 속성 칩에서 고칠 때
        st_ = d.get("set") or {}
        for k in ("area", "project"):
            if k in st_:
                up[k] = wiki([x for x in (st_[k] or []) if safe_name(x)])
        if "with" in st_:
            up["with"] = [contact_link(safe_name(x)) or f"[[{safe_name(x)}]]" for x in (st_["with"] or []) if safe_name(x)]
        if "end" in st_:
            up["end"] = st_["end"] if re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(st_["end"] or "")) else ""
        if st_.get("type") in ("note", "project", "area", "resource", "archive"):
            up["type"] = st_["type"]
        if st_.get("status") in NOTE_ST + PROJECT_ST + ["영역", "자원", "아카이브"]:
            up["status"] = st_["status"]
        if not up:
            raise ValueError("바꿀 것이 없어요")
        new = fm_set(cur, up)
        p.write_text(new, encoding="utf-8")
    if "status" in up:
        follow_note(p)
    return {"ok": True}


def rename_item(d: dict) -> dict:
    """노트·프로젝트·영역 이름 바꾸기. 옵시디언처럼 볼트 안의 [[링크]] 도 함께 고친다.
    프로젝트·영역이 「폴더/같은 이름.md」 꼴이면 폴더 이름도 같이 바꾼다."""
    p = vault_file(str(d.get("path", "")))
    new = safe_name(d.get("name"))
    if not new:
        raise ValueError("새 이름을 적어 주세요")
    old = unicodedata.normalize("NFC", p.stem)
    if new == old:
        return {"path": "vault:" + unicodedata.normalize("NFC", p.relative_to(VAULT.resolve()).as_posix()), "links": 0}
    if p.name in ("할 일.md", "라포 홈.md", "PARA 대시보드.md"):
        raise PermissionError(p.name)
    folder_note = unicodedata.normalize("NFC", p.parent.name) == old and p.parent != VAULT.resolve()
    if folder_note:
        dst_dir = p.parent.with_name(new)
        dst = dst_dir / f"{new}.md"
    else:
        dst_dir, dst = p.parent, p.with_name(f"{new}.md")
    rel_dst = unicodedata.normalize("NFC", dst.relative_to(VAULT.resolve()).as_posix())
    vault_file(rel_dst, must_exist=False)                          # 볼트 안 · 숨김 폴더 아님 확인
    if dst.exists() or (folder_note and dst_dir.exists()) or any(
            unicodedata.normalize("NFC", x.stem) == new for x in VAULT.rglob(f"*.md") if ".trash" not in x.parts):
        raise FileExistsError(f"'{new}' 이름의 노트가 이미 있어요")
    link = re.compile(r"\[\[((?:[^\]|#\n]*/)?)" + re.escape(old) + r"(?=[\]|#])")
    changed = 0
    with WRITE_LOCK:
        if folder_note:
            p.parent.rename(dst_dir)
            (dst_dir / p.name).rename(dst)
        else:
            p.rename(dst)
        for f in VAULT.rglob("*.md"):
            parts = f.relative_to(VAULT).parts
            if parts and (parts[0].startswith(".") or parts[0] == ".trash"):
                continue
            try:
                t = f.read_text(encoding="utf-8")
            except Exception:
                continue
            if "[[" not in t or old not in unicodedata.normalize("NFC", t):
                continue
            t2 = link.sub(lambda m: "[[" + m.group(1) + new, unicodedata.normalize("NFC", t))
            if t2 != unicodedata.normalize("NFC", t):
                f.write_text(t2, encoding="utf-8")
                changed += 1
    # 즐겨찾기 경로도 따라가게
    old_key = "vault:" + unicodedata.normalize("NFC", p.relative_to(VAULT.resolve()).as_posix())
    new_key = "vault:" + rel_dst
    with ACC_LOCK:
        allf = _rw("favorites.json")
        if any(old_key in v for v in allf.values()):
            _rw("favorites.json", {u: [new_key if x == old_key else x for x in v] for u, v in allf.items()})
    return {"path": new_key, "links": changed}


# ---------- 캘린더 (Rappo 앱이 내보낸 calendar-events.json, 고치기는 calendar-edits.json → Rappo 앱이 맥·구글 캘린더에) ----------
def calendar() -> dict:
    d = read_json(plugin_dir() / "calendar-events.json", None)
    if d is None:
        return {"connected": False, "events": [], "calendars": [], "allCalendars": []}
    keep = ("id", "title", "start", "end", "allDay", "location", "notes", "color", "calendar", "calId", "editable")
    evs = [{k: e.get(k) for k in keep} for e in d.get("events", [])]
    allc = d.get("allCalendars") or list({e["calId"]: {"id": e["calId"], "title": e.get("calendar", ""), "color": e.get("color", ""), "source": ""}
                                          for e in evs if e.get("calId")}.values())
    return {"connected": True, "events": evs, "calendars": d.get("calendars", []), "allCalendars": allc, "defaultCal": d.get("defaultCal", "")}


def cal_edit(d: dict) -> dict:
    op = d.get("op")
    if op not in ("add", "update", "delete"):
        raise ValueError("알 수 없는 일정 작업이에요")
    out = {"op": op}
    if op != "add":
        out["id"] = str(d.get("id") or "")[:300]
        if not out["id"]:
            raise ValueError("일정 id 가 없어요")
    if op != "delete":
        title = re.sub(r"[\r\n]+", " ", str(d.get("title") or "")).strip()[:200]
        if not title:
            raise ValueError("제목을 적어 주세요")
        st, en = str(d.get("start") or ""), str(d.get("end") or "")
        if not (re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}", st) and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}", en)):
            raise ValueError("날짜·시간 형식이 맞지 않아요")
        out.update(title=title, start=st, end=en, allDay=bool(d.get("allDay")), location=str(d.get("location") or "")[:200],
                   notes=str(d.get("notes") or "")[:2000])
        if d.get("calId"):
            out["calId"] = str(d["calId"])[:300]
    p = plugin_dir() / "calendar-edits.json"
    with WRITE_LOCK:
        ops = read_json(p, [])
        ops = ops if isinstance(ops, list) else []
        ops.append(out)
        p.write_text(json.dumps(ops, ensure_ascii=False, indent=1), encoding="utf-8")
    return {"ok": True}


# ---------- 사람 고르기 · 새 사람 ----------
def people_names() -> list[dict]:
    out, seen = [], set()
    c = contacts()
    for x in c["contacts"]:
        if x["name"] not in seen:
            seen.add(x["name"])
            out.append({"name": x["name"], "sub": x["memo"] or (f"통화 {x['calls']}" if x["calls"] else ""), "kind": "contact", "last": x["last"]})
    for r in c["rooms"]:
        if r["room"] not in seen and "," not in r["room"]:
            seen.add(r["room"])
            out.append({"name": r["room"], "sub": "카톡", "kind": "room", "last": r["last"]})
    for t in load_tasks():
        for w in re.split(r"\s*,\s*", t["who"] or ""):
            w = re.sub(r"^\[\[(?:[^\]|]*\|)?([^\]]+)\]\]$", r"\1", w).strip()
            if w and w not in seen:
                seen.add(w)
                out.append({"name": w, "sub": "할 일", "kind": "task", "last": ""})
    return out


def new_person(d: dict) -> dict:
    name = safe_name(d.get("name"))
    if not name:
        raise ValueError("이름을 적어 주세요")
    phone = re.sub(r"[^\d+\-() ]", "", str(d.get("phone") or ""))[:20].strip()
    memo = re.sub(r"[\r\n\"]+", " ", str(d.get("memo") or ""))[:80].strip()
    cdir = vp("연락처")
    p = cdir / f"{name}.md"
    if any(unicodedata.normalize("NFC", x.stem) == name for x in cdir.glob("*.md")) if cdir.exists() else False:
        raise ValueError(f"'{name}' 연락처가 이미 있어요")
    with WRITE_LOCK:
        cdir.mkdir(parents=True, exist_ok=True)
        p.write_text("---\n" f'name: "{name}"\n' f'phone: "{phone}"\n' "tags: [연락처]\n" f'memo: "{memo}"\n' "---\n"
                     f"# {name}\n\n## 라포\n```사람\n```\n\n## 메모\n\n\n## 통화 기록\n\n<!-- calls:start -->\n\n<!-- calls:end -->\n", encoding="utf-8")
    return {"name": name}


# ---------- 할 일 ↔ 노트 (옵시디언 플러그인과 같은 방식: 0. Inbox 노트 + 할 일 줄 끝 📝 [[노트]]) ----------
def find_note(name: str) -> Path | None:
    name = unicodedata.normalize("NFC", name.split("|")[0].split("#")[0].strip())
    for p, rel in vault_notes():
        if unicodedata.normalize("NFC", p.stem) == name:
            return p
    return None


def contact_link(who: str) -> str:
    cdir = vp("연락처")
    for p in (cdir.glob("*.md") if cdir.exists() else []):
        fm, _ = frontmatter(p)
        stem = unicodedata.normalize("NFC", p.stem)
        if stem == who or str(fm.get("name") or "") == who:
            return f"[[{who}]]" if stem == who else f"[[{stem}|{who}]]"
    return ""


def make_task_note(t: dict) -> str:
    """할 일마다 '시작 전' 노트 (PARA 볼트일 때만). 노트 이름을 돌려준다."""
    if not (VAULT / "0. Inbox").exists():
        return ""
    base = safe_name(t["text"]) or "할 일"
    name, n = base, 2
    while find_note(name):
        name, n = f"{base} ({n})", n + 1
    who = t.get("who") or ""
    names = [w.strip() for w in re.split(r"\s*,\s*", who) if w.strip()]
    links = [contact_link(w) or f"[[{safe_name(w)}]]" for w in names]
    wl = ", ".join(links)
    with_ = ("with:\n" + "".join(f'  - "{x}"\n' for x in links)) if links else ""
    body = (f"---\ntype: note\nstatus: 시작 전\narea: []\nproject: []\n{with_}end: {t.get('due') or ''}\ncreated: {date.today()}\ntags: [할일]\n---\n"
            f"## 할 일\n- [ ] {t['text']}\n\n" + (f"- 누구와: {wl or who}\n" if who else "") + (f"- 무슨 일: {t['ctx']}\n" if t.get("ctx") else "")
            + (f"- 출처: {t['link']}\n" if t.get("link") else "") + "- 할 일 목록: [[할 일]]\n\n## 메모\n\n")
    (VAULT / "0. Inbox" / f"{name}.md").write_text(body, encoding="utf-8")
    return name


def tasks_with_notes() -> list[dict]:
    """할 일 + 이어진 노트(📝)의 프로젝트 · 영역 · 상태 (화면에 함께 보여 주려고)."""
    ts = load_tasks()
    want, moved = {}, {}
    for t in ts:
        if note_key(t):
            want.setdefault(note_key(t), []).append(t)
    if want:
        for p, rel in vault_notes():
            nm = unicodedata.normalize("NFC", p.stem)
            if nm in want:
                fm, _ = frontmatter(p)
                for t in want.pop(nm):
                    t["projects"], t["areas"] = link_names(fm.get("project")), link_names(fm.get("area"))
                    t["noteStatus"] = str(fm.get("status") or "")
                    t["noteWith"] = link_names(fm.get("with"), alias=True)
                    st = line_status(t, t["noteStatus"])
                    if st != t["status"]:            # 노트만 바뀜 (옵시디언·다른 기기에서) → 할 일도
                        t["status"], moved[nm] = st, p
                if not want:
                    break
    if moved and not OFFLINE:                        # 연결이 끊긴 사본에서는 보여 주기만
        try:
            lines_follow(moved)
        except Exception as e:
            print(f"할 일 상태를 맞추지 못함: {e}", file=sys.stderr)
    return ts


def task_props(key: str, d: dict) -> dict:
    """할 일 속성 칩에서 고치기: 누구와 · 마감은 할 일 줄(+ 이어진 노트), 프로젝트 · 영역은 이어진 노트(없으면 만들어서)."""
    st = d.get("set") or {}
    line_ch = {}
    if "with" in st:
        line_ch["who"] = ", ".join(safe_name(x) for x in (st["with"] or []) if safe_name(x))
    if "end" in st:
        line_ch["due"] = st["end"] if re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(st["end"] or "")) else ""
    if line_ch:
        update_task(key, line_ch)
    note_set = {k: st[k] for k in ("area", "project", "with", "end") if k in st}
    if note_set and ("area" in st or "project" in st or any(t["key"] == key and t["note"] for t in load_tasks())):
        path = task_note(key)["path"]
        set_props({"path": path, "set": note_set})
    return {"ok": True}


def task_note(key: str) -> dict:
    """할 일을 누르면: 이어진 노트(📝)가 있으면 그 노트, 없으면 만들어 잇고 그 노트."""
    with LOCK:
        ls = tasks_path().read_text(encoding="utf-8").split("\n")
        for i, l in enumerate(ls):
            t = parse_task(l, i)
            if t and t["key"] == key:
                break
        else:
            raise KeyError(key)
        m = re.search(r"\[\[([^\]|]+)", t["note"] or "")
        p = find_note(m.group(1)) if m else None
        if not p:
            name = make_task_note(t)
            if not name:
                raise ValueError("이 볼트에는 0. Inbox 폴더가 없어서 노트를 만들 수 없어요")
            t["note"] = f"[[{name}]]"
            ls[i] = task_line(t)
            tasks_path().write_text("\n".join(ls), encoding="utf-8")
            p = VAULT / "0. Inbox" / f"{name}.md"
    return {"path": "vault:" + unicodedata.normalize("NFC", p.resolve().relative_to(VAULT.resolve()).as_posix())}


# ---------- 💳 소비 대시보드 (<base>/소비/YYYY-MM.md, 플러그인과 같은 줄 형식 · 분류 · 취소 짝) ----------
PAY_RE = re.compile(r"^\s*-\s+(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}) · (-?[\d,]+)원 · (.*?) · (.*?) · (.*?)(?:\s+#(\S+))?(?:\s+\^([pc])([0-9a-fk]+))?\s*$")
OLD_CAT = {"배달외식": "생활", "식료품": "생활", "생활용품": "생활", "장보기생활": "생활", "쇼핑": "생활", "교통": "생활", "구독디지털": "생활",
           "공과금통신": "생활", "패션뷰티": "사치", "사치기호": "사치", "여가문화": "여가", "의료건강": "의료"}   # 플러그인과 같은 예전 분류 → 새 분류


def _nm(x: str) -> str:
    return re.sub(r"\s+", "", re.sub(r"\s*주식회사$", "", re.sub(r"^(주식회사|\(주\)|㈜)\s*", "", x or "")))


def pays() -> list[dict]:
    data = read_json(plugin_dir() / "data.json", {})
    by_id, by_m = data.get("catById") or {}, data.get("catMap") or {}
    out = []
    sdir = vp("소비")
    for f in sorted(sdir.glob("*.md")) if sdir.exists() else []:
        for l in f.read_text(encoding="utf-8").split("\n"):
            m = PAY_RE.match(l)
            if not m:
                continue
            key = (m.group(8) or "") + (m.group(9) or "")
            merchant = m.group(4).strip()
            cat = by_id.get(key) or by_m.get(merchant) or m.group(7) or "기타"
            amt = int(m.group(3).replace(",", ""))
            pk = key if re.fullmatch(r"[pc][0-9a-fk]+", key) else f"{m.group(1)} {m.group(2)}|{amt}|{merchant}"
            out.append({"date": m.group(1), "time": m.group(2), "amount": amt, "merchant": merchant,
                        "memo": m.group(5).strip() if m.group(5).strip() != "-" else "", "card": m.group(6).strip(), "cat": OLD_CAT.get(cat, cat), "key": key,
                        "payKey": pk, "payMemo": str((data.get("payMemo") or {}).get(pk) or ""), "shopMemo": str((data.get("shopMemo") or {}).get(merchant) or "")})
    return out


SPEND_CATS = ["생활", "의료", "사치", "여가", "사교", "기타"]


def _plugin_data_update(fn):
    """data.json (Rappo 플러그인 설정) 고치기 — 플러그인이 바뀐 파일을 다시 읽는다(onExternalSettingsChange)."""
    p = plugin_dir() / "data.json"
    with WRITE_LOCK:
        d = read_json(p, {})
        fn(d)
        tmp = p.with_suffix(".tmp")
        tmp.write_text(json.dumps(d, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(p)


def spend_edit(d: dict) -> dict:
    """결제 한 건: 분류(이 결제만 / 이 가게 모두) · 결제 메모 · 가게 메모 — 플러그인과 같은 자리에 저장."""
    pk, merchant = str(d.get("payKey") or ""), str(d.get("merchant") or "")
    allp = pays()
    target = next((x for x in allp if x["payKey"] == pk), None)
    if not target:
        raise KeyError(pk)
    merchant = target["merchant"]
    cat = d.get("cat")
    if cat is not None and not re.fullmatch(r"[^\s#^|]{1,12}", str(cat)):
        raise ValueError("알 수 없는 분류예요")
    all_shop = bool(d.get("allShop"))
    if cat:
        # 결제 기록 줄의 #태그도 바꾼다 (이 결제만 / 이 가게 모두)
        sdir = vp("소비")
        with WRITE_LOCK:
            for f in sdir.glob("*.md"):
                lines, changed = f.read_text(encoding="utf-8").split("\n"), False
                for i, l in enumerate(lines):
                    m = PAY_RE.match(l)
                    if not m:
                        continue
                    key = (m.group(8) or "") + (m.group(9) or "")
                    if (all_shop and m.group(4).strip() == merchant) or (not all_shop and key and key == target["key"]):
                        nl = re.sub(r"\s+#\S+(?=\s+\^[pc]|\s*$)", "", l)
                        nl = re.sub(r"(\s+\^[pc][0-9a-fk]+)?\s*$", lambda x: f" #{cat}{x.group(0)}", nl, count=1)
                        if nl != l:
                            lines[i], changed = nl, True
                if changed:
                    f.write_text("\n".join(lines), encoding="utf-8")
    def upd(D):
        if cat:
            if all_shop:
                D.setdefault("catMap", {})[merchant] = cat
                shop_keys = {x["key"] for x in allp if x["merchant"] == merchant} | {x["payKey"] for x in allp if x["merchant"] == merchant}
                for k in [k for k in (D.get("catById") or {}) if k in shop_keys]:
                    D["catById"].pop(k, None)
            else:
                D.setdefault("catById", {})[target["key"] or pk] = cat
        if "payMemo" in d:
            v = re.sub(r"[\r\n]+", " ", str(d["payMemo"] or "")).strip()[:80]
            pm = D.setdefault("payMemo", {})
            if v:
                pm[pk] = v
            else:
                pm.pop(pk, None)
        if "shopMemo" in d:
            v = re.sub(r"[\r\n]+", " ", str(d["shopMemo"] or "")).strip()[:40]
            sm = D.setdefault("shopMemo", {})
            if v:
                sm[merchant] = v
            else:
                sm.pop(merchant, None)
    _plugin_data_update(upd)
    return {"ok": True}


def pair_cancels(lst: list[dict]) -> list[dict]:
    at = lambda p: f"{p['date']} {p['time']}"
    for c in sorted((p for p in lst if p["amount"] < 0), key=at):
        cands = [p for p in lst if p["amount"] == -c["amount"] and not p.get("canceledBy") and p["date"][:7] == c["date"][:7]]
        if not cands:
            continue
        cands.sort(key=lambda p: (0 if _nm(p["merchant"]) == _nm(c["merchant"]) else 1, 0 if at(p) <= at(c) else 1,
                                  abs((date.fromisoformat(p["date"]) - date.fromisoformat(c["date"])).days)))
        cands[0]["canceledBy"] = at(c)
        c["cancels"] = at(cands[0])
    return lst


def spend_month(ym: str) -> dict:
    if not re.fullmatch(r"\d{4}-\d{2}", ym or ""):
        ym = date.today().strftime("%Y-%m")
    allp = pays()
    y, mo = map(int, ym.split("-"))
    pm = f"{y - 1}-12" if mo == 1 else f"{y}-{mo - 1:02d}"
    cur = pair_cancels([dict(p) for p in allp if p["date"].startswith(ym)])
    prev = [p for p in allp if p["date"].startswith(pm)]
    today_ = date.today()
    is_now = ym == today_.strftime("%Y-%m")
    day_n = today_.day if is_now else 31
    total = sum(p["amount"] for p in cur)
    last_same = sum(p["amount"] for p in prev if int(p["date"][8:]) <= day_n)
    per = {}
    for p in cur:
        per[int(p["date"][8:])] = per.get(int(p["date"][8:]), 0) + p["amount"]
    cats, shops = {}, {}
    for p in cur:
        if p.get("canceledBy") or p.get("cancels"):
            continue
        cats[p["cat"]] = cats.get(p["cat"], 0) + p["amount"]
        e = shops.setdefault(p["merchant"], {"v": 0, "n": 0})
        e["v"] += p["amount"]
        e["n"] += 1
    import calendar as _cal
    months = {}
    for p in allp:
        if p["date"][:4] == str(y):
            months[p["date"][:7]] = months.get(p["date"][:7], 0) + p["amount"]
    mcnt = {}
    for p in pair_cancels([dict(p) for p in allp if p["date"][:4] == str(y)]):
        if p["amount"] > 0 and not p.get("canceledBy"):
            mcnt[p["date"][:7]] = mcnt.get(p["date"][:7], 0) + 1
    budget = float(read_json(plugin_dir() / "data.json", {}).get("budget") or 0)
    return {"month": ym, "prev": pm, "next": f"{y + 1}-01" if mo == 12 else f"{y}-{mo + 1:02d}", "isNow": is_now, "dayN": day_n,
            "days": _cal.monthrange(y, mo)[1], "total": total, "count": sum(1 for p in cur if p["amount"] > 0 and not p.get("canceledBy")),
            "lastSame": last_same, "budget": budget, "perDay": per,
            "cats": sorted(([k, v] for k, v in cats.items() if v > 0), key=lambda x: -x[1]),
            "shops": sorted(([k, e["v"], e["n"]] for k, e in shops.items() if e["v"] > 0), key=lambda x: -x[1])[:8],
            "list": sorted(cur, key=lambda p: p["date"] + p["time"], reverse=True),
            "year": [[f"{y}-{m:02d}", months.get(f"{y}-{m:02d}", 0), mcnt.get(f"{y}-{m:02d}", 0)] for m in range(1, 13)],
            "allCats": SPEND_CATS + sorted({p["cat"] for p in allp} - set(SPEND_CATS)),
            "hasAny": bool(allp)}


# ---------- 📊 데이터베이스 (옵시디언 Bases ```base 블록) — 자주 쓰는 문법만 안전하게 ----------
# filters: and / or / not 목록, 식: file.hasLink(this.file) · file.inFolder("x") · file.hasTag("x") · 속성 == != > < · || && !
# views: type: table, name, order(열), sort(property, direction), limit
import ast as _ast

LINK_CACHE: dict[str, tuple[float, set]] = {}


def _links_of(p: Path, text: str | None = None) -> set:
    k, mt = str(p), p.stat().st_mtime
    c = LINK_CACHE.get(k)
    if c and c[0] == mt:
        return c[1]
    t = text if text is not None else p.read_text(encoding="utf-8")
    out = {unicodedata.normalize("NFC", m.split("|")[0].split("#")[0].split("/")[-1].strip()) for m in re.findall(r"\[\[([^\]]+)\]\]", t)}
    LINK_CACHE[k] = (mt, out)
    return out


def mini_yaml(src: str):
    """base 블록에 쓰이는 만큼의 YAML (들여쓰기 사전 · 목록 · 따옴표 문자열 · 숫자)."""
    lines = [l.rstrip() for l in src.replace("\t", "  ").split("\n") if l.strip() and not l.strip().startswith("#")]
    def scalar(v):
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
            return v[1:-1]
        if re.fullmatch(r"-?\d+", v):
            return int(v)
        return {"true": True, "false": False, "null": None, "": None}.get(v, v)
    def block(i, ind):
        if i >= len(lines):
            return None, i
        if lines[i].lstrip().startswith("- "):
            out = []
            while i < len(lines) and (len(lines[i]) - len(lines[i].lstrip())) == ind and lines[i].lstrip().startswith("- "):
                body = lines[i].lstrip()[2:]
                m = re.match(r"^([A-Za-z_][\w.\-]*):\s*(.*)$", body)
                if m and not body.startswith(("'", '"')):
                    # 목록 안 사전: 첫 키를 이 줄에서, 나머지는 더 깊은 들여쓰기
                    sub_ind = ind + 2
                    lines[i] = " " * sub_ind + body
                    d, i = mapping(i, sub_ind)
                    out.append(d)
                else:
                    out.append(scalar(body))
                    i += 1
            return out, i
        return mapping(i, ind)
    def mapping(i, ind):
        d = {}
        while i < len(lines) and (len(lines[i]) - len(lines[i].lstrip())) == ind and not lines[i].lstrip().startswith("- "):
            m = re.match(r"^\s*([^:]+?):\s*(.*)$", lines[i])
            if not m:
                i += 1
                continue
            k, v = m.group(1).strip().strip("'\""), m.group(2)
            i += 1
            if v.strip():
                d[k] = scalar(v)
            elif i < len(lines):
                nxt = len(lines[i]) - len(lines[i].lstrip())
                if nxt > ind or (nxt == ind and lines[i].lstrip().startswith("- ")):
                    d[k], i = block(i, nxt)
                else:
                    d[k] = None
        return d, i
    return block(0, 0)[0] if lines else {}


class _Ctx:
    def __init__(self, it, this):
        self.it, self.this = it, this


def _eval(node, c: _Ctx):
    E = lambda n: _eval(n, c)
    if isinstance(node, _ast.Expression):
        return E(node.body)
    if isinstance(node, _ast.BoolOp):
        vals = [E(v) for v in node.values]
        return all(vals) if isinstance(node.op, _ast.And) else any(vals)
    if isinstance(node, _ast.UnaryOp) and isinstance(node.op, _ast.Not):
        return not E(node.operand)
    if isinstance(node, _ast.Compare):
        left = E(node.left)
        for op, rn in zip(node.ops, node.comparators):
            right = E(rn)
            l2, r2 = (str(left) if left is not None else ""), (str(right) if right is not None else "")
            ok = {_ast.Eq: lambda: l2 == r2, _ast.NotEq: lambda: l2 != r2, _ast.Gt: lambda: l2 > r2, _ast.Lt: lambda: l2 < r2,
                  _ast.GtE: lambda: l2 >= r2, _ast.LtE: lambda: l2 <= r2}.get(type(op), lambda: False)()
            if not ok:
                return False
            left = right
        return True
    if isinstance(node, _ast.Constant):
        return node.value
    if isinstance(node, _ast.Name):
        v = c.it["fm"].get(node.id)
        return ", ".join(link_names(v, alias=True)) if isinstance(v, list) else v
    if isinstance(node, _ast.Attribute):
        base = node.value.id if isinstance(node.value, _ast.Name) else (node.value.value.id + "." + node.value.attr if isinstance(node.value, _ast.Attribute) and isinstance(node.value.value, _ast.Name) else "")
        if base == "file":
            return {"name": c.it["name"], "folder": c.it["folder"], "path": c.it["rel"], "ctime": c.it["created"], "mtime": c.it["mtime"],
                    "ext": "md", "basename": c.it["name"]}.get(node.attr)
        if base == "note":
            return c.it["fm"].get(node.attr)
        if base in ("this", "this.file"):
            return c.this.get(node.attr) if base == "this" else c.this.get("name")
        return None
    if isinstance(node, _ast.Call) and isinstance(node.func, _ast.Attribute):
        obj = node.func.value
        objn = obj.id if isinstance(obj, _ast.Name) else ""
        args = node.args
        if objn == "file" and node.func.attr == "hasLink":
            target = c.this.get("name") if args and isinstance(args[0], _ast.Attribute) else str(E(args[0])) if args else ""
            return target in c.it["links"]
        if objn == "file" and node.func.attr == "inFolder":
            f = str(E(args[0])).strip("/") if args else ""
            return c.it["folder"] == f or c.it["folder"].startswith(f + "/")
        if objn == "file" and node.func.attr == "hasTag":
            tags = c.it["fm"].get("tags") or []
            tags = tags if isinstance(tags, list) else [tags]
            want = [str(E(a)).lstrip("#") for a in args]
            return any(str(t).lstrip("#") == w or str(t).lstrip("#").startswith(w + "/") for t in tags for w in want)
        if node.func.attr == "contains":
            v = E(obj)
            v = " ".join(map(str, v)) if isinstance(v, list) else str(v or "")
            return str(E(args[0])) in v if args else False
        return False
    raise ValueError("지원하지 않는 식")


def _expr(src: str):
    py = str(src).replace("||", " or ").replace("&&", " and ")
    py = re.sub(r"!(?!=)", " not ", py)
    py = re.sub(r"\btrue\b", "True", re.sub(r"\bfalse\b", "False", py))
    return _ast.parse(py.strip(), mode="eval")


def _filt(f, c: _Ctx) -> bool:
    if f is None:
        return True
    if isinstance(f, str):
        try:
            return bool(_eval(_expr(f), c))
        except Exception:
            return True                     # 모르는 식은 거르지 않는다 (빠뜨리는 것보다 보여 주는 쪽)
    if isinstance(f, dict):
        ok = True
        if "and" in f:
            ok = ok and all(_filt(x, c) for x in (f["and"] or []))
        if "or" in f:
            ok = ok and any(_filt(x, c) for x in (f["or"] or []))
        if "not" in f:
            ok = ok and not any(_filt(x, c) for x in (f["not"] or []))
        return ok
    if isinstance(f, list):
        return all(_filt(x, c) for x in f)
    return True


def base_view(path: str, src: str) -> dict:
    """노트 안 ```base 블록을 표로: {views: [{name, columns, rows: [{path, cells}]}]}"""
    me = vault_file(path)
    this = {"name": unicodedata.normalize("NFC", me.stem)}
    this.update({k: v for k, v in frontmatter(me)[0].items()})
    spec = mini_yaml(src) or {}
    if not isinstance(spec, dict):
        raise ValueError("데이터베이스 설정을 읽지 못했어요")
    items = []
    for p, rel in vault_notes():
        try:
            fm, _ = frontmatter(p)
            links = _links_of(p)
        except Exception:
            continue
        items.append({"p": p, "rel": rel, "name": unicodedata.normalize("NFC", p.stem), "folder": rel.rsplit("/", 1)[0] if "/" in rel else "",
                      "fm": fm, "links": links, "created": _cts(fm, p), "mtime": datetime.fromtimestamp(p.stat().st_mtime).strftime("%Y-%m-%d %H:%M")})
    base_items = [it for it in items if _filt(spec.get("filters"), _Ctx(it, this))]
    out = []
    for v in (spec.get("views") or [{"type": "table", "name": "표"}]):
        if not isinstance(v, dict):
            continue
        rows = [it for it in base_items if _filt(v.get("filters"), _Ctx(it, this))]
        cols = [str(c) for c in (v.get("order") or ["file.name"])]
        def val(it, col):
            if col.startswith("file."):
                return {"file.name": it["name"], "file.folder": it["folder"], "file.path": it["rel"], "file.ctime": it["created"],
                        "file.mtime": it["mtime"]}.get(col, "")
            x = it["fm"].get(col.replace("note.", "", 1))
            if isinstance(x, list):
                return ", ".join(link_names(x, alias=True)) or ", ".join(map(str, x))
            return "" if x is None else unicodedata.normalize("NFC", str(x))
        for srt in reversed(v.get("sort") or []):
            if isinstance(srt, dict) and srt.get("property"):
                rows.sort(key=lambda it: val(it, str(srt["property"])), reverse=str(srt.get("direction", "ASC")).upper() == "DESC")
        lim = v.get("limit") if isinstance(v.get("limit"), int) else 200
        out.append({"name": str(v.get("name") or "표"), "type": str(v.get("type") or "table"), "columns": cols,
                    "rows": [{"path": "vault:" + it["rel"], "cells": {c: val(it, c) for c in cols}} for it in rows[:lim]], "total": len(rows)})
    return {"views": out}


# ---------- 사람 메모 (연락처 노트: 속성 memo 한 줄 + '## 메모' 칸) ----------
def _contact_file(name: str) -> Path | None:
    cdir = vp("연락처")
    for p in (cdir.glob("*.md") if cdir.exists() else []):
        fm, _ = frontmatter(p)
        if unicodedata.normalize("NFC", p.stem) == name or str(fm.get("name") or "") == name or str(fm.get("phone") or "") == name:
            return p
    return None


def _memo_section(text: str) -> str:
    m = re.search(r"^## 메모[ \t]*\n(.*?)(?=^## |\Z)", text, re.S | re.M)
    return m.group(1).strip("\n") if m else ""


def person_memo(d: dict) -> dict:
    name = unicodedata.normalize("NFC", str(d.get("name") or "").strip())
    p = _contact_file(name)
    if not p:
        new_person({"name": name})
        p = _contact_file(safe_name(name))
    if not p:
        raise KeyError(name)
    with WRITE_LOCK:
        t = p.read_text(encoding="utf-8")
        if "memo" in d:
            t = fm_set(t, {"memo": re.sub(r"[\r\n\"]+", " ", str(d["memo"] or "")).strip()[:120]})
        if "notes" in d:
            body = str(d["notes"] or "").replace("\r", "").strip("\n")[:20000]
            block = "## 메모\n" + (body + "\n" if body else "") + "\n"
            if re.search(r"^## 메모[ \t]*$", t, re.M):
                t = re.sub(r"^## 메모[ \t]*\n.*?(?=^## |\Z)", lambda _: block, t, count=1, flags=re.S | re.M)
            elif re.search(r"^## 통화 기록", t, re.M):
                t = re.sub(r"^## 통화 기록", lambda _: block + "## 통화 기록", t, count=1, flags=re.M)
            else:
                t = t.rstrip("\n") + "\n\n" + block
        p.write_text(t, encoding="utf-8")
    return {"ok": True}


# ---------- 🗑 노트 지우기 — 옵시디언 휴지통(.trash)으로 옮김 (옵시디언에서 되살릴 수 있게) ----------
def delete_note(user: str, d: dict) -> dict:
    p = vault_file(str(d.get("path") or ""))
    rel = unicodedata.normalize("NFC", p.resolve().relative_to(VAULT.resolve()).as_posix())
    if rel in (f"{BASE}/할 일.md",) or rel.endswith("/라포 홈.md") or rel == "PARA 대시보드.md":
        raise PermissionError(rel)
    trash = VAULT / ".trash"
    with WRITE_LOCK:
        trash.mkdir(exist_ok=True)
        dst, n = trash / p.name, 2
        while dst.exists():
            dst, n = trash / f"{p.stem} {n}{p.suffix}", n + 1
        p.rename(dst)
    # 이 노트에 📝 로 이어진 할 일도 지운 것(-)으로 — 남겨 두면 할 일을 누를 때 노트가 다시 생긴다
    stem = unicodedata.normalize("NFC", p.stem)
    with LOCK:
        tp = tasks_path()
        if tp.exists():
            ls, hit = tp.read_text(encoding="utf-8").split("\n"), False
            for i, l in enumerate(ls):
                t = parse_task(l, i)
                if t and t["status"] == " " and unicodedata.normalize("NFC", t["note"]).strip() in (f"[[{stem}]]", f"[[{rel[:-3]}]]"):
                    ls[i], hit = task_line({**t, "status": "-"}), True
            if hit:
                tp.write_text("\n".join(ls), encoding="utf-8")
    # 즐겨찾기에서도 빼기 (모든 계정)
    with ACC_LOCK:
        allf = _rw("favorites.json")
        key = "vault:" + rel
        if any(key in v for v in allf.values()):
            _rw("favorites.json", {u: [x for x in v if x != key] for u, v in allf.items()})
    return {"ok": True, "trash": ".trash/" + dst.name}


# ---------- ⭐ 즐겨찾기 (계정마다, 서버에 저장 — 어느 기기에서나 같게) ----------
def favorites(user: str) -> list[dict]:
    favs = _rw("favorites.json").get(user, [])
    out = []
    for path in favs:
        try:
            p = vault_file(path)
        except Exception:
            continue
        rel = unicodedata.normalize("NFC", p.resolve().relative_to(VAULT.resolve()).as_posix())
        fm, _ = frontmatter(p)
        out.append({"path": "vault:" + rel, "name": unicodedata.normalize("NFC", p.stem), "type": str(fm.get("type") or "")})
    return out


def set_favorite(user: str, d: dict) -> dict:
    path = str(d.get("path") or "")
    p = vault_file(path)
    key = "vault:" + unicodedata.normalize("NFC", p.resolve().relative_to(VAULT.resolve()).as_posix())
    with ACC_LOCK:
        allf = _rw("favorites.json")
        lst = [x for x in allf.get(user, []) if x != key]
        if d.get("on", True):
            lst.append(key)
        allf[user] = lst[:50]
        _rw("favorites.json", allf)
    return {"items": favorites(user)}


# ---------- 화면 설정 (사용자별, 모든 기기가 같이 씀 — 끈 캘린더 · 강조색) ----------
def get_prefs(user: str) -> dict:
    p = dict(_rw("prefs.json").get(user) or {})
    if "calHidden" not in p:               # 처음엔 옵시디언 플러그인에서 끈 캘린더를 그대로
        hid = read_json(plugin_dir() / "data.json", {}).get("calHidden")
        p["calHidden"] = [str(x) for x in hid][:500] if isinstance(hid, list) else []
    return p


def set_prefs(user: str, d: dict) -> dict:
    up = {}
    if "calHidden" in d:
        v = d["calHidden"]
        if not isinstance(v, list):
            raise ValueError("calHidden 은 목록이어야 해요")
        up["calHidden"] = list(dict.fromkeys(str(x)[:300] for x in v if x))[:500]
    if "accent" in d:
        if d["accent"] not in ("purple", "red"):
            raise ValueError("알 수 없는 강조색이에요")
        up["accent"] = d["accent"]
    if not up:
        raise ValueError("바꿀 설정이 없어요")
    with WRITE_LOCK:
        allp = _rw("prefs.json")
        allp[user] = {**get_prefs(user), **up}
        _rw("prefs.json", allp)
    return {"prefs": allp[user]}


def home_for(user: str) -> dict:
    """홈 · 위젯의 오늘/내일 일정에서 그 사용자가 끈 캘린더는 뺀다."""
    h = memo("home", home)
    hid = set(get_prefs(user).get("calHidden") or [])
    if not hid:
        return h
    keep = lambda xs: [x for x in xs if not (x.get("type") == "cal" and x.get("calId") in hid)]
    return {**h, "todayItems": keep(h["todayItems"]), "tomorrowItems": keep(h["tomorrowItems"])}


def home() -> dict:
    td = date.today().isoformat()
    ts = memo("tasks", tasks_with_notes)
    open_ = [t for t in ts if t["status"] == " "]
    late = [t for t in open_ if t["due"] and t["due"] < td]
    soon = [t for t in open_ if t["due"] and td <= t["due"] and (date.fromisoformat(t["due"]) - date.today()).days <= 3]
    today_items = cal_today(td) + [{"time": t["time"], "text": t["text"], "type": "task"} for t in open_ if t["due"] == td]
    today_items.sort(key=lambda x: x["time"] or "99")
    tm = (date.today() + timedelta(days=1)).isoformat()
    tomorrow_items = sorted(cal_today(tm), key=lambda x: x["time"] or "")
    m = mails()
    now = datetime.now()
    return {"today": td, "label": f"{now.month}월 {now.day}일 {WEEK[now.weekday()]}요일", "host": socket.gethostname().split(".")[0],
            "tasks": {"open": len(open_), "late": len(late), "soon": len(soon)}, "paraVault": (VAULT / "0. Inbox").is_dir(),
            "todayItems": today_items, "tomorrow": tm, "tomorrowItems": tomorrow_items, "mails": m["items"][:5], "mailCount": len(m["items"]), "recent": recent(),
            "spend": spend(), "days": upcoming_days(),
            "recentMail": sorted((x for x in m["recent"] + m["items"] if x.get("kind") == "person"), key=lambda x: x["when"], reverse=True)[:10]}


# ---------- ✨ AI: 메인 맥의 로컬 모델에게 묻기 (노트·할 일을 찾아 붙여서) ----------
# 개인 데이터라 로컬 모델만 쓴다 (claude 등 바깥으로 보내지 않음). 로컬 모델이 없으면 안내만.
AI_LOCK = threading.Lock()
JOSA = re.compile(r"(은|는|이|가|을|를|에|에서|에게|한테|랑|하고|와|과|의|도|만|로|으로|까지|부터|이랑|께|요|야|지|니|나|냐)$")
STOP = {"어떻게", "됐어", "됐지", "됐나", "했지", "했나", "뭐였지", "언제였지", "얼마", "얼마나", "몇", "말한", "말했", "얘기", "이야기", "챙겨", "일과", "주에", "이번", "이번주", "다음", "다음주", "오늘", "내일", "어제", "챙겨야", "챙길", "일정", "할일", "정리", "정리해", "요약", "요약해",
        "알려", "그리고", "있는", "없는", "해야", "하는", "뭐", "뭐야", "언제", "어디", "누구", "무엇", "어떻게", "알려줘", "알려", "줘", "있어", "했어", "했지", "그거", "관련", "내용", "정리", "해줘"}


def _words(q: str) -> list[str]:
    out = []
    for w in re.findall(r"[0-9A-Za-z가-힣]+", q):
        w = JOSA.sub("", w) if len(w) >= 2 else w
        if len(w) >= 2 and w not in STOP and w not in out:
            out.append(w)
    return out[:8]


def ai_context(q: str, n: int = 4, size: int = 700) -> tuple[str, list[dict]]:
    ws = [w.lower() for w in _words(q)]
    scored = []
    if ws:
        docs = []
        for p, path, kind in all_docs():
            try:
                text = p.read_text(encoding="utf-8")
            except Exception:
                continue
            docs.append((p, path, kind, text, text.lower(), unicodedata.normalize("NFC", p.stem).lower()))
        # 흔한 낱말(프로젝트·진행 등)보다 드문 낱말(이름·고유명사)에 무게를 둔다
        import math
        N = max(1, len(docs))
        idf = {w: math.log((N + 1) / (1 + sum(1 for d in docs if w in d[4] or w in d[5]))) + 0.1 for w in ws}
        for p, path, kind, text, low, name in docs:
            score = sum(idf[w] * ((10 if w in low else 0) + min(low.count(w), 5) + (25 if w in name else 0)) for w in ws)
            if score:
                scored.append((score, p.stat().st_mtime, p, text, low, path, kind))
    scored.sort(key=lambda x: (-x[0], -x[1]))
    if scored:                                  # 약하게 걸린 노트는 빼기 (가장 잘 맞는 것의 1/4 미만)
        top = scored[0][0]
        scored = [x for x in scored if x[0] * 4 >= top]
    parts, src = [], []
    for _, mt, p, text, low, path, kind in scored[:n]:
        i = min([low.find(w) for w in ws if low.find(w) >= 0] or [0])
        body = re.sub(r"^---[\s\S]*?\n---\n", "", text)
        s = max(0, i - size // 3)
        rel = path[6:] if path.startswith("vault:") else rel_of(p)
        info = note_info(p) if not path.startswith("vault:") else {"when": _cts(frontmatter(p)[0], p), "title": unicodedata.normalize("NFC", p.stem)}
        parts.append(f"[{rel}] ({info['when'][:10]})\n{re.sub(r'[ \t]+', ' ', text[s:s + size]).strip()}")
        src.append({"path": path, "title": info["title"], "kind": kind})
    open_ = [t for t in load_tasks() if t["status"] == " "][:30]
    tl = "\n".join(f"- {t['text']}" + (f" (마감 {t['due']})" if t["due"] else "") + (f" · {t['who']}" if t["who"] else "") for t in open_)
    td = date.today().isoformat()
    lim = (date.today() + timedelta(days=14)).isoformat()
    evs = sorted((e for e in read_json(plugin_dir() / "calendar-events.json", {}).get("events", [])
                  if td <= str(e.get("start", ""))[:10] <= lim), key=lambda e: str(e.get("start", "")))[:30]
    cl = "\n".join(f"- {str(e['start'])[:10]}{'' if e.get('allDay') else ' ' + str(e['start'])[11:16]} {e.get('title', '')}" for e in evs)
    mh = mail_hits(q, 3) if ws else []
    m_all = {x["id"]: x for x in mails()["items"] + mails()["recent"]}
    ml = "\n".join(f'- {m_all[h["path"][5:]]["when"]} {m_all[h["path"][5:]]["name"]}: {m_all[h["path"][5:]]["subject"]} — {m_all[h["path"][5:]]["snippet"][:300]}'
                   for h in mh if h["path"][5:] in m_all)
    for h in mh:
        src.append({"path": h["path"], "title": h["title"], "kind": "mail"})
    return ("## 남은 할 일\n" + (tl or "(없음)") + "\n\n## 앞으로 2주 캘린더\n" + (cl or "(없음)") +
            "\n\n## 관련 메일\n" + (ml or "(없음)") + "\n\n## 관련 노트\n" + ("\n\n".join(parts) or "(찾은 노트 없음)")), src


def ai_ask(q: str, history: list) -> dict:
    sys.path.insert(0, str(HERE))
    import llm
    if not llm.local_up():
        raise RuntimeError("메인 맥의 로컬 AI 가 준비되지 않았어요 (Rappo 설치에서 로컬 모델을 켜 주세요).")
    q = re.sub(r"\s+", " ", str(q or "")).strip()[:500]
    if not q:
        raise ValueError("물어볼 내용을 적어 주세요")
    ctx, src = ai_context(q)
    hist = "".join(f"{'나' if h.get('role') == 'user' else 'AI'}: {str(h.get('text', ''))[:400]}\n"
                   for h in (history or [])[-6:] if isinstance(h, dict))
    td = date.today()
    prompt = (f"너는 '나'의 연락·할 일 비서야. 오늘은 {td:%Y-%m-%d} ({WEEK[td.weekday()]}요일).\n"
              "아래 자료(나의 통화·카톡·회의 노트 일부, 메일, 할 일, 캘린더)만 근거로 한국어로 짧고 정확하게 답해. "
              "자료에 없으면 모른다고 말하고 지어내지 마. 근거가 된 노트 이름을 끝에 '출처:' 로 적어.\n\n"
              f"{ctx}\n\n" + (f"## 앞선 대화\n{hist}\n" if hist else "") + f"## 질문\n{q}")
    with AI_LOCK:
        t0 = time.time()
        out = llm.local(prompt, max_tokens=700, temperature=0.2, timeout=300)
    out = re.sub(r"\*\*(.+?)\*\*", r"\1", out)          # 화면은 글자 그대로라 굵게 표시는 빼기
    return {"answer": out, "sources": src, "model": llm.MODEL.split("/")[-1], "secs": round(time.time() - t0, 1)}


# ---------- HTTP ----------
class H(BaseHTTPRequestHandler):
    server_version = "Rappo"
    sys_version = ""
    timeout = 20                          # 느리게 붙잡고 있는 연결(slowloris)은 20초에 끊기

    def log_message(self, fmt, *a):      # 요청 내용(검색어 등)은 남기지 않는다
        pass

    # --- 응답 ---
    def send(self, code: int, body: bytes, ctype: str, extra: dict | None = None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        if not (extra and "Cache-Control" in extra):
            self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
                                                    "connect-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Permissions-Policy", "camera=(), microphone=(), geolocation=(), payment=(), usb=()")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def json(self, obj, code=200, extra=None):
        self.send(code, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8", extra)

    def body(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            raise ValueError("bad length")
        if n < 0 or n > 1_000_000:          # 노트 본문(20만 자)까지 — 그보다 크면 거절
            raise ValueError("too large")
        if n and "application/json" not in (self.headers.get("Content-Type") or ""):
            raise ValueError("json only")
        d = json.loads(self.rfile.read(n) or b"{}") if n else {}
        if not isinstance(d, dict):
            raise ValueError("bad body")
        return d

    # --- 인증 ---
    def sid(self) -> str:
        a = self.headers.get("Authorization", "")
        if a.startswith("Bearer "):
            return a[7:].strip()
        c = SimpleCookie(self.headers.get("Cookie", ""))
        return c[COOKIE].value if COOKIE in c else ""

    def user(self) -> str:
        u = session_user(self.sid())
        if not u and APP_KEY and self.local() and hmac.compare_digest(self.headers.get("X-Rappo-App-Key", ""), APP_KEY):
            admins = sorted(k for k, v in users().items() if v.get("admin"))
            return admins[0] if admins else ""
        if not u and OFFLINE and OFFLINE_KEY and self.local() and hmac.compare_digest(self.sid(), OFFLINE_KEY):
            return OFFLINE_USER or "me"
        if not u and OFFLINE and not OFFLINE_KEY and OFFLINE_USER and self.local() and OFFLINE_USER in users():
            return OFFLINE_USER
        return u

    def authed(self) -> bool:
        return bool(self.user())

    def local(self) -> bool:
        ip = self.client_address[0].split("%")[0]
        return ip in ("127.0.0.1", "::1", "::ffff:127.0.0.1")

    def same_origin(self) -> bool:
        """쿠키로 들어온 쓰기 요청은 같은 화면에서 온 것만 (다른 사이트가 몰래 보내는 요청 막기)."""
        if self.headers.get("Authorization", "").startswith("Bearer "):
            return True
        return self.headers.get("X-Rappo") == "1"

    def gate(self) -> bool:
        ip = self.client_address[0]
        if not allowed_ip(ip):
            self.send(403, "같은 네트워크(또는 Tailscale)에서만 접속할 수 있어요.".encode(), "text/plain; charset=utf-8")
            return False
        if not allowed_host(self.headers.get("Host", "")):
            self.send(421, "이 주소로는 열 수 없어요. 메인 맥의 IP 주소(예: http://192.168.0.10:8790)로 열어 주세요.".encode(), "text/plain; charset=utf-8")
            return False
        return True

    def do_HEAD(self):
        self.send(405, b"", "text/plain")

    def do_PUT(self):
        self.send(405, b"", "text/plain")

    do_DELETE = do_PATCH = do_OPTIONS = do_PUT

    # --- 라우팅 ---
    def do_GET(self):
        if not self.gate():
            return
        u = urlparse(self.path)
        if u.path in ("/", "/index.html", "/login"):
            return self.index()
        if u.path.startswith("/static/"):
            return self.static(u.path[len("/static/"):], keep="v=" in u.query)
        if not u.path.startswith("/api/"):
            return self.send(404, b"not found", "text/plain")
        if OFFLINE and u.path in OFFLINE_BLOCK:
            return self.json({"ok": False, "offline": True, "error": OFFLINE_MSG}, 503)
        if u.path == "/api/where":         # 폰 앱이 집 와이파이 주소를 배워 두고, 같은 망이면 VPN 없이 바로 붙는다
            # 역할 바꾸기: 접속 맥이 '지금 메인'을 찾을 때도 쓴다 (서버는 메인 맥에서만 돈다)
            return self.json({"lan": lan_address(), "port": PORT, "role": "offline" if OFFLINE else "main",
                              "mac": os.environ.get("RAPPO_MAC_NAME", ""), "macId": os.environ.get("RAPPO_MAC_ID", "")})
        if u.path == "/api/me":
            uid = self.user()
            extra = None
            # 앱을 열 때마다: 유지하는 로그인이면 서버 만료와 쿠키를 다시 1년으로 (자동 로그인)
            if uid and not self.headers.get("Authorization", "").startswith("Bearer ") and renew_session(self.sid()):
                extra = {"Set-Cookie": f"{COOKIE}={self.sid()}; HttpOnly; SameSite=Strict; Path=/; Max-Age={SESSION_DAYS * 86400}"}
            out = {"ok": bool(uid), "user": uid, "setup": not users(), "local": self.local(), "admin": is_admin(uid) if uid else False, "offline": OFFLINE,
                   "wake": bool(OFFLINE and uid and wake_list())}
            mid = self.headers.get("X-Rappo-Mac-Id", "")
            if uid and mid:                # 접속 맥 앱: 붙어 있다고 적어 두고, 새 메인으로 골랐으면 알려 줌
                note_client(mid, unquote(self.headers.get("X-Rappo-Mac-Name", "")), self.client_address[0], uid)
                if offered_to(mid) and is_admin(uid):
                    out["offer"] = True
            return self.json(out, extra=extra)
        if not self.authed():
            return self.json({"error": "login"}, 401)
        q = parse_qs(u.query)
        try:
            if u.path == "/api/home":
                return self.json(home_for(self.user()))
            if u.path == "/api/prefs":
                return self.json({"prefs": get_prefs(self.user())})
            if u.path == "/api/mac":
                if not is_admin(self.user()):
                    return self.json({"error": "관리자만 볼 수 있어요"}, 403)
                return self.json(mac_status())
            if u.path == "/api/wake":      # 폰 앱이 기억해 둘 '맥 깨우기' NAS 주소 (관리자만)
                if not is_admin(self.user()):
                    return self.json({"error": "관리자만 볼 수 있어요"}, 403)
                return self.json({"nas": wake_list()})
            if u.path == "/api/stamp":
                return self.json({"v": data_stamp(wait=False) or data_stamp()})
            if u.path == "/api/tasks":
                return self.json({"items": memo("tasks", tasks_with_notes)})
            if u.path == "/api/mail":
                return self.json(mails())
            if u.path == "/api/search":
                return self.json({"items": search(q.get("q", [""])[0])})
            if u.path == "/api/mailbody":
                return self.json(mail_body(q.get("id", [""])[0]))
            if u.path == "/api/mailone":
                mid = q.get("id", [""])[0]
                m = mails()
                x = next((x for x in m["items"] + m["recent"] if x["id"] == mid), None)
                if not x:
                    raise KeyError(mid)
                return self.json(x)
            if u.path == "/api/favorites":
                return self.json({"items": favorites(self.user())})
            if u.path == "/api/people/names":
                return self.json({"items": people_names()})
            if u.path == "/api/spend":
                return self.json(spend_month(q.get("month", [""])[0]))
            if u.path == "/api/calendar":
                return self.json(calendar())
            if u.path == "/api/handover":     # 역할 바꾸기: 넘겨줄 준비가 됐는지 + 정리 설정 (관리자만)
                if not is_admin(self.user()):
                    return self.json({"error": "관리자만 할 수 있어요"}, 403)
                st = mac_status()
                return self.json({"ok": bool(st.get("ok")), "state": st.get("state", ""), "handover": st.get("handover") or {}})
            if u.path == "/api/paranames":
                its = para_items()
                return self.json({"areas": sorted(i["name"] for i in its if i["type"] == "area" and not i["path"].startswith("4. Archive/")),
                                  "projects": sorted(i["name"] for i in its if i["type"] == "project" and not i["path"].startswith("4. Archive/"))})
            if u.path == "/api/para":
                return self.json(memo("para", para))
            if u.path == "/api/contacts":
                return self.json(contacts())
            if u.path == "/api/contacts/all":
                return self.json(contacts_all(q.get("kind", [""])[0]))
            if u.path == "/api/person":
                return self.json(person(q.get("name", [""])[0]))
            if u.path == "/api/note":
                return self.json(read_note(q.get("path", [""])[0]))
        except KeyError:
            return self.json({"error": "없어요"}, 404)
        self.json({"error": "not found"}, 404)

    def do_POST(self):
        try:
            self.post()
        finally:
            if urlparse(self.path).path not in ("/api/login", "/api/logout", "/api/ai", "/api/mailsum", "/api/convsum", "/api/base"):
                memo_dirty()             # 이 서버로 쓴 것은 다음 화면에 바로

    def post(self):
        if not self.gate():
            return
        u = urlparse(self.path)
        ip = self.client_address[0]
        if u.path.startswith("/api/") and not self.same_origin():
            return self.json({"error": "forbidden"}, 403)        # 다른 사이트가 몰래 보내는 요청(로그인 위조 포함)
        if OFFLINE and u.path in OFFLINE_BLOCK:
            return self.json({"ok": False, "offline": True, "error": OFFLINE_MSG}, 503)
        try:
            if u.path == "/api/setup":
                # 첫 계정은 메인 맥 앞에서만 (다른 기기가 먼저 계정을 만들어 가로채지 못하게)
                if users():
                    return self.json({"error": "이미 계정이 있어요"}, 409)
                if not self.local():
                    return self.json({"error": "첫 계정은 메인 맥에서 http://127.0.0.1:%d 로 만들어 주세요" % PORT}, 403)
                d = self.body()
                set_password(str(d.get("id", "")).strip(), str(d.get("pw", "")), admin=True)
                return self.login_ok(str(d["id"]).strip())
            if u.path == "/api/login":
                d = self.body()
                uid, pw = str(d.get("id", "")).strip()[:64], str(d.get("pw", ""))[:256]
                if locked(ip) or locked("id:" + uid.lower()):     # 주소마다 · 아이디마다 (여러 기기로 나눠 시도해도 막히게)
                    return self.json({"error": "여러 번 틀려서 잠시 막았어요. 10분 뒤에 다시 해 주세요."}, 429)
                if not verify(uid, pw):
                    FAILS.setdefault(ip, []).append(time.time())
                    FAILS.setdefault("id:" + uid.lower(), []).append(time.time())
                    time.sleep(0.6)
                    return self.json({"error": "아이디 또는 비밀번호가 맞지 않아요"}, 401)
                FAILS.pop(ip, None)
                FAILS.pop("id:" + uid.lower(), None)
                return self.login_ok(uid, keep=d.get("keep") is not False)
            if u.path == "/api/logout":
                end_sessions(self.sid())
                return self.json({"ok": True}, extra={"Set-Cookie": f"{COOKIE}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"})
            if u.path == "/api/password":
                uid = self.user()
                if not uid:
                    return self.json({"error": "login"}, 401)
                if not self.same_origin():
                    return self.json({"error": "forbidden"}, 403)
                d = self.body()
                if not verify(uid, str(d.get("old", ""))):
                    return self.json({"error": "지금 비밀번호가 맞지 않아요"}, 400)
                set_password(uid, str(d.get("new", "")))
                end_sessions(user=uid)                    # 다른 기기의 로그인도 모두 끊기
                return self.login_ok(uid)
            if not self.authed():
                return self.json({"error": "login"}, 401)
            if not self.same_origin():
                return self.json({"error": "forbidden"}, 403)
            if u.path == "/api/mac":
                if not is_admin(self.user()):
                    return self.json({"error": "관리자만 할 수 있어요"}, 403)
                try:
                    return self.json(mac_command(self.body()))
                except RuntimeError as e:
                    return self.json({"error": str(e)}, 503)
            if u.path == "/api/wake":
                if not OFFLINE:
                    return self.json({"ok": True, "msg": "메인 맥은 이미 켜져 있어요"})
                return self.json(wake_mac())
            if u.path == "/api/tasks":
                return self.json(add_task(self.body()), 201)
            if u.path == "/api/base":
                d = self.body()
                try:
                    return self.json(base_view(str(d.get("path", "")), str(d.get("src", ""))[:20000]))
                except PermissionError:
                    return self.json({"error": "이 위치는 읽을 수 없어요"}, 403)
            if u.path == "/api/note/delete":
                try:
                    return self.json(delete_note(self.user(), self.body()))
                except PermissionError:
                    return self.json({"error": "이 노트는 지울 수 없어요"}, 403)
            if u.path == "/api/person/memo":
                return self.json(person_memo(self.body()))
            if u.path == "/api/prefs":
                return self.json(set_prefs(self.user(), self.body()))
            if u.path == "/api/favorites":
                try:
                    return self.json(set_favorite(self.user(), self.body()))
                except PermissionError:
                    return self.json({"error": "이 노트는 즐겨찾기할 수 없어요"}, 403)
            if u.path == "/api/convsum":
                try:
                    return self.json(conv_summary(str(self.body().get("path", ""))))
                except RuntimeError as e:
                    return self.json({"error": str(e)}, 503)
            if u.path == "/api/spend/edit":
                return self.json(spend_edit(self.body()))
            if u.path == "/api/person/new":
                return self.json(new_person(self.body()), 201)
            m = re.fullmatch(r"/api/tasks/([\w-]+)/props", u.path)
            if m:
                return self.json(task_props(m.group(1), self.body()))
            m = re.fullmatch(r"/api/tasks/([\w-]+)/note", u.path)
            if m:
                return self.json(task_note(m.group(1)))
            if u.path in ("/api/note/new", "/api/note/save", "/api/note/props", "/api/note/rename", "/api/calendar/edit"):
                d = self.body()
                try:
                    fn = {"/api/note/new": new_item, "/api/note/save": save_note, "/api/note/props": set_props, "/api/note/rename": rename_item, "/api/calendar/edit": cal_edit}[u.path]
                    return self.json(fn(d))
                except PermissionError:
                    return self.json({"error": "이 위치에는 쓸 수 없어요"}, 403)
                except FileExistsError as e:
                    return self.json({"error": str(e)}, 409)
            if u.path == "/api/mailsum":
                try:
                    return self.json(mail_summary(str(self.body().get("id", ""))))
                except RuntimeError as e:
                    return self.json({"error": str(e)}, 503)
                except KeyError:
                    raise
                except Exception as e:
                    return self.json({"error": f"요약하지 못했어요: {str(e)[:120]}"}, 503)
            if u.path == "/api/ai":
                d = self.body()
                try:
                    return self.json(ai_ask(d.get("q", ""), d.get("history") or []))
                except ValueError as e:
                    return self.json({"error": str(e)}, 400)
                except Exception as e:      # 모델 서버 응답 없음 등
                    return self.json({"error": f"AI 가 답하지 못했어요: {str(e)[:160]}"}, 503)
            m = re.fullmatch(r"/api/tasks/([\w-]+)", u.path)
            if m:
                return self.json(update_task(m.group(1), self.body()))
        except KeyError:
            return self.json({"error": "그 할 일을 찾지 못했어요 (다른 곳에서 바뀌었을 수 있어요)"}, 404)
        except (ValueError, json.JSONDecodeError) as e:
            return self.json({"error": str(e)}, 400)
        self.json({"error": "not found"}, 404)

    def login_ok(self, uid: str, keep: bool = True):
        sid = new_session(uid, keep)
        # 유지: 1년짜리 쿠키 / 유지 안 함: 브라우저를 닫으면 사라지는 쿠키 (서버에서도 12시간)
        ck = f"{COOKIE}={sid}; HttpOnly; SameSite=Strict; Path=/" + (f"; Max-Age={SESSION_DAYS * 86400}" if keep else "")
        return self.json({"ok": True, "user": uid}, extra={"Set-Cookie": ck})

    def index(self):
        """첫 화면: app.js·style.css 등에 내용 표시(?v=)를 붙여, 폰이 저장해 둔 것을 쓰다가 바뀐 파일만 다시 받게."""
        html = (WEB / "index.html").read_text(encoding="utf-8")
        html = re.sub(r'(/static/([\w.-]+\.(?:js|css|png|webmanifest)))"', lambda m: f'{m.group(1)}?v={asset_ver(m.group(2))}"', html)
        self.send(200, html.encode("utf-8"), "text/html; charset=utf-8")

    def static(self, name: str, keep: bool = False):
        p = (WEB / name).resolve()
        if WEB.resolve() not in p.parents or not p.is_file() or p.name.startswith(".") or p.suffix not in (".html", ".js", ".css", ".svg", ".png", ".json", ".webmanifest"):
            return self.send(404, b"not found", "text/plain")
        ct = {".html": "text/html; charset=utf-8", ".js": "application/javascript; charset=utf-8", ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml",
              ".png": "image/png", ".json": "application/json", ".webmanifest": "application/manifest+json"}[p.suffix]
        self.send(200, p.read_bytes(), ct, {"Cache-Control": "private, max-age=31536000, immutable"} if keep and p.suffix != ".html" else None)


_AV: dict = {}


def asset_ver(name: str) -> str:
    p = WEB / name
    try:
        mt = p.stat().st_mtime_ns
    except OSError:
        return "0"
    if _AV.get(name, (None,))[0] != mt:
        _AV[name] = (mt, hashlib.sha1(p.read_bytes()).hexdigest()[:10])
    return _AV[name][1]


def addresses() -> list[str]:
    out = set()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            out.add(info[4][0])
    except Exception:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("10.255.255.255", 1))     # 패킷은 나가지 않음 — 기본 경로의 내 주소만 알아낸다
        out.add(s.getsockname()[0])
        s.close()
    except Exception:
        pass
    return sorted(a for a in out if not a.startswith("127."))


def cli(args: list[str]):
    """계정 관리:  python3 server.py adduser 아이디 | passwd 아이디 | deluser 아이디 | logout 아이디 | users [--json]
    --stdin: 비밀번호를 표준 입력 한 줄로 받기 (메뉴바 앱이 씀 — 명령줄 인자에는 비밀번호를 절대 넣지 않음)."""
    import getpass
    flags = {a for a in args if a.startswith("--")}
    args = [a for a in args if not a.startswith("--")]
    cmd, uid = (args[0] if args else ""), (args[1] if len(args) > 1 else "")
    if cmd == "users":
        now = time.time()
        live: dict[str, int] = {}
        for v in _rw("server-sessions.json").values():
            if v.get("exp", 0) > now:
                live[v.get("user", "")] = live.get(v.get("user", ""), 0) + 1
        rows = [{"id": k, "admin": bool(v.get("admin")), "created": v.get("created", "")[:10], "sessions": live.get(k, 0)} for k, v in users().items()]
        if "--json" in flags:
            print(json.dumps({"users": rows}, ensure_ascii=False))
        else:
            for r in rows:
                print(f"{r['id']}{'  (관리자)' if r['admin'] else ''}  만든 날 {r['created']}  로그인 {r['sessions']}곳")
        return
    if cmd not in ("adduser", "passwd", "deluser", "logout"):
        sys.exit("adduser · passwd · deluser · logout · users 중 하나를 적어 주세요")
    if not ID_RE.fullmatch(uid):
        sys.exit("아이디는 영문·숫자·._- 로 2~32자예요")
    exists = uid in users()
    if cmd in ("passwd", "deluser", "logout") and not exists:
        sys.exit(f"그런 아이디가 없어요: {uid}")
    if cmd == "adduser" and exists:
        sys.exit(f"이미 있는 아이디예요: {uid}")
    if cmd == "deluser":
        with ACC_LOCK:
            d = _rw("server-users.json")
            d.get("users", {}).pop(uid, None)
            _rw("server-users.json", d)
        end_sessions(user=uid)
        print(f"지웠어요: {uid}")
        return
    if cmd == "logout":
        end_sessions(user=uid)
        print(f"모든 기기에서 로그아웃했어요: {uid}")
        return
    if "--stdin" in flags:
        pw = sys.stdin.readline().rstrip("\r\n")
    else:
        pw = getpass.getpass("비밀번호: ")
        if pw != getpass.getpass("한 번 더: "):
            sys.exit("두 비밀번호가 달라요")
    try:
        set_password(uid, pw, admin=(not users()) if cmd == "adduser" else None)
    except ValueError as e:
        sys.exit(str(e))
    if cmd == "passwd":
        end_sessions(user=uid)
    print(f"저장했어요: {uid}")


def main():
    if len(sys.argv) > 1:
        return cli(sys.argv[1:])
    if not VAULT or not VAULT.exists():
        sys.exit("RAPPO_VAULT 가 없어요 — config.sh 를 먼저 설정해 주세요.")
    srv = ThreadingHTTPServer((BIND, PORT), H)
    import signal
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))   # 꺼질 때 AI 가 띄운 로컬 모델도 함께 내리게 (atexit)
    print("🟢 Rappo 서버가 켜졌어요")
    print(f"   이 맥:      http://127.0.0.1:{PORT}")
    for a in addresses():
        print(f"   다른 기기:  http://{a}:{PORT}")
    if not users():
        print(f"   처음이면 이 맥에서 http://127.0.0.1:{PORT} 를 열어 아이디·비밀번호를 만드세요.")
    else:
        print(f"   계정 {len(users())}개 · 추가는  python3 server.py adduser 아이디")
    threading.Thread(target=warm_loop, daemon=True).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


def warm_loop():
    """앱을 처음 열 때도 빠르게: 켜질 때, 그리고 볼트가 바뀌면(정리가 끝나면) 홈·PARA 를 뒤에서 미리 읽어 둔다."""
    last = None
    while True:
        try:
            v = data_stamp()
            if v != last:
                # 미리 읽어 기억해 둔다 (다음 요청은 바로) — 바뀐 게 있으면 뒤에서 새로 읽기가 시작된다
                memo("home", home)
                memo("para", para)
                memo("tasks", tasks_with_notes)
                last = v
        except Exception:
            pass
        time.sleep(WARM_SEC)


if __name__ == "__main__":
    main()
