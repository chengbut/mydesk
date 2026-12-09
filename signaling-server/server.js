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
      console.log('register',myId,[...peers.keys()]);
      ws.send(JSON.stringify({type:'registered',deviceId:myId}));
      return;
    }
    if (msg.type === 'signal' && msg.to) {
      const target = peers.get(String(msg.to));
      console.log('signal',msg.from,'->',msg.to,msg.data&&msg.data.kind,'found',!!target);
      if (target && target.readyState === target.OPEN) target.send(JSON.stringify(msg));
      else ws.send(JSON.stringify({type:'error',code:'peer_offline',to:String(msg.to)}));
    }
  });
  ws.on('close', () => {
    if (myId && peers.get(myId) === ws) peers.delete(myId);
  });
});

console.log(`mydesk signaling listening on ws://0.0.0.0:${port}`);
