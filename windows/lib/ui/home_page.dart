import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/device.dart';
import '../native/window_bridge.dart';
import '../protocol/discovery.dart';
import '../protocol/transfer_manager.dart';
import '../relay_client.dart';
import '../services/history_service.dart';
import '../services/settings_service.dart';
import '../services/tailscale_service.dart';
import '../services/update_service.dart';

/// 完整窗口：现代桌面双栏布局（左侧导航栏 + 右侧卡片工作区）。
/// 修复了切浮岛/切窗口时的 StreamSubscription 泄漏，全面提升视觉质感。
class HomePage extends StatefulWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final HistoryService history;
  final TailscaleService tailscale;

  final ValueNotifier<int> historyTick;

  final void Function(Device device, File file,
      {VoidCallback? onFileConsumed}) onRequestSend;

  final void Function(Device device) onRequestPair;
  final Future<void> Function(Device device) onUnpairDevice;
  final void Function(Device device) onSendClipboard;
  final VoidCallback onCollapseToIsland;
  final void Function(IslandPosition position) onIslandPositionChanged;
  final Future<void> Function()? onBeforeUpdateExit;

  const HomePage({
    super.key,
    required this.settings,
    required this.relay,
    required this.discovery,
    required this.transfers,
    required this.history,
    required this.tailscale,
    required this.historyTick,
    required this.onRequestSend,
    required this.onRequestPair,
    required this.onUnpairDevice,
    required this.onSendClipboard,
    required this.onCollapseToIsland,
    required this.onIslandPositionChanged,
    this.onBeforeUpdateExit,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tabIndex = 0;
  List<Device> _devices = [];
  List<HistoryEntry> _history = [];
  bool _relayConnected = false;

  final Map<String, TransferProgress> _sending = {};
  File? _pendingFile;
  int? _pendingFileSize;

  final List<StreamSubscription<dynamic>> _subs = [];

  late final TextEditingController _settingsNameController;
  late final TextEditingController _settingsRelayController;
  late final TextEditingController _settingsRelayTokenController;
  late final TextEditingController _settingsTsControlUrlController;
  late final TextEditingController _settingsTsAuthKeyController;

  @override
  void initState() {
    super.initState();
    _settingsNameController =
        TextEditingController(text: widget.settings.deviceName);
    _settingsRelayController =
        TextEditingController(text: widget.settings.relayUrl);
    _settingsRelayTokenController =
        TextEditingController(text: widget.settings.relayToken);
    _settingsTsControlUrlController =
        TextEditingController(text: widget.settings.tailscaleControlUrl);
    _settingsTsAuthKeyController =
        TextEditingController(text: widget.settings.tailscaleAuthKey);

    _subs.add(widget.discovery.devicesStream.listen((devices) {
      if (!mounted) return;
      setState(() => _devices = devices);
    }));
    _relayConnected = widget.relay.connected;
    _subs.add(widget.relay.connectionStream.listen((connected) {
      if (!mounted) return;
      setState(() => _relayConnected = connected);
    }));
    _subs.add(widget.transfers.progressStream.listen((progress) {
      if (!mounted) return;
      setState(() {
        if (progress.status == 'done' || progress.status == 'failed') {
          _sending.remove(progress.transferId);
        } else {
          _sending[progress.transferId] = progress;
        }
      });
    }));
    widget.historyTick.addListener(_onHistoryTick);
    _refreshHistory();
    widget.discovery.refreshPairing();
  }

  void _onHistoryTick() {
    if (mounted) _refreshHistory();
  }

  Future<void> _refreshHistory() async {
    final all = await widget.history.readAll();
    if (mounted) setState(() => _history = all);
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles();
    if (result == null || result.files.single.path == null) return;
    final file = File(result.files.single.path!);
    setState(() {
      _pendingFile = file;
      _pendingFileSize = file.existsSync() ? file.lengthSync() : null;
    });
  }

  Future<void> _unpairDevice(Device device) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(device.deviceName),
        content: const Text('取消与这台设备的配对？将同步通知对方取消，之后可随时重新配对。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('取消配对'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await widget.onUnpairDevice(device);
  }

  void _sendTo(Device device) {
    final file = _pendingFile;
    if (file == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先选一个文件')),
      );
      return;
    }
    widget.onRequestSend(
      device,
      file,
      onFileConsumed: () {
        if (mounted) {
          setState(() {
            _pendingFile = null;
            _pendingFileSize = null;
          });
        }
      },
    );
  }

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          _buildSidebar(),
          Expanded(
            child: Container(
              color: const Color(0xFFF4F6FA),
              child: IndexedStack(
                index: _tabIndex,
                children: [
                  _buildDevicesTab(),
                  _buildHistoryTab(),
                  _buildSettingsTab(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebar() {
    return Container(
      width: 212,
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(right: BorderSide(color: Color(0xFFE5EAF2))),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 品牌头部
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 22, 16, 18),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF2563EB), Color(0xFF4F46E5)],
                    ),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.bolt_rounded,
                      color: Colors.white, size: 20),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'CenShare',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                      Text(
                        widget.settings.deviceName,
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFF64748B),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // 导航项
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Column(
              children: [
                _navItem(0, Icons.devices_rounded, '附近设备',
                    badge: _devices.isNotEmpty ? '${_devices.length}' : null),
                const SizedBox(height: 4),
                _navItem(1, Icons.history_rounded, '传输记录'),
                const SizedBox(height: 4),
                _navItem(2, Icons.tune_rounded, '偏好设置'),
              ],
            ),
          ),

          const Spacer(),

          // 三路连接状态卡片
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFE5EAF2)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '传输通道',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF64748B),
                    ),
                  ),
                  const SizedBox(height: 8),
                  _StatusRow(
                    color: widget.discovery.lanActive
                        ? const Color(0xFF10B981)
                        : const Color(0xFF94A3B8),
                    label: '局域网',
                    value: widget.discovery.lanActive
                        ? (widget.discovery.lanIp ?? '已就绪')
                        : '未就绪',
                  ),
                  const SizedBox(height: 6),
                  StreamBuilder<TailscaleStatus>(
                    stream: widget.tailscale.statusStream,
                    initialData: widget.tailscale.status,
                    builder: (context, snap) {
                      final st = snap.data ?? widget.tailscale.status;
                      final color = switch (st.state) {
                        TailscaleState.connected => const Color(0xFF4F46E5),
                        TailscaleState.needsAuth ||
                        TailscaleState.starting =>
                          const Color(0xFFF59E0B),
                        _ => const Color(0xFF94A3B8),
                      };
                      final val = switch (st.state) {
                        TailscaleState.connected => st.ip ?? '已连接',
                        TailscaleState.needsAuth => '点此授权',
                        TailscaleState.starting => '连接中…',
                        TailscaleState.disabled => '已关闭',
                        TailscaleState.unavailable => '未内置',
                        TailscaleState.error => '异常',
                      };
                      final row =
                          _StatusRow(color: color, label: 'Tailscale', value: val);
                      if (st.state == TailscaleState.needsAuth &&
                          st.authUrl != null &&
                          st.authUrl!.isNotEmpty) {
                        return InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => _openSafeAuthUrl(st.authUrl!),
                          child: row,
                        );
                      }
                      return row;
                    },
                  ),
                  const SizedBox(height: 6),
                  _StatusRow(
                    color: _relayConnected
                        ? const Color(0xFF10B981)
                        : const Color(0xFF94A3B8),
                    label: '中转',
                    value: _relayConnected ? '已连接' : '未连接',
                  ),
                ],
              ),
            ),
          ),

          // 收起为灵动岛按钮
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
            child: OutlinedButton.icon(
              onPressed: widget.onCollapseToIsland,
              icon: const Icon(Icons.picture_in_picture_alt_rounded, size: 17),
              label: const Text('收起为灵动岛', style: TextStyle(fontSize: 13)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _navItem(int index, IconData icon, String title, {String? badge}) {
    final selected = _tabIndex == index;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => setState(() => _tabIndex = index),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFFEFF6FF) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 19,
              color: selected
                  ? const Color(0xFF2563EB)
                  : const Color(0xFF64748B),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? const Color(0xFF1D4ED8)
                      : const Color(0xFF334155),
                ),
              ),
            ),
            if (badge != null)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: selected
                      ? const Color(0xFF2563EB)
                      : const Color(0xFFE2E8F0),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  badge,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: selected ? Colors.white : const Color(0xFF475569),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildDevicesTab() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 标题 + 文件选择卡片
          Row(
            children: [
              const Text(
                '附近设备',
                style: TextStyle(
                  fontSize: 21,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF0F172A),
                ),
              ),
              const Spacer(),
              Text(
                '自动按 局域网 > Tailscale > 中转 择优发送',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: _pendingFile != null
                    ? const Color(0xFF93C5FD)
                    : const Color(0xFFE5EAF2),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: _pendingFile != null
                        ? const Color(0xFFEFF6FF)
                        : const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    _pendingFile != null
                        ? Icons.insert_drive_file_rounded
                        : Icons.upload_file_rounded,
                    color: _pendingFile != null
                        ? const Color(0xFF2563EB)
                        : const Color(0xFF64748B),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _pendingFile == null
                            ? '选择要发送的文件'
                            : _pendingFile!.path
                                .split(Platform.pathSeparator)
                                .last,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0F172A),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _pendingFile == null
                            ? '选好后点击下方设备即可极速发送；也可直接点击设备右侧按钮发剪贴板'
                            : (_pendingFileSize == null
                                ? '已就绪'
                                : '${_formatSize(_pendingFileSize!)} · 点击下方任意设备立即发送'),
                        style: const TextStyle(
                            fontSize: 12, color: Color(0xFF64748B)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                if (_pendingFile != null) ...[
                  TextButton(
                    onPressed: () => setState(() {
                      _pendingFile = null;
                      _pendingFileSize = null;
                    }),
                    child: const Text('清除'),
                  ),
                  const SizedBox(width: 4),
                ],
                FilledButton.icon(
                  onPressed: _pickFile,
                  icon: const Icon(Icons.attach_file_rounded, size: 17),
                  label: Text(_pendingFile == null ? '选择文件' : '重新选择'),
                ),
              ],
            ),
          ),

          if (_sending.isNotEmpty) ...[
            const SizedBox(height: 12),
            ..._sending.values.map((p) => Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 10),
                            Text(p.tier.inProgressLabel,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600, fontSize: 13)),
                            const Spacer(),
                            Text('${p.sentChunks}/${p.totalChunks} 块',
                                style: const TextStyle(
                                    fontSize: 12, color: Color(0xFF64748B))),
                          ],
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                              value: p.fraction, minHeight: 5),
                        ),
                      ],
                    ),
                  ),
                )),
          ],

          const SizedBox(height: 16),

          // 设备卡片列表
          Expanded(
            child: _devices.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 60,
                          height: 60,
                          decoration: BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            border:
                                Border.all(color: const Color(0xFFE5EAF2)),
                          ),
                          child: const Icon(Icons.radar_rounded,
                              size: 28, color: Color(0xFF94A3B8)),
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '正在寻找附近设备…',
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF334155)),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          '同一 WiFi 下自动发现；跨网请确认 Tailscale 已连接，或在设置里添加对方 IP',
                          style: TextStyle(
                              fontSize: 12.5, color: Color(0xFF64748B)),
                        ),
                      ],
                    ),
                  )
                : ListView.separated(
                    itemCount: _devices.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (context, i) => _buildDeviceCard(_devices[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceCard(Device d) {
    final trusted = widget.settings.isTrusted(d.deviceId);
    final Color platBg = d.platform == 'android'
        ? const Color(0xFFECFDF5)
        : d.platform == 'harmonyos'
            ? const Color(0xFFEFF6FF)
            : const Color(0xFFEEF2FF);
    final Color platFg = d.platform == 'android'
        ? const Color(0xFF059669)
        : d.platform == 'harmonyos'
            ? const Color(0xFF2563EB)
            : const Color(0xFF4F46E5);
    final IconData platIcon = d.platform == 'windows'
        ? Icons.laptop_windows_rounded
        : d.platform == 'android'
            ? Icons.smartphone_rounded
            : Icons.phone_android_rounded;

    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onLongPress: trusted ? () => _unpairDevice(d) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFE5EAF2)),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: platBg,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(platIcon, color: platFg, size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          d.deviceName,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF0F172A),
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      _pillTag(
                        d.bestTier.label,
                        bg: d.bestTier == TransferTier.lan
                            ? const Color(0xFFECFDF5)
                            : const Color(0xFFEEF2FF),
                        fg: d.bestTier == TransferTier.lan
                            ? const Color(0xFF047857)
                            : const Color(0xFF4338CA),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${d.model.isNotEmpty ? d.model : d.platform} · ${d.online ? '在线' : '离线'} · 通道：${d.availablePaths(relayConnected: _relayConnected).join(' > ')}',
                    style: const TextStyle(
                        fontSize: 12, color: Color(0xFF64748B)),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            if (trusted) ...[
              Tooltip(
                message: '点击取消配对（同步到对方）',
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _unpairDevice(d),
                  child: _pillTag(
                    '已配对',
                    bg: const Color(0xFFECFDF5),
                    fg: const Color(0xFF059669),
                    icon: Icons.verified_rounded,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: '发送剪贴板给 ${d.deviceName}',
                onPressed: d.online ? () => widget.onSendClipboard(d) : null,
                icon: const Icon(Icons.content_paste_go_rounded, size: 20),
                style: IconButton.styleFrom(
                  backgroundColor: const Color(0xFFF1F5F9),
                  foregroundColor: const Color(0xFF334155),
                ),
              ),
            ] else ...[
              OutlinedButton(
                onPressed: d.online ? () => widget.onRequestPair(d) : null,
                child: const Text('配对'),
              ),
            ],
            const SizedBox(width: 8),
            FilledButton(
              onPressed: d.online ? () => _sendTo(d) : null,
              child: const Text('发送'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pillTag(String text,
      {required Color bg, required Color fg, IconData? icon}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            text,
            style: TextStyle(
                fontSize: 11.5, fontWeight: FontWeight.w600, color: fg),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryTab() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '传输记录',
            style: TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w700,
              color: Color(0xFF0F172A),
            ),
          ),
          const SizedBox(height: 14),
          Expanded(
            child: _history.isEmpty
                ? const Center(
                    child: Text('还没有传输记录',
                        style: TextStyle(color: Color(0xFF64748B))))
                : ListView.separated(
                    itemCount: _history.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final e = _history[i];
                      final isSend = e.direction == 'send';
                      return Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE5EAF2)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: isSend
                                    ? const Color(0xFFEFF6FF)
                                    : const Color(0xFFECFDF5),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Icon(
                                isSend
                                    ? Icons.north_east_rounded
                                    : Icons.south_west_rounded,
                                size: 18,
                                color: isSend
                                    ? const Color(0xFF2563EB)
                                    : const Color(0xFF059669),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    e.fileName,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFF0F172A),
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${isSend ? '发给' : '来自'} ${e.peerName} · ${_formatSize(e.fileSize)}',
                                    style: const TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFF64748B)),
                                  ),
                                ],
                              ),
                            ),
                            _pillTag(
                              e.tierLabel,
                              bg: const Color(0xFFF1F5F9),
                              fg: const Color(0xFF475569),
                            ),
                            const SizedBox(width: 8),
                            Icon(
                              e.ok
                                  ? Icons.check_circle_rounded
                                  : Icons.error_rounded,
                              size: 19,
                              color: e.ok
                                  ? const Color(0xFF10B981)
                                  : const Color(0xFFEF4444),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _settingsCard(String title, List<Widget> children) {
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE5EAF2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: Color(0xFF0F172A),
            ),
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }

  Widget _buildSettingsTab() {
    final nameController = _settingsNameController;
    final relayController = _settingsRelayController;
    final relayTokenController = _settingsRelayTokenController;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 24),
      children: [
        const Text(
          '偏好设置',
          style: TextStyle(
            fontSize: 21,
            fontWeight: FontWeight.w700,
            color: Color(0xFF0F172A),
          ),
        ),
        const SizedBox(height: 14),
        _settingsCard('本机与中转', [
          TextField(
            controller: nameController,
            decoration: const InputDecoration(labelText: '本机设备名'),
            onSubmitted: (v) async {
              await widget.settings.setDeviceName(v);
              widget.relay.refreshRegistration();
              if (!mounted) return;
              setState(() {});
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: relayController,
            decoration: const InputDecoration(
              labelText: '中转地址',
              helperText: '留空表示不用中转；填你自己的中转根地址，直连失败时走它',
            ),
            onSubmitted: (v) async {
              await widget.settings.setRelayUrl(relayController.text.trim());
              await widget.relay.connect();
              if (!mounted) return;
              setState(() {});
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: relayTokenController,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: '中转口令',
              helperText: '留空表示无口令；填好后按回车保存并重连中转',
            ),
            onSubmitted: (v) async {
              await widget.settings.setRelayUrl(relayController.text.trim());
              await widget.settings.setRelayToken(v);
              await widget.relay.connect();
              if (!mounted) return;
              setState(() {});
            },
          ),
          const SizedBox(height: 12),
          Text('接收目录：${widget.settings.receiveDir}',
              style: const TextStyle(fontSize: 12.5, color: Color(0xFF64748B))),
          const SizedBox(height: 4),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('信任设备后自动接收'),
            subtitle: const Text('默认开启：已配对设备发来的文件和剪贴板自动接收'),
            value: widget.settings.autoAcceptTrusted,
            onChanged: (v) async {
              await widget.settings.setAutoAcceptTrusted(v);
              if (!mounted) return;
              setState(() {});
            },
          ),
        ]),
        _settingsCard('灵动岛（屏幕边缘悬浮窗）', [
          const Text(
            '平时是屏幕边缘的深空胶囊，拖文件上去即展开，悬停 0.6 秒或松手即发；点一下胶囊展开完整窗口。',
            style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: IslandPosition.values
                .map((pos) => ChoiceChip(
                      label: Text(pos.label),
                      selected: widget.settings.islandPosition == pos,
                      onSelected: (selected) {
                        if (selected) widget.onIslandPositionChanged(pos);
                      },
                    ))
                .toList(),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用灵动岛'),
            subtitle: const Text('关闭后下次启动直接进完整窗口'),
            value: widget.settings.islandEnabled,
            onChanged: (v) async {
              await widget.settings.setIslandEnabled(v);
              if (!mounted) return;
              setState(() {});
            },
          ),
        ]),
        _settingsCard('内嵌 Tailscale（免装客户端）', [
          const Text(
            '内置 userspace 节点，不占系统 VPN；首次需浏览器授权一次或填 Auth Key。',
            style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
          ),
          StreamBuilder<TailscaleStatus>(
            stream: widget.tailscale.statusStream,
            initialData: widget.tailscale.status,
            builder: (context, snap) {
              final st = snap.data ?? widget.tailscale.status;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用内嵌 Tailscale'),
                    subtitle: Text('状态：${st.label}'),
                    value: widget.settings.tailscaleEnabled,
                    onChanged: (v) async {
                      await widget.settings.setTailscaleEnabled(v);
                      await widget.tailscale.start();
                      if (!mounted) return;
                      setState(() {});
                    },
                  ),
                  if (st.state == TailscaleState.needsAuth &&
                      st.authUrl != null &&
                      st.authUrl!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: FilledButton.icon(
                        icon: const Icon(Icons.open_in_browser_rounded),
                        label: const Text('打开浏览器授权登录 Tailscale'),
                        onPressed: () => _openSafeAuthUrl(st.authUrl!),
                      ),
                    ),
                  TextField(
                    controller: _settingsTsControlUrlController,
                    decoration: const InputDecoration(
                      labelText: '控制服务器地址（Headscale，可选）',
                      hintText: '留空走官方；填如 https://headscale.example.com',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _settingsTsAuthKeyController,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Tailscale Auth Key（可选）',
                      hintText: '留空则走浏览器登录',
                    ),
                  ),
                  const SizedBox(height: 10),
                  FilledButton(
                    onPressed: () async {
                      await widget.settings.setTailscaleControlUrl(
                          _settingsTsControlUrlController.text.trim());
                      await widget.settings.setTailscaleAuthKey(
                          _settingsTsAuthKeyController.text);
                      await widget.tailscale.start();
                      if (!context.mounted) return;
                      setState(() {});
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已保存 Tailscale 设置并正在重连')),
                      );
                    },
                    child: const Text('保存并重连 Tailscale'),
                  ),
                ],
              );
            },
          ),
        ]),
        _settingsCard('手动添加设备（Tailscale 跨网保底）', [
          const Text(
            '填对方 Tailscale IP（100.64~127.x.x）+ 端口 53317，保存后直接出现在设备列表。',
            style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 10),
          _ManualDeviceForm(
            onAdd: (device) async {
              await widget.settings.addManualDevice(device);
              widget.discovery.refreshManualDevices();
              if (!mounted) return;
              setState(() {});
            },
          ),
          if (widget.settings.manualDevices.isNotEmpty) ...[
            const SizedBox(height: 8),
            ...widget.settings.manualDevices.map((d) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(d.deviceName),
                  subtitle:
                      Text(d.addresses.map((a) => a.toString()).join(', ')),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    onPressed: () async {
                      await widget.settings.removeManualDevice(d.deviceId);
                      widget.discovery.refreshManualDevices();
                      if (!mounted) return;
                      setState(() {});
                    },
                  ),
                )),
          ],
        ]),
        _settingsCard('关于与更新', [
          _UpdateSection(onBeforeExit: widget.onBeforeUpdateExit),
          const SizedBox(height: 12),
          Text('本机 ID：${widget.settings.deviceId}',
              style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
          const Text('版本：1.0.0（CenShare Protocol v1）',
              style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
        ]),
      ],
    );
  }

  void _openSafeAuthUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      return;
    }
    unawaited(Process.run(
      'rundll32',
      ['url.dll,FileProtocolHandler', uri.toString()],
    ));
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    widget.historyTick.removeListener(_onHistoryTick);
    _settingsNameController.dispose();
    _settingsRelayController.dispose();
    _settingsRelayTokenController.dispose();
    _settingsTsControlUrlController.dispose();
    _settingsTsAuthKeyController.dispose();
    super.dispose();
  }
}

