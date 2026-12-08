import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/device_identity.dart';

void main() {
  test('password challenge-response verifies', () {
    final verifier =
        sha256.convert(utf8.encode('secret:123456789')).toString();
    final identity = DeviceIdentity('123456789', verifier);
    final challenge = identity.makeChallenge();
    final response =
        DeviceIdentity.respond('123456789', 'secret', challenge);
    expect(identity.verifyResponse(challenge, response), isTrue);
    final wrong = DeviceIdentity.respond('123456789', 'wrong', challenge);
    expect(identity.verifyResponse(challenge, wrong), isFalse);
  });
}
