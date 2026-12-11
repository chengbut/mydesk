import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// 把远端鼠标/键盘事件注入本机。
/// 通过平台通道交给原生层：Windows 用 SendInput（native/windows/，
/// CI 生成 windows/ 后由 inject.py 注入 runner），macOS 用 CGEvent，
/// Android 用无障碍服务（native/android/，CI 生成 android/ 后由
/// inject_android.py 注入）。原生实现未接入时静默忽略，不影响观看。
/// Android 另有同通道方法：`isAccessibilityEnabled`（查无障碍服务是否
/// 启用）、`openAccessibilitySettings`（打开系统无障碍设置页）。
///
/// 事件协议（主控端 sendInput 与被控端原生层共同遵守）：
/// - 鼠标：`{kind: 'mouse', type: 'move'|'down'|'up'|'click'|'wheel',
///   x: 0~1, y: 0~1, button: 'left'|'right'|'middle'（默认 left），
///   deltaY/deltaX: 滚轮格数（wheel 时，正 deltaY 为向上滚）}`
/// - 键盘：`{kind: 'key', type: 'down'|'up'|'press'（默认 press），
///   key: 'Enter'|'Escape'|'ArrowLeft'|'F5'|'a' 等键名，
///   或 vk: Windows 虚拟键码，或 text: 要输入的文本，
///   modifiers: ['ctrl'|'alt'|'shift'|'meta', ...] 组合键修饰键}`
/// - 文本：`{kind: 'text', text: '...'}`（按 Unicode 直接输入）
class InputInjector {
  static const _channel = MethodChannel('mydesk/input');

  /// 注入一个事件。成功返回 null；失败返回给用户看的原因字符串
  /// （不再静默吞错：主控端需要知道“为什么点不动”）。
  /// 事件可带 `modifiers: ['ctrl','alt','shift','meta']` 表示组合键，
  /// 原生层（Windows/Android/macOS）会在主键前后按下/释放修饰键。
  Future<String?> inject(Map<String, dynamic> event) async {
    try {
      await _channel.invokeMethod('inject', event);
      return null;
    } on MissingPluginException {
      return '这台被控设备暂不支持远程控制（原生注入未接入）';
    } on PlatformException catch (e) {
      if (e.code == 'accessibility_disabled') {
        return '被控端未启用 mydesk 无障碍服务，暂时只能看不能控';
      }
      // 常见于 Windows UIPI/安全桌面拦截。
      return '输入注入失败：${e.message ?? e.code}';
    }
  }

  /// Android 无障碍服务是否已启用（注入事件的前置条件）。
  /// 非 Android 平台原生层不实现该方法，返回 false。
  Future<bool> isAccessibilityEnabled() async {
    try {
      return await _channel.invokeMethod<bool>('isAccessibilityEnabled') ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 打开系统无障碍设置页，引导用户启用 mydesk 无障碍服务（仅 Android）。
  /// 其他平台静默忽略。
  Future<void> openAccessibilitySettings() async {
    try {
      await _channel.invokeMethod('openAccessibilitySettings');
    } on MissingPluginException {
      // 该平台无无障碍概念。
    } on PlatformException {
      // 设置页拉起失败不打断会话。
    }
  }

  static String encode(Map<String, dynamic> event) => jsonEncode(event);
}

/// Windows 原生抓屏（GDI BitBlt，经同一 `mydesk/input` 通道方法
/// `captureScreen`）。2026-12-11 真机：Windows 被控走 flutter_webrtc
/// getDisplayMedia/captureFrame 时进程原生崩溃（事件日志 ucrtbase
/// 0xc0000409，peers 掉 0），中继一帧都发不出。原生抓屏绕开 WebRTC
/// 采集，画面保底不再被直连采集拖死。
class NativeScreenCapture {
  static const _channel = MethodChannel('mydesk/input');

  /// 抓主屏一帧，宽不超过 [maxWidth]，返回 BGRA 原始像素。
  /// 原生未接入/失败时抛错，调用方记日志并告知主控端，不静默黑屏。
  static Future<({int width, int height, Uint8List bgra})> capture(
      int maxWidth) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
        'captureScreen', {'maxWidth': maxWidth});
    if (result == null) {
      throw StateError('原生抓屏无返回');
    }
    final width = result['width'] as int? ?? 0;
    final height = result['height'] as int? ?? 0;
    final bgra = result['bgra'] as Uint8List?;
    if (width <= 0 || height <= 0 || bgra == null || bgra.isEmpty) {
      throw StateError('原生抓屏返回空帧 ${width}x$height');
    }
    return (width: width, height: height, bgra: bgra);
  }
}
