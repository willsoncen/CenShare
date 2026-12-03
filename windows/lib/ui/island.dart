import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/device.dart';
import '../native/window_bridge.dart';

/// 浮岛状态：决定胶囊显示什么。
enum IslandStatus {
  /// 平时：小胶囊。
  idle,

  /// 有文件正拖在浮岛上（还没松开）。
  dragOver,

  /// 文件已暂存，等选设备（悬停发送）。
  staged,

  /// 发送中。
  sending,

  /// 发送成功（2 秒后自动收起）。
  success,

  /// 发送失败（3 秒后回到暂存态，可再悬停一台设备重试）。
  failure,

  /// 刚收到文件（3 秒后收起）。
  received,

  /// 一般提示（比如配对成功），2.5 秒后收起。
  info,
}

/// 悬停发送的防误触时间：鼠标在设备上停满这么久才发。
const hoverSendDelay = Duration(milliseconds: 600);

/// 屏幕边缘的浮岛：平时是一个小胶囊，拖文件上来就展开成设备列表，
/// 鼠标悬停在设备上满 0.6 秒就把暂存的文件发过去；点一下胶囊打开
/// 完整窗口。窗口本身的大小/位置由 shell 通过 WindowBridge 同步。
class IslandView extends StatefulWidget {
  final IslandPosition position;
  final bool relayConnected;
  final List<Device> sendableDevices;
  final List<File> stagedFiles;
  final IslandStatus status;
  final String message;
  final Offset? dragPosition;
  final ValueChanged<Device?>? onDragTargetChanged;
  final VoidCallback onOpenFullWindow;
  final Future<void> Function(Device device) onHoverSend;
  final VoidCallback onClearStaged;
  final void Function(File file) onRemoveStagedFile;

  const IslandView({
    super.key,
    required this.position,
    required this.relayConnected,
    required this.sendableDevices,
    required this.stagedFiles,
    required this.status,
    required this.message,
    this.dragPosition,
    this.onDragTargetChanged,
    required this.onOpenFullWindow,
    required this.onHoverSend,
    required this.onClearStaged,
    required this.onRemoveStagedFile,
  });

  @override
  State<IslandView> createState() => IslandViewState();
}

class IslandViewState extends State<IslandView> {
  bool _pillHovered = false;
  String? _hoveredDeviceId;
  String? _dragHoveredDeviceId;
  Timer? _hoverTimer;
  final Map<String, GlobalKey> _deviceKeys = {};

  bool get _expanded =>
      widget.status == IslandStatus.dragOver ||
      widget.status == IslandStatus.staged ||
      widget.status == IslandStatus.sending ||
      widget.status == IslandStatus.success ||
      widget.status == IslandStatus.failure ||
      widget.status == IslandStatus.received ||
      widget.status == IslandStatus.info;

