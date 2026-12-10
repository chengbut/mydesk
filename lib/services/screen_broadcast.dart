import 'package:flutter/services.dart';

/// iOS 屏幕共享（ReplayKit 广播）的 Dart 端。
///
/// iOS 不允许应用内直接录制全屏：必须由用户在系统广播面板里选择
/// mydesk 的 Broadcast Upload Extension 后，扩展进程才开始收到画面帧。
/// 主 App 侧通道 `mydesk/broadcast`（native/ios/，CI 生成 ios/ 后由
/// inject_ios.py 注入 Runner）：
/// - `startBroadcast`：拉起 RPSystemBroadcastPickerView 让用户开始广播，
///   返回 true 只表示选择器已呈现，不表示用户已确认开始。
/// - `isBroadcasting`：读 App Group 共享状态（扩展在
///   broadcastStarted/broadcastFinished 时写入），表示广播是否进行中。
/// 非 iOS 平台原生层不实现该通道，两个方法都安全降级。
class ScreenBroadcast {
  ScreenBroadcast._();

  static final ScreenBroadcast instance = ScreenBroadcast._();

  static const _channel = MethodChannel('mydesk/broadcast');

  /// 拉起系统广播选择器。已在广播中时直接返回 true。
  Future<bool> startBroadcast() async {
    try {
      return await _channel.invokeMethod<bool>('startBroadcast') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 扩展当前是否正在广播（App Group 共享状态）。
  Future<bool> isBroadcasting() async {
    try {
      return await _channel.invokeMethod<bool>('isBroadcasting') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 扩展写入的最新帧快照信息（联调用）：{path, frameCount}。
  /// 实时帧转发未接通前，可用它确认扩展确实在收帧。
  Future<Map<String, dynamic>?> latestFrame() async {
    try {
      final result =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('latestFrame');
      if (result == null) return null;
      return result.cast<String, dynamic>();
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
