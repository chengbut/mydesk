import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform, Process;

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:image/image.dart' as img;

import 'package:path_provider/path_provider.dart';

import 'clipboard_sync.dart';
import 'connection_history.dart';
import 'connection_path.dart';
import 'diary_log.dart';
import 'device_identity.dart';
import 'file_transfer.dart';
import 'input_injector.dart';
import 'quality_settings.dart';
import 'relay_protocol.dart';
import 'screen_broadcast.dart';
import 'signaling.dart';
import 'trusted_devices.dart';

export 'connection_path.dart' show ConnectionPath, ConnectionPathTier;

enum SessionState { idle, connecting, authenticating, connected, failed }

/// 一次 P2P 远程会话。主控端发起，被控端在密码校验通过后共享屏幕。
///
/// 集成口径：
/// - 信令状态经 [signalingState] 转发给 UI；connect 失败不抛错，
///   后台自动重连，UI 必须按真实状态显示，不能假设已上线。
/// - 剪贴板同步与文件传输都以密码校验通过为门：auth 前不 start、
///   file 通道 enabled=false，未鉴权连接不许读写本机剪贴板/收文件。
/// - 文件走独立 'file' 数据通道，大文件不堵 control 通道的输入事件。

/// 中继帧编码（isolate 内执行，借鉴 CrossDesk 硬件编解码思路的
/// 软件版：编解码不占 UI/信令线程）。解码->缩放->JPEG 全在此，
/// 主 isolate 只收字节。yuv420 省字节，average 降采样保文字。
Map<String, Object?> encodeRelayJpegIsolate((Uint8List, int, int) args) {
  final (raw, targetWidth, startQuality) = args;
  final decoded = img.decodeImage(raw);
  if (decoded == null) {
    final magic = raw.take(8).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    return {'error': '无法解码抓帧 字节=${raw.length} 魔数=$magic'};
  }
  return _encodeRelayImage(decoded, targetWidth, startQuality);
}

/// Windows 原生 GDI 抓屏的 BGRA 原始像素编码（isolate 内执行）。
Map<String, Object?> encodeRelayBgraIsolate(
    (Uint8List, int, int, int, int) args) {
  final (bgra, width, height, targetWidth, startQuality) = args;
  if (bgra.length < width * height * 4) {
    return {'error': 'BGRA 帧字节不足 ${bgra.length} < ${width * height * 4}'};
  }
  // 防御：GDI 抓帧 alpha 恒 0，image 包四通道编码会乘黑成纯黑帧
  // （2026-12-12 真机黑屏根因）。原生层已置 255，这里再兜一层，
  // 任何来源的 BGRA 都不许带透明黑进 JPEG。
  // MethodChannel 返回的是 unmodifiable view，原地改 alpha 会抛
  // Unsupported operation（2026-12-12 真机：鉴权过、入站帧恒 0）。
  // 先拷一份可写像素再置 alpha。
  final pixels = Uint8List.fromList(bgra);
  for (var i = 3; i < width * height * 4; i += 4) {
    pixels[i] = 255;
  }
  final image = img.Image.fromBytes(
    width: width,
    height: height,
    bytes: pixels.buffer,
    bytesOffset: pixels.offsetInBytes,
    order: img.ChannelOrder.bgra,
    numChannels: 4,
  );
  final result = _encodeRelayImage(image, targetWidth, startQuality);
  // 抽样平均亮度随帧回传：黑帧问题靠它一眼定性，不再猜。
  var sum = 0;
  var count = 0;
  for (var i = 0; i < width * height * 4; i += 4 * 64) {
    sum += pixels[i] + pixels[i + 1] + pixels[i + 2];
    count++;
  }
  result['meanRgb'] = count == 0 ? 0 : sum ~/ count;
  return result;
}

Map<String, Object?> _encodeRelayImage(
    img.Image decoded, int targetWidth, int startQuality) {
  for (final width in relayDownscaleWidths(targetWidth)) {
    final candidate = decoded.width > width
        ? img.copyResize(decoded,
            width: width, interpolation: img.Interpolation.average)
        : decoded;
    var quality = startQuality;
    // 四通道图直接 encodeJpg 会写成 CMYK/YCCK JPEG，手机端
    // 解码全黑（2026-12-12 真机：帧到、3.3fps、画面黑）。
    // 编码前强制转三通道 RGB，写标准 YCbCr JPEG。
    final rgb = candidate.numChannels == 3
        ? candidate
        : candidate.convert(numChannels: 3);
    var encoded = img.encodeJpg(rgb,
        quality: quality, chroma: img.JpegChroma.yuv420);
    while (encoded.length > relayMaxJpegBytes && quality > 34) {
      quality -= 8;
      encoded = img.encodeJpg(rgb,
          quality: quality, chroma: img.JpegChroma.yuv420);
    }
    if (encoded.length <= relayMaxJpegBytes) {
      return {
        'jpeg': encoded,
        'w': candidate.width,
        'h': candidate.height,
        'quality': quality,
        'width': width,
        'srcW': decoded.width,
        'srcH': decoded.height,
      };
    }
  }
  return {
    'error': '帧降到最小宽仍超限 源=${decoded.width}x${decoded.height}',
    'tooBig': true,
  };
}

/// 未知路径的占位值：断开/重连/还没拿到 stats 时如实显示未知，
/// 不许拿上一场会话的层级冒充当前连接。
const unknownConnectionPath =
    ConnectionPath(tier: ConnectionPathTier.unknown);

/// wss 信令中继帧正在顶画面时的有效路径。注意它和 TURN 中继是
/// 两种中继（一个经信令服务器转发 JPEG 帧、一个经 TURN 转发
/// WebRTC 媒体），但对用户都是第三层「中继兜底」：画面经服务器
/// 转发、延迟较高，界面必须带警告语义，不能因为 ICE 本身是
/// 直连就把正在看的中继画面标成直连。
const relayFrameConnectionPath =
    ConnectionPath(tier: ConnectionPathTier.relay);

/// 把 ICE 选路结果与 wss 中继帧的实际显示状态合成「用户此刻
/// 看到的画面走哪一层」：
/// - 中继帧正在显示（[relayFrameShowing]）→ 中继兜底；
/// - 已切中继模式但直连画面还没活过来 → 中继兜底（等待首帧
///   也不冒充直连）；
/// - 其余情况以 ICE selected candidate pair 的分类为准。
ConnectionPath resolveEffectiveConnectionPath({
  required ConnectionPath icePath,
  required bool relayFrameShowing,
  required bool relayMode,
  required bool directPictureLive,
}) {
  if (relayFrameShowing) return relayFrameConnectionPath;
  if (relayMode && !directPictureLive) return relayFrameConnectionPath;
  return icePath;
}

/// 中继层级的警告文案（UI 顶栏/状态行用）；直连与未知返回空串，
/// 未知由 label 本身如实表达，不额外吓人。
String connectionPathWarningFor(ConnectionPathTier tier) =>
    tier == ConnectionPathTier.relay
        ? '注意：当前经中继转发，延迟较高、帧率受限'
        : '';

class PeerSession extends ChangeNotifier {
  PeerSession({
    required this.identity,
    required this.signaling,
    this.turnUrl = '',
    this.turnUsername = '',
    this.turnCredential = '',
    this.unattendedAccess = true,
    this.allowControl = true,
    this.allowFiles = true,
    this.audioEnabled = false,
    this.adaptiveBitrate = true,
    this.onConsentRequest,
    this.onFileAcceptRequest,
  }) {
    clipboardSync = ClipboardSyncService(
      send: (message) => _sendControl(message),
      onError: (reason) => _setNotice(reason),
    );
    fileTransfer = FileTransferService(
      // 通道在连接流程中才创建，先给守卫发送端，通道就绪后 attachSender 补绑。
      send: (message) => _sendFileMessage(message),
      enabled: false,
      bufferedAmount: () => _fileBufferedAmount,
      shouldAccept: (name, size) async {
        // 接收确认：UI 提供了回调就弹窗问用户，没提供则按 allowFiles
        // 默认接受（已鉴权前提下）。
        final ask = onFileAcceptRequest;
        if (ask != null) return ask(name, size);
        return allowFiles;
      },
      onProgress: _onFileProgress,
      onFileReceived: (file) => unawaited(_saveReceivedFile(file)),
      onError: (reason) => _setNotice(reason),
    );
  }

  final DeviceIdentity identity;
  final SignalingClient signaling;

  /// TURN 中继配置（打洞失败时兜底），留空则只用 STUN 直连。
  /// 由设置页经 AppSettings 传入，支持 turn:/turns: 地址。
  final String turnUrl;
  final String turnUsername;
  final String turnCredential;

  /// 无人值守：true 时密码对了直接连入；false 时被控端每次都要
  /// 在确认弹窗里点“接受”（经 [onConsentRequest] 回调问 UI）。
  final bool unattendedAccess;

  /// 被控默认权限：可控 / 可收发文件。剪贴板用 [clipboardEnabled]。
  final bool allowControl;
  final bool allowFiles;

  /// 共享时带系统声音（平台支持时才有效）。
  final bool audioEnabled;

  /// 按网络统计自动升降画质档位。
  final bool adaptiveBitrate;

  /// 被控端连接确认回调：返回 true 才开始共享。
  /// 无人值守开或回调为空时不询问。
  final Future<bool> Function(String remoteId)? onConsentRequest;

  /// 收到文件前的确认回调（文件名、字节数）。
  final Future<bool> Function(String name, int size)? onFileAcceptRequest;

  /// 聊天消息到达回调（主控/被控双向，UI 展示）。
  void Function(String text, bool fromRemote)? onChatMessage;

  /// 在线探测回应回调（设备列表显示在线状态）。
  void Function(String deviceId, bool online)? onPresenceChanged;

  /// 探测某设备是否在线（对方在线会回 presence 帧）。
  void queryPresence(String deviceId) {
    if (signalingState == SignalingConnectionState.connected) {
      signaling.send(deviceId, {'kind': 'presence_query', 'v': 1});
    }
  }

  /// 会话中权限可临时改（被控端）：关控制即刻停止注入。
  bool sessionAllowControl = true;
  bool sessionAllowFiles = true;

  SessionState state = SessionState.idle;
  String statusText = '未连接';

  /// 信令连接真实状态（转发自 signaling.connectionStates）。
  SignalingConnectionState signalingState =
      SignalingConnectionState.disconnected;

  /// 剪贴板同步开关（UI 控制）；只在 auth 通过后才真正 start。
  bool clipboardEnabled = true;

  /// 当前画质档位（被控端共享时生效；会话中切换只改编码参数）。
  QualityPreset qualityPreset = QualitySettings.defaultPreset;

  /// 轻提示（文件收到/传输失败/剪贴板跳过等），不覆盖会话状态。
  String noticeText = '';

  /// 最近一次收到的文件落盘路径（无文件时为空）。
  String lastReceivedFilePath = '';

  /// 连接质量（getStats 轮询，UI 顶栏展示）：延迟毫秒 / 码率 kbps /
  /// 帧率 / 远端画面宽高。未连接时为 0。
  int statsRttMs = 0;
  int statsBitrateKbps = 0;
  double statsFps = 0;
  int statsWidth = 0;
  int statsHeight = 0;

  /// ICE selected candidate pair 的三层分类（getStats 轮询更新，
  /// 与 [statsRttMs]/[statsFps] 同一轮采样、同一节拍通知 UI）。
  /// 断开/重连/ICE 中断即重置为未知，不拿旧层级冒充。
  ConnectionPath _iceConnectionPath = unknownConnectionPath;

  /// 纯 ICE 选路层级（不含 wss 中继帧的显示状态），日记归因用。
  ConnectionPath get iceConnectionPath => _iceConnectionPath;

