#!/usr/bin/env python3
# mydesk signaling server: Python stdlib equivalent of server.js.
# Protocol v1 (equivalent to server.js; keep both in sync):
# - On connect the server immediately sends
#   {"type":"auth_nonce","nonce":"<random 32 hex chars>"}; the nonce is
#   single-use and expires after 30 s. A fresh nonce is sent after every
#   register attempt.
# - Register: {"type":"register","deviceId":"...","v":1,
#   "authClaim":"<sha256(device signaling key)>",
#   "authProof":"<sha256(authClaim + ':' + nonce)>"}
#   TOFU: an unclaimed deviceId stores authClaim (if provided) and
#   registers; a claimed deviceId requires authClaim == stored value and
#   authProof == sha256(stored authClaim + ':' + nonce), otherwise
#   {"type":"error","code":"auth_failed"} and no takeover of the existing
#   connection. A register without authClaim (legacy client) is accepted
#   only while the device is unclaimed and stays unclaimed.
#   NOTE: authClaim is a password equivalent and the server stores it
#   as-is (home self-hosted threat model); always run behind wss (see
#   MYDESK_TLS_CERT / MYDESK_TLS_KEY below) or an encrypted tunnel such
#   as Tailscale.
# - Signal: {"type":"signal","from":"...","to":"...","data":{...}} is
#   forwarded as-is only when from == this connection's registered
#   deviceId; mismatches are dropped, counted, and answered with
#   {"type":"error","code":"from_mismatch"}.
# - Health: HTTP GET /health on the same port ->
#   {"ok":true,"peers":<n>,"uptime":<seconds>,"protocolVersion":1}
# - TLS: if env MYDESK_TLS_CERT and MYDESK_TLS_KEY are both set, the
#   server speaks wss/https; otherwise plaintext ws with a loud warning.
# - Limits (env-tunable): MYDESK_MAX_MESSAGE_BYTES (default 65536) per
#   message; MYDESK_RATE_LIMIT (default 100) messages per
#   MYDESK_RATE_WINDOW_MS (default 10000) per connection, excess ->
#   rate_limited + disconnect; auth failures per source IP: 5 within
#   60 s (MYDESK_BAN_THRESHOLD) -> banned for MYDESK_BAN_MS (60000).
import base64
import hashlib
import json
import os
import secrets
import socket
import ssl
import struct
import sys
import threading
import time

# Port: argv[1] (used by the Windows autostart task) > PORT env > 8080.
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("PORT", "8080"))
GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PROTOCOL_VERSION = 1
MAX_MESSAGE_BYTES = int(os.environ.get("MYDESK_MAX_MESSAGE_BYTES", "786432"))
# Non-relay messages keep the old 64 KiB cap; relay frames get their own
# bucket below so frame streaming cannot starve/abuse signaling.
MAX_SIGNAL_BYTES = 65536
RELAY_RATE_LIMIT = int(os.environ.get("MYDESK_RELAY_RATE_LIMIT", "240"))
RELAY_MAX_JPEG_CHARS = 700000
RATE_LIMIT = int(os.environ.get("MYDESK_RATE_LIMIT", "100"))
RATE_WINDOW_S = int(os.environ.get("MYDESK_RATE_WINDOW_MS", "10000")) / 1000.0
NONCE_TTL_S = 30
FAIL_WINDOW_S = 60
BAN_THRESHOLD = int(os.environ.get("MYDESK_BAN_THRESHOLD", "5"))
BAN_S = int(os.environ.get("MYDESK_BAN_MS", "60000")) / 1000.0
STARTED_AT = time.time()
# Cloud (Altare) hardening, all env-tunable; defaults keep LAN behaviour:
# - MYDESK_WS_PATH=/mydesk-signaling/ws restricts WS upgrade to that path
#   (health then defaults to <prefix>/health unless MYDESK_HEALTH_PATH set)
# - MYDESK_REQUIRE_CLAIM=1 rejects legacy no-authClaim registers (public net)
# - MYDESK_ALLOW_RELAY_FRAMES=0 rejects relay_frame picture frames so the
#   cloud server only introduces peers and never carries screen data
# - MYDESK_CLAIMS_PATH persists TOFU claims (JSON, 0600) across restarts
# - MYDESK_TRUST_PROXY=1 takes client IP from X-Forwarded-For (Altare proxy)
# - MYDESK_MAX_CONNECTIONS caps concurrent connections (thread per conn)
# - MYDESK_LOG_PATH="" disables the log file (stdout only)
WS_PATH = os.environ.get("MYDESK_WS_PATH", "").rstrip("/")
HEALTH_PATH = os.environ.get("MYDESK_HEALTH_PATH", "") or (
    (WS_PATH.rsplit("/", 1)[0] + "/health") if WS_PATH else "/health"
)
REQUIRE_CLAIM = os.environ.get("MYDESK_REQUIRE_CLAIM", "0") == "1"
ALLOW_RELAY_FRAMES = os.environ.get("MYDESK_ALLOW_RELAY_FRAMES", "1") == "1"
CLAIMS_PATH = os.environ.get("MYDESK_CLAIMS_PATH", "")
TRUST_PROXY = os.environ.get("MYDESK_TRUST_PROXY", "0") == "1"
MAX_CONNECTIONS = int(os.environ.get("MYDESK_MAX_CONNECTIONS", "256"))
BIND = os.environ.get("MYDESK_BIND", "0.0.0.0")
LOG_PATH = os.environ.get(
    "MYDESK_LOG_PATH",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "signaling.log"),
)
_log_lock = threading.Lock()


