# 冒烟测试记录（SMOKE）

时间：2026-12-10。环境：本机 Linux，Node v24.22.1，Python 3.12.3。
测试脚本：Node WebSocket 客户端（用仓库 `ws` 依赖），同一脚本分别对
`server.js` 与 `server.py` 各跑一遍；TLS 与封禁另有专项小脚本。
以下为真实输出摘录，未通过的项不掩盖（本次无未通过项）。

## 主冒烟（14 项，两份实现均 14/14 PASS）

| # | 用例 | server.js | server.py |
| --- | --- | --- | --- |
| 1 | `GET /health` 返回 `{ok,peers,uptime,protocolVersion:1}` | PASS `{"ok":true,"peers":0,"uptime":0,"protocolVersion":1}` | PASS `{"ok": true, "peers": 0, "uptime": 1, "protocolVersion": 1}` |
| 2 | 连接后立即收到 `auth_nonce`（32 位 hex） | PASS | PASS |
| 3 | 正常注册（TOFU 带 authClaim+authProof）设备 A | PASS `registered` | PASS |
| 4 | 正常注册设备 B | PASS | PASS |
| 5 | 转发 A->B 成功，`from` 与 `data.kind=offer` 原样到达，`v:1` 透传 | PASS | PASS |
| 6 | 抢号：用错误密钥注册已被认领的 A | PASS 回 `auth_failed` | PASS 回 `auth_failed` |
| 7 | 抢号后原 A 未被顶掉（B->A 信令仍到达） | PASS | PASS |
| 8 | from 冒充：B 以 `from=A` 发信令 | PASS 回 `from_mismatch` | PASS 回 `from_mismatch` |
| 9 | 冒充信令未被投递 | PASS | PASS |
| 10 | 旧客户端兼容：不带 authClaim 注册未认领设备 | PASS `registered` | PASS |
| 11 | 旧客户端注册后设备保持未认领（断开后他人可 TOFU 认领成功） | PASS | PASS |
| 12 | 限速：突发 160 条 ping（上限 100/10s） | PASS 回 `rate_limited` 并断开 | PASS 连接被断开（`rate_limited` 帧未及读到，连接已关） |
| 13 | 合法机主断线后用正确 proof 重新注册已被认领的设备 | PASS `registered` | PASS |
| 14 | 测试后 `/health` 仍可达，peers=3 | PASS | PASS |

## TLS 专项（自签证书，客户端关闭证书校验）

- server.js：`MYDESK_TLS_CERT/MYDESK_TLS_KEY` 启动后日志
  `listening on wss://0.0.0.0:18082`；`https GET /health` 200；
  wss 连接收到 `auth_nonce`。PASS
- server.py：同上（端口 18083）。PASS
- 两份实现未设置证书时均打印明文警告：
  `WARNING: MYDESK_TLS_CERT/MYDESK_TLS_KEY not set; serving PLAINTEXT ws. authClaim is a password equivalent - use wss or an encrypted tunnel (e.g. Tailscale).`

## 封禁专项

- 机主注册设备后，同 IP 连续 5 次错误密钥抢号均回 `auth_failed`；
  第 6 次即使是合法机主也回 `register_banned`（默认封禁 60 秒，按 IP 计数）。
  server.js 与 server.py 结果一致。PASS

## 备注

- 旧客户端（不带 authClaim）兼容是**有意保留的不安全通道**：这类设备
  处于未认领状态，可被任何人事后抢先认领。新客户端应始终带
  authClaim/authProof，并走 wss 或 Tailscale 加密通道。
- authClaim 是密码等价物，服务器只存它本身（TOFU 记录），不存明文密码；
  泄露 authClaim 即可冒充该设备，故传输与部署必须加密。
- 认领记录只存内存：服务器重启后所有设备回到未认领状态，客户端下次
  注册会重新 TOFU 认领。这是参考实现的已知取舍。
