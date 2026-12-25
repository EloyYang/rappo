"""볼트 파일 이름 다루기 — 네트워크 드라이브(SMB·NAS)의 한글 이름 형식(NFC/NFD) 차이 대응.
NAS 는 같은 한글 이름이라도 형식이 다르면 '없음'이라 하면서 만들면 '이미 있음'이 나거나,
있는 파일은 열려도 그 폴더 안에 새 파일을 만들지 못한다. 그래서 디스크에 실제로 있는 이름을 찾아 쓴다."""
from __future__ import annotations

import os
import time
import unicodedata
from pathlib import Path


def _key(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


def find_entry(d: Path, name: str) -> Path | None:
    """d 안에서 name 과 같은 이름의 항목 (한글 NFC/NFD·대소문자 무시).
    네트워크 드라이브(SMB)는 이름 정규화가 달라 exists() 가 없다고 하는데 만들면 '이미 있음'이 날 때가 있다."""
    k = _key(name)
    try:
        for n in os.listdir(d):
            if _key(n) == k:
                return d / n
    except OSError:
        pass
    return None


_LISTING: dict[str, dict[str, str]] = {}
_LISTED_AT: dict[str, float] = {}


def real(p: Path) -> Path:
    """디스크에 실제로 있는 이름으로 바꾼 경로 (한글 NFC/NFD 차이).
    네트워크 드라이브(SMB)는 이름 형식이 다르면 있는 파일은 열려도 그 폴더 안에 새 파일을 못 만들 때가 있다.
    폴더 목록은 읽어 두고, 찾는 이름이 없으면 (2초에 한 번까지) 다시 읽는다 — 오래 도는 서버에서 새로 생긴 파일·폴더도 찾게.
    끝까지 없는 이름은 받은 그대로."""
    p = Path(p)
    cur = Path(p.anchor) if p.anchor else Path()
    for part in p.parts[1 if p.anchor else 0:]:
        key, k = str(cur), _key(part)
        if key not in _LISTING or (k not in _LISTING[key] and time.time() - _LISTED_AT.get(key, 0) > 2):
            try:
                _LISTING[key] = {_key(n): n for n in os.listdir(cur)}
            except OSError:
                _LISTING[key] = {}
            _LISTED_AT[key] = time.time()
        cur = cur / _LISTING[key].get(k, part)
    return cur


def ensure_dir(p: Path) -> Path:
    """폴더를 만들거나 있는 것을 쓴다. 같은 이름의 파일이 있거나 이름 정규화가 달라 막히면 비슷한 이름으로."""
    p = real(Path(p))       # 위 폴더들도 디스크에 있는 이름으로 — NAS 가 NFC/NFD 를 다른 이름으로 볼 때 부모 폴더에서 막히지 않게
    try:
        p.mkdir(parents=True, exist_ok=True)
        return real(p)
    except FileExistsError:
        e = find_entry(p.parent, p.name)
        if e is not None and e.is_dir():
            return e
        alt = p.with_name(p.name + " 방")
        alt.mkdir(parents=True, exist_ok=True)
        return alt


def read_if_exists(p: Path) -> str | None:
    """내용. 파일이 없을 때만 None — 못 읽는 것(연결 문제)을 '없음'으로 보고 새로 덮어쓰지 않게 오류는 그대로 낸다."""
    try:
        with open(p, encoding="utf-8", newline="") as f:
            return f.read()
    except FileNotFoundError:
        return None


def save_text(p: Path, text: str) -> bool:
    """바뀐 것만 저장한다 (썼으면 True). 같은 폴더에 새 파일로 다 쓴 뒤 바꿔 끼운다.
    맥이 자다 깨어 NAS 에 다시 이어지면, 전에 열었던 파일이 고장 난 연결에 묶여 그 파일만 EBADF 로 안 써질 때가 있다.
    새 파일은 그 연결을 거치지 않고, 쓰다가 끊겨도 원래 노트가 남는다. 끝까지 안 되면 OSError."""
    p = real(Path(p))
    data = text.encode("utf-8")
    try:
        if p.read_bytes() == data:
            return False
    except OSError:                       # 없거나 못 읽음 → 새로 쓴다
        pass
    tmp = p.with_name(f".rappo-{os.getpid()}-{time.time_ns()}.tmp")     # 점으로 시작: 옵시디언에 안 보임
    err: OSError | None = None
    for i in range(2):
        made = False
        try:
            with open(tmp, "wb") as f:
                made = True
                f.write(data)
            os.replace(tmp, p)
            return True
        except OSError as e:
            err = e
            try:
                tmp.unlink()
            except OSError:
                pass
            if not made:                  # 이 폴더에 새 파일을 못 만들면 (이름 형식 차이) 예전처럼 바로 쓴다
                try:
                    p.write_bytes(data)
                    return True
                except OSError as e2:
                    err = e2
            if i == 0:
                time.sleep(0.5)
    raise err
