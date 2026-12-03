import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'protocol/discovery.dart';
import 'protocol/receive_server.dart';
import 'protocol/transfer_manager.dart';
import 'relay_client.dart';
import 'services/history_service.dart';
import 'services/settings_service.dart';
import 'ui/home_page.dart';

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
  // 本地服务按顺序启动：设置 → Relay 信令 → 发现 → 接收服务。
  final settings = await SettingsService.load();
  final history = await HistoryService.load();
  final relay = RelayClient(settings);
  final transfers =
      TransferManager(relay: relay, settings: settings, history: history);
  final receiver =
      ReceiveServer(settings: settings, relay: relay, history: history);
  final discovery = DiscoveryService(settings);

  // 发现拿到本机地址后，补发给 Relay 注册（直连地址靠它分发）。
  discovery.localAddressesStream.listen(relay.updateAddresses);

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

  runApp(CenShareApp(
    settings: settings,
    relay: relay,
    discovery: discovery,
    transfers: transfers,
    receiver: receiver,
    history: history,
  ));
}

class CenShareApp extends StatelessWidget {
  final SettingsService settings;
  final RelayClient relay;
  final DiscoveryService discovery;
  final TransferManager transfers;
  final ReceiveServer receiver;
  final HistoryService history;

  const CenShareApp({
    super.key,
    required this.settings,
    required this.relay,
    required this.discovery,
    required this.transfers,
    required this.receiver,
    required this.history,
  });

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CenShare',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue),
        useMaterial3: true,
      ),
      home: HomePage(
        settings: settings,
        relay: relay,
        discovery: discovery,
        transfers: transfers,
        receiver: receiver,
        history: history,
      ),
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
