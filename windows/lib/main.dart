import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'models/device.dart';
import 'native/window_bridge.dart';
import 'protocol/discovery.dart';
import 'protocol/receive_server.dart';
import 'protocol/transfer_manager.dart';
import 'relay_client.dart';
import 'services/history_service.dart';
import 'services/settings_service.dart';
import 'services/tailscale_service.dart';
import 'ui/home_page.dart';
import 'ui/island.dart';

/// 启动错误日志：写到系统临时目录，方便用户发给我们定位。
/// 窗口只在第一帧完成后才显示（见 windows/runner/flutter_window.cpp，
/// Show() 是在 SetNextFrameCallback 里调的），所以启动期任何未捕获
/// 异常都会让进程“活着但没窗口”。启动错误必须落盘，不能只靠
/// debugPrint（Release 下看不到）。
Future<void> _logStartupError(Object error, StackTrace stack) async {
  try {
    final log = File('${Directory.systemTemp.path}\\censhare-startup.log');
    await log.writeAsString(
      '${DateTime.now().toIso8601String()} $error\n$stack\n',
      mode: FileMode.append,
    );
  } catch (_) {}
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 全局兜底：未捕获的异步错误记日志并吞掉，不让它悄悄杀掉 isolate
  //（isolate 一死，第一帧永远出不来，窗口就永远不显示，进程却还活着）。
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    unawaited(_logStartupError(error, stack));
    return true;
  };

  try {
    await _runApp();
  } catch (e, st) {
    // 设置加载等关键步骤失败：仍要给用户一个窗口，把错误写清楚，
    // 而不是进程活着却什么都不显示。
    await _logStartupError(e, st);
    runApp(_StartupErrorApp(error: e));
  }
}

/// 正常启动链路：任何一步失败都不阻止 runApp（降级运行），
/// 窗口必须出来，用户才能进设置、看状态。
/// 之前这里只有 receiver.start() 包了 try/catch（还只 catch SocketException），
/// discovery.start() / relay.connect() 一旦抛未捕获异常，runApp 就到不了，
/// 窗口永远不显示。现在每步都单独包住、记日志、继续往下走。
Future<void> _runApp() async {
  // 本地服务按顺序启动：设置 → Relay 信令 → 发现 → 接收服务 → 内嵌 Tailscale。
  final settings = await SettingsService.load();
  final history = await HistoryService.load();
  final tailscale = TailscaleService(settings);
  final relay = RelayClient(settings);
  final transfers = TransferManager(
      relay: relay, settings: settings, history: history, tailscale: tailscale);
  final receiver =
      ReceiveServer(settings: settings, relay: relay, history: history);
  final discovery = DiscoveryService(settings);
  final bridge = WindowBridge();

  // 发现拿到本机地址后，补发给 Relay 注册（直连地址靠它分发）。
  discovery.localAddressesStream.listen(relay.updateAddresses);
  tailscale.statusStream.listen((st) {
    unawaited(discovery.setEmbeddedTailscale(st.ip, st.proxyPort));
  });

  try {
    await discovery.start();
  } catch (e, st) {
    await _logStartupError(e, st);
  }
  try {
    await relay.connect();
  } catch (e, st) {
    await _logStartupError(e, st);
  }
  try {
    await receiver.start();
  } catch (e, st) {
    // 53317 端口被占或防火墙拦截：直连接收不可用，但仍可经 Relay
    // 发现对方并发起发送（发送走出站连接，不需要监听端口）。
    await _logStartupError(e, st);
  }
  // 内嵌 Tailscale 异步启动，不阻塞窗口首帧显示。
  unawaited(tailscale.start());

  runApp(CenShareApp(
    settings: settings,
    relay: relay,
    discovery: discovery,
    transfers: transfers,
    receiver: receiver,
    history: history,
    tailscale: tailscale,
    bridge: bridge,
  ));
}

