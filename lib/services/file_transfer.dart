import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// 文件传输：走 RTCDataChannel 分片，带分片 CRC32 + 整文件 SHA-256 校验。
///
/// 协议：
/// 文本帧（JSON，与 control 通道现有帧同形状，靠 type 区分）：
///   file_offer    发送方 -> 接收方 {id, name, size, sha256, chunkSize, chunkCount}
///   file_accept   接收方 -> 发送方 {id}
///   file_reject   接收方 -> 发送方 {id, reason}
///   file_complete 发送方 -> 接收方 {id}（分片已全部发出）
///   file_done     接收方 -> 发送方 {id, ok, error?}（校验结论）
///   file_cancel   任一端 -> 对端   {id, reason}
/// 二进制帧（每分片一帧，21 字节头 + 载荷）：
///   [0..3]  魔数 'MYDF'  [4] 版本=1  [5..12] transferId(uint64 BE)
///   [13..16] 分片序号(uint32 BE)    [17..20] 载荷 CRC32(uint32 BE)
/// 接收方按序号写入预分配缓冲，乱序/重复分片都安全；
/// file_complete 到达后核对分片齐全且整文件 SHA-256 与 offer 一致，
/// 才回调 [FileTransferService.onFileReceived] 并回 file_done ok。
///
/// 集成点（本批次不改现有文件，以下由集成方接）：
/// 1. 通道选择（二选一，推荐前者）：
///    a. 独立通道：peer_session `connectTo` 里再
///       `createDataChannel('file', RTCDataChannelInit())`，
///       被控端 `onDataChannel` 按 channel.label 分发；
///       大文件不堵 control 通道的输入事件。
///    b. 共用 control 通道：`_bindDataChannel` 的 onMessage 必须在
///       现有 `jsonDecode(message.text)` 之前先判二进制帧并转发，
///       否则二进制帧会让 jsonDecode 抛错：
///         if (message.isBinary) { fileTransfer.handleMessage(message); return; }
///       文本帧 switch 再加 file_offer/file_accept/file_reject/
///       file_complete/file_done/file_cancel 六支转发 handleMessage。
/// 2. 鉴权门：通道在密码校验前就会 open。集成方构造时传
///    `enabled: false`，auth 通过后置 true，hangUp 时置 false 并
///    [FileTransferService.dispose]；未鉴权不收文件。
/// 3. 收文件确认：传 shouldAccept 弹确认框（文件名/大小），
///    不传则自动接受——只应在已鉴权会话里自动接受。
/// 4. 发送入口：main.dart 选文件后读出字节调 [sendFile]
///    （本工程尚无 file_picker 依赖，选文件与落盘归集成方；
///    收到文件后按 ReceivedFile.name 落盘，name 已做路径清洗）。
/// 5. 背压：若所用 flutter_webrtc 版本暴露 channel.bufferedAmount，
///    可传 `bufferedAmount: () => channel.bufferedAmount ?? 0`，
///    缓冲超 1MB 时发送自动暂停等待；不传则靠分片间让步保 UI 流畅。
///
/// 已知边界：整文件在内存中重组（发送字节 + 接收缓冲各一份），
/// 默认上限 256MB；超大文件需改流式落盘，留待后续批次。

typedef FileTransferSender = void Function(RTCDataChannelMessage message);

enum FileTransferDirection { sending, receiving }

class FileTransferProgress {
  const FileTransferProgress({
    required this.transferId,
    required this.fileName,
    required this.direction,
    required this.transferredBytes,
    required this.totalBytes,
  });

  final int transferId;
  final String fileName;
  final FileTransferDirection direction;
  final int transferredBytes;
  final int totalBytes;

  double get fraction =>
      totalBytes == 0 ? 1 : transferredBytes / totalBytes;
}

class ReceivedFile {
  const ReceivedFile({
    required this.name,
    required this.bytes,
    required this.sha256,
  });

  /// 已清洗的文件名（只保留 basename，不含路径）。
  final String name;
  final Uint8List bytes;
  final String sha256;
}

class FileTransferException implements Exception {
  const FileTransferException(this.message);

  final String message;

  @override
  String toString() => 'FileTransferException: $message';
}

