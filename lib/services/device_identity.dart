import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 本机设备身份：9 位设备号 + 连接密码校验值，持久化在本机。
class DeviceIdentity {
  DeviceIdentity(this.deviceId, this._verifier);

  final String deviceId;

  /// sha256(password + deviceId) 的十六进制串，不保存明文密码。
  String? _verifier;

  bool get hasPassword => _verifier != null && _verifier!.isNotEmpty;

  static String _hash(String input) =>
      sha256.convert(utf8.encode(input)).toString();

  static Future<DeviceIdentity> load() async {
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('device_id');
    if (id == null || id.length != 9) {
      final rnd = Random.secure();
      id = List.generate(9, (i) {
        // 首位不为 0，避免和短号码混淆。
        return i == 0 ? '${1 + rnd.nextInt(9)}' : '${rnd.nextInt(10)}';
      }).join();
      await prefs.setString('device_id', id);
    }
    return DeviceIdentity(id, prefs.getString('password_verifier'));
  }

  Future<void> setPassword(String password) async {
    _verifier = _hash('$password:$deviceId');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('password_verifier', _verifier!);
  }

  /// 被控端：生成一次性挑战码。
  String makeChallenge() {
    final rnd = Random.secure();
    return List.generate(16, (_) => rnd.nextInt(16).toRadixString(16)).join();
  }

  /// 被控端：校验主控端对挑战码的应答。
  bool verifyResponse(String challenge, String response) {
    if (!hasPassword) return false;
    return _hash('$_verifier:$challenge') == response;
  }

  /// 主控端：用输入的对方密码算出应答（不发送明文）。
  static String respond(String remoteDeviceId, String password, String challenge) {
    final verifier = _hash('$password:$remoteDeviceId');
    return _hash('$verifier:$challenge');
  }

  String get formattedId =>
      '${deviceId.substring(0, 3)} ${deviceId.substring(3, 6)} ${deviceId.substring(6)}';
}
