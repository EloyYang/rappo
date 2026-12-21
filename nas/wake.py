#!/usr/bin/env python3
"""Rappo 깨우기 — NAS 에서 늘 켜 두는 작은 프로그램.

폰 라포 앱이 '맥미니 깨우기'를 누르면 Tailscale(또는 집 와이파이)로 여기에 요청이 오고,
NAS 가 집 네트워크에 매직 패킷(Wake-on-LAN)을 뿌려 잠든 맥미니를 깨운다.

  python3 wake.py 02:00:5e:10:20:30            (포트 8791)
  python3 wake.py 02:00:5e:10:20:30 --port 8791

보안
- 할 수 있는 일은 '정해 둔 맥 하나 깨우기' 하나뿐이다 (다른 명령·파일 접근 없음).
- 집 네트워크 · Tailscale · 이 NAS 자신(127.0.0.1)에서 온 요청만 받는다. 공유기 포트는 열지 않는다.
- 다른 사이트가 몰래 보내지 못하게 X-Rappo: 1 머리글이 있어야 하고, 10초에 한 번만 보낸다.
"""
import ipaddress
import json
import socket
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

OK_NETS = [ipaddress.ip_network(n) for n in ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "::1/128", "fd7a:115c:a1e0::/48")]
GAP = 10
last = 0.0


def parse_mac(s):
    h = s.replace(":", "").replace("-", "").lower()
    if len(h) != 12 or any(c not in "0123456789abcdef" for c in h):
        sys.exit("맥 주소(예: 02:00:5e:10:20:30)를 적어 주세요")
    return bytes.fromhex(h)


def targets():
    """보낼 곳: 모든 곳(255.255.255.255) + 이 NAS 가 붙어 있는 사설망마다 그 망의 브로드캐스트 주소."""
    out = {"255.255.255.255"}
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = ipaddress.ip_address(info[4][0])
            if ip.is_private and ip not in ipaddress.ip_network("100.64.0.0/10") and not ip.is_loopback:
                out.add(str(ipaddress.ip_network(f"{ip}/24", strict=False).broadcast_address))
    except OSError:
        pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as so:
            so.connect(("192.0.2.1", 9))               # 패킷은 안 나감 — 기본 경로의 내 주소만
            ip = ipaddress.ip_address(so.getsockname()[0])
            if ip.is_private and ip not in ipaddress.ip_network("100.64.0.0/10"):
                out.add(str(ipaddress.ip_network(f"{ip}/24", strict=False).broadcast_address))
    except OSError:
        pass
    return sorted(out)


def send_magic(mac):
    pkt = b"\xff" * 6 + mac * 16
    sent = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        for _ in range(3):
            for t in targets():
                for port in (9, 7):
                    try:
                        s.sendto(pkt, (t, port))
                        sent.append(f"{t}:{port}")
                    except OSError:
                        pass
            time.sleep(0.2)
    return sorted(set(sent))


class H(BaseHTTPRequestHandler):
    server_version = "RappoWake"
    sys_version = ""
    timeout = 10

    def log_message(self, fmt, *a):
        sys.stderr.write(time.strftime("%Y-%m-%d %H:%M:%S ") + (fmt % a) + "\n")

    def reply(self, code, obj):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def allowed(self):
        try:
            a = ipaddress.ip_address(self.client_address[0].split("%")[0])
            a = getattr(a, "ipv4_mapped", None) or a
            return any(a in n for n in OK_NETS)
        except ValueError:
            return False

    def do_GET(self):
        if not self.allowed():
            return self.reply(403, {"ok": False})
        if self.path == "/ping":
            return self.reply(200, {"ok": True, "app": "rappo-wake"})
        self.reply(404, {"ok": False})

    def do_POST(self):
        global last
        if not self.allowed():
            return self.reply(403, {"ok": False, "error": "집 네트워크 · Tailscale 에서만 돼요"})
        if self.path != "/wake" or self.headers.get("X-Rappo") != "1":
            return self.reply(404, {"ok": False})
        now = time.time()
        if now - last < GAP:
            return self.reply(200, {"ok": True, "msg": "방금 깨우기 신호를 보냈어요"})
        last = now
        sent = send_magic(MAC)
        self.log_message("깨우기 신호: %s (%s)", MAC.hex(":"), self.client_address[0])
        self.reply(200, {"ok": bool(sent), "msg": "깨우기 신호를 보냈어요" if sent else "신호를 보내지 못했어요"})

    do_PUT = do_DELETE = do_PATCH = lambda self: self.reply(405, {"ok": False})


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    port = int(sys.argv[sys.argv.index("--port") + 1]) if "--port" in sys.argv else 8791
    if not args:
        sys.exit(__doc__)
    MAC = parse_mac(args[0])
    srv = HTTPServer(("0.0.0.0", port), H)
    print(f"Rappo 깨우기: {MAC.hex(':')} · 포트 {port} · 보낼 곳 {', '.join(targets())}", flush=True)
    srv.serve_forever()