class _Outgoing {
  _Outgoing(this.id, this.name, this.bytes, this.sha256);

  final int id;
  final String name;
  final Uint8List bytes;
  final String sha256;

  /// null = 已接受/校验通过，非 null = 拒绝/失败原因。
  final Completer<String?> acceptResult = Completer<String?>();
  final Completer<String?> doneResult = Completer<String?>();
}

class _Incoming {
  _Incoming({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
    required this.chunkSize,
    required this.chunkCount,
  }) : buffer = Uint8List(size);

  final int id;
  final String name;
  final int size;
  final String sha256;
  final int chunkSize;
  final int chunkCount;
  final Uint8List buffer;
  final Set<int> receivedChunks = <int>{};
  int receivedBytes = 0;
}

class FileTransferService {
  FileTransferService({
    FileTransferSender? send,
    this.enabled = true,
    this.chunkSize = 16 * 1024,
    this.maxFileSize = 256 * 1024 * 1024,
    this.acceptTimeout = const Duration(seconds: 60),
    this.ackTimeout = const Duration(seconds: 60),
    this.bufferedAmount,
    this.shouldAccept,
    this.onProgress,
    this.onFileReceived,
    this.onError,
  }) : _send = send;

  factory FileTransferService.forChannel(
    RTCDataChannel channel, {
    bool enabled = true,
    Future<bool> Function(String name, int size)? shouldAccept,
    void Function(FileTransferProgress progress)? onProgress,
    void Function(ReceivedFile file)? onFileReceived,
    void Function(String reason)? onError,
  }) {
    return FileTransferService(
      send: (message) {
        channel.send(message);
      },
      enabled: enabled,
      shouldAccept: shouldAccept,
      onProgress: onProgress,
      onFileReceived: onFileReceived,
      onError: onError,
    );
  }

  static const int _headerLength = 21;
  static const int _version = 1;
  static const List<int> _magic = [0x4D, 0x59, 0x44, 0x46]; // 'MYDF'
  static const int _backpressureLimit = 1024 * 1024;

  /// 鉴权门：false 时不发、不收（offer 直接拒绝）。
  bool enabled;

  /// 分片大小。16KB 是各平台 SCTP 单帧的保守安全值；
  /// 调大可提速，但勿超过 64KB，以免个别实现拒帧。
  final int chunkSize;

  /// 接收上限（字节），超限 offer 直接拒绝，防对端撑爆内存。
  final int maxFileSize;

  final Duration acceptTimeout;
  final Duration ackTimeout;

  /// 通道待发字节探针（可选，见文件头集成点 5）。
  final int Function()? bufferedAmount;

  /// 接收确认回调；null 表示自动接受。
  final Future<bool> Function(String name, int size)? shouldAccept;

  final void Function(FileTransferProgress progress)? onProgress;
  final void Function(ReceivedFile file)? onFileReceived;
  final void Function(String reason)? onError;

  FileTransferSender? _send;
  final Map<int, _Outgoing> _outgoing = {};
  final Map<int, _Incoming> _incoming = {};
  final Set<int> _cancelled = {};
  int _idCounter = 0;

  /// 通道后到时补绑发送端（peer_session 通道在连接流程中才创建）。
  void attachSender(FileTransferSender send) {
    _send = send;
  }

  int _newTransferId() {
    final rnd = Random.secure();
    var id = 0;
    do {
      _idCounter++;
      id = (_idCounter << 31) | rnd.nextInt(1 << 31);
    } while (_outgoing.containsKey(id) || _incoming.containsKey(id));
    return id;
  }

  void _sendText(Map<String, dynamic> message) {
    _send?.call(RTCDataChannelMessage(jsonEncode(message)));
  }

