import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 剪贴板同步：本机复制 -> 对端剪贴板，对端复制 -> 本机剪贴板。
///
/// 协议（走现有 control 数据通道的 JSON 文本帧，与 challenge/auth/input
/// 同形状，靠 type 区分）：
///   {"type": "clipboard", "text": "...", "seq": 3}
///
/// 防回环：记住「最后一次见到的文本」[_lastSeen] 与「最后一次由远端
/// 写入本机的文本」[_lastApplied]。
/// - 远端文本写入本机前先把两者都设为该文本，轮询再读到它时
///   与 _lastSeen 相同，直接跳过，不会再发回去。
/// - 本机轮询发现新文本时先更新 _lastSeen 再发送，同一文本只发一次。
/// 两端同时复制不同内容时以最后到达者为准（seq 仅作日志/去重参考，
/// 不做跨端排序——两端 seq 各自计数，不可比）。
///
/// 集成点（本批次不改现有文件，以下由集成方接）：
/// 1. peer_session.dart：`final clipboardSync = ClipboardSyncService
///    .forChannel(_dataChannel!)` 需在通道 open 后建；或先建服务、
///    通道就绪后调 [ClipboardSyncService.attachSender]。
///    密码校验通过（auth_result ok / auth 校验 ok）后才 [start]，
///    未鉴权连接不许读写本机剪贴板；hangUp 时 [stop]。
/// 2. peer_session `_bindDataChannel` 的 onMessage switch 加一支：
///    `case 'clipboard': await clipboardSync.handleMessage(data); break;`
/// 3. main.dart：设置区加「同步剪贴板」开关控制 start/stop。
///
/// 平台注意：Flutter 无跨平台剪贴板变化监听，只能轮询；
/// iOS 读取剪贴板可能弹系统粘贴授权提示，且后台受限——
/// 集成方应只在会话已连接且 App 在前台时 start。
class ClipboardSyncService {
  ClipboardSyncService({
    void Function(Map<String, dynamic> message)? send,
    this.pollInterval = const Duration(milliseconds: 800),
    this.maxTextBytes = 200 * 1024,
    this.syncEmpty = false,
    this.onRemoteApplied,
    this.onError,
  }) : _send = send;

  /// 绑定到现有数据通道：JSON 文本帧发送，与 peer_session 现有
  /// `channel.send(RTCDataChannelMessage(jsonEncode({...})))` 一致。
  factory ClipboardSyncService.forChannel(
    RTCDataChannel channel, {
    Duration pollInterval = const Duration(milliseconds: 800),
    void Function(String text)? onRemoteApplied,
    void Function(String reason)? onError,
  }) {
    return ClipboardSyncService(
      send: (message) {
        channel.send(RTCDataChannelMessage(jsonEncode(message)));
      },
      pollInterval: pollInterval,
      onRemoteApplied: onRemoteApplied,
      onError: onError,
    );
  }

  /// 轮询间隔。太短费电且 iOS 提示更频繁，800ms 是跟手与开销的折中。
  final Duration pollInterval;

  /// 单条文本上限（UTF-8 字节）。数据通道单帧过大易被 SCTP 拒绝，
  /// 超限直接跳过并报 [onError]，不静默截断（截断的文本粘过去是错的）。
  final int maxTextBytes;

  /// 是否同步空文本。默认否：避免一端清空剪贴板把对端也抹掉。
  final bool syncEmpty;

  /// 远端文本已写入本机剪贴板时回调（界面可轻提示）。
  final void Function(String text)? onRemoteApplied;

  /// 超限等跳过原因回调，不抛异常打断会话。
  final void Function(String reason)? onError;

  void Function(Map<String, dynamic> message)? _send;
  Timer? _timer;
  String? _lastSeen;
  String? _lastApplied;
  int _seq = 0;
  bool _polling = false;
  int _generation = 0;

  bool get isRunning => _timer != null;

  /// 通道后到时补绑发送端（peer_session 通道在连接流程中才创建）。
  void attachSender(void Function(Map<String, dynamic> message) send) {
    _send = send;
  }

