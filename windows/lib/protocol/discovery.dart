import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/device.dart';
import '../services/settings_service.dart';

/// 发现服务：三路并行，合并去重后输出一个设备列表（协议 §2.1）。
///
/// A. 局域网组播：向 224.0.0.167:53317（UDP）发 JSON 公告，TTL=1；
///    同时监听该组播组，收到公告即把对方记为在线（来源：局域网）。
/// B. Tailscale：组播不走 WireGuard，不依赖组播自动发现。
///    保底是手动添加（设置里填对方 Tailscale IP + 端口 53317）；
///    若 Tailscale 把四台设备划到同一 /24（见协议 §4.5），再做子网单播探测。
/// C. Relay 注册：见 relay_client.dart，Relay 推在线列表。
///
/// 本文件负责 A + B，C 由 RelayClient 提供，三路在 DiscoveryService
/// 里按 deviceId 合并去重，来源优先级：局域网 > Tailscale > 中转。
class DiscoveryService {
  static const multicastAddress = '224.0.0.167';
  static const multicastPort = 53317;
  static const announceInterval = Duration(seconds: 5);
  static const deviceTimeout = Duration(seconds: 30);

  final SettingsService settings;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _sweepTimer;

  final Map<String, Device> _lanDevices = {};
  final Map<String, Device> _relayDevices = {};
  List<Device> _manualDevices = [];

  final _devicesController = StreamController<List<Device>>.broadcast();
  Stream<List<Device>> get devicesStream => _devicesController.stream;

  /// 本机局域网地址（供 Relay 注册与直连使用）。
  final _localAddressesController =
      StreamController<List<DeviceAddress>>.broadcast();
  Stream<List<DeviceAddress>> get localAddressesStream =>
      _localAddressesController.stream;

  List<DeviceAddress> localAddresses = [];
  String? _embeddedTailscaleIp;

  bool get lanActive => _socket != null;
  String? get lanIp => localAddresses
      .where((a) => a.kind == AddressKind.lan)
      .map((a) => a.ip)
      .firstOrNull;

  DiscoveryService(this.settings);

  Future<void> start() async {
    _manualDevices = settings.manualDevices;
    await _detectLocalAddresses();
    await _startMulticast();
    _announceTimer =
        Timer.periodic(announceInterval, (_) => _announce());
    _sweepTimer = Timer.periodic(
        const Duration(seconds: 5), (_) => _sweepStale());
    _emit();
  }

  /// 内嵌 Tailscale 节点拿到 100.x IP 后注入，更新本机地址并触发 Relay 重新注册。
  Future<void> setEmbeddedTailscaleIp(String? ip) async {
    final next = (ip != null && ip.startsWith('100.')) ? ip : null;
    if (next == _embeddedTailscaleIp) return;
    _embeddedTailscaleIp = next;
    await _detectLocalAddresses();
  }

