/// 三层混合连接的路径分类（纯 Dart，无第三方依赖）。
///
/// 老板定的连接方式分三层，自动切换、用户只点设备卡或输设备码：
/// 1. 同局域网 / 同 Tailscale 直连（TailRemote 方式，最快）；
/// 2. 公网打洞直连（云端信令只牵线，画面两端直传，UU 方式）；
/// 3. 中继兜底（TURN 转发，慢一点但保证能连上）。
///
/// 本文件只负责「判断当前走的是哪一层」：把 WebRTC ICE candidate 的
/// 类型（host/srflx/prflx/relay）与地址范围映射到三层，并能从
/// getStats 风格的 Map 列表里挑出 selected candidate pair 来分类，
/// 供 UI 顶栏展示「局域网直连 / 公网直连 / 中继」与日记归因。
/// 真正的选路仍由 ICE 自己完成，这里不干预连接建立。
library;

/// 连接路径层级。
enum ConnectionPathTier {
  /// 第一层：同局域网或同 Tailscale 直连。
  lanDirect('局域网/Tailscale直连', '两端在同一局域网或同一 Tailscale 网络，画面直传不经任何服务器，最快。'),

  /// 第二层：公网打洞直连。
  publicDirect('公网直连', '云端信令只负责牵线，画面由两端打洞直传，不经中继服务器。'),

  /// 第三层：中继兜底。
  relay('中继兜底', '直连打不通，画面经中继服务器转发，延迟较高但保证能连上。'),

  /// 拿不到足够信息时如实报未知，不猜。
  unknown('连接路径未知', '尚未拿到 ICE 候选信息，无法判断当前走的是哪一层。');

  const ConnectionPathTier(this.label, this.description);

  /// 中文短标签，UI 顶栏直接展示。
  final String label;

  /// 中文说明，设置页/详情里解释这一层是什么意思。
  final String description;

  /// 是否为直连（第一、二层都不经中继转发画面）。
  bool get isDirect => this == lanDirect || this == publicDirect;
}

/// ICE candidate 地址所在的网络范围。
enum AddressScope {
  /// 私网局域网：192.168/16、10/8、172.16/12、IPv6 ULA（fc00::/7）、
  /// mDNS 主机名（*.local，浏览器 host candidate 常用）。
  lan,

  /// Tailscale 虚拟网：100.64/10（CGNAT 段，Tailscale 地址池）、
  /// IPv6 fd7a:115c:a1e0::/48。
  tailscale,

  /// 回环：127/8、::1（本机自连调试）。
  loopback,

  /// 链路本地：169.254/16、fe80::/10（无 DHCP 时的自分配地址，
  /// 只在同一链路内可达，按局域网直连处理）。
  linkLocal,

  /// 公网地址。
  public,

  /// 解析不了（空、格式不对、未指定地址 :: / 0.0.0.0）。
  unknown,
}

/// 判断一个 IP 地址（或 mDNS 主机名）属于哪个网络范围。
///
/// 防御式解析：空、格式错误一律 [AddressScope.unknown]，不抛异常。
AddressScope classifyAddress(String? address) {
  if (address == null) return AddressScope.unknown;
  var a = address.trim().toLowerCase();
  if (a.isEmpty) return AddressScope.unknown;
  // 去掉 IPv6 字面量的方括号与 zone id（fe80::1%en0）。
  if (a.startsWith('[') && a.endsWith(']')) a = a.substring(1, a.length - 1);
  final zone = a.indexOf('%');
  if (zone >= 0) a = a.substring(0, zone);
  if (a.isEmpty) return AddressScope.unknown;

  // mDNS 主机名只在局域网内解析，浏览器为隐私把 host candidate
  // 地址换成 *.local 时按局域网处理。
  if (a.endsWith('.local')) return AddressScope.lan;

  if (a.contains(':')) return _classifyIpv6(a);
  return _classifyIpv4(a);
}

