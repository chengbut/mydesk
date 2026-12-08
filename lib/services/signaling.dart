import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

/// 信令抽象层：只负责按设备号转发 JSON 消息，不承载画面数据。
/// 画面与控制事件走 WebRTC P2P 数据通道。
abstract class SignalingClient {
  Stream<Map<String, dynamic>> get messages;
  Future<void> connect(String deviceId);
  void send(String toDeviceId, Map<String, dynamic> message);
  Future<void> close();
}

/// WebSocket 信令实现，配合 signaling-server/ 下的参考服务器，
/// 或任何实现相同协议的公共/自建服务。
///
/// 协议：
/// - 连接后客户端发 {"type":"register","deviceId":"123456789"}
/// - 转发消息 {"type":"signal","from":"...","to":"...","data":{...}}
class WebSocketSignaling implements SignalingClient {
  WebSocketSignaling(this.url);

  final String url;
  WebSocketChannel? _channel;
  final _controller = StreamController<Map<String, dynamic>>.broadcast();
  String _deviceId = '';

  @override
  Stream<Map<String, dynamic>> get messages => _controller.stream;

  @override
  Future<void> connect(String deviceId) async {
    _deviceId = deviceId;
    _channel = WebSocketChannel.connect(Uri.parse(url));
    await _channel!.ready;
    _channel!.sink.add(jsonEncode({'type': 'register', 'deviceId': deviceId}));
    _channel!.stream.listen(
      (raw) {
        try {
          final decoded = jsonDecode(raw as String) as Map<String, dynamic>;
          if (decoded['type'] == 'signal') {
            final data = decoded['data'] as Map<String, dynamic>;
            data['from'] = decoded['from'];
            _controller.add(data);
          }
        } catch (_) {
          // 忽略无法解析的信令帧。
        }
      },
      onError: _controller.addError,
    );
  }

  @override
  void send(String toDeviceId, Map<String, dynamic> message) {
    _channel?.sink.add(jsonEncode({
      'type': 'signal',
      'from': _deviceId,
      'to': toDeviceId,
      'data': message,
    }));
  }

  @override
  Future<void> close() async {
    await _channel?.sink.close();
    await _controller.close();
  }
}
