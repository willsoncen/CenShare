import 'dart:math';

import 'package:crypto/crypto.dart';

/// 判断是否为 Tailscale CGNAT 网段 100.64.0.0/10（排除公网 100.x）。
bool isTailscaleIp(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return false;
  final a = int.tryParse(parts[0]);
  final b = int.tryParse(parts[1]);
  return a == 100 && b != null && b >= 64 && b <= 127;
}

/// 传输层级：必须按此顺序尝试，任何一步成功即停，不跳级。
/// 见 ../protocol/PROTOCOL.md §5 与 ../DESIGN.md §3.0
enum TransferTier {
  /// 第 1 层：局域网直连
  lan,
  /// 第 2 层：Tailscale 直连（100.x）
  tailscale,
  /// 第 3 层：a1-01 中转（兜底）
  relay,
}

extension TransferTierLabel on TransferTier {
  String get label {
    switch (this) {
      case TransferTier.lan:
        return '局域网';
      case TransferTier.tailscale:
        return 'Tailscale';
      case TransferTier.relay:
        return '中转';
    }
  }

  String get inProgressLabel {
    switch (this) {
      case TransferTier.lan:
        return '局域网直连中';
      case TransferTier.tailscale:
        return 'Tailscale 直连中';
      case TransferTier.relay:
        return '经中转传输中';
    }
  }
}

/// 设备地址（局域网 / Tailscale / 公网）
enum AddressKind { lan, tailscale, public }

AddressKind addressKindFromString(String s) {
  switch (s) {
    case 'lan':
      return AddressKind.lan;
    case 'tailscale':
      return AddressKind.tailscale;
    default:
      return AddressKind.public;
  }
}

class DeviceAddress {
  final AddressKind kind;
  final String ip;
  final int port;

  const DeviceAddress({required this.kind, required this.ip, this.port = 53317});

  factory DeviceAddress.fromJson(Map<String, dynamic> json) => DeviceAddress(
        kind: addressKindFromString(json['kind'] as String? ?? 'lan'),
        ip: json['ip'] as String? ?? '',
        port: (json['port'] as num?)?.toInt() ?? 53317,
      );

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'ip': ip,
        'port': port,
      };

  @override
  String toString() => '$ip:$port';
}

/// 传输层级推断：按地址种类决定当前可达的最高层级。
TransferTier tierForAddress(DeviceAddress address) {
  switch (address.kind) {
    case AddressKind.lan:
      return TransferTier.lan;
    case AddressKind.tailscale:
      return TransferTier.tailscale;
    case AddressKind.public:
      return TransferTier.relay;
  }
}

/// 设备（协议 §3）。来源决定列表里显示的层级标识。
enum DeviceSource {
  /// 局域网组播发现（A）
  lan,

  /// Tailscale 手动添加或 IP 池单播发现（B）
  tailscale,

  /// Relay 注册发现（C）
  relay,

  /// 用户手动添加（填 Tailscale IP）
  manual,
}

class Device {
  final String deviceId;
  final String deviceName;
  final String platform; // harmonyos | android | windows
  final String model;
  final List<DeviceAddress> addresses;
  final bool online;
  final DateTime lastSeen;
  final DeviceSource source;
  final bool paired;

  const Device({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.model,
    required this.addresses,
    this.online = true,
    required this.lastSeen,
    required this.source,
    this.paired = false,
  });

  /// 本机直连时应优先用的地址：lan → tailscale 顺序。
  DeviceAddress? get lanAddress => _firstWhereOrNull(
      addresses, (a) => a.kind == AddressKind.lan);

  DeviceAddress? get tailscaleAddress => _firstWhereOrNull(
      addresses, (a) => a.kind == AddressKind.tailscale);

  /// 该设备当前可达的最高传输层级（用于列表标识）。
  TransferTier get bestTier {
    if (lanAddress != null) return TransferTier.lan;
    if (tailscaleAddress != null) return TransferTier.tailscale;
    return TransferTier.relay;
  }

