"""Rappo 메일 할 일: 맥 '메일(Apple Mail)' 앱에 받아진 최근 메일에서 내가 하기로 한 일을 찾는다.

- 메일 앱 데이터베이스(~/Library/Mail/V*/MailData/Envelope Index)를 복사해서 읽기만 한다 (메일 앱은 건드리지 않음).
  전체 디스크 접근 권한이 필요하다 (카톡을 읽을 때와 같은 권한).
- 카톡과 같은 기준: 이미 본 메일은 다시 뽑지 않고, 새로 온 메일 중 '내가 쓴 메일'이 있는 대화만 AI 에 물어본다.
  (내가 답장해서 수락·약속한 것만 할 일이 된다 — 받기만 한 요청·광고·뉴스레터는 건너뜀)
- 자동 발송 메일 중 GitHub 의 문제 메일(되풀이되는 실행 실패 · 보안 경고 · 예약 실행 중지)은 예외로 챙긴다.
- 할 일이 나온 대화만 <저장 폴더>/메일/메일 YYYY-MM.md 에 짧게 남기고, 할 일의 🔗 가 그 노트를 가리킨다.
  노트에는 메일 앱에서 바로 여는 링크(message://)가 함께 있다.
"""
from __future__ import annotations

import email
import json
import email.policy
import hashlib
import html
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from datetime import datetime, timedelta
from email.utils import getaddresses, parseaddr
from pathlib import Path
from urllib.parse import quote, unquote as _unquote


def unquote(u: str) -> str:
    """메일 앱은 한글 편지함 이름을 자모로 나눠(NFD) 적어서 '보낸'·'스팸' 같은 말이 안 걸린다 → 합쳐서(NFC) 읽기"""
    return unicodedata.normalize("NFC", _unquote(u))

import unicodedata

import tasks
from vaultfs import ensure_dir

MAIL_ROOT = Path(os.environ.get("RAPPO_MAIL_DIR") or Path.home() / "Library/Mail")
MAIL_DAYS = 7          # 최근 며칠 메일까지 볼지 (카톡과 같게)
MAX_THREADS = 8        # 한 번 실행할 때 AI 에 물어볼 대화 수 (나머지는 다음 실행에)
CTX_MAILS = 3          # 새 메일 앞에 흐름 이해용으로 붙이는 이미 본 메일 수
BODY_MAX = 1500        # 메일 하나에서 볼 본문 길이
SENT_RE = re.compile(r"sent|보낸", re.I)
SKIP_BOX_RE = re.compile(r"junk|spam|trash|deleted|스팸|휴지통|정크|draft|임시", re.I)
# 메일은 말투가 딱딱해서 카톡 키워드에 몇 개를 더한다
MAIL_KW = re.compile(tasks.TASK_KW.pattern + r"|회신|검토|전달|공유|송부|첨부|보내\s*드리|발송|일정|미팅|회의")
QUOTE_START = re.compile(
    r"^\s*(?:>|-{2,}\s*(?:Original Message|원본 메시지|Forwarded message|전달된 메시지)|"
    r"On .{4,120} wrote:|.{0,80}(?:님이 작성|작성했습니다|wrote):?\s*$|"
    r"(?:From|보낸\s*사람|보낸사람)\s*:|Sent from my|iPhone에서 보냄)", re.I)


def envelope_index() -> Path | None:
    """가장 새 버전 메일 데이터베이스 (V10, V11 …)"""
    try:
        vs = sorted((p for p in MAIL_ROOT.glob("V*") if p.is_dir() and p.name[1:].isdigit()),
                    key=lambda p: int(p.name[1:]), reverse=True)
    except PermissionError:
        return None
    for v in vs:
        db = v / "MailData" / "Envelope Index"
        if db.exists():
            return db
    return None


def _copy_db(db: Path) -> Path:
    tmp = Path(tempfile.mkdtemp(prefix="rappo_mail_"))
    for suf in ("", "-wal", "-shm"):
        s = db.with_name(db.name + suf)
        if s.exists():
            shutil.copy2(s, tmp / (db.name + suf))
    return tmp / db.name


def _cols(con, table: str) -> set[str]:
    return {r[1] for r in con.execute(f"PRAGMA table_info({table})")}


def _ts(v) -> datetime | None:
    try:
        v = float(v)
    except (TypeError, ValueError):
        return None
    if v > 10_000_000_000:          # 혹시 밀리초면
        v /= 1000
    if v < 978307200:               # Apple 기준 시각(2001-01-01)이면
        v += 978307200
    return datetime.fromtimestamp(v)