  /// 枚举本机网卡地址：非回环 IPv4。
  /// 100.x 段识别为 Tailscale 地址，其余私网段识别为局域网地址。
  Future<void> _detectLocalAddresses() async {
    final addrs = <DeviceAddress>[];
    final seenIps = <String>{};
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('100.')) {
            if (seenIps.add(ip)) {
              addrs.add(DeviceAddress(kind: AddressKind.tailscale, ip: ip));
            }
          } else if (_isPrivateLan(ip)) {
            if (seenIps.add(ip)) {
              addrs.add(DeviceAddress(kind: AddressKind.lan, ip: ip));
            }
          }
        }
      }
    } catch (_) {
      // 网卡枚举失败不致命：组播与 Relay 仍可工作，只是直连地址缺失。
    }
    if (_embeddedTailscaleIp != null && seenIps.add(_embeddedTailscaleIp!)) {
      addrs.add(DeviceAddress(
          kind: AddressKind.tailscale, ip: _embeddedTailscaleIp!));
    }
    localAddresses = addrs;
    _localAddressesController.add(List.unmodifiable(addrs));
  }

  bool _isPrivateLan(String ip) {
    return ip.startsWith('192.168.') ||
        ip.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2[0-9]|3[01])\.').hasMatch(ip);
  }

  Future<void> _startMulticast() async {
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        multicastPort,
        reuseAddress: true,
        reusePort: true,
      );
      _socket!.joinMulticast(InternetAddress(multicastAddress));
      _socket!.readEventsEnabled = true;
      _socket!.listen((event) {
        if (event == RawSocketEvent.read) {
          final datagram = _socket!.receive();
          if (datagram != null) _onDatagram(datagram.data);
        }
      });
      _announce();
    } catch (_) {
      // 组播被防火墙 / AP 隔离挡住时静默降级：B、C 两路继续工作。
      _socket = null;
    }
  }

  void _announce() {
    final socket = _socket;
    if (socket == null) return;
    final payload = jsonEncode({
      'type': 'announce',
      'device': {
        'deviceId': settings.deviceId,
        'deviceName': settings.deviceName,
        'platform': 'windows',
        'model': 'Windows PC',
        'osVersion': 'Windows 11',
        'appVersion': '1.0.0',
        'addresses': localAddresses.map((a) => a.toJson()).toList(),
      },
      'timestampMs': DateTime.now().millisecondsSinceEpoch,
    });
    try {
      socket.send(
        utf8.encode(payload),
        InternetAddress(multicastAddress),
        multicastPort,
      );
    } catch (_) {
      // 发送失败忽略，下一个周期重试。
    }
  }

  void _onDatagram(List<int> data) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (msg['type'] != 'announce') return;
    final deviceJson = msg['device'];
    if (deviceJson is! Map) return;
    final device = Device.fromJson(
      Map<String, dynamic>.from(deviceJson as Map<dynamic, dynamic>),
      source: DeviceSource.lan,
    );
    if (device.deviceId.isEmpty || device.deviceId == settings.deviceId) {
      return; // 忽略自己与无效公告。
    }
    _lanDevices[device.deviceId] =
        device.copyWith(lastSeen: DateTime.now());
    _emit();
  }

  /// Relay 推来的在线列表（来源：中转）。
  void updateRelayDevices(List<Device> devices) {
    _relayDevices
      ..clear()
      ..addEntries(devices.map((d) => MapEntry(d.deviceId, d)));
    _emit();
  }

  /// 手动添加的 Tailscale 设备有变时调用（设置页保存后）。
  void refreshManualDevices() {
    _manualDevices = settings.manualDevices;
    _emit();
  }

  void _sweepStale() {
    final now = DateTime.now();
    var changed = false;
    for (final id in _lanDevices.keys.toList()) {
      if (now.difference(_lanDevices[id]!.lastSeen) > deviceTimeout) {
        _lanDevices.remove(id);
        changed = true;
      }
    }
    if (changed) _emit();
  }

  /// 三路合并去重：同一 deviceId 只留一条，来源优先级
  /// 局域网 > Tailscale/手动 > 中转；地址取并集。
  void _emit() {
    final merged = <String, Device>{};

    void merge(Device d) {
      final existing = merged[d.deviceId];
      if (existing == null) {
        merged[d.deviceId] = d;
        return;
      }
      final addresses = <String, DeviceAddress>{};
      for (final a in [...existing.addresses, ...d.addresses]) {
        addresses['${a.kind.name}:${a.ip}:${a.port}'] = a;
      }
      final betterSource =
          _sourceRank(d.source) < _sourceRank(existing.source)
              ? d.source
              : existing.source;
      merged[d.deviceId] = existing.copyWith(
        addresses: addresses.values.toList(),
        source: betterSource,
        lastSeen: d.lastSeen.isAfter(existing.lastSeen)
            ? d.lastSeen
            : existing.lastSeen,
        paired: existing.paired || d.paired,
      );
    }

    for (final d in _relayDevices.values) {
      merge(d);
    }
    for (final d in _manualDevices) {
      merge(d.copyWith(source: DeviceSource.manual));
    }
    for (final d in _lanDevices.values) {
      merge(d);
    }

    final list = merged.values.toList()
      ..sort((a, b) {
        // 在线优先，其次按最近出现时间。
        if (a.online != b.online) return a.online ? -1 : 1;
        return b.lastSeen.compareTo(a.lastSeen);
      });
    _devicesController.add(list);
  }

  int _sourceRank(DeviceSource s) {
    switch (s) {
      case DeviceSource.lan:
        return 0;
      case DeviceSource.tailscale:
      case DeviceSource.manual:
        return 1;
      case DeviceSource.relay:
        return 2;
    }
  }

  Future<void> dispose() async {
    _announceTimer?.cancel();
    _sweepTimer?.cancel();
    _socket?.close();
    await _devicesController.close();
    await _localAddressesController.close();
  }
}