  /// 用户此刻看到的画面实际走哪一层：wss 中继帧顶画面时如实
  /// 报中继兜底，其余以 ICE 分类为准。UI 顶栏显示这个。
  /// 本对象是 ChangeNotifier，层级变化随 stats 轮询的
  /// notifyListeners 一起被 UI 监听到，不另开通知通道。
  ConnectionPath get connectionPath => resolveEffectiveConnectionPath(
        icePath: _iceConnectionPath,
        relayFrameShowing: showRelayFrame,
        relayMode: relayMode,
        directPictureLive: _directPictureLive,
      );

  ConnectionPathTier get connectionPathTier => connectionPath.tier;
  String get connectionPathLabel => connectionPath.label;
  String get connectionPathDescription => connectionPath.description;
  bool get connectionPathIsDirect => connectionPath.isDirect;

  /// 是否中继兜底（UI 据此上警告色）；直连/未知为 false。
  bool get connectionPathIsRelay =>
      connectionPathTier == ConnectionPathTier.relay;

  /// 中继警告文案，非中继为空串。
  String get connectionPathWarning =>
      connectionPathWarningFor(connectionPathTier);

  void _resetConnectionPath() {
    _iceConnectionPath = unknownConnectionPath;
  }

  String get statsText {
    if (state != SessionState.connected) return '';
    final parts = <String>[
      // 路径层级排第一：中继带警告语义，未知如实显示未知。
      connectionPathIsRelay
          ? '中继兜底（延迟较高）'
          : connectionPathLabel,
      if (statsRttMs > 0) '延迟 ${statsRttMs}ms',
      if (statsBitrateKbps > 0) '码率 ${statsBitrateKbps}kbps',
      if (statsFps > 0) '帧率 ${statsFps.toStringAsFixed(0)}',
      if (statsWidth > 0) '$statsWidth×$statsHeight',
    ];
    return parts.join(' · ');
  }

  /// 聊天记录（本会话内，UI 展示）：每条是 (文本, 是否对方发的)。
  final List<({String text, bool fromRemote})> chatLog = [];

  /// 被控端要共享的显示器源 id（多显示器切换，空 = 第一块屏）。
  String selectedSourceId = '';

  late final ClipboardSyncService clipboardSync;
  late final FileTransferService fileTransfer;

  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  RTCPeerConnection? _pc;
  RTCDataChannel? _dataChannel;
  RTCDataChannel? _fileChannel;
  int _fileBufferedAmount = 0;
  MediaStream? _localStream;
  RTCRtpSender? _videoSender;
  StreamSubscription<Map<String, dynamic>>? _signalSub;
  Future<void> _signalQueue = Future<void>.value();
  Future<MediaStream>? _captureFuture;
  StreamSubscription<SignalingConnectionState>? _signalingStateSub;

  String _remoteId = '';
  String _remotePassword = '';
  bool _isHost = false;
  bool _authenticated = false;
  bool _disposed = false;
  String _challenge = '';
  bool _remoteDescriptionSet = false;
  final List<RTCIceCandidate> _pendingIce = [];
  Timer? _connectTimer;
  int _lastFileProgressPercent = -1;

  // 防爆破（被控端）：密码连错计数，达到上限锁定一段时间。
  int _authFailures = 0;
  DateTime? _authLockUntil;

  bool get _authLocked =>
      _authLockUntil != null && DateTime.now().isBefore(_authLockUntil!);

  // 断线恢复：ICE disconnected 宽限计时器 + 整场自动重连只试一次。
  Timer? _iceGraceTimer;
  Timer? _statsTimer;

  // wss 中继保底：WebRTC 直连失败/超时自动降级，帧流经信令服务器转发。
  bool relayMode = false;

  /// 仅观看：主控端本地拦截一切输入发送（观看模式）。
  bool viewOnly = false;
  Uint8List? relayFrame;
  int relayFrameWidth = 0;
  int relayFrameHeight = 0;
  double relayFps = 0;
  bool _relayAuthenticated = false;

  /// 本会话已请求过中继（hello 已发）。只防重复触发，不再当一次性闩锁：
  /// 无帧看门狗可绕过它重发 hello，断开/新会话必须重置（见
  /// [_resetRelayState]），否则第二次连接永远切不了中继。
  bool _relayRequested = false;

  /// 中继鉴权被拒（密码错等）：看门狗停手，避免拿错密码刷 hello；
  /// 新会话重置。
  bool _relayAuthFailed = false;
  String _relayChallenge = '';
  Timer? _relayTimer;
  bool _relayCaptureActive = false;
  Map<String, dynamic>? _pendingRelayMove;
  Timer? _relayMoveTimer;
  DateTime? _lastRelayMoveAt;

  /// 无画面看门狗（主控端）：连接后周期检查直连是否真出帧，
  /// 没画面就启动/重发中继——以“有没有画面”为准，不以鉴权为准。
  Timer? _pictureWatchdogTimer;

  /// 本机作为主控的会话进行中（connectTo 置位，挂断/bye/拆会话清掉），
  /// 看门狗只在这期间工作，挂断后不许把会话复活。
  bool _viewerSessionActive = false;
  DateTime? _viewerSessionStartedAt;
  DateTime? _lastRelayHelloAt;
  DateTime? _lastRelayFrameAt;
  DateTime? _lastRelayDropLogAt;

  /// 直连真出帧证据：renderer 宽>0，或 getStats 的 framesDecoded 在涨。
  bool _directVideoSeen = false;
  bool _directStatsSeen = false;

  /// 直连试用期（probation）：单帧证据绝不许停中继。0.2.5 真机
  /// 「闪一下然后没了」就是一个关键帧触发 relay_stop+UI 切到黑的
  /// RTCVideoView。必须持续出帧（连续 5 次 1 秒轮询每秒 >=3 帧、
  /// 累计 >=50 帧）才许停中继；试用期内中继帧照常显示。
  int _directStreakPolls = 0;
  int _directStreakStartDecoded = 0;
  DateTime? _directStreakSince;
  bool _relayStoppedForDirect = false;

  bool get _directProbationPassed =>
      _directStreakPolls >= 5 &&
      _directStreakSince != null &&
      DateTime.now().difference(_directStreakSince!) >=
          const Duration(seconds: 5) &&
      _lastFramesDecoded - _directStreakStartDecoded >= 50;

  void _clearDirectStreak() {
    _directStreakPolls = 0;
    _directStreakSince = null;
  }
  int _lastFramesDecoded = 0;
  int _lastFramesEncoded = 0;
  DateTime? _lastDirectFrameAt;
  DateTime? _lastStatsLogAt;

  // ICE 候选日志节流计数：每候选一条曾把 diary 500 环刷爆，
  // relay 关键行被挤出环外无从查起。只记首个与 srflx/relay。
  int _localIceLogged = 0;
  int _remoteIceLogged = 0;

  bool _relayCaptureBusy = false;
  DateTime? _relayCaptureBusySince;

  /// 抓帧代次：抓帧超时强制释放闩锁时递增，迟到的旧抓帧凭代次作废，
  /// 不许把过期帧发出去、也不许清掉新抓帧的闩锁。
  int _relayCaptureGeneration = 0;
  int _relayCaptureFailures = 0;

  /// 中继帧序号拆分：被控发送序号与主控接收序号互不干扰。
  /// 旧版共用一个 _relaySeq：主控第二次连接时残留的大序号会把
  /// 被控新会话从 1 开始的帧全部判成旧帧丢弃。
  int _relayTxSeq = 0;
  int _relayRxSeq = 0;
  int _relayWidth = 1280;
  int _relayQuality = 58;
  int _relayFramesReceived = 0;
  DateTime? _relayFpsWindowStart;

  /// 两端帧数/字节计数（节流日志用，断开/新会话重置）。
  int _relayTxFrames = 0;
  int _relayTxBytes = 0;
  int _relayRxFrames = 0;
  int _relayRxBytes = 0;
  int _relayRxDropped = 0;
  int _lastRelayFrameBytes = 0;
  int _relayBlackFrames = 0;
  DateTime? _lastBlackNoticeAt;

  /// 传输模式文案与三层路径对齐：中继明确带警告语义，
  /// 直连分清局域网/Tailscale 与公网打洞，未知不冒充直连。
  String get transportModeText {
    if (connectionPathIsRelay) {
      return '中继兜底（延迟较高，低帧率'
          '${relayFps > 0 ? ' ${relayFps.toStringAsFixed(1)}fps' : ''}）';
    }
    return connectionPathLabel;
  }
  int _statsLastBytes = 0;
  DateTime? _statsLastAt;
  int _goodStatsStreak = 0;

  bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  bool get isAuthenticated => _authenticated;

  /// 本次会话本机是否被控端、对方设备号（首页会话指示/断开按钮用）。
  bool get isHostRole => _isHost;
  String get remoteId => _remoteId;

  String get signalingStatusText => switch (signalingState) {
        SignalingConnectionState.connected => '信令已连接',
        SignalingConnectionState.reconnecting => '信令连接中/重连中…',
        SignalingConnectionState.disconnected => '信令未连接',
      };

  Map<String, dynamic> get _iceServers => {
        'bundlePolicy': 'max-bundle',
        'iceCandidatePoolSize': 10,
        'iceServers': [
          {
            'urls': [
              'stun:stun.miwifi.com:3478',
              'stun:stun.qq.com:3478',
              'stun:stun.cloudflare.com:3478',
              'stun:stun.l.google.com:19302',
              'stun:stun1.l.google.com:19302',
            ],
          },
          // TURN 支持逗号分隔多个地址（turn:/turns: 混排）。
          for (final url in turnUrl.split(','))
            if (url.trim().isNotEmpty)
              {
                'urls': url.trim(),
                'username': turnUsername,
                'credential': turnCredential,
              },
        ],
      };

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _setState(SessionState s, String text) {
    state = s;
    statusText = text;
    _notify();
  }

  void _setNotice(String text) {
    noticeText = text;
    _notify();
  }

  Future<void> init() async {
    await remoteRenderer.initialize();
    qualityPreset = await QualitySettings.load();
    // 先订阅再 connect：状态流订阅即回放当前状态，不会错过中间变化。
    _signalingStateSub = signaling.connectionStates.listen((s) {
      signalingState = s;
      DiaryLog.instance.add('信令状态 $s');
      // 空闲时状态文案跟随信令真实状态；会话进行中不覆盖会话状态，
      // 信令状态由 UI 单独显示（signalingStatusText）。
      if (state == SessionState.idle) {
        statusText = s == SignalingConnectionState.connected
            ? '在线，等待连接'
            : signalingStatusText;
      }
      _notify();
    });
    _signalSub = signaling.messages.listen((msg) {
      // 信令串行处理：offer 的 teardown await 期间 relay_hello/auth
      // 并发跑完又被 offer 的 reset 杀掉中继（0.2.7 竞态）。
      // relay_frame 不排队，避免帧流堵住控制信令。
      if (msg['kind'] == 'relay_frame') {
        unawaited(_onSignal(msg));
      } else {
        _signalQueue = _signalQueue.then((_) => _onSignal(msg));
      }
    });
    // connect 首次失败不抛错：状态进入 reconnecting 后台退避重连，
    // 这里不能再假设返回即已上线。
    await signaling.connect(identity.deviceId);
    if (state == SessionState.idle) {
      _setState(
        SessionState.idle,
        signalingState == SignalingConnectionState.connected
            ? '在线，等待连接'
            : signalingStatusText,
      );
    }
  }

  /// UI 剪贴板开关：关即 stop；开且已鉴权才 start，未鉴权等 auth 后再开。
  Future<void> setClipboardEnabled(bool enabled) async {
    clipboardEnabled = enabled;
    _notify();
    if (!enabled) {
      clipboardSync.stop();
    } else if (_authenticated) {
      await clipboardSync.start();
    }
  }

  /// UI 画质选择：持久化；正在共享时编码参数（码率/帧率）即时生效，
  /// 分辨率约束下次开始共享时生效。
  Future<void> setQualityPreset(QualityPreset preset) async {
    qualityPreset = preset;
    _notify();
    await QualitySettings.save(preset);
    final sender = _videoSender;
    if (sender != null) await _applyEncodingParameters(sender, preset);
  }

