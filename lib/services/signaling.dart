import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random, min;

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
    this.initialReconnectDelay = const Duration(milliseconds: 500),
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

  /// 刚被服务器限速/拒绝注册：下一次重连走长退避，避免立刻重连再被踢。
  bool _rateLimited = false;

  /// 本连接注册已被服务器拒绝（device_in_use/register_banned 等）：
  /// 服务器随错误下发的新 nonce 不许触发立刻重注册（曾形成
  /// 注册→被拒→nonce→再注册的死循环，约几秒一轮刷到限速），
  /// 必须断开走退避重连。
  bool _registerBlocked = false;

  /// 上次 register 是否带了 proof。裸注册（nonce 迟到、1.5 秒
  /// 兼容路径）被 auth_failed 时不算终局：等服务器随错误下发的
  /// 新 nonce 带 proof 重试一次；带 proof 还失败才是真被认领。
  bool _lastRegisterHadProof = false;
  bool _bareRegisterRetried = false;

  /// 已用过的 nonce：同一 nonce 不重复注册。
  String? _lastNonceUsed;
  int _ignoredNonceCount = 0;
  int _peerOfflineCount = 0;

  /// 注册成功时刻：短命连接（疑似被同号新连接顶掉）断开时不重置
  /// 退避计数，退避逐次拉长，避免两端互相顶号约 4 秒一轮。
  DateTime? _registeredAt;

  /// 心跳 pong 跟踪：服务器回过 pong 后，ping 长时间无 pong
  /// 判定半开连接，主动断开重连；从未回 pong 的旧服务器不误杀。
  bool _pongSeen = false;
  bool _awaitingPong = false;
  DateTime? _pingSentAt;
  int _droppedSendCount = 0;

  Timer? _nonceTimer;
  int _generation = 0;
  int _connectingGeneration = -1;
  int _reconnectAttempt = 0;
  final Random _random = Random();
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
    final deviceChanged = _deviceId.isNotEmpty && _deviceId != deviceId;
    _deviceId = deviceId;
    if (!deviceChanged) {
      // 幂等：同设备号已连接/连接中/注册中/等退避重连时，
      // 重复调用直接返回。旧版只挡 connected 与 _connecting，
      // 而 _connecting 在握手完成、等注册确认时就已清掉，
      // 此时再调 connect 会新开一条 socket 注册同号，
      // 服务器把旧连接顶掉、旧连接又自动重连顶回来，
      // 形成约 4 秒一次的重复注册。
      if (_state == SignalingConnectionState.connected ||
          _connecting ||
          _registerInFlight ||
          _channel != null ||
          _reconnectTimer != null) {
        return;
      }
    } else if (_state == SignalingConnectionState.connected ||
        _connecting ||
        _channel != null ||
        _reconnectTimer != null) {
      // 换设备号：新号需要新的 nonce 才能带 proof 注册，
      // 断开现有连接走完整注册流程（退避重连会用新号注册）。
      _authRejected = false;
      _handleDrop(_generation);
      return;
    }
    // 走到这里是真正的新连接（首次或鉴权被拒后用户手动重试）。
    _authRejected = false;
    _setState(SignalingConnectionState.reconnecting);
    await _attemptConnect();
  }

  Future<void> _attemptConnect() async {
    if (_closed || _connecting) return;
    _connecting = true;
    _registerInFlight = false;
    _registeredDeviceId = null;
    _registerBlocked = false;
    _bareRegisterRetried = false;
    _lastRegisterHadProof = false;
    _lastNonceUsed = null;
    _pongSeen = false;
    _awaitingPong = false;
    _pingSentAt = null;
    // 防御：新尝试前先关掉任何残留旧连接，绝不让两条同号连接
    // 同时挂在服务器上互相顶号。
    final staleSub = _subscription;
    _subscription = null;
    unawaited(staleSub?.cancel() ?? Future<void>.value());
    final staleChannel = _channel;
    _channel = null;
    if (staleChannel != null) {
      unawaited(staleChannel.sink.close().catchError((Object _) {}));
    }
    final generation = ++_generation;
    _connectingGeneration = generation;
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
          await candidate.ready.timeout(const Duration(seconds: 4));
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
      // 旧服务器不下发 nonce，3 秒后退化为裸注册兼容
      // （给慢链路的 nonce 留足时间，少走裸注册被拒的弯路）。
      // 注册确认计时在 _sendRegister 发出时才起算，不再从连接
      // 尝试开始算——旧版慢链路上确认窗口被握手吃掉，
      // 约 5 秒就误判无确认断开重注册。
      _nonceTimer?.cancel();
      _nonceTimer = Timer(const Duration(seconds: 3), () {
        if (!_closed && generation == _generation) _sendRegister();
      });
    } catch (_) {
      // 首次失败与重连失败统一在此排下一次退避重连，不向上抛。
      _handleDrop(generation);
    } finally {
      // 只清自己这一代的闩锁，迟到回调不许清掉新尝试的闩锁。
      if (_connectingGeneration == generation) _connecting = false;
    }
  }

  void _onRawMessage(int generation, dynamic raw) {
    if (generation != _generation || raw is! String) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      if (decoded['type'] == 'auth_nonce') {
        _nonceTimer?.cancel();
        final nonce = decoded['nonce'];
        // 已注册成功/注册进行中/注册已被拒待退避/同一 nonce：
        // 忽略多余 nonce，绝不重复 register。服务器在每次注册
        // 失败后都会下发新 nonce，旧版清掉 _registerInFlight 后
        // 立刻拿它重注册，device_in_use/register_banned 等
        // 持续性拒绝就变成几秒一轮的注册死循环。
        if (_state == SignalingConnectionState.connected ||
            _registerInFlight ||
            _registerBlocked ||
            _registeredDeviceId != null ||
            nonce is! String ||
            nonce.isEmpty ||
            nonce == _lastNonceUsed) {
          _ignoredNonceCount++;
          if (_ignoredNonceCount == 1 || _ignoredNonceCount % 20 == 0) {
            DiaryLog.instance.add('忽略多余 auth_nonce '
                'state=$_state 注册中=$_registerInFlight '
                '累计忽略=$_ignoredNonceCount');
          }
          return;
        }
        _sendRegister(nonce: nonce);
      } else if (decoded['type'] == 'registered') {
        if (_state == SignalingConnectionState.connected &&
            _registeredDeviceId == _deviceId) {
          return; // 重复确认：幂等忽略，不重启心跳不刷日志。
        }
        _registerTimer?.cancel();
        _registerInFlight = false;
        _registeredDeviceId = _deviceId;
        _registeredAt = DateTime.now();
        // 不立刻清退避计数：连接活过 30 秒才算真稳定（见
        // _handleDrop），短命连接逐次拉长退避防互相顶号。
        _rateLimited = false;
        _setState(SignalingConnectionState.connected);
        _startHeartbeat(generation);
        DiaryLog.instance.add('信令注册成功 设备=$_deviceId');
      } else if (decoded['type'] == 'pong') {
        _pongSeen = true;
        _awaitingPong = false;
      } else if (decoded['type'] == 'error') {
        final code = '${decoded['code']}';
        // peer_offline 可能连刷（每帧一条）：首条+每 20 条记一次，
        // 不刷爆 500 条日志环把关键行挤出去。
        if (code == 'peer_offline') {
          _peerOfflineCount++;
          if (_peerOfflineCount == 1 || _peerOfflineCount % 20 == 0) {
            DiaryLog.instance
                .add('信令错误 $code 对方=${decoded['to']} 累计=$_peerOfflineCount');
          }
        } else {
          DiaryLog.instance.add('信令错误 $code 对方=${decoded['to']}');
        }
        if (code == 'peer_offline' ||
            code == 'from_mismatch' ||
            code == 'message_too_large') {
          // 与注册无关的错误：不许动注册闩锁（旧版一律清
          // _registerInFlight，给重复注册留了口子）。
          if (code == 'peer_offline' && !_controller.isClosed) {
            _controller.add({'kind': 'peer_offline', 'from': decoded['to']});
          }
          return;
        }
        if (code == 'rate_limited') {
          // 被限速：服务器随即断开，走长退避重连；这不是对方离线，
          // 不向上层误报 peer_offline。
          _rateLimited = true;
          _registerInFlight = false;
          _registerTimer?.cancel();
          return;
        }
        if (_state == SignalingConnectionState.connected) {
          // 已注册连接上的其它错误只记日志，不拆连接不重注册。
          return;
        }
        // 以下都是注册阶段的拒绝。
        _registerInFlight = false;
        _registerTimer?.cancel();
        if (code == 'auth_failed' &&
            !_lastRegisterHadProof &&
            !_bareRegisterRetried &&
            authProof != null) {
          // 裸注册被拒（nonce 迟到走了兼容路径）：等服务器随
          // 错误下发的新 nonce，带 proof 重试一次，不算终局。
          _bareRegisterRetried = true;
          DiaryLog.instance.add('裸注册被拒，等新 nonce 带 proof 重试');
          return;
        }
        if (code == 'auth_failed') {
          // 带 proof 还失败：设备号已被别的密钥认领，再重连也是
          // 被拒，停下等用户处理，避免无限重连触发服务器封禁。
          _authRejected = true;
          _registerBlocked = true;
          // 关掉本连接并作废其回调：不留残留 socket，
          // 用户处理后手动 connect 能干净重试。
          _generation++;
          _nonceTimer?.cancel();
          _stopHeartbeat();
          final sub = _subscription;
          _subscription = null;
          unawaited(sub?.cancel() ?? Future<void>.value());
          final channel = _channel;
          _channel = null;
          if (channel != null) {
            unawaited(channel.sink.close().catchError((Object _) {}));
          }
          _setState(SignalingConnectionState.disconnected);
          DiaryLog.instance.add('信令注册鉴权失败：设备号已被认领');
          return;
        }
        // device_in_use / register_banned / bad_device_id 等：
        // 本连接不许再拿随附 nonce 立刻重注册，断开走退避；
        // device_in_use 与 banned 走长退避，给旧连接/封禁窗口让路。
        _registerBlocked = true;
        if (code == 'device_in_use' || code == 'register_banned') {
          _rateLimited = true;
        }
        DiaryLog.instance.add('信令注册被拒 $code，断开退避重连');
        _handleDrop(generation);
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
    // 连接活过 30 秒才清退避计数；刚注册就被断（疑似同号新连接
    // 顶号，或链路抖动）保留计数，退避逐次拉长到上限，
    // 两端不再约 4 秒一轮互相顶号。
    final registeredAt = _registeredAt;
    if (registeredAt != null) {
      final lived = DateTime.now().difference(registeredAt);
      if (lived.inSeconds >= 30) {
        _reconnectAttempt = 0;
      } else {
        DiaryLog.instance.add('信令短命连接断开 存活=${lived.inSeconds}秒 '
            '退避计数=$_reconnectAttempt');
      }
      _registeredAt = null;
    }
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
      // 限速/被拒后长退避：至少等满上限间隔再重连，
      // 给服务器窗口冷却、给旧连接让路。
      _rateLimited = false;
      delay = maxReconnectDelay;
      DiaryLog.instance.add('信令长退避，${delay.inSeconds} 秒后重连');
    }
    // ±20% 抖动：同号两端/多设备不同步重连，避免撞车顶号。
    final jitterMs =
        (delay.inMilliseconds * 0.2 * (_random.nextDouble() * 2 - 1)).round();
    delay = Duration(milliseconds: delay.inMilliseconds + jitterMs);
    if (delay < const Duration(milliseconds: 200)) {
      delay = const Duration(milliseconds: 200);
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
      // 半开检测：服务器回过 pong 后，ping 超过 1.5 个心跳周期
      // 没 pong 就判定连接已死，主动断开重连，不再假装在线。
      // 从未回 pong 的旧服务器不误杀（只保活）。
      if (_awaitingPong &&
          _pongSeen &&
          _pingSentAt != null &&
          DateTime.now().difference(_pingSentAt!) > heartbeatInterval * 1.5) {
        DiaryLog.instance.add('信令心跳无 pong，判定半开断开重连');
        _handleDrop(generation);
        return;
      }
      try {
        _channel?.sink.add(jsonEncode({'type': 'ping'}));
        // 上一 ping 未回 pong 时不重置计时，否则每周期重置
        // 导致 1.5 周期半开判定永不触发（审计实锤 bug）。
        if (!_awaitingPong) _pingSentAt = DateTime.now();
        _awaitingPong = true;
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
    // 幂等 guard：同一连接同设备号已注册/注册进行中/已被拒，
    // 不重复发。
    if (_registerInFlight ||
        _registerBlocked ||
        _registeredDeviceId == _deviceId) {
      return;
    }
    if (_channel == null) return;
    _registerInFlight = true;
    if (nonce != null) _lastNonceUsed = nonce;
    final claim = authClaim;
    final proof = authProof;
    _lastRegisterHadProof = nonce != null && proof != null;
    final generation = _generation;
    try {
      _channel!.sink.add(jsonEncode({
        'type': 'register',
        'deviceId': _deviceId,
        'v': 1,
        if (claim != null) 'authClaim': claim(),
        if (nonce != null && proof != null) 'authProof': proof(nonce),
      }));
    } catch (e) {
      DiaryLog.instance.add('信令 register 发送失败 $e，断开重连');
      _handleDrop(generation);
      return;
    }
    // 注册确认计时从发出 register 起算（6 秒）：必须等服务器
    // registered 确认才算上线，超时断开退避重连。
    _registerTimer?.cancel();
    _registerTimer = Timer(const Duration(seconds: 6), () {
      if (_closed || generation != _generation) return;
      if (_state == SignalingConnectionState.connected) return;
      DiaryLog.instance.add('信令注册无确认，断开退避重连');
      _handleDrop(generation);
    });
  }

  @override
  void send(String toDeviceId, Map<String, dynamic> message) {
    if (_state != SignalingConnectionState.connected || _channel == null) {
      // 丢弃留痕（节流）：relay_hello/帧被静默吞掉曾让无画面
      // 问题无从查起。
      _droppedSendCount++;
      if (_droppedSendCount == 1 || _droppedSendCount % 50 == 0) {
        DiaryLog.instance.add('信令未连接丢弃发送 kind=${message['kind']} '
            'state=$_state 累计丢弃=$_droppedSendCount');
      }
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
    _registerTimer?.cancel();
    _registerTimer = null;
    _nonceTimer?.cancel();
    _nonceTimer = null;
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
