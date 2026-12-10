# mydesk macOS 输入注入（CGEvent）接线说明

## 已由代码/脚本完成的部分

- Dart：`lib/services/input_injector.dart`（通道 `mydesk/input`，方法
  `inject`），协议与 Windows（SendInput）/Android（无障碍服务）完全一致：
  鼠标 `move/down/up/click/wheel`（归一化坐标、button、deltaX/deltaY），
  键盘 `down/up/press`（key 键名 / vk Windows 虚拟键码 / text 文本，
  以及 `modifiers` 修饰键列表），文本 `kind: 'text'` 按 Unicode 输入。
- 主 App：`InputChannelHandler.swift` 用 CGEvent 实现注入
  （`CGEvent(mouseEventSource:...)` 鼠标事件、
  `CGEvent(keyboardEventSource:...)` 键盘事件、
  `CGEvent(scrollWheelEvent2Source:...)` 滚轮、文本走
  `keyboardSetUnicodeString` 逐 UTF-16 码元输入），事件投递到
  `.cghidEventTap`；修饰键由事件的 `flags` 承载。
  vk（Windows 虚拟键码）与键名都映射到 macOS ANSI 键码；
  坐标以主显示器（CGMainDisplayID）为基准。
- CI/本地：`flutter create --platforms=macos` 生成 `macos/` 后运行
  `python3 native/macos/inject_macos.py`，它把 handler 复制进
  `macos/Runner/`、补 `project.pbxproj`（文件引用 + Sources），并在
  `MainFlutterWindow.swift` 的 `RegisterGeneratedPlugins(...)` 之后
  注册通道。脚本幂等，锚点缺失时报错退出（不静默漏注入）。

## 运行时前置条件：辅助功能权限（Accessibility）

macOS 上向其他 App 注入合成事件必须有辅助功能权限，未授权时系统会
直接丢弃 CGEvent（键盘事件尤其严格）。被控端首次使用前：

1. 打开「系统设置 → 隐私与安全性 → 辅助功能」；
2. 把 mydesk 加入列表并打开开关（列表里没有时点 `+` 添加
   mydesk.app）；
3. 重启 mydesk 后生效。

代码里的行为：handler 每次 inject 失败时会用 `AXIsProcessTrusted()`
区分原因，未授权回 error `accessibility_not_granted`，Dart 端按既有
约定静默吞掉 PlatformException（不打断观看会话）——所以「能看不能控」
且无任何提示时，先查这个权限。另外，合成事件只能注入到权限不高于
本进程的窗口；目标窗口是管理员/系统进程时同样会被系统拦截。

说明：Dart 端的 `isAccessibilityEnabled` /
`openAccessibilitySettings` 是 Android 专用语义，macOS 端按约定
不实现这两个方法（与 Windows 插件一致），不会自动弹窗引导授权；
如需引导，后续可在 Dart 端针对 macOS 调
`AXIsProcessTrustedWithOptions(prompt)` 方案再议，本次未做。

## 待 Mac 验证（重要，未验证前不要宣称 macOS 远控已通）

开发机是 Linux，本目录代码**没有经过 Xcode 编译、没有在真机 Mac
上跑过**。首次在 Mac（或 macOS CI）上必须逐项核对：

1. `flutter create --platforms=macos` 生成的模板与注入脚本锚点是否
   对得上：`MainFlutterWindow.swift` 里仍是
   `RegisterGeneratedPlugins(registry: flutterViewController)`、
   pbxproj 里 Runner 组的 `MainFlutterWindow.swift` 子项与 Sources
   阶段条目格式未变。若新模板改成隐式引擎 AppDelegate（iOS 已如此），
   脚本会报错退出，届时改从 AppDelegate 注册（参考
   `native/ios/inject_ios.py` 的 AppDelegate 补法）。
2. Swift 编译：`InputChannelHandler.swift` 的 CGEvent API 用法
   （`CGEvent(scrollWheelEvent2Source:units:wheelCount:...)`、
   `keyboardSetUnicodeString` 等）在当前 Xcode/SDK 下能否一次通过。
3. 授权后实测：点击/拖动/滚轮方向（line 单位正值向上滚、与
   「自然滚动」设置是否互相影响）、修饰键组合（如 Cmd+C）、
   修饰键单独 down/up（本实现用普通键盘事件 + flags 近似真实
   flagsChanged，个别 App 可能不认）、文本输入的代理对字符（emoji）。
4. 多显示器：当前只映射主显示器，副屏坐标会落到主屏范围内，
   属已知限制。
5. 沙盒：Flutter macOS 模板默认开 App Sandbox。CGEvent 投递在沙盒
   下的行为需实测确认；若被沙盒拦截，需要在 Runner 的 entitlements
   里关沙盒或改走非沙盒分发，这一步只能在 Mac 上定。

## CI

`.github/workflows/build.yml` 的 macos job 已启用：生成平台目录 →
`inject_macos.py` → `flutter pub get` → `flutter analyze` →
`flutter test` → build → 打 dmg。首次 CI 跑 macos job 即是上面
第 1、2 项的验证机会，失败先看 inject 脚本的锚点报错。
