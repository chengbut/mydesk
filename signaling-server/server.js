// mydesk 参考信令服务器（Node 版）：只按设备号转发 JSON，不承载画面数据。
// 运行：node server.js（默认端口 8080，可用 PORT 环境变量改）
// 与 server.py 协议等价，两份实现必须同步修改。
//
// 协议 v1（与 Dart 客户端 lib/services/signaling.dart / device_identity.dart 对齐）：
// - 连接建立后服务器立即下发 {"type":"auth_nonce","nonce":"<随机32位hex>"}，
//   nonce 单次使用、30 秒过期；每次 register 尝试后服务器再下发一枚新 nonce。
// - 注册 {"type":"register","deviceId":"...","v":1,
//         "authClaim":"<sha256(设备信令密钥)>",
//         "authProof":"<sha256(authClaim + ':' + nonce)>"}
//   服务器逻辑（TOFU）：
//   * deviceId 未被认领：带合法 authClaim 则存下认领并注册成功；
//     没带 authClaim（旧客户端）也接受，但设备保持未认领状态。
//   * deviceId 已被认领：必须 authClaim 与已存值相同且 authProof ==
//     sha256(已存 authClaim + ':' + nonce)，否则回
//     {"type":"error","code":"auth_failed"} 并拒绝注册，不得覆盖现有连接。
//   * 已在线的同一 deviceId：只有合法 proof 的新连接才能顶替旧连接。
//   注意：authClaim 是密码等价物，服务器只存它本身（自建家庭服务器威胁
//   模型）；务必配合 wss（见下 MYDESK_TLS_*）或 Tailscale 等加密通道使用。
// - 转发 {"type":"signal","from":"...","to":"...","data":{...}}：
//   服务器校验 from == 本连接已注册的 deviceId，不符丢弃并计数，
//   回 {"type":"error","code":"from_mismatch"} 给发送方。
// - 健康检查：同端口 HTTP GET /health ->
//   {"ok":true,"peers":<n>,"uptime":<秒>,"protocolVersion":1}
// - TLS：环境变量 MYDESK_TLS_CERT 与 MYDESK_TLS_KEY 同时设置时以
//   wss/https 启动；否则明文 ws/http 并打印明确警告。
// - 限速/上限（可用环境变量调）：单条消息 MYDESK_MAX_MESSAGE_BYTES
//   （默认 65536）字节；每连接 MYDESK_RATE_LIMIT（默认 100）条 /
//   MYDESK_RATE_WINDOW_MS（默认 10000）毫秒，超限回 rate_limited 并断开；
//   注册鉴权失败按来源 IP 计数，60 秒内失败 MYDESK_BAN_THRESHOLD
//   （默认 5）次 -> 封禁 MYDESK_BAN_MS（默认 60000）毫秒。
const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const https = require('https');
const { WebSocketServer } = require('ws');

const PROTOCOL_VERSION = 1;
const port = process.env.PORT || 8080;
const MAX_MESSAGE_BYTES = parseInt(process.env.MYDESK_MAX_MESSAGE_BYTES || '786432', 10);
const MAX_SIGNAL_BYTES = 65536;
const RELAY_RATE_LIMIT = parseInt(process.env.MYDESK_RELAY_RATE_LIMIT || '240', 10);
const RELAY_MAX_JPEG_CHARS = 700000;
const RATE_LIMIT = parseInt(process.env.MYDESK_RATE_LIMIT || '100', 10);
const RATE_WINDOW_MS = parseInt(process.env.MYDESK_RATE_WINDOW_MS || '10000', 10);
const NONCE_TTL_MS = 30000;
const FAIL_WINDOW_MS = 60000;
const BAN_THRESHOLD = parseInt(process.env.MYDESK_BAN_THRESHOLD || '5', 10);
const BAN_MS = parseInt(process.env.MYDESK_BAN_MS || '60000', 10);
const startedAt = Date.now();

const peers = new Map(); // deviceId -> ws
const claims = new Map(); // deviceId -> authClaim（TOFU 认领记录）
const failures = new Map(); // ip -> {count, windowStart, bannedUntil}
const stats = { authFailed: 0, fromMismatch: 0, rateLimited: 0 };

function sha256hex(s) {
  return crypto.createHash('sha256').update(s, 'utf8').digest('hex');
}