  /// 所有当前可用的传输通道（严格按优先级顺序：局域网 > Tailscale > 中转）。
  List<String> availablePaths({bool relayConnected = false}) {
    final paths = <String>[];
    if (lanAddress != null) paths.add('局域网');
    if (tailscaleAddress != null) paths.add('Tailscale');
    if (source == DeviceSource.relay || relayConnected) paths.add('中转');
    if (paths.isEmpty) paths.add(bestTier.label);
    return paths;
  }

  String get sourceLabel {
    switch (source) {
      case DeviceSource.lan:
        return '局域网';
      case DeviceSource.tailscale:
        return 'Tailscale';
      case DeviceSource.relay:
        return '中转';
      case DeviceSource.manual:
        return '手动添加';
    }
  }

  factory Device.fromJson(Map<String, dynamic> json,
      {DeviceSource source = DeviceSource.relay}) {
    final addrs = (json['addresses'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => DeviceAddress.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    return Device(
      deviceId: json['deviceId'] as String? ?? '',
      deviceName: json['deviceName'] as String? ?? '未知设备',
      platform: json['platform'] as String? ?? '',
      model: json['model'] as String? ?? '',
      addresses: addrs,
      online: json['online'] as bool? ?? true,
      lastSeen: json['lastSeenMs'] != null
          ? DateTime.fromMillisecondsSinceEpoch(
              (json['lastSeenMs'] as num).toInt())
          : DateTime.now(),
      source: source,
      paired: json['paired'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
        'model': model,
        'addresses': addresses.map((a) => a.toJson()).toList(),
        'online': online,
        'lastSeenMs': lastSeen.millisecondsSinceEpoch,
        'paired': paired,
      };

  Device copyWith({
    String? deviceName,
    String? platform,
    String? model,
    bool? online,
    DateTime? lastSeen,
    DeviceSource? source,
    List<DeviceAddress>? addresses,
    bool? paired,
  }) =>
      Device(
        deviceId: deviceId,
        deviceName: deviceName ?? this.deviceName,
        platform: platform ?? this.platform,
        model: model ?? this.model,
        addresses: addresses ?? this.addresses,
        online: online ?? this.online,
        lastSeen: lastSeen ?? this.lastSeen,
        source: source ?? this.source,
        paired: paired ?? this.paired,
      );
}

/// 一次传输的文件元数据（协议 §4.4）
class TransferFileMeta {
  final String transferId;
  final String fileName;
  final int fileSize;
  final String mimeType;
  final String sha256;
  final int chunkSize;
  final int chunkCount;

  const TransferFileMeta({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.mimeType,
    required this.sha256,
    this.chunkSize = 1048576, // 1 MiB，协议 §2
    required this.chunkCount,
  });

  factory TransferFileMeta.fromJson(Map<String, dynamic> json) =>
      TransferFileMeta(
        transferId: json['transferId'] as String? ?? '',
        fileName: json['fileName'] as String? ?? '',
        fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
        mimeType: json['mimeType'] as String? ?? 'application/octet-stream',
        sha256: json['sha256'] as String? ?? '',
        chunkSize: (json['chunkSize'] as num?)?.toInt() ?? 1048576,
        chunkCount: (json['chunkCount'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': fileSize,
        'mimeType': mimeType,
        'sha256': sha256,
        'chunkSize': chunkSize,
        'chunkCount': chunkCount,
      };
}

/// 生成 UUID v4（不引入 uuid 包，避免多一个依赖）。
String newUuidV4() {
  final rnd = Random.secure();
  final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
  bytes[6] = (bytes[6] & 0x0F) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3F) | 0x80; // variant
  String hex(int i) => bytes[i].toRadixString(16).padLeft(2, '0');
  return '${hex(0)}${hex(1)}${hex(2)}${hex(3)}-'
      '${hex(4)}${hex(5)}-${hex(6)}${hex(7)}-'
      '${hex(8)}${hex(9)}-${hex(10)}${hex(11)}${hex(12)}${hex(13)}${hex(14)}${hex(15)}';
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// 首个匹配元素，无匹配返回 null（避免依赖 package:collection）。
T? _firstWhereOrNull<T>(Iterable<T> items, bool Function(T) test) {
  for (final item in items) {
    if (test(item)) return item;
  }
  return null;
}
