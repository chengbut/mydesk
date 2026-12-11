import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/relay_protocol.dart';

void main() {
  test('relay frame round-trips through signaling JSON', () {
    final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);
    final msg = encodeRelayFrame(
      RelayFrame(seq: 7, width: 1280, height: 720, jpeg: jpeg),
    );
    final wire = jsonDecode(jsonEncode(msg)) as Map<String, dynamic>;
    final parsed = parseRelayFrame(wire);
    expect(parsed, isNotNull);
    expect(parsed!.seq, 7);
    expect(parsed.width, 1280);
    expect(parsed.height, 720);
    expect(parsed.jpeg, jpeg);
  });

  test('relay frame rejects bad payloads', () {
    expect(parseRelayFrame({'kind': 'offer'}), isNull);
    expect(
      parseRelayFrame({
        'kind': 'relay_frame',
        'seq': 1,
        'w': 0,
        'h': 720,
        'jpeg': base64Encode([0xFF, 0xD8]),
      }),
      isNull,
    );
    // 非 JPEG 载荷被挡。
    expect(
      parseRelayFrame({
        'kind': 'relay_frame',
        'seq': 1,
        'w': 1280,
        'h': 720,
        'jpeg': base64Encode([1, 2, 3, 4]),
      }),
      isNull,
    );
    // 超大帧被挡。
    final big = Uint8List(relayMaxJpegBytes + 1);
    big[0] = 0xFF;
    big[1] = 0xD8;
    expect(
      parseRelayFrame({
        'kind': 'relay_frame',
        'seq': 1,
        'w': 1280,
        'h': 720,
        'jpeg': base64Encode(big),
      }),
      isNull,
    );
  });

  test('relay seq acceptance: new session restarts, stale dropped', () {
    // 新会话已收序号重置为 0，被控从 1 开始的帧必须被接受
    // （旧版共用序号残留大值，第二次连接帧全被判旧丢弃）。
    expect(isNewerRelaySeq(1, 0), isTrue);
    expect(isNewerRelaySeq(2, 1), isTrue);
    expect(isNewerRelaySeq(1, 1), isFalse);
    expect(isNewerRelaySeq(3, 9), isFalse);
  });

  test('downscale widths step down to 480 without silent drop', () {
    expect(relayDownscaleWidths(1280), [1280, 1024, 800, 640, 480]);
    expect(relayDownscaleWidths(800), [800, 640, 480]);
    expect(relayDownscaleWidths(480), [480]);
    expect(relayDownscaleWidths(1000), [1000, 800, 640, 480]);
  });

  test('adaptive quality steps down when slow or large, up when fast', () {
    final down = adaptRelayQuality(
      width: 1280,
      quality: 58,
      frameBytes: 400 * 1024,
      encodeMs: 900,
    );
    expect(down.$1, lessThan(1280));
    expect(down.$2, lessThan(58));

    final up = adaptRelayQuality(
      width: 1024,
      quality: 50,
      frameBytes: 60 * 1024,
      encodeMs: 120,
    );
    expect(up.$1, greaterThan(1024));
    expect(up.$2, greaterThan(50));

    final floor = adaptRelayQuality(
      width: 800,
      quality: 40,
      frameBytes: 400 * 1024,
      encodeMs: 900,
    );
    expect(floor.$1, 800);
    expect(floor.$2, greaterThanOrEqualTo(38));
  });

  test('relay pacing delay adapts to frame size and elapsed', () {
    expect(relayNextDelay(frameBytes: 60 * 1024, elapsedMs: 50),
        const Duration(milliseconds: 150));
    expect(relayNextDelay(frameBytes: 300 * 1024, elapsedMs: 100),
        const Duration(milliseconds: 500));
    expect(relayNextDelay(frameBytes: 60 * 1024, elapsedMs: 500),
        const Duration(milliseconds: 60));
  });

  test('seq resync: stale gap accepts restarted seq (0.2.4 host)', () {
    // 已收 seq=30，被控重新鉴权后 seq 从 1 重来。
    expect(shouldAcceptRelayFrame(seq: 1, lastAcceptedSeq: 30,
        sinceLastFrame: const Duration(seconds: 1)), isFalse);
    expect(shouldAcceptRelayFrame(seq: 1, lastAcceptedSeq: 30,
        sinceLastFrame: const Duration(seconds: 7)), isTrue);
    expect(shouldAcceptRelayFrame(seq: 1, lastAcceptedSeq: 30,
        sinceLastFrame: null), isTrue);
    expect(shouldAcceptRelayFrame(seq: 31, lastAcceptedSeq: 30,
        sinceLastFrame: const Duration(seconds: 1)), isTrue);
  });
}
