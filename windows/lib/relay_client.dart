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
  /// 之前只传 bool，丢了 pairedDeviceId：对方发起配对成功后，
  /// 本机收到结果却不知道是谁，也就没法记信任、没法提示成功，
  /// 造成“手机显示配对成功，电脑没反应”。
  final _pairResultController = StreamController<PairResult>.broadcast();
  Stream<PairResult> get pairResultStream => _pairResultController.stream;

  /// 本机发起配对后 Relay 回的 6 位码（pair_code），本机展示给对方输入。
  /// 之前漏了这个处理：pair_code 被当成未知信令忽略，发起方永远看不到码，
  /// 对方也就没法确认，配对走不下去。
  final _pairCodeController = StreamController<PairCode>.broadcast();
  Stream<PairCode> get pairCodeStream => _pairCodeController.stream;

  /// 接收方接受传输后 Relay 发来的一次性 Token（transfer_token），
  /// 接收方凭它打开 GET /relay/:id/stream 拉块。
  /// 之前没处理：接收方永远拿不到 Token，中转块只能在内存里排 4 块，
  /// 之后发送方收到 503，跨网传输卡死，文件也永远到不了接收方。
  final _transferTokenController =
      StreamController<TransferToken>.broadcast();
  Stream<TransferToken> get transferTokenStream =>
      _transferTokenController.stream;

  /// 连接状态变化（UI 显示“中转：已连接 / 未连接”）。
  final _connectionController = StreamController<bool>.broadcast();
  Stream<bool> get connectionStream => _connectionController.stream;

  RelayClient(this.settings);

  /// 建立连接并注册本机。失败时自动退避重连。
  /// 中转地址为空（用户还没填）时不连接、不崩溃，只置为离线并按
  /// 退避重连——用户在设置里填好地址后，重连会读到新地址自动连上
  ///（设置页保存时也会主动调 connect() 立即重连）。
  Future<void> connect() async {
    if (_closed) return;
    final url = _relayWsUrl(settings.relayUrl);
    if (url == null) {
      // 未配置中转地址：不连接，不崩溃。
      _scheduleReconnect();
      return;
    }
    try {
      _channel = WebSocketChannel.connect(url);
      _subscription = _channel!.stream.listen(
        _onMessage,
        onError: (_) => _scheduleReconnect(),
        onDone: () => _scheduleReconnect(),
        cancelOnError: true,
      );
      connected = true;
      _connectionController.add(true);
      _reconnectDelaySeconds = 5;
      _sendRegister();
      _startHeartbeat();
    } catch (_) {
      _scheduleReconnect();
    }
  }

  /// 把设置里的中转地址转成 WSS 信令地址：
  /// - 设置里填的 https://host 根地址 → wss://host/ws；
  /// - 已是 ws(s) 地址（用户在设置里填的 wss://host/ws）则原样用；
  /// - 地址为空或非法时返回 null，调用方不连接、不崩溃。
  /// 口令从本地设置读（settings.relayToken），非空时追加
  /// ?token=<口令>（Uri 负责 URL 编码）；为空时不带。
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
      'addresses': _localAddresses(),
    };
    _send({
      'type': 'register',
      'device': device,
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 本机地址：局域网 IP（由发现服务注入）+ Tailscale IP（设置里填或自动探测）。
  /// RelayClient 自身不做网卡枚举，地址由 DiscoveryService 在连接后补发
  /// register 更新；这里先发空地址列表占位，避免注册帧缺少字段。
  List<Map<String, dynamic>> _localAddresses() => [];

  /// 发现服务拿到本机地址后调用：重发一次带地址的注册。
  void updateAddresses(List<DeviceAddress> addresses) {
    if (!connected) return;
    _send({
      'type': 'register',
      'device': {
        'deviceId': settings.deviceId,
        'deviceName': settings.deviceName,
        'platform': 'windows',
        'model': 'Windows PC',
        'osVersion': 'Windows 11',
        'appVersion': '1.0.0',
        'addresses': addresses.map((a) => a.toJson()).toList(),
      },
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    // 协议 §4.2：每 15 秒 ping。
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      _send({
        'type': 'ping',
        'timestampMs': DateTime.now().millisecondsSinceEpoch,
      });
    });
  }

  void _scheduleReconnect() {
    if (_closed) return;
    connected = false;
    _connectionController.add(false);
    _heartbeatTimer?.cancel();
    _reconnectTimer?.cancel();
    final delay = Duration(seconds: _reconnectDelaySeconds);
    _reconnectTimer = Timer(delay, connect);
    // 退避：5s → 10s → 20s → 30s 上限。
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
                  Map<String, dynamic>.from(m as Map<dynamic, dynamic>),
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
        break; // 心跳回包，无需处理。
      case 'registered':
        break;
    }
  }

  /// 请求发送文件（协议 §4.4）。接收方接受后，transfer_accept 经
  /// acceptStream 回来，TransferManager 再按三层顺序传。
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

  /// 回复对方的传输邀请。
  void replyTransfer({required String transferId, required bool accepted}) {
    _send({
      'type': 'transfer_accept',
      'transferId': transferId,
      'accepted': accepted,
    });
  }

  /// 传输完成 / 取消通知（协议 §4.6）。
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

  /// 发起配对：发送方出码请求（协议 §4.3）。
  void pairRequest({required String toDeviceName}) {
    _send({
      'type': 'pair_request',
      'fromDeviceId': settings.deviceId,
      'toDeviceName': toDeviceName,
    });
  }

  /// 接收方输入 6 位码确认配对。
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
