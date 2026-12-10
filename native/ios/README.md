# mydesk iOS 屏幕共享（ReplayKit 广播）接线说明

## 已由代码/脚本完成的部分

- Dart：`lib/services/screen_broadcast.dart`（通道 `mydesk/broadcast`），
  `PeerSession._startSharing` 在 iOS 上先拉起广播选择器，不可用时明示失败。
- 主 App：`BroadcastChannelHandler.swift` 实现通道两端
  （`startBroadcast` 呈现 RPSystemBroadcastPickerView 并预选本扩展；
  `isBroadcasting` 读 App Group 共享状态）。
- 扩展：`BroadcastUploadExtension/SampleHandler.swift`（生命周期 +
  App Group 状态回写 + 帧计数），含该 target 的 `Info.plist`
  （NSExtensionPointIdentifier = com.apple.broadcast-services-upload，
  RPBroadcastProcessModeSampleBuffer）与 entitlements。
- CI/本地：`flutter create --platforms=ios` 生成 `ios/` 后运行
  `python3 native/ios/inject_ios.py`，它把 handler 注入 Runner
  （含 project.pbxproj 的文件引用与 Sources），并把扩展源码复制到
  `ios/BroadcastUploadExtension/`。

## 还需要在 Xcode 里手工做一次（脚本不盲改 target 定义）

1. 打开 `ios/Runner.xcworkspace`，File → New → Target →
   Broadcast Upload Extension，名字填 `BroadcastUploadExtension`，
   bundle id 应为 `com.mydesk.mydesk.BroadcastUploadExtension`
   （与 BroadcastChannelHandler 里的预选值一致）。
   生成后用仓库复制过去的三个文件替换 target 自带文件：
   `SampleHandler.swift`、`Info.plist`、
   `BroadcastUploadExtension.entitlements`。
2. Runner target 与扩展 target 都开 App Groups capability，
   勾选同一个 group：`group.com.mydesk.mydesk`
   （参考 `native/ios/Runner.entitlements`）。
3. 真机或模拟器运行：被控端鉴权通过后应弹出系统广播面板，
   选中 mydesk 后扩展开始回调，`isBroadcasting` 应返回 true。

## 明确的未竟项

- 扩展进程把视频帧转发给主 App 的 flutter_webrtc 捕获器
  （App Group 共享内存或本地 socket 方案）尚未实现：
  `SampleHandler.processSampleBuffer` 已留接入点与 TODO。
  这一步必须在 Mac/Xcode + 真机上联调，当前广播能建立会话与状态，
  画面还不会进入 WebRTC 轨道——不要对外宣称 iOS 屏幕画面已通。
