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
  Timer? _tsProbeTimer;
  Timer? _addrRefreshTimer;
  DateTime _lastReplyAnnounce = DateTime.fromMillisecondsSinceEpoch(0);

  final Map<String, Device> _lanDevices = {};
  final Map<String, Device> _tailscaleDevices = {};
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
  int? _tsnetProxyPort;

  bool get lanActive => _socket != null;
  String? get lanIp => localAddresses
      .where((a) => a.kind == AddressKind.lan)
      .map((a) => a.ip)
      .firstOrNull;

  bool _probing = false;

  DiscoveryService(this.settings);

  Future<void> start() async {
    _manualDevices = settings.manualDevices;
    await _detectLocalAddresses();
    await _startMulticast();
    _announceTimer =
        Timer.periodic(const Duration(seconds: 8), (_) => _announce());
    _sweepTimer = Timer.periodic(
        const Duration(seconds: 10), (_) => _sweepStale());
    _tsProbeTimer = Timer.periodic(
        const Duration(seconds: 15), (_) => unawaited(_probeTailscalePeers()));
    _addrRefreshTimer = Timer.periodic(
        const Duration(seconds: 30), (_) => unawaited(_detectLocalAddresses()));
    _emit();
  }

  /// 内嵌 Tailscale 节点拿到 100.x IP 和本地代理端口后注入：
  /// 更新本机地址触发 Relay 重注册，并立刻探测同 tailnet 下的 CenShare 设备。
  Future<void> setEmbeddedTailscale(String? ip, int? proxyPort) async {
    final nextIp = (ip != null && isTailscaleIp(ip)) ? ip : null;
    final changed = nextIp != _embeddedTailscaleIp;
    _embeddedTailscaleIp = nextIp;
    _tsnetProxyPort = proxyPort;
    if (changed) {
      await _detectLocalAddresses();
    }
    if (proxyPort != null && proxyPort > 0) {
      unawaited(_probeTailscalePeers());
    } else if (_tailscaleDevices.isNotEmpty) {
      _tailscaleDevices.clear();
      _emit();
    }
  }

  bool _isVirtualAdapter(String name) {
    final lower = name.toLowerCase();
    return lower.contains('vethernet') ||
        lower.contains('wsl') ||
        lower.contains('hyper-v') ||
        lower.contains('docker') ||
        lower.contains('vmware') ||
        lower.contains('virtualbox') ||
        lower.contains('vbox') ||
        lower.contains('tailscale') ||
        lower.contains('zerotier') ||
        lower.contains('loopback') ||
        lower.contains('clash') ||
        lower.contains('wintun') ||
        lower.contains('utun');
  }

  /// 枚举本机网卡地址：物理 Wi-Fi/以太网优先，虚拟网卡（WSL/Hyper-V/Docker）降权后置；
  /// 100.64.0.0/10 识别为 Tailscale 地址。
  Future<void> _detectLocalAddresses() async {
    final physicalLan = <DeviceAddress>[];
    final virtualLan = <DeviceAddress>[];
    final tsAddrs = <DeviceAddress>[];
    final seenIps = <String>{};
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        final isVirtual = _isVirtualAdapter(iface.name);
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (isTailscaleIp(ip)) {
            if (seenIps.add(ip)) {
              tsAddrs.add(DeviceAddress(kind: AddressKind.tailscale, ip: ip));
            }
          } else if (_isPrivateLan(ip)) {
            if (seenIps.add(ip)) {
              final da = DeviceAddress(kind: AddressKind.lan, ip: ip);
              if (isVirtual) {
                virtualLan.add(da);
              } else {
                physicalLan.add(da);
              }
            }
          }
        }
      }
    } catch (_) {
      // 网卡枚举失败不致命
    }
    if (_embeddedTailscaleIp != null && seenIps.add(_embeddedTailscaleIp!)) {
      tsAddrs.insert(0, DeviceAddress(
          kind: AddressKind.tailscale, ip: _embeddedTailscaleIp!));
    }
    final addrs = <DeviceAddress>[...physicalLan, ...virtualLan, ...tsAddrs];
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
      // Windows Winsock 不支持 SO_REUSEPORT，传 reusePort: true 会直接抛 SocketException！
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        multicastPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
      _socket!.multicastHops = 1;
      _socket!.multicastLoopback = false;
      final group = InternetAddress(multicastAddress);
      var joinedAny = false;
      try {
        final interfaces = await NetworkInterface.list(
          includeLoopback: false,
          type: InternetAddressType.IPv4,
        );
        for (final iface in interfaces) {
          if (_isVirtualAdapter(iface.name)) continue;
          if (iface.addresses.any((a) => _isPrivateLan(a.address))) {
            try {
              _socket!.joinMulticast(group, iface);
              joinedAny = true;
            } catch (_) {}
          }
        }
      } catch (_) {}
      if (!joinedAny) {
        _socket!.joinMulticast(group);
      }
      _socket!.readEventsEnabled = true;
      _socket!.listen((event) {
        if (event == RawSocketEvent.read) {
          while (true) {
            final datagram = _socket?.receive();
            if (datagram == null) break;
            _onDatagram(datagram.data);
          }
        }
      });
      _announce();
    } catch (e) {
      // 组播被防火墙 / AP 隔离挡住时降级，记录日志便于排查
      stdout.writeln('[CenShare] multicast bind failed: $e');
      _socket?.close();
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
    final rawDevice = msg['device'];
    final Map<String, dynamic> deviceMap;
    if (rawDevice is Map) {
      deviceMap = Map<String, dynamic>.from(rawDevice);
    } else if (msg['deviceId'] is String) {
      deviceMap = msg;
    } else {
      return;
    }
    final device = Device.fromJson(
      deviceMap,
      source: DeviceSource.lan,
    );
    if (device.deviceId.isEmpty || device.deviceId == settings.deviceId) {
      return; // 忽略自己与无效公告。
    }
    _lanDevices[device.deviceId] =
        device.copyWith(lastSeen: DateTime.now());
    _emit();
    // 限频回发一次公告（3 秒内至多一次），让刚上线的局域网设备秒级发现本机。
    final now = DateTime.now();
    if (now.difference(_lastReplyAnnounce) >= const Duration(seconds: 3)) {
      _lastReplyAnnounce = now;
      _announce();
    }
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
    for (final id in _tailscaleDevices.keys.toList()) {
      if (now.difference(_tailscaleDevices[id]!.lastSeen) > deviceTimeout) {
        _tailscaleDevices.remove(id);
        changed = true;
      }
    }
    if (changed) _emit();
  }

  Future<void> _probeTailscalePeers() async {
    if (_probing) return;
    final port = _tsnetProxyPort;
    if (port == null || port <= 0) return;
    _probing = true;

    final directClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2);
    final proxyClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2)
      ..findProxy = (_) => 'PROXY 127.0.0.1:$port';
    try {
      final req = await directClient
          .getUrl(Uri.parse('http://127.0.0.1:$port/peers'))
          .timeout(const Duration(seconds: 2));
      final resp = await req.close().timeout(const Duration(seconds: 2));
      if (resp.statusCode != 200) return;
      final body = await resp.transform(utf8.decoder).join();
      final json = jsonDecode(body) as Map<String, dynamic>;
      final peers = (json['peers'] as List? ?? const []).whereType<Map>();

      var changed = false;
      await Future.wait(peers.map((p) async {
        final ip = p['ip'] as String? ?? '';
        if (ip.isEmpty || ip == _embeddedTailscaleIp) return;
        try {
          final idReq = await proxyClient
              .getUrl(Uri.parse('http://$ip:53317/identify'))
              .timeout(const Duration(seconds: 2));
          final idResp =
              await idReq.close().timeout(const Duration(seconds: 2));
          if (idResp.statusCode != 200) return;
          final idBody = await idResp.transform(utf8.decoder).join();
          final info = jsonDecode(idBody) as Map<String, dynamic>;
          final deviceId = info['deviceId'] as String? ?? '';
          if (deviceId.isEmpty || deviceId == settings.deviceId) return;
          final d = Device(
            deviceId: deviceId,
            deviceName: info['deviceName'] as String? ?? ip,
            platform: info['platform'] as String? ?? '',
            model: info['model'] as String? ?? '',
            addresses: [
              DeviceAddress(kind: AddressKind.tailscale, ip: ip),
            ],
            online: true,
            lastSeen: DateTime.now(),
            source: DeviceSource.tailscale,
          );
          _tailscaleDevices[deviceId] = d;
          changed = true;
        } catch (_) {
          // Peer might not be running CenShare; ignore.
        }
      }));
      if (changed) _emit();
    } catch (_) {
    } finally {
      _probing = false;
      directClient.close(force: true);
      proxyClient.close(force: true);
    }
  }

  /// 配对状态变化（配对成功 / 取消配对 / 收到对方取消配对）后立即刷新列表。
  void refreshPairing() {
    _emit();
  }

  /// 三路合并去重：同一 deviceId 只留一条，来源优先级
  /// 局域网 > Tailscale/手动 > 中转；地址取并集；更新更鲜活的名称/平台/在线状态。
  void _emit() {
    final merged = <String, Device>{};

    void merge(Device d) {
      final isPaired = settings.isTrusted(d.deviceId);
      final existing = merged[d.deviceId];
      if (existing == null) {
        merged[d.deviceId] = d.copyWith(paired: isPaired);
        return;
      }
      final addresses = <String, DeviceAddress>{};
      for (final a in [...d.addresses, ...existing.addresses]) {
        addresses['${a.kind.name}:${a.ip}:${a.port}'] = a;
      }
      final betterSource =
          _sourceRank(d.source) < _sourceRank(existing.source)
              ? d.source
              : existing.source;
      merged[d.deviceId] = existing.copyWith(
        deviceName: d.deviceName.isNotEmpty && d.deviceName != '未知设备'
            ? d.deviceName
            : existing.deviceName,
        platform: d.platform.isNotEmpty ? d.platform : existing.platform,
        model: d.model.isNotEmpty ? d.model : existing.model,
        online: existing.online || d.online,
        addresses: addresses.values.toList(),
        source: betterSource,
        lastSeen: d.lastSeen.isAfter(existing.lastSeen)
            ? d.lastSeen
            : existing.lastSeen,
        paired: isPaired,
      );
    }

    for (final d in _relayDevices.values) {
      merge(d);
    }
    for (final d in _manualDevices) {
      merge(d.copyWith(source: DeviceSource.manual));
    }
    for (final d in _tailscaleDevices.values) {
      merge(d);
    }
    for (final d in _lanDevices.values) {
      merge(d);
    }

    final list = merged.values.toList()
      ..sort((a, b) {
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
    _tsProbeTimer?.cancel();
    _addrRefreshTimer?.cancel();
    _socket?.close();
    await _devicesController.close();
    await _localAddressesController.close();
  }
}