  /// 发送一个文件。等对端接受后分片发送，全部发出后等对端校验结论；
  /// 被拒、校验失败、超时、取消均抛 [FileTransferException]。
  Future<void> sendFile({
    required String name,
    required Uint8List bytes,
  }) async {
    if (!enabled) throw const FileTransferException('文件传输未启用');
    if (_send == null) throw const FileTransferException('数据通道未就绪');
    if (bytes.length > maxFileSize) {
      throw const FileTransferException('文件超过大小上限');
    }
    final cleanName = sanitizeFileName(name);
    final digest = sha256.convert(bytes).toString();
    final chunkCount =
        bytes.isEmpty ? 0 : (bytes.length + chunkSize - 1) ~/ chunkSize;
    final transfer = _Outgoing(_newTransferId(), cleanName, bytes, digest);
    _outgoing[transfer.id] = transfer;
    try {
      _sendText({
        'type': 'file_offer',
        'id': transfer.id,
        'name': cleanName,
        'size': bytes.length,
        'sha256': digest,
        'chunkSize': chunkSize,
        'chunkCount': chunkCount,
      });
      final rejectReason = await transfer.acceptResult.future.timeout(
        acceptTimeout,
        onTimeout: () => '等待对端接受超时',
      );
      if (rejectReason != null) throw FileTransferException(rejectReason);

      var sent = 0;
      var lastProgressAt = DateTime.now();
      for (var index = 0; index < chunkCount; index++) {
        if (_cancelled.contains(transfer.id)) {
          throw const FileTransferException('已取消');
        }
        await _waitBackpressure(transfer.id);
        final start = index * chunkSize;
        final end = min(start + chunkSize, bytes.length);
        _send?.call(RTCDataChannelMessage.fromBinary(
          _encodeChunk(transfer.id, index, bytes, start, end),
        ));
        sent = end;
        final now = DateTime.now();
        if (sent == bytes.length ||
            now.difference(lastProgressAt).inMilliseconds >= 100) {
          lastProgressAt = now;
          onProgress?.call(FileTransferProgress(
            transferId: transfer.id,
            fileName: cleanName,
            direction: FileTransferDirection.sending,
            transferredBytes: sent,
            totalBytes: bytes.length,
          ));
        }
        if (index % 16 == 15) {
          // 让出事件循环，避免大文件发送饿死输入事件与 UI。
          await Future<void>.delayed(Duration.zero);
        }
      }
      _sendText({'type': 'file_complete', 'id': transfer.id});
      final failReason = await transfer.doneResult.future.timeout(
        ackTimeout,
        onTimeout: () => '等待对端校验结果超时',
      );
      if (failReason != null) throw FileTransferException(failReason);
    } finally {
      _outgoing.remove(transfer.id);
      _cancelled.remove(transfer.id);
    }
  }