class CenShareApp extends StatelessWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final ReceiveServer receiver;
  final HistoryService history;
  final TailscaleService tailscale;
  final WindowBridge bridge;

  const CenShareApp({
    super.key,
    required this.settings,
    required this.relay,
    required this.discovery,
    required this.transfers,
    required this.receiver,
    required this.history,
    required this.tailscale,
    required this.bridge,
  });

  @override
  Widget build(BuildContext context) {
    const brandBlue = Color(0xFF2563EB);
    return MaterialApp(
      title: 'CenShare',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: brandBlue,
          primary: brandBlue,
          surface: const Color(0xFFFFFFFF),
        ),
        scaffoldBackgroundColor: const Color(0xFFF4F6FA),
        cardTheme: CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0xFFE5EAF2), width: 1),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFF8FAFC),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFFDCE3EE)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: Color(0xFFDCE3EE)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: const BorderSide(color: brandBlue, width: 1.5),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: brandBlue,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: const Color(0xFF1E293B),
            side: const BorderSide(color: Color(0xFFD5DCE7)),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFF0F172A),
          contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        dividerTheme: const DividerThemeData(
          color: Color(0xFFE8EDF5),
          thickness: 1,
        ),
      ),
      home: _Shell(
        settings: settings,
        relay: relay,
        discovery: discovery,
        transfers: transfers,
        receiver: receiver,
        history: history,
        tailscale: tailscale,
        bridge: bridge,
      ),
    );
  }
}

/// 应用外壳：浮岛 / 完整窗口两种模式 + 全部事件处理。
///
/// 模式说明：
/// - 浮岛（默认）：屏幕边缘的小胶囊，拖文件上来展开，悬停设备发送。
/// - 完整窗口：原来的设备/历史/设置三标签页，点浮岛打开。
///
/// 配对、接收邀请、收到文件这些事件原来挂在 HomePage 上，
/// HomePage 一收起来（切到浮岛）监听就没了，手机发文件过来没人接。
/// 所以全部搬到这里：shell 常驻，两种模式下事件都能处理；
/// 需要弹框的事件（接收确认、配对码）先切回完整窗口再弹。
enum AppMode { island, full }