AddressScope _classifyIpv4(String a) {
  final parts = a.split('.');
  if (parts.length != 4) return AddressScope.unknown;
  final octets = <int>[];
  for (final p in parts) {
    // 拒绝前导零以外的怪格式：纯数字、0-255。
    if (p.isEmpty || p.length > 3) return AddressScope.unknown;
    final v = int.tryParse(p);
    if (v == null || v < 0 || v > 255 || '$v' != p) {
      return AddressScope.unknown;
    }
    octets.add(v);
  }
  final o1 = octets[0], o2 = octets[1];
  if (o1 == 0) return AddressScope.unknown; // 0.0.0.0/8 未指定/软件范围
  if (o1 == 127) return AddressScope.loopback;
  if (o1 == 10) return AddressScope.lan;
  if (o1 == 192 && o2 == 168) return AddressScope.lan;
  if (o1 == 172 && o2 >= 16 && o2 <= 31) return AddressScope.lan;
  if (o1 == 169 && o2 == 254) return AddressScope.linkLocal;
  // 100.64/10 是 CGNAT 段，也是 Tailscale 的地址池；在本产品语境
  // 里出现这个段的 host candidate 即 Tailscale 虚拟网卡地址。
  if (o1 == 100 && o2 >= 64 && o2 <= 127) return AddressScope.tailscale;
  if (o1 >= 224) return AddressScope.unknown; // 组播/保留，不该做 candidate
  return AddressScope.public;
}

AddressScope _classifyIpv6(String a) {
  if (a == '::') return AddressScope.unknown; // 未指定
  if (a == '::1') return AddressScope.loopback;
  // IPv4 映射地址 ::ffff:192.168.1.2 按内嵌 IPv4 分类。
  const mapped = '::ffff:';
  if (a.startsWith(mapped)) {
    final v4 = a.substring(mapped.length);
    if (v4.contains('.')) return _classifyIpv4(v4);
  }
  // 取首段判断前缀；格式明显不对（非十六进制）报未知。
  final firstSeg = a.split(':').first;
  if (firstSeg.isEmpty) {
    // 以 :: 开头且不是上面处理过的，多为特殊地址，保守报未知，
    // 只有 ::1 已在上面命中。
    return AddressScope.unknown;
  }
  final head = int.tryParse(firstSeg, radix: 16);
  if (head == null) return AddressScope.unknown;
  // Tailscale IPv6 前缀 fd7a:115c:a1e0::/48（在 ULA 段内，先判）。
  if (a.startsWith('fd7a:115c:a1e0:') || a == 'fd7a:115c:a1e0::') {
    return AddressScope.tailscale;
  }
  if ((head & 0xfe00) == 0xfc00) return AddressScope.lan; // fc00::/7 ULA
  if ((head & 0xffc0) == 0xfe80) return AddressScope.linkLocal; // fe80::/10
  if ((head & 0xff00) == 0xff00) return AddressScope.unknown; // 组播
  return AddressScope.public;
}

/// 一个 ICE candidate 的关键信息（类型 + 地址）。
class IceCandidateInfo {
  const IceCandidateInfo({
    required this.type,
    this.address,
    this.port,
    this.protocol,
  });

  /// candidate 类型：host / srflx / prflx / relay（小写，未知原样保留）。
  final String type;

  /// candidate 地址（IP 或 *.local 主机名），拿不到为 null。
  final String? address;

  final int? port;

  /// udp / tcp，拿不到为 null。
  final String? protocol;

  AddressScope get scope => classifyAddress(address);

  bool get isRelay => type == 'relay';
  bool get isHost => type == 'host';

  /// srflx（STUN 反射）/ prflx（对端反射）都意味着公网打洞。
  bool get isReflexive => type == 'srflx' || type == 'prflx';

  @override
  String toString() {
    final addr = address ?? '?';
    final p = port != null ? ':$port' : '';
    return 'IceCandidateInfo($type $addr$p)';
  }
}

