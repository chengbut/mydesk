# mydesk 云端信令（Altare）部署设计

三层混合连接的第二层：云端信令只牵线（设备注册 + SDP/ICE 转发），
不传画面；打洞失败的画面中继走 TURN（第三层），不走信令。

## 现有实现评估（2026-12-26）

`signaling-server/server.py`（Python 纯标准库）可直接上 Altare：
单端口同时服务 HTTP `/health` 与 WebSocket（`PORT` 环境变量），
已有 TOFU 防抢号（authClaim+nonce proof）、from 绑定、限速
（100 条/10 秒/连接）、鉴权失败按 IP 封禁、消息大小上限。
客户端 `lib/services/signaling.dart` 协议 v1 与之匹配，心跳 25 秒
（服务器 socket 超时 90 秒，够用），断线指数退避自动重连重注册。

上公网前缺的四项已补齐（全部环境变量开关，默认保持局域网行为）：

| 变量 | 云端取值 | 作用 |
| --- | --- | --- |
| `MYDESK_WS_PATH` | `/mydesk-signaling/ws` | WS 只接受此前缀路径，其余 404；健康检查随之变为 `/mydesk-signaling/health` |
| `MYDESK_REQUIRE_CLAIM` | `1` | 拒绝旧客户端裸注册（公网下裸注册=可抢号） |
| `MYDESK_ALLOW_RELAY_FRAMES` | `0` | 拒绝 `relay_frame` 画面帧，云端只牵线不传画面 |
| `MYDESK_CLAIMS_PATH` | 应用目录下独立文件，如 `mydesk-claims.json` | TOFU 认领持久化（原子写、0600），重启后不回到可抢注状态 |
| `MYDESK_TRUST_PROXY` | `1` | 从 `X-Forwarded-For` 取真实 IP，否则封禁会误伤代理后所有人 |
| `MYDESK_MAX_CONNECTIONS` | `256`（默认） | 并发连接上限（线程/连接） |
| `MYDESK_LOG_PATH` | 空字符串 | 只打 stdout，不在应用目录写日志文件 |

注：`server.js`（Node 版）未同步这些开关，云端只用 Python 版；
Node 版继续作局域网参考实现。

## 与绿果的隔离（红线）

- 信令挂在现有 Altare 应用 `lvguo-sync` 旁，路径前缀
  `/mydesk-signaling/`，与绿果接口路径不重叠。
- **绝不读写绿果的 `data.json` / `.admin_key`**；mydesk 自己的状态
  只有一个认领文件 `mydesk-claims.json`（独立文件名、独立读写）。
- 内存状态（在线 peers、封禁表）与绿果完全分开，互不影响；
  信令挂掉不影响绿果同步，反之亦然（同进程时仅共享进程存活）。

## 两种挂载方式（部署时二选一，待 Altare 实际形态确认）

1. **同进程挂载（首选，零新应用槽）**：lvguo-sync 的 HTTP 服务器
   读到请求头后，若路径在 `/mydesk-signaling/` 前缀下，把原始
   socket 交给 `server.py` 的 `handle_http_upgrade(conn, ip, head)`，
   它返回 True 表示已接管（WS 升级或健康检查），False 表示宿主
   自己处理。部署包里新增独立文件 `mydesk_signaling.py`
   （即本目录 `server.py` 副本），宿主只加几行分发，不改绿果逻辑。
   前提：宿主是能拿到原始 socket 的 Python HTTP 服务，且 Altare
   前置代理支持 WebSocket Upgrade 透传——**部署前必须实测**。
2. **独立应用**：若 Altare 代理不支持 WS 透传或宿主拿不到原始
   socket，则需第二个应用槽单独跑 `server.py`（`PORT` 由平台注入，
   TLS 由平台域名终止，进程内明文 ws 即可，但 authClaim 是密码
   等价物，平台到进程这一段必须在可信内网）。

客户端地址随之变为
`wss://lvguo-sync.go.altare.global/mydesk-signaling/ws`
（域名以 Altare 实际分配为准），作为三层混合的第二层信令地址，
排在局域网/Tailscale 直连之后；客户端改造不在本段范围。

## 健康检查与冒烟

- `GET /mydesk-signaling/health` →
  `{"ok":true,"service":"mydesk-signaling","requireClaim":true,
  "relayFrames":false,"peers":n,"uptime":s,"protocolVersion":1,...}`
- 本地冒烟：`python3 signaling-server/test_cloud_smoke.py`
  （13 项：前缀健康检查、错路径 404、带认领注册、裸注册拒绝、
  信令转发、relay_frame 拒绝、抢号拒绝、认领持久化与重启恢复）。

## 部署还差什么（未做，勿误报已上线）

1. Altare 实测：WS Upgrade 能否透传到 lvguo-sync 进程、宿主能否
   拿到原始 socket、应用目录是否可写且重启后文件保留
   （认领文件放哪）、`X-Forwarded-For` 是否可信。
2. 部署包组装与上传（新增 `mydesk_signaling.py` + 宿主分发几行），
   部署前后核对绿果 `data.json` 条数不变、`/health` 正常。
3. 客户端（lib/）把云端 wss 地址加入信令地址链并做三层自动选择；
   TURN（Cloudflare）开通与用量告警另段处理。
4. authClaim 仍是密码等价物且服务器存原文（协议 v1 取舍）；
   认领文件权限 0600 + 全程 wss 是当前底线，协议 v2 再改
   非对称挑战。