class _Shell extends StatefulWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final ReceiveServer receiver;
  final HistoryService history;
  final TailscaleService tailscale;
  final WindowBridge bridge;

  const _Shell({
    required this.settings,
    required this.relay,
    required this.discovery,
    required this.transfers,
    required this.receiver,
    required this.history,
    required this.tailscale,
    required this.bridge,
  });

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  AppMode _mode = AppMode.island;
  IslandPosition _islandPosition = IslandPosition.top;
  List<Device> _devices = [];
  bool _relayConnected = false;

  /// 浮岛状态与暂存文件。
  IslandStatus _islandStatus = IslandStatus.idle;
  String _islandMessage = '';
  List<File> _stagedFiles = [];
  Offset? _dragPosition;
  Device? _dragTargetDevice;
  final GlobalKey<IslandViewState> _islandKey = GlobalKey<IslandViewState>();

  /// 配对流程（原来在 HomePage）。
  String? _pairingTargetName;
  Device? _pendingSendDevice;
  File? _pendingSendFile;
  VoidCallback? _pendingSendOnFileConsumed;
  bool _pairCodeDialogOpen = false;

  /// 历史刷新信号：收到/发完文件就 +1，HomePage 听到就重读历史。
  final ValueNotifier<int> _historyTick = ValueNotifier(0);

  Timer? _islandStatusTimer;
  Timer? _dragLeaveTimer;
  String _geometrySignature = '';
  final List<StreamSubscription<dynamic>> _subs = [];
  final Random _secureRandom = Random.secure();

  List<Device> get _sendableDevices => _devices
      .where((d) =>
          d.online &&
          (!_relayConnected ||
              widget.settings.isTrusted(d.deviceId) ||
              d.paired))
      .toList();

  bool get _islandExpanded =>
      _islandStatus == IslandStatus.dragOver ||
      _islandStatus == IslandStatus.staged ||
      _islandStatus == IslandStatus.sending ||
      _islandStatus == IslandStatus.success ||
      _islandStatus == IslandStatus.failure ||
      _islandStatus == IslandStatus.received ||
      _islandStatus == IslandStatus.info;

  @override
  void initState() {
    super.initState();
    _islandPosition = widget.settings.islandPosition;
    _mode = widget.settings.islandEnabled ? AppMode.island : AppMode.full;
    _relayConnected = widget.relay.connected;
    _subs.add(widget.discovery.devicesStream.listen((devices) {
      if (!mounted) return;
      setState(() => _devices = devices);
    }));
    _subs.add(widget.relay.deviceListStream.listen((devices) {
      widget.discovery.updateRelayDevices(devices);
    }));
    _subs.add(widget.relay.connectionStream.listen((connected) {
      if (!mounted) return;
      setState(() => _relayConnected = connected);
    }));
    _subs.add(widget.relay.offerStream.listen(_onOffer));
    _subs.add(widget.relay.pairOfferStream.listen(_onPairOffer));
    _subs.add(widget.relay.pairCodeStream.listen(_onPairCode));
    // 配对结果统一在这里处理：不管哪边发起，Relay 都会把 pair_result
    // 发给双方。成功就记信任并提示——之前只有发起方等结果，
    // 对方发起成功后本机收不到提示、也不记信任，
    // 造成“手机显示配对成功，电脑没反应”，下次发送还弹未配对。
    _subs.add(widget.relay.pairResultStream.listen(_onPairResult));
    widget.receiver.onFileReceived = _handleReceived;
    widget.receiver.onDirectOffer = _onDirectOffer;
    widget.receiver.onDirectPair = _onDirectPair;
    widget.receiver.onClipboardReceived = _onClipboardReceived;
    widget.receiver.onUnpairReceived = _onUnpairReceived;
    _subs.add(widget.bridge.dropEvents.listen(_onDropEvent));
    _subs.add(widget.bridge.trayEvents.listen((action) {
      if (!mounted) return;
      if (action == 'openFull') {
        unawaited(_switchToFull());
      } else if (action == 'toggleIsland') {
        if (_mode == AppMode.island) {
          unawaited(_switchToFull());
        } else {
          unawaited(_switchToIsland());
        }
      }
    }));
    WidgetsBinding.instance.addPostFrameCallback((_) => _applyMode());
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _islandStatusTimer?.cancel();
    _dragLeaveTimer?.cancel();
    _historyTick.dispose();
    super.dispose();
  }

  // ---------- 窗口模式 ----------

  /// 浮岛几何（逻辑像素）：胶囊平时 248x44（竖向 46x220），
  /// 展开后面板按可发送设备数算高，最多显示 4 台（多了滚动）。
  ({int width, int height, int cornerRadius}) _islandGeometry() {
    final horizontal = _islandPosition.isHorizontal;
    if (!_islandExpanded) {
      if (horizontal) {
        return (width: 248, height: 44, cornerRadius: 22);
      }
      return (width: 46, height: 220, cornerRadius: 23);
    }
    final int count =
        _sendableDevices.length > 4 ? 4 : _sendableDevices.length;
    final panelH = 108 + count * 64;
    if (horizontal) {
      return (width: 340, height: 44 + panelH, cornerRadius: 18);
    }
    return (width: 46 + 332, height: 260, cornerRadius: 18);
  }

  /// 启动时按设置切一次模式。
  Future<void> _applyMode() async {
    if (!mounted) return;
    if (_mode == AppMode.island) {
      final g = _islandGeometry();
      await widget.bridge.setIslandMode(_islandPosition,
          width: g.width, height: g.height, cornerRadius: g.cornerRadius);
    } else {
      await widget.bridge.setFullMode(width: 920, height: 640);
    }
  }

  /// 浮岛模式下每一帧后同步几何：展开/收起、设备数变化、位置变化
  /// 都会改窗口大小，只在签名变了时才真的调原生方法。
  void _syncIslandGeometry() {
    if (_mode != AppMode.island || !mounted) return;
    final g = _islandGeometry();
    final sig =
        '${_islandPosition.name}:${g.width}x${g.height}:${g.cornerRadius}';
    if (sig == _geometrySignature) return;
    _geometrySignature = sig;
    unawaited(widget.bridge.setIslandGeometry(_islandPosition,
        width: g.width, height: g.height, cornerRadius: g.cornerRadius));
  }

  Future<void> _switchToFull() async {
    if (!mounted) return;
    if (_mode != AppMode.full) {
      setState(() => _mode = AppMode.full);
    }
    await widget.bridge.setFullMode(width: 920, height: 640);
  }

  Future<void> _switchToIsland() async {
    if (!mounted) return;
    _geometrySignature = '';
    if (_mode != AppMode.island) {
      setState(() => _mode = AppMode.island);
    }
    final g = _islandGeometry();
    await widget.bridge.setIslandMode(_islandPosition,
        width: g.width, height: g.height, cornerRadius: g.cornerRadius);
  }

  /// 需要弹框的事件（接收确认、配对码）先切回完整窗口并从托盘拉回前台再弹：
  /// 浮岛窗口太小、或者窗口已隐藏到托盘时，弹框都看不到。
  Future<void> _ensureFullMode() async {
    if (_mode == AppMode.full) {
      await widget.bridge.showWindow();
      await Future.delayed(const Duration(milliseconds: 80));
      return;
    }
    await _switchToFull();
    // 等一帧，让完整窗口搭好再弹框。
    await Future.delayed(const Duration(milliseconds: 150));
  }

  Future<void> _setIslandPosition(IslandPosition position) async {
    if (position == _islandPosition) return;
    await widget.settings.setIslandPosition(position);
    if (!mounted) return;
    _geometrySignature = '';
    setState(() => _islandPosition = position);
    if (_mode == AppMode.island) {
      final g = _islandGeometry();
      await widget.bridge.setIslandMode(position,
          width: g.width, height: g.height, cornerRadius: g.cornerRadius);
    }
  }

  // ---------- 拖拽 ----------

  void _onDropEvent(DropEvent event) {
    if (!mounted || _mode != AppMode.island) return;
    switch (event.kind) {
      case DropEventKind.enter:
        // 文件拖到浮岛附近或浮岛上：展开，等松开。已暂存文件时保持暂存态。
        _dragLeaveTimer?.cancel();
        if (_islandStatus == IslandStatus.idle) {
          setState(() => _islandStatus = IslandStatus.dragOver);
        }
        break;
      case DropEventKind.over:
        if (event.x != null && event.y != null) {
          setState(() => _dragPosition = Offset(event.x!, event.y!));
        }
        break;
      case DropEventKind.leave:
        // 拖走时留 300ms 再收起，避免指针在边缘抖动造成闪烁。
        _dragLeaveTimer?.cancel();
        setState(() {
          _dragPosition = null;
          _dragTargetDevice = null;
        });
        _dragLeaveTimer = Timer(const Duration(milliseconds: 300), () {
          if (!mounted) return;
          if (_islandStatus == IslandStatus.dragOver) {
            setState(() => _islandStatus = IslandStatus.idle);
          }
        });
        break;
      case DropEventKind.drop:
        _dragLeaveTimer?.cancel();
        Device? target = _dragTargetDevice;
        if (target == null && event.x != null && event.y != null) {
          target = _islandKey.currentState
              ?.hitTestDevice(Offset(event.x!, event.y!));
        }
        final files = event.paths
            .map((p) => File(p))
            .where((f) => f.existsSync())
            .toList();
        setState(() {
          _dragPosition = null;
          _dragTargetDevice = null;
          if (files.isNotEmpty) {
            _stagedFiles = files;
            _islandStatus = IslandStatus.staged;
            _islandMessage = files.length == 1
                ? files.first.path.split(Platform.pathSeparator).last
                : '${files.length} 个文件';
          } else if (_islandStatus == IslandStatus.dragOver) {
            _islandStatus = IslandStatus.idle;
          }
        });
        if (files.isNotEmpty && target != null) {
          unawaited(_sendStagedTo(target));
        }
        break;
    }
  }

  void _clearStaged() {
    setState(() {
      _stagedFiles = [];
      _islandStatus = IslandStatus.idle;
      _islandMessage = '';
    });
  }

  void _removeStagedFile(File file) {
    setState(() {
      _stagedFiles = _stagedFiles.where((f) => f.path != file.path).toList();
      if (_stagedFiles.isEmpty) {
        _islandStatus = IslandStatus.idle;
        _islandMessage = '';
      }
    });
  }

  /// 浮岛悬停发送：暂存的文件按顺序发给这台设备。
  Future<void> _sendStagedTo(Device device) async {
    if (_stagedFiles.isEmpty || _islandStatus == IslandStatus.sending) return;
    final files = List<File>.from(_stagedFiles);
    setState(() {
      _islandStatus = IslandStatus.sending;
      _islandMessage = '正在发送给 ${device.deviceName}…';
    });
    try {
      TransferTier? tier;
      for (final file in files) {
        tier = await widget.transfers.sendFile(file: file, target: device);
      }
      if (!mounted) return;
      _historyTick.value++;
      setState(() {
        _islandStatus = IslandStatus.success;
        _islandMessage =
            '发送成功${tier == null ? '' : '，走${tier.label}'}';
        _stagedFiles = [];
      });
      _scheduleIslandReset(const Duration(seconds: 2));
    } on TransferException catch (e) {
      if (!mounted) return;
      setState(() {
        _islandStatus = IslandStatus.failure;
        _islandMessage = '发送失败：${e.message}';
      });
      // 失败后回暂存态，文件还在，可再悬停一台设备重试。
      _scheduleIslandReset(const Duration(seconds: 3));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _islandStatus = IslandStatus.failure;
        _islandMessage = '发送失败：$e';
      });
      _scheduleIslandReset(const Duration(seconds: 3));
    }
  }

  /// 浮岛状态自动复位：还有暂存文件就回暂存态（不清文件，可继续发），
  /// 没文件就回平时态。
  void _scheduleIslandReset(Duration after) {
    _islandStatusTimer?.cancel();
    _islandStatusTimer = Timer(after, () {
      if (!mounted) return;
      setState(() {
        if (_stagedFiles.isNotEmpty) {
          _islandStatus = IslandStatus.staged;
        } else {
          _islandStatus = IslandStatus.idle;
          _islandMessage = '';
        }
      });
    });
  }

  // ---------- 接收 ----------

  void _handleReceived(HistoryEntry entry) {
    if (!mounted) return;
    _historyTick.value++;
    if (_mode == AppMode.island) {
      setState(() {
        _islandStatus = IslandStatus.received;
        _islandMessage = '收到：${entry.fileName}';
      });
      _scheduleIslandReset(const Duration(seconds: 3));
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      // 收到文件要把保存位置写清楚：之前只写文件名，用户不知道存哪了。
      content: Text(
        '收到文件：${entry.fileName}，已保存到 ${entry.savedPath.isNotEmpty ? entry.savedPath : widget.settings.receiveDir}',
      ),
      duration: const Duration(seconds: 8),
      action: SnackBarAction(
        label: '打开文件夹',
        onPressed: () =>
            Process.run('explorer', [widget.settings.receiveDir]),
      ),
    ));
  }

  Future<void> _onOffer(TransferOffer offer) async {
    final trusted = widget.settings.isTrusted(offer.fromDeviceId);
    final autoAccept = trusted && widget.settings.autoAcceptTrusted;
    if (autoAccept) {
      // 信任设备 + 开了自动接收：直接接受，Token 为空时走配对校验。
      await widget.receiver.acceptOffer(offer, '');
      return;
    }
    await _ensureFullMode();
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
            Text('大小：${formatFileSize(offer.file.fileSize)}'),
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

  Future<bool> _onDirectOffer(TransferOffer offer) async {
    final trusted = widget.settings.isTrusted(offer.fromDeviceId);
    if (trusted && widget.settings.autoAcceptTrusted) {
      return true;
    }
    await _ensureFullMode();
    if (!mounted) return false;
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
            Text('大小：${formatFileSize(offer.file.fileSize)}'),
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
    return accept == true;
  }

  // ---------- 配对 ----------

  /// 本机发起配对后 Relay 回的 6 位码：大字展示出来，让对方在手机上输入确认。
  /// 之前这里漏了：pair_code 被忽略，发起方永远看不到码，配对走不下去。
  Future<void> _onPairCode(PairCode pairCode) async {
    if (!mounted || pairCode.code.isEmpty) return;
    await _ensureFullMode();
    if (!mounted) return;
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
    _pendingSendOnFileConsumed = null;
  }

  /// 收到配对邀请：展示 6 位码，核对对方屏幕上的码一致就一键确认。
  /// 之前这里是输入框，让接收方输码，但发起方根本不展示码，
  /// 两边都等对方先出码，配对就卡住了。
  /// 现在接收方直接用 pair_offer 里自带的码确认，不用手输；
  /// 结果由 pairResult 监听统一处理（双方都会提示成功）。
  Future<void> _onPairOffer(PairOffer offer) async {
    await _ensureFullMode();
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

  Future<bool> _onDirectPair(
      String fromDeviceId, String fromDeviceName, String code) async {
    await _ensureFullMode();
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text('$fromDeviceName 请求配对'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('请核对对方屏幕上的配对码是否一致：'),
            const SizedBox(height: 16),
            SelectableText(
              code,
              style: const TextStyle(
                fontSize: 40,
                fontWeight: FontWeight.bold,
                letterSpacing: 8,
              ),
            ),
            const SizedBox(height: 12),
            const Text('一致就点确认配对，配对后双方互传无需再确认。'),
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
      await widget.settings.addTrustedDevice(fromDeviceId);
      widget.discovery.refreshPairing();
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已与 $fromDeviceName 配对，现在可以收发文件了')),
        );
      }
      return true;
    }
    return false;
  }

  Future<void> _onPairResult(PairResult result) async {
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
        await widget.settings.addTrustedDevice(id);
        widget.discovery.refreshPairing();
      }
      if (!mounted) return;
      // 一键发送：先取出待发送（避免关弹框后的清理逻辑把它清掉）。
      final pendingDevice = _pendingSendDevice;
      final pendingFile = _pendingSendFile;
      final pendingConsumed = _pendingSendOnFileConsumed;
      final shouldAutoSend = pendingDevice != null &&
          pendingFile != null &&
          (id.isEmpty || id == pendingDevice.deviceId);
      if (shouldAutoSend) {
        _pendingSendDevice = null;
        _pendingSendFile = null;
        _pendingSendOnFileConsumed = null;
      }
      // 无论是否带待发文件，配对成功后都要自动关闭配对码弹窗。
      if (_pairCodeDialogOpen && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
        _pairCodeDialogOpen = false;
      }
      if (_mode == AppMode.island) {
        setState(() {
          _islandStatus = IslandStatus.info;
          _islandMessage = '已与 $name 配对';
        });
        _scheduleIslandReset(const Duration(seconds: 2, milliseconds: 500));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已与 $name 配对，现在可以收发文件了')),
        );
      }
      if (shouldAutoSend) {
        pendingConsumed?.call();
        await _doSend(pendingDevice, pendingFile);
      }
    } else if (_pairingTargetName != null) {
      // 失败只发给发起方：本机发起时才提示；同时关闭配对码弹窗并清空待发送。
      _pairingTargetName = null;
      _pendingSendDevice = null;
      _pendingSendFile = null;
      _pendingSendOnFileConsumed = null;
      if (_pairCodeDialogOpen && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
        _pairCodeDialogOpen = false;
      }
      if (_mode == AppMode.island) {
        setState(() {
          _islandStatus = IslandStatus.failure;
          _islandMessage = '配对失败：对方拒绝或配对码已过期';
        });
        _scheduleIslandReset(const Duration(seconds: 3));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('配对失败：对方拒绝或配对码已过期')),
        );
      }
    }
  }

  String _generatePairCode() =>
      (_secureRandom.nextInt(900000) + 100000).toString();

  Future<bool> _setClipboardWithRetry(String text) async {
    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        await Clipboard.setData(ClipboardData(text: text));
        return true;
      } catch (_) {
        if (attempt < 2) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
    }
    return false;
  }

  Future<String?> _getClipboardWithRetry() async {
    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return data?.text ?? '';
      } catch (_) {
        if (attempt < 2) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
    }
    return null;
  }

  // ---------- 发送 ----------

  /// 一键发送（完整窗口点“发送”时调）：未配对就直接发起配对
  /// （不弹确认框），配对成功后自动把文件发出去；已配对就直接发。
  void requestSend(Device device, File file,
      {VoidCallback? onFileConsumed}) {
    if (!mounted) return;
    final hasDirect = device.addresses.any(
        (a) => a.kind == AddressKind.lan || a.kind == AddressKind.tailscale);
    if (!widget.settings.isTrusted(device.deviceId) && !device.paired) {
      _pendingSendDevice = device;
      _pendingSendFile = file;
      _pendingSendOnFileConsumed = onFileConsumed;
      _pairingTargetName = device.deviceName;
      if (widget.relay.connected && device.source == DeviceSource.relay) {
        widget.relay.pairRequest(
          toDeviceName: device.deviceName,
          toDeviceId: device.deviceId,
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已发起配对请求，稍等一下会弹出配对码')),
        );
      } else if (hasDirect) {
        final code = _generatePairCode();
        unawaited(_onPairCode(PairCode(code: code)));
        unawaited(() async {
          final peerId = await widget.transfers
              .sendDirectPair(target: device, code: code);
          if (!mounted) return;
          if (peerId != null) {
            await _onPairResult(
                PairResult(ok: true, pairedDeviceId: peerId));
          } else {
            await _onPairResult(const PairResult(ok: false, pairedDeviceId: ''));
          }
        }());
      } else {
        widget.relay.pairRequest(
          toDeviceName: device.deviceName,
          toDeviceId: device.deviceId,
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已发起配对请求，稍等一下会弹出配对码')),
        );
      }
      return;
    }
    onFileConsumed?.call();
    unawaited(_doSend(device, file));
  }

  /// 真正的发送（已配对 / 已信任）：走三层优先级传输。
  Future<void> _doSend(Device device, File file) async {
    try {
      final tier = await widget.transfers.sendFile(file: file, target: device);
      if (!mounted) return;
      _historyTick.value++;
      if (_mode == AppMode.island) {
        setState(() {
          _islandStatus = IslandStatus.success;
          _islandMessage = '发送成功，走${tier.label}';
        });
        _scheduleIslandReset(const Duration(seconds: 2));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送成功，走${tier.label}')),
        );
      }
    } on TransferException catch (e) {
      if (!mounted) return;
      if (_mode == AppMode.island) {
        setState(() {
          _islandStatus = IslandStatus.failure;
          _islandMessage = '发送失败：${e.message}';
        });
        _scheduleIslandReset(const Duration(seconds: 3));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败：${e.message}')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      if (_mode == AppMode.island) {
        setState(() {
          _islandStatus = IslandStatus.failure;
          _islandMessage = '发送失败：$e';
        });
        _scheduleIslandReset(const Duration(seconds: 3));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('发送失败：$e')),
        );
      }
    }
  }

  Future<bool> _onClipboardReceived(
      String fromDeviceId, String fromDeviceName, String text) async {
    final trusted = widget.settings.isTrusted(fromDeviceId);
    final autoAccept = trusted && widget.settings.autoAcceptTrusted;
    bool accept = autoAccept;
    if (!accept) {
      await _ensureFullMode();
      if (!mounted) return false;
      final preview =
          text.length > 200 ? '${text.substring(0, 200)}…' : text;
      final res = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: Text('$fromDeviceName 发来剪贴板'),
          content: SelectableText(preview),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('忽略'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('复制'),
            ),
          ],
        ),
      );
      accept = res == true;
    }
    if (!accept) return false;
    final copied = await _setClipboardWithRetry(text);
    if (!copied) return false;
    if (!mounted) return true;
    final preview = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final short =
        preview.length > 24 ? '${preview.substring(0, 24)}…' : preview;
    if (_mode == AppMode.island) {
      setState(() {
        _islandStatus = IslandStatus.received;
        _islandMessage = '已复制：$short';
      });
      _scheduleIslandReset(const Duration(seconds: 3));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已复制来自 $fromDeviceName 的剪贴板：$short')),
      );
    }
    return true;
  }

  /// 显式配对（未配对设备点“配对”按钮时调用，无需先选文件）。
  void requestPair(Device device) {
    if (!mounted) return;
    final hasDirect = device.addresses.any(
        (a) => a.kind == AddressKind.lan || a.kind == AddressKind.tailscale);
    _pendingSendDevice = null;
    _pendingSendFile = null;
    _pendingSendOnFileConsumed = null;
    _pairingTargetName = device.deviceName;
    if (widget.relay.connected && device.source == DeviceSource.relay) {
      widget.relay.pairRequest(
        toDeviceName: device.deviceName,
        toDeviceId: device.deviceId,
      );
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已发起配对请求，稍等一下会弹出配对码')),
      );
    } else if (hasDirect) {
      final code = _generatePairCode();
      unawaited(_onPairCode(PairCode(code: code)));
      unawaited(() async {
        final peerId = await widget.transfers
            .sendDirectPair(target: device, code: code);
        if (!mounted) return;
        if (peerId != null) {
          await _onPairResult(PairResult(ok: true, pairedDeviceId: peerId));
        } else {
          await _onPairResult(const PairResult(ok: false, pairedDeviceId: ''));
        }
      }());
    } else {
      widget.relay.pairRequest(
        toDeviceName: device.deviceName,
        toDeviceId: device.deviceId,
      );
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已发起配对请求，稍等一下会弹出配对码')),
      );
    }
  }

  void _showClipboardFeedback(String message, {bool isError = false}) {
    if (!mounted) return;
    if (_mode == AppMode.island) {
      setState(() {
        _islandStatus = isError ? IslandStatus.failure : IslandStatus.success;
        _islandMessage = message;
      });
      _scheduleIslandReset(Duration(seconds: isError ? 3 : 2));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    }
  }

  /// 发送本机剪贴板文本给目标设备。
  Future<void> sendClipboardTo(Device device) async {
    if (!mounted) return;
    final text = await _getClipboardWithRetry();
    if (!mounted) return;
    if (text == null) {
      _showClipboardFeedback('读取本机剪贴板失败，请稍后重试', isError: true);
      return;
    }
    if (text.isEmpty) {
      _showClipboardFeedback('本机剪贴板为空（仅支持文本）', isError: true);
      return;
    }
    try {
      final tier =
          await widget.transfers.sendClipboard(target: device, text: text);
      if (!mounted) return;
      if (tier != null) {
        _showClipboardFeedback(
            '剪贴板已发送给 ${device.deviceName}（${tier.label}）');
      } else {
        _showClipboardFeedback(
            '发送给 ${device.deviceName} 失败：通道不可达',
            isError: true);
      }
    } on TransferException catch (e) {
      _showClipboardFeedback('发送剪贴板失败：${e.message}', isError: true);
    } catch (e) {
      _showClipboardFeedback('发送剪贴板失败：$e', isError: true);
    }
  }

  Future<void> _onUnpairReceived(
      String fromDeviceId, String fromDeviceName) async {
    await widget.settings.removeTrustedDevice(fromDeviceId);
    widget.discovery.refreshPairing();
    if (!mounted) return;
    setState(() {});
    if (_mode == AppMode.island) {
      setState(() {
        _islandStatus = IslandStatus.info;
        _islandMessage = '$fromDeviceName 已取消配对';
      });
      _scheduleIslandReset(const Duration(seconds: 2, milliseconds: 500));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$fromDeviceName 已取消与本机的配对')),
      );
    }
  }

  /// 双向取消配对：先清除本地信任并刷新列表，再异步通知对方同步取消。
  Future<void> unpairDevice(Device device) async {
    await widget.settings.removeTrustedDevice(device.deviceId);
    widget.discovery.refreshPairing();
    final synced = await widget.transfers.sendUnpair(target: device);
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(synced
            ? '已与 ${device.deviceName} 同步取消配对'
            : '已取消与 ${device.deviceName} 的配对（对方离线，下次可重新配对）'),
      ),
    );
  }

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    if (_mode == AppMode.island) {
      // 浮岛模式下每一帧后同步窗口几何（展开/收起、设备数、位置）。
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncIslandGeometry());
      return IslandView(
        key: _islandKey,
        position: _islandPosition,
        relayConnected: _relayConnected,
        sendableDevices: _sendableDevices,
        stagedFiles: _stagedFiles,
        status: _islandStatus,
        message: _islandMessage,
        dragPosition: _dragPosition,
        onDragTargetChanged: (d) => _dragTargetDevice = d,
        onOpenFullWindow: _switchToFull,
        onHoverSend: _sendStagedTo,
        onSendClipboard: sendClipboardTo,
        onClearStaged: _clearStaged,
        onRemoveStagedFile: _removeStagedFile,
      );
    }
    return HomePage(
      settings: widget.settings,
      relay: widget.relay,
      discovery: widget.discovery,
      transfers: widget.transfers,
      history: widget.history,
      tailscale: widget.tailscale,
      historyTick: _historyTick,
      onRequestSend: requestSend,
      onRequestPair: requestPair,
      onUnpairDevice: unpairDevice,
      onSendClipboard: sendClipboardTo,
      onCollapseToIsland: _switchToIsland,
      onIslandPositionChanged: _setIslandPosition,
      onBeforeUpdateExit: () => widget.bridge.exitApp(),
    );
  }
}

/// 启动失败时的极简报错窗口：保证用户一定能看到东西，
/// 而不是进程活着却什么都不显示。
class _StartupErrorApp extends StatelessWidget {
  final Object error;

  const _StartupErrorApp({required this.error});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CenShare',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        appBar: AppBar(title: const Text('CenShare')),
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: SelectableText(
            'CenShare 启动失败：$error\n\n'
            '详细日志在：${Directory.systemTemp.path}\\censhare-startup.log\n'
            '请把这个日志发给开发者定位。',
          ),
        ),
      ),
    );
  }
}