/// 从 getStats 的 local-candidate / remote-candidate 条目解析 candidate。
///
/// 字段名各平台不完全一致：类型在 `candidateType`（标准）或 `type`
/// （部分实现），地址在 `address` 或旧字段 `ip`。防御式解析，
/// 解析不出类型时返回 null。
IceCandidateInfo? parseStatsCandidate(Map<String, Object?> stat) {
  final values = _statValues(stat);
  final rawType = values['candidateType'] ?? values['candidate_type'];
  // 注意：条目自身的 type 是 local-candidate/remote-candidate，
  // 不能拿它当 candidate 类型；只有 candidateType 缺失且 type 本身
  // 是 host/srflx/prflx/relay 时才用 type。
  String? type;
  if (rawType is String && rawType.isNotEmpty) {
    type = rawType.toLowerCase();
  } else {
    final t = values['type'];
    if (t is String &&
        const {'host', 'srflx', 'prflx', 'relay'}.contains(t.toLowerCase())) {
      type = t.toLowerCase();
    }
  }
  if (type == null) return null;
  final address = values['address'] ?? values['ip'];
  final port = values['port'];
  final protocol = values['protocol'];
  return IceCandidateInfo(
    type: type,
    address: address is String && address.isNotEmpty ? address : null,
    port: port is num ? port.toInt() : int.tryParse('${port ?? ''}'),
    protocol: protocol is String ? protocol.toLowerCase() : null,
  );
}

/// 从 SDP candidate 字符串解析，如
/// `candidate:1 1 udp 2113937151 192.168.1.2 54321 typ host ...`。
/// 解析失败返回 null。
IceCandidateInfo? parseIceCandidateString(String? candidate) {
  if (candidate == null) return null;
  final parts = candidate.trim().split(RegExp(r'\s+'));
  // candidate:<foundation> <component> <protocol> <priority> <address>
  // <port> typ <type> [...]
  if (parts.length < 8 || !parts[0].startsWith('candidate:')) return null;
  final typIndex = parts.indexOf('typ');
  if (typIndex < 0 || typIndex + 1 >= parts.length) return null;
  return IceCandidateInfo(
    type: parts[typIndex + 1].toLowerCase(),
    address: parts[4],
    port: int.tryParse(parts[5]),
    protocol: parts[2].toLowerCase(),
  );
}

/// 一条已选中的连接路径：层级 + 两端 candidate。
class ConnectionPath {
  const ConnectionPath({required this.tier, this.local, this.remote});

  final ConnectionPathTier tier;
  final IceCandidateInfo? local;
  final IceCandidateInfo? remote;

  String get label => tier.label;
  String get description => tier.description;
  bool get isDirect => tier.isDirect;

  @override
  String toString() =>
      'ConnectionPath(${tier.name} local=$local remote=$remote)';
}

/// 按两端 candidate 分类连接层级。
///
/// 判定顺序（与三层定义对齐）：
/// 1. 任一端是 relay → 中继兜底（画面必经中继转发）；
/// 2. 任一端是 srflx/prflx → 公网打洞直连（反射地址意味着跨 NAT）；
/// 3. 两端都是 host：地址都在局域网/Tailscale/回环/链路本地
///    → 局域网/Tailscale直连；任一端是公网地址（设备直接挂公网 IP）
///    → 公网直连；地址都拿不到 → 未知（不猜）；
/// 4. 类型未知/缺失 → 未知。
ConnectionPath classifyConnectionPath({
  IceCandidateInfo? local,
  IceCandidateInfo? remote,
}) {
  final tier = _classifyTier(local, remote);
  return ConnectionPath(tier: tier, local: local, remote: remote);
}

ConnectionPathTier _classifyTier(
  IceCandidateInfo? local,
  IceCandidateInfo? remote,
) {
  final candidates = [local, remote].whereType<IceCandidateInfo>().toList();
  if (candidates.isEmpty) return ConnectionPathTier.unknown;
  if (candidates.any((c) => c.isRelay)) return ConnectionPathTier.relay;
  if (candidates.any((c) => c.isReflexive)) {
    return ConnectionPathTier.publicDirect;
  }
  if (candidates.every((c) => c.isHost)) {
    final scopes = candidates.map((c) => c.scope).toList();
    if (scopes.any((s) => s == AddressScope.public)) {
      return ConnectionPathTier.publicDirect;
    }
    if (scopes.every((s) => s != AddressScope.unknown)) {
      // lan / tailscale / loopback / linkLocal 都属第一层。
      return ConnectionPathTier.lanDirect;
    }
    return ConnectionPathTier.unknown;
  }
  return ConnectionPathTier.unknown;
}

