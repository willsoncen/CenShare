import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../models/device.dart';
import '../relay_client.dart';
import '../services/history_service.dart';
import '../services/settings_service.dart';

/// 本地接收服务：监听 53317 端口，接收对方按三层优先级打来的块，协议 §5。
///
/// - 直连（第 1 层局域网 / 第 2 层 Tailscale）：POST /transfer，见 _handleChunk。
/// - 中转（第 3 层）：接收方接受邀请后，Relay 经 transfer_token 发来
///   一次性 Token，接收方主动打开 GET /relay/:id/stream 拉块，见
///   startRelayStream。之前没接这条流：中转块只能在 Relay 内存里排 4 块，
///   发送方收到 503，跨网传输卡死，文件永远到不了接收方。
/// - 校验一次性 Token（Relay 签发；无 Relay 直连时只接受已配对设备，
///   Token 为空时按配对状态放行，见 _isTokenValid）。
/// - 逐块按块号写到正确偏移，全部到齐后校验整文件 SHA-256，通过后移到
///   `下载/<fileName>`，文件名冲突自动加 `(1)`、`(2)`；
///   校验失败删临时文件并回 `transfer_done.ok=false`。
///
/// 安全说明（与协议 §5.1 的差异，见 README）：协议要求直连 HTTPS +
/// 自签设备证书；MVP 先用 HTTP（局域网 / WireGuard 隧道内本身已隔离），
/// 直连 TLS 是 Phase 1.1 待办。Windows 防火墙需放行 53317（TCP 入站）。
class ReceiveServer {
  static const port = 53317;

  final SettingsService settings;
  final RelayClient relay;
  final HistoryService history;

  HttpServer? _server;

  /// 收到传输邀请等待用户点“接收”时，UI 通过此回调弹对话框。
  /// 返回 true = 接收，false = 拒绝。
  Future<bool> Function(TransferOffer offer)? onOffer;

  /// 直连（局域网 / Tailscale，无 Relay）收到 POST /offer 时的确认回调。
  Future<bool> Function(TransferOffer offer)? onDirectOffer;

  /// 直连（局域网 / Tailscale，无 Relay）收到 POST /pair 时的确认回调。
  Future<bool> Function(String fromDeviceId, String fromDeviceName, String code)?
      onDirectPair;

  /// 收到 POST /clipboard 时的回调：返回 true 表示已接受并写入本机剪贴板。
  Future<bool> Function(
      String fromDeviceId, String fromDeviceName, String text)?
      onClipboardReceived;

  /// 收到 POST /unpair 时的回调：对方已取消配对，本机同步取消。
  Future<void> Function(String fromDeviceId, String fromDeviceName)?
      onUnpairReceived;

  /// 文件完整接收成功后通知 UI（弹通知 / 刷新历史）。
  void Function(HistoryEntry entry)? onFileReceived;

  /// 进行中的接收：transferId → 会话。
  final Map<String, _ReceiveSession> _sessions = {};

  /// 已签发、尚未用完的一次性 Token：token → transferId。
  /// Relay 在 transfer_accept 里把 Token 同时告诉收发双方；
  /// 接收方在接受邀请时把 Token 登记在这里，发送方直连时带上。
  final Map<String, String> _validTokens = {};

