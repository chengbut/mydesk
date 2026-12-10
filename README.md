# mydesk

四端 P2P 远程观看与远程操作：Windows / macOS / iOS / Android。
输入对方 9 位设备号 + 连接密码即可连接，画面走 WebRTC P2P，不经服务器。

当前版本 **0.2.0**。

## 架构

- **界面**：Flutter 一套代码四端（`lib/main.dart`）。
- **设备号**：首次启动生成 9 位数字并持久化（`lib/services/device_identity.dart`）。
- **密码**：只存 `sha256(密码:设备号)` 校验值；连接时被控端发一次性挑战码，
  主控端回哈希应答，明文密码不传输。密码至少 6 位；被控端连错递增延迟，
  5 次锁定 60 秒防爆破。
- **信令**：抽象层 `SignalingClient`，默认 WebSocket 实现，只按设备号转发
  offer/answer/ICE。参考服务器在 `signaling-server/`（Node 与 Python 两份
  等价实现），0.2.0 起带注册鉴权：服务器先下发一次性 nonce，客户端用
  本机信令密钥的认领值（sha256）做应答，**设备号被认领后别人抢注不了**；
  转发校验 from 与连接绑定；带限速、消息上限、`/health` 健康检查，
  以及可选 TLS（环境变量给证书路径即以 wss 启动）。认领值是密码等价物，
  请配合 wss 或 Tailscale 这类加密通道使用。
- **画面与控制**：WebRTC P2P（flutter_webrtc）。被控端密码校验通过后才
  `getDisplayMedia` 共享屏幕；鼠标/键盘事件走数据通道，归一化坐标
  （已按 Contain 黑边修正）。连接质量（延迟/码率/帧率/分辨率）实时显示，
  自适应码率可开；ICE 中断有宽限 + ICE restart，主控端失败自动重连一次。
- **连接确认与权限**：默认每次连接被控端弹窗确认（设置里可开无人值守）；
  被控端有显著会话状态与“一键结束对方连接”；连接历史可查谁何时连过。
  权限分级：允许控制（关=只看）/剪贴板/文件分别可控。
- **输入注入**：平台通道 `mydesk/input`（`lib/services/input_injector.dart`），
  协议支持 `modifiers` 组合键。Windows 用 SendInput
  （`native/windows/`，CI 生成平台目录后由 `inject.py` 注入 runner，
  修饰键按下/释放与主键同批发送，Ctrl+C/Alt+Tab/Win 组合可达）；
  Android 用无障碍服务（`native/android/`，由 `inject_android.py` 注入：
  AccessibilityService 手势/全局动作/文本输入，被控流程会检测未启用并
  引导打开设置，两端都会收到提示，不再静默点不动）；
  macOS 用 CGEvent（`native/macos/`，由 `inject_macos.py` 注入，
  需辅助功能权限，待 Mac 验证）；Linux 暂不支持注入（`native/linux/` 有说明）。
  注入失败原因会回传主控端显示。
- **iOS 屏幕共享**：ReplayKit 广播扩展在 `native/ios/`，主 App 通道
  `mydesk/broadcast`（`lib/services/screen_broadcast.dart`）由
  `inject_ios.py` 注入 Runner；扩展已能回写广播状态并把最新帧快照
  （JPEG）写入 App Group 供联调确认；**实时帧转发进 WebRTC 尚未接通**，
  扩展 target 需在 Xcode 建一次，帧转发待 Mac 联调（见 `native/ios/README.md`）。
- **文件与聊天**：文件传输走独立数据通道（分片 CRC + 整文件 SHA-256），
  远程页有发送入口，接收前弹窗确认，落盘到下载/文档目录的 `mydesk` 文件夹；
  会话聊天走 control 通道。剪贴板同步文本 + 图片帧（图片受 Flutter
  Clipboard API 限制，只做到传输与展示，不能写入系统剪贴板）。
- **中继**：设置页可填 TURN 地址/用户名/凭据（支持多个），打洞失败时兜底；
  不内置任何公共 TURN/信令服务器，需自备。
- **更新**：启动时查 GitHub Releases，有新版只提示不自动下载。

## 信令部署

P2P 也需要一个信令通道交换连接信息（只转发小 JSON，不碰画面）。

**默认用法（Tailscale，推荐给自己用）**：App 默认信令地址第一位就是
台式机的 Tailscale 地址（`ws://100.114.172.20:8080`），第二、三位是
局域网回退。Tailscale 虚拟 IP 不随物理网络变化——**换 WiFi、换地方、
家里局域网 IP 变化都不影响连接**，只要两端在同一个 tailnet 且台式机
上的信令服务器在跑。在台式机上部署：

```powershell
cd signaling-server
.\install-autostart.ps1   # 注册登录自启并启动 server.py（8080）
```

其他用法：

1. **局域网**：任意一台电脑跑参考服务器：
   ```bash
   cd signaling-server && npm install && npm start   # ws://0.0.0.0:8080
   # 或 python3 server.py 8080
   ```
2. **公网**：部署到任意小服务器，配证书走 wss：
   `MYDESK_TLS_CERT=... MYDESK_TLS_KEY=... node server.js`（Python 版同理），
   App 里把信令地址改成 `wss://你的域名:8080`。

健康检查：`GET http://服务器:8080/health`。

## 构建

GitHub Actions（`.github/workflows/build.yml`）：Windows / macOS / iOS /
Android / Android TV 五个 job，每个 job 先跑 `flutter analyze` 与
`flutter test` 再构建，产物在 artifact。
平台工程文件夹由 CI 用 `flutter create` 生成后，由各平台 inject 脚本
把 `native/` 的原生代码装进去。

## 限制（先说清）

- **iOS 不能被远程控制**（系统限制）：iOS 可观看/控制其他设备；
  本机屏幕广播的实时帧转发未接通（见上），App 内文案已如实标注。
- Android 被控需录屏授权 + 无障碍服务手动启用（App 内有引导按钮）；
  Android 组合键受系统限制无法真实合成（无障碍无按键注入通道）。
- Windows 锁屏 / UAC / 登录界面下普通进程 SendInput 会被系统拦截，
  锁屏后暂时不可控（无 Windows 服务模式）；Ctrl+Alt+Del 同理无法送达安全桌面。
- macOS 注入需辅助功能权限，且尚未在 Mac 上编译验证；Linux 无注入实现。
- 无 TURN 时严格 NAT 打洞可能失败；Tailscale 直连场景一般不需要 TURN。
- 会话录制、画面标注未做。
