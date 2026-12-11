import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/app_settings.dart';

void main() {
  group('migrateSignaling (zero-fill upgrade to Funnel default)', () {
    test('no saved value uses new default', () {
      expect(AppSettings.migrateSignaling(null),
          AppSettings.defaultSignalingUrls);
      expect(AppSettings.migrateSignaling(''),
          AppSettings.defaultSignalingUrls);
    });

    test('legacy default list migrates', () {
      expect(
        AppSettings.migrateSignaling(
            'ws://100.114.172.20:8080,ws://192.168.31.123:8080,'
            'ws://192.168.31.122:8080'),
        AppSettings.defaultSignalingUrls,
      );
    });

    test('legacy subset / reordered / single address migrates', () {
      expect(
        AppSettings.migrateSignaling(
            'ws://100.114.172.20:8080,ws://192.168.31.123:8080'),
        AppSettings.defaultSignalingUrls,
      );
      expect(
        AppSettings.migrateSignaling('ws://100.114.172.20:8080'),
        AppSettings.defaultSignalingUrls,
      );
      expect(
        AppSettings.migrateSignaling(
            ' ws://192.168.31.122:8080 , ws://100.114.172.20:8080 '),
        AppSettings.defaultSignalingUrls,
      );
    });

    test('new default starts with Funnel wss', () {
      expect(AppSettings.defaultSignalingUrls,
          startsWith('wss://windows.taild216cb.ts.net'));
    });

    test('user-entered address is preserved', () {
      const custom = 'wss://example.com:9000';
      expect(AppSettings.migrateSignaling(custom), custom);
      const mixed = 'ws://100.114.172.20:8080,wss://example.com:9000';
      expect(AppSettings.migrateSignaling(mixed), mixed);
    });
  });
}