  ReceiveServer({
    required this.settings,
    required this.relay,
    required this.history,
  }) {
    // 中转接收：Relay 在接收方接受邀请后发 transfer_token，
    // 凭 Token 打开下载流拉块。会话已在 acceptOffer 里登记。
    relay.transferTokenStream.listen((token) {
      final session = _sessions[token.transferId];
      if (session == null || token.token.isEmpty) return;
      unawaited(startRelayStream(
        transferId: token.transferId,
        token: token.token,
        relayUrl: token.relayUrl,
      ));
    });
  }

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _server!.listen(_handleRequest);
  }

  /// 接受一次传输邀请：登记 Token，回复 Relay，开始等待对方直连。
  Future<void> acceptOffer(TransferOffer offer, String oneTimeToken) async {
    if (oneTimeToken.isNotEmpty) {
      _validTokens[oneTimeToken] = offer.transferId;
    }
    _sessions[offer.transferId] = _ReceiveSession(
      meta: offer.file,
      fromDeviceName: offer.fromDeviceName,
      fromDeviceId: offer.fromDeviceId,
      token: oneTimeToken,
      startedAt: DateTime.now(),
    );
    relay.replyTransfer(transferId: offer.transferId, accepted: true);
  }

  void rejectOffer(TransferOffer offer) {
    relay.replyTransfer(transferId: offer.transferId, accepted: false);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (request.method == 'GET' && request.uri.path == '/identify') {
        _reply(request, 200, {
          'deviceId': settings.deviceId,
          'deviceName': settings.deviceName,
          'platform': 'windows',
          'model': 'Windows PC',
          'osVersion': 'Windows 11',
          'appVersion': '1.0.0',
        });
      } else if (request.method == 'POST' && request.uri.path == '/pair') {
        await _handlePair(request);
      } else if (request.method == 'POST' && request.uri.path == '/unpair') {
        await _handleUnpair(request);
      } else if (request.method == 'POST' && request.uri.path == '/clipboard') {
        await _handleClipboard(request);
      } else if (request.method == 'POST' && request.uri.path == '/offer') {
        await _handleOffer(request);
      } else if (request.method == 'POST' &&
          request.uri.path == '/transfer') {
        await _handleChunk(request);
      } else {
        request.response
          ..statusCode = HttpStatus.notFound
          ..write(jsonEncode({'ok': false, 'error': 'not_found'}));
        await request.response.close();
      }
    } catch (_) {
      try {
        request.response
          ..statusCode = HttpStatus.internalServerError
          ..write(jsonEncode({'ok': false, 'error': 'server_error'}));
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _handleUnpair(HttpRequest request) async {
    final bodyStr = await utf8.decoder.bind(request).join();
    Map<String, dynamic> json;
    try {
      json = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      _reply(request, 400, {'ok': false, 'error': 'bad_json'});
      return;
    }
    final fromDeviceId = json['fromDeviceId'] as String? ?? '';
    final fromDeviceName = json['fromDeviceName'] as String? ?? '对方设备';
    if (fromDeviceId.isEmpty) {
      _reply(request, 400, {'ok': false, 'error': 'invalid_unpair'});
      return;
    }
    await settings.removeTrustedDevice(fromDeviceId);
    if (onUnpairReceived != null) {
      await onUnpairReceived!(fromDeviceId, fromDeviceName);
    }
    _reply(request, 200, {'ok': true});
  }

  Future<void> _handlePair(HttpRequest request) async {
    final bodyStr = await utf8.decoder.bind(request).join();
    Map<String, dynamic> json;
    try {
      json = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      _reply(request, 400, {'ok': false, 'error': 'bad_json'});
      return;
    }
    final fromDeviceId = json['fromDeviceId'] as String? ?? '';
    final fromDeviceName = json['fromDeviceName'] as String? ?? '未知设备';
    final code = json['code'] as String? ?? '';
    if (fromDeviceId.isEmpty || code.isEmpty) {
      _reply(request, 400, {'ok': false, 'error': 'invalid_pair'});
      return;
    }
    var accepted = false;
    if (onDirectPair != null) {
      accepted = await onDirectPair!(fromDeviceId, fromDeviceName, code)
          .timeout(const Duration(seconds: 65), onTimeout: () => false);
    }
    _reply(request, 200, {
      'ok': true,
      'accepted': accepted,
      if (accepted) 'deviceId': settings.deviceId,
    });
  }

  Future<void> _handleClipboard(HttpRequest request) async {
    final bodyStr = await utf8.decoder.bind(request).join();
    if (bodyStr.length > 1024 * 1024) {
      _reply(request, 400, {'ok': false, 'error': 'payload_too_large'});
      return;
    }
    Map<String, dynamic> json;
    try {
      json = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      _reply(request, 400, {'ok': false, 'error': 'bad_json'});
      return;
    }
    final fromDeviceId = json['fromDeviceId'] as String? ?? '';
    final fromDeviceName = json['fromDeviceName'] as String? ?? '未知设备';
    final text = json['text'] as String? ?? '';
    if (text.isEmpty) {
      _reply(request, 400, {'ok': false, 'error': 'empty_clipboard'});
      return;
    }
    var accepted = false;
    if (onClipboardReceived != null) {
      accepted = await onClipboardReceived!(fromDeviceId, fromDeviceName, text)
          .timeout(const Duration(seconds: 60), onTimeout: () => false);
    }
    _reply(request, 200, {'ok': true, 'accepted': accepted});
  }

  Future<void> _handleOffer(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    Map<String, dynamic> json;
    try {
      json = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      _reply(request, 400, {'ok': false, 'error': 'bad_json'});
      return;
    }
    final transferId = json['transferId'] as String? ?? '';
    final fromDeviceId = json['fromDeviceId'] as String? ?? '';
    final fromDeviceName = json['fromDeviceName'] as String? ?? '未知设备';
    final fileName = _sanitizeFileName(json['fileName'] as String? ?? '');
    final fileSize = (json['fileSize'] as num?)?.toInt() ?? 0;
    final mimeType =
        json['mimeType'] as String? ?? 'application/octet-stream';
    final sha256Hex = json['sha256'] as String? ?? '';
    final chunkCount = (json['chunkCount'] as num?)?.toInt() ?? 0;

    if (transferId.isEmpty || chunkCount <= 0) {
      _reply(request, 400, {'ok': false, 'error': 'invalid_offer'});
      return;
    }

    final meta = TransferFileMeta(
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      sha256: sha256Hex,
      chunkCount: chunkCount,
    );
    final offer = TransferOffer(
      transferId: transferId,
      fromDeviceId: fromDeviceId,
      fromDeviceName: fromDeviceName,
      file: meta,
    );

    bool accepted =
        settings.isTrusted(fromDeviceId) && settings.autoAcceptTrusted;
    if (!accepted && onDirectOffer != null) {
      accepted = await onDirectOffer!(offer)
          .timeout(const Duration(seconds: 60), onTimeout: () => false);
    }

    if (accepted) {
      _sessions[transferId] = _ReceiveSession(
        meta: meta,
        fromDeviceName: fromDeviceName,
        fromDeviceId: fromDeviceId,
        token: '',
        startedAt: DateTime.now(),
        directAccepted: true,
      );
    }
    _reply(request, 200, {'ok': true, 'accepted': accepted});
  }

  Future<void> _handleChunk(HttpRequest request) async {
    final transferId = request.uri.queryParameters['transferId'] ?? '';
    final token = request.uri.queryParameters['token'] ?? '';
    final chunkIndex =
        int.tryParse(request.uri.queryParameters['chunkIndex'] ?? '0') ?? 0;
    final chunkCount = int.tryParse(
            request.headers.value('X-CenShare-Chunk-Count') ?? '0') ??
        0;
    final fileSha256 =
        request.headers.value('X-CenShare-File-Sha256') ?? '';
    final fileName = request.headers.value('X-CenShare-File-Name');

    final session = _sessions[transferId];
    if (session == null) {
      _reply(request, 404, {'ok': false, 'error': 'unknown_transfer'});
      return;
    }
    session.lastSenderIp =
        request.connectionInfo?.remoteAddress.address;
    session.tier = _tierForSender(session.lastSenderIp);
    if (!_isTokenValid(token, session)) {
      _reply(request, 403, {'ok': false, 'error': 'token_expired'});
      return;
    }
    if (chunkCount > 0 && chunkCount != session.meta.chunkCount) {
      _reply(request, 400, {'ok': false, 'error': 'bad_chunk_count'});
      return;
    }

    final bytes = await request.fold<List<int>>(
        [], (acc, data) => acc..addAll(data));
    final error =
        await _ingestChunk(session, chunkIndex, bytes, fileSha256);
    if (error != null) {
      _reply(request, 400, {'ok': false, 'error': error});
      return;
    }
    _reply(request, 200, {
      'ok': true,
      'chunkIndex': chunkIndex,
      'receivedBytes': bytes.length,
    });
  }

  /// 把一块字节写到临时文件的正确偏移（按块号，不按到达顺序追加），
  /// 记块哈希，收齐后整文件校验并落盘。直连 POST 与中转流共用。
  /// 返回 null 表示成功，否则为错误码。
  Future<String?> _ingestChunk(_ReceiveSession session, int chunkIndex,
      List<int> bytes, String fileSha256) async {
    if (chunkIndex < 0 || chunkIndex >= session.meta.chunkCount) {
      debugPrint(
          '[CenShare RX] bad chunk index $chunkIndex (count ${session.meta.chunkCount})');
      return 'bad_chunk_index';
    }
    if (session.receivedChunks.contains(chunkIndex)) {
      // 重发的块：幂等，直接回成功，不重复写。
      return null;
    }
    // 校验本块 SHA-256（协议 §5.1：逐块校验；这里校验块字节本身）。
    final chunkHash = sha256.convert(bytes).toString();
    if (session.chunkHashes.containsKey(chunkIndex) &&
        session.chunkHashes[chunkIndex] != chunkHash) {
      debugPrint('[CenShare RX] chunk $chunkIndex checksum mismatch');
      return 'checksum_mismatch';
    }
    session.chunkHashes[chunkIndex] = chunkHash;

    // 临时文件放在接收目录下，避免跨盘 rename 失败；
    // 通过 _ReceiveSession 串行写入（FileMode.write + setPosition），
    // 避免 FileMode.append 在并发/乱序到达时忽略 setPosition 写错偏移。
    final tempFile = await session.writeChunk(
      receiveDir: settings.receiveDir,
      offset: chunkIndex * session.meta.chunkSize,
      bytes: bytes,
    );
    session.receivedChunks.add(chunkIndex);
    debugPrint(
        '[CenShare RX] chunk $chunkIndex ok (${session.receivedChunks.length}/${session.meta.chunkCount}) transfer=${session.meta.transferId}');

    if (session.receivedChunks.length >= session.meta.chunkCount) {
      debugPrint(
          '[CenShare RX] all chunks received, finishing transfer=${session.meta.transferId}');
      await _finish(session, tempFile, fileSha256);
    }
    return null;
  }

  /// 中转接收：打开 GET /relay/:id/stream，解析帧并喂给 _ingestChunk。
  /// 帧格式：[u32BE index][u32BE len][bytes]；EOF 帧 index=0xFFFFFFFF len=0。
  /// Relay 在发送方报告完成（或取消）时先发 EOF 再关流。
  Future<void> startRelayStream({
    required String transferId,
    required String token,
    required String relayUrl,
  }) async {
    final session = _sessions[transferId];
    if (session == null || relayUrl.isEmpty) {
      debugPrint(
          '[CenShare RX] startRelayStream skipped: session=${session == null ? 'null' : 'ok'} relayUrl empty=${relayUrl.isEmpty}');
      return;
    }
    session.tier = 'relay';
    final url = '$relayUrl/stream?token=${Uri.encodeComponent(token)}';
    debugPrint('[CenShare RX] opening relay stream $url');
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(url));
      final response = await request.close();
      debugPrint(
          '[CenShare RX] relay stream HTTP ${response.statusCode} transfer=$transferId');
      if (response.statusCode != 200) return;
      var buf = <int>[];
      await for (final data in response) {
        buf.addAll(data);
        // 逐帧解析：需要 8 字节头 + len 字节体才算一帧完整。
        while (buf.length >= 8) {
          final header =
              ByteData.view(Uint8List.fromList(buf.sublist(0, 8)).buffer);
          final index = header.getUint32(0, Endian.big);
          final len = header.getUint32(4, Endian.big);
          if (buf.length < 8 + len) break;
          final payload = buf.sublist(8, 8 + len);
          buf = buf.sublist(8 + len);
          if (index == 0xFFFFFFFF && len == 0) {
            debugPrint('[CenShare RX] EOF received transfer=$transferId');
            return; // EOF
          }
          final error = await _ingestChunk(
              session, index, payload, session.meta.sha256);
          if (error != null) {
            debugPrint(
                '[CenShare RX] ingest error $error transfer=$transferId');
            return;
          }
          if (!_sessions.containsKey(transferId)) return;
        }
      }
      debugPrint('[CenShare RX] relay stream closed transfer=$transferId');
    } catch (e) {
      debugPrint('[CenShare RX] relay stream error $e transfer=$transferId');
      // 流断开：块没收齐时会话保留，等发送方重试或超时清理。
    } finally {
      client.close(force: true);
    }
  }

  bool _isTokenValid(String token, _ReceiveSession session) {
    // 有 Relay Token 时必须匹配且一次有效。
    if (session.token.isNotEmpty) {
      if (token == session.token) {
        _validTokens.remove(token);
        return true;
      }
      return false;
    }
    // 无 Relay 时（局域网 / Tailscale 直连邀请）：已确认接收或已配对设备。
    return session.directAccepted || settings.isTrusted(session.fromDeviceId);
  }

  Future<void> _finish(_ReceiveSession session, File tempFile,
      String headerSha256) async {
    await session.closeWriter();
    final expected =
        headerSha256.isNotEmpty ? headerSha256 : session.meta.sha256;
    final actual = await _hashFile(tempFile);
    debugPrint(
        '[CenShare RX] finish transfer=${session.meta.transferId} expected=$expected actual=$actual');
    if (actual != expected) {
      debugPrint('[CenShare RX] file checksum mismatch, deleting temp file');
      await tempFile.delete().catchError((_) => tempFile);
      relay.transferDone(
          transferId: session.meta.transferId,
          sha256: expected,
          ok: false);
      _sessions.remove(session.meta.transferId);
      return;
    }

    final destDir = Directory(settings.receiveDir);
    await destDir.create(recursive: true);
    final safeName = _sanitizeFileName(session.meta.fileName);
    final dest = await _uniqueFile(destDir, safeName);
    try {
      await tempFile.rename(dest.path);
    } on FileSystemException {
      // 跨磁盘/卷时 rename 会失败，回退到复制再删临时文件。
      await tempFile.copy(dest.path);
      await tempFile.delete().catchError((_) => tempFile);
    }
    debugPrint('[CenShare RX] saved to ${dest.path}');

    final entry = HistoryEntry(
      transferId: session.meta.transferId,
      fileName: safeName,
      fileSize: session.meta.fileSize,
      peerName: session.fromDeviceName,
      direction: 'receive',
      tier: session.tier,
      ok: true,
      time: DateTime.now(),
      savedPath: dest.path,
    );
    await history.add(entry);
    relay.transferDone(
        transferId: session.meta.transferId, sha256: actual, ok: true);
    _sessions.remove(session.meta.transferId);
    onFileReceived?.call(entry);
  }

  String _sanitizeFileName(String raw) {
    final base = raw.split(RegExp(r'[/\\]')).last.trim();
    if (base.isEmpty || base == '.' || base == '..') return 'censhare-file';
    return base;
  }

  String _tierForSender(String? ip) {
    if (ip == null) return 'lan';
    return ip.startsWith('100.') ? 'tailscale' : 'lan';
  }

  Future<File> _uniqueFile(Directory dir, String fileName) async {
    final sep = Platform.pathSeparator;
    var candidate = File('${dir.path}$sep$fileName');
    if (!await candidate.exists()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    var i = 1;
    while (await candidate.exists()) {
      candidate = File('${dir.path}$sep$stem($i)$ext');
      i++;
    }
    return candidate;
  }

  Future<String> _hashFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  void _reply(HttpRequest request, int status, Map<String, dynamic> json) {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(json));
    request.response.close();
  }

  Future<void> stop() async {
    for (final session in _sessions.values) {
      await session.closeWriter();
    }
    await _server?.close(force: true);
    _server = null;
  }
}

