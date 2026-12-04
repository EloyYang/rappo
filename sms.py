"""Rappo 문자 할 일: 갤럭시(안드로이드) 문자 백업 파일에서 내가 하기로 한 일을 찾는다.

- 폰에서 'SMS Backup & Restore' 앱이 매일 만드는 백업 파일(sms-*.xml)을 나스 폴더로 옮겨 두면 읽는다.
  (구글 메시지는 문자를 내보내는 기능이 없어서, 폰의 문자 저장소를 백업하는 앱을 쓴다)
- 폴더: RAPPO_SMS (없으면 녹취 폴더 옆의 '문자'·'메시지'·'메세지' 폴더). 가장 최근 백업 파일 하나만 본다.
- 카톡과 같은 기준: 최근 7일, 이미 본 문자는 다시 뽑지 않고, 새 문자 중 '내가 보낸 문자'가 있는 대화만 AI 에 물어본다.
  (받기만 한 광고·인증번호·알림은 건너뜀)
- 할 일이 나온 대화만 <저장 폴더>/문자/문자 YYYY-MM.md 에 짧게 남기고, 할 일의 🔗 가 그 노트를 가리킨다.
"""
from __future__ import annotations

import hashlib
import os
import re
import sys
import unicodedata
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta
from pathlib import Path

import tasks

SMS_DAYS = 7          # 최근 며칠 문자까지 볼지 (카톡·메일과 같게)
MAX_CHATS = 10        # 한 번 실행할 때 AI 에 물어볼 대화·날짜 묶음 수 (나머지는 다음 실행에)
CTX_MSGS = 8          # 새 문자 앞에 흐름 이해용으로 붙이는 이미 본 문자 수
SMS_WHAT = ("휴대폰 문자 대화야. 상대가 부탁한 것을 내가 이미 보냈거나 처리했으면 할 일이 아니야. "
            "내가 하겠다고 한 일, 내가 수락한 부탁, 날짜·시간이 정해진 약속만 할 일로.")
SKIP_ADDR = re.compile(r"^(?:1[5-9]\d{6}|\d{1,6})$|\D")   # 대표번호(15xx·16xx…)·짧은 번호·글자 발신(광고·인증·알림)


SMS_NAMES = ("문자", "메시지", "메세지")


def sms_dir() -> Path:
    """RAPPO_SMS, 없으면 녹취 폴더 옆의 문자·메시지·메세지 폴더. 나스 폴더 이름은 자모가 풀린(NFD) 채일 수 있어 맞춰 본다."""
    v = os.environ.get("RAPPO_SMS", "").strip()
    if v:
        p = Path(v).expanduser()
        return p if p.exists() else Path(unicodedata.normalize("NFD", str(p)))
    rec = os.environ.get("RAPPO_RECORD", "").strip()
    base = Path(rec).expanduser().parent if rec else Path.home() / "Documents/Rappo"
    try:
        for d in sorted(base.iterdir()):
            if d.is_dir() and unicodedata.normalize("NFC", d.name) in SMS_NAMES:
                return d
    except OSError:
        pass
    return base / SMS_NAMES[0]


def latest_backup(folder: Path) -> Path | None:
    if not folder.is_dir():
        return None
    files = [p for p in folder.rglob("*.xml") if p.name.lower().startswith("sms") and not p.name.startswith(".")]
    return max(files, key=lambda p: p.stat().st_mtime) if files else None


def _num(a: str) -> str:
    """번호 비교용: 숫자만, +82 → 0"""
    d = re.sub(r"\D", "", a or "")
    return "0" + d[2:] if d.startswith("82") and len(d) > 10 else d


def read_backup(p: Path, since: datetime) -> list[dict]:
    """백업 XML → [{when, addr, name, me, text}] (since 이후만). 큰 파일(사진 첨부)도 한 줄씩 읽고 버린다."""
    out = []
    lo = since.timestamp() * 1000
    for _, el in ET.iterparse(p, events=("end",)):
        tag = el.tag
        if tag not in ("sms", "mms"):
            continue
        try:
            ms = float(el.get("date") or 0)
            if ms >= lo:
                if tag == "sms":
                    me = el.get("type") in ("2", "4", "5", "6")         # 보냄·보낼함·실패·대기
                    text = el.get("body") or ""
                else:
                    me = el.get("msg_box") in ("2", "4")
                    text = "\n".join(pt.get("text") or "" for pt in el.iter("part")
                                     if (pt.get("ct") or "").startswith("text/plain"))
                addr = (el.get("address") or "").split("~")[0]   # 단체 문자는 첫 번호로
                name = el.get("contact_name") or ""
                if name.startswith("(") or not name:
                    name = ""
                text = text.strip()
                if text and text != "null" and addr:
                    out.append({"when": datetime.fromtimestamp(ms / 1000), "addr": _num(addr) or addr,
                                "name": name.split(",")[0].strip(), "me": me, "text": text})
        except Exception:
            pass
        el.clear()
    out.sort(key=lambda m: m["when"])
    return out