function safeEqual(a, b) {
  const ba = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  return ba.length === bb.length && crypto.timingSafeEqual(ba, bb);
}

function isBanned(ip) {
  const f = failures.get(ip);
  return !!(f && f.bannedUntil > Date.now());
}

function noteAuthFailure(ip) {
  const now = Date.now();
  let f = failures.get(ip);
  if (!f || now - f.windowStart > FAIL_WINDOW_MS) {
    f = { count: 0, windowStart: now, bannedUntil: 0 };
    failures.set(ip, f);
  }
  f.count += 1;
  stats.authFailed += 1;
  if (f.count >= BAN_THRESHOLD) f.bannedUntil = now + BAN_MS;
}

function healthJson() {
  return {
    ok: true,
    peers: peers.size,
    uptime: Math.floor((Date.now() - startedAt) / 1000),
    protocolVersion: PROTOCOL_VERSION,
  };
}

function requestHandler(req, res) {
  const path = (req.url || '').split('?')[0];
  if (req.method === 'GET' && path === '/health') {
    const body = JSON.stringify(healthJson());
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(body);
    return;
  }
  res.writeHead(404, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ ok: false, error: 'not_found' }));
}

const tlsCert = process.env.MYDESK_TLS_CERT;
const tlsKey = process.env.MYDESK_TLS_KEY;
let server;
let scheme;
if (tlsCert && tlsKey) {
  server = https.createServer(
    { cert: fs.readFileSync(tlsCert), key: fs.readFileSync(tlsKey) },
    requestHandler,
  );
  scheme = 'wss';
} else {
  server = http.createServer(requestHandler);
  scheme = 'ws';
  console.warn(
    'WARNING: MYDESK_TLS_CERT/MYDESK_TLS_KEY not set; serving PLAINTEXT ws. ' +
      'authClaim is a password equivalent - use wss or an encrypted tunnel (e.g. Tailscale).',
  );
}

const wss = new WebSocketServer({ server, maxPayload: MAX_MESSAGE_BYTES });

