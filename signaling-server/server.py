#!/usr/bin/env python3
# mydesk signaling server: Python stdlib equivalent of server.js.
# Protocol: client sends {"type":"register","deviceId":"..."} then
# {"type":"signal","from":"...","to":"...","data":{...}} forwarded as-is
# to the peer registered under "to". No media data passes through here.
import base64
import hashlib
import json
import os
import socket
import struct
import sys
import threading

# Port: argv[1] (used by the Windows autostart task) > PORT env > 8080.
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("PORT", "8080"))
GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

peers = {}  # deviceId -> Client
peers_lock = threading.Lock()


class Client:
    def __init__(self, conn):
        self.conn = conn
        self.device_id = None
        self.send_lock = threading.Lock()
        self.alive = True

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


def recv_exact(conn, n, buf):
    while len(buf) < n:
        chunk = conn.recv(65536)
        if not chunk:
            raise ConnectionError("closed")
        buf += chunk
    return buf[:n], buf[n:]


def handshake(conn):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            raise ConnectionError("closed during handshake")
        data += chunk
        if len(data) > 65536:
            raise ConnectionError("handshake too large")
    head, _, rest = data.partition(b"\r\n\r\n")
    key = None
    for line in head.decode("iso-8859-1").split("\r\n")[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            if name.strip().lower() == "sec-websocket-key":
                key = value.strip()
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
    return rest


def handle_message(client, text):
    try:
        msg = json.loads(text)
    except Exception:
        return
    if not isinstance(msg, dict):
        return
    if msg.get("type") == "register" and msg.get("deviceId"):
        client.device_id = str(msg["deviceId"])
        with peers_lock:
            peers[client.device_id] = client
        print(f"register {client.device_id} peers={list(peers)}", flush=True)
        try: client.send_text(json.dumps({"type":"registered","deviceId":client.device_id}))
        except Exception: pass
        return
    if msg.get("type") == "signal" and msg.get("to"):
        with peers_lock:
            target = peers.get(str(msg["to"]))
        print(f"signal {msg.get('from')} -> {msg.get('to')} kind={(msg.get('data') or {}).get('kind')} found={target is not None}", flush=True)
        if target is not None and target.alive:
            try:
                target.send_text(json.dumps(msg))
            except Exception:
                pass
        else:
            try: client.send_text(json.dumps({"type":"error","code":"peer_offline","to":str(msg.get("to"))}))
            except Exception: pass


def serve_client(conn):
    client = Client(conn)
    try:
        buf = handshake(conn)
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
                    handle_message(client, frag_data.decode("utf-8", "replace"))
                frag_opcode = None
                frag_data = bytearray()
    except Exception:
        pass
    finally:
        client.alive = False
        if client.device_id:
            with peers_lock:
                if peers.get(client.device_id) is client:
                    del peers[client.device_id]
        try:
            conn.close()
        except Exception:
            pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", PORT))
    srv.listen(64)
    print(f"mydesk signaling listening on ws://0.0.0.0:{PORT}", flush=True)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=serve_client, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
