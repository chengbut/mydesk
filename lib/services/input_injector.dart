import 'dart:convert';

import 'package:flutter/services.dart';

/// 把远端鼠标/键盘事件注入本机。
/// 通过平台通道交给原生层：Windows 用 SendInput，macOS 用 CGEvent，
/// Android 用无障碍服务。原生实现未接入时静默忽略，不影响观看。
class InputInjector {
  static const _channel = MethodChannel('mydesk/input');

  Future<void> inject(Map<String, dynamic> event) async {
    try {
      await _channel.invokeMethod('inject', event);
    } on MissingPluginException {
      // 原生注入未实现（MVP 桩）。
    } on PlatformException {
      // 注入失败不打断会话。
    }
  }

  static String encode(Map<String, dynamic> event) => jsonEncode(event);
}
