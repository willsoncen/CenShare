import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/device.dart';
import '../protocol/discovery.dart';
import '../protocol/pairing.dart';
import '../protocol/receive_server.dart';
import '../protocol/transfer_manager.dart';
import '../relay_client.dart';
import '../services/history_service.dart';
import '../services/settings_service.dart';

/// 主界面：设备列表 / 发送 / 接收 / 设置（中文 UI）。
///
/// - 设备列表：三路发现合并去重，每台设备旁显示层级标识
///   （局域网 / Tailscale / 中转），传输中显示当前层级与进度。
/// - 发送：应用内选文件，再选目标设备。
/// - 接收：收到 transfer_offer 弹“接收 / 拒绝”；信任设备且设置里开了
///   自动接收时直接接收。收到文件后弹通知并记入本地历史。
/// - 设置：设备名、中转地址、中转口令、接收目录、信任设备自动接收、手动添加
///   Tailscale 设备（填对方 100.x IP + 端口 53317，跨网保底）。
class HomePage extends StatefulWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final ReceiveServer receiver;
  final HistoryService history;

  const HomePage({
    super.key,
    required this.settings,
    required this.relay,
    required this.discovery,
    required this.transfers,
    required this.receiver,
    required this.history,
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

  /// 本机发起配对时的对方设备名（收到 pair_code 后弹窗展示用）。
  String? _pairingTargetName;

  /// 一键发送：点“发送”时未配对，记下这次待发送（设备 + 文件），
  /// 配对成功后自动发出去，不用再点一次发送。
  Device? _pendingSendDevice;
  File? _pendingSendFile;

  /// 配对码弹框是否开着（_onPairCode 里设置）。
  bool _pairCodeDialogOpen = false;

  /// 设置页的输入框控制器：必须作为 State 字段只建一次，
  /// 不能在 _buildSettingsTab() 里每次重建都 new 一个。
  /// 之前每次 setState 都会重建控制器并用 settings 里的旧值覆盖，
  /// 用户在一个格子里输完、没按回车就去另一个格子按回车，
  /// 回车触发的 setState 会把没保存的那个格子清空
  ///（比如先填中转地址、再填口令按回车，地址就丢了）。
  late final TextEditingController _settingsNameController;
  late final TextEditingController _settingsRelayController;
  late final TextEditingController _settingsRelayTokenController;

  @override
  void initState() {
    super.initState();
    _settingsNameController =
        TextEditingController(text: widget.settings.deviceName);
    _settingsRelayController =
        TextEditingController(text: widget.settings.relayUrl);
    _settingsRelayTokenController =
        TextEditingController(text: widget.settings.relayToken);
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
    widget.relay.offerStream.listen(_onOffer);
    widget.relay.pairOfferStream.listen(_onPairOffer);
    widget.relay.pairCodeStream.listen(_onPairCode);
    // 配对结果统一在这里处理：不管哪边发起，Relay 都会把 pair_result
    // 发给双方。成功就记信任并提示——之前只有发起方等结果，
    // 对方发起成功后本机收不到提示、也不记信任，
    // 造成“手机显示配对成功，电脑没反应”，下次发送还弹未配对。
    widget.relay.pairResultStream.listen((result) async {
      if (!mounted) return;
      if (result.ok) {
        final id = result.pairedDeviceId;
        final name = _pairingTargetName ??
            _devices
                .where((d) => d.deviceId == id)
                .map((d) => d.deviceName)
                .firstOrNull ??
            '对方设备';
        _pairingTargetName = null;
        if (id.isNotEmpty) {
          widget.settings.addTrustedDevice(id);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已与 $name 配对，现在可以收发文件了')),
        );
        // 一键发送：配对成功后，把之前记下的待发送自动发出去。
        final pendingDevice = _pendingSendDevice;
        final pendingFile = _pendingSendFile;
        if (pendingDevice != null &&
            pendingFile != null &&
            (id.isEmpty || id == pendingDevice.deviceId)) {
          _pendingSendDevice = null;
          _pendingSendFile = null;
          if (_pairCodeDialogOpen) {
            // 先关配对码弹框（如果还开着）。
            Navigator.of(context).pop();
            _pairCodeDialogOpen = false;
          }
          // 设备现在已是信任状态，直接走现有发送路径。
          await _doSend(pendingDevice, pendingFile);
        }
      } else if (_pairingTargetName != null) {
        // 失败只发给发起方：本机发起时才提示；同时清空待发送。
        _pairingTargetName = null;
        _pendingSendDevice = null;
        _pendingSendFile = null;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('配对失败：配对码错误或已过期')),
        );
      }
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
    widget.receiver.onFileReceived = (entry) {
      if (!mounted) return;
      setState(() => _history.insert(0, entry));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        // 收到文件要把保存位置写清楚：之前只写文件名，用户不知道存哪了。
        content: Text(
          '收到文件：${entry.fileName}，已保存到 ${entry.savedPath.isNotEmpty ? entry.savedPath : widget.settings.receiveDir}',
        ),
        duration: const Duration(seconds: 8),
        action: SnackBarAction(
          label: '打开文件夹',
          onPressed: () => Process.run(
              'explorer', [widget.settings.receiveDir]),
        ),
      ));
    };
    _refreshHistory();
  }

  Future<void> _refreshHistory() async {
    final all = await widget.history.readAll();
    if (mounted) setState(() => _history = all);
  }

  // ---------- 接收 ----------

  Future<void> _onOffer(TransferOffer offer) async {
    final trusted = widget.settings.isTrusted(offer.fromDeviceId);
    final autoAccept =
        trusted && widget.settings.autoAcceptTrusted;
    if (autoAccept) {
      // 信任设备 + 开了自动接收：直接接受，Token 为空时走配对校验。
      await widget.receiver.acceptOffer(offer, '');
      return;
    }
    if (!mounted) return;
    final accept = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('${offer.fromDeviceName} 要发文件给你'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('文件名：${offer.file.fileName}'),
            Text('大小：${_formatSize(offer.file.fileSize)}'),
            Text('分块：${offer.file.chunkCount} 块（每块 1 MiB）'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('接收'),
          ),
        ],
      ),
    );
    if (accept == true) {
      // 一次性 Token 由 Relay 在 transfer_accept 里只发给发送方，
      // 接收方不持有 Token：接收服务按 transferId + 已配对校验
      // （见 receive_server._isTokenValid），通过后才收块。
      await widget.receiver.acceptOffer(offer, '');
    } else {
      widget.receiver.rejectOffer(offer);
    }
  }

  /// 本机发起配对后 Relay 回的 6 位码：大字展示出来，让对方在手机上输入确认。
  /// 之前这里漏了：pair_code 被忽略，发起方永远看不到码，配对走不下去。
  Future<void> _onPairCode(PairCode pairCode) async {
    if (!mounted || pairCode.code.isEmpty) return;
    final targetName = _pairingTargetName ??
        (pairCode.toDeviceName.isNotEmpty ? pairCode.toDeviceName : '对方设备');
    _pairCodeDialogOpen = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('配对码'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('让 $targetName 核对下面这个 6 位码，一致就点确认配对：'),
            const SizedBox(height: 16),
            SelectableText(
              pairCode.code,
              style: const TextStyle(
                fontSize: 40,
                fontWeight: FontWeight.bold,
                letterSpacing: 8,
              ),
            ),
            const SizedBox(height: 12),
            const Text('配对码 10 分钟内有效。对方确认后，待发送的文件会自动发出去。'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    _pairCodeDialogOpen = false;
    // 弹框关了：用户点“关闭”提前关掉时，清空待发送——之后再配对成功
    // 也不自动发，想发就再点一次发送。（配对成功后由 pairResult 监听
    // 关弹框时，待发送已先被取走，这里清的只是空值，不影响。）
    _pendingSendDevice = null;
    _pendingSendFile = null;
  }

  /// 收到配对邀请：展示 6 位码，核对对方屏幕上的码一致就一键确认。
  /// 之前这里是输入框，让接收方输码，但发起方根本不展示码，
  /// 两边都等对方先出码，配对就卡住了。
  /// 现在接收方直接用 pair_offer 里自带的码确认，不用手输；
  /// 结果由 initState 里的 pairResult 监听统一处理（双方都会提示成功）。
  Future<void> _onPairOffer(PairOffer offer) async {
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('${offer.fromDeviceName} 请求配对'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('请核对对方屏幕上的配对码是否一致：'),
            const SizedBox(height: 16),
            SelectableText(
              offer.code,
              style: const TextStyle(
                fontSize: 40,
                fontWeight: FontWeight.bold,
                letterSpacing: 8,
              ),
            ),
            const SizedBox(height: 12),
            const Text('一致就点确认配对，配对码 10 分钟内有效。'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认配对'),
          ),
        ],
      ),
    );
    if (ok == true) {
      widget.relay.pairConfirm(
        fromDeviceId: offer.fromDeviceId,
        toDeviceId: widget.settings.deviceId,
        code: offer.code,
      );
    }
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

  /// 一键发送：选好文件点“发送”，未配对就直接发起配对（不弹确认框），
  /// 配对成功后自动把文件发出去；已配对就直接发。
  Future<void> _sendTo(Device device) async {
    final file = _pendingFile;
    if (file == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先选一个文件')),
      );
      return;
    }
    if (!widget.settings.isTrusted(device.deviceId) && !device.paired) {
      // 未配对：记下这次待发送（设备 + 文件），直接发起配对；
      // 配对码弹框由 pair_code 到达时自动弹（_onPairCode），
      // 配对成功后 pairResult 监听自动把待发送的文件发出去。
      _pendingSendDevice = device;
      _pendingSendFile = file;
      _pairingTargetName = device.deviceName;
      widget.relay.pairRequest(toDeviceName: device.deviceName);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已发起配对请求，稍等一下会弹出配对码')),
      );
      return;
    }
    await _doSend(device, file);
  }

  /// 真正的发送（已配对 / 已信任）：清掉待选文件，走三层优先级传输。
  Future<void> _doSend(Device device, File file) async {
    setState(() {
      _pendingFile = null;
      _pendingFileSize = null;
    });
    try {
      final tier =
          await widget.transfers.sendFile(file: file, target: device);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('发送成功，走${tier.label}')),
      );
      await _refreshHistory();
    } on TransferException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('发送失败：${e.message}')),
      );
    }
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
              padding: const EdgeInsets.only(right: 16),
              child: Row(
                children: [
                  Icon(
                    _relayConnected ? Icons.cloud_done : Icons.cloud_off,
                    size: 18,
                  ),
                  const SizedBox(width: 4),
                  Text(_relayConnected ? '中转：已连接' : '中转：未连接'),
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
                    // 取消待选文件时，一并取消待发送的自动发送。
                    _pendingSendDevice = null;
                    _pendingSendFile = null;
                  }),
                  child: const Text('取消'),
                ),
            ],
          ),
        ),
        if (_sending.isNotEmpty)
          ..._sending.values.map((p) => ListTile(
                leading: const CircularProgressIndicator(),
                title: Text(p.tier.inProgressLabel),
                subtitle: LinearProgressIndicator(value: p.fraction),
                trailing: Text(
                    '${p.sentChunks}/${p.totalChunks} 块'),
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
                          '${d.model} · ${d.sourceLabel} · ${d.online ? '在线' : '离线'}'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Chip(label: Text(d.bestTier.label)),
                          const SizedBox(width: 4),
                          if (widget.settings.isTrusted(d.deviceId) ||
                              d.paired)
                            const Chip(label: Text('已配对')),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed:
                                d.online ? () => _sendTo(d) : null,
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
          leading: Icon(e.direction == 'send'
              ? Icons.upload
              : Icons.download),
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
          subtitle: const Text('默认关闭：每次接收都要点“接收”'),
          value: widget.settings.autoAcceptTrusted,
          onChanged: (v) async {
            await widget.settings.setAutoAcceptTrusted(v);
            setState(() {});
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
              subtitle: Text(
                  d.addresses.map((a) => a.toString()).join(', ')),
              trailing: IconButton(
                icon: const Icon(Icons.delete),
                onPressed: () async {
                  await widget.settings
                      .removeManualDevice(d.deviceId);
                  widget.discovery.refreshManualDevices();
                  setState(() {});
                },
              ),
            )),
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
    _settingsNameController.dispose();
    _settingsRelayController.dispose();
    _settingsRelayTokenController.dispose();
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
            final port =
                int.tryParse(_portController.text.trim()) ?? 53317;
            if (name.isEmpty || !ip.startsWith('100.')) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                    content: Text('请填设备名和 100.x 的 Tailscale IP')),
              );
              return;
            }
            await widget.onAdd(Device(
              deviceId: newUuidV4(),
              deviceName: name,
              platform: '',
              model: '',
              addresses: [
                DeviceAddress(
                    kind: AddressKind.tailscale, ip: ip, port: port),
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
