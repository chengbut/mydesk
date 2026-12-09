import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform;
import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'clipboard_sync.dart';
import 'diary_log.dart';
import 'device_identity.dart';
import 'file_transfer.dart';
import 'input_injector.dart';
import 'quality_settings.dart';
import 'signaling.dart';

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
      onProgress: _onFileProgress,
      onFileReceived: (file) => unawaited(_saveReceivedFile(file)),
      onError: (reason) => _setNotice(reason),
    );
  }

  final DeviceIdentity identity;
  final SignalingClient signaling;

  /// TURN 中继配置位（打洞失败时兜底），留空则只用 STUN 直连。
  final String turnUrl;
  final String turnUsername;
  final String turnCredential;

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

  bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  bool get isAuthenticated => _authenticated;

  String get signalingStatusText => switch (signalingState) {
        SignalingConnectionState.connected => '信令已连接',
        SignalingConnectionState.reconnecting => '信令连接中/重连中…',
        SignalingConnectionState.disconnected => '信令未连接',
      };

  Map<String, dynamic> get _iceServers => {
        'iceServers': [
          {'urls': 'stun:stun.l.google.com:19302'},
          if (turnUrl.isNotEmpty)
            {
              'urls': turnUrl,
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
      signaling.send(_remoteId, {
        'kind': 'ice',
        'candidate': candidate.toMap(),
      });
    };
    pc.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        remoteRenderer.srcObject = event.streams.first;
        _setState(SessionState.connected, '已连接，正在观看');
      }
    };
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        DiaryLog.instance.add('WebRTC连接失败');
        DiaryLog.instance.autoUpload('WebRTC失败');
        _setState(SessionState.failed, 'P2P 连接失败，可能需要 TURN 中继');
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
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
    signaling.send(_remoteId, {'kind': 'offer', 'sdp': offer.toMap()});
    _connectTimer?.cancel();
    _connectTimer = Timer(const Duration(seconds: 25), () {
      if (!_authenticated && state != SessionState.connected) {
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
      switch (kind) {
        case 'peer_offline':
          _setState(SessionState.failed, '对方不在线（未注册到信令服务器）');
          DiaryLog.instance.autoUpload('对方不在线');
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
          signaling.send(_remoteId, {'kind': 'answer', 'sdp': answer.toMap()});
          break;
        case 'answer':
          final sdp = msg['sdp'] as Map<String, dynamic>;
          await _pc?.setRemoteDescription(
            RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
          );
          _remoteDescriptionSet = true;
          await _flushIce();
          break;
        case 'ice':
          final c = msg['candidate'] as Map<String, dynamic>;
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
      try { await pc.addCandidate(c); } catch (_) {}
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

  bool _sendControl(Map<String, dynamic> message) =>
      _sendOn(_dataChannel, RTCDataChannelMessage(jsonEncode(message)));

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
          final ok = identity.verifyResponse(
            _challenge,
            data['response'] as String,
          );
          _sendOn(
            channel,
            RTCDataChannelMessage(
              jsonEncode({'type': 'auth_result', 'ok': ok}),
            ),
          );
          if (ok) {
            _setState(SessionState.connected, '校验通过，开始共享屏幕');
            await _onAuthenticated();
            await _startSharing();
          } else {
            await hangUp(
              endState: SessionState.failed,
              endText: '密码错误，已拒绝连接',
            );
          }
          break;
        case 'auth_result':
          if (data['ok'] == true) {
            _setState(SessionState.connected, '校验通过，等待画面…');
            await _onAuthenticated();
          } else {
            await hangUp(
              endState: SessionState.failed,
              endText: '密码错误',
            );
          }
          break;
        case 'clipboard':
          // 未鉴权不许写本机剪贴板。
          if (_authenticated) await clipboardSync.handleMessage(data);
          break;
        case 'input':
          // 未鉴权不许注入输入。
          if (_authenticated) {
            await InputInjector().inject(
              (data['event'] as Map).cast<String, dynamic>(),
            );
          }
          break;
      }
    };
  }

  /// 密码校验通过后才开剪贴板与文件传输。
  Future<void> _onAuthenticated() async {
    _connectTimer?.cancel();
    _authenticated = true;
    fileTransfer.enabled = true;
    if (clipboardEnabled) await clipboardSync.start();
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

  /// 收到文件落盘。工程暂无 path_provider 依赖（本批不改 pubspec），
  /// 先落系统临时目录 mydesk_received/ 并在 UI 明示路径；
  /// 后续加 path_provider 后改下载/文档目录。
  Future<void> _saveReceivedFile(ReceivedFile file) async {
    try {
      final dir = Directory(
        '${Directory.systemTemp.path}${Platform.pathSeparator}mydesk_received',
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
      qualityPreset = await QualitySettings.load();
      _localStream = await navigator.mediaDevices.getDisplayMedia(
        qualityPreset.displayMediaConstraints,
      );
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
      signaling.send(_remoteId, {'kind': 'offer', 'sdp': offer.toMap()});
    } catch (e) {
      _setState(SessionState.failed, '屏幕共享启动失败：$e');
    }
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
  void sendInput(Map<String, dynamic> event) {
    _sendControl({'type': 'input', 'event': event});
  }

  /// 释放本次会话的 peer 资源；信令保持在线，可继续被连/再连。
  Future<void> _teardownPeer() async {
    _connectTimer?.cancel();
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
    await _teardownPeer();
    _setState(endState, endText);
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
