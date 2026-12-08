import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'device_identity.dart';
import 'input_injector.dart';
import 'signaling.dart';

enum SessionState { idle, connecting, authenticating, connected, failed }

/// 一次 P2P 远程会话。主控端发起，被控端在密码校验通过后共享屏幕。
class PeerSession extends ChangeNotifier {
  PeerSession({
    required this.identity,
    required this.signaling,
    this.turnUrl = '',
    this.turnUsername = '',
    this.turnCredential = '',
  });

  final DeviceIdentity identity;
  final SignalingClient signaling;

  /// TURN 中继配置位（打洞失败时兜底），留空则只用 STUN 直连。
  final String turnUrl;
  final String turnUsername;
  final String turnCredential;

  SessionState state = SessionState.idle;
  String statusText = '未连接';
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  RTCPeerConnection? _pc;
  RTCDataChannel? _dataChannel;
  MediaStream? _localStream;
  StreamSubscription<Map<String, dynamic>>? _signalSub;

  String _remoteId = '';
  String _remotePassword = '';
  bool _isHost = false;
  String _challenge = '';

  bool get isDesktop =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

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

  void _setState(SessionState s, String text) {
    state = s;
    statusText = text;
    notifyListeners();
  }

  Future<void> init() async {
    await remoteRenderer.initialize();
    await signaling.connect(identity.deviceId);
    _signalSub = signaling.messages.listen(_onSignal);
    _setState(SessionState.idle, '在线，等待连接');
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
        _setState(SessionState.failed, 'P2P 连接失败，可能需要 TURN 中继');
      }
    };
    return pc;
  }

  /// 主控端：输入对方设备号 + 密码发起连接。
  Future<void> connectTo(String remoteId, String password) async {
    _isHost = false;
    _remoteId = remoteId.replaceAll(' ', '');
    _remotePassword = password;
    _setState(SessionState.connecting, '正在连接 $_remoteId …');
    _pc = await _createPeer();
    _dataChannel = await _pc!.createDataChannel(
      'control',
      RTCDataChannelInit(),
    );
    _bindDataChannel(_dataChannel!);
    await _pc!.addTransceiver(
      kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
      init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
    );
    final offer = await _pc!.createOffer();
    await _pc!.setLocalDescription(offer);
    signaling.send(_remoteId, {'kind': 'offer', 'sdp': offer.toMap()});
  }

  Future<void> _onSignal(Map<String, dynamic> msg) async {
    final kind = msg['kind'] as String?;
    final from = msg['from'] as String? ?? '';
    switch (kind) {
      case 'offer':
        // 被控端收到连接请求；主控端收到被控端共享画面后的重协商 offer。
        if (_pc == null) {
          _isHost = true;
          _remoteId = from;
          _setState(SessionState.authenticating, '收到连接请求，校验密码…');
          _pc = await _createPeer();
          _pc!.onDataChannel = (channel) {
            _dataChannel = channel;
            _bindDataChannel(channel);
          };
        }
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await _pc!.setRemoteDescription(
          RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
        );
        final answer = await _pc!.createAnswer();
        await _pc!.setLocalDescription(answer);
        signaling.send(_remoteId, {'kind': 'answer', 'sdp': answer.toMap()});
        break;
      case 'answer':
        final sdp = msg['sdp'] as Map<String, dynamic>;
        await _pc?.setRemoteDescription(
          RTCSessionDescription(sdp['sdp'] as String, sdp['type'] as String),
        );
        break;
      case 'ice':
        final c = msg['candidate'] as Map<String, dynamic>;
        await _pc?.addCandidate(RTCIceCandidate(
          c['candidate'] as String?,
          c['sdpMid'] as String?,
          c['sdpMLineIndex'] as int?,
        ));
        break;
    }
  }

  void _bindDataChannel(RTCDataChannel channel) {
    channel.onDataChannelState = (s) {
      if (s != RTCDataChannelState.RTCDataChannelOpen) return;
      if (_isHost) {
        _challenge = identity.makeChallenge();
        channel.send(RTCDataChannelMessage(
          jsonEncode({'type': 'challenge', 'challenge': _challenge}),
        ));
      }
    };
    channel.onMessage = (message) async {
      final data = jsonDecode(message.text) as Map<String, dynamic>;
      switch (data['type']) {
        case 'challenge':
          final response = DeviceIdentity.respond(
            _remoteId,
            _remotePassword,
            data['challenge'] as String,
          );
          channel.send(RTCDataChannelMessage(
            jsonEncode({'type': 'auth', 'response': response}),
          ));
          _setState(SessionState.authenticating, '密码校验中…');
          break;
        case 'auth':
          final ok = identity.verifyResponse(
            _challenge,
            data['response'] as String,
          );
          channel.send(RTCDataChannelMessage(
            jsonEncode({'type': 'auth_result', 'ok': ok}),
          ));
          if (ok) {
            _setState(SessionState.connected, '校验通过，开始共享屏幕');
            await _startSharing();
          } else {
            _setState(SessionState.failed, '密码错误，已拒绝连接');
            await hangUp();
          }
          break;
        case 'auth_result':
          if (data['ok'] == true) {
            _setState(SessionState.connected, '校验通过，等待画面…');
          } else {
            _setState(SessionState.failed, '密码错误');
          }
          break;
        case 'input':
          await InputInjector().inject(
            (data['event'] as Map).cast<String, dynamic>(),
          );
          break;
      }
    };
  }

  /// 被控端共享屏幕。桌面端走 getDisplayMedia；
  /// 移动端需系统授权（Android 录屏授权 / iOS 广播扩展），失败时明示。
  Future<void> _startSharing() async {
    try {
      _localStream = await navigator.mediaDevices.getDisplayMedia({
        'video': true,
        'audio': false,
      });
      for (final track in _localStream!.getTracks()) {
        await _pc!.addTrack(track, _localStream!);
      }
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      signaling.send(_remoteId, {'kind': 'offer', 'sdp': offer.toMap()});
    } catch (e) {
      _setState(SessionState.failed, '屏幕共享启动失败：$e');
    }
  }

  /// 主控端发送鼠标/键盘事件（坐标为 0~1 归一化）。
  void sendInput(Map<String, dynamic> event) {
    _dataChannel?.send(RTCDataChannelMessage(
      jsonEncode({'type': 'input', 'event': event}),
    ));
  }

  Future<void> hangUp() async {
    _localStream?.getTracks().forEach((t) => t.stop());
    await _localStream?.dispose();
    await _dataChannel?.close();
    await _pc?.close();
    _pc = null;
    _dataChannel = null;
    remoteRenderer.srcObject = null;
    _setState(SessionState.idle, '已断开');
  }

  @override
  void dispose() {
    _signalSub?.cancel();
    remoteRenderer.dispose();
    super.dispose();
  }
}