  Future<RTCPeerConnection> _createPeer() async {
    final pc = await createPeerConnection(_iceServers);
    pc.onIceCandidate = (candidate) {
      final c = candidate.candidate ?? '';
      final type = RegExp(r'typ (\w+)').firstMatch(c)?.group(1) ?? '?';
      if (_localIceLogged++ == 0 || type != 'host') {
        DiaryLog.instance.add('本地ICE候选 typ=$type');
      }
      signaling.send(_remoteId, {
        'kind': 'ice',
        'v': 1,
        'candidate': candidate.toMap(),
      });
    };
    pc.onTrack = (event) {
      // onTrack 只说明轨道协商到了，不等于有画面：0.2.4 真机就是
      // tracks=1、ICE Completed 但一帧没出。绝不在这里停中继，
      // 直连真出首帧（videoWidth>0 / framesDecoded 增长）才由
      // 无画面看门狗停中继接管。
      DiaryLog.instance.add(
          'onTrack kind=${event.track.kind} streams=${event.streams.length} '
          'renderer宽=${remoteRenderer.videoWidth}');
      if (event.streams.isNotEmpty) {
        // 轨道被替换=旧直连证据失效，试用期重新计。
        _clearDirectStreak();
        remoteRenderer.srcObject = event.streams.first;
        if (!relayMode) {
          _setState(
            _authenticated
                ? SessionState.connected
                : SessionState.authenticating,
            _authenticated ? '校验通过，等待画面…' : '收到画面轨道，校验密码…',
          );
        }
      }
    };
    pc.onIceConnectionState = (s) {
      DiaryLog.instance.add('ICE状态 $s');
      if (s == RTCIceConnectionState.RTCIceConnectionStateChecking &&
          state != SessionState.connected) {
        _setState(SessionState.connecting, '正在打通 P2P 通道…');
      }
    };
    pc.onIceGatheringState = (s) {
      DiaryLog.instance.add('ICE收集 $s');
    };
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        DiaryLog.instance.add('WebRTC连接失败');
        _iceGraceTimer?.cancel();
        _stopStats();
        if (!_isHost && _remoteId.isNotEmpty && state != SessionState.idle) {
          // 直连打不通不再空转重连：立刻切 wss 中继保底看画面。
          DiaryLog.instance.add('直连失败，切中继保底');
          _startRelayFallback(reason: '直连失败');
          return;
        }
        DiaryLog.instance.autoUpload('WebRTC失败');
        _setState(SessionState.failed, 'P2P 连接失败');
      } else if (s ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        // 抖动宽限：先提示、10 秒内自愈就不拆会话；超时尝试 ICE restart。
        // 路径层级先重置为未知：中断期间不许继续标上一刻的直连。
        _resetConnectionPath();
        _clearDirectStreak();
        _setState(SessionState.connected, '连接中断，等待恢复…');
        _iceGraceTimer?.cancel();
        _iceGraceTimer = Timer(const Duration(seconds: 10), () {
          unawaited(_tryIceRestart());
        });
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _iceGraceTimer?.cancel();
        if (state == SessionState.connected) {
          _setState(
              SessionState.connected, _isHost ? '已连接，正在共享屏幕' : '已连接，正在观看');
        }
        _startStats();
        // ICE 通了不等于有画面：主控端确保无画面看门狗在跑，
        // 鉴权已过但 videoWidth 仍为 0 时照样切中继。
        if (!_isHost) _startPictureWatchdog();
        // 协商完成后编码参数才稳定，再补设一次（共享前设的可能被拒）。
        final sender = _videoSender;
        if (sender != null) {
          unawaited(_applyEncodingParameters(sender, qualityPreset));
        }
      }
    };
    pc.onDataChannel = (channel) {
      // 按 label 分发：file 走文件传输，其余（control）走控制协议。
      if (channel.label == 'file') {
        _fileChannel = channel;
        _bindFileChannel(channel);
      } else {
        _dataChannel = channel;
        _bindDataChannel(channel);
      }
    };
    return pc;
  }

  /// ICE restart：保住 PeerConnection 重新收集候选，画面/通道不拆。
  Future<void> _tryIceRestart() async {
    final pc = _pc;
    if (pc == null || _disposed) return;
    try {
      // 重新选路：旧层级作废，等新一轮 stats 判定。
      _resetConnectionPath();
      DiaryLog.instance.add('尝试 ICE restart');
      final offer = await pc.createOffer({'iceRestart': true});
      await pc.setLocalDescription(offer);
      signaling
          .send(_remoteId, {'kind': 'offer', 'v': 1, 'sdp': offer.toMap()});
      _setState(SessionState.connected, '连接中断，正在尝试恢复…');
    } catch (e) {
      DiaryLog.instance.add('ICE restart 失败 $e');
    }
  }

  bool _statsPolling = false;

  void _startStats() {
    _statsTimer?.cancel();
    _statsLastBytes = 0;
    _statsLastAt = null;
    // 新一轮 ICE 连接：旧层级作废，等本轮 stats 重新判定。
    _resetConnectionPath();
    _statsTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pollStats());
    // 立刻采一轮，路径标签不用等满 1 秒才从未知变真实层级。
    unawaited(_pollStats());
  }

  void _stopStats() {
    _statsTimer?.cancel();
    _statsTimer = null;
    statsRttMs = 0;
    statsBitrateKbps = 0;
    statsFps = 0;
    // 断开即未知：不许 UI 继续显示上一场的直连/中继层级。
    _resetConnectionPath();
  }

  /// 轮询 getStats：selected candidate-pair 取三层路径与 RTT，
  /// 视频入/出流取码率与帧率，同一轮采样一起通知 UI，路径标签
  /// 与延迟/帧率永远是同一时刻的口径。各平台 stats 字段不完全
  /// 一致，全部防御式解析，拿不到就跳过本轮（层级保持上轮值，
  /// 断开/重连的重置在 _stopStats/_startStats 做）。
  Future<void> _pollStats() async {
    final pc = _pc;
    if (pc == null || _disposed || _statsPolling) return;
    _statsPolling = true;
    try {
      final report = await pc.getStats();
      // 摊平成 connection_path 的输入格式做 selected pair 分类。
      final flatStats = <Map<String, Object?>>[
        for (final stat in report)
          {'id': stat.id, 'type': stat.type, 'values': stat.values},
      ];
      final parsedPath = parseSelectedConnectionPath(flatStats);
      if (parsedPath != null &&
          parsedPath.tier != _iceConnectionPath.tier) {
        DiaryLog.instance.add('连接路径层级 '
            '${_iceConnectionPath.tier.name} -> ${parsedPath.tier.name} '
            '本地候选=${parsedPath.local?.type ?? '?'} '
            '远端候选=${parsedPath.remote?.type ?? '?'}');
        _iceConnectionPath = parsedPath;
      } else if (parsedPath != null) {
        // 层级没变也刷新两端 candidate 明细（地址可能已切换）。
        _iceConnectionPath = parsedPath;
      }
      var bytes = 0;
      var isVideoBytes = false;
      var framesDecoded = -1;
      var framesEncoded = -1;
      // RTT 只认 selected/nominated 的 pair，与路径层级同口径；
      // 旧写法任一 candidate-pair 的 RTT 都收，多 pair 时会把
      // 没在跑流量的那条延迟显示出来。优先级与
      // parseSelectedConnectionPath 对齐，实在没有标记时才退回
      // 任一 succeeded pair。
      var bestPairScore = -1;
      var bestPairRttMs = 0;
      for (final stat in report) {
        final values = stat.values;
        if (stat.type == 'candidate-pair') {
          final rtt = values['currentRoundTripTime'];
          if (rtt is num && rtt > 0) {
            final score = values['selected'] == true
                ? 3
                : (values['nominated'] == true &&
                        values['state'] == 'succeeded')
                    ? 2
                    : values['state'] == 'succeeded'
                        ? 1
                        : 0;
            if (score > bestPairScore) {
              bestPairScore = score;
              bestPairRttMs = (rtt * 1000).round();
            }
          }
        } else if (stat.type == 'inbound-rtp' || stat.type == 'outbound-rtp') {
          if ('${values['kind'] ?? values['mediaType'] ?? 'video'}' ==
              'video') {
            final b = values['bytesReceived'] ?? values['bytesSent'];
            if (b is num) {
              bytes = b.toInt();
              isVideoBytes = true;
            }
            final fps = values['framesPerSecond'];
            if (fps is num) statsFps = fps.toDouble();
            final decoded = values['framesDecoded'];
            if (decoded is num) framesDecoded = decoded.toInt();
            final encoded = values['framesEncoded'];
            if (encoded is num) framesEncoded = encoded.toInt();
          }
        } else if (stat.type == 'track' || stat.type == 'media-source') {
          final w = values['frameWidth'];
          final h = values['frameHeight'];
          if (w is num && h is num && w > 0) {
            statsWidth = w.toInt();
            statsHeight = h.toInt();
          }
        }
      }
      final rendererWidth = remoteRenderer.videoWidth;
      if (rendererWidth > 0) {
        statsWidth = rendererWidth;
        statsHeight = remoteRenderer.videoHeight;
        if (!_directVideoSeen) {
          _directVideoSeen = true;
          _lastDirectFrameAt = DateTime.now();
          DiaryLog.instance.add(
              '直连首帧证据 renderer=${rendererWidth}x${remoteRenderer.videoHeight}');
        }
      }
      // framesDecoded 增长是主控端最硬的出帧证据；停涨即画面冻结，
      // 看门狗据此判断直连是否还“活着”。
      if (framesDecoded >= 0) {
        _directStatsSeen = true;
        final delta = framesDecoded - _lastFramesDecoded;
        if (delta >= 3) {
          // 1 秒内至少 3 帧才算真出帧；单关键帧不许续命/停中继。
          if (!_directVideoSeen) {
            DiaryLog.instance.add('直连首帧证据 framesDecoded=$framesDecoded');
          }
          _directVideoSeen = true;
          _lastDirectFrameAt = DateTime.now();
          if (_directStreakPolls == 0) {
            _directStreakSince = DateTime.now();
            _directStreakStartDecoded = _lastFramesDecoded;
          }
          _directStreakPolls++;
        } else {
          _clearDirectStreak();
        }
        _lastFramesDecoded = framesDecoded;
      }
      if (framesEncoded >= 0) _lastFramesEncoded = framesEncoded;
      // 两端帧数/字节节流日志（10 秒一条）：出问题时能分清是
      // 被控没发、主控没收，还是收了没解码。
      final nowLog = DateTime.now();
      if (_lastStatsLogAt == null ||
          nowLog.difference(_lastStatsLogAt!).inSeconds >= 10) {
        _lastStatsLogAt = nowLog;
        DiaryLog.instance.add(_isHost
            ? '直连出站 framesEncoded=$_lastFramesEncoded bytes=$bytes '
                '中继出站帧=$_relayTxFrames 字节=$_relayTxBytes'
            : '直连入站 framesDecoded=$_lastFramesDecoded bytes=$bytes '
                'renderer宽=$rendererWidth '
                '中继入站帧=$_relayRxFrames 字节=$_relayRxBytes '
                '丢弃=$_relayRxDropped');
      }
      if (isVideoBytes && _statsLastAt != null) {
        final seconds =
            DateTime.now().difference(_statsLastAt!).inMilliseconds / 1000;
        if (seconds > 0 && bytes >= _statsLastBytes) {
          statsBitrateKbps =
              ((bytes - _statsLastBytes) * 8 / seconds / 1000).round();
        }
      }
      if (isVideoBytes) {
        _statsLastBytes = bytes;
        _statsLastAt = DateTime.now();
      }
      if (bestPairRttMs > 0) statsRttMs = bestPairRttMs;
      _applyAdaptiveBitrate();
      _notify();
    } catch (_) {
      // stats 拿不到不影响会话。
    } finally {
      _statsPolling = false;
    }
  }

  /// 自适应码率（被控发送端）：延迟高就降一档保流畅，
  /// 持续良好才升一档，避免来回跳。
  void _applyAdaptiveBitrate() {
    if (!adaptiveBitrate || !_isHost || _videoSender == null) return;
    const order = [
      QualityPreset.smooth,
      QualityPreset.balanced,
      QualityPreset.hd,
    ];
    final index = order.indexOf(qualityPreset);
    if (statsRttMs > 400 && index > 0) {
      _goodStatsStreak = 0;
      unawaited(_applyEncodingParameters(_videoSender!, order[index - 1]));
      qualityPreset = order[index - 1];
      DiaryLog.instance.add('自适应降档到 ${qualityPreset.label}');
    } else if (statsRttMs > 0 && statsRttMs < 150) {
      _goodStatsStreak++;
      if (_goodStatsStreak >= 5 && index < order.length - 1) {
        _goodStatsStreak = 0;
        qualityPreset = order[index + 1];
        unawaited(_applyEncodingParameters(_videoSender!, qualityPreset));
        DiaryLog.instance.add('自适应升档到 ${qualityPreset.label}');
      }
    } else {
      _goodStatsStreak = 0;
    }
  }

  /// 多显示器：枚举本机屏幕源（桌面端），供被控端切换共享哪块屏。
  Future<List<DesktopCapturerSource>> listScreens() async {
    if (!isDesktop) return const [];
    try {
      return await desktopCapturer.getSources(types: [SourceType.Screen]);
    } catch (_) {
      return const [];
    }
  }

  /// 主控端：输入对方设备号 + 密码发起连接。
  Future<void> connectTo(String remoteId, String password) async {
    if (signalingState != SignalingConnectionState.connected) {
      // 信令未连时 offer 会被直接丢弃，假装连接只会一直等不到画面。
      // 保持 idle：信令恢复时状态文案会自动跟回「在线，等待连接」。
      _setState(SessionState.idle, '$signalingStatusText，请稍后再试');
      return;
    }
    await _teardownPeer();
    _isHost = false;
    _authenticated = false;
    // 新会话：中继闩锁/序号/计数全部重置，上一场残留不许影响这一场。
    _resetRelayState();
    _viewerSessionActive = true;
    _viewerSessionStartedAt = DateTime.now();
    _remoteId = remoteId.replaceAll(' ', '');
    _remotePassword = password;
    DiaryLog.instance.add('发起连接 对方=$_remoteId');
    _setState(SessionState.connecting, '正在连接 $_remoteId …');
    _pc = await _createPeer();
    _dataChannel = await _pc!.createDataChannel(
      'control',
      RTCDataChannelInit(),
    );
    _bindDataChannel(_dataChannel!);
    _fileChannel = await _pc!.createDataChannel(
      'file',
      RTCDataChannelInit(),
    );
    _bindFileChannel(_fileChannel!);
    await _pc!.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );
    final offer = await _pc!.createOffer();
    await _pc!.setLocalDescription(offer);
    signaling.send(_remoteId, {'kind': 'offer', 'v': 1, 'sdp': offer.toMap()});
    // 连接即并行启动中继保底，不等直连失败/无画面判定：
    // 2026-12-11 真机 0.2.6 台式机日志实锤——直连 framesDecoded
    // 在涨（看门狗判“直连活着”直接 return），relay_hello 一次
    // 都没发，但用户屏幕上就是没画面（解码≠显示）。中继帧先
    // 顶上显示，直连持续出帧过试用期且 renderer 真有尺寸后
    // 才停中继切换。
    _startRelayFallback(reason: '连接即并行中继保底');
    // 无画面看门狗：以“有没有画面”为准，不以鉴权为准。
    // 旧版条件是 !_authenticated，0.2.4 真机鉴权过了、ICE 也通了，
    // 却一帧没出，于是永远不切中继、手机黑屏。看门狗周期检查
    // videoWidth/framesDecoded 与中继帧，任一出画面即停手；
    // 直连真出首帧才停中继。
    _startPictureWatchdog();
    _connectTimer?.cancel();
    _connectTimer = Timer(const Duration(seconds: 45), () {
      final hasPicture = _directVideoSeen || _lastRelayFrameAt != null;
      if (_viewerSessionActive && !hasPicture) {
        DiaryLog.instance.add('连接超时：45秒无任何画面 '
            '鉴权=$_authenticated renderer宽=${remoteRenderer.videoWidth} '
            '中继入站帧=$_relayRxFrames 丢弃=$_relayRxDropped');
        DiaryLog.instance.autoUpload('连接超时无画面');
        _viewerSessionActive = false;
        _pictureWatchdogTimer?.cancel();
        _pictureWatchdogTimer = null;
        _setState(SessionState.failed, '连接超时：一直没有画面（直连与中继均无帧）');
      }
    });
  }

  Future<void> _onSignal(Map<String, dynamic> msg) async {
    final kind = msg['kind'] as String?;
    final from = msg['from'] as String? ?? '';
    try {
      // relay_frame/relay_input 高频不逐条记（帧/输入计数另有汇总），
      // 否则 500 条日志环几分钟被刷爆、关键证据被挤出。
      if (kind != 'relay_frame' && kind != 'relay_input') {
        DiaryLog.instance.add('收到信令 $kind from=$from');
      }
      // 会话进行中只认当前对端的后续信令，防第三个设备注入 answer/ICE
      // 干扰现有连接（新 offer 是新连接请求，单独在 offer 分支处理）。
      if (_pc != null &&
          from != _remoteId &&
          kind != 'offer' &&
          kind != 'relay_hello') {
        return;
      }
      switch (kind) {
        case 'peer_offline':
          // 对方已离线：立刻停中继抓帧，绝不继续空发帧——空发每帧
          // 都招来一条 peer_offline 错误，日志环被刷爆且白耗带宽
          // （2026-12-11 真机 diary 实锤：手机掉线后帧流又空发数十秒）。
          _stopRelayCapture();
          _pictureWatchdogTimer?.cancel();
          _pictureWatchdogTimer = null;
          if (_isHost) {
            // 被控端：对方走了就回在线待机，等下一次连接，
            // 不把自己标成 failed 卡住后续连接。
            await _teardownPeer();
            _setState(SessionState.idle, '对方已离线，在线等待连接');
          } else {
            _setState(SessionState.failed, '对方不在线（未注册到信令服务器）');
          }
          DiaryLog.instance.autoUpload('对方不在线');
          break;
        case 'bye':
          // 对端主动挂断：拆本地资源回在线待机，不必等连接状态超时。
          if (from == _remoteId) {
            await _teardownPeer();
            _setState(SessionState.idle, '对方已断开，在线等待连接');
          }
          break;
        case 'presence_query':
          // 在线探测：回一个 presence 帧让对方设备列表显示在线。
          signaling.send(from, {'kind': 'presence', 'v': 1});
          break;
        case 'presence':
          onPresenceChanged?.call(from, true);
          break;
        case 'offer':
          // 被控端收到连接请求；主控端收到被控端共享画面后的重协商 offer。
          if (_pc == null) {
            await _teardownPeer();
            _isHost = true;
            _authenticated = false;
            _resetRelayState();
            _remoteId = from;
            _setState(SessionState.authenticating, '收到连接请求，校验密码…');
            _pc = await _createPeer();
          }
          final sdp = msg['sdp'] as Map<String, dynamic>;
          await _pc!.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushIce();
          final answer = await _pc!.createAnswer();
          await _pc!.setLocalDescription(answer);
          signaling.send(
              _remoteId, {'kind': 'answer', 'v': 1, 'sdp': answer.toMap()});
          break;
        case 'answer':
          final sdp = msg['sdp'] as Map<String, dynamic>;
          await _pc?.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushIce();
          break;
        case 'relay_hello':
          await _onRelayHello(from, msg['appVersion'] as String? ?? '未知');
          break;
        case 'relay_challenge':
          if (!_isHost && from == _remoteId) {
            final response = DeviceIdentity.respond(
              _remoteId,
              _remotePassword,
              msg['challenge'] as String? ?? '',
            );
            signaling.send(_remoteId, {
              'kind': 'relay_auth',
              'v': 1,
              'response': response,
            });
            _setState(SessionState.authenticating, '中继模式密码校验中…');
          }
          break;
        case 'relay_auth':
          await _onRelayAuth(from, msg['response'] as String? ?? '');
          break;
        case 'relay_auth_result':
          if (!_isHost && from == _remoteId) {
            if (msg['ok'] == true) {
              relayMode = true;
              _authenticated = true;
              // 新鉴权纪元：被控发送序号可能从 1 重来（0.2.4）也
              // 可能续大号（0.2.5），清零对两者都接受，防 seq 活锁。
              _relayRxSeq = 0;
              DiaryLog.instance.add('中继鉴权通过，等待首帧 '
                  '（无帧看门狗将周期重发 relay_hello）');
              _setState(SessionState.connected, '中继模式（低帧率），等待画面…');
              unawaited(ConnectionHistory.record(
                remoteId: _remoteId,
                role: 'viewer',
                result: '已连接（中继）',
              ));
              _notify();
            } else {
              relayMode = false;
              _relayRequested = false;
              // 只对密码错误闩锁停手；「被控端正忙」等临时拒绝
              // 让看门狗继续重试，不许一次拒绝永久黑屏。
              if ('${msg['reason'] ?? ''}'.contains('密码')) {
                _relayAuthFailed = true;
              }
              DiaryLog.instance.add('中继鉴权失败 ${msg['reason'] ?? ''}');
              _setState(SessionState.failed, '${msg['reason'] ?? '中继鉴权失败'}');
            }
          }
          break;
        case 'relay_frame':
          if (!_isHost && from == _remoteId) {
            final frame = parseRelayFrame(msg);
            if (frame == null) {
              _relayRxDropped++;
              _logRelayDropThrottled('中继坏帧丢弃 seq=${msg['seq']}');
            } else if (!shouldAcceptRelayFrame(
              seq: frame.seq,
              lastAcceptedSeq: _relayRxSeq,
              sinceLastFrame: _lastRelayFrameAt == null
                  ? null
                  : DateTime.now().difference(_lastRelayFrameAt!),
            )) {
              // 旧帧/重帧丢弃并留痕：序号残留问题就是这样被发现的，
              // 不许再静默吞掉。
              _relayRxDropped++;
              _logRelayDropThrottled(
                  '中继旧帧丢弃 seq=${frame.seq} 已收序号=$_relayRxSeq');
            } else {
              if (frame.seq <= _relayRxSeq) {
                DiaryLog.instance.add('中继 seq 重同步 '
                    '旧=$_relayRxSeq 新=${frame.seq}');
              }
              _relayRxSeq = frame.seq;
              relayFrame = frame.jpeg;
              relayFrameWidth = frame.width;
              relayFrameHeight = frame.height;
              // 直连已证明上屏时迟到的中继帧不许把 UI 切回中继；
              // 仅解码在涨不算（0.2.6 真机：解码涨、屏幕黑、
              // 中继帧还被这道门挡在 UI 外）。
              if (!directProvenOnScreen) relayMode = true;
              _relayRxFrames++;
              _relayRxBytes += frame.jpeg.length;
              _lastRelayFrameAt = DateTime.now();
              if (_relayRxFrames == 1) {
                DiaryLog.instance.add('中继首帧到达 seq=${frame.seq} '
                    '${frame.width}x${frame.height} ${frame.jpeg.length}字节');
              } else if (_relayRxFrames % 10 == 0) {
                DiaryLog.instance.add('中继入站帧=$_relayRxFrames '
                    '字节=$_relayRxBytes seq=${frame.seq} '
                    '丢弃=$_relayRxDropped');
              }
              _relayFramesReceived++;
              final now = DateTime.now();
              _relayFpsWindowStart ??= now;
              final elapsed =
                  now.difference(_relayFpsWindowStart!).inMilliseconds;
              if (elapsed >= 2000) {
                relayFps = _relayFramesReceived * 1000 / elapsed;
                _relayFramesReceived = 0;
                _relayFpsWindowStart = now;
              }
              if (state != SessionState.connected ||
                  _relayRxFrames == 1) {
                _setState(SessionState.connected, '中继模式（低帧率），正在观看');
              } else {
                _notify();
              }
            }
          }
          break;
        case 'relay_input':
          if (_relayAuthenticated &&
              _isHost &&
              allowControl &&
              sessionAllowControl) {
            final event = (msg['event'] as Map?)?.cast<String, dynamic>();
            if (event != null) {
              final error = await InputInjector().inject(event);
              if (error != null) {
                signaling.send(_remoteId, {
                  'kind': 'relay_control',
                  'v': 1,
                  'message': {'type': 'input_error', 'message': error},
                });
              }
            }
          }
          break;
        case 'relay_control':
          if (from == _remoteId) {
            final inner = (msg['message'] as Map?)?.cast<String, dynamic>();
            if (inner != null) await _handleControlMessage(inner);
          }
          break;
        case 'relay_stop':
          if (from == _remoteId) {
            DiaryLog.instance.add('收到 relay_stop host=$_isHost');
            _stopRelayCapture();
            if (_isHost) {
              _relayAuthenticated = false;
            } else {
              // 主控收到停中继：清请求闩锁，无画面时看门狗可重新请求。
              relayMode = false;
              _relayRequested = false;
            }
          }
          break;
        case 'ice':
          final c = msg['candidate'] as Map<String, dynamic>;
          final candStr = '${c['candidate'] ?? ''}';
          final rtype =
              RegExp(r'typ (\w+)').firstMatch(candStr)?.group(1) ?? '?';
          if (_remoteIceLogged++ == 0 || rtype != 'host') {
            DiaryLog.instance.add('远端ICE候选 typ=$rtype');
          }
          final candidate = RTCIceCandidate(
            c['candidate'] as String?,
            c['sdpMid'] as String?,
            c['sdpMLineIndex'] as int?,
          );
          if (_pc == null || !_remoteDescriptionSet) {
            _pendingIce.add(candidate);
            DiaryLog.instance.add('ICE排队 ${_pendingIce.length}');
          } else {
            await _pc!.addCandidate(candidate);
          }
          break;
      }
    } catch (e) {
      // 通道已挂断时迟到的信令会在已关闭的 pc 上抛错，不打断本地收尾。
      if (_pc != null) _setState(SessionState.failed, '信令处理失败：$e');
    }
  }

  Future<void> _flushIce() async {
    final pc = _pc;
    if (pc == null) return;
    final queued = List<RTCIceCandidate>.from(_pendingIce);
    _pendingIce.clear();
    for (final c in queued) {
      try {
        await pc.addCandidate(c);
      } catch (_) {}
    }
    if (queued.isNotEmpty) DiaryLog.instance.add('ICE补加 ${queued.length}');
  }

  /// 通道守卫发送：flutter_webrtc 1.7 起通道 close 后 send 直接抛错，
  /// 所有发送都先查 state 并兜住异常，关通道竞态不许炸会话。
  bool _sendOn(RTCDataChannel? channel, RTCDataChannelMessage message) {
    if (channel == null ||
        channel.state != RTCDataChannelState.RTCDataChannelOpen) {
      return false;
    }
    try {
      channel.send(message);
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _sendControl(Map<String, dynamic> message) {
    if (_sendOn(_dataChannel, RTCDataChannelMessage(jsonEncode(message)))) {
      return true;
    }
    // 数据通道没开但中继已鉴权：控制消息走信令中继。
    if ((relayMode || _relayAuthenticated) && _remoteId.isNotEmpty) {
      signaling.send(_remoteId, {
        'kind': 'relay_control',
        'v': 1,
        'message': message,
      });
      return true;
    }
    return false;
  }

  bool _sendFileMessage(RTCDataChannelMessage message) =>
      _sendOn(_fileChannel, message);

  void _bindFileChannel(RTCDataChannel channel) {
    // enabled 门控：auth 通过前保持 false，未鉴权不收文件。
    fileTransfer.enabled = _authenticated;
    fileTransfer.attachSender(_sendFileMessage);
    channel.onBufferedAmountChange = (currentAmount, changedAmount) {
      _fileBufferedAmount = currentAmount;
    };
    channel.onMessage = (message) {
      unawaited(fileTransfer.handleMessage(message));
    };
  }

  void _bindDataChannel(RTCDataChannel channel) {
    channel.onDataChannelState = (s) {
      if (s != RTCDataChannelState.RTCDataChannelOpen) return;
      if (_isHost) {
        _challenge = identity.makeChallenge();
        _sendOn(
          channel,
          RTCDataChannelMessage(
            jsonEncode({'type': 'challenge', 'challenge': _challenge}),
          ),
        );
      }
    };
    channel.onMessage = (message) async {
      if (message.isBinary) return; // 二进制帧只走 file 通道。
      final Map<String, dynamic> data;
      try {
        data = jsonDecode(message.text) as Map<String, dynamic>;
      } on FormatException {
        return;
      }
      switch (data['type']) {
        case 'challenge':
          final response = DeviceIdentity.respond(
            _remoteId,
            _remotePassword,
            data['challenge'] as String,
          );
          _sendOn(
            channel,
            RTCDataChannelMessage(
              jsonEncode({'type': 'auth', 'response': response}),
            ),
          );
          _setState(SessionState.authenticating, '密码校验中…');
          break;
        case 'auth':
          if (_authLocked) {
            _sendOn(
              channel,
              RTCDataChannelMessage(jsonEncode({
                'type': 'auth_result',
                'ok': false,
                'reason': '密码错误次数过多，被控端已临时锁定，请稍后再试',
              })),
            );
            await hangUp(
              endState: SessionState.idle,
              endText: '已锁定：拒绝 $_remoteId 的连接',
            );
            break;
          }
          final ok = identity.verifyResponse(
            _challenge,
            data['response'] as String,
          );
          if (!ok) {
            // 防爆破：连错递增延迟，5 次锁定 60 秒。
            _authFailures++;
            unawaited(ConnectionHistory.record(
              remoteId: _remoteId,
              role: 'host',
              result: '密码错误（第 $_authFailures 次）',
            ));
            if (_authFailures >= 5) {
              _authLockUntil = DateTime.now().add(const Duration(seconds: 60));
              _authFailures = 0;
              DiaryLog.instance.add('密码连错 5 次，锁定 60 秒');
            } else {
              await Future<void>.delayed(
                Duration(milliseconds: 300 * _authFailures),
              );
            }
            _sendOn(
              channel,
              RTCDataChannelMessage(
                jsonEncode({'type': 'auth_result', 'ok': false}),
              ),
            );
            await hangUp(
              endState: SessionState.failed,
              endText: '密码错误，已拒绝连接',
            );
            break;
          }
          _authFailures = 0;
          // 连接确认：非无人值守时，被控端弹窗同意了才共享。
          final consent = onConsentRequest;
          final trusted = await TrustedDevices.isTrusted(_remoteId);
          if (!unattendedAccess && !trusted && consent != null) {
            _setState(SessionState.authenticating, '等待本机确认连接…');
            final accepted = await consent(_remoteId);
            if (!accepted) {
              _sendOn(
                channel,
                RTCDataChannelMessage(jsonEncode({
                  'type': 'auth_result',
                  'ok': false,
                  'reason': '被控端拒绝了连接',
                })),
              );
              unawaited(ConnectionHistory.record(
                remoteId: _remoteId,
                role: 'host',
                result: '已拒绝连接',
              ));
              await hangUp(
                endState: SessionState.idle,
                endText: '已拒绝 $_remoteId 的连接',
              );
              break;
            }
          }
          unawaited(TrustedDevices.trust(_remoteId));
          _sendOn(
            channel,
            RTCDataChannelMessage(
              jsonEncode({'type': 'auth_result', 'ok': true}),
            ),
          );
          _setState(SessionState.connected, '校验通过，开始共享屏幕');
          unawaited(ConnectionHistory.record(
            remoteId: _remoteId,
            role: 'host',
            result: '已连接',
          ));
          await _onAuthenticated();
          await _checkAndroidControlReady();
          await _startSharing();
          break;
        case 'auth_result':
          if (data['ok'] == true) {
            _setState(SessionState.connected, '校验通过，等待画面…');
            unawaited(ConnectionHistory.record(
              remoteId: _remoteId,
              role: 'viewer',
              result: '已连接',
            ));
            await _onAuthenticated();
          } else {
            await hangUp(
              endState: SessionState.failed,
              endText: '${data['reason'] ?? '密码错误'}',
            );
          }
          break;
        case 'power':
          await _handleControlMessage(data);
          break;
        case 'chat':
          if (_authenticated) {
            final text = '${data['text'] ?? ''}';
            if (text.isNotEmpty) {
              chatLog.add((text: text, fromRemote: true));
              onChatMessage?.call(text, true);
              _notify();
            }
          }
          break;
        case 'host_notice':
          // 被控端发来的说明（如未开无障碍只能看不能控），主控端展示。
          if (_authenticated) _setNotice('${data['message'] ?? ''}');
          break;
        case 'input_error':
          if (_authenticated) _setNotice('${data['message'] ?? '对方注入失败'}');
          break;
        case 'clipboard':
        case 'clipboard_image':
          // 未鉴权不许写本机剪贴板。
          if (_authenticated) await clipboardSync.handleMessage(data);
          break;
        case 'input':
          // 未鉴权、或被控端关了“允许控制”时不许注入输入。
          if (_authenticated && allowControl && sessionAllowControl) {
            final error = await InputInjector().inject(
              (data['event'] as Map).cast<String, dynamic>(),
            );
            if (error != null) {
              // 失败原因回传主控端，不再静默吞掉。
              _sendControl({'type': 'input_error', 'message': error});
              _setNotice(error);
            }
          }
          break;
      }
    };
  }

  /// 密码校验通过后才开剪贴板与文件传输。
  Future<void> _onAuthenticated() async {
    // 主控端不取消连接计时：鉴权过不等于有画面，45 秒无帧仍要报错；
    // 出画面后计时回调自己会放行。被控端无此计时，直接取消。
    if (_isHost) _connectTimer?.cancel();
    _authenticated = true;
    fileTransfer.enabled = allowFiles && sessionAllowFiles;
    if (clipboardEnabled) await clipboardSync.start();
    // 鉴权后更要盯画面：已鉴权但无帧正是 0.2.4 黑屏的形态。
    if (!_isHost) _startPictureWatchdog();
  }

  /// Android 被控：无障碍没开就只能看不能控，第一时间告诉两端，
  /// 不再让用户对着“点不动”的画面猜。
  Future<void> _checkAndroidControlReady() async {
    if (kIsWeb || !Platform.isAndroid) return;
    final enabled = await InputInjector().isAccessibilityEnabled();
    if (!enabled) {
      const message = '被控端未启用 mydesk 无障碍服务，暂时只能看不能控';
      _setNotice(message);
      _sendControl({'type': 'host_notice', 'message': message});
    }
  }

  /// 打开本机无障碍设置页（Android 被控端 UI 按钮调用）。
  Future<void> openAccessibilitySettings() =>
      InputInjector().openAccessibilitySettings();

  Future<bool> isAccessibilityEnabled() =>
      InputInjector().isAccessibilityEnabled();

  /// 发送聊天消息（走 control 通道，需已鉴权）。
  void sendChat(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || !_authenticated) return;
    if (_sendControl({'type': 'chat', 'text': trimmed, 'v': 1})) {
      chatLog.add((text: trimmed, fromRemote: false));
      _notify();
    }
  }

  void _onFileProgress(FileTransferProgress progress) {
    // 进度按分片回调，UI 只按整百分比刷新，避免 notify 风暴。
    final percent = (progress.fraction * 100).round();
    if (percent == _lastFileProgressPercent && percent != 100) return;
    _lastFileProgressPercent = percent;
    final action =
        progress.direction == FileTransferDirection.sending ? '发送' : '接收';
    _setNotice('$action文件 ${progress.fileName}：$percent%');
    if (percent >= 100) _lastFileProgressPercent = -1;
  }

  /// 收到文件落盘：优先下载目录，其次文档目录，都拿不到才退临时目录，
  /// 统一放 mydesk 子目录，路径在 UI 明示并可定位。
  Future<void> _saveReceivedFile(ReceivedFile file) async {
    try {
      Directory? base;
      try {
        base = await getDownloadsDirectory();
      } catch (_) {
        base = null;
      }
      base ??= await getApplicationDocumentsDirectory();
      final dir = Directory(
        '${base.path}${Platform.pathSeparator}mydesk',
      );
      await dir.create(recursive: true);
      var target = File('${dir.path}${Platform.pathSeparator}${file.name}');
      if (await target.exists()) {
        final stamp = DateTime.now().millisecondsSinceEpoch;
        target = File(
          '${dir.path}${Platform.pathSeparator}$stamp-${file.name}',
        );
      }
      await target.writeAsBytes(file.bytes, flush: true);
      lastReceivedFilePath = target.path;
      _setNotice('已收到文件 ${file.name}，保存到 ${target.path}');
    } catch (e) {
      _setNotice('收到文件 ${file.name} 但保存失败：$e');
    }
  }

  /// 发送文件（选文件 UI 待 file_picker 接入后调用；未鉴权会被拒绝）。
  Future<void> sendFile(String name, Uint8List bytes) =>
      fileTransfer.sendFile(name: name, bytes: bytes);

  /// 被控端共享屏幕。桌面端走 getDisplayMedia；
  /// 移动端需系统授权（Android 录屏授权 / iOS 广播扩展），失败时明示。
  Future<void> _startSharing() async {
    final pc = _pc;
    if (pc == null) return;
    // Windows 被控不再走 WebRTC 采集：2026-12-11 真机 0.2.7/0.2.8
    // 连接后进程原生崩溃消失（ucrtbase 0xc0000409、peers 掉 0），
    // 直连采集把中继保底一起拖死、手机一帧都收不到。Windows 改
    // 原生 GDI 抓屏 + 中继帧流（输入/聊天/剪贴板走 relay 通道），
    // 画面第一优先；直连视频待采集崩溃定位后再恢复。
    if (!kIsWeb && Platform.isWindows) {
      DiaryLog.instance.add('Windows 被控：原生抓屏中继模式，跳过 WebRTC 采集防崩溃');
      _setState(SessionState.connected, '已连接，原生抓屏中继共享中');
      return;
    }
    try {
      // iOS 必须先由用户在系统广播面板里启动 ReplayKit 广播扩展，
      // getDisplayMedia 才有可能拿到画面；选择器都拉不起来就明示失败，
      // 不假装在共享。
      if (!kIsWeb && Platform.isIOS) {
        final pickerShown = await ScreenBroadcast.instance.startBroadcast();
        if (!pickerShown) {
          _setState(SessionState.failed, 'iOS 屏幕广播未启动：系统广播选择器不可用');
          return;
        }
      }
      qualityPreset = await QualitySettings.load();
      // 中继已在捕获时复用同一路流，不重复采集。
      await _ensureLocalStream();
      DiaryLog.instance
          .add('屏幕捕获成功 tracks=${_localStream!.getTracks().length}');
      // 等授权期间已挂断：停掉刚拿到的流，不往已关闭的 pc 上加轨道。
      if (_pc != pc) {
        for (final track in _localStream!.getTracks()) {
          await track.stop();
        }
        await _localStream!.dispose();
        _localStream = null;
        _captureFuture = null;
        return;
      }
      for (final track in _localStream!.getTracks()) {
        final sender = await pc.addTrack(track, _localStream!);
        if (track.kind == 'video') {
          _videoSender = sender;
          await _applyEncodingParameters(sender, qualityPreset);
        }
      }
      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      signaling
          .send(_remoteId, {'kind': 'offer', 'v': 1, 'sdp': offer.toMap()});
    } catch (e) {
      _setState(SessionState.failed, '屏幕共享启动失败：$e');
    }
  }

  /// 采集屏幕：桌面多显示器按 [selectedSourceId] 选源；
  /// 开了声音先按带音频采集，平台不支持时自动退回无声，不整场失败。
  Future<MediaStream> _ensureLocalStream() {
    if (_localStream != null) return Future.value(_localStream);
    return _captureFuture ??= _captureDisplay().then((stream) {
      _localStream = stream;
      _captureFuture = null;
      return stream;
    }, onError: (Object e) {
      _captureFuture = null;
      throw e;
    });
  }

  Future<MediaStream> _captureDisplay() async {
    final constraints = qualityPreset.displayMediaConstraints;
    if (isDesktop) {
      // 未选源时自动选第一块屏幕，并用插件要求的 deviceId.exact 格式；
      // 之前不带 deviceId 时 Windows 捕获可能拿到黑帧。
      var sourceId = selectedSourceId;
      if (sourceId.isEmpty) {
        final screens = await listScreens();
        if (screens.isNotEmpty) sourceId = screens.first.id;
      }
      if (sourceId.isNotEmpty) {
        final video = Map<String, dynamic>.from(
          constraints['video'] as Map,
        );
        video['deviceId'] = {'exact': sourceId};
        video['mandatory'] = {
          'frameRate': qualityPreset.frameRate.toDouble(),
        };
        constraints['video'] = video;
        DiaryLog.instance.add('屏幕捕获源 $sourceId');
      }
    }
    if (audioEnabled) {
      final withAudio = Map<String, dynamic>.from(constraints);
      withAudio['audio'] = true;
      try {
        return await navigator.mediaDevices.getDisplayMedia(withAudio);
      } catch (_) {
        // 多数桌面平台 getDisplayMedia 不给系统声，退回无声继续。
        DiaryLog.instance.add('带音频采集失败，退回无声共享');
      }
    }
    return navigator.mediaDevices.getDisplayMedia(constraints);
  }

  /// 把画质档位的编码参数填进 sender 的 encodings[0]。
  /// 协商前个别平台会拒绝 setParameters，失败静默、连接建立后再补设。
  Future<void> _applyEncodingParameters(
    RTCRtpSender sender,
    QualityPreset preset,
  ) async {
    try {
      final parameters = sender.parameters;
      final encodings = parameters.encodings;
      if (encodings == null || encodings.isEmpty) return;
      final encoding = encodings.first;
      encoding.maxBitrate = preset.maxBitrateBps;
      encoding.minBitrate = preset.minBitrateBps;
      encoding.maxFramerate = preset.frameRate;
      await sender.setParameters(parameters);
    } catch (_) {
      return;
    }
  }

  /// 主控端发送鼠标/键盘事件（坐标为 0~1 归一化）。
  /// 通道未 open 或已关闭时直接丢弃，不抛错（1.7 起 close 后 send 抛错）。
  /// 远程声音开关：直连时开关远端音频轨；中继无音频轨则无效果。
  void setRemoteAudioEnabled(bool enabled) {
    final stream = remoteRenderer.srcObject;
    if (stream == null) return;
    for (final track in stream.getAudioTracks()) {
      track.enabled = enabled;
    }
  }

  /// 远程电源操作（重启/关机）：经已鉴权控制通道发送，被控端执行。
  void sendPowerAction(String action) {
    _sendControl({'type': 'power', 'action': action});
  }

  void sendInput(Map<String, dynamic> event) {
    if (viewOnly) return;
    if (_dataChannel?.state == RTCDataChannelState.RTCDataChannelOpen) {
      _sendControl({'type': 'input', 'event': event});
    } else if (relayMode && _remoteId.isNotEmpty) {
      // move 合并节流：拖动事件可达 60/s，服务器非中继桶 10/s
      // 超限直接断 WS。只保留最新坐标 125ms 发一条；
      // down/up/click/key 立即发且先冲掉待发 move 保顺序。
      if (event['type'] == 'move') {
        _pendingRelayMove = event;
        final last = _lastRelayMoveAt;
        final wait = last == null
            ? Duration.zero
            : const Duration(milliseconds: 125) -
                DateTime.now().difference(last);
        if (wait <= Duration.zero) {
          _flushRelayMove();
        } else {
          _relayMoveTimer ??= Timer(wait, _flushRelayMove);
        }
        return;
      }
      _flushRelayMove();
      _sendRelayInput(event);
    }
  }

  void _sendRelayInput(Map<String, dynamic> event) {
    signaling.send(_remoteId, {'kind': 'relay_input', 'v': 1, 'event': event});
  }

  void _flushRelayMove() {
    _relayMoveTimer?.cancel();
    _relayMoveTimer = null;
    final move = _pendingRelayMove;
    _pendingRelayMove = null;
    if (move == null || _remoteId.isEmpty) return;
    _lastRelayMoveAt = DateTime.now();
    _sendRelayInput(move);
  }

  /// 释放本次会话的 peer 资源；信令保持在线，可继续被连/再连。
  Future<void> _teardownPeer() async {
    _connectTimer?.cancel();
    _pictureWatchdogTimer?.cancel();
    _pictureWatchdogTimer = null;
    _viewerSessionActive = false;
    _viewerSessionStartedAt = null;
    // 断开即重置全部中继闩锁/序号/计数：下一场连接从干净状态开始。
    _resetRelayState();
    _iceGraceTimer?.cancel();
    _stopStats();
    _remoteDescriptionSet = false;
    _pendingIce.clear();
    clipboardSync.stop();
    fileTransfer.enabled = false;
    fileTransfer.dispose();
    _authenticated = false;
    _videoSender = null;
    final stream = _localStream;
    _localStream = null;
    if (stream != null) {
      for (final track in stream.getTracks()) {
        try {
          await track.stop();
        } catch (_) {
          continue;
        }
      }
      try {
        await stream.dispose();
      } catch (_) {
        // 轨道已停时 dispose 可能报错，不阻塞后续释放。
      }
    }
    final dataChannel = _dataChannel;
    final fileChannel = _fileChannel;
    final pc = _pc;
    _dataChannel = null;
    _fileChannel = null;
    _pc = null;
    for (final channel in [dataChannel, fileChannel]) {
      if (channel == null) continue;
      try {
        await channel.close();
      } catch (_) {
        continue;
      }
    }
    if (pc != null) {
      try {
        await pc.close();
      } catch (_) {
        // 已关闭的 pc 重复 close 可能报错，继续 dispose。
      }
      try {
        await pc.dispose();
      } catch (_) {
        // dispose 失败不阻塞状态收尾。
      }
    }
    try {
      remoteRenderer.srcObject = null;
    } catch (_) {
      return;
    }
  }

  Future<void> hangUp({
    SessionState endState = SessionState.idle,
    String endText = '已断开',
  }) async {
    // 先通知对端再拆本地，让对方立刻回到待机而不是等超时。
    if (_remoteId.isNotEmpty &&
        signalingState == SignalingConnectionState.connected) {
      try {
        signaling.send(_remoteId, {'kind': 'bye', 'v': 1});
      } catch (_) {
        // 信令发不出去不阻塞本地挂断。
      }
      if (_authenticated) {
        unawaited(ConnectionHistory.record(
          remoteId: _remoteId,
          role: _isHost ? 'host' : 'viewer',
          result: '已断开',
        ));
      }
    }
    // 中继状态由 _teardownPeer 统一重置（含帧/序号/闩锁）。
    await _teardownPeer();
    _setState(endState, endText);
  }

  // ---- wss 中继保底 ----

  /// 重置全部中继状态：闩锁、双向序号、计数、帧缓存、直连证据。
  /// 断开（hangUp/bye/teardown）与新会话（connectTo/offer/新
  /// relay_hello）都必须走这里，残留状态曾让第二次连接无画面。
  void _resetRelayState() {
    _stopRelayCapture();
    // 新会话/断开：连接路径层级一并回到未知，不带上一场残留。
    _resetConnectionPath();
    relayMode = false;
    relayFrame = null;
    relayFrameWidth = 0;
    relayFrameHeight = 0;
    relayFps = 0;
    _relayAuthenticated = false;
    _relayRequested = false;
    _relayAuthFailed = false;
    _relayChallenge = '';
    _relayTxSeq = 0;
    _relayRxSeq = 0;
    _relayTxFrames = 0;
    _relayTxBytes = 0;
    _relayRxFrames = 0;
    _relayRxBytes = 0;
    _relayRxDropped = 0;
    _relayFramesReceived = 0;
    _relayFpsWindowStart = null;
    _relayCaptureFailures = 0;
    _lastRelayHelloAt = null;
    _lastRelayFrameAt = null;
    _lastRelayDropLogAt = null;
    _directVideoSeen = false;
    _directStatsSeen = false;
    _clearDirectStreak();
    _relayStoppedForDirect = false;
    _lastFramesDecoded = 0;
    _lastFramesEncoded = 0;
    _lastDirectFrameAt = null;
    _lastStatsLogAt = null;
    _relayWidth = 1280;
    _relayQuality = 58;
  }

  /// 直连画面是否“活着”：有 stats 时以 framesDecoded 近 10 秒内
  /// 增长为准（防冻结帧冒充有画面）；无 stats 时退化为
  /// renderer 宽>0。
  bool get _directPictureLive {
    // 只认 framesDecoded 持续增长（近 2.5 秒内有 >=3帧/秒的轮询）。
    // renderer 宽>0 永不归零、单关键帧也能刷宽，绝不作活着证据；
    // 拿不到 framesDecoded 的平台就双路并行中继常开，正确性优先。
    if (!_directStatsSeen) return false;
    final last = _lastDirectFrameAt;
    return last != null &&
        DateTime.now().difference(last) <
            const Duration(milliseconds: 2500);
  }

  /// 供 UI 判「真有画面」（新鲜度），不用陈旧 videoWidth。
  bool get directPictureLive => _directPictureLive;
  bool get relayPictureLive => _relayPictureLive;

  /// 直连是否已证明持续出帧且真上屏（renderer 有尺寸）。
  /// UI 显示中继帧的门控：未证明前中继帧盖上层显示，
  /// 解码在涨但没上屏时用户至少看得见中继画面。
  bool get directProvenOnScreen =>
      _directProbationPassed && remoteRenderer.videoWidth > 0;
  // 2026-12-12 23:11 真机 0.2.17 双端：手机版本证实 0.2.17、
  // 台式机出站 84 帧真画面（首帧平均 RGB=347），手机仍黑。
  // 旧门控 relayMode/directProven 任一翻转就把 UI 切回黑的
  // RTCVideoView（Windows 被控根本不发 WebRTC 视频轨）。
  // 改为：中继帧新鲜（6 秒内到过）就必显示中继帧，不看直连
  // 证明；中继断流后才回直连视图。
  // 粘性显示：中继帧一旦到过就一直顶画面，直到直连真活着
  // （framesDecoded 持续增长）才让位。旧逻辑帧超过 6 秒没到
  // 就翻回黑的 RTCVideoView（Windows 被控不发视频轨），
  // 帧流一抖用户就见纯黑、诊断角标也跟着消失无从查起。
  bool get showRelayFrame =>
      relayFrame != null && (_relayPictureLive || !_directPictureLive);

  /// 帧诊断常显数据（UI 角标）：入站/丢弃/最近帧字节/帧龄秒。
  int get relayRxFrames => _relayRxFrames;
  int get relayRxDropped => _relayRxDropped;
  int get relayLastFrameBytes => _lastRelayFrameBytes;
  int get relayFrameAgeSeconds => _lastRelayFrameAt == null
      ? -1
      : DateTime.now().difference(_lastRelayFrameAt!).inSeconds;

  bool get _relayPictureLive {
    final last = _lastRelayFrameAt;
    return last != null && DateTime.now().difference(last).inSeconds < 6;
  }

  void _logRelayDropThrottled(String message) {
    final now = DateTime.now();
    if (_lastRelayDropLogAt != null &&
        now.difference(_lastRelayDropLogAt!).inSeconds < 5) {
      return;
    }
    _lastRelayDropLogAt = now;
    DiaryLog.instance.add('$message（累计丢弃=$_relayRxDropped）');
  }

  /// 启动无画面看门狗（主控端，幂等）：连接后每 2 秒检查一次。
  void _startPictureWatchdog() {
    if (_isHost || _disposed || !_viewerSessionActive) return;
    if (_pictureWatchdogTimer != null) return;
    _pictureWatchdogTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _checkPictureWatchdog();
    });
  }

  /// 无画面看门狗本体：以画面为准，不以鉴权/ICE/onTrack 为准。
  ///
  /// - 直连真出帧且活着：停中继（只停一次，清请求闩锁以便直连
  ///   后续冻结时能重新请求）。
  /// - 中继帧在流：什么都不做。
  /// - 两边都没画面：给直连 4 秒宽限后启动中继（哪怕已鉴权）；
  ///   已请求但无帧（hello 丢失/被控没发帧/鉴权后无首帧）时，
  ///   每 4 秒重发 relay_hello，直到出帧或鉴权被拒。
  void _checkPictureWatchdog() {
    if (_disposed || _isHost || !_viewerSessionActive) return;
    if (state == SessionState.idle || state == SessionState.failed) return;
    if (_directPictureLive) {
      // 直连解码在涨≠用户看得见：renderer 没尺寸时画面根本没
      // 上屏，中继必须继续跑并显示（0.2.6 真机断点：看门狗在
      // 这里直接 return，relay_hello 从未发出）。
      if (!_relayRequested && !_relayAuthFailed) {
        _startRelayFallback(reason: '直连解码中但未确认上屏，并行中继');
        return;
      }
      // 永不 relay_stop：videoWidth>0 只是轨道元数据，证明不了
      // 上屏；停了中继又回不来正是闪一下黑的根因。中继常开
      // 保底，UI 在直连证明后优先显示直连帧即可。
      if (_directProbationPassed && relayMode) {
        relayMode = false;
        DiaryLog.instance.add('直连持续出帧5秒，中继转后台保底（不停）');
        _setState(SessionState.connected, '已连接，正在观看（直连）');
        _notify();
      }
      // 直连解码涨但中继零帧：周期重发 hello，不许盲区 return。
      if (!_relayPictureLive && !_relayAuthFailed) {
        final lastHello = _lastRelayHelloAt;
        if (lastHello == null ||
            DateTime.now().difference(lastHello).inSeconds >= 4) {
          DiaryLog.instance.add('直连解码中但中继无帧，重发 relay_hello '
              '中继入站帧=$_relayRxFrames renderer宽=${remoteRenderer.videoWidth}');
          _sendRelayHello();
        }
      }
      return;
    }
    if (_relayStoppedForDirect) {
      // 直连冻结 >2.5 秒：立刻回中继，先顶上保留的最后一帧，
      // 黑屏窗口归零；直连恢复须重新走 5 秒试用期，防振荡。
      _relayStoppedForDirect = false;
      _clearDirectStreak();
      relayMode = true;
      DiaryLog.instance.add('直连冻结，回中继 '
          'framesDecoded=$_lastFramesDecoded');
      _notify();
      _sendRelayHello();
      return;
    }
    if (_relayPictureLive) return;
    if (_relayAuthFailed) return;
    final startedAt = _viewerSessionStartedAt;
    final elapsedMs = startedAt == null
        ? 999999
        : DateTime.now().difference(startedAt).inMilliseconds;
    // 直连宽限：刚发起连接先给直连 4 秒，超时无画面立即并行中继。
    if (!_relayRequested && elapsedMs < 4000) return;
    if (!_relayRequested) {
      _startRelayFallback(reason: _authenticated ? '已鉴权但无画面' : '直连无画面');
      return;
    }
    // 手机端可见诊断：无帧超过 12 秒把断点写进状态栏，
    // 不让用户对着黑屏猜（鉴权过了没、入站几帧、直连解码多少）。
    if (elapsedMs > 12000 && _relayRxFrames == 0) {
      final diag = '中继无帧：鉴权=${_authenticated ? '已通过' : '未通过'} '
          '入站帧=0 直连解码=$_lastFramesDecoded '
          '（被控端可能已离线/崩溃）';
      if (statusText != diag) {
        _setState(
            _authenticated ? SessionState.connected : SessionState.connecting,
            diag);
      }
    }
    // 已请求中继但仍无帧：周期重发 hello（旧版只发一次，
    // hello/挑战/首帧任一环节丢了就永远黑屏）。
    final lastHello = _lastRelayHelloAt;
    if (lastHello == null ||
        DateTime.now().difference(lastHello).inSeconds >= 4) {
      DiaryLog.instance.add('中继无帧，重发 relay_hello '
          '鉴权=$_authenticated 中继入站帧=$_relayRxFrames '
          'renderer宽=${remoteRenderer.videoWidth}');
      _sendRelayHello();
    }
  }

  void _sendRelayHello() {
    _relayRequested = true;
    _lastRelayHelloAt = DateTime.now();
    signaling.send(_remoteId, {
      'kind': 'relay_hello',
      'v': 1,
      'appVersion': DiaryLog.instance.appVersion,
    });
  }

  void _startRelayFallback({required String reason}) {
    if (_isHost || _remoteId.isEmpty || _relayRequested) return;
    if (_relayAuthFailed) return;
    if (signalingState != SignalingConnectionState.connected) {
      _logRelayDropThrottled('想启动中继但信令未连接（$reason），等信令恢复后看门狗重试');
      return;
    }
    DiaryLog.instance.add('启动中继保底：$reason '
        '鉴权=$_authenticated renderer宽=${remoteRenderer.videoWidth}');
    _setState(
      _authenticated ? SessionState.connected : SessionState.connecting,
      '$reason，切换中继模式…',
    );
    _sendRelayHello();
    _startPictureWatchdog();
  }

  Future<void> _onRelayHello(String from, String peerVersion) async {
    DiaryLog.instance.add('收到 relay_hello from=$from 对端版本=$peerVersion');
    // 会话已被别的设备占用时拒绝，不抢现有会话。
    if (_remoteId.isNotEmpty && from != _remoteId && _authenticated) {
      signaling.send(from, {
        'kind': 'relay_auth_result',
        'v': 1,
        'ok': false,
        'reason': '被控端正忙',
      });
      return;
    }
    if (from != _remoteId) {
      // 新对端的新中继会话：旧闩锁/序号/计数不许带过来。
      _resetRelayState();
    }
    _isHost = true;
    _remoteId = from;
    if (_relayAuthenticated) {
      // 同对端已鉴权：不换挑战（迟到应答会被误判密码错误闩锁），
      // 直接回 ok 并重启帧流。
      signaling.send(from, {'kind': 'relay_auth_result', 'v': 1, 'ok': true});
      DiaryLog.instance.add('中继 hello（已鉴权）重启帧流 出站帧=$_relayTxFrames');
      _startRelayCapture();
      return;
    }
    _relayChallenge = identity.makeChallenge();
    signaling.send(from, {
      'kind': 'relay_challenge',
      'v': 1,
      'challenge': _relayChallenge,
    });
    DiaryLog.instance.add('收到中继请求 from=$from '
        '已鉴权=$_relayAuthenticated 出站帧=$_relayTxFrames');
  }

  Future<void> _onRelayAuth(String from, String response) async {
    if (!_isHost || from != _remoteId) return;
    void reject(String reason) {
      signaling.send(from, {
        'kind': 'relay_auth_result',
        'v': 1,
        'ok': false,
        'reason': reason,
      });
    }

    if (_authLocked) {
      reject('密码错误次数过多，被控端已临时锁定，请稍后再试');
      return;
    }
    if (!identity.verifyResponse(_relayChallenge, response)) {
      _authFailures++;
      if (_authFailures >= 5) {
        _authLockUntil = DateTime.now().add(const Duration(seconds: 60));
        _authFailures = 0;
        DiaryLog.instance.add('中继密码连错 5 次，锁定 60 秒');
      }
      reject('密码错误');
      return;
    }
    _authFailures = 0;
    final consent = onConsentRequest;
    final trusted = await TrustedDevices.isTrusted(_remoteId);
    if (!unattendedAccess && !trusted && consent != null && !_authenticated) {
      _setState(SessionState.authenticating, '等待本机确认连接…');
      final accepted = await consent(_remoteId);
      if (!accepted) {
        reject('被控端拒绝了连接');
        return;
      }
    }
    unawaited(TrustedDevices.trust(_remoteId));
    _relayAuthenticated = true;
    _authenticated = true;
    fileTransfer.enabled = allowFiles && sessionAllowFiles;
    signaling.send(from, {'kind': 'relay_auth_result', 'v': 1, 'ok': true});
    _setState(SessionState.connected, '中继模式（低帧率），正在共享屏幕');
    DiaryLog.instance.add('中继鉴权通过，开始帧流');
    _startRelayCapture();
  }

  void _startRelayCapture() {
    // 不重置 _relayTxSeq：同一会话内重发 hello/重新鉴权后继续编号。
    final alreadyRunning = _relayCaptureActive;
    _relayCaptureActive = true;
    _relayTimer?.cancel();
    DiaryLog.instance.add('中继帧流${alreadyRunning ? '重启' : '启动'} '
        'txSeq=$_relayTxSeq 宽=$_relayWidth 质=$_relayQuality');
    if (_relayCaptureBusy) {
      _scheduleNextRelayCapture(_lastRelayFrameBytes, 0);
    } else {
      unawaited(_captureRelayFrame());
    }
  }

  void _scheduleNextRelayCapture(int frameBytes, int elapsedMs) {
    if (!_relayCaptureActive || _disposed) return;
    _relayTimer?.cancel();
    _relayTimer = Timer(
        relayNextDelay(frameBytes: frameBytes, elapsedMs: elapsedMs), () {
      // busy 闩锁看门狗：抓帧卡死超过 6 秒强制释放并作废该代。
      if (_relayCaptureBusy &&
          _relayCaptureBusySince != null &&
          DateTime.now().difference(_relayCaptureBusySince!).inSeconds >= 6) {
        DiaryLog.instance.add('中继抓帧超时>6秒，强制释放闩锁 '
            'gen=$_relayCaptureGeneration 出站帧=$_relayTxFrames');
        _relayCaptureGeneration++;
        _relayCaptureBusy = false;
        _relayCaptureBusySince = null;
      }
      unawaited(_captureRelayFrame());
    });
  }

  void _stopRelayCapture() {
    final wasRunning = _relayCaptureActive;
    _relayCaptureActive = false;
    _relayTimer?.cancel();
    _relayTimer = null;
    _relayCaptureGeneration++;
    _relayCaptureBusy = false;
    _relayCaptureBusySince = null;
    if (wasRunning || _relayTxFrames > 0) {
      DiaryLog.instance.add('中继帧流停止 出站帧=$_relayTxFrames '
          '字节=$_relayTxBytes txSeq=$_relayTxSeq');
    }
  }

  void _logCaptureFailure(String reason) {
    _relayCaptureFailures++;
    // 首错必记，之后每 10 次记一次：全路径留痕但不刷爆日志环。
    if (_relayCaptureFailures == 1 || _relayCaptureFailures % 10 == 0) {
      DiaryLog.instance.add('中继抓帧失败（第$_relayCaptureFailures次）：$reason');
    }
    // 首错直接告知主控端：手机上能看见断点，不再对着黑屏猜。
    if (_relayCaptureFailures == 1 && _remoteId.isNotEmpty) {
      signaling.send(_remoteId, {
        'kind': 'relay_control',
        'v': 1,
        'message': {
          'type': 'host_notice',
          'message': '被控端抓屏失败：$reason',
        },
      });
    }
  }

  Future<void> _captureRelayFrame() async {
    if (_relayCaptureBusy || !_relayAuthenticated || _disposed) return;
    _relayCaptureBusy = true;
    _relayCaptureBusySince = DateTime.now();
    final generation = _relayCaptureGeneration;
    final sw = Stopwatch()..start();
    try {
      final Map<String, Object?> result;
      if (!kIsWeb && Platform.isWindows) {
        // Windows 原生 GDI 抓屏，完全不碰 WebRTC 采集（真机崩溃源）。
        final shot = await NativeScreenCapture.capture(_relayWidth)
            .timeout(const Duration(seconds: 5));
        if (generation != _relayCaptureGeneration) return;
        result = await compute(encodeRelayBgraIsolate,
            (shot.bgra, shot.width, shot.height, _relayWidth, _relayQuality));
      } else {
        await _ensureLocalStream().timeout(const Duration(seconds: 8));
        if (generation != _relayCaptureGeneration) return;
        final tracks =
            _localStream!.getVideoTracks().where((t) => t.enabled).toList();
        if (tracks.isEmpty) {
          _logCaptureFailure('无可用视频轨 tracks=${_localStream!.getTracks().length}');
          return;
        }
        final buffer =
            await tracks.first.captureFrame().timeout(const Duration(seconds: 5));
        if (generation != _relayCaptureGeneration) {
          DiaryLog.instance.add('中继抓帧迟到作废 gen=$generation');
          return;
        }
        final raw = buffer.asUint8List();
        if (raw.isEmpty) {
          _logCaptureFailure('captureFrame 返回空缓冲');
          return;
        }
        // 编解码进 isolate：不堵 UI/输入/心跳（CrossDesk 硬编思路）。
        result = await compute(
            encodeRelayJpegIsolate, (raw, _relayWidth, _relayQuality));
      }
      if (generation != _relayCaptureGeneration) return;
      if (result['error'] != null) {
        _logCaptureFailure('${result['error']}');
        if (result['tooBig'] == true) {
          _relayWidth = 480;
          _relayQuality = 38;
        }
        return;
      }
      final jpeg = result['jpeg'] as Uint8List;
      final usedQuality = result['quality'] as int;
      final usedWidth = result['width'] as int;
      if (usedWidth < _relayWidth) {
        DiaryLog.instance.add('中继帧超限降宽 $_relayWidth->$usedWidth '
            '质=$usedQuality 字节=${jpeg.length}');
        _relayWidth = usedWidth;
      }
      // 实际质量回写：避免每帧重复降质重试编码。
      _relayQuality = usedQuality;
      final adapted = adaptRelayQuality(
        width: _relayWidth,
        quality: _relayQuality,
        frameBytes: jpeg.length,
        encodeMs: sw.elapsedMilliseconds,
      );
      _relayWidth = adapted.$1;
      _relayQuality = adapted.$2;
      final imageWidth = result['w'] as int;
      final imageHeight = result['h'] as int;
      if (generation != _relayCaptureGeneration || !_relayAuthenticated) {
        return;
      }
      if (signalingState != SignalingConnectionState.connected) {
        _logCaptureFailure('信令未连接，帧发不出去 state=$signalingState');
        return;
      }
      _relayTxSeq++;
      signaling.send(
        _remoteId,
        encodeRelayFrame(RelayFrame(
          seq: _relayTxSeq,
          width: imageWidth,
          height: imageHeight,
          jpeg: jpeg,
        )),
      );
      _relayTxFrames++;
      _relayTxBytes += jpeg.length;
      _lastRelayFrameBytes = jpeg.length;
      if (_relayTxFrames == 1) {
        DiaryLog.instance.add('中继首帧发出 seq=$_relayTxSeq '
            '${imageWidth}x$imageHeight ${jpeg.length}字节 '
            '质=$usedQuality 耗时=${sw.elapsedMilliseconds}ms '
            '平均RGB=${result['meanRgb'] ?? -1}');
      } else if (_relayTxFrames % 10 == 0) {
        DiaryLog.instance.add('中继出站帧=$_relayTxFrames '
            '字节=$_relayTxBytes seq=$_relayTxSeq '
            '单帧=${jpeg.length}字节 耗时=${sw.elapsedMilliseconds}ms');
      }
      // 黑帧定性：帧在发但内容近乎全黑（平均RGB<6）多半是被控
      // 显示器息屏/锁屏，GDI 抓到的就是黑。连续 3 帧黑就明说
      // 给主控，不让用户对着黑屏猜；原生层每帧已尝试唤醒显示器。
      final meanRgb = result['meanRgb'] as int? ?? -1;
      if (meanRgb >= 0 && meanRgb < 6) {
        _relayBlackFrames++;
        if (_relayBlackFrames >= 3 &&
            (_lastBlackNoticeAt == null ||
                DateTime.now().difference(_lastBlackNoticeAt!).inSeconds >=
                    30)) {
          _lastBlackNoticeAt = DateTime.now();
          DiaryLog.instance.add('中继帧内容全黑 平均RGB=$meanRgb '
              '连续=$_relayBlackFrames 疑似息屏/锁屏');
          signaling.send(_remoteId, {
            'kind': 'relay_control',
            'v': 1,
            'message': {
              'type': 'host_notice',
              'message': '被控电脑画面全黑，可能是显示器息屏或已锁屏，'
                  '请点一下被控电脑鼠标/键盘唤醒',
            },
          });
        }
      } else if (meanRgb >= 6) {
        _relayBlackFrames = 0;
      }
    } on TimeoutException catch (e) {
      _logCaptureFailure('抓帧超时 $e');
    } catch (e) {
      _logCaptureFailure('$e');
    } finally {
      // 只有本代抓帧能清自己的闩锁；已被超时作废的旧抓帧
      // 不许清掉新抓帧的闩锁。
      if (generation == _relayCaptureGeneration) {
        _relayCaptureBusy = false;
        _relayCaptureBusySince = null;
        _scheduleNextRelayCapture(
            _lastRelayFrameBytes, sw.elapsedMilliseconds);
      }
    }
  }

  /// 中继控制消息与数据通道共用处理（聊天/剪贴板/提示）。
  Future<void> _handleControlMessage(Map<String, dynamic> data) async {
    switch (data['type']) {
      case 'chat':
        if (_authenticated) {
          final text = '${data['text'] ?? ''}';
          if (text.isNotEmpty) {
            chatLog.add((text: text, fromRemote: true));
            onChatMessage?.call(text, true);
            _notify();
          }
        }
        break;
      case 'host_notice':
        if (_authenticated) _setNotice('${data['message'] ?? ''}');
        break;
      case 'input_error':
        if (_authenticated) _setNotice('${data['message'] ?? '对方注入失败'}');
        break;
      case 'clipboard':
      case 'clipboard_image':
        if (_authenticated) await clipboardSync.handleMessage(data);
        break;
      case 'power':
        // 电源操作：仅已鉴权被控端执行，桌面系统命令真接通。
        if (_authenticated && _isHost) {
          final action = '${data['action'] ?? ''}';
          DiaryLog.instance.add('收到电源操作 $action');
          try {
            if (Platform.isWindows) {
              await Process.run(
                  'shutdown', [action == 'restart' ? '/r' : '/s', '/t', '5']);
            } else if (Platform.isMacOS) {
              await Process.run('osascript', [
                '-e',
                action == 'restart'
                    ? 'tell app "System Events" to restart'
                    : 'tell app "System Events" to shut down',
              ]);
            } else if (Platform.isLinux) {
              await Process.run(
                  'systemctl', [action == 'restart' ? 'reboot' : 'poweroff']);
            }
          } catch (e) {
            DiaryLog.instance.add('电源操作失败 $e');
          }
        }
        break;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_signalSub?.cancel() ?? Future<void>.value());
    unawaited(_signalingStateSub?.cancel() ?? Future<void>.value());
    clipboardSync.dispose();
    fileTransfer.dispose();
    unawaited(_teardownPeer());
    unawaited(signaling.close());
    remoteRenderer.dispose();
    super.dispose();
  }
}
