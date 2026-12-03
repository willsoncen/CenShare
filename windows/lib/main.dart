import 'dart:io';

import 'package:flutter/material.dart';

import 'protocol/discovery.dart';
import 'protocol/receive_server.dart';
import 'protocol/transfer_manager.dart';
import 'relay_client.dart';
import 'services/history_service.dart';
import 'services/settings_service.dart';
import 'ui/home_page.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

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

  await discovery.start();
  await relay.connect();
  try {
    await receiver.start();
  } on SocketException catch (e) {
    // 53317 端口被占或防火墙拦截：直连接收不可用，但仍可经 Relay
    // 发现对方并发起发送（发送走出站连接，不需要监听端口）。
    debugPrint('接收服务启动失败（端口 53317）：$e');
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