def log(msg):
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(line, flush=True)
    if not LOG_PATH:
        return
    try:
        with _log_lock:
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(line + "\n")
    except Exception:
        pass

peers = {}  # deviceId -> Client
claims = {}  # deviceId -> authClaim (TOFU)
state_lock = threading.Lock()
failures = {}  # ip -> {"count": int, "window_start": float, "banned_until": float}
stats = {"auth_failed": 0, "from_mismatch": 0, "rate_limited": 0}
_conn_count = 0


def load_claims():
    if not CLAIMS_PATH:
        return
    try:
        with open(CLAIMS_PATH, encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            claims.update({str(k): str(v) for k, v in data.items()})
        log(f"loaded {len(claims)} persisted claims")
    except FileNotFoundError:
        pass
    except Exception as e:
        log(f"claims load failed: {e}")


def save_claims():
    if not CLAIMS_PATH:
        return
    try:
        tmp = CLAIMS_PATH + ".tmp"
        with state_lock:
            snapshot = dict(claims)
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(snapshot, f)
        os.chmod(tmp, 0o600)
        os.replace(tmp, CLAIMS_PATH)
    except Exception as e:
        log(f"claims save failed: {e}")


def sha256hex(s):
    return hashlib.sha256(s.encode("utf-8")).hexdigest()


def health_json():
    now = time.time()
    with state_lock:
        n = len(peers)
        banned = sum(1 for f in failures.values() if f["banned_until"] > now)
        st = dict(stats)
    return {
        "ok": True,
        "service": "mydesk-signaling",
        "requireClaim": REQUIRE_CLAIM,
        "relayFrames": ALLOW_RELAY_FRAMES,
        "peers": n,
        "uptime": int(now - STARTED_AT),
        "protocolVersion": PROTOCOL_VERSION,
        "stats": st,
        "bannedIps": banned,
    }


def is_banned(ip):
    with state_lock:
        f = failures.get(ip)
        return bool(f and f["banned_until"] > time.time())


def note_auth_failure(ip):
    now = time.time()
    with state_lock:
        stats["auth_failed"] += 1
        f = failures.get(ip)
        if not f or now - f["window_start"] > FAIL_WINDOW_S:
            f = {"count": 0, "window_start": now, "banned_until": 0.0}
            failures[ip] = f
        f["count"] += 1
        if f["count"] >= BAN_THRESHOLD:
            f["banned_until"] = now + BAN_S


class Client:
    def __init__(self, conn, ip):
        self.conn = conn
        self.ip = ip
        self.device_id = None
        self.send_lock = threading.Lock()
        self.alive = True
        self.nonce = None
        self.nonce_expires = 0.0
        self.msg_times = []
        self.relay_msg_times = []

    def send_text(self, text):
        payload = text.encode("utf-8")
        header = bytearray([0x81])
        n = len(payload)
        if n < 126:
            header.append(n)
        elif n < 65536:
            header.append(126)
            header += struct.pack(">H", n)
        else:
            header.append(127)
            header += struct.pack(">Q", n)
        with self.send_lock:
            self.conn.sendall(bytes(header) + payload)

    def send_json(self, obj):
        try:
            self.send_text(json.dumps(obj))
        except Exception:
            pass

    def send_frame(self, opcode, payload=b""):
        header = bytearray([0x80 | opcode])
        n = len(payload)
        if n < 126:
            header.append(n)
        elif n < 65536:
            header.append(126)
            header += struct.pack(">H", n)
        else:
            header.append(127)
            header += struct.pack(">Q", n)
        with self.send_lock:
            self.conn.sendall(bytes(header) + payload)

    def send_nonce(self):
        self.nonce = secrets.token_hex(16)  # 32 hex chars
        self.nonce_expires = time.time() + NONCE_TTL_S
        self.send_json({"type": "auth_nonce", "nonce": self.nonce})

    def take_nonce(self):
        n = self.nonce
        exp = self.nonce_expires
        self.nonce = None
        self.nonce_expires = 0.0
        return n if n and time.time() <= exp else None

    def close(self):
        try:
            self.send_frame(0x8)
        except Exception:
            pass
        self.alive = False


def recv_exact(conn, n, buf):
    while len(buf) < n:
        chunk = conn.recv(65536)
        if not chunk:
            raise ConnectionError("closed")
        buf += chunk
    return buf[:n], buf[n:]


def handshake(conn, preloaded=b"", client_ip=None):
    """Returns (leftover buffer, effective client IP) after the HTTP head.

    Handles plain HTTP GET on HEALTH_PATH on the same port (sends the
    response and raises ConnectionError('health_served')). When WS_PATH
    is set, upgrades to any other path get 404. With TRUST_PROXY the
    effective IP comes from X-Forwarded-For (first hop)."""
    data = preloaded
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            raise ConnectionError("closed during handshake")
        data += chunk
        if len(data) > 65536:
            raise ConnectionError("handshake too large")
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("iso-8859-1").split("\r\n")
    request_line = lines[0] if lines else ""
    key = None
    forwarded_for = None
    for line in lines[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            lname = name.strip().lower()
            if lname == "sec-websocket-key":
                key = value.strip()
            elif lname == "x-forwarded-for":
                forwarded_for = value.strip()
    if TRUST_PROXY and forwarded_for:
        client_ip = forwarded_for.split(",")[0].strip() or client_ip
    method, _, target = request_line.partition(" ")
    path = target.split("?")[0].split(" ")[0]
    if method == "GET" and path == HEALTH_PATH and not key:
        body = json.dumps(health_json()).encode("utf-8")
        resp = (
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
        ).encode() + body
        conn.sendall(resp)
        raise ConnectionError("health_served")
    if WS_PATH and path != WS_PATH:
        body = b'{"ok":false,"error":"not_found"}'
        conn.sendall(
            b"HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n"
            b"Content-Length: " + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body
        )
        raise ConnectionError("path_not_found")
    if not key:
        raise ConnectionError("missing Sec-WebSocket-Key")
    accept = base64.b64encode(
        hashlib.sha1((key + GUID).encode()).digest()
    ).decode()
    resp = (
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
    )
    conn.sendall(resp.encode())
    return rest, client_ip


def handle_register(client, msg):
    used_nonce = client.take_nonce()

    def fail(code):
        log(f"register failed code={code} device={msg.get('deviceId')} from {client.ip}")
        if code == "auth_failed":
            note_auth_failure(client.ip)
        client.send_json({"type": "error", "code": code})
        client.send_nonce()

    if is_banned(client.ip):
        log(f"register banned device={msg.get('deviceId')} from {client.ip}")
        client.send_json({"type": "error", "code": "register_banned"})
        client.send_nonce()
        return
    device_id = str(msg.get("deviceId") or "")
    if not device_id or len(device_id) > 64:
        fail("bad_device_id")
        return
    auth_claim = msg.get("authClaim")
    auth_proof = msg.get("authProof")
    has_claim = isinstance(auth_claim, str) and len(auth_claim) > 0
    has_proof = isinstance(auth_proof, str) and len(auth_proof) > 0
    if REQUIRE_CLAIM and not (has_claim and has_proof):
        fail("auth_failed")
        return
    claim = auth_claim.lower() if has_claim else None
    if has_claim and (len(claim) != 64 or any(c not in "0123456789abcdef" for c in claim)):
        fail("auth_failed")
        return

    with state_lock:
        stored = claims.get(device_id)
        online = peers.get(device_id)
    online_other = online is not None and online is not client

    if stored:
        if not has_claim or not has_proof or not used_nonce:
            fail("auth_failed")
            return
        if claim != stored:
            fail("auth_failed")
            return
        expected = sha256hex(stored + ":" + used_nonce)
        if not secrets.compare_digest(auth_proof.lower(), expected):
            fail("auth_failed")
            return
        if online_other:
            online.close()  # valid proof may replace the old connection
    else:
        if online_other:
            client.send_json({"type": "error", "code": "device_in_use"})
            client.send_nonce()
            return
        if has_claim:
            if has_proof:
                if not used_nonce or not secrets.compare_digest(
                    auth_proof.lower(), sha256hex(claim + ":" + used_nonce)
                ):
                    fail("auth_failed")
                    return
            with state_lock:
                claims[device_id] = claim
            save_claims()
        # No authClaim: legacy client, accepted but device stays unclaimed.

    with state_lock:
        if client.device_id and client.device_id != device_id and peers.get(client.device_id) is client:
            del peers[client.device_id]
        client.device_id = device_id
        peers[device_id] = client
        peer_ids = list(peers)
    log(f"register {device_id} from {client.ip} peers={peer_ids}")
    client.send_json({"type": "registered", "deviceId": device_id, "v": PROTOCOL_VERSION})
    # Do NOT send a fresh nonce after success: 0.2.0 clients re-register on
    # every auth_nonce, which looped until rate_limited. Nonces are only
    # issued on connect and after a failed register (for the retry).


def handle_message(client, text):
    """Returns False when the connection must be closed."""
    try:
        msg = json.loads(text)
    except Exception:
        return True
    if not isinstance(msg, dict):
        return True
    # Relay frames (wss fallback picture) get a separate, larger bucket:
    # up to RELAY_RATE_LIMIT frames/window, each capped; everything else
    # keeps the original 64 KiB + RATE_LIMIT anti-abuse limits.
    data = msg.get("data") if isinstance(msg.get("data"), dict) else {}
    is_relay_frame = msg.get("type") == "signal" and data.get("kind") == "relay_frame"
    if is_relay_frame and not ALLOW_RELAY_FRAMES:
        client.send_json({"type": "error", "code": "relay_disabled"})
        return True
    now = time.time()
    if is_relay_frame:
        jpeg = data.get("jpeg")
        if not isinstance(jpeg, str) or len(jpeg) > RELAY_MAX_JPEG_CHARS:
            client.send_json({"type": "error", "code": "message_too_large"})
            return True
        client.relay_msg_times = [t for t in client.relay_msg_times if now - t < RATE_WINDOW_S]
        client.relay_msg_times.append(now)
        if len(client.relay_msg_times) > RELAY_RATE_LIMIT:
            with state_lock:
                stats["rate_limited"] += 1
            client.send_json({"type": "error", "code": "rate_limited"})
            return False
    else:
        if len(text.encode("utf-8")) > MAX_SIGNAL_BYTES:
            client.send_json({"type": "error", "code": "message_too_large"})
            return True
        client.msg_times = [t for t in client.msg_times if now - t < RATE_WINDOW_S]
        client.msg_times.append(now)
        if len(client.msg_times) > RATE_LIMIT:
            with state_lock:
                stats["rate_limited"] += 1
            client.send_json({"type": "error", "code": "rate_limited"})
            return False
    if msg.get("type") == "ping":
        client.send_json({"type": "pong"})
        return True
    if msg.get("type") == "register":
        handle_register(client, msg)
        return True
    if msg.get("type") == "signal" and msg.get("to"):
        # from binding: may only signal as the registered deviceId.
        if not client.device_id or str(msg.get("from")) != client.device_id:
            with state_lock:
                stats["from_mismatch"] += 1
            client.send_json({"type": "error", "code": "from_mismatch"})
            return True
        with state_lock:
            target = peers.get(str(msg["to"]))
        print(f"signal {msg.get('from')} -> {msg.get('to')} kind={(msg.get('data') or {}).get('kind')} found={target is not None}", flush=True)
        if target is not None and target.alive:
            target.send_text(json.dumps(msg))
        else:
            client.send_json({"type": "error", "code": "peer_offline", "to": str(msg.get("to"))})
    return True


def serve_client(conn, ip, preloaded=b""):
    global _conn_count
    with state_lock:
        _conn_count += 1
        over = _conn_count > MAX_CONNECTIONS
    if over:
        with state_lock:
            _conn_count -= 1
        try:
            conn.close()
        except Exception:
            pass
        return
    client = Client(conn, ip)
    try:
        buf, ip = handshake(conn, preloaded, ip)
        client.ip = ip
        client.send_nonce()
        frag_opcode = None
        frag_data = bytearray()
        while True:
            head, buf = recv_exact(conn, 2, buf)
            fin = head[0] & 0x80
            opcode = head[0] & 0x0F
            masked = head[1] & 0x80
            length = head[1] & 0x7F
            if length == 126:
                raw, buf = recv_exact(conn, 2, buf)
                length = struct.unpack(">H", raw)[0]
            elif length == 127:
                raw, buf = recv_exact(conn, 8, buf)
                length = struct.unpack(">Q", raw)[0]
            if length > MAX_MESSAGE_BYTES:
                try:
                    client.send_frame(0x8, struct.pack(">H", 1009))
                except Exception:
                    pass
                break
            mask = b""
            if masked:
                mask, buf = recv_exact(conn, 4, buf)
            payload, buf = recv_exact(conn, length, buf)
            if masked:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            if opcode == 0x8:  # close
                try:
                    client.send_frame(0x8, payload[:2])
                except Exception:
                    pass
                break
            if opcode == 0x9:  # ping -> pong
                client.send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # pong
                continue
            if opcode in (0x1, 0x2):
                frag_opcode = opcode
                frag_data = bytearray(payload)
            elif opcode == 0x0 and frag_opcode is not None:
                frag_data += payload
            else:
                continue
            if fin:
                if frag_opcode == 0x1:
                    if not handle_message(client, frag_data.decode("utf-8", "replace")):
                        client.close()
                        break
                frag_opcode = None
                frag_data = bytearray()
    except Exception:
        pass
    finally:
        with state_lock:
            _conn_count -= 1
        client.alive = False
        if client.device_id:
            with state_lock:
                if peers.get(client.device_id) is client:
                    del peers[client.device_id]
        try:
            conn.close()
        except Exception:
            pass


def handle_http_upgrade(conn, ip, head):
    """Same-process mount for the Altare lvguo-sync app: the host server
    reads the HTTP head, and if the path is under the mydesk prefix it
    hands the raw socket here (head included). Returns True when handled
    (WS upgrade or health), False when the host should serve it itself.
    Keeps mydesk state/files fully separate from lvguo data."""
    try:
        request_line = head.decode("iso-8859-1").split("\r\n", 1)[0]
        target = request_line.split(" ")[1] if " " in request_line else ""
        path = target.split("?")[0]
    except Exception:
        return False
    prefix = WS_PATH.rsplit("/", 1)[0] if WS_PATH else "/mydesk-signaling"
    if path != HEALTH_PATH and not (path == prefix or path.startswith(prefix + "/")):
        return False
    threading.Thread(target=serve_client, args=(conn, ip, head), daemon=True).start()
    return True


def main():
    load_claims()
    tls_cert = os.environ.get("MYDESK_TLS_CERT")
    tls_key = os.environ.get("MYDESK_TLS_KEY")
    ssl_ctx = None
    if tls_cert and tls_key:
        ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ssl_ctx.load_cert_chain(tls_cert, tls_key)
        scheme = "wss"
    else:
        scheme = "ws"
        print(
            "WARNING: MYDESK_TLS_CERT/MYDESK_TLS_KEY not set; serving PLAINTEXT ws. "
            "authClaim is a password equivalent - use wss or an encrypted tunnel (e.g. Tailscale).",
            flush=True,
        )
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((BIND, PORT))
    srv.listen(64)
    print(f"mydesk signaling listening on {scheme}://{BIND}:{PORT} (ws_path={WS_PATH or '/'}, health: {HEALTH_PATH}, require_claim={REQUIRE_CLAIM}, relay_frames={ALLOW_RELAY_FRAMES}, protocol v{PROTOCOL_VERSION})", flush=True)
    while True:
        conn, addr = srv.accept()
        conn.settimeout(90)
        ip = addr[0] if addr else "unknown"
        if ssl_ctx is not None:
            try:
                conn = ssl_ctx.wrap_socket(conn, server_side=True)
            except Exception:
                try:
                    conn.close()
                except Exception:
                    pass
                continue
        threading.Thread(target=serve_client, args=(conn, ip), daemon=True).start()


if __name__ == "__main__":
    main()