class _ReceiveSession {
  final TransferFileMeta meta;
  final String fromDeviceName;
  final String fromDeviceId;
  final String token;
  final DateTime startedAt;
  final bool directAccepted;
  final Set<int> receivedChunks = {};
  final Map<int, String> chunkHashes = {};
  String? lastSenderIp;
  /// 实际走的层：直连时由发送方 IP 定（lan/tailscale），中转流置为 relay。
  String tier = 'lan';
  File? _tempFile;
  RandomAccessFile? _raf;
  Future<void> _writeChain = Future.value();

  _ReceiveSession({
    required this.meta,
    required this.fromDeviceName,
    required this.fromDeviceId,
    required this.token,
    required this.startedAt,
    this.directAccepted = false,
  });

  Future<File> writeChunk({
    required String receiveDir,
    required int offset,
    required List<int> bytes,
  }) {
    final completer = Completer<File>();
    _writeChain = _writeChain.then((_) async {
      try {
        if (_tempFile == null) {
          final dir = Directory(receiveDir);
          await dir.create(recursive: true);
          _tempFile = File(
              '${dir.path}${Platform.pathSeparator}.censhare-${meta.transferId}.part');
          _raf = await _tempFile!.open(mode: FileMode.write);
        }
        await _raf!.setPosition(offset);
        await _raf!.writeFrom(bytes);
        completer.complete(_tempFile!);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<void> closeWriter() async {
    await _writeChain.catchError((_) {});
    await _raf?.close();
    _raf = null;
  }
}