wss.on('connection', (ws, req) => {
  const ip = (req.socket && req.socket.remoteAddress) || 'unknown';
  let myId = null;
  let nonce = null;
  let nonceExpiresAt = 0;
  let msgTimes = [];
  let relayMsgTimes = [];

  const sendJson = (obj) => {
    try {
      ws.send(JSON.stringify(obj));
    } catch {}
  };
  const sendNonce = () => {
    nonce = crypto.randomBytes(16).toString('hex'); // 32 hex chars
    nonceExpiresAt = Date.now() + NONCE_TTL_MS;
    sendJson({ type: 'auth_nonce', nonce });
  };
  // nonce 单次使用：任何一次 register 尝试都先取走并作废当前 nonce。
  const takeNonce = () => {
    const n = nonce;
    const exp = nonceExpiresAt;
    nonce = null;
    nonceExpiresAt = 0;
    return n && Date.now() <= exp ? n : null;
  };

  sendNonce();

  ws.on('message', (raw) => {
    if (raw.length > MAX_MESSAGE_BYTES) {
      sendJson({ type: 'error', code: 'message_too_large' });
      try {
        ws.close(1009, 'message_too_large');
      } catch {}
      return;
    }
    let msg;
    try {
      msg = JSON.parse(raw.toString());
    } catch {
      return;
    }
    if (!msg || typeof msg !== 'object') return;
    // 中继帧单独限速桶；其它消息保持原 64KiB + 限速防刷。
    const now = Date.now();
    const isRelayFrame =
      msg.type === 'signal' && msg.data && msg.data.kind === 'relay_frame';
    if (isRelayFrame) {
      const jpeg = msg.data.jpeg;
      if (typeof jpeg !== 'string' || jpeg.length > RELAY_MAX_JPEG_CHARS) {
        sendJson({ type: 'error', code: 'message_too_large' });
        return;
      }
      relayMsgTimes = relayMsgTimes.filter((t) => now - t < RATE_WINDOW_MS);
      relayMsgTimes.push(now);
      if (relayMsgTimes.length > RELAY_RATE_LIMIT) {
        stats.rateLimited += 1;
        sendJson({ type: 'error', code: 'rate_limited' });
        try {
          ws.close(1008, 'rate_limited');
        } catch {}
        return;
      }
    } else {
      if (raw.length > MAX_SIGNAL_BYTES) {
        sendJson({ type: 'error', code: 'message_too_large' });
        return;
      }
      msgTimes = msgTimes.filter((t) => now - t < RATE_WINDOW_MS);
      msgTimes.push(now);
      if (msgTimes.length > RATE_LIMIT) {
        stats.rateLimited += 1;
        sendJson({ type: 'error', code: 'rate_limited' });
        try {
          ws.close(1008, 'rate_limited');
        } catch {}
        return;
      }
    }

    if (msg.type === 'ping') {
      sendJson({ type: 'pong' });
      return;
    }

    if (msg.type === 'register') {
      const usedNonce = takeNonce();
      const fail = (code) => {
        if (code === 'auth_failed') noteAuthFailure(ip);
        sendJson({ type: 'error', code });
        sendNonce();
      };
      if (isBanned(ip)) {
        sendJson({ type: 'error', code: 'register_banned' });
        sendNonce();
        return;
      }
      const deviceId = msg.deviceId ? String(msg.deviceId) : '';
      if (!deviceId || deviceId.length > 64) {
        fail('bad_device_id');
        return;
      }
      const hasClaim = typeof msg.authClaim === 'string' && msg.authClaim.length > 0;
      const hasProof = typeof msg.authProof === 'string' && msg.authProof.length > 0;
      const claim = hasClaim ? msg.authClaim.toLowerCase() : null;
      if (hasClaim && !/^[0-9a-f]{64}$/.test(claim)) {
        fail('auth_failed');
        return;
      }
      const stored = claims.get(deviceId);
      const online = peers.get(deviceId);
      const onlineOther = online && online !== ws;

      if (stored) {
        // 已认领：必须证明持有原 verifier 对应的信令密钥。
        if (!hasClaim || !hasProof || !usedNonce) {
          fail('auth_failed');
          return;
        }
        if (!safeEqual(claim, stored)) {
          fail('auth_failed');
          return;
        }
        if (!safeEqual(msg.authProof.toLowerCase(), sha256hex(stored + ':' + usedNonce))) {
          fail('auth_failed');
          return;
        }
        // 合法 proof：允许顶替旧连接。
        if (onlineOther) {
          try {
            online.close(1000, 'replaced');
          } catch {}
        }
      } else {
        // 未认领：不得被无凭据的新连接顶掉现有在线连接。
        if (onlineOther) {
          sendJson({ type: 'error', code: 'device_in_use' });
          sendNonce();
          return;
        }
        if (hasClaim) {
          // TOFU 认领：带了 proof 就必须与所声称的 claim 对得上。
          if (hasProof) {
            if (!usedNonce || !safeEqual(msg.authProof.toLowerCase(), sha256hex(claim + ':' + usedNonce))) {
              fail('auth_failed');
              return;
            }
          }
          claims.set(deviceId, claim);
        }
        // 没带 authClaim：兼容旧客户端，接受但保持未认领状态。
      }

      if (myId && myId !== deviceId && peers.get(myId) === ws) peers.delete(myId);
      myId = deviceId;
      peers.set(myId, ws);
      console.log('register', myId, [...peers.keys()]);
      sendJson({ type: 'registered', deviceId: myId, v: PROTOCOL_VERSION });
      // Do NOT send a fresh nonce after success: 0.2.0 clients re-register
      // on every auth_nonce, looping until rate_limited. Nonces are only
      // issued on connect and after a failed register (for the retry).
      return;
    }

    if (msg.type === 'signal' && msg.to) {
      // from 绑定：只能以自己注册的设备号发信令。
      if (!myId || String(msg.from) !== myId) {
        stats.fromMismatch += 1;
        sendJson({ type: 'error', code: 'from_mismatch' });
        return;
      }
      const target = peers.get(String(msg.to));
      console.log('signal', msg.from, '->', msg.to, msg.data && msg.data.kind, 'found', !!target);
      if (target && target.readyState === target.OPEN) target.send(JSON.stringify(msg));
      else sendJson({ type: 'error', code: 'peer_offline', to: String(msg.to) });
    }
  });
  ws.on('close', () => {
    if (myId && peers.get(myId) === ws) peers.delete(myId);
  });
  ws.on('error', () => {});
});

server.listen(port, () => {
  console.log(`mydesk signaling listening on ${scheme}://0.0.0.0:${port} (health: /health, protocol v${PROTOCOL_VERSION})`);
});
