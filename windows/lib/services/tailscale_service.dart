import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'settings_service.dart';

enum TailscaleState {
  disabled,
  unavailable,
  starting,
  needsAuth,
  connected,
  error,
}

class TailscaleStatus {
  final TailscaleState state;
  final String? ip;
  final int? proxyPort;
  final String? authUrl;
  final String? errorMessage;

  const TailscaleStatus({
    required this.state,
    this.ip,
    this.proxyPort,
    this.authUrl,
    this.errorMessage,
  });

  String get label => switch (state) {
        TailscaleState.disabled => '已关闭',
        TailscaleState.unavailable => '未找到内置节点（censhare-tsnet.exe）',
        TailscaleState.starting => '正在连接 Tailscale…',
        TailscaleState.needsAuth => '需要浏览器授权登录',
        TailscaleState.connected => '已连接 (${ip ?? ''})',
        TailscaleState.error => '异常：${errorMessage ?? '未知错误'}',
      };
}

/// Windows 内嵌 Tailscale 服务（userspace tsnet sidecar）：
/// 启动同目录下的 censhare-tsnet.exe，不建 TUN、不占系统 VPN、不需管理员权限。
/// - 出站：在 127.0.0.1 开本地 HTTP 代理，TransferManager 走 Tailscale 层时经此代理拨 100.x:53317。
/// - 入站：tsnet 监听 :53317 转发到本机 127.0.0.1:53317（ReceiveServer）。
/// 节点挂了 / 未认证 / 代理不通时快速失败，TransferManager 自动降级到中转，不崩溃。
class TailscaleService {
  final SettingsService settings;

  Process? _process;
  TailscaleStatus _status = const TailscaleStatus(state: TailscaleState.disabled);
  final _statusController = StreamController<TailscaleStatus>.broadcast();

  TailscaleService(this.settings);

  TailscaleStatus get status => _status;
  Stream<TailscaleStatus> get statusStream => _statusController.stream;

  String? get tailscaleIp =>
      _status.state == TailscaleState.connected ? _status.ip : null;
  int? get proxyPort =>
      _status.state == TailscaleState.connected ? _status.proxyPort : null;

  Future<void> start() async {
    await stop();
    if (!settings.tailscaleEnabled) {
      _setStatus(const TailscaleStatus(state: TailscaleState.disabled));
      return;
    }

    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final helperFile = File('$exeDir${Platform.pathSeparator}censhare-tsnet.exe');
    if (!await helperFile.exists()) {
      _setStatus(const TailscaleStatus(state: TailscaleState.unavailable));
      return;
    }

    final stateDir = _stateDir();
    final args = <String>[
      '--state-dir',
      stateDir,
      '--hostname',
      settings.deviceName,
      '--forward-port',
      '53317',
    ];
    final authKey = settings.tailscaleAuthKey.trim();
    if (authKey.isNotEmpty) {
      args.addAll(['--auth-key', authKey]);
    }
    final controlUrl = settings.tailscaleControlUrl.trim();
    if (controlUrl.isNotEmpty) {
      args.addAll(['--control-url', controlUrl]);
    }

    _setStatus(const TailscaleStatus(state: TailscaleState.starting));
    try {
      final proc = await Process.start(helperFile.path, args);
      _process = proc;

      proc.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(_onLine);
      proc.stderr.drain<void>();
      unawaited(proc.exitCode.then((code) {
        if (_process == proc) {
          _process = null;
          if (_status.state != TailscaleState.disabled &&
              _status.state != TailscaleState.error) {
            _setStatus(TailscaleStatus(
              state: TailscaleState.error,
              errorMessage: '节点已退出 ($code)',
            ));
          }
        }
      }));
    } catch (e) {
      debugPrint('[CenShare TS] failed to start tsnet helper: $e');
      _setStatus(TailscaleStatus(
        state: TailscaleState.error,
        errorMessage: e.toString(),
      ));
    }
  }

  void _onLine(String line) {
    if (line.trim().isEmpty) return;
    try {
      final msg = jsonDecode(line) as Map<String, dynamic>;
      switch (msg['type'] as String?) {
        case 'status':
          if (msg['state'] == 'starting') {
            _setStatus(const TailscaleStatus(state: TailscaleState.starting));
          }
          break;
        case 'auth_url':
          final url = msg['url'] as String? ?? '';
          if (url.isNotEmpty) {
            _setStatus(TailscaleStatus(
              state: TailscaleState.needsAuth,
              authUrl: url,
            ));
          }
          break;
        case 'ready':
          final ip = msg['ip'] as String? ?? '';
          final port = (msg['proxyPort'] as num?)?.toInt();
          if (ip.isNotEmpty && port != null && port > 0) {
            _setStatus(TailscaleStatus(
              state: TailscaleState.connected,
              ip: ip,
              proxyPort: port,
            ));
          }
          break;
        case 'error':
          _setStatus(TailscaleStatus(
            state: TailscaleState.error,
            errorMessage: msg['message'] as String? ?? '未知错误',
          ));
          break;
      }
    } catch (_) {}
  }

  String _stateDir() {
    final localAppData = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    return '$localAppData${Platform.pathSeparator}CenShare${Platform.pathSeparator}tsnet';
  }

  void _setStatus(TailscaleStatus next) {
    _status = next;
    if (!_statusController.isClosed) {
      _statusController.add(next);
    }
  }

  Future<void> stop() async {
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        await proc.stdin.close();
      } catch (_) {}
      proc.kill();
    }
  }

  Future<void> dispose() async {
    await stop();
    await _statusController.close();
  }
}
