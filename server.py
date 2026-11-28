"""Rappo 서버 모드: 메인 맥이 볼트를 들고 있고, 다른 맥·아이패드는 브라우저로 접속해서 쓴다 (노션처럼).

  메인 맥   ./server.sh            → http://<메인 맥 주소>:8790 , 접속 코드가 화면에 나온다
  다른 기기  브라우저로 그 주소 → 접속 코드 입력 → 라포 홈 · 할 일 · 확인할 메일 · 검색

볼트 파일은 메인 맥에만 있으면 된다. 다른 기기는 화면만 받아 보고, 할 일을 고치면 메인 맥의 '할 일.md' 가 바뀐다
(옵시디언 플러그인과 같은 한 줄 형식이라 메인 맥 옵시디언에서도 그대로 보인다).

보안
- 접속 코드(무작위 토큰)가 있어야 한다. 처음 켤 때 state/server-token 에 만들고 (권한 600), 바꾸려면 그 파일을 지운다.
- 같은 집·사무실 네트워크와 Tailscale(100.64.0.0/10) 주소에서 온 요청만 받는다. 공인 IP 에서 온 요청은 거절.
  (공유기 포트포워딩을 하지 않는 한 밖에서는 닿지도 않는다.)
- 접속 코드를 여러 번 틀리면 그 주소는 잠시 막는다. 로그인 쿠키는 HttpOnly · SameSite=Strict.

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
from datetime import date, datetime
from http import HTTPStatus
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
VAULT = Path(os.path.expanduser(os.environ.get("RAPPO_VAULT", ""))).resolve() if os.environ.get("RAPPO_VAULT") else None
BASE = os.environ.get("RAPPO_BASE", "").strip() or "2. Areas/통화기록"
PORT = int(os.environ.get("RAPPO_SERVER_PORT", "8790"))
BIND = os.environ.get("RAPPO_SERVER_BIND", "0.0.0.0")
STATE = Path(os.environ.get("RAPPO_STATE", str(HERE / "state")))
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


def token() -> str:
    p = STATE / "server-token"
    if p.exists():
        t = p.read_text().strip()
        if t:
            return t
    STATE.mkdir(parents=True, exist_ok=True)
    # 읽기 쉽게: 4자리씩 끊은 12자 (혼동되는 글자 빼고)
    alpha = "abcdefghjkmnpqrstuvwxyz23456789"
    t = "-".join("".join(secrets.choice(alpha) for _ in range(4)) for _ in range(3))
    p.write_text(t + "\n")
    os.chmod(p, 0o600)
    return t


TOKEN = ""
SESSION_KEY = secrets.token_bytes(32)       # 서버를 다시 켜면 로그인도 다시


def session_value() -> str:
    return hmac.new(SESSION_KEY, TOKEN.encode(), hashlib.sha256).hexdigest()


def allowed_ip(ip: str) -> bool:
    try:
        a = ipaddress.ip_address(ip.split("%")[0])
    except ValueError:
        return False
    if getattr(a, "ipv4_mapped", None):
        a = a.ipv4_mapped
    return any(a in n for n in PRIVATE_NETS)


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
    return VAULT / BASE


def tasks_path() -> Path:
    return root() / "할 일.md"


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
    t.update(status=" ", prio=t.get("prio") or "보통", id=secrets.token_hex(3))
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
        return parse_task(ls[i], i)


# ---------- 메일 · 캘린더 (Rappo 가 플러그인 폴더에 써 둔 JSON) ----------
def plugin_dir() -> Path:
    return VAULT / ".obsidian/plugins/rappo"


def read_json(p: Path, default):
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:
        return default


def mails() -> dict:
    d = read_json(plugin_dir() / "mail-inbox.json", {})
    done = set(read_json(plugin_dir() / "data.json", {}).get("mailDone") or [])
    keep = ("id", "when", "from", "name", "subject", "why", "snippet", "task", "due")
    items = [{k: m.get(k, "") for k in keep} for m in d.get("items", []) if m.get("id") not in done]
    return {"items": items, "updated": d.get("updated", "")}


def cal_today(td: str) -> list[dict]:
    d = read_json(plugin_dir() / "calendar-events.json", {})
    out = []
    for e in d.get("events", []):
        if str(e.get("start", ""))[:10] == td and not str(e.get("title", "")).startswith("✅ "):
            out.append({"time": "" if e.get("allDay") else str(e["start"])[11:16], "text": f"📆 {e.get('title', '')}"})
    return out


# ---------- 최근 기록 · 검색 (저장 폴더 안 노트) ----------
SKIP = {"할 일.md", "라포 홈.md"}


def notes():
    r = root()
    for p in r.rglob("*.md"):
        if p.name in SKIP or any(part.startswith(".") for part in p.relative_to(r).parts):
            continue
        yield p


def kind_of(rel: str) -> str:
    top = rel.split("/")[0]
    return {"통화": "📞", "카톡": "💬", "회의": "🗣", "연락처": "👤", "소비": "💳"}.get(top, "📄")


def recent(n: int = 8) -> list[dict]:
    items = sorted(((p.stat().st_mtime, p) for p in notes() if not p.relative_to(root()).parts[0] in ("연락처", "소비")),
                   reverse=True)[:n]
    out = []
    for mt, p in items:
        rel = p.relative_to(root()).as_posix()
        out.append({"path": rel, "title": p.stem, "kind": kind_of(rel), "when": datetime.fromtimestamp(mt).strftime("%Y-%m-%d %H:%M")})
    return out


def search(q: str, n: int = 30) -> list[dict]:
    q = q.strip()
    if len(q) < 2:
        return []
    ql = q.lower()
    hits = []
    for p in notes():
        try:
            text = p.read_text(encoding="utf-8")
        except Exception:
            continue
        i = text.lower().find(ql)
        if i < 0 and ql not in p.stem.lower():
            continue
        s = max(0, i - 40)
        snip = re.sub(r"\s+", " ", text[s:i + len(q) + 60]) if i >= 0 else ""
        rel = p.relative_to(root()).as_posix()
        hits.append((p.stat().st_mtime, {"path": rel, "title": p.stem, "kind": kind_of(rel), "snippet": snip}))
    hits.sort(key=lambda x: -x[0])
    return [h for _, h in hits[:n]]


def read_note(rel: str) -> dict:
    p = (root() / rel).resolve()
    if root().resolve() not in p.parents or p.suffix != ".md" or not p.exists():
        raise KeyError(rel)
    return {"path": rel, "title": p.stem, "text": p.read_text(encoding="utf-8")[:60000]}


def home() -> dict:
    td = date.today().isoformat()
    ts = load_tasks()
    open_ = [t for t in ts if t["status"] == " "]
    late = [t for t in open_ if t["due"] and t["due"] < td]
    soon = [t for t in open_ if t["due"] and td <= t["due"] and (date.fromisoformat(t["due"]) - date.today()).days <= 3]
    today_items = cal_today(td) + [{"time": t["time"], "text": f"✅ {t['text']}"} for t in open_ if t["due"] == td]
    today_items.sort(key=lambda x: x["time"] or "99")
    m = mails()
    now = datetime.now()
    return {"today": td, "label": f"{now.month}월 {now.day}일 {WEEK[now.weekday()]}요일", "host": socket.gethostname().split(".")[0],
            "tasks": {"open": len(open_), "late": len(late), "soon": len(soon)},
            "todayItems": today_items, "mails": m["items"][:5], "mailCount": len(m["items"]), "recent": recent()}


# ---------- HTTP ----------
class H(BaseHTTPRequestHandler):
    server_version = "Rappo"
    sys_version = ""

    def log_message(self, fmt, *a):      # 요청 내용(검색어 등)은 남기지 않는다
        pass

    # --- 응답 ---
    def send(self, code: int, body: bytes, ctype: str, extra: dict | None = None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def json(self, obj, code=200, extra=None):
        self.send(code, json.dumps(obj, ensure_ascii=False).encode(), "application/json; charset=utf-8", extra)

    def body(self) -> dict:
        n = int(self.headers.get("Content-Length") or 0)
        if n > 64_000:
            raise ValueError("too large")
        return json.loads(self.rfile.read(n) or b"{}") if n else {}

    # --- 인증 ---
    def authed(self) -> bool:
        a = self.headers.get("Authorization", "")
        if a.startswith("Bearer ") and hmac.compare_digest(a[7:].strip(), TOKEN):
            return True
        c = SimpleCookie(self.headers.get("Cookie", ""))
        return COOKIE in c and hmac.compare_digest(c[COOKIE].value, session_value())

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
        return True

    # --- 라우팅 ---
    def do_GET(self):
        if not self.gate():
            return
        u = urlparse(self.path)
        if u.path in ("/", "/index.html", "/login"):
            return self.static("index.html")
        if u.path.startswith("/static/"):
            return self.static(u.path[len("/static/"):])
        if not u.path.startswith("/api/"):
            return self.send(404, b"not found", "text/plain")
        if u.path == "/api/me":
            return self.json({"ok": self.authed()})
        if not self.authed():
            return self.json({"error": "login"}, 401)
        q = parse_qs(u.query)
        try:
            if u.path == "/api/home":
                return self.json(home())
            if u.path == "/api/tasks":
                return self.json({"items": load_tasks()})
            if u.path == "/api/mail":
                return self.json(mails())
            if u.path == "/api/search":
                return self.json({"items": search(q.get("q", [""])[0])})
            if u.path == "/api/note":
                return self.json(read_note(q.get("path", [""])[0]))
        except KeyError:
            return self.json({"error": "없어요"}, 404)
        self.json({"error": "not found"}, 404)

    def do_POST(self):
        if not self.gate():
            return
        u = urlparse(self.path)
        ip = self.client_address[0]
        try:
            if u.path == "/api/login":
                if locked(ip):
                    return self.json({"error": "여러 번 틀려서 잠시 막았어요. 10분 뒤에 다시 해 주세요."}, 429)
                code = str(self.body().get("code", "")).strip().lower()
                if not hmac.compare_digest(code, TOKEN):
                    FAILS.setdefault(ip, []).append(time.time())
                    time.sleep(0.6)
                    return self.json({"error": "접속 코드가 맞지 않아요"}, 401)
                FAILS.pop(ip, None)
                ck = f"{COOKIE}={session_value()}; HttpOnly; SameSite=Strict; Path=/; Max-Age=2592000"
                return self.json({"ok": True}, extra={"Set-Cookie": ck})
            if u.path == "/api/logout":
                return self.json({"ok": True}, extra={"Set-Cookie": f"{COOKIE}=; Path=/; Max-Age=0"})
            if not self.authed():
                return self.json({"error": "login"}, 401)
            if not self.same_origin():
                return self.json({"error": "forbidden"}, 403)
            if u.path == "/api/tasks":
                return self.json(add_task(self.body()), 201)
            m = re.fullmatch(r"/api/tasks/([\w-]+)", u.path)
            if m:
                return self.json(update_task(m.group(1), self.body()))
        except KeyError:
            return self.json({"error": "그 할 일을 찾지 못했어요 (다른 곳에서 바뀌었을 수 있어요)"}, 404)
        except (ValueError, json.JSONDecodeError) as e:
            return self.json({"error": str(e)}, 400)
        self.json({"error": "not found"}, 404)

    def static(self, name: str):
        p = (WEB / name).resolve()
        if WEB.resolve() not in p.parents or not p.is_file():
            return self.send(404, b"not found", "text/plain")
        ct = {".html": "text/html", ".js": "application/javascript", ".css": "text/css", ".svg": "image/svg+xml"}.get(p.suffix, "application/octet-stream")
        self.send(200, p.read_bytes(), ct + "; charset=utf-8")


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


def main():
    global TOKEN
    if not VAULT or not VAULT.exists():
        sys.exit("RAPPO_VAULT 가 없어요 — config.sh 를 먼저 설정해 주세요.")
    TOKEN = token()
    srv = ThreadingHTTPServer((BIND, PORT), H)
    print("🟢 Rappo 서버가 켜졌어요")
    print(f"   이 맥:      http://127.0.0.1:{PORT}")
    for a in addresses():
        print(f"   다른 기기:  http://{a}:{PORT}")
    print(f"   접속 코드:  {TOKEN}   (바꾸려면 state/server-token 을 지우고 다시 켜기)")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
