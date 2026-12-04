import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../models/device.dart';
import '../relay_client.dart';
import '../services/history_service.dart';
import '../services/settings_service.dart';
import '../services/tailscale_service.dart';

/// 传输进度回调。
class TransferProgress {
  final String transferId;
  final int sentChunks;
  final int totalChunks;
  final TransferTier tier;
  final String status; // 'waiting' | 'sending' | 'done' | 'failed'

  const TransferProgress({
    required this.transferId,
    required this.sentChunks,
    required this.totalChunks,
    required this.tier,
    required this.status,
  });

  double get fraction =>
      totalChunks == 0 ? 0 : sentChunks / totalChunks;
}

/// 发送方传输管理器：三层优先级，顺序尝试，绝不跳级（协议 §5）。
///
/// 1. 局域网直连：`POST http://<对方局域网 IP>:53317/transfer?...`，3 秒超时。
/// 2. Tailscale 直连：`POST http://<对方 100.x IP>:53317/transfer?...`，3 秒超时。
/// 3. a1-01 中转：`POST https://<relay>/relay/<transferId>`。
/// 任何一步成功即停；三步都失败回 `timeout` / `device_offline`。
///
/// 安全说明（与协议 §5.1 的差异，见 README）：
/// 协议要求直连走 HTTPS + 自签设备证书；MVP 先用 HTTP（局域网 / WireGuard
/// 隧道内本身已隔离），一次性 Token 仍按协议校验。直连 TLS（自签证书）
/// 是 Phase 1.1 的待办，见 README。
class TransferManager {
  static const directTimeout = Duration(seconds: 3);
  static const relayChunkTimeout = Duration(seconds: 30);
  static const maxFileSize = 2 * 1024 * 1024 * 1024; // 2 GiB，协议 §2

  final RelayClient relay;
  final SettingsService settings;
  final HistoryService history;
  final TailscaleService? tailscale;

  final _progressController =
      StreamController<TransferProgress>.broadcast();
  Stream<TransferProgress> get progressStream =>
      _progressController.stream;

  /// 等待对方接受的传输：transferId → completer。
  final Map<String, Completer<TransferAccept>> _pendingAccepts = {};

  TransferManager({
    required this.relay,
    required this.settings,
    required this.history,
    this.tailscale,
  }) {
    relay.acceptStream.listen((accept) {
      _pendingAccepts.remove(accept.transferId)?.complete(accept);
    });
  }

