import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:web_socket_channel/web_socket_channel.dart';

import 'diary_log.dart';

/// 信令连接状态，供 UI 订阅展示。
enum SignalingConnectionState {
  /// 未连接：尚未调用 connect，或已主动 close（不再自动重连）。
  disconnected,

  /// 正在建立连接或断线后等待/进行重连（含首次连接尝试）。
  reconnecting,

  /// 已连接并完成设备号 register，可收发信令。
  connected,
}

/// 信令抽象层：只负责按设备号转发 JSON 消息，不承载画面数据。
/// 画面与控制事件走 WebRTC P2P 数据通道。
abstract class SignalingClient {
  Stream<Map<String, dynamic>> get messages;

  /// 连接状态流。订阅时先立即收到当前状态，之后随变化推送，
  /// UI 无需先读 [connectionState] 再订阅、也不怕错过中间状态。
  Stream<SignalingConnectionState> get connectionStates;

  /// 当前连接状态（同步读取）。
  SignalingConnectionState get connectionState;

  /// 连接并以 [deviceId] 注册上线。首次尝试失败不抛错：
  /// 状态进入 reconnecting 并在后台按指数退避自动重连、重连成功后
  /// 自动重新 register 同一设备号。close 之后再调用抛 [StateError]。
  Future<void> connect(String deviceId);

  /// 转发信令。未连接（reconnecting/disconnected）时直接丢弃不排队：
  /// offer/ICE 等信令过期后重发有害无益，上层应在恢复连接后重新协商。
  void send(String toDeviceId, Map<String, dynamic> message);

  /// 主动关闭：停止心跳与自动重连，状态回到 disconnected。
  /// 关闭后本实例不可再用，需要重新创建。
  Future<void> close();
}

/// WebSocket 信令实现，配合 signaling-server/ 下的参考服务器，
/// 或任何实现相同协议的公共/自建服务。
///
/// 协议：
/// - 连接后客户端发 {"type":"register","deviceId":"123456789"}
/// - 转发消息 {"type":"signal","from":"...","to":"...","data":{...}}
/// - 心跳 {"type":"ping"}：参考服务器对未知 type 直接忽略，
///   只起保活（防 NAT/代理掐空闲连接）作用；服务器若回 {"type":"pong"}
///   会被吞掉不转发给上层。半开连接靠 socket 的 error/done 检出后重连。
///
/// 断线自动重连：指数退避（[initialReconnectDelay] 起、每次翻倍、
/// 上限 [maxReconnectDelay]），连上后自动重新 register 设备号。
class WebSocketSignaling implements SignalingClient {
  WebSocketSignaling(
    this.url, {
    this.heartbeatInterval = const Duration(seconds: 25),
    this.initialReconnectDelay = const Duration(seconds: 1),
    this.maxReconnectDelay = const Duration(seconds: 30),
    this.authClaim,
    this.authProof,
  });

  final String url;

  /// 信令注册鉴权（防抢号）：服务器连接后先下发一次性 nonce，
  /// 注册时带 authClaim（首次认领，TOFU）与 authProof（对 nonce 的应答）。
  /// 不提供时退化为旧协议裸注册（仅兼容旧服务器，会被新服务器视为
  /// 未认领设备）。
  final String Function()? authClaim;
  final String Function(String nonce)? authProof;

  /// 心跳 ping 间隔；为 Duration.zero 时不发心跳。
  final Duration heartbeatInterval;

  /// 首次重连等待，之后每次失败翻倍。
  final Duration initialReconnectDelay;

  /// 重连等待上限。
  final Duration maxReconnectDelay;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  final _controller = StreamController<Map<String, dynamic>>.broadcast();
  final _stateController =
      StreamController<SignalingConnectionState>.broadcast();
  String _deviceId = '';
  SignalingConnectionState _state = SignalingConnectionState.disconnected;

  bool _closed = false;
  bool _connecting = false;
  bool _authRejected = false;

  /// 本连接已发出 register、正在等 registered/error 确认。
  /// 期间再收到 auth_nonce 不重复注册（0.2.0 服务器成功后多发 nonce
  /// 曾导致注册死循环刷满限速）。
  bool _registerInFlight = false;

  /// 本连接已注册成功的设备号；同号不重复 register。
  String? _registeredDeviceId;

  /// 刚被服务器限速：下一次重连走长退避，避免立刻重连再被踢。
  bool _rateLimited = false;
  Timer? _nonceTimer;
  int _generation = 0;
  int _reconnectAttempt = 0;
  Timer? _registerTimer;
  Timer? _reconnectTimer;
  Timer? _heartbeatTimer;

  @override
  Stream<Map<String, dynamic>> get messages => _controller.stream;

  @override
  SignalingConnectionState get connectionState => _state;

