import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// 浮岛位置：屏幕四边的中间（设置里可调，默认上边）。
enum IslandPosition { top, bottom, left, right }

extension IslandPositionLabel on IslandPosition {
  String get label {
    switch (this) {
      case IslandPosition.top:
        return '上边中间';
      case IslandPosition.bottom:
        return '下边中间';
      case IslandPosition.left:
        return '左边中间';
      case IslandPosition.right:
        return '右边中间';
    }
  }

  /// 是否横向胶囊（上/下边）；竖向（左/右边）胶囊是竖的。
  bool get isHorizontal =>
      this == IslandPosition.top || this == IslandPosition.bottom;
}

/// 原生拖拽事件（runner 里 island_bridge.cpp 的 IDropTarget 经
/// MethodChannel 发过来）。
enum DropEventKind { enter, over, leave, drop }

class DropEvent {
  final DropEventKind kind;

  /// drop 时的文件绝对路径（enter/over/leave 时为空）。
  final List<String> paths;

  /// 拖拽或松手时的窗口逻辑坐标（over/drop 时有效）。
  final double? x;
  final double? y;

  const DropEvent(this.kind, [this.paths = const [], this.x, this.y]);
}

/// 与 runner 原生岛桥（windows/runner/island_bridge.cpp）的通信：
/// 窗口模式切换（浮岛/完整窗口）+ 文件拖拽事件。
/// 没有引入任何插件（desktop_drop / window_manager 之前因为 C++
/// 编译问题被移除，这里全部走 MethodChannel + runner 原生代码）。
/// 原生桥不存在时（比如被用户手动删掉），调用返回 false，不崩溃。
class WindowBridge {
  static const MethodChannel _channel = MethodChannel('censhare/island');

  final _dropController = StreamController<DropEvent>.broadcast();
  final _trayController = StreamController<String>.broadcast();

  /// 文件拖拽事件流：enter / over / leave / drop。
  Stream<DropEvent> get dropEvents => _dropController.stream;

  /// 任务栏托盘菜单事件：openFull / toggleIsland。
  Stream<String> get trayEvents => _trayController.stream;

  WindowBridge() {
    _channel.setMethodCallHandler(_handleCall);
  }

  Future<dynamic> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'onTrayOpenFull':
        _trayController.add('openFull');
        break;
      case 'onTrayToggleIsland':
        _trayController.add('toggleIsland');
        break;
      case 'onDragEnter':
        _dropController.add(const DropEvent(DropEventKind.enter));
        break;
      case 'onDragOver':
        final args = call.arguments as Map? ?? {};
        _dropController.add(DropEvent(
          DropEventKind.over,
          const [],
          (args['x'] as num?)?.toDouble(),
          (args['y'] as num?)?.toDouble(),
        ));
        break;
      case 'onDragLeave':
        _dropController.add(const DropEvent(DropEventKind.leave));
        break;
      case 'onDrop':
        final args = call.arguments as Map? ?? {};
        final raw = args['paths'] as List? ?? const [];
        _dropController.add(DropEvent(
          DropEventKind.drop,
          raw.map((e) => e.toString()).toList(),
          (args['x'] as num?)?.toDouble(),
          (args['y'] as num?)?.toDouble(),
        ));
        break;
    }
    return null;
  }

  Future<bool> _invoke(String method, Map<String, Object> args) async {
    if (!Platform.isWindows) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(method, args);
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 切到浮岛模式：无边框置顶小窗口，贴在指定边缘。
  /// 宽高是逻辑像素，原生层按窗口 DPI 换算。
  Future<bool> setIslandMode(IslandPosition position,
          {required int width,
          required int height,
          required int cornerRadius}) =>
      _invoke('setIslandMode', {
        'position': position.name,
        'width': width,
        'height': height,
        'cornerRadius': cornerRadius,
      });

  /// 切回完整窗口：恢复标题栏，居中显示。
  Future<bool> setFullMode({required int width, required int height}) =>
      _invoke('setFullMode', {'width': width, 'height': height});

  /// 只改浮岛几何（位置/大小/圆角），不改模式：展开/收起面板时用。
  Future<bool> setIslandGeometry(IslandPosition position,
          {required int width,
          required int height,
          required int cornerRadius}) =>
      _invoke('setIslandGeometry', {
        'position': position.name,
        'width': width,
        'height': height,
        'cornerRadius': cornerRadius,
      });

  /// 从托盘隐藏或最小化状态恢复窗口到前台（完整模式下弹框前必须调用）。
  Future<bool> showWindow() => _invoke('showWindow', const {});

  /// 通知原生层清理托盘图标并正常退出进程（在线更新重启前调用）。
  Future<bool> exitApp() => _invoke('exitApp', const {});

  void dispose() {
    _channel.setMethodCallHandler(null);
    unawaited(_dropController.close());
    unawaited(_trayController.close());
  }
}

/// 文件大小格式化（浮岛文件条、接收弹框共用）。
String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}
