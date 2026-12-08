# mydesk

四端 P2P 远程观看与远程操作：Windows / macOS / iOS / Android。
输入对方 9 位设备号 + 连接密码即可连接，画面走 WebRTC P2P，不经服务器。

## 架构

- **界面**：Flutter 一套代码四端（`lib/main.dart`）。
- **设备号**：首次启动生成 9 位数字并持久化（`lib/services/device_identity.dart`）。
- **密码**：只存 `sha256(密码:设备号)` 校验值；连接时被控端发一次性挑战码，
  主控端回哈希应答，明文密码不传输。
- **信令**：抽象层 `SignalingClient`，默认 WebSocket 实现，只按设备号转发
  offer/answer/ICE。参考服务器在 `signaling-server/`。
- **画面与控制**：WebRTC P2P（flutter_webrtc）。被控端密码校验通过后才
  `getDisplayMedia` 共享屏幕；鼠标/键盘事件走数据通道，归一化坐标。
- **输入注入**：平台通道 `mydesk/input`（`lib/services/input_injector.dart`），
  原生层待接入：Windows SendInput / macOS CGEvent / Android 无障碍服务。
- **中继**：`PeerSession` 预留 TURN 配置位，打洞失败时填入即可。

## 信令部署

P2P 也需要一个信令通道交换连接信息（只转发小 JSON，不碰画面）。
两种用法：

1. **局域网**：任意一台电脑跑参考服务器，两端信令地址填它的局域网 IP：
   ```bash
   cd signaling-server && npm install && npm start   # ws://0.0.0.0:8080
   ```
   App 高级设置填 `ws://192.168.x.x:8080`。
2. **公网**：把参考服务器部署到任意小服务器/免费容器，App 填 `wss://你的域名`。
   设备号在该信令服务内唯一即可；如需防抢号，后续加注册签名。

手动 IP 兜底：同局域网时信令地址直接填对方电脑 IP 上的信令服务即可，
不需要 mDNS；mDNS 自动发现列入后续。

## 构建

GitHub Actions（`.github/workflows/build.yml`）四端并行：
Windows exe 目录、macOS dmg、iOS 未签名 ipa、Android apk，产物在 artifact。
平台工程文件夹由 CI 用 `flutter create` 生成后回填本仓库的 `lib/` 与 `pubspec.yaml`。
本地有 Flutter 时可直接 `flutter create --platforms=windows,macos,ios,android .` 后构建。

## 限制（先说清）

- **iOS 不能被远程控制**（系统限制）：iOS 可观看/控制其他设备，
  共享本机屏幕需 ReplayKit 广播扩展，MVP 未接入，界面已明示。
- Android 被控需录屏授权 + 无障碍服务注入，MVP 为说明桩。
- 桌面端输入注入原生层未接入，MVP 可观看、事件已送达被控端。
- 无 TURN 时，严格 NAT 环境打洞可能失败，界面会提示需要中继。
- 设备号未做全局注册防重，依赖信令服务范围唯一。