  @override
  Stream<SignalingConnectionState> get connectionStates {
    late StreamController<SignalingConnectionState> controller;
    StreamSubscription<SignalingConnectionState>? subscription;
    controller = StreamController<SignalingConnectionState>(
      onListen: () {
        controller.add(_state);
        subscription = _stateController.stream.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      onCancel: () => subscription?.cancel(),
    );
    return controller.stream;
  }

  void _setState(SignalingConnectionState state) {
    if (_state == state) return;
    _state = state;
    if (!_stateController.isClosed) _stateController.add(state);
  }

  @override
  Future<void> connect(String deviceId) async {
    if (_closed) {
      throw StateError('WebSocketSignaling 已关闭，请重新创建实例');
    }
    _authRejected = false;
    final deviceChanged = _deviceId != deviceId;
    _deviceId = deviceId;
    if (_state == SignalingConnectionState.connected) {
      // 已在线只换设备号：新号需要新的 nonce 才能带 proof 注册，
      // 服务器成功后不再下发 nonce，故断开重连走完整注册流程。
      if (deviceChanged) _handleDrop(_generation);
      return;
    }
    if (_connecting) return;
    // 正等退避计时：显式调用视为手动重试，立即尝试。
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _setState(SignalingConnectionState.reconnecting);
    await _attemptConnect();
  }

  Future<void> _attemptConnect() async {
    if (_closed || _connecting) return;
    _connecting = true;
    _registerInFlight = false;
    _registeredDeviceId = null;
    final generation = ++_generation;
    try {
      final candidates = url
          .split(RegExp(r'[,;]'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      // 每轮都从第一个地址（Tailscale）开始依次试，失败立刻换下一个，
      // 不再轮转到旧局域网地址白等退避（手机不在局域网时曾被拖几十秒）。
      WebSocketChannel? channel;
      Object? lastError;
      for (final target in candidates) {
        DiaryLog.instance.add('信令尝试 $target 设备=$_deviceId');
        final candidate = WebSocketChannel.connect(Uri.parse(target));
        _channel = candidate;
        // 先订阅再等握手，避免服务器下发的 auth_nonce 丢失；
        // 试探失败的候选连接出错不走断线处理（_channel 已切走）。
        _subscription = candidate.stream.listen(
          (raw) => _onRawMessage(generation, raw),
          onError: (Object _, StackTrace __) {
            if (_channel == candidate) _handleDrop(generation);
          },
          onDone: () {
            if (_channel == candidate) _handleDrop(generation);
          },
        );
        try {
          await candidate.ready.timeout(const Duration(seconds: 6));
          channel = candidate;
          break;
        } catch (e) {
          lastError = e;
          if (_channel == candidate) _channel = null;
          final sub = _subscription;
          _subscription = null;
          unawaited(sub?.cancel() ?? Future<void>.value());
          unawaited(candidate.sink.close().catchError((Object _) {}));
          if (_closed || generation != _generation) return;
        }
      }
      if (channel == null) throw lastError ?? StateError('no signaling url');
      if (_closed || generation != _generation) return;
      // 新服务器先下发 auth_nonce，收到后再带 proof 注册；
      // 旧服务器不下发 nonce，1.5 秒后退化为裸注册兼容。
      _nonceTimer?.cancel();
      _nonceTimer = Timer(const Duration(milliseconds: 1500), () {
        if (!_closed && generation == _generation) _sendRegister();
      });
      // 必须等服务器 registered 确认才算上线；旧服务器无确认则超时换下一地址。
      _registerTimer?.cancel();
      _registerTimer = Timer(const Duration(seconds: 5), () {
        DiaryLog.instance.add('信令注册无确认，换地址重连');
        _handleDrop(generation);
      });
    } catch (_) {
      // 首次失败与重连失败统一在此排下一次退避重连，不向上抛。
      _handleDrop(generation);
    } finally {
      _connecting = false;
    }
  }

  void _onRawMessage(int generation, dynamic raw) {
    if (generation != _generation || raw is! String) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      if (decoded['type'] == 'auth_nonce') {
        _nonceTimer?.cancel();
        // 已注册成功或注册进行中：忽略多余 nonce，绝不重复 register。
        // 只有注册失败后服务器下发的 nonce（重试用）才会被处理，
        // 因为 error 分支已清掉 _registerInFlight 且状态未 connected。
        if (_state == SignalingConnectionState.connected ||
            _registerInFlight) {
          return;
        }
        final nonce = decoded['nonce'];
        if (nonce is String && nonce.isNotEmpty) _sendRegister(nonce: nonce);
      } else if (decoded['type'] == 'registered') {
        _registerTimer?.cancel();
        _registerInFlight = false;
        _registeredDeviceId = _deviceId;
        _reconnectAttempt = 0;
        _rateLimited = false;
        _setState(SignalingConnectionState.connected);
        _startHeartbeat(generation);
        DiaryLog.instance.add('信令注册成功 设备=$_deviceId');
      } else if (decoded['type'] == 'error') {
        DiaryLog.instance.add('信令错误 ${decoded['code']} 对方=${decoded['to']}');
        _registerInFlight = false;
        if (decoded['code'] == 'rate_limited') {
          // 被限速：服务器随即断开，走长退避重连；这不是对方离线，
          // 不向上层误报 peer_offline。
          _rateLimited = true;
          _registerTimer?.cancel();
          return;
        }
        if (decoded['code'] == 'auth_failed') {
          // 设备号已被别的密钥认领：再重连也是被拒，停下等用户处理，
          // 避免无限重连触发服务器封禁。
          _authRejected = true;
          _registerTimer?.cancel();
          _setState(SignalingConnectionState.disconnected);
          DiaryLog.instance.add('信令注册鉴权失败：设备号已被认领');
          return;
        }
        // 只有明确的 peer_offline 才通知上层，其它错误码不误报。
        if (decoded['code'] == 'peer_offline' && !_controller.isClosed) {
          _controller.add({'kind': 'peer_offline', 'from': decoded['to']});
        }
      } else if (decoded['type'] == 'signal') {
        final data = decoded['data'];
        if (data is Map) {
          final message = data.cast<String, dynamic>();
          message['from'] = decoded['from'];
          if (!_controller.isClosed) _controller.add(message);
        }
      }
      // ping/pong 及其它帧不转发给上层。
    } catch (_) {
      // 忽略无法解析的信令帧。
    }
  }

  /// 当前连接已断（出错、被关、发送失败）：清理并排退避重连。
  /// generation 不符说明是旧连接的迟到回调，直接忽略。
  void _handleDrop(int generation) {
    if (_closed || generation != _generation) return;
    _generation++;
    _registerInFlight = false;
    _registeredDeviceId = null;
    _registerTimer?.cancel();
    _nonceTimer?.cancel();
    _stopHeartbeat();
    final subscription = _subscription;
    _subscription = null;
    unawaited(subscription?.cancel() ?? Future<void>.value());
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      unawaited(channel.sink.close().catchError((Object _) {}));
    }
    _setState(SignalingConnectionState.reconnecting);
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_closed || _authRejected || _reconnectTimer != null) return;
    final factor = 1 << min(_reconnectAttempt, 10);
    _reconnectAttempt++;
    var delay = initialReconnectDelay * factor;
    if (delay > maxReconnectDelay) delay = maxReconnectDelay;
    if (_rateLimited) {
      // 限速后长退避：至少等满上限间隔再重连，给服务器窗口冷却。
      _rateLimited = false;
      delay = maxReconnectDelay;
      DiaryLog.instance.add('信令被限速，${delay.inSeconds} 秒后重连');
    }
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      unawaited(_attemptConnect());
    });
  }

  void _startHeartbeat(int generation) {
    _stopHeartbeat();
    if (heartbeatInterval <= Duration.zero) return;
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (_closed || generation != _generation) return;
      try {
        _channel?.sink.add(jsonEncode({'type': 'ping'}));
      } catch (_) {
        _handleDrop(generation);
      }
    });
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _sendRegister({String? nonce}) {
    // 幂等 guard：同一连接同设备号已注册/注册进行中，不重复发。
    if (_registerInFlight || _registeredDeviceId == _deviceId) return;
    if (_channel == null) return;
    _registerInFlight = true;
    final claim = authClaim;
    final proof = authProof;
    _channel?.sink.add(jsonEncode({
      'type': 'register',
      'deviceId': _deviceId,
      'v': 1,
      if (claim != null) 'authClaim': claim(),
      if (nonce != null && proof != null) 'authProof': proof(nonce),
    }));
  }

  @override
  void send(String toDeviceId, Map<String, dynamic> message) {
    if (_state != SignalingConnectionState.connected || _channel == null) {
      return;
    }
    try {
      _channel!.sink.add(jsonEncode({
        'type': 'signal',
        'v': 1,
        'from': _deviceId,
        'to': toDeviceId,
        'data': message,
      }));
    } catch (_) {
      _handleDrop(_generation);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _generation++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _stopHeartbeat();
    await _subscription?.cancel();
    _subscription = null;
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      try {
        await channel.sink.close().timeout(const Duration(seconds: 2));
      } catch (_) {
        // 对端已断时关闭可能报错/超时，不阻塞本地收尾。
      }
    }
    _setState(SignalingConnectionState.disconnected);
    await _controller.close();
    await _stateController.close();
  }
}
