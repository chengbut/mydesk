import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/clipboard_sync.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  String? clipboardText;

  setUp(() {
    clipboardText = null;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': clipboardText};
      }
      if (call.method == 'Clipboard.setData') {
        clipboardText =
            (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
        return null;
      }
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('remote text is applied locally and not echoed back', () async {
    final sent = <Map<String, dynamic>>[];
    final service = ClipboardSyncService(send: sent.add);
    await service.handleMessage({'type': 'clipboard', 'text': 'hello'});
    expect(clipboardText, 'hello');
    // A duplicate frame does not rewrite.
    await service.handleMessage({'type': 'clipboard', 'text': 'hello'});
    expect(clipboardText, 'hello');
    service.dispose();
  });

  test('oversize remote text is rejected with onError', () async {
    String? error;
    final service = ClipboardSyncService(
      send: (_) {},
      maxTextBytes: 4,
      onError: (e) => error = e,
    );
    await service.handleMessage({'type': 'clipboard', 'text': '12345'});
    expect(error, isNotNull);
    expect(clipboardText, isNull);
    service.dispose();
  });

  test('image frames round-trip through base64 protocol', () async {
    final sent = <Map<String, dynamic>>[];
    final service = ClipboardSyncService(send: sent.add);
    service.sendImage([1, 2, 3, 250]);
    expect(sent.single['type'], 'clipboard_image');
    expect(base64Decode(sent.single['base64'] as String), [1, 2, 3, 250]);

    List<int>? got;
    service.onRemoteImage = (bytes) => got = bytes;
    await service.handleMessage(sent.single);
    expect(got, [1, 2, 3, 250]);
    service.dispose();
  });
}
