import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/device.dart';
import '../native/window_bridge.dart';

/// 本地设置：设备身份、Relay 地址、信任设备、手动添加的 Tailscale 设备。
/// 全部只存在本机，不上传（Relay 只收注册时必要的设备名与地址，见协议 §4.1）。
class SettingsService {
  static const _kDeviceId = 'device_id';
  static const _kDeviceName = 'device_name';
  static const _kRelayUrl = 'relay_url';
  static const _kRelayToken = 'relay_token';
  static const _kAutoAcceptTrusted = 'auto_accept_trusted';
  static const _kTrustedDeviceIds = 'trusted_device_ids';
  static const _kManualDevices = 'manual_devices_json';
  static const _kReceiveDir = 'receive_dir';
  static const _kIslandPosition = 'island_position';
  static const _kIslandEnabled = 'island_enabled';
  static const _kTailscaleEnabled = 'tailscale_enabled';
  static const _kTailscaleAuthKey = 'tailscale_auth_key';
  static const _kTailscaleControlUrl = 'tailscale_control_url';

  /// 默认 Relay 地址：空串。服务器信息缺省就是空白，用户在设置里
  /// 自己填中转根地址（形如 https://host），存在本地设置里。
  /// 不再用编译时注入，也不用任何占位地址当缺省。
  /// 地址为空时 RelayClient 不连接、不崩溃，直连仍可正常工作。
  static const defaultRelayUrl = '';

  /// 默认中转口令：空串。用户在设置里自己填，存在本地设置里。

  final SharedPreferences _prefs;

  SettingsService(this._prefs);

  static Future<SettingsService> load() async =>
      SettingsService(await SharedPreferences.getInstance());

  /// 设备 ID：UUID v4，首次生成后本地保存，永不改变（协议 §2）。
  String get deviceId {
    var id = _prefs.getString(_kDeviceId);
    if (id == null || id.isEmpty) {
      id = newUuidV4();
      _prefs.setString(_kDeviceId, id);
    }
    return id;
  }

  String get deviceName => _prefs.getString(_kDeviceName) ?? 'Windows';

  Future<void> setDeviceName(String name) =>
      _prefs.setString(_kDeviceName, name.trim().isEmpty ? 'Windows' : name.trim());

  String get relayUrl => _prefs.getString(_kRelayUrl) ?? defaultRelayUrl;

  Future<void> setRelayUrl(String url) =>
      _prefs.setString(_kRelayUrl, url.trim());

  /// 中转口令：缺省为空串；非空时连接中转才带 ?token=。
  String get relayToken => _prefs.getString(_kRelayToken) ?? '';

  Future<void> setRelayToken(String token) =>
      _prefs.setString(_kRelayToken, token.trim());

  /// 是否信任已配对设备后自动接收（默认开，配对后直发免确认）。
  bool get autoAcceptTrusted =>
      _prefs.getBool(_kAutoAcceptTrusted) ?? true;

  Future<void> setAutoAcceptTrusted(bool value) =>
      _prefs.setBool(_kAutoAcceptTrusted, value);

  Set<String> get trustedDeviceIds =>
      _prefs.getStringList(_kTrustedDeviceIds)?.toSet() ?? {};

  Future<void> addTrustedDevice(String deviceId) async {
    final ids = trustedDeviceIds..add(deviceId);
    await _prefs.setStringList(_kTrustedDeviceIds, ids.toList());
  }

  Future<void> removeTrustedDevice(String deviceId) async {
    final ids = trustedDeviceIds..remove(deviceId);
    await _prefs.setStringList(_kTrustedDeviceIds, ids.toList());
  }

  bool isTrusted(String deviceId) => trustedDeviceIds.contains(deviceId);