  /// 发送一个文件给目标设备。返回实际走的层级，失败抛 TransferException。
  Future<TransferTier> sendFile({
    required File file,
    required Device target,
  }) async {
    final fileSize = await file.length();
    if (fileSize > maxFileSize) {
      throw const TransferException(
          '文件超过 2 GiB 上限', 'file_too_large');
    }
    final fileName = file.path.split(Platform.pathSeparator).last;
    final transferId = newUuidV4();
    // 1 MiB 一块，向上取整；空文件算 1 块（发一个 0 字节块建会话）。
    final chunkCount =
        fileSize == 0 ? 1 : (fileSize + 1048575) ~/ 1048576;
    final sha256Hex = await _hashFile(file);

    final meta = TransferFileMeta(
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: _mimeTypeFor(fileName),
      sha256: sha256Hex,
      chunkCount: chunkCount,
    );

    // 1) 仅依赖 Relay 的未配对设备不能直接发（协议 §6）；有局域网/Tailscale 直连地址且非仅 Relay 发现时可直接走 POST /offer。
    final fallbackDirectAddrs = _directAddressesOf(target);
    final requireRelayPair =
        target.source == DeviceSource.relay || fallbackDirectAddrs.isEmpty;
    if (relay.connected &&
        requireRelayPair &&
        !settings.isTrusted(target.deviceId) &&
        !target.paired) {
      throw const TransferException('未配对，请先配对', 'not_paired');
    }

    // 2) 信令：经 Relay 请求对方接受（协议 §4.4）。
    //    若目标非 Relay 发现且已有局域网/Tailscale 直连地址，直接走 HTTP POST /offer 邀请，不卡 60 秒等 Relay。
    TransferAccept? accept;
    if (relay.connected &&
        (target.source == DeviceSource.relay || fallbackDirectAddrs.isEmpty)) {
      final completer = Completer<TransferAccept>();
      _pendingAccepts[transferId] = completer;
      relay.requestTransfer(
          transferId: transferId, toDeviceId: target.deviceId, file: meta);
      try {
        accept = await completer.future
            .timeout(const Duration(seconds: 60));
      } on TimeoutException {
        _pendingAccepts.remove(transferId);
        if (fallbackDirectAddrs.isEmpty) {
          throw const TransferException('对方 60 秒内未回应', 'timeout');
        }
        debugPrint('[CenShare TX] relay offer timeout, falling back to direct /offer');
      }
      if (accept != null && !accept.accepted) {
        throw const TransferException('对方拒绝接收', 'transfer_cancelled');
      }
    }

    // 3) 按三层顺序传文件（合并 Relay 回包与本地发现的直连地址，绝不丢掉 Tailscale IP）。
    final token = accept?.oneTimeToken ?? '';
    final directAddresses = _mergeAddresses(
      accept?.directAddresses ?? const [],
      fallbackDirectAddrs,
    );

    TransferTier usedTier;
    try {
      usedTier = await _sendByTiers(
        file: file,
        meta: meta,
        token: token,
        directAddresses: directAddresses,
        relayUrl: accept?.relayUrl ?? _relayHttpUrl(),
        transferId: transferId,
      );
    } on TransferException {
      rethrow;
    }

    await history.add(HistoryEntry(
      transferId: transferId,
      fileName: fileName,
      fileSize: fileSize,
      peerName: target.deviceName,
      direction: 'send',
      tier: usedTier.name,
      ok: true,
      time: DateTime.now(),
    ));
    return usedTier;
  }

  List<DeviceAddress> _mergeAddresses(
      List<DeviceAddress> primary, List<DeviceAddress> secondary) {
    final seen = <String>{};
    final out = <DeviceAddress>[];
    for (final a in [...primary, ...secondary]) {
      final key = '${a.kind.name}:${a.ip}:${a.port}';
      if (seen.add(key)) out.add(a);
    }
    return out;
  }

  List<DeviceAddress> _directAddressesOf(Device target) {
    final addrs = <DeviceAddress>[];
    final lan = target.lanAddress;
    if (lan != null) addrs.add(lan);
    final ts = target.tailscaleAddress;
    if (ts != null) addrs.add(ts);
    return addrs;
  }

  String _relayHttpUrl() {
    // relayUrl 是 wss://host[:port]/ws，或设置里填的 https://host 根地址，
    // 文件走 https://host[:port]。地址为空（用户还没填）时返回空串，
    // 调用方走“未配置中转地址”的失败分支，不崩溃。
    // 公网中转无显式端口时走默认 443，绝不能补 :3000——3000 只绑了
    // 127.0.0.1 与 Tailscale 内网，不对外暴露，补了反而连不上。
    final ws = settings.relayUrl;
    final uri = Uri.tryParse(ws);
    if (uri == null || uri.host.isEmpty) return '';
    final scheme =
        (uri.scheme == 'wss' || uri.scheme == 'https') ? 'https' : 'http';
    return uri.hasPort ? '$scheme://${uri.host}:${uri.port}' : '$scheme://${uri.host}';
  }

