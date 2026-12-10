# mydesk v0.2.0

P2P 远程观看与控制的大版本更新：审计发现的 P0/P1/P2 缺口全部补齐。

## 怎么用（Tailscale 路线）

- 信令服务器跑在家里 Windows 台式机上（`signaling-server/install-autostart.ps1`
  一次安装、登录自启），App 默认信令地址第一位就是台式机的 Tailscale
  地址，之后依次回退局域网地址。
- **换 WiFi、换地方、家里局域网 IP 变化都不影响**：Tailscale 虚拟地址
  不变，只要两端在同一个 tailnet 里就能连。
- 没有公共信令/TURN 服务器：严格 NAT 场景可在设置里填自己的 TURN。

## 本版新功能

### 安全
- 信令注册鉴权：服务器下发一次性 nonce，设备用本机信令密钥认领设备号，
  别人抢注不了；转发校验 from 绑定；限速、消息上限、注册封禁；
  可选 wss（TLS），健康检查 `/health`。
- 被控端连接确认弹窗（可开无人值守），被控端一键结束连接，连接历史可查。
- 密码至少 6 位；连错递增延迟，5 次锁定 60 秒。
- 权限分级：允许控制（关=只看）/剪贴板/文件分别开关。

### 连接与画面
- TURN/STUN 设置入口接通（多地址），Tailscale 优先的默认信令配置。
- ICE 中断宽限 + ICE restart，主控端失败自动重连一次；挂断信令通知对方。
- 连接质量实时显示（延迟/码率/帧率/分辨率），自适应码率。
- Contain 黑边坐标修正；多显示器选源；系统声音可选开关；
  缩放/触控板/双指滚动/隐藏底栏。

### 控制与协作
- 物理键盘透传 + 组合键（Ctrl+C、Alt+Tab、Win+D、F1–F12 等）。
- 文件传输发送入口 + 接收确认，落盘到下载/文档的 mydesk 文件夹。
- 会话聊天；设备改名/搜索/在线状态探测；剪贴板文本+图片帧同步。
- Android 无障碍未启用时两端明确提示 + 一键打开设置；注入失败回传原因。

### 平台与工程
- macOS CGEvent 输入注入（需辅助功能权限）；Linux 明示暂不支持注入。
- iOS 广播扩展最新帧快照桥接（联调用）。
- CI 启用 Android/macOS，每个 job 先 analyze+test；Dart 测试 13 个全过。
- 启动检查新版本（只提示不自动下载）。

## 验证程度（如实说）

- Dart：`flutter analyze` 0 error；`flutter test` 13/13 通过。
- 信令服务器：Node 与 Python 两份实现各跑同一套冒烟 14/14 通过
  （含抢号被拒、from 冒充被拒、限速、TLS、封禁），见
  `signaling-server/SMOKE.md`。
- 原生代码（Windows C++ / Android Kotlin / iOS·macOS Swift）本机无对应
  工具链，靠本仓库 CI 编译验证；构建产物在 Actions 页面下载：
  https://github.com/chengbut/mydesk/actions

## 已知限制

- iOS 不能被远程控制（系统限制）；iOS 本机屏幕广播的实时帧转发
  尚未接通，扩展 target 需在 Xcode 建一次，帧转发待 Mac 联调。
- Windows 锁屏/UAC/登录界面下普通注入会被拦截，锁屏后暂时不可控；
  Ctrl+Alt+Del 无法送达安全桌面（系统限制）。
- Android 被控需录屏授权 + 手动启用无障碍；Android 组合键受系统
  限制无法真实合成。macOS 注入需辅助功能权限，待真机验证。
- 会话录制、画面标注未做。
