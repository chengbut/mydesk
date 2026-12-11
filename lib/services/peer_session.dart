import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform, Process;

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:image/image.dart' as img;

import 'package:path_provider/path_provider.dart';

import 'clipboard_sync.dart';
import 'connection_history.dart';
import 'diary_log.dart';
import 'device_identity.dart';
import 'file_transfer.dart';
import 'input_injector.dart';
import 'quality_settings.dart';
import 'relay_protocol.dart';
import 'screen_broadcast.dart';
import 'signaling.dart';
import 'trusted_devices.dart';

enum SessionState { idle, connecting, authenticating, connected, failed }

/// 一次 P2P 远程会话。主控端发起，被控端在密码校验通过后共享屏幕。
///
/// 集成口径：
/// - 信令状态经 [signalingState] 转发给 UI；connect 失败不抛错，
///   后台自动重连，UI 必须按真实状态显示，不能假设已上线。
/// - 剪贴板同步与文件传输都以密码校验通过为门：auth 前不 start、
///   file 通道 enabled=false，未鉴权连接不许读写本机剪贴板/收文件。
/// - 文件走独立 'file' 数据通道，大文件不堵 control 通道的输入事件。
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

  String get statsText {
    if (state != SessionState.connected) return '';
    final parts = <String>[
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
  bool _relayRequested = false;
  String _relayChallenge = '';
  Timer? _relayTimer;
  Timer? _relayFallbackTimer;
  bool _relayCaptureBusy = false;
  int _relaySeq = 0;
  int _relayWidth = 1280;
  int _relayQuality = 58;
  int _relayFramesReceived = 0;
  DateTime? _relayFpsWindowStart;

  String get transportModeText => relayMode
      ? '中继模式（低帧率${relayFps > 0 ? ' ${relayFps.toStringAsFixed(1)}fps' : ''}）'
      : '直连模式';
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
    _signalSub = signaling.messages.listen(_onSignal);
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
      DiaryLog.instance.add('本地ICE候选 typ=$type');
      signaling.send(_remoteId, {
        'kind': 'ice',
        'v': 1,
        'candidate': candidate.toMap(),
      });
    };
    pc.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        remoteRenderer.srcObject = event.streams.first;
        if (relayMode) {
          // 直连接管：停中继帧流，UI 切回高清直连画面。
          relayMode = false;
          signaling.send(_remoteId, {'kind': 'relay_stop', 'v': 1});
          DiaryLog.instance.add('直连接管，停止中继');
        }
        _setState(SessionState.connected, '已连接，正在观看（直连）');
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

  void _startStats() {
    _statsTimer?.cancel();
    _statsLastBytes = 0;
    _statsLastAt = null;
    _statsTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _pollStats());
  }

  void _stopStats() {
    _statsTimer?.cancel();
    _statsTimer = null;
    statsRttMs = 0;
    statsBitrateKbps = 0;
    statsFps = 0;
  }

  /// 轮询 getStats：candidate-pair 取 RTT，视频入/出流取码率与帧率。
  /// 各平台 stats 字段不完全一致，全部防御式解析，拿不到就跳过本轮。
  Future<void> _pollStats() async {
    final pc = _pc;
    if (pc == null || _disposed) return;
    try {
      final report = await pc.getStats();
      var bytes = 0;
      var isVideoBytes = false;
      for (final stat in report) {
        final values = stat.values;
        if (stat.type == 'candidate-pair') {
          final rtt = values['currentRoundTripTime'];
          if (rtt is num && rtt > 0) statsRttMs = (rtt * 1000).round();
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
      _applyAdaptiveBitrate();
      _notify();
    } catch (_) {
      // stats 拿不到不影响会话。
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
    // 8 秒内直连鉴权没走通就并行启动中继，先看到画面再说；
    // 直连随后通了会自动接管并停中继。
    _relayFallbackTimer?.cancel();
    _relayFallbackTimer = Timer(const Duration(seconds: 8), () {
      if (!_authenticated && !relayMode && state != SessionState.idle) {
        _startRelayFallback(reason: '直连超时');
      }
    });
    _connectTimer?.cancel();
    _connectTimer = Timer(const Duration(seconds: 40), () {
      if (!_authenticated && !relayMode && state != SessionState.connected) {
        DiaryLog.instance.add('连接超时，未收到鉴权/画面');
        DiaryLog.instance.autoUpload('连接超时');
        _setState(SessionState.failed, '连接超时：对方未响应或 P2P 未打通');
      }
    });
  }

  Future<void> _onSignal(Map<String, dynamic> msg) async {
    final kind = msg['kind'] as String?;
    final from = msg['from'] as String? ?? '';
    try {
      DiaryLog.instance.add('收到信令 $kind from=$from');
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
          _setState(SessionState.failed, '对方不在线（未注册到信令服务器）');
          DiaryLog.instance.autoUpload('对方不在线');
          break;
        case 'bye':
          // 对端主动挂断：拆本地资源回在线待机，不必等连接状态超时。
          if (from == _remoteId) {
            _stopRelayCapture();
            relayMode = false;
            _relayAuthenticated = false;
            _relayRequested = false;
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
          await _onRelayHello(from);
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
              _connectTimer?.cancel();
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
              _setState(
                  SessionState.failed, '${msg['reason'] ?? '中继鉴权失败'}');
            }
          }
          break;
        case 'relay_frame':
          if (!_isHost && from == _remoteId) {
            final frame = parseRelayFrame(msg);
            if (frame != null && frame.seq >= _relaySeq) {
              _relaySeq = frame.seq;
              relayFrame = frame.jpeg;
              relayFrameWidth = frame.width;
              relayFrameHeight = frame.height;
              relayMode = true;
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
              if (state != SessionState.connected) {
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
            _stopRelayCapture();
            if (_isHost) _relayAuthenticated = false;
          }
          break;
        case 'ice':
          final c = msg['candidate'] as Map<String, dynamic>;
          final candStr = '${c['candidate'] ?? ''}';
          final rtype =
              RegExp(r'typ (\w+)').firstMatch(candStr)?.group(1) ?? '?';
          DiaryLog.instance.add('远端ICE候选 typ=$rtype');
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
    _connectTimer?.cancel();
    _authenticated = true;
    fileTransfer.enabled = allowFiles && sessionAllowFiles;
    if (clipboardEnabled) await clipboardSync.start();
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
      _localStream ??= await _captureDisplay();
      DiaryLog.instance.add('屏幕捕获成功 tracks=${_localStream!.getTracks().length}');
      // 等授权期间已挂断：停掉刚拿到的流，不往已关闭的 pc 上加轨道。
      if (_pc != pc) {
        for (final track in _localStream!.getTracks()) {
          await track.stop();
        }
        await _localStream!.dispose();
        _localStream = null;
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
      signaling.send(_remoteId, {
        'kind': 'relay_input',
        'v': 1,
        'event': event,
      });
    }
  }

  /// 释放本次会话的 peer 资源；信令保持在线，可继续被连/再连。
  Future<void> _teardownPeer() async {
    _connectTimer?.cancel();
    _relayFallbackTimer?.cancel();
    _stopRelayCapture();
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
    _stopRelayCapture();
    relayMode = false;
    relayFrame = null;
    _relayAuthenticated = false;
    _relayRequested = false;
    await _teardownPeer();
    _setState(endState, endText);
  }

  // ---- wss 中继保底 ----

  void _startRelayFallback({required String reason}) {
    if (_isHost || _remoteId.isEmpty || _relayRequested) return;
    if (signalingState != SignalingConnectionState.connected) return;
    _relayRequested = true;
    DiaryLog.instance.add('启动中继保底：$reason');
    _setState(SessionState.connecting, '$reason，切换中继模式…');
    signaling.send(_remoteId, {'kind': 'relay_hello', 'v': 1});
  }

  Future<void> _onRelayHello(String from) async {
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
    _isHost = true;
    _remoteId = from;
    _relayChallenge = identity.makeChallenge();
    signaling.send(from, {
      'kind': 'relay_challenge',
      'v': 1,
      'challenge': _relayChallenge,
    });
    DiaryLog.instance.add('收到中继请求 from=$from');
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
    _relayTimer?.cancel();
    _relaySeq = 0;
    _relayTimer = Timer.periodic(relayFrameInterval, (_) {
      unawaited(_captureRelayFrame());
    });
    unawaited(_captureRelayFrame());
  }

  void _stopRelayCapture() {
    _relayTimer?.cancel();
    _relayTimer = null;
  }

  Future<void> _captureRelayFrame() async {
    if (_relayCaptureBusy || !_relayAuthenticated || _disposed) return;
    _relayCaptureBusy = true;
    final sw = Stopwatch()..start();
    try {
      _localStream ??= await _captureDisplay();
      final tracks = _localStream!
          .getVideoTracks()
          .where((t) => t.enabled)
          .toList();
      if (tracks.isEmpty) return;
      final buffer = await tracks.first.captureFrame();
      final png = buffer.asUint8List();
      final decoded = img.decodePng(png);
      if (decoded == null) return;
      var image = decoded;
      if (image.width > _relayWidth) {
        image = img.copyResize(image, width: _relayWidth);
      }
      var quality = _relayQuality;
      var jpeg = img.encodeJpg(image, quality: quality);
      // 超限就降质重编，保证单帧不超服务器上限。
      while (jpeg.length > relayMaxJpegBytes && quality > 34) {
        quality -= 8;
        jpeg = img.encodeJpg(image, quality: quality);
      }
      if (jpeg.length > relayMaxJpegBytes) return;
      final adapted = adaptRelayQuality(
        width: _relayWidth,
        quality: _relayQuality,
        frameBytes: jpeg.length,
        encodeMs: sw.elapsedMilliseconds,
      );
      _relayWidth = adapted.$1;
      _relayQuality = adapted.$2;
      _relaySeq++;
      signaling.send(
        _remoteId,
        encodeRelayFrame(RelayFrame(
          seq: _relaySeq,
          width: image.width,
          height: image.height,
          jpeg: jpeg,
        )),
      );
    } catch (e) {
      DiaryLog.instance.add('中继帧捕获失败 $e');
    } finally {
      _relayCaptureBusy = false;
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
