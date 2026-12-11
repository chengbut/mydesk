import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, Platform;

import 'package:shared_preferences/shared_preferences.dart';

/// 五端共用日志：本地环形保存，失败自动上报到私有仓 issue。
/// 令牌只由用户在 App 内填写并存本机，绝不内置、绝不进日志正文。
class DiaryLog {
  DiaryLog._();
  static final DiaryLog instance = DiaryLog._();

  static const _entriesKey = 'mydesk_diary_entries';
  static const _enabledKey = 'mydesk_diary_upload_enabled';
  static const _repoKey = 'mydesk_diary_upload_repo';
  static const _tokenKey = 'mydesk_diary_upload_token';
  static const _lastUploadKey = 'mydesk_diary_last_upload_ms';
  static const defaultRepo = 'chengbut/lvguo-diary';

  final List<String> _entries = [];
  bool _loaded = false;
  bool _uploading = false;
  Timer? _persistTimer;
  String appVersion = '';

  List<String> get entries => List.unmodifiable(_entries);

  Future<void> init(String version) async {
    appVersion = version;
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _entries.addAll(prefs.getStringList(_entriesKey) ?? const []);
    } catch (_) {}
    add('启动 v$version 平台=${Platform.operatingSystem}');
  }

  void add(String message) {
    final now = DateTime.now().toIso8601String();
    _entries.add('$now $message');
    if (_entries.length > 500) {
      _entries.removeRange(0, _entries.length - 500);
    }
    // 落盘节流：高频日志合并为 2 秒一次全量写，不再每条写 500 行。
    _persistTimer ??= Timer(const Duration(seconds: 2), () {
      _persistTimer = null;
      unawaited(_persist());
    });
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_entriesKey, _entries);
    } catch (_) {}
  }

  Future<({bool enabled, String repo, String token})> settings() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      enabled: prefs.getBool(_enabledKey) ?? false,
      repo: prefs.getString(_repoKey) ?? defaultRepo,
      token: prefs.getString(_tokenKey) ?? '',
    );
  }

  Future<void> saveSettings({
    required bool enabled,
    required String repo,
    required String token,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    await prefs.setString(
        _repoKey, repo.trim().isEmpty ? defaultRepo : repo.trim());
    await prefs.setString(_tokenKey, token.trim());
  }

  /// 失败自动上报，10 分钟节流；未开启或无令牌静默。
  void autoUpload(String reason) {
    unawaited(() async {
      final s = await settings();
      if (!s.enabled || s.token.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt(_lastUploadKey) ?? 0;
      if (DateTime.now().millisecondsSinceEpoch - last < 10 * 60 * 1000) return;
      await upload(reason);
    }());
  }

  Future<String> upload(String reason) async {
    if (_uploading) return '正在上报…';
    final s = await settings();
    if (s.token.isEmpty) return '未填上报令牌';
    if (!RegExp(r'^[^/\s]+/[^/\s]+$').hasMatch(s.repo)) return '上报仓库格式不对';
    _uploading = true;
    try {
      final client = HttpClient();
      final req = await client
          .postUrl(Uri.parse('https://api.github.com/repos/${s.repo}/issues'))
          .timeout(const Duration(seconds: 20));
      req.headers.set('Authorization', 'Bearer ${s.token}');
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('User-Agent', 'mydesk-$appVersion');
      req.headers.contentType =
          // ignore: avoid_redundant_argument_values
          req.headers.contentType;
      final body = jsonEncode({
        'title': 'mydesk 日志 v$appVersion ${Platform.operatingSystem} $reason',
        'body': '自动上报（$reason）\n\n```\n${_entries.join('\n')}\n```',
      });
      req.write(body);
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final text = await resp.transform(utf8.decoder).join();
      client.close();
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(
            _lastUploadKey, DateTime.now().millisecondsSinceEpoch);
        add('日志上报成功');
        return '上报成功';
      }
      add('日志上报失败 HTTP ${resp.statusCode}');
      return '上报失败 HTTP ${resp.statusCode} ${text.length > 120 ? text.substring(0, 120) : text}';
    } catch (e) {
      add('日志上报异常 $e');
      return '上报异常：$e';
    } finally {
      _uploading = false;
    }
  }
}
