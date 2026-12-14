import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'models/device.dart';
import 'services/settings_service.dart';

/// Relay 信令客户端：WebSocket 长连到用户在设置里填的中转地址
///（SettingsService.relayUrl，缺省为空串；协议 §4）。
///
/// 职责只限于发现兜底（C）与传输信令：注册、心跳、设备列表、配对、发送请求。
/// 文件本身不走 WebSocket，走 HTTPS 分块（见 transfer_manager.dart）。
///
/// Relay 连接失败时，RelayClient 把状态置为离线并按 5 秒退避重连，
/// 局域网组播与 Tailscale 手动添加仍可正常工作，不影响直连传输。
class RelayClient {
  final SettingsService settings;

  WebSocketChannel? _channel;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  StreamSubscription? _subscription;
  bool _closed = false;
  int _reconnectDelaySeconds = 5;
  int _connGen = 0;
  List<DeviceAddress> _cachedAddresses = const [];

  /// 当前 Relay 连接状态。
  bool connected = false;

  /// Relay 推来的在线设备列表（去重后，来源标记为 relay）。
  final _deviceListController =
      StreamController<List<Device>>.broadcast();
  Stream<List<Device>> get deviceListStream => _deviceListController.stream;

  /// 收到的传输邀请（transfer_offer），UI 弹“接收 / 拒绝”。
  final _offerController =
      StreamController<TransferOffer>.broadcast();
  Stream<TransferOffer> get offerStream => _offerController.stream;

  /// 配对邀请（pair_offer），UI 提示输入 6 位码。
  final _pairOfferController =
      StreamController<PairOffer>.broadcast();
  Stream<PairOffer> get pairOfferStream => _pairOfferController.stream;

  /// 一次传输的接受结果（transfer_accept），含一次性 Token 与直连地址。
  final _acceptController =
      StreamController<TransferAccept>.broadcast();
  Stream<TransferAccept> get acceptStream => _acceptController.stream;

  /// 配对结果（pair_result），含对方 deviceId。
  final _pairResultController = StreamController<PairResult>.broadcast();
  Stream<PairResult> get pairResultStream => _pairResultController.stream;

  /// 本机发起配对后 Relay 回的 6 位码（pair_code），本机展示给对方输入。
  final _pairCodeController = StreamController<PairCode>.broadcast();
  Stream<PairCode> get pairCodeStream => _pairCodeController.stream;

  /// 接收方接受传输后 Relay 发来的一次性 Token（transfer_token），
  final _transferTokenController =
      StreamController<TransferToken>.broadcast();
  Stream<TransferToken> get transferTokenStream =>
      _transferTokenController.stream;

  /// 连接状态变化（UI 显示“中转：已连接 / 未连接”）。
  final _connectionController = StreamController<bool>.broadcast();
  Stream<bool> get connectionStream => _connectionController.stream;

  RelayClient(this.settings);

  /// 建立连接并注册本机：先清理旧连接，等待握手 ready 后再标记在线，避免假在线闪断。
  Future<void> connect() async {
    if (_closed) return;
    final myGen = ++_connGen;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final oldSub = _subscription;
    final oldCh = _channel;
    _subscription = null;
    _channel = null;
    if (connected) {
      connected = false;
      _connectionController.add(false);
    }
    unawaited(oldSub?.cancel());
    unawaited(oldCh?.sink.close());

    final url = _relayWsUrl(settings.relayUrl);
    if (url == null) {
      _deviceListController.add(const []);
      return;
    }
    try {
      final channel = WebSocketChannel.connect(url);
      _channel = channel;
      await channel.ready.timeout(const Duration(seconds: 8));
      if (_closed || _connGen != myGen) {
        unawaited(channel.sink.close());
        return;
      }
      _subscription = channel.stream.listen(
        _onMessage,
        onError: (_) => _onDisconnected(myGen),
        onDone: () => _onDisconnected(myGen),
        cancelOnError: true,
      );
      connected = true;
      _connectionController.add(true);
      _reconnectDelaySeconds = 5;
      _sendRegister();
      _startHeartbeat();
    } catch (_) {
      if (_connGen == myGen) {
        _scheduleReconnect();
      }
    }
  }

  void _onDisconnected(int gen) {
    if (_closed || _connGen != gen) return;
    _scheduleReconnect();
  }

