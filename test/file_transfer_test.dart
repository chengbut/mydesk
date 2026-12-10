import 'dart:async';
import 'dart:typed_data';

import 'package:mydesk/services/file_transfer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FileTransferService.sanitizeFileName', () {
    test('strips path traversal', () {
      expect(FileTransferService.sanitizeFileName('../../etc/passwd'),
          'passwd');
      expect(FileTransferService.sanitizeFileName(r'C:\a\b.txt'), 'b.txt');
      expect(FileTransferService.sanitizeFileName('..'), 'unnamed');
      expect(FileTransferService.sanitizeFileName('  '), 'unnamed');
    });
  });

  group('FileTransferService loopback', () {
    test('sends a file end to end with checksum verification', () async {
      late FileTransferService sender;
      late FileTransferService receiver;
      final received = Completer<ReceivedFile>();
      sender = FileTransferService(
        send: (m) => unawaited(receiver.handleMessage(m)),
      );
      receiver = FileTransferService(
        send: (m) => unawaited(sender.handleMessage(m)),
        onFileReceived: received.complete,
      );
      final bytes = Uint8List.fromList(
        List<int>.generate(70000, (i) => i % 251),
      );
      await sender.sendFile(name: 'hello.bin', bytes: bytes);
      final file = await received.future.timeout(const Duration(seconds: 5));
      expect(file.name, 'hello.bin');
      expect(file.bytes, bytes);
    });

    test('rejects when disabled', () async {
      final service = FileTransferService(enabled: false);
      await expectLater(
        service.sendFile(name: 'a.txt', bytes: Uint8List(1)),
        throwsA(isA<FileTransferException>()),
      );
    });

    test('shouldAccept=false rejects the offer', () async {
      late FileTransferService sender;
      late FileTransferService receiver;
      sender = FileTransferService(
        send: (m) => unawaited(receiver.handleMessage(m)),
      );
      receiver = FileTransferService(
        send: (m) => unawaited(sender.handleMessage(m)),
        shouldAccept: (_, __) async => false,
      );
      await expectLater(
        sender.sendFile(name: 'a.txt', bytes: Uint8List(3)),
        throwsA(isA<FileTransferException>()),
      );
    });
  });
}