def _key(m: dict) -> str:
    return hashlib.sha1(f"{m['addr']}|{m['when']:%Y-%m-%d %H:%M:%S}|{m['me']}|{m['text'][:200]}".encode()).hexdigest()[:16]


def _fmt(ms: list[dict], who: str) -> str:
    one = lambda t: re.sub(r"\s+", " ", t)[:500]
    return "\n".join(f"{m['when']:%H:%M} {'나' if m['me'] else who}: {one(m['text'])}" for m in ms)


def _save_note(root: Path, who: str, day: str, new: list[dict]) -> tuple[str, str]:
    folder = root / "문자"
    folder.mkdir(parents=True, exist_ok=True)
    name = f"문자 {day[:7]}"
    p = folder / f"{name}.md"
    head = day[5:] + " " + re.sub(r"[#^|\[\]]", " ", who).strip()
    text = p.read_text(encoding="utf-8") if p.exists() else (
        f"---\ntags: [문자]\n---\n# 💬 {name}\n\nRappo 가 할 일을 찾은 문자 대화예요.\n")
    base, n = head, 2
    while f"\n## {head}\n" in text:
        head, n = f"{base} ({n})", n + 1
    sec = [f"\n## {head}\n"]
    for m in new:
        body = m["text"].replace("\n", "\n> ")
        sec.append(f"\n**{m['when']:%H:%M} {'나' if m['me'] else who}**\n> {body}\n")
    p.write_text(text.rstrip("\n") + "\n" + "".join(sec), encoding="utf-8")
    return name, head


def from_sms(root: Path, state_path: Path, limit: int = MAX_CHATS) -> int:
    """새로 쌓인 문자에서만 할 일 찾기. 백업 폴더나 파일이 없으면 조용히 0."""
    if os.environ.get("RAPPO_SMS_TASKS", "1").strip() in ("0", "n", "no", "off"):
        return 0
    folder = sms_dir()
    p = latest_backup(folder)
    if not p:
        return 0
    now = datetime.now()
    since = now - timedelta(days=SMS_DAYS)
    try:
        rows = read_backup(p, since)
    except Exception as e:
        print(f"  ! 문자 백업 읽기 실패 ({p.name}): {e}", file=sys.stderr)
        return 0
    age = (now - datetime.fromtimestamp(p.stat().st_mtime)).days
    print(f"  문자: {p.name} · 최근 {SMS_DAYS}일 {len(rows)}개 (보낸 {sum(m['me'] for m in rows)})"
          + (f" — 백업이 {age}일 전 것이에요" if age >= 2 else ""), flush=True)
    st = tasks.load_state(state_path)
    seen: dict = st.setdefault("sseen", {})       # {문자 열쇠: 날짜}
    chats: dict = {}
    for m in rows:
        m["key"] = _key(m)
        chats.setdefault((m["addr"], f"{m['when']:%Y-%m-%d}"), []).append(m)
    names = {}
    for m in rows:
        if m["name"]:
            names[m["addr"]] = m["name"]

    todo = []
    for (addr, day), ms in chats.items():
        new = [m for m in ms if m["key"] not in seen]
        if not new:
            continue
        if (now - ms[-1]["when"]).total_seconds() < 3600:   # 대화가 1시간 조용해진 뒤에
            continue
        if SKIP_ADDR.match(addr) or not any(m["me"] for m in new) or not any(tasks.TASK_KW.search(m["text"]) for m in new):
            for m in new:
                seen[m["key"]] = day
            continue
        todo.append((day, addr, ms, new))
    todo.sort(key=lambda x: x[0], reverse=True)

    total = 0
    for day, addr, ms, new in todo[:limit]:
        who = names.get(addr) or addr
        allm = [m for (a, _), v in chats.items() if a == addr for m in v]
        ctx = [m for m in allm if m["key"] in seen and m["when"] < new[0]["when"]][-CTX_MSGS:]
        items = tasks.extract(_fmt(new, who), new[-1]["when"], who, SMS_WHAT, context=_fmt(ctx, who))
        n = 0
        if items:
            note, head = _save_note(root, who, day, new)
            n = tasks.add(root, items, who, f"{note}#{head}", f"문자 {int(day[5:7])}/{int(day[8:])}")
        total += n
        for m in new:
            seen[m["key"]] = day
        tasks.save_state(state_path, st)
        print(f"  할 일 · 문자 {who} {day} 새 문자 {len(new)}개: {'+' + str(n) if n else '없음'}", flush=True)
    cut = f"{since:%Y-%m-%d}"
    for k in [k for k, d in seen.items() if d < cut]:
        del seen[k]
    tasks.save_state(state_path, st)
    if len(todo) > limit:
        print(f"  할 일 · 문자 {len(todo) - limit}묶음은 다음 실행에")
    return total