def list_recent(db: Path, since: datetime) -> list[dict]:
    """최근 메일 목록 (메일 앱 버전에 따라 열 이름이 조금씩 달라서 있는 것만 쓴다)"""
    copy = _copy_db(db)
    try:
        con = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
        mc = _cols(con, "messages")
        has = lambda c: c in mc
        date_col = "date_received" if has("date_received") else "date_sent"
        sel = ["m.ROWID", f"m.{date_col}", "a.address", "a.comment", "s.subject", "mb.url",
               "m.conversation_id" if has("conversation_id") else "NULL",
               "m.deleted" if has("deleted") else "0",
               "m.date_sent" if has("date_sent") else f"m.{date_col}"]
        summ = "summaries" in {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")} and has("summary")
        sel.append("su.summary" if summ else "NULL")
        sel.append("m.read" if has("read") else "1")
        q = (f"SELECT {', '.join(sel)} FROM messages m "
             "LEFT JOIN addresses a ON a.ROWID = m.sender "
             "LEFT JOIN subjects s ON s.ROWID = m.subject "
             "LEFT JOIN mailboxes mb ON mb.ROWID = m.mailbox "
             + ("LEFT JOIN summaries su ON su.ROWID = m.summary " if summ else "")
             + f"WHERE m.{date_col} >= ?")
        # 날짜는 1970 기준 초 (예전 버전은 2001 기준) — 가장 최근 값으로 어느 쪽인지 본다
        top = con.execute(f"SELECT MAX({date_col}) FROM messages").fetchone()[0] or 0
        cut = since.timestamp() - (978307200 if float(top) < 1_300_000_000 else 0)
        rows = con.execute(q, (cut,)).fetchall()
        # Gmail: 메일은 '전체보관함'에 한 번만 있고 보낸편지함·스팸 등은 라벨(labels 표)로 붙는다
        lab: dict = {}
        if "labels" in {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}:
            lc = _cols(con, "labels")
            if {"message_id", "mailbox_id"} <= lc:
                # labels.message_id 가 메일의 어느 번호를 가리키는지 메일 앱 버전마다 달라서, 가장 많이 맞는 것을 쓴다
                # 보통은 메일 ROWID. 그쪽으로 절반도 안 이어질 때만 다른 칸을 본다 (번호가 우연히 겹칠 수 있어서)
                cnt = lambda c: con.execute(f"SELECT COUNT(*) FROM labels l JOIN messages m ON m.{c} = l.message_id").fetchone()[0]
                total = con.execute("SELECT COUNT(*) FROM labels").fetchone()[0]
                link = "ROWID"
                if cnt("ROWID") * 2 < total:
                    link = max((c for c in ("message_id", "global_message_id") if has(c)), key=cnt, default="ROWID")
                for rid_, url_ in con.execute(
                        f"SELECT m.ROWID, mb.url FROM labels l JOIN messages m ON m.{link} = l.message_id "
                        f"JOIN mailboxes mb ON mb.ROWID = l.mailbox_id WHERE m.{date_col} >= ?", (cut,)):
                    lab.setdefault(rid_, []).append(unquote(url_ or ""))
        last = lambda b: b.rsplit("/", 1)[-1] if "/" in b else b
        out = []
        for rid, dr, addr, name, subj, url, conv, deleted, ds, summary, read in rows:
            when = _ts(ds) or _ts(dr)
            box = unquote(url or "")
            boxes = [box] + lab.get(rid, [])
            if deleted or not when or when < since or any(SKIP_BOX_RE.search(last(b)) for b in boxes):
                continue
            out.append({"id": rid, "when": when, "from": (addr or "").lower(), "name": name or "",
                        "subject": subj or "", "box": box, "conv": conv or f"r{rid}", "summary": summary or "", "read": bool(read),
                        "sent": any(SENT_RE.search(last(b)) for b in boxes)})
        con.close()
        return out
    finally:
        shutil.rmtree(copy.parent, ignore_errors=True)


def _emlx_index(db: Path, ids: set[int]) -> dict[int, Path]:
    """메일 본문 파일(ROWID.emlx) 위치 찾기 — 파일 이름만 훑는다"""
    found: dict[int, Path] = {}
    want = set(ids)
    for dirpath, dirnames, files in os.walk(db.parent.parent):
        dirnames[:] = [d for d in dirnames if d != "MailData" and not d.startswith(".")]
        if not dirpath.endswith("Messages"):
            continue
        for f in files:
            if not f.endswith(".emlx"):
                continue
            head = f.split(".", 1)[0]
            if head.isdigit() and int(head) in want:
                n = int(head)
                if n not in found or not f.endswith(".partial.emlx"):
                    found[n] = Path(dirpath) / f
        if len(found) >= len(want) and all(not p.name.endswith(".partial.emlx") for p in found.values()):
            break
    return found


def _strip_html(s: str) -> str:
    s = re.sub(r"(?is)<(script|style|head)\b.*?</\1>", " ", s)
    s = re.sub(r"(?i)<br\s*/?>|</p>|</div>|</tr>|</li>", "\n", s)
    s = re.sub(r"<[^>]+>", " ", s)
    return html.unescape(s)


def read_emlx(p: Path) -> dict:
    """emlx = 첫 줄(바이트 수) + 메일 원문 + 끝의 plist"""
    raw = p.read_bytes()
    nl = raw.find(b"\n")
    try:
        n = int(raw[:nl].strip())
        raw = raw[nl + 1: nl + 1 + n]
    except ValueError:
        pass
    msg = email.message_from_bytes(raw, policy=email.policy.default)
    body = ""
    try:
        part = msg.get_body(preferencelist=("plain", "html"))
        if part is not None:
            body = part.get_content()
            if part.get_content_type() == "text/html" or re.search(r"<(?:p|div|span|br|table|td)\b", body[:3000], re.I):
                body = _strip_html(body)   # 일반 글로 온 메일에도 HTML 태그가 들어 있는 경우가 있다
    except Exception:
        pass
    to = [(n.strip().strip('"') or a.split("@")[0]) for n, a in getaddresses(msg.get_all("to", [])) if a]
    return {"body": body, "mid": (msg.get("message-id") or "").strip(), "to": to,
            "bulk": bool(msg.get("list-unsubscribe") or msg.get("list-id")
                         or re.search(r"bulk|list", msg.get("precedence", ""), re.I))}


def clean_body(s: str) -> str:
    """인용된 앞 메일·서명 아래는 자른다"""
    out = []
    for line in (s or "").replace("\r", "").split("\n"):
        if QUOTE_START.match(line):
            break
        if line.strip() in ("--", "-- "):
            break
        out.append(line.rstrip())
    t = re.sub(r"\n{3,}", "\n\n", "\n".join(out)).strip()
    return t[:BODY_MAX]


def _key(m: dict) -> str:
    """메일 하나의 열쇠 (보낸 시각·보낸 사람·제목) — 메일 앱이 번호를 다시 매겨도 같은 메일로 알아본다"""
    return hashlib.sha1(f"{m['when']:%Y-%m-%d %H:%M:%S}|{m['from']}|{m['subject']}".encode()).hexdigest()[:12]


MAIL_WHAT = ("메일 주고받은 내용이야. 상대가 부탁한 것을 내가 답장으로 이미 보냈거나 처리했으면(예: '요청하신 서류 전달드립니다', "
             "'첨부드립니다', '보내드렸습니다') 끝난 일이니 넣지 마. 내가 앞으로 하겠다고 한 것은 빠짐없이 넣어 "
             "(예: '나: 서류는 12월 5일 발급되면 추후 제출하겠습니다' → 할일 task='서류 제출하기', due=12월 5일). "
             "상대가 확정해 준 내 일정(입사일·면접·미팅)도 약속으로 넣어")
# 내 답장에서 이미 해 버린 일 (지금 보내며 쓰는 말) — '보내드리겠습니다'처럼 앞으로 할 일은 남긴다
DONE_RE = re.compile(r"(?:전달|첨부|송부|공유|회신|제출|보내|발송)\s*(?:해\s*)?드립니다|드렸습니다|보냈습니다|했습니다|완료(?:했|되었|됐)")
LATER_RE = re.compile(r"겠|ㄹ게|할게|드릴게|예정|까지|다음|추후|나중|확인\s*후")


FUTURE_RE = re.compile(r"겠습니다|겠어요|드릴게요|할게요|드릴께요|예정입니다")
EXPLICIT_DATE = re.compile(r"(\d{1,2})\s*월\s*(\d{1,2})\s*일|(\d{1,2})/(\d{1,2})")


def _my_dated_promises(text: str, base: datetime, have: list[dict]) -> list[dict]:
    """내 메일 줄 중 날짜를 적고 '~하겠습니다'로 약속한 것 (작은 모델이 놓쳐서 한 줄씩 따로 묻는다)"""
    out = []
    lines = text.split("\n")
    for i, line in enumerate(lines):
        m = re.match(r"^\s*\d{1,2}:\d{2}\s+나\s*:\s*(.+)$", line)
        if not m or not FUTURE_RE.search(m.group(1)) or _done_line(line):
            continue
        dates = []
        for d in EXPLICIT_DATE.finditer(m.group(1)):   # 문장 속 날짜 중 앞으로 올 날 (지난 날짜는 사정 설명)
            mo, dy = int(d.group(1) or d.group(3)), int(d.group(2) or d.group(4))
            try:
                x = datetime(base.year + (1 if mo < base.month - 6 else 0), mo, dy).date()
            except ValueError:
                continue
            if x >= base.date():
                dates.append(x)
        if not dates:
            continue
        due = min(dates).isoformat()
        if any(t["due"] == due for t in have + out):
            continue
        prev = re.sub(r"^\s*\d{1,2}:\d{2}\s+[^:]+:\s*", "", lines[i - 1]) if i else ""
        p = ("다음은 내가 메일에 쓴 문장이야. 마지막 문장에서 내가 앞으로 할 일을 두 칸으로 나눠.\n"
             "what: 무엇을 (물건·서류 이름, 앞 문장에서 찾아도 돼. 예: 원천징수영수증), "
             "verb: 무엇을 하는지 '하기' 꼴 (예: 제출하기, 보내기, 회신하기). 날짜는 빼. 할 일이 아니면 둘 다 빈 문자열.\n"
             '설명 없이 JSON 하나만: {"what": "", "verb": ""}\n\n'
             + (f"(앞 문장) {prev}\n" if prev else "") + f"(마지막 문장) {m.group(1)}")
        try:
            j = json.loads(re.search(r"\{.*\}", tasks.llm.generate(p, ctx=2048, temperature=0, timeout=120), re.S).group(0))
        except Exception:
            continue
        what = re.sub(r"\s+", " ", str(j.get("what", ""))).strip(" .\"'")
        verb = re.sub(r"\s+", " ", str(j.get("verb", ""))).strip(" .\"'")
        if not verb or len(what) > 25 or len(verb) > 15:
            continue
        verb = re.sub(r"(?:드리겠습니다|하겠습니다|합니다|드립니다|다)$", "", verb)
        if not verb.endswith("기"):   # '보내' → 보내기, '제출' → 제출하기
            verb += "기" if re.search(r"(?:보내|알려|전해|챙겨|가져|드려|줘|봐|써|만들어|찾아|받아|가|와|해)$", verb) else "하기"
        task = re.sub(r"\s+", " ", f"{what} {verb}").strip()
        out.append({"task": task, "kind": "할일", "due": due, "time": "", "context": m.group(1)[:80],
                    "prio": "높음" if (datetime.strptime(due, "%Y-%m-%d") - base).days <= 3 else "보통"})
    return out


def _done_line(line: str) -> bool:
    return bool(re.match(r"^\s*(?:\d{1,2}:\d{2}\s+)?나\s*:", line) and DONE_RE.search(line) and not LATER_RE.search(line))


def _who(m: dict) -> str:
    n = (m.get("name") or "").strip().strip('"')
    return n or (m["from"].split("@")[0] if m["from"] else "상대")


def _fmt(ms: list[dict]) -> str:
    """'HH:MM 나: 한 줄' 형식 (카톡과 같게 — 근거 문장이 내 줄인지 알아볼 수 있게)"""
    lines = []
    for m in ms:
        who = "나" if m["me"] else _who(m)
        lines.append(f"[{m['when']:%m-%d} 메일 · 제목: {m['subject']}]")
        for l in (m["text"] or "(본문 없음)").split("\n"):
            if l.strip():
                lines.append(f"{m['when']:%H:%M} {who}: {l.strip()}")
    return "\n".join(lines)


def _safe(s: str) -> str:
    return re.sub(r'[\\/:*?"<>|#\[\]^]', " ", s).strip()[:60] or "메일"


def _save_note(root: Path, thread: list[dict], new: list[dict]) -> tuple[str, str]:
    """할 일이 나온 대화를 메일 노트에 남긴다 → (노트 이름, 제목 칸)"""
    first = new[-1]
    d = first["when"]
    folder = ensure_dir(root / "메일")
    name = f"메일 {d:%Y-%m}"
    p = folder / f"{name}.md"
    head = f"{d:%m-%d} {_safe(re.sub(r'^(?:(?:re|fw|fwd|회신|전달)\s*:\s*)+', '', first['subject'], flags=re.I))}"
    text = p.read_text(encoding="utf-8") if p.exists() else (
        f"---\ntags: [메일]\n---\n# 📧 {name}\n\nRappo 가 할 일을 찾은 메일 대화예요. 제목 옆 링크를 누르면 메일 앱에서 열려요.\n")
    base, n = head, 2
    while f"\n## {head}\n" in text:
        head, n = f"{base} ({n})", n + 1
    mid = next((m["mid"] for m in reversed(new) if m.get("mid")), "")
    link = f" · [메일 앱에서 열기](message://{quote(mid, safe='')})" if mid else ""
    people = sorted({_who(m) for m in thread if not m["me"]}) or sorted({n for m in thread if m["me"] for n in m.get("to", [])})
    sec = [f"\n## {head}\n", f"👤 {', '.join(people) or '나'}{link}\n"]
    for m in new:
        body = (m["text"] or "").replace("\n", "\n> ")
        sec.append(f"\n**{m['when']:%m-%d %H:%M} {'나' if m['me'] else _who(m)}**\n> {body}\n")
    p.write_text(text.rstrip("\n") + "\n" + "".join(sec), encoding="utf-8")
    return name, head


def debug_boxes(db: Path, hosts: set[str]):
    """보낸 메일을 못 찾은 계정: 편지함 이름과 메일 수를 로그에 (내용·주소는 남기지 않음)"""
    copy = _copy_db(db)
    try:
        con = sqlite3.connect(f"file:{copy}?mode=ro", uri=True)
        tabs = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        print(f"  메일 점검: labels 표 {'있음 ' + str(sorted(_cols(con, 'labels'))) if 'labels' in tabs else '없음'}", flush=True)
        mc = _cols(con, "messages")
        dc = "date_received" if "date_received" in mc else "date_sent"
        for url, n, top in con.execute(f"SELECT mb.url, COUNT(m.ROWID), MAX(m.{dc}) FROM mailboxes mb "
                                       "LEFT JOIN messages m ON m.mailbox = mb.ROWID GROUP BY mb.ROWID"):
            u = unquote(url or "")
            host = u.split("/")[2] if u.count("/") >= 2 else u
            if host in hosts:
                print(f"    편지함 '{u.split('/', 3)[-1] if u.count('/') >= 3 else u}' {n}통, 최근 {_ts(top):%m-%d}" if top else
                      f"    편지함 '{u.split('/', 3)[-1] if u.count('/') >= 3 else u}' {n}통", flush=True)
        if "labels" in tabs and {"message_id", "mailbox_id"} <= _cols(con, "labels"):
            for url, n, hit, top in con.execute(
                    f"SELECT mb.url, COUNT(*), COUNT(m.ROWID), MAX(m.{dc}) FROM labels l JOIN mailboxes mb ON mb.ROWID = l.mailbox_id "
                    "LEFT JOIN messages m ON m.ROWID = l.message_id GROUP BY mb.ROWID"):
                u = unquote(url or "")
                if (u.split("/")[2] if u.count("/") >= 2 else u) in hosts:
                    print(f"    라벨 '{u.split('/', 3)[-1]}' {n}통 (메일과 이어짐 {hit}, 최근 {_ts(top):%m-%d})" if top else
                          f"    라벨 '{u.split('/', 3)[-1]}' {n}통 (메일과 이어짐 {hit})", flush=True)
            for c in ("message_id", "global_message_id"):
                if c in mc:
                    hit = con.execute(f"SELECT COUNT(*) FROM labels l JOIN messages m ON m.{c} = l.message_id").fetchone()[0]
                    print(f"    (참고: messages.{c} 로 이으면 {hit})", flush=True)
        con.close()
    except Exception as e:
        print(f"  메일 점검 실패: {e}", flush=True)
    finally:
        shutil.rmtree(copy.parent, ignore_errors=True)


def accounts_line(rows: list[dict]) -> str:
    """계정마다 최근 메일 수 (로그용 — 주소는 남기지 않고 메일 서비스 이름만)"""
    acc: dict = {}
    for m in rows:
        host = m["box"].split("/")[2] if m["box"].count("/") >= 2 else m["box"]
        a = acc.setdefault(host, {"n": 0, "sent": 0, "dom": set()})
        a["n"] += 1
        if "[Gmail]" in m["box"] or "%5BGmail%5D" in m["box"]:
            a["dom"].add("Gmail")
        if m["sent"]:
            a["sent"] += 1
            if "@" in m["from"]:
                a["dom"].add(m["from"].split("@")[1])
    parts = [f"{'·'.join(sorted(a['dom'])) or '이름 모를 계정'} {a['n']}통(보낸 {a['sent']})" for a in acc.values()]
    return f"최근 {MAIL_DAYS}일 계정 {len(acc)}개 — " + (" / ".join(parts) or "메일 없음")


INBOX_FILE = "mail-inbox.json"   # 옵시디언 플러그인 폴더 — 라포 홈 '확인할 메일' 칸이 읽는다
RECENT_MAX = 60                  # 카드에서 보여 줄 최근 받은 메일 수
SNIPPET = 300                    # 메일 앞부분 글자 수
JUDGE_MAX = 15                   # 한 번 실행할 때 AI 에 물어볼 안 읽은 메일 수 (나머지는 다음 실행에)
# 받기만 한 메일에서 할 일을 바로 넣는 건 이렇게 '나에게 해 달라'는 말이 있을 때만 (엄격하게)
REQ_RE = re.compile(r"회신|답장|제출|공유\s*해\s*주|보내\s*주|알려\s*주|요청드|부탁드|기한|까지|신청|서명|납부|입금")
AUTO_RE = re.compile(r"no-?reply|do-?not-?reply|noti|alert|mailer|newsletter|news@|info@|marketing|promo|account|support@|help@", re.I)


def _judge(m: dict) -> dict | None:
    """안 읽은 메일 하나: 내가 직접 확인·답장·처리해야 하나? → {"need": bool, "why": 한 줄}"""
    p = ("다음 메일을 '나'가 직접 확인하거나 답장·처리해야 하는지 판단해.\n"
         "true: 사람이 나에게 직접 보낸 요청·질문·확인 부탁, 회신이 필요한 것, 일정·마감·서류 제출·결제 기한처럼 내가 챙겨야 하는 것.\n"
         "false: 광고·뉴스레터·홍보, 자동 알림(로그인·배송·결제 완료·영수증), 단순 참고·공지, 이미 끝난 일. 애매하면 false.\n"
         'why: 무엇을 해야 하는지 한 줄 (25자 안, 예: "견적서 회신 요청", "12/3까지 서류 제출").\n'
         'task: 내가 할 일을 동사로 끝나게 (예: "계약서 검토 의견 회신하기"), due: 마감·약속 날짜 YYYY-MM-DD '
         f"(받은 날 {m['when']:%Y-%m-%d} {tasks.WEEK[m['when'].weekday()]}요일 기준으로 계산, 없으면 빈 문자열).\n"
         '설명 없이 JSON 하나만: {"need": true 또는 false, "why": "", "task": "", "due": ""}\n\n---\n'
         f"보낸 사람: {_who(m)} <{m['from']}>\n제목: {m['subject']}\n받은 때: {m['when']:%Y-%m-%d %H:%M}\n\n{(m['text'] or '')[:1200]}")
    try:
        out = tasks.llm.generate(p, ctx=4096, temperature=0, timeout=300)
        mm = re.search(r"\{.*\}", out, re.S)
        d = __import__("json").loads(mm.group(0)) if mm else None
        if isinstance(d, dict):
            due = tasks._clean_due(str(d.get("due", "")), m["when"])
            return {"need": d.get("need") is True, "why": re.sub(r"\s+", " ", str(d.get("why", ""))).strip()[:40],
                    "task": re.sub(r"\s+", " ", str(d.get("task", ""))).strip(" .")[:60], "due": due}
    except Exception as e:
        print(f"     ! 메일 판단 실패: {e}", file=sys.stderr)
    return None


# ---------- GitHub 문제 메일 ----------
# 자동 발송 메일은 AI 에 묻지 않고 거르지만, GitHub 이 보낸 '문제' 메일만은 제목으로 알아보고 챙긴다 (광고·성공 알림은 그대로 거름).
GH_REPO = r"[\w.-]+/([\w.-]+)"
GH_RUN = re.compile(rf"^\[{GH_REPO}\] (?:PR )?run failed: (.+?)(?: - .*)?$", re.I)
GH_STOP = re.compile(r"workflows? .*\b(?:will be|has been|have been|was|were) (?:automatically )?disabled|scheduled workflows? .*disabled", re.I)
GH_SEC = re.compile(r"vulnerabilit|dependabot alert|secret scanning|secrets? (?:detected|found|exposed|leaked)|token.*(?:found|exposed|leaked)|security alert", re.I)
GH_TALK = re.compile(r"\((?:PR|Issue|Discussion) #\d+\)\s*$|^(?:re|fwd?)\s*:", re.I)   # 이슈·PR 대화는 문제 알림이 아니다
GH_TWICE = timedelta(days=3)     # 실행 실패는 이 안에 2번 이상일 때만 할 일로


def gh_problem(m: dict) -> dict | None:
    """GitHub 문제 메일이면 {key: 같은 문제끼리 묶는 열쇠, repo, what, task, again, need: 할 일로 만들 횟수}"""
    if not re.search(r"@(?:[\w-]+\.)*github\.com$", m["from"]):
        return None
    s = re.sub(r"\s+", " ", m["subject"]).strip()
    if GH_TALK.search(s):
        return None
    a = GH_RUN.match(s)
    if a:
        repo, wf = a.group(1), a.group(2).strip()[:40]
        return {"key": f"run|{repo}|{wf}", "repo": repo, "what": f"{wf} 실행 실패", "need": 2,
                "task": f"{repo} '{wf}' 실패 고치기", "again": f"{repo} '{wf}' 다시 실패 고치기"}
    b = re.search(rf"\[{GH_REPO}\]", s) or re.search(rf"\bin {GH_REPO}", s)
    repo = b.group(1).rstrip(".") if b else ""
    kind = ("stop", "예약 실행 중지") if GH_STOP.search(s) else ("sec", "보안 경고") if GH_SEC.search(s) else None
    if not kind:
        return None
    name = repo or "GitHub"
    return {"key": f"{kind[0]}|{repo}", "repo": repo, "what": kind[1], "need": 1,
            "task": f"{name} {kind[1]} 확인하기", "again": f"{name} {kind[1]} 다시 확인하기"}


def _todo_state(root: Path, task: str, tid: str) -> str:
    """할 일.md 에서 이 할 일의 지금 상태: open · done(끝냈거나 줄이 없음) · dropped(지움 — 다시 만들지 않기)"""
    p = tasks.note_path(root)
    for line in (p.read_text(encoding="utf-8").splitlines() if p.exists() else []):
        a = re.match(r"^\s*-\s+\[(.)\]\s+(.+)$", line)
        if not a:
            continue
        body = re.split(r"\s(?:⏫|🔼|🔽|📅|⏰|👤|💬|🔗|📝|🆔)", " " + a.group(2))[0]
        if f"🆔 {tid}" in line or tasks._norm(body) == tasks._norm(task):
            return {"x": "done", "X": "done", "-": "dropped"}.get(a.group(1), "open")
    return "done"


def github_issues(root: Path, db: Path, rows: list[dict], st: dict) -> list[dict]:
    """GitHub 문제 메일을 같은 문제끼리 묶어 → 확인할 메일 줄. 되풀이되면 할 일을 하나만 만든다.
    끝낸 뒤 다시 되풀이되면 새로 만들고, 지운 할 일은 다시 만들지 않는다."""
    log: dict = st.setdefault("ghtodo", {})       # {열쇠: {task, tid, seen: 열려 있는 것을 마지막으로 본 때, closed: 이 뒤 메일만 센다}}
    groups: dict = {}
    for m in rows:
        g = None if m["me"] else gh_problem(m)
        if g:
            groups.setdefault(g["key"], (g, []))[1].append(m)
    now = f"{datetime.now():%Y-%m-%d %H:%M:%S}"
    for v in log.values():
        if v.get("closed") or v.get("dropped"):
            continue
        s = _todo_state(root, v["task"], v["tid"])
        if s == "open":
            v["seen"] = now
        elif s == "dropped":
            v["dropped"] = True
        else:
            v["closed"] = v["seen"]
    items = []
    files = _emlx_index(db, {max(ms, key=lambda m: m["when"])["id"] for _, ms in groups.values()}) if groups else {}
    for key, (g, ms) in groups.items():
        ms.sort(key=lambda m: m["when"])
        last, info = ms[-1], {}
        if last["id"] in files:
            try:
                info = read_emlx(files[last["id"]])
            except Exception:
                info = {}
        mid = info.get("mid", "")
        who = f"GitHub · {g['repo']}" if g["repo"] else "GitHub"
        many = f"최근 {MAIL_DAYS}일 {len(ms)}번 · " if len(ms) > 1 else ""
        why = f"{g['what']} · {many}마지막 {last['when'].month}/{last['when'].day} {last['when']:%H:%M}"
        if not last["read"]:
            items.append({"id": last["key"], "when": f"{last['when']:%Y-%m-%d %H:%M}", "from": who, "subject": last["subject"],
                          "why": why, "task": g["task"], "due": "", "link": f"message://{quote(mid, safe='')}" if mid else ""})
        old = log.get(key)
        if old and not old.get("closed"):          # 아직 열려 있거나, 지워서 더 만들지 않는 것
            continue
        fresh = [m for m in ms if not old or f"{m['when']:%Y-%m-%d %H:%M:%S}" > old["closed"]]
        if sum(last["when"] - m["when"] <= GH_TWICE for m in fresh) < g["need"]:
            continue
        task = f"{g['again']} ({last['when'].month}/{last['when'].day})" if old else g["task"]
        one = {**last, "name": "GitHub", "mid": mid, "to": [], "text": clean_body(info.get("body") or last["summary"])}
        note, head = _save_note(root, [one], [one])
        link = f"{note}#{head}"
        n = tasks.add(root, [{"task": task, "kind": "할일", "due": "", "time": "", "prio": "높음", "context": why}],
                      "GitHub", link, f"메일 {last['when'].month}/{last['when'].day}")
        log[key] = {"task": task, "tid": hashlib.sha1(f"{link}|{task}".encode()).hexdigest()[:6], "seen": now}
        print(f"  할 일 · GitHub 문제 메일 {len(ms)}통: {'+' + str(n) if n else '없음 (이미 있음)'}", flush=True)
    return items


def inbox(root: Path, db: Path, rows: list[dict], st: dict, limit: int = JUDGE_MAX) -> int:
    """안 읽은 받은 메일 중 로컬 AI 가 '확인해야 한다'고 본 것만 라포 홈에 보여 줄 목록으로.
    한 번 판단한 메일은 다시 묻지 않고, 메일 앱에서 읽으면 목록에서 빠진다."""
    vault = tasks._vault_of(root)
    if not vault:
        return 0
    if st.get("mjver") != 2:                       # 읽은 메일도 판단하게 바뀜 → 한 번 다시 본다
        st["mjudge"], st["mjver"] = {}, 2
    judged: dict = st.setdefault("mjudge", {})     # {메일 열쇠: {need, why, day}}
    # 내가 그 뒤에 같은 대화에 답장했으면 이미 확인·처리한 메일
    my_last: dict = {}
    for m in rows:
        if m["me"]:
            my_last[m["conv"]] = max(my_last.get(m["conv"], m["when"]), m["when"])
    replied = lambda m: m["conv"] in my_last and my_last[m["conv"]] > m["when"]
    unread = [m for m in rows if not m["read"] and not m["me"] and not replied(m)]
    # 읽었어도 답장 안 한 받은 메일은 판단한다 — 요청이 분명하면 할 일로 바로 넣는다 (예: OO회사 '입사일 회신 요청' 같은 것)
    ask = [m for m in rows if not m["me"] and not replied(m) and m["key"] not in judged]
    ask.sort(key=lambda m: m["when"], reverse=True)
    if ask:
        files = _emlx_index(db, {m["id"] for m in ask[:limit]})
        for m in ask[:limit]:
            info = {}
            if m["id"] in files:
                try:
                    info = read_emlx(files[m["id"]])
                except Exception:
                    info = {}
            m["mid"] = info.get("mid", "")
            if info.get("bulk") or AUTO_RE.search(m["from"]):
                judged[m["key"]] = {"need": False, "why": "", "day": f"{m['when']:%Y-%m-%d}"}
                continue
            m["text"] = clean_body(info.get("body") or m["summary"])
            j = _judge(m)
            if j is None:
                continue
            judged[m["key"]] = {**j, "day": f"{m['when']:%Y-%m-%d}", "mid": m["mid"]}
            if j["need"] and j["task"] and REQ_RE.search(m["subject"] + " " + m["text"]):
                m.setdefault("to", [])
                near = j["due"] and (datetime.strptime(j["due"], "%Y-%m-%d").date() - m["when"].date()).days <= 3
                item = {"task": j["task"], "kind": "할일", "due": j["due"], "time": "", "prio": "높음" if near else "보통",
                        "context": j["why"]}
                note, head = _save_note(root, [m], [m])
                n = tasks.add(root, [item], _who(m), f"{note}#{head}", f"메일 {m['when'].month}/{m['when'].day}")
                judged[m["key"]]["added"] = bool(n)
                print(f"  할 일 · 받은 메일 '{m['subject'][:30]}': {'+' + str(n) if n else '없음 (이미 있음)'}", flush=True)
    try:
        items = github_issues(root, db, rows, st)
    except Exception as e:
        items = []
        print(f"  ! GitHub 메일 보기 실패: {e}", file=sys.stderr)
    for m in sorted(unread, key=lambda m: m["when"], reverse=True):
        j = judged.get(m["key"])
        if j and j["need"]:
            mid = j.get("mid") or ""
            items.append({"id": m["key"], "when": f"{m['when']:%Y-%m-%d %H:%M}", "from": _who(m), "subject": m["subject"],
                          "why": j["why"], "task": j.get("task", ""), "due": j.get("due", ""), "link": f"message://{quote(mid, safe='')}" if mid else ""})
    items.sort(key=lambda x: x["when"], reverse=True)
    # 최근 받은 메일 (확인할 메일이 없어도 카드에서 보고 골라 할 일로 만들 수 있게) — 제목·보낸 사람·앞부분만
    recent = []
    got = sorted([m for m in rows if not m["me"]], key=lambda m: m["when"], reverse=True)[:RECENT_MAX]
    if got:
        files = _emlx_index(db, {m["id"] for m in got if "text" not in m})
        for m in got:
            if "text" not in m or "bulk" not in m:
                info = {}
                if m["id"] in files:
                    try:
                        info = read_emlx(files[m["id"]])
                    except Exception:
                        info = {}
                m.setdefault("mid", info.get("mid", ""))
                m["bulk"] = bool(info.get("bulk")) or bool(AUTO_RE.search(m["from"]))
                m["text"] = clean_body(info.get("body") or m["summary"])
            j = judged.get(m["key"]) or {}
            mid = m.get("mid") or j.get("mid") or ""
            recent.append({"id": m["key"], "when": f"{m['when']:%Y-%m-%d %H:%M}", "from": _who(m), "subject": m["subject"],
                           "snippet": re.sub(r"\s+", " ", m["text"] or "").strip()[:SNIPPET], "bulk": m["bulk"],
                           "replied": replied(m), "read": m["read"], "task": j.get("task", ""), "due": j.get("due", ""),
                           "link": f"message://{quote(mid, safe='')}" if mid else ""})
    out = vault / ".obsidian" / "plugins" / "rappo" / INBOX_FILE
    if out.parent.is_dir():
        out.write_text(__import__("json").dumps({"updated": f"{datetime.now():%Y-%m-%d %H:%M}", "items": items, "recent": recent},
                                                ensure_ascii=False, indent=1), encoding="utf-8")
    cut = f"{datetime.now() - timedelta(days=MAIL_DAYS):%Y-%m-%d}"
    for k in [k for k, v in judged.items() if v.get("day", "") < cut]:
        del judged[k]
    if ask:
        print(f"  메일: 답장 안 한 메일 {len(ask[:limit])}통 판단 → 확인할 메일 {len(items)}통" +
              (f" (나머지 {len(ask) - limit}통은 다음에)" if len(ask) > limit else ""), flush=True)
    return len(items)


def from_mail(root: Path, state_path: Path, limit: int = MAX_THREADS) -> int:
    """새로 온 메일에서만 할 일 찾기. 메일 앱이 없거나 권한이 없으면 조용히 0."""
    if os.environ.get("RAPPO_MAIL", "1").strip() in ("0", "n", "no", "off"):
        return 0
    db = envelope_index()
    if not db:
        why = "전체 디스크 접근 권한이 없어요" if MAIL_ROOT.exists() and not os.access(MAIL_ROOT, os.R_OK) else "메일 앱에 받은 메일이 없어요"
        print(f"  메일: 읽지 못함 — {why}", flush=True)
        return 0
    now = datetime.now()
    since = now - timedelta(days=MAIL_DAYS)
    try:
        rows = list_recent(db, since)
    except Exception as e:
        print(f"  ! 메일 읽기 실패: {e}", file=sys.stderr)
        return 0
    print("  메일: " + accounts_line(rows), flush=True)
    nosent = {h for h in {(m["box"].split("/")[2] if m["box"].count("/") >= 2 else m["box"]) for m in rows}
              if not any(m["sent"] for m in rows if m["box"].startswith(f"imap://{h}/") or m["box"] == h)}
    if nosent and os.environ.get("RAPPO_MAIL_DEBUG", "1") != "0":
        debug_boxes(db, nosent)
    st = tasks.load_state(state_path)
    if st.get("mver") != 8:                        # Gmail 라벨·한글 편지함 이름을 제대로 보기 전에 '본 것'으로 친 메일은 다시 본다
        st["mseen"], st["mver"] = {}, 8
    seen: dict = st.setdefault("mseen", {})       # {메일 열쇠: 날짜}
    mine = {m["from"] for m in rows if m["sent"] and m["from"]}
    for m in rows:
        m["me"] = m["sent"] or m["from"] in mine
        m["key"] = _key(m)
    # 같은 메일이 받은편지함·보관함 등에 겹쳐 있을 수 있어 열쇠로 하나만
    uniq = {}
    for m in sorted(rows, key=lambda m: (m["when"], not m["me"])):
        uniq.setdefault(m["key"], m)
    # 같은 메일이 여러 편지함에 있으면 하나라도 읽었으면 읽은 것
    for m in rows:
        if m["read"]:
            uniq[m["key"]]["read"] = True
    try:
        inbox(root, db, list(uniq.values()), st)
        tasks.save_state(state_path, st)
    except Exception as e:
        print(f"  ! 확인할 메일 고르기 실패: {e}", file=sys.stderr)
    threads: dict = {}
    for m in uniq.values():
        threads.setdefault(m["conv"], []).append(m)

    todo = []
    for conv, ms in threads.items():
        ms.sort(key=lambda m: m["when"])
        new = [m for m in ms if m["key"] not in seen]
        if not new:
            continue
        # 마지막 메일이 1시간도 안 됐으면 답장이 더 올 수 있어 다음에
        if (now - ms[-1]["when"]).total_seconds() < 3600:
            continue
        if not any(m["me"] for m in new):          # 내가 쓴 메일이 없으면 (받기만 한 요청·광고) 건너뜀
            for m in new:
                seen[m["key"]] = f"{m['when']:%Y-%m-%d}"
            continue
        todo.append((ms[-1]["when"], ms, new))
    todo.sort(key=lambda x: x[0], reverse=True)

    total = 0
    if todo:
        ids = {m["id"] for _, ms, new in todo[:limit] for m in ms}
        files = _emlx_index(db, ids)
        for when, ms, new in todo[:limit]:
            for m in ms:
                info = {}
                if m["id"] in files:
                    try:
                        info = read_emlx(files[m["id"]])
                    except Exception:
                        info = {}
                m["mid"], m["bulk"], m["to"] = info.get("mid", ""), info.get("bulk", False), info.get("to", [])
                m["text"] = clean_body(info.get("body") or m["summary"])
            new_txt = [m for m in new if m["text"]]
            if not any(m["me"] for m in new_txt) or all(m["bulk"] for m in ms if not m["me"]) and any(not m["me"] for m in ms) \
                    or not any(MAIL_KW.search(m["text"] + " " + m["subject"]) for m in new_txt):
                for m in new:
                    seen[m["key"]] = f"{m['when']:%Y-%m-%d}"
                tasks.save_state(state_path, st)
                continue
            old = [m for m in ms if m not in new and m["text"]][-CTX_MAILS:]
            people = sorted({_who(m) for m in ms if not m["me"]}) \
                or sorted({n for m in ms if m["me"] for n in m["to"]})[:3]   # 내가 보내기만 했으면 받는 사람
            partner = people[0] if len(people) == 1 else (", ".join(people[:3]) + " 등" if people else "상대")
            dbgf = Path(os.environ.get("RAPPO_HOME", "")) / "logs" / "mail-debug"
            if os.environ.get("RAPPO_HOME") and dbgf.exists():   # 디버깅할 때만 (이 맥 로그 폴더에만)
                with open(dbgf.with_suffix(".txt"), "a", encoding="utf-8") as f:
                    f.write(f"===== {ms[-1]['subject']}\n[context]\n{_fmt(old)}\n[new]\n{_fmt(new_txt)}\n\n")
            items = tasks.extract(_fmt(new_txt), new_txt[-1]["when"], partner, MAIL_WHAT, context=_fmt(old), drop=_done_line, whole=True)
            items += _my_dated_promises(_fmt(new_txt), new_txt[-1]["when"], items)
            n = 0
            if items:
                note, head = _save_note(root, ms, new_txt)
                n = tasks.add(root, items, people[0] if len(people) == 1 else partner, f"{note}#{head}",
                              f"메일 {new_txt[-1]['when'].month}/{new_txt[-1]['when'].day}")
            total += n
            for m in new:
                seen[m["key"]] = f"{m['when']:%Y-%m-%d}"
            tasks.save_state(state_path, st)
            print(f"  할 일 · 메일 '{ms[-1]['subject'][:30]}' 새 메일 {len(new)}개: {'+' + str(n) if n else '없음'}", flush=True)
    cut = f"{since:%Y-%m-%d}"
    for k in [k for k, d in seen.items() if d < cut]:   # 볼 기간이 지난 메일은 정리
        del seen[k]
    tasks.save_state(state_path, st)
    if len(todo) > limit:
        print(f"  할 일 · 메일 {len(todo) - limit}대화는 다음 실행에")
    return total