class _StatusRow extends StatelessWidget {
  final Color color;
  final String label;
  final String value;

  const _StatusRow(
      {required this.color, required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 7),
        Text(label,
            style: const TextStyle(fontSize: 12, color: Color(0xFF475569))),
        const Spacer(),
        Flexible(
          child: Text(
            value,
            style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: Color(0xFF0F172A)),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

class _ManualDeviceForm extends StatefulWidget {
  final Future<void> Function(Device device) onAdd;

  const _ManualDeviceForm({required this.onAdd});

  @override
  State<_ManualDeviceForm> createState() => _ManualDeviceFormState();
}

class _ManualDeviceFormState extends State<_ManualDeviceForm> {
  final _nameController = TextEditingController();
  final _ipController = TextEditingController();
  final _portController = TextEditingController(text: '53317');

  @override
  void dispose() {
    _nameController.dispose();
    _ipController.dispose();
    _portController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          flex: 2,
          child: TextField(
            controller: _nameController,
            decoration: const InputDecoration(labelText: '设备名（如 Pixel9Pro）'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 2,
          child: TextField(
            controller: _ipController,
            decoration:
                const InputDecoration(labelText: 'Tailscale IP（100.x）'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _portController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '端口'),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: () async {
            final name = _nameController.text.trim();
            final ip = _ipController.text.trim();
            final port = int.tryParse(_portController.text.trim()) ?? 53317;
            if (name.isEmpty || !isTailscaleIp(ip) || port <= 0 || port > 65535) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                    content: Text('请填设备名和有效的 Tailscale IP（100.64.0.0/10）')),
              );
              return;
            }
            await widget.onAdd(Device(
              deviceId: 'manual-$ip',
              deviceName: name,
              platform: '',
              model: '',
              addresses: [
                DeviceAddress(kind: AddressKind.tailscale, ip: ip, port: port),
              ],
              lastSeen: DateTime.now(),
              source: DeviceSource.manual,
            ));
            _nameController.clear();
            _ipController.clear();
          },
          child: const Text('添加'),
        ),
      ],
    );
  }
}

