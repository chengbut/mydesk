# mydesk Linux 输入注入：暂不支持（明示）

## 现状

**Linux 端没有输入注入实现。** `mydesk/input` 通道在 Linux 上无人
注册，Dart 端（`lib/services/input_injector.dart`）会收到
MissingPluginException 并按设计静默忽略——即 Linux 被控端**能看
（屏幕共享若已接通）但不能被远控操作**。这是已知、明示的限制，
不是 bug 漏报。

## 为什么没做

Linux 桌面没有统一的合成输入通道，要做得对至少要分两条路：

- **X11**：`XTestFakeInput`（libXtst）相对直接，坐标/按键语义与
  Windows SendInput 接近，是成本最低的第一步。
- **Wayland**：合成输入被合成器安全模型默认禁止，正规路线是
  RemoteDesktop portal（xdg-desktop-portal + libei），需要用户在
  弹窗里授权，且各发行版/合成器支持程度不一；退路是
  `/dev/uinput` 虚拟设备（需要 root 或 udev 规则放权，且 Wayland
  下光标位置仍受合成器控制）。

当前优先级在 Windows/macOS/Android，Linux 用户量未明，先不写一个
只在 X11 能跑、却让人误以为 Wayland 也通的半成品。

## 将来要做时的注入骨架说明（未实现）

按仓库既有模式（Windows/Android/iOS/macOS 都如此）：

1. 在本目录放插件源码，例如基于 GTK runner 的
   `input_injector_plugin.cc`（注册 `mydesk/input` 通道、方法
   `inject`，事件协议与 `lib/services/input_injector.dart` 注释一致），
   X11 路径用 XTest，Wayland 路径检测到非 X11 会话时明确回 error。
2. 放 `inject_linux.py`：CI 用 `flutter create --platforms=linux`
   生成 `linux/` 后运行，把插件源码复制进 `linux/runner/`，在
   `my_application.cc` 的 `RegisterPlugins` 之后注册，并把源文件
   加进 `linux/runner/CMakeLists.txt`；幂等，锚点缺失报错退出。
   本目录的 `inject_linux.py` 目前只是占位骨架，运行即报错退出，
   防止被误接进 CI 后静默「成功」。
3. `.github/workflows/build.yml` 增加 linux job（生成 → 注入 →
   pub get → analyze/test → build），并在本 README 更新支持范围。

## 验证标准（将来实现时）

- X11 桌面实测 click/drag/wheel/key/text/modifiers 全通；
- Wayland 会话下明确报错或走通 portal 授权流程，不许静默假成功。
