// mydesk 参考信令服务器：只按设备号转发 JSON，不承载画面数据。
// 运行：node server.js（默认端口 8080，可用 PORT 环境变量改）
const { WebSocketServer } = require('ws');

const port = process.env.PORT || 8080;
const wss = new WebSocketServer({ port });
const peers = new Map(); // deviceId -> ws

wss.on('connection', (ws) => {
  let myId = null;
  ws.on('message', (raw) => {
    let msg;
    try {
      msg = JSON.parse(raw.toString());
    } catch {
      return;
    }
    if (msg.type === 'register' && msg.deviceId) {
      myId = String(msg.deviceId);
      peers.set(myId, ws);
      return;
    }
    if (msg.type === 'signal' && msg.to) {
      const target = peers.get(String(msg.to));
      if (target && target.readyState === target.OPEN) {
        target.send(JSON.stringify(msg));
      }
    }
  });
  ws.on('close', () => {
    if (myId && peers.get(myId) === ws) peers.delete(myId);
  });
});

console.log(`mydesk signaling listening on ws://0.0.0.0:${port}`);