  Future<TransferTier> _sendByTiers({
    required File file,
    required TransferFileMeta meta,
    required String token,
    required List<DeviceAddress> directAddresses,
    required String relayUrl,
    required String transferId,
  }) async {
    // 第 1 层：局域网直连。
    final lan = _firstOfKind(directAddresses, AddressKind.lan);
    if (lan != null) {
      _emit(meta.transferId, 0, TransferTier.lan, 'sending', totalChunks: meta.chunkCount);
      if (await _tryDirect(
          file: file,
          meta: meta,
          token: token,
          address: lan,
          tier: TransferTier.lan)) {
        _emit(meta.transferId, meta.chunkCount, TransferTier.lan, 'done', totalChunks: meta.chunkCount);
        return TransferTier.lan;
      }
    }

    // 第 2 层：Tailscale 直连。
    final ts =
        _firstOfKind(directAddresses, AddressKind.tailscale);
    if (ts != null) {
      _emit(meta.transferId, 0, TransferTier.tailscale, 'sending', totalChunks: meta.chunkCount);
      if (await _tryDirect(
          file: file,
          meta: meta,
          token: token,
          address: ts,
          tier: TransferTier.tailscale)) {
        _emit(meta.transferId, meta.chunkCount, TransferTier.tailscale,
            'done', totalChunks: meta.chunkCount);
        return TransferTier.tailscale;
      }
    }

    // 第 3 层：Relay 中转（兜底）。
    if (relayUrl.isEmpty) {
      debugPrint('[CenShare TX] relay skipped: relayUrl empty');
      throw const TransferException('直连失败，且未配置中转地址', 'timeout');
    }
    debugPrint('[CenShare TX] trying relay $relayUrl');
    _emit(meta.transferId, 0, TransferTier.relay, 'sending', totalChunks: meta.chunkCount);
    final ok = await _tryRelay(
      file: file,
      meta: meta,
      token: token,
      relayUrl: relayUrl,
    );
    if (!ok) {
      debugPrint('[CenShare TX] relay tier failed');
      _emit(meta.transferId, 0, TransferTier.relay, 'failed', totalChunks: meta.chunkCount);
      throw const TransferException('三层传输全部失败，目标可能离线', 'timeout');
    }
    _emit(meta.transferId, meta.chunkCount, TransferTier.relay, 'done', totalChunks: meta.chunkCount);
    return TransferTier.relay;
  }

  static const int _maxConcurrentChunks = 4;

  static const directChunkTimeout = Duration(seconds: 15);
  static const directOfferTimeout = Duration(seconds: 65);

  /// 直连一层：若无 Relay Token 先 POST /offer 登记接收会话，再 4 路并发分块 POST。
  /// 任一块失败（超时 / 非 200 / 校验失败）即整层失败，由上层降级到下一层。
  Future<bool> _tryDirect({
    required File file,
    required TransferFileMeta meta,
    required String token,
    required DeviceAddress address,
    required TransferTier tier,
  }) async {
    final client = HttpClient();
    client.connectionTimeout = directTimeout;
    client.maxConnectionsPerHost = _maxConcurrentChunks;
    if (tier == TransferTier.tailscale) {
      final proxyPort = tailscale?.proxyPort;
      if (proxyPort != null) {
        client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
      }
    }
    try {
      if (token.isEmpty) {
        final offerAccepted = await _sendDirectOffer(client, address, meta);
        if (offerAccepted == null) return false;
        if (!offerAccepted) {
          throw const TransferException('对方拒绝接收', 'transfer_cancelled');
        }
      }
      final raf = await file.open();
      try {
        return await _uploadChunksConcurrently(
          raf: raf,
          meta: meta,
          tier: tier,
          uploadOne: (index, chunk) async {
            final uri = Uri.parse(
                'http://${address.ip}:${address.port}/transfer'
                '?transferId=${meta.transferId}&token=$token&chunkIndex=$index');
            final request = await client
                .postUrl(uri)
                .timeout(directTimeout);
            // 必须显式写 Content-Length：不写时 Dart 默认用 chunked 编码，
            // 对方 NanoHTTPD 读不到 Content-Length 会认为 body 是空的。
            request.contentLength = chunk.length;
            request.headers.set('Content-Type', 'application/octet-stream');
            request.headers.set('X-CenShare-Chunk-Index', '$index');
            request.headers
                .set('X-CenShare-Chunk-Count', '${meta.chunkCount}');
            request.headers.set('X-CenShare-File-Sha256', meta.sha256);
            request.add(chunk);
            final response =
                await request.close().timeout(directChunkTimeout);
            final body = await response.transform(utf8.decoder).join();
            if (response.statusCode != 200) return false;
            final json = jsonDecode(body) as Map<String, dynamic>;
            return json['ok'] == true;
          },
        );
      } finally {
        await raf.close();
      }
    } on TransferException {
      rethrow;
    } catch (e) {
      debugPrint('[CenShare TX] direct ${tier.name} error: $e');
      return false; // 超时 / 连接失败 → 降级。
    } finally {
      client.close(force: true);
    }
  }

