import 'dart:convert';
import 'dart:io' show HttpClient;

import 'package:flutter/foundation.dart';

/// 更新检查：查 GitHub Releases 最新版，比本机版本新时返回信息，
/// 由 UI 提示用户去下载。不自动下载、不自动安装。
class UpdateInfo {
  const UpdateInfo({
    required this.latestVersion,
    required this.releaseUrl,
    required this.notes,
  });

  final String latestVersion;
  final String releaseUrl;
  final String notes;
}

class UpdateChecker {
  static const _apiUrl =
      'https://api.github.com/repos/chengbut/mydesk/releases/latest';

  /// 返回可更新信息；已是最新、无网络、非桌面/移动原生环境时返回 null。
  static Future<UpdateInfo?> check(String currentVersion) async {
    if (kIsWeb) return null;
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      final request = await client.getUrl(Uri.parse(_apiUrl));
      request.headers.set('Accept', 'application/vnd.github+json');
      request.headers.set('User-Agent', 'mydesk-update-check');
      final response = await request.close();
      if (response.statusCode != 200) return null;
      final body = await response.transform(utf8.decoder).join();
      final map = jsonDecode(body) as Map<String, dynamic>;
      final tag = ('${map['tag_name'] ?? ''}').replaceFirst('v', '');
      if (tag.isEmpty || !_isNewer(tag, currentVersion)) return null;
      return UpdateInfo(
        latestVersion: tag,
        releaseUrl: '${map['html_url'] ?? ''}',
        notes: '${map['body'] ?? ''}',
      );
    } catch (_) {
      return null;
    } finally {
      client?.close(force: true);
    }
  }

  static bool _isNewer(String latest, String current) {
    List<int> parse(String v) =>
        v.split('+').first.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final a = parse(latest);
    final b = parse(current);
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return a.length > b.length;
  }
}