  /// 手动添加的设备（填对方 Tailscale IP + 端口 53317，跨网保底，协议 §2.1 B）。
  List<Device> get manualDevices {
    final raw = _prefs.getString(_kManualDevices);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list
          .whereType<Map>()
          .map((m) => Device.fromJson(
                Map<String, dynamic>.from(m as Map<dynamic, dynamic>),
                source: DeviceSource.manual,
              ))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveManualDevices(List<Device> devices) => _prefs.setString(
        _kManualDevices,
        jsonEncode(devices.map((d) => d.toJson()).toList()),
      );

  Future<void> addManualDevice(Device device) async {
    final list = manualDevices
      ..removeWhere((d) => d.deviceId == device.deviceId);
    list.add(device);
    await saveManualDevices(list);
  }

  Future<void> removeManualDevice(String deviceId) async {
    final list = manualDevices
      ..removeWhere((d) => d.deviceId == deviceId);
    await saveManualDevices(list);
  }

  /// 接收目录：默认 %USERPROFILE%\Downloads（下载根目录，协议 §5.3）。
  /// 2026-12-03 改：之前默认是 Downloads\CenShare 子目录，用户要文件
  /// 直接进系统“下载”根目录，不用再一层层找。
  String get receiveDir {
    final saved = _prefs.getString(_kReceiveDir);
    if (saved != null && saved.isNotEmpty) {
      // 迁移：已装版本存的是旧默认 Downloads\CenShare，替换成新默认并保存；
      // 用户自己改过的自定义目录不动。
      if (saved == _legacyDefaultReceiveDir) {
        final dir = defaultReceiveDir;
        unawaited(_prefs.setString(_kReceiveDir, dir));
        return dir;
      }
      return saved;
    }
    return defaultReceiveDir;
  }

  /// 默认接收目录：%USERPROFILE%\Downloads，取不到 USERPROFILE 时回退
  /// 到 C:\Users\Public\Downloads。
  static String get defaultReceiveDir {
    final home = Platform.environment['USERPROFILE'] ?? '';
    return home.isEmpty
        ? r'C:\Users\Public\Downloads'
        : '$home\\Downloads';
  }

  /// 旧默认接收目录（2026-12-03 之前）：Downloads\CenShare，仅用于迁移判断。
  static String get _legacyDefaultReceiveDir {
    final home = Platform.environment['USERPROFILE'] ?? '';
    return home.isEmpty
        ? r'C:\Users\Public\Downloads\CenShare'
        : '$home\\Downloads\\CenShare';
  }

  Future<void> setReceiveDir(String dir) =>
      _prefs.setString(_kReceiveDir, dir);

  /// 浮岛位置：默认上边中间（设置里可调四档：上/下/左/右中）。
  IslandPosition get islandPosition {
    final raw = _prefs.getString(_kIslandPosition);
    return IslandPosition.values.firstWhere(
      (e) => e.name == raw,
      orElse: () => IslandPosition.top,
    );
  }

  Future<void> setIslandPosition(IslandPosition position) =>
      _prefs.setString(_kIslandPosition, position.name);

  /// 是否启用浮岛（默认开）：关了就启动时直接进完整窗口。
  bool get islandEnabled => _prefs.getBool(_kIslandEnabled) ?? true;

  Future<void> setIslandEnabled(bool value) =>
      _prefs.setBool(_kIslandEnabled, value);

  /// 是否启用内嵌 Tailscale（userspace tsnet，默认开）。
  bool get tailscaleEnabled => _prefs.getBool(_kTailscaleEnabled) ?? true;

  Future<void> setTailscaleEnabled(bool value) =>
      _prefs.setBool(_kTailscaleEnabled, value);

  /// 可选：Tailscale 可复用 Auth Key（留空则走浏览器 URL 登录一次，state 持久化）。
  String get tailscaleAuthKey => _prefs.getString(_kTailscaleAuthKey) ?? '';

  Future<void> setTailscaleAuthKey(String key) =>
      _prefs.setString(_kTailscaleAuthKey, key.trim());

  /// 可选：Tailscale 控制服务器地址（Headscale）。留空走官方。
  String get tailscaleControlUrl =>
      _prefs.getString(_kTailscaleControlUrl) ?? '';

  Future<void> setTailscaleControlUrl(String url) =>
      _prefs.setString(_kTailscaleControlUrl, url.trim());
}