  /// 直连双向配对：向目标 :53317/pair 发 6 位码，返回对方 deviceId 表示确认，null 表示拒绝/失败。
  Future<String?> sendDirectPair({
    required Device target,
    required String code,
  }) async {
    final addrs = _directAddressesOf(target);
    for (final address in addrs) {
      final client = HttpClient();
      client.connectionTimeout = directTimeout;
      if (address.kind == AddressKind.tailscale) {
        final proxyPort = tailscale?.proxyPort;
        if (proxyPort != null) {
          client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
        }
      }
      try {
        final uri = Uri.parse('http://${address.ip}:${address.port}/pair');
        final req = await client.postUrl(uri).timeout(directTimeout);
        final payload = utf8.encode(jsonEncode({
          'fromDeviceId': settings.deviceId,
          'fromDeviceName': settings.deviceName,
          'code': code,
        }));
        req.contentLength = payload.length;
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        req.add(payload);
        final resp = await req.close().timeout(directOfferTimeout);
        final body = await resp.transform(utf8.decoder).join();
        if (resp.statusCode != 200) continue;
        final json = jsonDecode(body) as Map<String, dynamic>;
        if (json['ok'] == true && json['accepted'] == true) {
          final id = json['deviceId'] as String?;
          return (id != null && id.isNotEmpty) ? id : target.deviceId;
        }
        if (json['ok'] == true && json['accepted'] == false) {
          return null;
        }
      } catch (e) {
        debugPrint('[CenShare TX] direct /pair error: $e');
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// 直连发送剪贴板文本：按当前发现通道优先排序（LAN/Tailscale），失败自动重试一次。
  /// 返回实际走的层，拒绝抛 TransferException，不可达返回 null。
  Future<TransferTier?> sendClipboard({
    required Device target,
    required String text,
  }) async {
    final rawAddrs = _directAddressesOf(target);
    final addrs = target.source == DeviceSource.tailscale
        ? rawAddrs.reversed.toList()
        : rawAddrs;
    final payload = utf8.encode(jsonEncode({
      'id': newUuidV4(),
      'fromDeviceId': settings.deviceId,
      'fromDeviceName': settings.deviceName,
      'text': text,
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    }));
    for (final address in addrs) {
      final tier = address.kind == AddressKind.lan
          ? TransferTier.lan
          : TransferTier.tailscale;
      for (var attempt = 0; attempt < 2; attempt++) {
        final client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 2);
        if (address.kind == AddressKind.tailscale) {
          final proxyPort = tailscale?.proxyPort;
          if (proxyPort != null) {
            client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
          }
        }
        try {
          final uri =
              Uri.parse('http://${address.ip}:${address.port}/clipboard');
          final req =
              await client.postUrl(uri).timeout(const Duration(seconds: 2));
          req.contentLength = payload.length;
          req.headers.set('Content-Type', 'application/json; charset=utf-8');
          req.add(payload);
          final resp =
              await req.close().timeout(const Duration(seconds: 15));
          final body = await resp.transform(utf8.decoder).join();
          if (resp.statusCode != 200) break;
          final json = jsonDecode(body) as Map<String, dynamic>;
          if (json['ok'] == true && json['accepted'] == true) {
            return tier;
          }
          if (json['ok'] == true && json['accepted'] == false) {
            throw const TransferException('对方拒绝接收剪贴板', 'transfer_cancelled');
          }
          break;
        } on TransferException {
          rethrow;
        } catch (e) {
          debugPrint('[CenShare TX] direct /clipboard error (attempt=$attempt): $e');
          if (attempt == 0) {
            await Future.delayed(const Duration(milliseconds: 150));
          }
        } finally {
          client.close(force: true);
        }
      }
    }
    return null;
  }

  /// 直连同步取消配对：通知对方移除本机信任记录。
  Future<bool> sendUnpair({required Device target}) async {
    final addrs = _directAddressesOf(target);
    for (final address in addrs) {
      final client = HttpClient();
      client.connectionTimeout = directTimeout;
      if (address.kind == AddressKind.tailscale) {
        final proxyPort = tailscale?.proxyPort;
        if (proxyPort != null) {
          client.findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
        }
      }
      try {
        final uri = Uri.parse('http://${address.ip}:${address.port}/unpair');
        final req = await client.postUrl(uri).timeout(directTimeout);
        final payload = utf8.encode(jsonEncode({
          'fromDeviceId': settings.deviceId,
          'fromDeviceName': settings.deviceName,
        }));
        req.contentLength = payload.length;
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        req.add(payload);
        final resp = await req.close().timeout(directTimeout);
        await resp.drain<void>();
        if (resp.statusCode == 200) return true;
      } catch (e) {
        debugPrint('[CenShare TX] direct /unpair error: $e');
      } finally {
        client.close(force: true);
      }
    }
    return false;
  }

  /// 直连握手：向对方 :53317/offer 发元信息，返回 true=接受，false=拒绝，null=不可达/失败。
  Future<bool?> _sendDirectOffer(
      HttpClient client, DeviceAddress address, TransferFileMeta meta) async {
    try {
      final uri = Uri.parse('http://${address.ip}:${address.port}/offer');
      final payload = utf8.encode(jsonEncode({
        'transferId': meta.transferId,
        'fromDeviceId': settings.deviceId,
        'fromDeviceName': settings.deviceName,
        'fileName': meta.fileName,
        'fileSize': meta.fileSize,
        'mimeType': meta.mimeType,
        'sha256': meta.sha256,
        'chunkCount': meta.chunkCount,
      }));
      final request = await client.postUrl(uri).timeout(directTimeout);
      request.contentLength = payload.length;
      request.headers.contentType = ContentType.json;
      request.add(payload);
      final response = await request.close().timeout(directOfferTimeout);
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) return null;
      final json = jsonDecode(body) as Map<String, dynamic>;
      if (json['ok'] != true) return null;
      return json['accepted'] == true;
    } catch (e) {
      debugPrint('[CenShare TX] direct /offer error: $e');
      return null;
    }
  }

  /// 中转：4 路并发分块 POST 到 Relay，单块 30 秒超时（协议 §2）。
  /// 遇到 503 receiver_not_ready（接收方尚未连上流）时短暂退避重试，避免大/多块并发误判失败。
  Future<bool> _tryRelay({
    required File file,
    required TransferFileMeta meta,
    required String token,
    required String relayUrl,
  }) async {
    final client = HttpClient();
    client.connectionTimeout = relayChunkTimeout;
    client.maxConnectionsPerHost = _maxConcurrentChunks;
    try {
      final raf = await file.open();
      try {
        return await _uploadChunksConcurrently(
          raf: raf,
          meta: meta,
          tier: TransferTier.relay,
          uploadOne: (index, chunk) async {
            final uri = Uri.parse(
                '$relayUrl/relay/${meta.transferId}'
                '?token=$token&chunkIndex=$index');
            for (var attempt = 0; attempt < 20; attempt++) {
              final request = await client
                  .postUrl(uri)
                  .timeout(relayChunkTimeout);
              request.contentLength = chunk.length;
              request.headers.set('Content-Type', 'application/octet-stream');
              request.headers.set('X-CenShare-Chunk-Index', '$index');
              request.headers
                  .set('X-CenShare-Chunk-Count', '${meta.chunkCount}');
              request.headers.set('X-CenShare-File-Sha256', meta.sha256);
              request.add(chunk);
              final response = await request
                  .close()
                  .timeout(relayChunkTimeout);
              final body = await response.transform(utf8.decoder).join();
              debugPrint(
                  '[CenShare TX] relay chunk $index POST ${response.statusCode} $body');
              if (response.statusCode == 503) {
                await Future.delayed(const Duration(milliseconds: 300));
                continue;
              }
              if (response.statusCode != 200) return false;
              final json = jsonDecode(body) as Map<String, dynamic>;
              return json['ok'] == true;
            }
            return false;
          },
        );
      } finally {
        await raf.close();
      }
    } catch (e) {
      debugPrint('[CenShare TX] relay chunk POST error $e');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 并发分块上传调度：最多 _maxConcurrentChunks 个 worker 同时在飞，
  /// 串行读文件避免 RandomAccessFile.setPosition 竞态，任一块失败立即中止其余块。
  Future<bool> _uploadChunksConcurrently({
    required RandomAccessFile raf,
    required TransferFileMeta meta,
    required TransferTier tier,
    required Future<bool> Function(int index, List<int> chunk) uploadOne,
  }) async {
    var nextIndex = 0;
    var completed = 0;
    var failed = false;
    Future<void> readLock = Future.value();

    Future<List<int>> readLocked(int idx) {
      final c = Completer<List<int>>();
      readLock = readLock.then((_) async {
        try {
          c.complete(await _readChunk(raf, idx, meta.chunkSize));
        } catch (e, st) {
          c.completeError(e, st);
        }
      });
      return c.future;
    }

    Future<void> worker() async {
      while (!failed) {
        final idx = nextIndex;
        if (idx >= meta.chunkCount) return;
        nextIndex++;
        final chunk = await readLocked(idx);
        if (failed) return;
        final ok = await uploadOne(idx, chunk);
        if (!ok) {
          failed = true;
          return;
        }
        completed++;
        _emit(meta.transferId, completed, tier, 'sending',
            totalChunks: meta.chunkCount);
      }
    }

    final workerCount = meta.chunkCount < _maxConcurrentChunks
        ? meta.chunkCount
        : _maxConcurrentChunks;
    await Future.wait(List.generate(workerCount, (_) => worker()));
    return !failed;
  }

  Future<List<int>> _readChunk(
      RandomAccessFile raf, int index, int chunkSize) async {
    await raf.setPosition(index * chunkSize);
    return raf.read(chunkSize);
  }

  Future<String> _hashFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  String _mimeTypeFor(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    return switch (ext) {
      'pdf' => 'application/pdf',
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'mp4' => 'video/mp4',
      'mp3' => 'audio/mpeg',
      'txt' => 'text/plain',
      'doc' => 'application/msword',
      'docx' =>
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'xls' => 'application/vnd.ms-excel',
      'xlsx' =>
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'zip' => 'application/zip',
      _ => 'application/octet-stream',
    };
  }

  DeviceAddress? _firstOfKind(
      List<DeviceAddress> addresses, AddressKind kind) {
    for (final a in addresses) {
      if (a.kind == kind) return a;
    }
    return null;
  }

  void _emit(String transferId, int sent, TransferTier tier, String status,
      {int totalChunks = 0}) {
    _progressController.add(TransferProgress(
      transferId: transferId,
      sentChunks: sent,
      totalChunks: totalChunks,
      tier: tier,
      status: status,
    ));
  }

  Future<void> dispose() async {
    await _progressController.close();
  }
}

class TransferException implements Exception {
  final String message;
  final String code; // 协议 §7 错误码

  const TransferException(this.message, this.code);

  @override
  String toString() => message;
}
