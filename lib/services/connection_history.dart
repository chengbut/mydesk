import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 一条连接历史：谁在什么时候连过本机 / 本机连过谁，结果如何。
/// 被控端尤其需要这个：事后能查“谁连过我”。
class ConnectionHistoryEntry {
  const ConnectionHistoryEntry({
    required this.remoteId,
    required this.role,
    required this.result,
    required this.atMillis,
  });

  /// 对方设备号。
  final String remoteId;

  /// host = 对方连入本机；viewer = 本机连出。
  final String role;

  /// 结果：已连接 / 密码错误 / 已拒绝 / 已断开 / 连接超时 等短文案。
  final String result;

  final int atMillis;

  DateTime get at => DateTime.fromMillisecondsSinceEpoch(atMillis);

  Map<String, dynamic> toJson() => {
        'remoteId': remoteId,
        'role': role,
        'result': result,
        'at': atMillis,
      };

  static ConnectionHistoryEntry? fromJson(Map<String, dynamic> map) {
    final id = map['remoteId'];
    if (id is! String || id.isEmpty) return null;
    return ConnectionHistoryEntry(
      remoteId: id,
      role: '${map['role'] ?? ''}',
      result: '${map['result'] ?? ''}',
      atMillis: (map['at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 历史持久化：SharedPreferences 存 JSON 列表，最多留最近 100 条。
class ConnectionHistory {
  static const _key = 'connection_history';
  static const _maxEntries = 100;

  static Future<List<ConnectionHistoryEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map(ConnectionHistoryEntry.fromJson)
          .whereType<ConnectionHistoryEntry>()
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> record({
    required String remoteId,
    required String role,
    required String result,
  }) async {
    if (remoteId.isEmpty) return;
    final entries = await load();
    entries.insert(
      0,
      ConnectionHistoryEntry(
        remoteId: remoteId,
        role: role,
        result: result,
        atMillis: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(
        entries.take(_maxEntries).map((e) => e.toJson()).toList(),
      ),
    );
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}
