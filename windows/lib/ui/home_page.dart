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

/// 完整窗口：设备列表 / 发送 / 接收 / 设置（中文 UI）。
///
/// - 设备列表：三路发现合并去重，每台设备旁显示层级标识
///   （局域网 / Tailscale / 中转），传输中显示当前层级与进度。
/// - 发送：应用内选文件，再选目标设备。
/// - 设置：设备名、中转地址、中转口令、接收目录、信任设备自动接收、
///   手动添加 Tailscale 设备（填对方 100.x IP + 端口 53317，跨网保底）、
///   浮岛位置与开关。
///
/// 注意：配对、接收邀请、收到文件这些事件不在这里处理，
/// 它们挂在 main.dart 的 _Shell 上——HomePage 一收起来（切到浮岛）
/// 监听就没了，手机发文件过来没人接。shell 常驻，两种模式下
/// 事件都能处理；需要弹框的事件先切回完整窗口再弹。
class HomePage extends StatefulWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final HistoryService history;
  final TailscaleService tailscale;

  /// 历史刷新信号：shell 收到/发完文件就 +1，这里听到就重读历史。
  final ValueNotifier<int> historyTick;

  /// 请求发送（完整窗口点“发送”时调）：shell 负责配对检查，
  /// 未配对就发起配对、成功后自动发；已配对直接发。
  /// onFileConsumed 在文件被真正接手（开始发送）时回调，
  /// 这里用它清掉待选文件。
  final void Function(Device device, File file,
      {VoidCallback? onFileConsumed}) onRequestSend;

  /// 显式发起配对（点“配对”按钮）。
  final void Function(Device device) onRequestPair;

  /// 发送本机剪贴板给目标设备。
  final void Function(Device device) onSendClipboard;

  /// 收起为浮岛。
  final VoidCallback onCollapseToIsland;

  /// 浮岛位置变化（设置里选）：shell 保存并实时移动浮岛。
  final void Function(IslandPosition position) onIslandPositionChanged;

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
    required this.onSendClipboard,
    required this.onCollapseToIsland,
    required this.onIslandPositionChanged,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<Device> _devices = [];
  List<HistoryEntry> _history = [];
  bool _relayConnected = false;

  /// 正在发送：transferId → 进度。
  final Map<String, TransferProgress> _sending = {};

  /// 当前选中的待发送文件（选文件后、选设备前）。
  File? _pendingFile;
  int? _pendingFileSize;

  /// 设置页的输入框控制器：必须作为 State 字段只建一次，
  /// 不能在 _buildSettingsTab() 里每次重建都 new 一个。
  /// 之前每次 setState 都会重建控制器并用 settings 里的旧值覆盖，
  /// 用户在一个格子里输完、没按回车就去另一个格子按回车，
  /// 回车触发的 setState 会把没保存的那个格子清空
  ///（比如先填中转地址、再填口令按回车，地址就丢了）。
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
    widget.discovery.devicesStream.listen((devices) {
      if (!mounted) return;
      setState(() => _devices = devices);
    });
    widget.relay.deviceListStream.listen((devices) {
      widget.discovery.updateRelayDevices(devices);
    });
    // Relay 在 runApp 之前就已经连上并发出过 true，监听会错过它，
    // 所以先读一次当前值，再监听后续变化。
    _relayConnected = widget.relay.connected;
    widget.relay.connectionStream.listen((connected) {
      if (!mounted) return;
      setState(() => _relayConnected = connected);
    });
    widget.transfers.progressStream.listen((progress) {
      if (!mounted) return;
      setState(() {
        if (progress.status == 'done' || progress.status == 'failed') {
          _sending.remove(progress.transferId);
        } else {
          _sending[progress.transferId] = progress;
        }
      });
    });
    widget.historyTick.addListener(_onHistoryTick);
    _refreshHistory();
  }

  void _onHistoryTick() {
    if (mounted) _refreshHistory();
  }

  Future<void> _refreshHistory() async {
    final all = await widget.history.readAll();
    if (mounted) setState(() => _history = all);
  }

  // ---------- 发送 ----------

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles();
    if (result == null || result.files.single.path == null) return;
    final file = File(result.files.single.path!);
    setState(() {
      _pendingFile = file;
      _pendingFileSize = file.existsSync() ? file.lengthSync() : null;
    });
  }

  /// 长按设备取消配对：清掉本机信任记录，列表里也改回未配对。
  Future<void> _unpairDevice(Device device) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(device.deviceName),
        content: const Text('取消与这台设备的配对？取消后下次发送需要重新配对。'),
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
    await widget.settings.removeTrustedDevice(device.deviceId);
    setState(() {
      _devices = _devices
          .map((d) => d.deviceId == device.deviceId
              ? d.copyWith(paired: false)
              : d)
          .toList();
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已取消与 ${device.deviceName} 的配对')),
    );
  }

  /// 点“发送”：文件交给 shell，shell 负责配对检查 / 发起配对 /
  /// 配对成功后自动发 / 直接发。文件被接手后清掉待选。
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
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('CenShare'),
          bottom: const TabBar(tabs: [
            Tab(text: '设备'),
            Tab(text: '历史'),
            Tab(text: '设置'),
          ]),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _StatusChip(
                    color: widget.discovery.lanActive
                        ? Colors.green
                        : Colors.grey,
                    label: widget.discovery.lanActive
                        ? (widget.discovery.lanIp != null
                            ? '局域网 ${widget.discovery.lanIp}'
                            : '局域网 已开启')
                        : '局域网 未就绪',
                  ),
                  const SizedBox(width: 8),
                  StreamBuilder<TailscaleStatus>(
                    stream: widget.tailscale.statusStream,
                    initialData: widget.tailscale.status,
                    builder: (context, snap) {
                      final st = snap.data ?? widget.tailscale.status;
                      final color = switch (st.state) {
                        TailscaleState.connected => Colors.green,
                        TailscaleState.needsAuth ||
                        TailscaleState.starting =>
                          Colors.orange,
                        _ => Colors.grey,
                      };
                      final label = switch (st.state) {
                        TailscaleState.connected => 'Tailscale ${st.ip ?? ''}',
                        TailscaleState.needsAuth => 'Tailscale 点此授权',
                        TailscaleState.starting => 'Tailscale 连接中…',
                        TailscaleState.disabled => 'Tailscale 已关闭',
                        TailscaleState.unavailable => 'Tailscale 未内置',
                        TailscaleState.error => 'Tailscale 异常',
                      };
                      final chip = _StatusChip(color: color, label: label);
                      if (st.state == TailscaleState.needsAuth &&
                          st.authUrl != null &&
                          st.authUrl!.isNotEmpty) {
                        return InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => Process.run(
                            'rundll32',
                            ['url.dll,FileProtocolHandler', st.authUrl!],
                          ),
                          child: chip,
                        );
                      }
                      return chip;
                    },
                  ),
                  const SizedBox(width: 8),
                  _StatusChip(
                    color: _relayConnected ? Colors.green : Colors.grey,
                    label: _relayConnected ? '中转 已连接' : '中转 未连接',
                  ),
                ],
              ),
            ),
          ],
        ),
        body: TabBarView(
          children: [
            _buildDevicesTab(),
            _buildHistoryTab(),
            _buildSettingsTab(),
          ],
        ),
      ),
    );
  }

  Widget _buildDevicesTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _pendingFile == null
                      ? '选一个文件，再点一台设备发送'
                      : '待发送：${_pendingFile!.path.split(Platform.pathSeparator).last}${_pendingFileSize == null ? '' : '（${_formatSize(_pendingFileSize!)}）'}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _pickFile,
                icon: const Icon(Icons.attach_file),
                label: const Text('选择文件'),
              ),
              if (_pendingFile != null)
                TextButton(
                  onPressed: () => setState(() {
                    _pendingFile = null;
                    _pendingFileSize = null;
                  }),
                  child: const Text('取消'),
                ),
              const SizedBox(width: 4),
              TextButton.icon(
                onPressed: widget.onCollapseToIsland,
                icon: const Icon(Icons.picture_in_picture_alt, size: 18),
                label: const Text('收起为浮岛'),
              ),
            ],
          ),
        ),
        if (_sending.isNotEmpty)
          ..._sending.values.map((p) => ListTile(
                leading: const CircularProgressIndicator(),
                title: Text(p.tier.inProgressLabel),
                subtitle: LinearProgressIndicator(value: p.fraction),
                trailing: Text('${p.sentChunks}/${p.totalChunks} 块'),
              )),
        const Divider(),
        Expanded(
          child: _devices.isEmpty
              ? const Center(
                  child: Text('附近没有发现设备\n'
                      '同一局域网会自动发现；跨网请在设置里手动添加对方 Tailscale IP，\n'
                      '或等 Relay 上线后通过中转发现。'))
              : ListView.builder(
                  itemCount: _devices.length,
                  itemBuilder: (context, i) {
                    final d = _devices[i];
                    return ListTile(
                      // 长按设备：取消配对。之前没有删除入口，信任状态一旦记下
                      // 就清不掉，一边已配对、一边没记上时就再也进不了配对流程。
                      onLongPress:
                          (widget.settings.isTrusted(d.deviceId) || d.paired)
                              ? () => _unpairDevice(d)
                              : null,
                      leading: Icon(
                        d.platform == 'windows'
                            ? Icons.computer
                            : d.platform == 'android'
                                ? Icons.smartphone
                                : Icons.tablet,
                      ),
                      title: Text(d.deviceName),
                      subtitle: Text(
                          '${d.model} · ${d.online ? '在线' : '离线'} · 可用：${d.availablePaths(relayConnected: _relayConnected).join(' > ')}'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Chip(label: Text(d.bestTier.label)),
                          const SizedBox(width: 4),
                          if (widget.settings.isTrusted(d.deviceId) ||
                              d.paired) ...[
                            const Chip(label: Text('已配对')),
                            const SizedBox(width: 4),
                            IconButton(
                              tooltip: '发送剪贴板给 ${d.deviceName}',
                              onPressed: d.online
                                  ? () => widget.onSendClipboard(d)
                                  : null,
                              icon: const Icon(Icons.content_paste_go),
                            ),
                          ] else ...[
                            OutlinedButton(
                              onPressed: d.online
                                  ? () => widget.onRequestPair(d)
                                  : null,
                              child: const Text('配对'),
                            ),
                          ],
                          const SizedBox(width: 6),
                          FilledButton(
                            onPressed: d.online ? () => _sendTo(d) : null,
                            child: const Text('发送'),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildHistoryTab() {
    if (_history.isEmpty) {
      return const Center(child: Text('还没有传输记录'));
    }
    return ListView.builder(
      itemCount: _history.length,
      itemBuilder: (context, i) {
        final e = _history[i];
        return ListTile(
          leading:
              Icon(e.direction == 'send' ? Icons.upload : Icons.download),
          title: Text(e.fileName),
          subtitle: Text(
              '${e.direction == 'send' ? '发给' : '来自'} ${e.peerName} · ${_formatSize(e.fileSize)}'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Chip(label: Text(e.tierLabel)),
              const SizedBox(width: 8),
              Icon(e.ok ? Icons.check_circle : Icons.error,
                  color: e.ok ? Colors.green : Colors.red),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSettingsTab() {
    // 用 State 里的控制器（initState 建好，只建一次），不要在这里 new。
    final nameController = _settingsNameController;
    final relayController = _settingsRelayController;
    final relayTokenController = _settingsRelayTokenController;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: nameController,
          decoration: const InputDecoration(
            labelText: '本机设备名',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) async {
            await widget.settings.setDeviceName(v);
            setState(() {});
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: relayController,
          decoration: const InputDecoration(
            labelText: '中转地址',
            helperText: '留空表示不用中转；填你自己的中转根地址，直连失败时走它',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) async {
            // 回车保存时把地址和口令一起存：用户可能先填地址、
            // 再填口令按回车，只存口令会丢地址（之前就是这么丢的）。
            await widget.settings.setRelayUrl(relayController.text.trim());
            await widget.relay.connect();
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
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) async {
            // 同上：一起存地址和口令，避免只存口令把地址丢了。
            await widget.settings.setRelayUrl(relayController.text.trim());
            await widget.settings.setRelayToken(v);
            await widget.relay.connect();
            setState(() {});
          },
        ),
        const SizedBox(height: 12),
        Text('接收目录：${widget.settings.receiveDir}'),
        const SizedBox(height: 12),
        SwitchListTile(
          title: const Text('信任设备后自动接收'),
          subtitle: const Text('默认开启：已配对设备发来的文件和剪贴板自动接收'),
          value: widget.settings.autoAcceptTrusted,
          onChanged: (v) async {
            await widget.settings.setAutoAcceptTrusted(v);
            setState(() {});
          },
        ),
        const Divider(),
        const Text('浮岛（屏幕边缘悬浮窗）',
            style: TextStyle(fontWeight: FontWeight.bold)),
        const Text('平时是一个小胶囊，拖文件到浮岛上就展开，'
            '鼠标悬停在设备上 0.6 秒就发过去；点一下胶囊打开完整窗口。'),
        const SizedBox(height: 8),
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
          title: const Text('启用浮岛'),
          subtitle: const Text('关闭后下次启动直接进完整窗口'),
          value: widget.settings.islandEnabled,
          onChanged: (v) async {
            await widget.settings.setIslandEnabled(v);
            setState(() {});
          },
        ),
        const Divider(),
        const Text('内嵌 Tailscale（免装客户端）',
            style: TextStyle(fontWeight: FontWeight.bold)),
        const Text('内置 userspace 节点，不占系统 VPN；首次需浏览器授权一次或填 Auth Key。'),
        StreamBuilder<TailscaleStatus>(
          stream: widget.tailscale.statusStream,
          initialData: widget.tailscale.status,
          builder: (context, snap) {
            final st = snap.data ?? widget.tailscale.status;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  title: const Text('启用内嵌 Tailscale'),
                  subtitle: Text('状态：${st.label}'),
                  value: widget.settings.tailscaleEnabled,
                  onChanged: (v) async {
                    await widget.settings.setTailscaleEnabled(v);
                    await widget.tailscale.start();
                    setState(() {});
                  },
                ),
                if (st.state == TailscaleState.needsAuth &&
                    st.authUrl != null &&
                    st.authUrl!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: FilledButton.icon(
                      icon: const Icon(Icons.open_in_browser),
                      label: const Text('打开浏览器授权登录 Tailscale'),
                      onPressed: () => Process.run(
                        'rundll32',
                        ['url.dll,FileProtocolHandler', st.authUrl!],
                      ),
                    ),
                  ),
                TextField(
                  controller: _settingsTsControlUrlController,
                  decoration: const InputDecoration(
                    labelText: '控制服务器地址（Headscale，可选）',
                    hintText: '留空走 Tailscale 官方；填如 https://headscale.example.com',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _settingsTsAuthKeyController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Tailscale Auth Key（可选）',
                    hintText: '留空则走浏览器登录；填 Headscale 或官方 key 均可',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: () async {
                    await widget.settings.setTailscaleControlUrl(
                        _settingsTsControlUrlController.text.trim());
                    await widget.settings
                        .setTailscaleAuthKey(_settingsTsAuthKeyController.text);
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
        const Divider(),
        const Text('手动添加设备（Tailscale 跨网保底）',
            style: TextStyle(fontWeight: FontWeight.bold)),
        const Text('填对方 Tailscale IP（100.x）+ 端口 53317，保存后直接出现在设备列表。'),
        const SizedBox(height: 8),
        _ManualDeviceForm(
          onAdd: (device) async {
            await widget.settings.addManualDevice(device);
            widget.discovery.refreshManualDevices();
            setState(() {});
          },
        ),
        const SizedBox(height: 8),
        ...widget.settings.manualDevices.map((d) => ListTile(
              title: Text(d.deviceName),
              subtitle:
                  Text(d.addresses.map((a) => a.toString()).join(', ')),
              trailing: IconButton(
                icon: const Icon(Icons.delete),
                onPressed: () async {
                  await widget.settings.removeManualDevice(d.deviceId);
                  widget.discovery.refreshManualDevices();
                  setState(() {});
                },
              ),
            )),
        const Divider(),
        const _UpdateSection(),
        const Divider(),
        Text('本机 ID：${widget.settings.deviceId}',
            style: Theme.of(context).textTheme.bodySmall),
        Text('版本：1.0.0（CenShare Protocol v1）',
            style: Theme.of(context).textTheme.bodySmall),
      ],
    );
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
    widget.historyTick.removeListener(_onHistoryTick);
    _settingsNameController.dispose();
    _settingsRelayController.dispose();
    _settingsRelayTokenController.dispose();
    _settingsTsControlUrlController.dispose();
    _settingsTsAuthKeyController.dispose();
    super.dispose();
  }
}

/// 手动添加 Tailscale 设备表单。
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
            decoration: const InputDecoration(
              labelText: '设备名（如 Pixel9Pro）',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 2,
          child: TextField(
            controller: _ipController,
            decoration: const InputDecoration(
              labelText: 'Tailscale IP（如 100.64.0.10）',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _portController,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: '端口',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: () async {
            final name = _nameController.text.trim();
            final ip = _ipController.text.trim();
            final port = int.tryParse(_portController.text.trim()) ?? 53317;
            if (name.isEmpty || !ip.startsWith('100.')) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('请填设备名和 100.x 的 Tailscale IP')),
              );
              return;
            }
            await widget.onAdd(Device(
              deviceId: newUuidV4(),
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
  const _UpdateSection();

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
        const Text('在线更新', style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        Text(_status, style: Theme.of(context).textTheme.bodySmall),
        if (_downloading) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(value: _progress > 0 ? _progress : null),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: (_checking || _downloading) ? null : _check,
              icon: const Icon(Icons.refresh),
              label: const Text('检查更新'),
            ),
            if (_latest != null && _latest!.hasUpdate && !_downloading) ...[
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _install,
                icon: const Icon(Icons.system_update_alt),
                label: const Text('立即下载并更新'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

class _StatusChip extends StatelessWidget {
  final Color color;
  final String label;

  const _StatusChip({required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}
