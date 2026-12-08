import 'package:shared_preferences/shared_preferences.dart';

/// 画质档位：流畅 / 均衡 / 高清。
///
/// 远程桌面以文字清晰和低延迟优先，所以档位主要拉分辨率与码率，
/// 帧率只在高清档抬到 60（源画面本身多为静态，60 帧收益有限、
/// 码率代价明显，故高清档选 1440p@30 而非 1080p@60）。
enum QualityPreset {
  /// 流畅：弱网/移动网络优先保跟手，720p。
  smooth(
    label: '流畅',
    width: 1280,
    height: 720,
    frameRate: 30,
    maxBitrateKbps: 1500,
    minBitrateKbps: 400,
  ),

  /// 均衡：默认档，1080p，文字清晰与带宽兼顾。
  balanced(
    label: '均衡',
    width: 1920,
    height: 1080,
    frameRate: 30,
    maxBitrateKbps: 4000,
    minBitrateKbps: 800,
  ),

  /// 高清：局域网/光纤，1440p 保小字清晰。
  hd(
    label: '高清',
    width: 2560,
    height: 1440,
    frameRate: 30,
    maxBitrateKbps: 10000,
    minBitrateKbps: 2000,
  );

  const QualityPreset({
    required this.label,
    required this.width,
    required this.height,
    required this.frameRate,
    required this.maxBitrateKbps,
    required this.minBitrateKbps,
  });

  /// 界面显示名。
  final String label;

  /// 目标采集分辨率（上限语义：源屏幕更小时不会被放大）。
  final int width;
  final int height;

  /// 目标帧率上限。
  final int frameRate;

  /// 编码码率上限 / 下限（kbps）。
  final int maxBitrateKbps;
  final int minBitrateKbps;

  int get maxBitrateBps => maxBitrateKbps * 1000;
  int get minBitrateBps => minBitrateKbps * 1000;

  /// getDisplayMedia 的 video 约束。
  ///
  /// 用 ideal + max：ideal 让采集尽量贴近档位，max 封顶防超档；
  /// 不写 exact，避免源分辨率对不上时整路采集失败。
  Map<String, dynamic> get videoConstraints => {
        'width': {'ideal': width, 'max': width},
        'height': {'ideal': height, 'max': height},
        'frameRate': {'ideal': frameRate, 'max': frameRate},
      };

  /// 完整的 getDisplayMedia 约束，形状与 peer_session 现有
  /// `getDisplayMedia({'video': true, 'audio': false})` 一致，
  /// 集成时把 `true` 换成本 getter 即可。
  Map<String, dynamic> get displayMediaConstraints => {
        'video': videoConstraints,
        'audio': false,
      };

  /// 编码参数（供 RTCRtpSender.setParameters 的 encodings[0] 赋值）。
  ///
  /// 本文件刻意不直接依赖 flutter_webrtc 的 sender 类型，
  /// 集成方在 peer_session 里把这几个值填进 RTCRtpEncoding：
  ///   encoding.maxBitrate = preset.maxBitrateBps;
  ///   encoding.minBitrate = preset.minBitrateBps;
  ///   encoding.maxFramerate = preset.frameRate.toDouble();
  Map<String, dynamic> get encodingParameters => {
        'maxBitrate': maxBitrateBps,
        'minBitrate': minBitrateBps,
        'maxFramerate': frameRate.toDouble(),
      };

  static QualityPreset fromName(String? name) {
    for (final preset in values) {
      if (preset.name == name) return preset;
    }
    return QualityPreset.balanced;
  }
}

/// 画质档位的持久化（与 DeviceIdentity 同走 SharedPreferences）。
///
/// 集成点（本批次不改现有文件，以下由集成方接）：
/// 1. main.dart：设置区加三档选择（流畅/均衡/高清），
///    选中后 `await QualitySettings.save(preset)`。
/// 2. peer_session.dart `_startSharing()`：
///    `final preset = await QualitySettings.load();`
///    `getDisplayMedia(preset.displayMediaConstraints)`，
///    addTrack 后对视频 sender 按 [QualityPreset.encodingParameters]
///    设 maxBitrate/minBitrate/maxFramerate 再 createOffer。
/// 3. 会话中切换档位：只改 sender 编码参数可即时生效（码率/帧率）；
///    分辨率变化需重新 getDisplayMedia + replaceTrack 后重协商，
///    MVP 可先只允许连接前选档，会话中切换留待后续。
class QualitySettings {
  static const _prefsKey = 'quality_preset';

  static const QualityPreset defaultPreset = QualityPreset.balanced;

  static Future<QualityPreset> load() async {
    final prefs = await SharedPreferences.getInstance();
    return QualityPreset.fromName(prefs.getString(_prefsKey));
  }

  static Future<void> save(QualityPreset preset) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, preset.name);
  }
}