class _UpdateSection extends StatefulWidget {
  final Future<void> Function()? onBeforeExit;

  const _UpdateSection({this.onBeforeExit});

  @override
  State<_UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends State<_UpdateSection> {
  bool _checking = false;
  bool _downloading = false;
  double _progress = 0;
  String _status = '点击检查 GitHub Releases 最新版本';
  UpdateInfo? _latest;

  Future<void> _check() async {
    setState(() {
      _checking = true;
      _status = '正在检查更新…';
    });
    final info = await UpdateService.checkForUpdate();
    if (!mounted) return;
    setState(() {
      _checking = false;
      _latest = info;
      if (info == null) {
        final err = UpdateService.lastCheckError;
        _status = err != null && err.isNotEmpty
            ? '检查失败：$err'
            : '检查失败，请稍后重试（需能访问 GitHub）';
      } else if (info.hasUpdate) {
        _status = '发现新版本 ${info.tagName}（可在线更新）';
      } else {
        _status = '当前已是最新版本（${info.tagName}）';
      }
    });
  }

  Future<void> _install() async {
    final info = _latest;
    if (info == null) return;
    setState(() {
      _downloading = true;
      _progress = 0;
      _status = '正在下载更新包…';
    });
    try {
      await UpdateService.downloadAndInstall(
        info.downloadUrl,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onBeforeExit: widget.onBeforeExit,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _downloading = false;
        _status = '更新失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_status,
            style: const TextStyle(fontSize: 12.5, color: Color(0xFF64748B))),
        if (_downloading) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(value: _progress > 0 ? _progress : null),
        ],
        const SizedBox(height: 10),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: (_checking || _downloading) ? null : _check,
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const Text('检查更新'),
            ),
            if (_latest != null && _latest!.hasUpdate && !_downloading) ...[
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _install,
                icon: const Icon(Icons.system_update_alt_rounded, size: 17),
                label: const Text('立即下载并更新'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}
