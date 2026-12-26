import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/connection_path.dart';
import 'package:mydesk/services/peer_session.dart';

void main() {
  group('resolveEffectiveConnectionPath', () {
    const lan = ConnectionPath(tier: ConnectionPathTier.lanDirect);
    const public = ConnectionPath(tier: ConnectionPathTier.publicDirect);
    const turnRelay = ConnectionPath(tier: ConnectionPathTier.relay);

    test('直连出画面时以 ICE 分类为准', () {
      final path = resolveEffectiveConnectionPath(
        icePath: lan,
        relayFrameShowing: false,
        relayMode: false,
        directPictureLive: true,
      );
      expect(path.tier, ConnectionPathTier.lanDirect);
      expect(path.isDirect, isTrue);
    });

    test('wss 中继帧顶画面时如实报中继，不冒充 ICE 直连', () {
      final path = resolveEffectiveConnectionPath(
        icePath: lan,
        relayFrameShowing: true,
        relayMode: true,
        directPictureLive: true,
      );
      expect(path.tier, ConnectionPathTier.relay);
      expect(path.isDirect, isFalse);
    });

    test('已切中继模式但直连还没活过来时报中继兜底', () {
      final path = resolveEffectiveConnectionPath(
        icePath: public,
        relayFrameShowing: false,
        relayMode: true,
        directPictureLive: false,
      );
      expect(path.tier, ConnectionPathTier.relay);
    });

    test('中继转后台保底、直连活着时回到 ICE 层级', () {
      final path = resolveEffectiveConnectionPath(
        icePath: public,
        relayFrameShowing: false,
        relayMode: false,
        directPictureLive: true,
      );
      expect(path.tier, ConnectionPathTier.publicDirect);
    });

    test('TURN 中继的 ICE 分类原样透传', () {
      final path = resolveEffectiveConnectionPath(
        icePath: turnRelay,
        relayFrameShowing: false,
        relayMode: false,
        directPictureLive: true,
      );
      expect(path.tier, ConnectionPathTier.relay);
    });

    test('未知保持未知，不猜', () {
      final path = resolveEffectiveConnectionPath(
        icePath: unknownConnectionPath,
        relayFrameShowing: false,
        relayMode: false,
        directPictureLive: false,
      );
      expect(path.tier, ConnectionPathTier.unknown);
      expect(path.label, '连接路径未知');
    });
  });

  group('connectionPathWarningFor', () {
    test('中继带警告语义', () {
      final warning = connectionPathWarningFor(ConnectionPathTier.relay);
      expect(warning, contains('中继'));
      expect(warning, contains('延迟较高'));
    });

    test('直连与未知无警告文案', () {
      expect(connectionPathWarningFor(ConnectionPathTier.lanDirect), '');
      expect(connectionPathWarningFor(ConnectionPathTier.publicDirect), '');
      expect(connectionPathWarningFor(ConnectionPathTier.unknown), '');
    });
  });
}
