import 'package:shared_preferences/shared_preferences.dart';

/// 应用级设置（信令/TURN/无人值守/默认权限/音频），统一走
/// SharedPreferences 持久化，main.dart 设置区与 PeerSession 共用。
///
/// 信令默认地址顺序（多地址逗号分隔，signaling 层依次尝试）：
/// 1. Tailscale 地址（用户 Windows 台式机 node 的虚拟 IP）——
///    Tailscale 虚拟 IP 不随物理网络变化，换 WiFi、换地方、
///    局域网 IP 变化都不影响，这是默认首选；
/// 2. 局域网地址（同网时延迟最低）；
/// 用户在设置里改过则以用户值为准。
class AppSettings {
  AppSettings({
    required this.signalingUrls,
    required this.turnUrl,
    required this.turnUsername,
    required this.turnCredential,
    required this.unattended,
    required this.allowControl,
    required this.allowClipboard,
    required this.allowFiles,
    required this.audioEnabled,
    required this.adaptiveBitrate,
  });

  String signalingUrls;
  String turnUrl;
  String turnUsername;
  String turnCredential;

  /// 无人值守：true = 密码对了直接连入（适合自己的设备）；
  /// false（默认）= 每次连接都要被控端在弹窗里点“接受”。
  bool unattended;

  /// 被控默认权限：主控连入后能做什么。会话中被控端也可临时改。
  bool allowControl;
  bool allowClipboard;
  bool allowFiles;

  /// 被控共享时是否带系统声音（桌面端 getDisplayMedia 支持时才有效，
  /// 移动端/个别平台会忽略，见 quality 档位约束的调用处）。
  bool audioEnabled;

  /// 自适应码率：按会话统计的丢包/RTT 在画质档位间自动升降。
  bool adaptiveBitrate;

  /// 默认信令地址顺序：Tailscale Funnel 公网 wss（手机不开
  /// Tailscale 也能连）→ 台式机 Tailscale 地址 → 局域网回退。
  static const defaultSignalingUrls =
      'wss://windows.taild216cb.ts.net,ws://100.114.172.20:8080,ws://192.168.31.123:8080';

  /// 旧版默认地址集合（0.2.2 之前写死在 App 里的 Tailscale/LAN
  /// 地址）。存量设置只要全部由这些地址组成——不管顺序、个数，
  /// 包括被收窄成单个 Tailscale 地址的情况——就视为旧默认，
  /// 自动迁移到新默认，用户更新后什么都不用填。用户自己填的
  /// 其他地址不在集合内，不会被覆盖。
  static const _legacySignalingUrls = {
    'ws://100.114.172.20:8080',
    'ws://192.168.31.123:8080',
    'ws://192.168.31.122:8080',
  };

  static const _kSignaling = 'settings_signaling_urls';
  static const _kTurnUrl = 'settings_turn_url';
  static const _kTurnUser = 'settings_turn_username';
  static const _kTurnCred = 'settings_turn_credential';
  static const _kUnattended = 'settings_unattended_v2';
  static const _kAllowControl = 'settings_allow_control';
  static const _kAllowClipboard = 'settings_allow_clipboard';
  static const _kAllowFiles = 'settings_allow_files';
  static const _kAudio = 'settings_audio_enabled';
  static const _kAdaptive = 'settings_adaptive_bitrate';

  /// 存量信令设置迁移：无存量、为空、或全部是旧默认地址时，
  /// 返回新默认（Funnel 优先）；含用户自填地址时原样保留。
  static String migrateSignaling(String? saved) {
    if (saved == null) return defaultSignalingUrls;
    final urls = saved
        .split(',')
        .map((u) => u.trim())
        .where((u) => u.isNotEmpty)
        .toList();
    if (urls.isEmpty || urls.every(_legacySignalingUrls.contains)) {
      return defaultSignalingUrls;
    }
    return saved;
  }

  static Future<AppSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    return AppSettings(
      signalingUrls: migrateSignaling(prefs.getString(_kSignaling)),
      turnUrl: prefs.getString(_kTurnUrl) ?? '',
      turnUsername: prefs.getString(_kTurnUser) ?? '',
      turnCredential: prefs.getString(_kTurnCred) ?? '',
      unattended: prefs.getBool(_kUnattended) ?? true,
      allowControl: prefs.getBool(_kAllowControl) ?? true,
      allowClipboard: prefs.getBool(_kAllowClipboard) ?? true,
      allowFiles: prefs.getBool(_kAllowFiles) ?? true,
      audioEnabled: prefs.getBool(_kAudio) ?? false,
      adaptiveBitrate: prefs.getBool(_kAdaptive) ?? true,
    );
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSignaling, signalingUrls);
    await prefs.setString(_kTurnUrl, turnUrl);
    await prefs.setString(_kTurnUser, turnUsername);
    await prefs.setString(_kTurnCred, turnCredential);
    await prefs.setBool(_kUnattended, unattended);
    await prefs.setBool(_kAllowControl, allowControl);
    await prefs.setBool(_kAllowClipboard, allowClipboard);
    await prefs.setBool(_kAllowFiles, allowFiles);
    await prefs.setBool(_kAudio, audioEnabled);
    await prefs.setBool(_kAdaptive, adaptiveBitrate);
  }
}
