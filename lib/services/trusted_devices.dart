import 'package:shared_preferences/shared_preferences.dart';

/// 信任设备：某设备首次密码校验成功后记入列表，以后连接免同意
/// （仍校验密码/身份）。可在设置里查看/移除。
class TrustedDevices {
  static const _key = 'trusted_device_ids';

  static Future<List<String>> load() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(_key) ?? const [];
  }

  static Future<bool> isTrusted(String deviceId) async {
    if (deviceId.isEmpty) return false;
    return (await load()).contains(deviceId);
  }

  static Future<void> trust(String deviceId) async {
    if (deviceId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(_key) ?? <String>[];
    if (!list.contains(deviceId)) {
      list.add(deviceId);
      await prefs.setStringList(_key, list);
    }
  }

  static Future<void> remove(String deviceId) async {
    final prefs = await SharedPreferences.getInstance();
    final list = (prefs.getStringList(_key) ?? <String>[])
      ..remove(deviceId);
    await prefs.setStringList(_key, list);
  }
}
