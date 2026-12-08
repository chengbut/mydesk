import 'dart:convert';

import 'package:flutter/services.dart';

/// 把远端鼠标/键盘事件注入本机。
/// 通过平台通道交给原生层：Windows 用 SendInput（native/windows/，
/// CI 生成 windows/ 后由 inject.py 注入 runner），macOS 用 CGEvent，
/// Android 用无障碍服务。原生实现未接入时静默忽略，不影响观看。
///
/// 事件协议（主控端 sendInput 与被控端原生层共同遵守）：
/// - 鼠标：`{kind: 'mouse', type: 'move'|'down'|'up'|'click'|'wheel',
///   x: 0~1, y: 0~1, button: 'left'|'right'|'middle'（默认 left），
///   deltaY/deltaX: 滚轮格数（wheel 时，正 deltaY 为向上滚）}`
/// - 键盘：`{kind: 'key', type: 'down'|'up'|'press'（默认 press），
///   key: 'Enter'|'Escape'|'ArrowLeft'|'F5'|'a' 等键名，
///   或 vk: Windows 虚拟键码，或 text: 要输入的文本}`
/// - 文本：`{kind: 'text', text: '...'}`（按 Unicode 直接输入）
class InputInjector {
  static const _channel = MethodChannel('mydesk/input');

  Future<void> inject(Map<String, dynamic> event) async {
    try {
      await _channel.invokeMethod('inject', event);
    } on MissingPluginException {
      // 原生注入未实现（该平台尚未接入）。
    } on PlatformException {
      // 注入失败不打断会话（如前台窗口以管理员权限运行被 UIPI 拦截）。
    }
  }

  static String encode(Map<String, dynamic> event) => jsonEncode(event);
}