  Future<void> _waitBackpressure(int transferId) async {
    final probe = bufferedAmount;
    if (probe == null) return;
    while (probe() > _backpressureLimit) {
      if (_cancelled.contains(transferId)) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// 取消一个进行中的传输（发送或接收均可），并通知对端。
  void cancelTransfer(int transferId, {String reason = '已取消'}) {
    // 已建接收任务的取消无需记账（迟到分片因任务不存在被丢弃）；
    // 发送中/等确认则靠记账让等待方醒来放弃。
    final outgoing = _outgoing[transferId];
    if (_incoming.remove(transferId) == null || outgoing != null) {
      _cancelled.add(transferId);
    }
    if (outgoing != null) {
      if (!outgoing.acceptResult.isCompleted) {
        outgoing.acceptResult.complete(reason);
      }
      if (!outgoing.doneResult.isCompleted) {
        outgoing.doneResult.complete(reason);
      }
    }
    _sendText({'type': 'file_cancel', 'id': transferId, 'reason': reason});
  }

  /// 挂断时调用：取消全部进行中传输（不逐个通知对端，通道即将关闭）。
  void dispose() {
    for (final transfer in _outgoing.values) {
      _cancelled.add(transfer.id);
      if (!transfer.acceptResult.isCompleted) {
        transfer.acceptResult.complete('连接已断开');
      }
      if (!transfer.doneResult.isCompleted) {
        transfer.doneResult.complete('连接已断开');
      }
    }
    _outgoing.clear();
    _incoming.clear();
    enabled = false;
  }

  /// 数据通道消息入口：二进制帧走分片，文本帧走控制协议。
  /// 非文件传输帧静默忽略，方便集成方无条件转发。
  Future<void> handleMessage(RTCDataChannelMessage message) async {
    if (message.isBinary) {
      _handleChunk(message.binary);
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(message.text);
    } on FormatException {
      return;
    }
    if (decoded is Map<String, dynamic>) {
      await _handleControl(decoded);
    }
  }

  Future<void> _handleControl(Map<String, dynamic> data) async {
    final id = data['id'];
    if (id is! int) return;
    switch (data['type']) {
      case 'file_offer':
        await _handleOffer(data, id);
        break;
      case 'file_accept':
        final transfer = _outgoing[id];
        if (transfer != null && !transfer.acceptResult.isCompleted) {
          transfer.acceptResult.complete(null);
        }
        break;
      case 'file_reject':
        final transfer = _outgoing[id];
        if (transfer != null && !transfer.acceptResult.isCompleted) {
          transfer.acceptResult
              .complete(_stringOr(data['reason'], '对端拒绝接收'));
        }
        break;
      case 'file_complete':
        _handleComplete(id);
        break;
      case 'file_done':
        final transfer = _outgoing[id];
        if (transfer != null && !transfer.doneResult.isCompleted) {
          transfer.doneResult.complete(data['ok'] == true
              ? null
              : _stringOr(data['error'], '对端校验失败'));
        }
        break;
      case 'file_cancel':
        // offer 还卡在 shouldAccept 确认框里时 _incoming 尚不存在，
        // 靠记账让 _handleOffer 醒来后放弃建任务；已建任务则无需记账。
        final transfer = _outgoing[id];
        if (_incoming.remove(id) == null || transfer != null) {
          _cancelled.add(id);
        }
        if (transfer != null) {
          final reason = _stringOr(data['reason'], '对端已取消');
          if (!transfer.acceptResult.isCompleted) {
            transfer.acceptResult.complete(reason);
          }
          if (!transfer.doneResult.isCompleted) {
            transfer.doneResult.complete(reason);
          }
        }
        break;
    }
  }

  static String _stringOr(Object? value, String fallback) =>
      value is String && value.isNotEmpty ? value : fallback;

  Future<void> _handleOffer(Map<String, dynamic> data, int id) async {
    void reject(String reason) {
      _sendText({'type': 'file_reject', 'id': id, 'reason': reason});
    }

    if (!enabled) {
      reject('文件传输未启用');
      return;
    }
    final name = data['name'];
    final size = data['size'];
    final digest = data['sha256'];
    final offerChunkSize = data['chunkSize'];
    final chunkCount = data['chunkCount'];
    if (name is! String ||
        size is! int ||
        digest is! String ||
        offerChunkSize is! int ||
        chunkCount is! int) {
      reject('文件信息不完整');
      return;
    }
    if (size < 0 || size > maxFileSize) {
      reject('文件超过大小上限');
      return;
    }
    if (offerChunkSize <= 0 || offerChunkSize > 64 * 1024) {
      reject('分片大小不合法');
      return;
    }
    final expectedChunks =
        size == 0 ? 0 : (size + offerChunkSize - 1) ~/ offerChunkSize;
    if (chunkCount != expectedChunks || digest.length != 64) {
      reject('文件信息不一致');
      return;
    }
    if (_incoming.containsKey(id)) {
      reject('传输已存在');
      return;
    }
    final cleanName = sanitizeFileName(name);
    final accept = shouldAccept;
    if (accept != null && !await accept(cleanName, size)) {
      reject('对方拒绝接收');
      return;
    }
    if (_cancelled.contains(id)) {
      _cancelled.remove(id);
      return; // 等待确认期间对端已取消，不再建接收任务。
    }
    _incoming[id] = _Incoming(
      id: id,
      name: cleanName,
      size: size,
      sha256: digest,
      chunkSize: offerChunkSize,
      chunkCount: chunkCount,
    );
    _sendText({'type': 'file_accept', 'id': id});
  }

  void _handleChunk(Uint8List frame) {
    if (frame.length < _headerLength) return;
    for (var i = 0; i < _magic.length; i++) {
      if (frame[i] != _magic[i]) return; // 非本协议二进制帧，忽略。
    }
    if (frame[4] != _version) return;
    final header = ByteData.sublistView(frame, 0, _headerLength);
    final id = header.getUint64(5);
    final index = header.getUint32(13);
    final expectedCrc = header.getUint32(17);
    final incoming = _incoming[id];
    if (incoming == null) return; // 未接受/已取消的传输，分片直接丢弃。
    if (index >= incoming.chunkCount) {
      _failIncoming(incoming, '分片序号越界');
      return;
    }
    final payloadLength = frame.length - _headerLength;
    final start = index * incoming.chunkSize;
    final expectedLength = min(incoming.chunkSize, incoming.size - start);
    if (payloadLength != expectedLength) {
      _failIncoming(incoming, '分片长度不一致');
      return;
    }
    if (_crc32(frame, _headerLength, frame.length) != expectedCrc) {
      _failIncoming(incoming, '分片校验失败');
      return;
    }
    if (!incoming.receivedChunks.add(index)) return; // 重复分片不重复计。
    incoming.buffer
        .setRange(start, start + payloadLength, frame, _headerLength);
    incoming.receivedBytes += payloadLength;
    onProgress?.call(FileTransferProgress(
      transferId: id,
      fileName: incoming.name,
      direction: FileTransferDirection.receiving,
      transferredBytes: incoming.receivedBytes,
      totalBytes: incoming.size,
    ));
  }

  void _handleComplete(int id) {
    _cancelled.remove(id);
    final incoming = _incoming.remove(id);
    if (incoming == null) return;
    if (incoming.receivedChunks.length != incoming.chunkCount) {
      _sendText({
        'type': 'file_done',
        'id': id,
        'ok': false,
        'error':
            '分片不完整 ${incoming.receivedChunks.length}/${incoming.chunkCount}',
      });
      onError?.call('接收 ${incoming.name} 失败：分片不完整');
      return;
    }
    final digest = sha256.convert(incoming.buffer).toString();
    if (digest != incoming.sha256) {
      _sendText({
        'type': 'file_done',
        'id': id,
        'ok': false,
        'error': '文件校验失败',
      });
      onError?.call('接收 ${incoming.name} 失败：SHA-256 不一致');
      return;
    }
    _sendText({'type': 'file_done', 'id': id, 'ok': true});
    onFileReceived?.call(ReceivedFile(
      name: incoming.name,
      bytes: incoming.buffer,
      sha256: digest,
    ));
  }

  void _failIncoming(_Incoming incoming, String error) {
    _incoming.remove(incoming.id);
    _sendText({
      'type': 'file_done',
      'id': incoming.id,
      'ok': false,
      'error': error,
    });
    onError?.call('接收 ${incoming.name} 失败：$error');
  }

  Uint8List _encodeChunk(
    int transferId,
    int index,
    Uint8List bytes,
    int start,
    int end,
  ) {
    final frame = Uint8List(_headerLength + (end - start));
    frame.setRange(0, _magic.length, _magic);
    frame[4] = _version;
    final header = ByteData.sublistView(frame, 0, _headerLength);
    header.setUint64(5, transferId);
    header.setUint32(13, index);
    header.setUint32(17, _crc32(bytes, start, end));
    frame.setRange(_headerLength, frame.length, bytes, start);
    return frame;
  }

  /// 只保留 basename，防对端用 ../ 之类路径穿越落盘目录。
  static String sanitizeFileName(String name) {
    final base = name.split(RegExp(r'[/\\]')).last.trim();
    if (base.isEmpty || base == '.' || base == '..') return 'unnamed';
    return base.length > 255 ? base.substring(0, 255) : base;
  }

  static final List<int> _crcTable = _buildCrcTable();

  static List<int> _buildCrcTable() {
    final table = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var crc = i;
      for (var j = 0; j < 8; j++) {
        crc = (crc & 1) != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1;
      }
      table[i] = crc;
    }
    return table;
  }

  /// 标准 CRC-32（IEEE），与 zip/png 同多项式。
  static int _crc32(List<int> data, int start, int end) {
    var crc = 0xFFFFFFFF;
    for (var i = start; i < end; i++) {
      crc = _crcTable[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
    }
    return crc ^ 0xFFFFFFFF;
  }
}
