#!/usr/bin/env python3
"""Cloud-mode smoke test for server.py (stdlib only).

Starts server.py on a scratch port with the Altare cloud env
(WS path prefix, require claim, relay frames off, persisted claims,
trust proxy) and checks: health under prefix, 404 elsewhere, register
with claim+proof, legacy bare register rejected, signal forwarding,
relay_frame rejected, wrong-key takeover rejected, claims survive a
server restart. Run: python3 test_cloud_smoke.py
"""
import base64, hashlib, json, os, socket, struct, subprocess, sys, tempfile, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = 18099
ENV = dict(os.environ, PORT=str(PORT), MYDESK_WS_PATH="/mydesk-signaling/ws",
           MYDESK_REQUIRE_CLAIM="1", MYDESK_ALLOW_RELAY_FRAMES="0",
           MYDESK_TRUST_PROXY="1", MYDESK_LOG_PATH="")


def sha(s): return hashlib.sha256(s.encode()).hexdigest()

class WS:
    def __init__(self, path="/mydesk-signaling/ws", xff=None):
        self.sock = socket.create_connection(("127.0.0.1", PORT), timeout=5)
        key = base64.b64encode(os.urandom(16)).decode()
        lines = [f"GET {path} HTTP/1.1", "Host: x", "Upgrade: websocket",
                 "Connection: Upgrade", f"Sec-WebSocket-Key: {key}",
                 "Sec-WebSocket-Version: 13"]
        if xff: lines.append(f"X-Forwarded-For: {xff}")
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk: raise ConnectionError("closed in handshake")
            data += chunk
        head, _, self.buf = data.partition(b"\r\n\r\n")
        self.status = head.split(b"\r\n")[0].decode()
    def send(self, obj):
        payload = json.dumps(obj).encode(); mask = os.urandom(4)
        n = len(payload); header = bytearray([0x81])
        if n < 126: header.append(0x80 | n)
        elif n < 65536: header.append(0x80 | 126); header += struct.pack(">H", n)
        else: header.append(0x80 | 127); header += struct.pack(">Q", n)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + mask + masked)
    def recv(self):
        def exact(n):
            while len(self.buf) < n:
                chunk = self.sock.recv(65536)
                if not chunk: raise ConnectionError("closed")
                self.buf += chunk
            out, self.buf = self.buf[:n], self.buf[n:]; return out
        head = exact(2); length = head[1] & 0x7F
        if length == 126: length = struct.unpack(">H", exact(2))[0]
        elif length == 127: length = struct.unpack(">Q", exact(8))[0]
        return json.loads(exact(length).decode())
    def register(self, device, secret=None):
        nonce = self.recv()["nonce"]
        msg = {"type": "register", "deviceId": device, "v": 1}
        if secret:
            claim = sha(secret)
            msg.update(authClaim=claim, authProof=sha(claim + ":" + nonce))
        self.send(msg); return self.recv()
    def close(self):
        try: self.sock.close()
        except Exception: pass

def start(claims_path):
    env = dict(ENV, MYDESK_CLAIMS_PATH=claims_path)
    proc = subprocess.Popen([sys.executable, os.path.join(HERE, "server.py")],
                            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    for _ in range(50):
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/mydesk-signaling/health", timeout=1) as r:
                return proc, json.load(r)
        except Exception: time.sleep(0.1)
    raise RuntimeError("server did not come up: " + (proc.stdout.read() if proc.stdout else ""))

def main():
    results = []
    def check(name, cond):
        results.append((name, bool(cond))); print(("PASS " if cond else "FAIL ") + name)
    with tempfile.TemporaryDirectory() as td:
        claims = os.path.join(td, "mydesk-claims.json")
        proc, health = start(claims)
        try:
            check("health under prefix, cloud flags", health["ok"] and health["requireClaim"] and not health["relayFrames"])
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{PORT}/health", timeout=2); check("bare /health 404 in prefix mode", False)
            except urllib.error.HTTPError as e: check("bare /health 404 in prefix mode", e.code == 404)
            bad = WS(path="/other"); check("WS wrong path 404", "404" in bad.status); bad.close()
            a = WS(xff="203.0.113.7"); check("register A claim+proof", a.register("111111111", "secret-a")["type"] == "registered")
            b = WS(); check("register B claim+proof", b.register("222222222", "secret-b")["type"] == "registered")
            legacy = WS(); r = legacy.register("333333333"); check("legacy bare register rejected", r.get("code") == "auth_failed"); legacy.close()
            a.send({"type": "signal", "from": "111111111", "to": "222222222", "data": {"kind": "offer", "sdp": "x"}})
            got = b.recv(); check("signal A->B forwarded", got["data"]["kind"] == "offer")
            a.send({"type": "signal", "from": "111111111", "to": "222222222", "data": {"kind": "relay_frame", "jpeg": "AAAA"}})
            check("relay_frame rejected in cloud mode", a.recv().get("code") == "relay_disabled")
            thief = WS(xff="198.51.100.9"); r = thief.register("111111111", "wrong")
            check("wrong-key takeover rejected", r.get("code") == "auth_failed"); thief.close()
            a.send({"type": "ping"}); check("A still alive after takeover attempt", a.recv()["type"] == "pong")
            check("claims file persisted 0600", os.path.exists(claims) and oct(os.stat(claims).st_mode)[-3:] == "600")
            a.close(); b.close()
        finally:
            proc.terminate(); proc.wait(timeout=5)
        proc, _ = start(claims)  # restart: claims must survive
        try:
            thief = WS(xff="198.51.100.10"); r = thief.register("111111111", "wrong")
            check("after restart wrong key still rejected (claims persisted)", r.get("code") == "auth_failed"); thief.close()
            owner = WS(); check("after restart owner re-registers", owner.register("111111111", "secret-a")["type"] == "registered"); owner.close()
        finally:
            proc.terminate(); proc.wait(timeout=5)
    failed = [n for n, ok in results if not ok]
    print(f"{len(results)-len(failed)}/{len(results)} PASS")
    sys.exit(1 if failed else 0)

if __name__ == "__main__":
    main()
