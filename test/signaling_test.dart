import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mydesk/services/signaling.dart';

String sha(String input) => sha256.convert(utf8.encode(input)).toString();

/// Minimal in-process signaling server implementing the 0.2.0 protocol:
/// nonce on connect, TOFU claim on first register, proof afterwards.
class _MiniServer {
  HttpServer? _http;
  final Map<String, String> claims = {};
  String? lastProof;
  String? issuedNonce;
  int registerCount = 0;
  bool nonceAfterRegistered = false;

  /// 模拟同号已被占用：每次 register 都回 device_in_use + 新 nonce
  /// （真实服务器行为），旧客户端会拿新 nonce 立刻重注册死循环。
  bool deviceInUse = false;

  Future<int> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http!.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      String? registeredId;
      const nonce = 'testnonce123';
      issuedNonce = nonce;
      socket.add(jsonEncode({'type': 'auth_nonce', 'nonce': nonce}));
      socket.listen((raw) {
        final msg = jsonDecode(raw as String) as Map<String, dynamic>;
        if (msg['type'] == 'register') {
          registerCount++;
          if (deviceInUse) {
            socket.add(jsonEncode({'type': 'error', 'code': 'device_in_use'}));
            socket.add(
                jsonEncode({'type': 'auth_nonce', 'nonce': 'freshNonce789'}));
            return;
          }
          final id = msg['deviceId'] as String;
          final claim = msg['authClaim'] as String?;
          final proof = msg['authProof'] as String?;
          lastProof = proof;
          final known = claims[id];
          if (known == null) {
            if (claim != null) claims[id] = claim;
            registeredId = id;
            socket.add(jsonEncode({'type': 'registered', 'deviceId': id}));
            if (nonceAfterRegistered) {
              socket.add(
                  jsonEncode({'type': 'auth_nonce', 'nonce': 'extraNonce456'}));
            }
          } else if (proof != null && proof == sha('$known:$nonce')) {
            registeredId = id;
            socket.add(jsonEncode({'type': 'registered', 'deviceId': id}));
            if (nonceAfterRegistered) {
              socket.add(
                  jsonEncode({'type': 'auth_nonce', 'nonce': 'extraNonce456'}));
            }
          } else {
            socket.add(
              jsonEncode({'type': 'error', 'code': 'auth_failed'}),
            );
          }
        } else if (msg['type'] == 'ping') {
          // ignored
        }
        // ignore signal forwarding in this mini server
        if (registeredId != null && msg['type'] == 'signal') {
          socket.add(jsonEncode({'type': 'pong'}));
        }
      });
    });
    return _http!.port;
  }

  Future<void> stop() async {
    await _http?.close(force: true);
  }
}

void main() {
  test('registers with claim+proof and reaches connected state', () async {
    final server = _MiniServer();
    final port = await server.start();
    const claim = 'test-claim-value';
    final signaling = WebSocketSignaling(
      'ws://127.0.0.1:$port',
      authClaim: () => claim,
      authProof: (nonce) => sha('$claim:$nonce'),
    );
    final connected = signaling.connectionStates
        .firstWhere((s) => s == SignalingConnectionState.connected)
        .timeout(const Duration(seconds: 5));
    await signaling.connect('123456789');
    await connected;
    expect(server.claims['123456789'], claim);
    expect(server.lastProof, sha('$claim:${server.issuedNonce}'));
    await signaling.close();
    await server.stop();
  });

  test('wrong proof is rejected and client stops in disconnected', () async {
    final server = _MiniServer();
    final port = await server.start();
    server.claims['123456789'] = 'real-claim';
    final signaling = WebSocketSignaling(
      'ws://127.0.0.1:$port',
      authClaim: () => 'attacker-claim',
      authProof: (nonce) => sha('attacker-claim:$nonce'),
    );
    await signaling.connect('123456789');
    // Give the exchange a moment, then assert never connected.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(signaling.connectionState, SignalingConnectionState.disconnected);
    await signaling.close();
    await server.stop();
  });

  test('nonce after registered does not re-register (0.2.0 loop regression)',
      () async {
    final server = _MiniServer()..nonceAfterRegistered = true;
    final port = await server.start();
    const claim = 'test-claim-value';
    final signaling = WebSocketSignaling(
      'ws://127.0.0.1:$port',
      authClaim: () => claim,
      authProof: (nonce) => sha('$claim:$nonce'),
    );
    final connected = signaling.connectionStates
        .firstWhere((s) => s == SignalingConnectionState.connected)
        .timeout(const Duration(seconds: 5));
    await signaling.connect('123456789');
    await connected;
    // Old client would re-register on the extra nonce and loop forever.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(server.registerCount, 1);
    expect(signaling.connectionState, SignalingConnectionState.connected);
    await signaling.close();
    await server.stop();
  });

  test('repeated connect with same device id is idempotent', () async {
    final server = _MiniServer();
    final port = await server.start();
    const claim = 'test-claim-value';
    final signaling = WebSocketSignaling(
      'ws://127.0.0.1:$port',
      authClaim: () => claim,
      authProof: (nonce) => sha('$claim:$nonce'),
    );
    final connected = signaling.connectionStates
        .firstWhere((s) => s == SignalingConnectionState.connected)
        .timeout(const Duration(seconds: 5));
    // 连接中与已连接后重复调用都不许新开 socket 同号注册顶号。
    final first = signaling.connect('123456789');
    await signaling.connect('123456789');
    await first;
    await connected;
    await signaling.connect('123456789');
    await signaling.connect('123456789');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(server.registerCount, 1);
    expect(signaling.connectionState, SignalingConnectionState.connected);
    await signaling.close();
    await server.stop();
  });

  test('device_in_use does not re-register on the fresh nonce', () async {
    final server = _MiniServer()..deviceInUse = true;
    final port = await server.start();
    const claim = 'test-claim-value';
    final signaling = WebSocketSignaling(
      'ws://127.0.0.1:$port',
      authClaim: () => claim,
      authProof: (nonce) => sha('$claim:$nonce'),
    );
    await signaling.connect('123456789');
    // 旧版：error 清闩锁 + 随附 nonce 立刻重注册，几秒一轮死循环。
    // 新版：断开长退避，窗口内只注册一次。
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    expect(server.registerCount, 1);
    expect(signaling.connectionState, SignalingConnectionState.reconnecting);
    await signaling.close();
    await server.stop();
  });
}
