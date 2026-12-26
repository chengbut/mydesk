import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/connection_path.dart';

IceCandidateInfo cand(String type, [String? address]) =>
    IceCandidateInfo(type: type, address: address);

void main() {
  group('classifyAddress', () {
    test('局域网私网段', () {
      expect(classifyAddress('192.168.31.123'), AddressScope.lan);
      expect(classifyAddress('10.0.0.5'), AddressScope.lan);
      expect(classifyAddress('172.16.0.1'), AddressScope.lan);
      expect(classifyAddress('172.31.255.254'), AddressScope.lan);
      // 172.32 起不在私网段。
      expect(classifyAddress('172.32.0.1'), AddressScope.public);
      expect(classifyAddress('172.15.0.1'), AddressScope.public);
    });

    test('Tailscale 100.64/10', () {
      expect(classifyAddress('100.114.172.20'), AddressScope.tailscale);
      expect(classifyAddress('100.64.0.1'), AddressScope.tailscale);
      expect(classifyAddress('100.127.255.254'), AddressScope.tailscale);
      expect(classifyAddress('100.128.0.1'), AddressScope.public);
      expect(classifyAddress('100.63.0.1'), AddressScope.public);
    });

    test('公网/回环/链路本地', () {
      expect(classifyAddress('8.8.8.8'), AddressScope.public);
      expect(classifyAddress('127.0.0.1'), AddressScope.loopback);
      expect(classifyAddress('169.254.1.2'), AddressScope.linkLocal);
    });

    test('IPv6', () {
      expect(classifyAddress('::1'), AddressScope.loopback);
      expect(classifyAddress('fd00::1'), AddressScope.lan);
      expect(classifyAddress('fc12:3456::1'), AddressScope.lan);
      expect(classifyAddress('fd7a:115c:a1e0::1'), AddressScope.tailscale);
      expect(classifyAddress('fe80::1'), AddressScope.linkLocal);
      expect(classifyAddress('fe80::1%en0'), AddressScope.linkLocal);
      expect(classifyAddress('[2400:3200::1]'), AddressScope.public);
      expect(classifyAddress('::ffff:192.168.1.2'), AddressScope.lan);
      expect(classifyAddress('::ffff:100.114.172.20'),
          AddressScope.tailscale);
      expect(classifyAddress('::'), AddressScope.unknown);
      expect(classifyAddress('ff02::1'), AddressScope.unknown);
    });

    test('mDNS 主机名按局域网', () {
      expect(classifyAddress('a1b2c3.local'), AddressScope.lan);
    });

    test('坏输入如实未知，不抛异常', () {
      expect(classifyAddress(null), AddressScope.unknown);
      expect(classifyAddress(''), AddressScope.unknown);
      expect(classifyAddress('  '), AddressScope.unknown);
      expect(classifyAddress('999.1.1.1'), AddressScope.unknown);
      expect(classifyAddress('192.168.1'), AddressScope.unknown);
      expect(classifyAddress('192.168.01.1'), AddressScope.unknown);
      expect(classifyAddress('0.0.0.0'), AddressScope.unknown);
      expect(classifyAddress('not-an-ip'), AddressScope.unknown);
      expect(classifyAddress('gggg::1'), AddressScope.unknown);
    });
  });

  group('classifyConnectionPath 三层', () {
    test('局域网 host 对 host = 第一层', () {
      final p = classifyConnectionPath(
        local: cand('host', '192.168.31.50'),
        remote: cand('host', '192.168.31.123'),
      );
      expect(p.tier, ConnectionPathTier.lanDirect);
      expect(p.isDirect, isTrue);
      expect(p.label, contains('直连'));
    });

    test('Tailscale host 对 host = 第一层', () {
      final p = classifyConnectionPath(
        local: cand('host', '100.80.1.2'),
        remote: cand('host', '100.114.172.20'),
      );
      expect(p.tier, ConnectionPathTier.lanDirect);
    });

    test('局域网对 Tailscale 混合 host 仍是第一层', () {
      final p = classifyConnectionPath(
        local: cand('host', '192.168.1.2'),
        remote: cand('host', 'fd7a:115c:a1e0::5'),
      );
      expect(p.tier, ConnectionPathTier.lanDirect);
    });

    test('srflx = 第二层公网打洞', () {
      final p = classifyConnectionPath(
        local: cand('srflx', '203.0.113.9'),
        remote: cand('host', '192.168.1.2'),
      );
      expect(p.tier, ConnectionPathTier.publicDirect);
      expect(p.isDirect, isTrue);
    });

    test('prflx = 第二层公网打洞', () {
      final p = classifyConnectionPath(
        local: cand('host', '10.0.0.2'),
        remote: cand('prflx', '198.51.100.7'),
      );
      expect(p.tier, ConnectionPathTier.publicDirect);
    });

    test('host 公网地址直挂 = 第二层', () {
      final p = classifyConnectionPath(
        local: cand('host', '203.0.113.20'),
        remote: cand('host', '192.168.1.2'),
      );
      expect(p.tier, ConnectionPathTier.publicDirect);
    });

    test('任一端 relay = 第三层中继兜底', () {
      expect(
        classifyConnectionPath(
          local: cand('relay', '203.0.113.50'),
          remote: cand('host', '192.168.1.2'),
        ).tier,
        ConnectionPathTier.relay,
      );
      // relay 优先于 srflx：只要一端走中继，画面就经中继转发。
      final p = classifyConnectionPath(
        local: cand('srflx', '203.0.113.9'),
        remote: cand('relay', '203.0.113.50'),
      );
      expect(p.tier, ConnectionPathTier.relay);
      expect(p.isDirect, isFalse);
    });

    test('未知类型/缺失如实未知', () {
      expect(classifyConnectionPath().tier, ConnectionPathTier.unknown);
      expect(
        classifyConnectionPath(local: cand('weird', '192.168.1.2')).tier,
        ConnectionPathTier.unknown,
      );
      // host 但地址拿不到（非 mDNS）不猜层级。
      expect(
        classifyConnectionPath(local: cand('host'), remote: cand('host'))
            .tier,
        ConnectionPathTier.unknown,
      );
    });

    test('mDNS host candidate = 第一层', () {
      final p = classifyConnectionPath(
        local: cand('host', 'x9y8.local'),
        remote: cand('host', '192.168.1.2'),
      );
      expect(p.tier, ConnectionPathTier.lanDirect);
    });
  });

  group('parseIceCandidateString', () {
    test('解析 host candidate', () {
      final c = parseIceCandidateString(
        'candidate:1 1 udp 2113937151 192.168.31.123 54321 typ host '
        'generation 0',
      );
      expect(c, isNotNull);
      expect(c!.type, 'host');
      expect(c.address, '192.168.31.123');
      expect(c.port, 54321);
      expect(c.protocol, 'udp');
      expect(c.scope, AddressScope.lan);
    });

    test('解析 relay candidate', () {
      final c = parseIceCandidateString(
        'candidate:2 1 udp 41885439 203.0.113.50 3478 typ relay '
        'raddr 192.168.1.2 rport 54321',
      );
      expect(c!.isRelay, isTrue);
    });

    test('坏字符串返回 null', () {
      expect(parseIceCandidateString(null), isNull);
      expect(parseIceCandidateString(''), isNull);
      expect(parseIceCandidateString('hello world'), isNull);
      expect(
        parseIceCandidateString('candidate:1 1 udp 123 1.2.3.4 5'),
        isNull,
      );
    });
  });

  group('parseSelectedConnectionPath', () {
    List<Map<String, Object?>> stats({
      String localType = 'host',
      String localAddress = '192.168.31.50',
      String remoteType = 'host',
      String remoteAddress = '192.168.31.123',
      Map<String, Object?> pairExtra = const {'selected': true},
    }) =>
        [
          {
            'id': 'pair1',
            'type': 'candidate-pair',
            'localCandidateId': 'local1',
            'remoteCandidateId': 'remote1',
            'state': 'succeeded',
            ...pairExtra,
          },
          {
            'id': 'local1',
            'type': 'local-candidate',
            'candidateType': localType,
            'address': localAddress,
            'port': 54321,
            'protocol': 'udp',
          },
          {
            'id': 'remote1',
            'type': 'remote-candidate',
            'candidateType': remoteType,
            'address': remoteAddress,
            'port': 54322,
            'protocol': 'udp',
          },
        ];

    test('selected pair 局域网直连', () {
      final p = parseSelectedConnectionPath(stats());
      expect(p, isNotNull);
      expect(p!.tier, ConnectionPathTier.lanDirect);
      expect(p.local!.address, '192.168.31.50');
      expect(p.remote!.address, '192.168.31.123');
    });

    test('selected pair 中继', () {
      final p = parseSelectedConnectionPath(stats(
        remoteType: 'relay',
        remoteAddress: '203.0.113.50',
      ));
      expect(p!.tier, ConnectionPathTier.relay);
    });

    test('nominated+succeeded 兜底挑选', () {
      final p = parseSelectedConnectionPath(stats(
        localType: 'srflx',
        localAddress: '203.0.113.9',
        pairExtra: const {'nominated': true},
      ));
      expect(p!.tier, ConnectionPathTier.publicDirect);
    });

    test('transport selectedCandidatePairId 优先', () {
      final list = stats(pairExtra: const {})
        ..addAll([
          {
            'id': 'pair2',
            'type': 'candidate-pair',
            'localCandidateId': 'local1',
            'remoteCandidateId': 'remoteRelay',
            'state': 'succeeded',
            'selected': true,
          },
          {
            'id': 'remoteRelay',
            'type': 'remote-candidate',
            'candidateType': 'relay',
            'address': '203.0.113.50',
          },
          {
            'id': 'transport1',
            'type': 'transport',
            'selectedCandidatePairId': 'pair1',
          },
        ]);
      // transport 指向 pair1（局域网），即使 pair2 标了 selected 也以
      // transport 为准。
      expect(parseSelectedConnectionPath(list)!.tier,
          ConnectionPathTier.lanDirect);
    });

    test('多个 succeeded 挑流量最大的', () {
      final list = stats(pairExtra: const {'bytesSent': 100})
        ..addAll([
          {
            'id': 'pair2',
            'type': 'candidate-pair',
            'localCandidateId': 'local1',
            'remoteCandidateId': 'remoteRelay',
            'state': 'succeeded',
            'bytesSent': 999999,
            'bytesReceived': 999999,
          },
          {
            'id': 'remoteRelay',
            'type': 'remote-candidate',
            'candidateType': 'relay',
            'address': '203.0.113.50',
          },
        ]);
      expect(parseSelectedConnectionPath(list)!.tier,
          ConnectionPathTier.relay);
    });

    test('嵌套 values 写法兼容', () {
      final p = parseSelectedConnectionPath([
        {
          'id': 'pair1',
          'type': 'candidate-pair',
          'values': {
            'selected': true,
            'state': 'succeeded',
            'localCandidateId': 'local1',
            'remoteCandidateId': 'remote1',
          },
        },
        {
          'id': 'local1',
          'type': 'local-candidate',
          'values': {'candidateType': 'host', 'ip': '100.80.1.2'},
        },
        {
          'id': 'remote1',
          'type': 'remote-candidate',
          'values': {'candidateType': 'host', 'ip': '100.114.172.20'},
        },
      ]);
      expect(p!.tier, ConnectionPathTier.lanDirect);
    });

    test('空 stats / 无 pair 返回 null', () {
      expect(parseSelectedConnectionPath([]), isNull);
      expect(
        parseSelectedConnectionPath([
          {'id': 'in1', 'type': 'inbound-rtp', 'kind': 'video'},
        ]),
        isNull,
      );
      // pair 还在 checking、没 selected/nominated，不冒充已选路径。
      expect(
        parseSelectedConnectionPath(stats(pairExtra: const {})
          ..first['state'] = 'checking'),
        isNull,
      );
    });

    test('pair 在但 candidate 条目缺失 = unknown 不空白', () {
      final p = parseSelectedConnectionPath([
        {
          'id': 'pair1',
          'type': 'candidate-pair',
          'selected': true,
          'localCandidateId': 'missing-local',
          'remoteCandidateId': 'missing-remote',
        },
      ]);
      expect(p, isNotNull);
      expect(p!.tier, ConnectionPathTier.unknown);
      expect(p.local, isNull);
      expect(p.remote, isNull);
    });
  });

  test('三层都有中文标签与说明', () {
    for (final tier in ConnectionPathTier.values) {
      expect(tier.label, isNotEmpty);
      expect(tier.description, isNotEmpty);
    }
    expect(ConnectionPathTier.lanDirect.label, contains('Tailscale'));
    expect(ConnectionPathTier.relay.label, contains('中继'));
  });
}
