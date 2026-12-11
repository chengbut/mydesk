import 'dart:convert';
import 'dart:typed_data';

/// wss 中继保底协议：WebRTC 直连打不通时，屏幕 JPEG 帧与输入事件
/// 经现有信令服务器转发（Funnel 公网 wss 已通，不开 VPN 也能看）。
///
/// 信令 kind：
/// - relay_hello（主控->被控）：请求中继会话
/// - relay_challenge（被控->主控）：密码挑战码（与数据通道鉴权同一套）
/// - relay_auth（主控->被控）：挑战应答，不发明文密码
/// - relay_auth_result（被控->主控）：ok / reason
/// - relay_frame（被控->主控）：JPEG 帧（base64），限大小/帧率
/// - relay_input（主控->被控）：输入事件，结构同 control 通道 input
/// - relay_control（双向）：聊天/剪贴板/提示等控制消息
/// - relay_stop（双向）：停止中继（直连接管或挂断）
class RelayFrame {
  const RelayFrame({
    required this.seq,
    required this.width,
    required this.height,
    required this.jpeg,
  });

  final int seq;
  final int width;
  final int height;
  final Uint8List jpeg;
}

/// 单帧 JPEG 上限：base64 后约 560KB，服务器单条上限 768KB 内。
const int relayMaxJpegBytes = 420 * 1024;

/// 中继目标帧间隔：约 5fps（配合单帧字节预算下调，线速不升反降）。
const Duration relayFrameInterval = Duration(milliseconds: 200);

Map<String, dynamic> encodeRelayFrame(RelayFrame frame) => {
      'kind': 'relay_frame',
      'v': 1,
      'seq': frame.seq,
      'w': frame.width,
      'h': frame.height,
      'jpeg': base64Encode(frame.jpeg),
    };

/// 解析并校验中继帧；任何字段不合法返回 null，绝不把坏帧喂给 UI。
RelayFrame? parseRelayFrame(Map<String, dynamic> msg) {
  if (msg['kind'] != 'relay_frame') return null;
  final seq = msg['seq'];
  final w = msg['w'];
  final h = msg['h'];
  final jpeg = msg['jpeg'];
  if (seq is! int || w is! int || h is! int || jpeg is! String) return null;
  if (w <= 0 || h <= 0 || w > 7680 || h > 4320) return null;
  if (jpeg.isEmpty || jpeg.length > relayMaxJpegBytes * 2) return null;
  try {
    final bytes = base64Decode(jpeg);
    if (bytes.isEmpty || bytes.length > relayMaxJpegBytes) return null;
    // JPEG SOI 校验，挡住非图片载荷。
    if (bytes.length < 3 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      return null;
    }
    return RelayFrame(seq: seq, width: w, height: h, jpeg: bytes);
  } on FormatException {
    return null;
  }
}

/// 主控端是否接受该帧序号：只收比已收序号更新的帧。
/// 新会话时已收序号重置为 0，被控发送序号也从 1 重新开始；
/// 同一会话内被控重新鉴权不重置发送序号，避免帧被判旧丢弃。
bool isNewerRelaySeq(int seq, int lastAcceptedSeq) => seq > lastAcceptedSeq;

/// 是否接受中继帧（含 seq 重同步）：正常只收更新序号；但若上一帧
/// 已超过 [staleAfter] 没到（或从未到过），无条件接受并以该帧
/// 序号为新基准。防跨版本活锁：0.2.4 被控每次重新鉴权把发送
/// 序号清零从 1 重来，主控已收序号较大时旧逻辑整批判旧丢弃，
/// 看门狗每 4 秒重发 hello 又把序号打回 1，永远追不上=永久黑屏。
bool shouldAcceptRelayFrame({
  required int seq,
  required int lastAcceptedSeq,
  required Duration? sinceLastFrame,
  Duration staleAfter = const Duration(seconds: 6),
}) {
  if (isNewerRelaySeq(seq, lastAcceptedSeq)) return true;
  return sinceLastFrame == null || sinceLastFrame > staleAfter;
}

/// 帧超限时的降宽重试序列：从当前目标宽逐级降到 480，
/// 不静默丢帧（旧版降质仍超限就直接 return，一帧不发）。
List<int> relayDownscaleWidths(int startWidth) {
  const steps = [1600, 1280, 1024, 800, 640, 480];
  final widths = <int>[
    if (!steps.contains(startWidth)) startWidth,
    ...steps.where((w) => w <= startWidth),
  ];
  return widths.isEmpty ? const [480] : widths;
}

/// 自适应档位：编码慢/帧太大就降宽降质，快且小才缓慢升档。
/// 返回 (目标宽度, JPEG 质量)。
(int, int) adaptRelayQuality({
  required int width,
  required int quality,
  required int frameBytes,
  required int encodeMs,
}) {
  const widths = [800, 1024, 1280, 1600];
  var wi = widths.indexOf(width);
  if (wi < 0) wi = 2;
  var q = quality;
  if (encodeMs > 500 || frameBytes > 110 * 1024) {
    if (wi > 0) wi--;
    if (q > 42) q -= 8;
  } else if (encodeMs < 200 && frameBytes < 70 * 1024) {
    if (wi < widths.length - 1) wi++;
    if (q < 66) q += 4;
  }
  return (widths[wi], q.clamp(38, 72));
}

/// 自激调度下一帧延迟：目标间隔减本帧耗时，钳 60–600ms。
/// 大帧/慢编码自动拉长间隔防队头阻塞，小帧快编码提到约 5fps。
Duration relayNextDelay({required int frameBytes, required int elapsedMs}) {
  var target = relayFrameInterval.inMilliseconds;
  if (frameBytes > 160 * 1024) target = 450;
  if (frameBytes > 260 * 1024) target = 600;
  final delay = target - elapsedMs;
  return Duration(milliseconds: delay.clamp(60, 600));
}
