import 'dart:convert';

import 'package:mydesk/services/device_identity.dart';
import 'package:mydesk/services/input_injector.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('input protocol', () {
    test('combo key event encodes modifiers for native layers', () {
      final encoded = InputInjector.encode({
        'kind': 'key',
        'type': 'press',
        'key': 'c',
        'modifiers': ['ctrl'],
      });
      final decoded = jsonDecode(encoded) as Map<String, dynamic>;
      expect(decoded['kind'], 'key');
      expect(decoded['modifiers'], ['ctrl']);
    });

    test('mouse event shape stays stable', () {
      final decoded = jsonDecode(InputInjector.encode({
        'kind': 'mouse',
        'type': 'click',
        'x': 0.5,
        'y': 0.25,
        'button': 'right',
      })) as Map<String, dynamic>;
      expect(decoded['x'], 0.5);
      expect(decoded['button'], 'right');
    });
  });

  group('signaling claim/proof', () {
    test('proof is deterministic per nonce and differs across nonces',
        () async {
      // DeviceIdentity.load needs SharedPreferences; use the pure pieces
      // through a constructed identity instead.
      final identity = DeviceIdentity('123456789', null,
          signalingSecret: 'ab' * 32);
      final p1 = identity.signalingProof('nonce-1');
      final p2 = identity.signalingProof('nonce-1');
      final p3 = identity.signalingProof('nonce-2');
      expect(p1, p2);
      expect(p1, isNot(p3));
      expect(identity.signalingClaim.length, 64);
    });
  });
}