  Uri? _relayWsUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final String scheme;
    if (uri.scheme == 'https') {
      scheme = 'wss';
    } else if (uri.scheme == 'http') {
      scheme = 'ws';
    } else if (uri.scheme == 'wss' || uri.scheme == 'ws') {
      scheme = uri.scheme;
    } else {
      scheme = 'wss';
    }
    final path = (uri.path.isEmpty || uri.path == '/') ? '/ws' : uri.path;
    final query = Map<String, String>.from(uri.queryParameters);
    final token = settings.relayToken;
    if (token.isNotEmpty) query['token'] = token;
    return uri.replace(
      scheme: scheme,
      path: path,
      queryParameters: query.isEmpty ? null : query,
    );
  }

  void _sendRegister() {
    final device = {
      'deviceId': settings.deviceId,
      'deviceName': settings.deviceName,
      'platform': 'windows',
      'model': 'Windows PC',
      'osVersion': 'Windows 11',
      'appVersion': '1.0.0',
      'addresses': _cachedAddresses.map((a) => a.toJson()).toList(),
    };
    _send({
      'type': 'register',
      'device': device,
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 发现服务拿到本机地址后调用：始终缓存地址，已连接时立刻重发注册。
  void updateAddresses(List<DeviceAddress> addresses) {
    _cachedAddresses = List.unmodifiable(addresses);
    if (!connected) return;
    _sendRegister();
  }

  /// 设备名变更后刷新注册。
  void refreshRegistration() {
    if (connected) _sendRegister();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      _send({
        'type': 'ping',
        'timestampMs': DateTime.now().millisecondsSinceEpoch,
      });
    });
  }

  void _scheduleReconnect() {
    if (_closed) return;
    if (connected) {
      connected = false;
      _connectionController.add(false);
      _deviceListController.add(const []);
    }
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    if (_relayWsUrl(settings.relayUrl) == null) return;
    final delay = Duration(seconds: _reconnectDelaySeconds);
    _reconnectTimer = Timer(delay, connect);
    if (_reconnectDelaySeconds < 30) _reconnectDelaySeconds *= 2;
  }

  void _onMessage(dynamic raw) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw as String) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (msg['type'] as String?) {
      case 'device_list':
        final devices = (msg['devices'] as List? ?? const [])
            .whereType<Map>()
            .map((m) => Device.fromJson(
                  Map<String, dynamic>.from(m),
                  source: DeviceSource.relay,
                ))
            .where((d) => d.deviceId != settings.deviceId)
            .toList();
        _deviceListController.add(devices);
        break;
      case 'transfer_offer':
        _offerController.add(TransferOffer.fromJson(msg));
        break;
      case 'pair_offer':
        _pairOfferController.add(PairOffer.fromJson(msg));
        break;
      case 'transfer_accept':
        _acceptController.add(TransferAccept.fromJson(msg));
        break;
      case 'pair_result':
        _pairResultController.add(PairResult.fromJson(msg));
        break;
      case 'pair_code':
        _pairCodeController.add(PairCode.fromJson(msg));
        break;
      case 'transfer_token':
        _transferTokenController.add(TransferToken.fromJson(msg));
        break;
      case 'pong':
        break;
      case 'registered':
        break;
    }
  }

  void requestTransfer({
    required String transferId,
    required String toDeviceId,
    required TransferFileMeta file,
  }) {
    _send({
      'type': 'request_transfer',
      'transferId': transferId,
      'fromDeviceId': settings.deviceId,
      'toDeviceId': toDeviceId,
      'file': file.toJson(),
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void replyTransfer({required String transferId, required bool accepted}) {
    _send({
      'type': 'transfer_accept',
      'transferId': transferId,
      'accepted': accepted,
    });
  }

  void transferDone(
      {required String transferId, required String sha256, bool ok = true}) {
    _send({
      'type': 'transfer_done',
      'transferId': transferId,
      'sha256': sha256,
      'ok': ok,
    });
  }

  void transferCancel(
      {required String transferId, String reason = 'user_cancelled'}) {
    _send({
      'type': 'transfer_cancel',
      'transferId': transferId,
      'reason': reason,
    });
  }

  /// 发起配对：同时携带 toDeviceId（优先精确匹配）与 toDeviceName。
  void pairRequest({required String toDeviceName, String? toDeviceId}) {
    _send({
      'type': 'pair_request',
      'fromDeviceId': settings.deviceId,
      'toDeviceName': toDeviceName,
      if (toDeviceId != null && toDeviceId.isNotEmpty) 'toDeviceId': toDeviceId,
    });
  }

  void pairConfirm({
    required String fromDeviceId,
    required String toDeviceId,
    required String code,
  }) {
    _send({
      'type': 'pair_confirm',
      'fromDeviceId': fromDeviceId,
      'toDeviceId': toDeviceId,
      'code': code,
    });
  }

  void _send(Map<String, dynamic> msg) {
    try {
      _channel?.sink.add(jsonEncode(msg));
    } catch (_) {
      // 发送失败由 onError/onDone 触发重连，这里不抛。
    }
  }

  Future<void> dispose() async {
    _closed = true;
    _heartbeatTimer?.cancel();
    _reconnectTimer?.cancel();
    await _subscription?.cancel();
    await _channel?.sink.close();
    await _deviceListController.close();
    await _offerController.close();
    await _pairOfferController.close();
    await _acceptController.close();
    await _pairResultController.close();
    await _pairCodeController.close();
    await _transferTokenController.close();
    await _connectionController.close();
  }
}

/// Relay → 接收方：传输邀请（协议 §4.4）。
class TransferOffer {
  final String transferId;
  final String fromDeviceId;
  final String fromDeviceName;
  final TransferFileMeta file;

  const TransferOffer({
    required this.transferId,
    required this.fromDeviceId,
    required this.fromDeviceName,
    required this.file,
  });

  factory TransferOffer.fromJson(Map<String, dynamic> json) => TransferOffer(
        transferId: json['transferId'] as String? ?? '',
        fromDeviceId: json['fromDeviceId'] as String? ?? '',
        fromDeviceName: json['fromDeviceName'] as String? ?? '未知设备',
        file: TransferFileMeta.fromJson(
            Map<String, dynamic>.from(
                (json['file'] as Map? ?? {}) as Map<dynamic, dynamic>)),
      );
}

/// Relay → 发送方：接受结果，含一次性 Token 与建议直连地址（协议 §4.4）。
class TransferAccept {
  final String transferId;
  final bool accepted;
  final String oneTimeToken;
  final List<DeviceAddress> directAddresses;
  final String relayUrl;

  const TransferAccept({
    required this.transferId,
    required this.accepted,
    this.oneTimeToken = '',
    this.directAddresses = const [],
    this.relayUrl = '',
  });

  factory TransferAccept.fromJson(Map<String, dynamic> json) =>
      TransferAccept(
        transferId: json['transferId'] as String? ?? '',
        accepted: json['accepted'] as bool? ?? false,
        oneTimeToken: json['oneTimeToken'] as String? ?? '',
        directAddresses: (json['directAddresses'] as List? ?? const [])
            .whereType<Map>()
            .map((m) => DeviceAddress.fromJson(
                Map<String, dynamic>.from(m as Map<dynamic, dynamic>)))
            .toList(),
        relayUrl: json['relayUrl'] as String? ?? '',
      );
}

/// Relay → 双方：配对结果（协议 §4.3），含对方 deviceId。
class PairResult {
  final bool ok;
  final String pairedDeviceId;

  const PairResult({required this.ok, this.pairedDeviceId = ''});

  factory PairResult.fromJson(Map<String, dynamic> json) => PairResult(
        ok: json['ok'] as bool? ?? false,
        pairedDeviceId: json['pairedDeviceId'] as String? ?? '',
      );
}

/// Relay → 发起方：配对码（协议 §4.3），本机展示，对方输入确认。
class PairCode {
  final String code;
  final String toDeviceId;
  final String toDeviceName;
  final int expiresMs;

  const PairCode({
    required this.code,
    this.toDeviceId = '',
    this.toDeviceName = '',
    this.expiresMs = 600000,
  });

  factory PairCode.fromJson(Map<String, dynamic> json) => PairCode(
        code: json['code'] as String? ?? '',
        toDeviceId: json['toDeviceId'] as String? ?? '',
        toDeviceName: json['toDeviceName'] as String? ?? '',
        expiresMs: (json['expiresMs'] as num?)?.toInt() ?? 600000,
      );
}

/// Relay → 接收方：一次性 Token（协议 §4.4），凭它拉取中转流。
/// relayUrl 已含 /relay/<transferId>，流地址 = relayUrl + '/stream?token=…'。
class TransferToken {
  final String transferId;
  final String token;
  final String relayUrl;
  final int tokenExpiresMs;

  const TransferToken({
    required this.transferId,
    required this.token,
    this.relayUrl = '',
    this.tokenExpiresMs = 0,
  });

  factory TransferToken.fromJson(Map<String, dynamic> json) => TransferToken(
        transferId: json['transferId'] as String? ?? '',
        token: json['oneTimeToken'] as String? ?? '',
        relayUrl: json['relayUrl'] as String? ?? '',
        tokenExpiresMs:
            (json['tokenExpiresMs'] as num?)?.toInt() ?? 0,
      );
}

/// Relay → 接收方：配对邀请（协议 §4.3），6 位码 10 分钟有效。
class PairOffer {
  final String fromDeviceId;
  final String fromDeviceName;
  final String code;
  final int expiresMs;

  const PairOffer({
    required this.fromDeviceId,
    required this.fromDeviceName,
    required this.code,
    this.expiresMs = 600000,
  });

  factory PairOffer.fromJson(Map<String, dynamic> json) => PairOffer(
        fromDeviceId: json['fromDeviceId'] as String? ?? '',
        fromDeviceName: json['fromDeviceName'] as String? ?? '未知设备',
        code: json['code'] as String? ?? '',
        expiresMs: (json['expiresMs'] as num?)?.toInt() ?? 600000,
      );
}