  /// 开始轮询本机剪贴板。重复调用无副作用。
  /// 启动时先记下当前文本为基线，不把连接前的旧剪贴板推给对端。
  Future<void> start() async {
    if (_timer != null) return;
    final generation = ++_generation;
    _lastSeen = await _readLocal();
    // 等待读剪贴板期间被 stop 或重复 start 时，本轮作废不建定时器。
    if (generation != _generation || _timer != null) return;
    _timer = Timer.periodic(pollInterval, (_) => _poll());
  }

  void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  void dispose() => stop();

  Future<String?> _readLocal() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text;
    } on PlatformException {
      // 个别平台无剪贴板权限时静默跳过本轮，不打断会话。
      return null;
    }
  }

  Future<void> _poll() async {
    if (_polling) return; // 上一轮读剪贴板未返回时不叠加。
    _polling = true;
    try {
      final text = await _readLocal();
      if (text == null || text == _lastSeen) return;
      _lastSeen = text;
      if (text == _lastApplied) return; // 远端刚写入的，不回发。
      _sendText(text);
    } finally {
      _polling = false;
    }
  }

  /// 立即把本机当前剪贴板发给对端（界面「发送剪贴板」按钮用）。
  /// 即使与上次相同也发——用户主动点按即明确意图。
  Future<void> sendNow() async {
    final text = await _readLocal();
    if (text == null) return;
    _lastSeen = text;
    _sendText(text);
  }

  void _sendText(String text) {
    if (text.isEmpty && !syncEmpty) return;
    if (utf8.encode(text).length > maxTextBytes) {
      onError?.call('剪贴板文本过大，未同步');
      return;
    }
    final send = _send;
    if (send == null) return; // 通道未就绪，丢弃本条不排队（剪贴板以最新为准）。
    _seq++;
    send({'type': 'clipboard', 'text': text, 'seq': _seq});
  }

  /// 最近一次收到的远端剪贴板图片（PNG/JPEG 字节）。
  /// Flutter 的 Clipboard API 只能读写文本，图片无法写进系统剪贴板，
  /// 这里只做到“传过来并交给 UI 展示/保存”，这是平台 API 限制。
  List<int>? lastRemoteImage;

  /// 远端图片到达回调（UI 可提示并提供保存）。
  void Function(List<int> bytes)? onRemoteImage;

  /// 把一张图片发给对端（走同一 control 通道，base64 文本帧）。
  /// 单张上限约 5MB（base64 后约 6.7MB），再大请用文件传输。
  void sendImage(List<int> bytes) {
    if (bytes.length > 5 * 1024 * 1024) {
      onError?.call('剪贴板图片过大，未同步');
      return;
    }
    final send = _send;
    if (send == null) return;
    send({'type': 'clipboard_image', 'base64': base64Encode(bytes)});
  }

  /// 处理对端发来的 clipboard 帧（peer_session onMessage 转发进来）。
  /// 非 clipboard 帧忽略，方便集成方无条件转发。
  Future<void> handleMessage(Map<String, dynamic> data) async {
    if (data['type'] == 'clipboard_image') {
      final encoded = data['base64'];
      if (encoded is String) {
        try {
          final bytes = base64Decode(encoded);
          lastRemoteImage = bytes;
          onRemoteImage?.call(bytes);
        } catch (_) {
          // 坏帧忽略。
        }
      }
      return;
    }
    if (data['type'] != 'clipboard') return;
    final text = data['text'];
    if (text is! String) return;
    if (text.isEmpty && !syncEmpty) return;
    if (utf8.encode(text).length > maxTextBytes) {
      onError?.call('对端剪贴板文本过大，已忽略');
      return;
    }
    if (text == _lastApplied) return; // 重复帧不重复写。
    // 先记账再写剪贴板：轮询读到的正是这份文本时会被 _lastSeen 挡下，
    // 这是防回环的关键一步，顺序不可换。
    _lastApplied = text;
    _lastSeen = text;
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } on PlatformException {
      // 写入失败时本机仍是旧文本：把基线重置为当前本机文本，
      // 否则下一轮轮询会把旧文本当新复制回发给对端。
      _lastApplied = null;
      _lastSeen = await _readLocal();
      onError?.call('写入本机剪贴板失败');
      return;
    }
    onRemoteApplied?.call(text);
  }
}
