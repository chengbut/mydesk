# mydesk 信令服务器（参考实现）

只按设备号转发 WebRTC 信令 JSON，不承载画面/控制数据。两份等价实现任选其一：

- Node：`npm install && node server.js`
- Python 3（仅标准库）：`python3 server.py [端口]`

端口：`PORT` 环境变量，默认 8080（Python 版可用第一个命令行参数指定，
Windows 自启脚本走这个参数）。

## 协议 v1

1. 连接建立后服务器立即下发
   `{"type":"auth_nonce","nonce":"<随机32位hex>"}`；nonce 单次使用、
   30 秒过期，每次 register 尝试后服务器再下发一枚新 nonce。
2. 客户端注册：
   `{"type":"register","deviceId":"...","v":1,"authClaim":"<sha256(设备信令密钥)>","authProof":"<sha256(authClaim + ':' + nonce)>"}`
   - 设备信令密钥即客户端的连接密码校验值，风格与
     `lib/services/device_identity.dart` 的挑战应答一致。
   - **TOFU 认领**：deviceId 首次带 authClaim 注册时服务器存下 authClaim；
     之后再注册该 deviceId 必须 authClaim 相同且 authProof 校验通过，
     否则回 `{"type":"error","code":"auth_failed"}` 并拒绝，
     已在线的旧连接不会被顶掉。只有带合法 proof 的新连接能顶替旧连接。
   - 旧客户端兼容：不带 authClaim 的 register 在设备未被认领时接受，
     但设备保持**未认领**状态（任何人之后仍可抢先认领），强烈建议升级。
   - 注意：authClaim 是密码等价物，服务器只存它本身（自建家庭服务器
     威胁模型）。**务必配合 wss 或 Tailscale 等加密通道使用**，不要在
     明文 ws 上跨不可信网络传输。
3. 转发：`{"type":"signal","from":"...","to":"...","data":{...}}`，
   服务器校验 `from` == 本连接已注册的 deviceId，不符丢弃并计数，
   回 `{"type":"error","code":"from_mismatch"}`；对方不在线回
   `{"type":"error","code":"peer_offline"}`。消息可带 `v:1`，服务器透传。
4. 心跳：`{"type":"ping"}` -> `{"type":"pong"}`。
5. 健康检查：同端口 `GET /health` ->
   `{"ok":true,"peers":<在线数>,"uptime":<秒>,"protocolVersion":1}`。

## TLS（wss）

同时设置两个环境变量即以 wss/https 启动；缺任一则明文 ws 并打印警告：

```
MYDESK_TLS_CERT=/path/to/cert.pem
MYDESK_TLS_KEY=/path/to/key.pem
```

## 限速与上限（环境变量可调）

| 变量 | 默认 | 含义 |
| --- | --- | --- |
| `MYDESK_MAX_MESSAGE_BYTES` | 65536 | 单条消息最大字节数，超限断开 |
| `MYDESK_RATE_LIMIT` | 100 | 每连接在窗口内最大消息数，超限回 `rate_limited` 并断开 |
| `MYDESK_RATE_WINDOW_MS` | 10000 | 限速窗口（毫秒） |
| `MYDESK_BAN_THRESHOLD` | 5 | 60 秒内注册鉴权失败多少次触发封禁（按来源 IP） |
| `MYDESK_BAN_MS` | 60000 | 封禁时长（毫秒），封禁期 register 回 `register_banned` |

## 冒烟测试

见 [SMOKE.md](SMOKE.md)（真实运行记录）。

## 云端部署（Altare）

公网部署必须开云端开关（路径前缀、强制认领、关 relay 画面帧、
认领持久化、信任代理 IP），设计与隔离红线见
[docs/cloud-signaling.md](../docs/cloud-signaling.md)；冒烟测试
`python3 test_cloud_smoke.py`（13 项）。Node 版未同步云端开关，
云端只用 Python 版。