  @override
  void didUpdateWidget(covariant IslandView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dragPosition != oldWidget.dragPosition) {
      _updateDragTarget(widget.dragPosition);
    }
  }

  Device? hitTestDevice(Offset pos) {
    if (!_expanded) return null;
    for (final d in widget.sendableDevices) {
      final key = _deviceKeys[d.deviceId];
      final ctx = key?.currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final topLeft = box.localToGlobal(Offset.zero);
      final rect = topLeft & box.size;
      if (rect.contains(pos)) {
        return d;
      }
    }
    return null;
  }

  void _updateDragTarget(Offset? pos) {
    final hitDevice = pos == null ? null : hitTestDevice(pos);
    final hitId = hitDevice?.deviceId;
    if (hitId != _dragHoveredDeviceId) {
      setState(() => _dragHoveredDeviceId = hitId);
      widget.onDragTargetChanged?.call(hitDevice);
    }
  }

  @override
  void dispose() {
    _hoverTimer?.cancel();
    super.dispose();
  }

  // ---------- 悬停发送 ----------

  void _onDeviceEnter(Device device) {
    if (widget.status == IslandStatus.sending || _hoverTimer != null) return;
    if (widget.stagedFiles.isEmpty) return;
    setState(() => _hoveredDeviceId = device.deviceId);
    _hoverTimer = Timer(hoverSendDelay, () {
      _hoverTimer = null;
      if (!mounted) return;
      final id = _hoveredDeviceId;
      setState(() => _hoveredDeviceId = null);
      if (id == device.deviceId) {
        unawaited(widget.onHoverSend(device));
      }
    });
  }

  void _onDeviceExit(Device device) {
    _hoverTimer?.cancel();
    _hoverTimer = null;
    if (_hoveredDeviceId == device.deviceId) {
      setState(() => _hoveredDeviceId = null);
    }
  }

  // ---------- 胶囊 ----------

  Color get _statusColor {
    switch (widget.status) {
      case IslandStatus.success:
        return Colors.green;
      case IslandStatus.failure:
        return Colors.red;
      case IslandStatus.sending:
        return Colors.blue;
      case IslandStatus.received:
      case IslandStatus.info:
        return Colors.lightBlue;
      case IslandStatus.dragOver:
      case IslandStatus.staged:
        return Colors.orange;
      case IslandStatus.idle:
        return widget.relayConnected ? Colors.green : Colors.grey;
    }
  }

  String get _pillText {
    switch (widget.status) {
      case IslandStatus.dragOver:
        return '松开鼠标，暂存文件';
      case IslandStatus.staged:
        return '待发送 ${widget.stagedFiles.length} 个文件';
      case IslandStatus.sending:
        return widget.message.isNotEmpty ? widget.message : '正在发送…';
      case IslandStatus.success:
        return widget.message.isNotEmpty ? widget.message : '发送成功';
      case IslandStatus.failure:
        return widget.message.isNotEmpty ? widget.message : '发送失败';
      case IslandStatus.received:
      case IslandStatus.info:
        return widget.message.isNotEmpty ? widget.message : 'CenShare';
      case IslandStatus.idle:
        return 'CenShare · ${widget.sendableDevices.length} 台设备';
    }
  }

  Widget _buildPill() {
    final horizontal = widget.position.isHorizontal;
    final content = horizontal
        ? Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: _statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              if (widget.status == IslandStatus.sending)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (widget.status == IslandStatus.sending)
                const SizedBox(width: 8),
              Flexible(
                child: Text(
                  _pillText,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
            ],
          )
        : Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: _statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(height: 8),
              const Icon(Icons.share, color: Colors.white, size: 16),
              const SizedBox(height: 4),
              Text(
                '${widget.sendableDevices.length}',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ],
          );
    return GestureDetector(
      onTap: widget.onOpenFullWindow,
      child: MouseRegion(
        onEnter: (_) => setState(() => _pillHovered = true),
        onExit: (_) => setState(() => _pillHovered = false),
        child: Container(
          color: _pillHovered ? const Color(0xFF2E2E2E) : Colors.transparent,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: content,
        ),
      ),
    );
  }

  // ---------- 展开面板 ----------

  Widget _buildPanel() {
    // 整个面板是一个 ListView：内容比窗口高时可以滚动，不会溢出报错。
    final horizontal = widget.position.isHorizontal;
    final children = <Widget>[];
    if (widget.status == IslandStatus.dragOver && widget.stagedFiles.isEmpty) {
      children.add(const Text(
        '松开鼠标，把文件暂存到这里',
        style: TextStyle(color: Colors.orange, fontSize: 13),
      ));
    }
    if (widget.stagedFiles.isNotEmpty) {
      children.add(Row(
        children: [
          const Icon(Icons.attach_file, color: Colors.white70, size: 14),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              widget.stagedFiles.length == 1
                  ? _fileLabel(widget.stagedFiles.first)
                  : '${widget.stagedFiles.length} 个文件',
              style: const TextStyle(color: Colors.white, fontSize: 13),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          InkWell(
            onTap: widget.onClearStaged,
            child: const Text('清空',
                style: TextStyle(color: Colors.white54, fontSize: 12)),
          ),
        ],
      ));
      children.add(const SizedBox(height: 4));
      children.add(const Text(
        '鼠标悬停在设备上 0.6 秒就发过去',
        style: TextStyle(color: Colors.white54, fontSize: 12),
      ));
    }
    if (widget.status == IslandStatus.sending) {
      children.add(const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 8),
            Text('正在发送…', style: TextStyle(color: Colors.white)),
          ],
        ),
      ));
    }
    if (widget.status == IslandStatus.failure) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          widget.message,
          style: const TextStyle(color: Colors.redAccent, fontSize: 13),
        ),
      ));
    }
    if (widget.status == IslandStatus.received ||
        widget.status == IslandStatus.info) {
      children.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          widget.message,
          style: const TextStyle(color: Colors.lightBlue, fontSize: 13),
        ),
      ));
    }
    children.add(const SizedBox(height: 6));
    if (widget.sendableDevices.isEmpty) {
      children.add(const Text('没有可发送的设备',
          style: TextStyle(color: Colors.white70, fontSize: 13)));
      children.add(const SizedBox(height: 6));
      children.add(FilledButton(
        onPressed: widget.onOpenFullWindow,
        child: const Text('打开完整窗口去配对'),
      ));
    } else {
      children.addAll(
          widget.sendableDevices.map((d) => _deviceRow(d)));
    }
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: horizontal && widget.position == IslandPosition.top
              ? const BorderSide(color: Color(0xFF3A3A3A))
              : BorderSide.none,
          bottom: horizontal && widget.position == IslandPosition.bottom
              ? const BorderSide(color: Color(0xFF3A3A3A))
              : BorderSide.none,
          left: !horizontal && widget.position == IslandPosition.left
              ? const BorderSide(color: Color(0xFF3A3A3A))
              : BorderSide.none,
          right: !horizontal && widget.position == IslandPosition.right
              ? const BorderSide(color: Color(0xFF3A3A3A))
              : BorderSide.none,
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        children: children,
      ),
    );
  }

  Widget _deviceRow(Device device) {
    final key = _deviceKeys.putIfAbsent(device.deviceId, () => GlobalKey());
    final hovered = _hoveredDeviceId == device.deviceId;
    final dragHovered = _dragHoveredDeviceId == device.deviceId;
    final active = hovered || dragHovered;
    final canSend = widget.stagedFiles.isNotEmpty &&
        widget.status != IslandStatus.sending;
    return MouseRegion(
      key: key,
      onEnter: canSend ? (_) => _onDeviceEnter(device) : null,
      onExit: canSend ? (_) => _onDeviceExit(device) : null,
      child: Container(
        decoration: BoxDecoration(
          color: active ? const Color(0xFF24344A) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: dragHovered
              ? Border.all(color: Colors.blueAccent, width: 1.5)
              : null,
        ),
        child: Stack(
          children: [
            if (hovered)
              Positioned.fill(
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(begin: 0, end: 1),
                  duration: hoverSendDelay,
                  builder: (context, value, child) {
                    return Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: value,
                        child: Container(
                          decoration: BoxDecoration(
                            color: Colors.blue.withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ListTile(
              dense: true,
              onTap: canSend ? () => unawaited(widget.onHoverSend(device)) : null,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              leading: Icon(
                device.platform == 'windows'
                    ? Icons.computer
                    : device.platform == 'android'
                        ? Icons.smartphone
                        : Icons.tablet,
                color: Colors.white,
                size: 20,
              ),
              title: Text(
                device.deviceName,
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
              subtitle: Text(
                '${device.model} · ${device.bestTier.label}',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: dragHovered
                  ? const Text('松手即发',
                      style: TextStyle(
                          color: Colors.lightBlueAccent, fontSize: 12))
                  : hovered
                      ? const Text('即将发送',
                          style: TextStyle(color: Colors.white, fontSize: 12))
                      : const Icon(Icons.chevron_right,
                          color: Colors.white38, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  static String _fileLabel(File file) {
    final name = file.path.split(Platform.pathSeparator).last;
    final size = file.existsSync() ? file.lengthSync() : 0;
    return '$name（${formatFileSize(size)}）';
  }

  // ---------- 整体 ----------

  @override
  Widget build(BuildContext context) {
    final horizontal = widget.position.isHorizontal;
    final pillFirst = widget.position == IslandPosition.top ||
        widget.position == IslandPosition.left;
    final children = <Widget>[
      SizedBox(
        width: horizontal ? double.infinity : 48,
        height: horizontal ? 48 : double.infinity,
        child: _buildPill(),
      ),
      if (_expanded) Expanded(child: _buildPanel()),
    ];
    return Material(
      color: const Color(0xFF1E1E1E),
      child: Flex(
        direction: horizontal ? Axis.vertical : Axis.horizontal,
        children: pillFirst ? children : children.reversed.toList(),
      ),
    );
  }
}