/// 从 getStats 风格的 Map 列表里挑 selected candidate pair 并分类。
///
/// 输入是调用方把 flutter_webrtc 的 StatsReport 摊平后的列表，每条
/// 形如 `{'id': ..., 'type': 'candidate-pair', 'selected': true,
/// 'localCandidateId': ..., 'remoteCandidateId': ...}`，candidate 条目
/// `{'id': ..., 'type': 'local-candidate', 'candidateType': 'host',
/// 'address': '192.168.1.2', ...}`；也兼容把字段放在嵌套 `values`
/// Map 里的写法。挑选优先级：
/// 1. transport 条目的 `selectedCandidatePairId` 指向的 pair；
/// 2. `selected == true` 的 pair（旧规范字段）；
/// 3. `nominated == true` 且 `state == 'succeeded'` 的 pair；
/// 4. 任一 `state == 'succeeded'` 的 pair（流量最大的优先）。
///
/// 空列表或没有任何 candidate-pair 时返回 null；pair 找到了但两端
/// candidate 条目缺失时返回层级为 unknown 的 [ConnectionPath]，
/// 让 UI 能如实显示「连接路径未知」而不是空白。
ConnectionPath? parseSelectedConnectionPath(
  List<Map<String, Object?>> stats,
) {
  if (stats.isEmpty) return null;

  final byId = <String, Map<String, Object?>>{};
  final pairs = <Map<String, Object?>>[];
  String? transportSelectedPairId;
  for (final stat in stats) {
    final values = _statValues(stat);
    final id = values['id'];
    if (id is String && id.isNotEmpty) byId[id] = stat;
    switch (values['type']) {
      case 'candidate-pair':
        pairs.add(stat);
      case 'transport':
        final selectedId = values['selectedCandidatePairId'];
        if (selectedId is String && selectedId.isNotEmpty) {
          transportSelectedPairId = selectedId;
        }
    }
  }
  if (pairs.isEmpty) return null;

  Map<String, Object?>? chosen;
  if (transportSelectedPairId != null) {
    final target = byId[transportSelectedPairId];
    if (target != null && _statValues(target)['type'] == 'candidate-pair') {
      chosen = target;
    }
  }
  chosen ??= _firstPair(pairs, (v) => v['selected'] == true);
  chosen ??= _firstPair(
    pairs,
    (v) => v['nominated'] == true && v['state'] == 'succeeded',
  );
  chosen ??= _bestSucceededPair(pairs);
  if (chosen == null) return null;

  final values = _statValues(chosen);
  final local = _candidateById(byId, values['localCandidateId']);
  final remote = _candidateById(byId, values['remoteCandidateId']);
  return classifyConnectionPath(local: local, remote: remote);
}

Map<String, Object?>? _firstPair(
  List<Map<String, Object?>> pairs,
  bool Function(Map<String, Object?> values) test,
) {
  for (final pair in pairs) {
    if (test(_statValues(pair))) return pair;
  }
  return null;
}

/// 多个 succeeded pair 时挑收发字节最多的（真正在跑流量的那条）。
Map<String, Object?>? _bestSucceededPair(List<Map<String, Object?>> pairs) {
  Map<String, Object?>? best;
  var bestBytes = -1;
  for (final pair in pairs) {
    final values = _statValues(pair);
    if (values['state'] != 'succeeded') continue;
    final sent = values['bytesSent'];
    final received = values['bytesReceived'];
    final bytes = (sent is num ? sent.toInt() : 0) +
        (received is num ? received.toInt() : 0);
    if (bytes > bestBytes) {
      bestBytes = bytes;
      best = pair;
    }
  }
  return best;
}

IceCandidateInfo? _candidateById(
  Map<String, Map<String, Object?>> byId,
  Object? id,
) {
  if (id is! String || id.isEmpty) return null;
  final stat = byId[id];
  if (stat == null) return null;
  return parseStatsCandidate(stat);
}

/// 兼容两种 stats 摊平写法：字段直接在条目里，或嵌在 `values` 里
/// （flutter_webrtc 的 StatsReport.values）。嵌套时以 values 为准，
/// 条目顶层的 id/type 补进去。
Map<String, Object?> _statValues(Map<String, Object?> stat) {
  final nested = stat['values'];
  if (nested is Map) {
    final merged = <String, Object?>{};
    nested.forEach((k, v) => merged['$k'] = v);
    merged.putIfAbsent('id', () => stat['id']);
    merged.putIfAbsent('type', () => stat['type']);
    return merged;
  }
  return stat;
}
