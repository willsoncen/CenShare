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

  /// 刚收到文件或剪贴板（3 秒后收起）。
  received,

  /// 一般提示（比如配对成功），2.5 秒后收起。
  info,
}

/// 悬停发送的防误触时间：鼠标在设备上停满这么久才发。
const hoverSendDelay = Duration(milliseconds: 600);

/// 屏幕边缘的灵动岛：深空黑渐变胶囊 + 细高光描边；
/// 拖文件上来丝滑展开为设备卡片，悬停 0.6 秒或松手即发；
/// 同时支持一键发剪贴板与点击胶囊打开完整窗口。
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
  final Future<void> Function(Device device)? onSendClipboard;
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
    this.onSendClipboard,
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
    final activeIds = widget.sendableDevices.map((d) => d.deviceId).toSet();
    _deviceKeys.removeWhere((id, _) => !activeIds.contains(id));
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

  // ---------- 视觉配色 ----------

  Color get _accentColor {
    switch (widget.status) {
      case IslandStatus.success:
        return const Color(0xFF34D399);
      case IslandStatus.failure:
        return const Color(0xFFF87171);
      case IslandStatus.sending:
        return const Color(0xFF60A5FA);
      case IslandStatus.received:
      case IslandStatus.info:
        return const Color(0xFF38BDF8);
      case IslandStatus.dragOver:
      case IslandStatus.staged:
        return const Color(0xFFFBBF24);
      case IslandStatus.idle:
        return widget.sendableDevices.isNotEmpty || widget.relayConnected
            ? const Color(0xFF34D399)
            : const Color(0xFF64748B);
    }
  }

  Color get _borderColor {
    if (widget.status == IslandStatus.dragOver ||
        widget.status == IslandStatus.staged) {
      return const Color(0xFFFBBF24).withValues(alpha: 0.45);
    }
    if (widget.status == IslandStatus.sending) {
      return const Color(0xFF60A5FA).withValues(alpha: 0.5);
    }
    if (widget.status == IslandStatus.success) {
      return const Color(0xFF34D399).withValues(alpha: 0.5);
    }
    if (widget.status == IslandStatus.failure) {
      return const Color(0xFFF87171).withValues(alpha: 0.5);
    }
    if (_pillHovered) {
      return Colors.white.withValues(alpha: 0.24);
    }
    return Colors.white.withValues(alpha: 0.13);
  }

  IconData get _statusIcon {
    switch (widget.status) {
      case IslandStatus.success:
        return Icons.check_rounded;
      case IslandStatus.failure:
        return Icons.close_rounded;
      case IslandStatus.received:
        return Icons.download_done_rounded;
      case IslandStatus.info:
        return Icons.auto_awesome_rounded;
      case IslandStatus.dragOver:
      case IslandStatus.staged:
        return Icons.file_upload_outlined;
      case IslandStatus.sending:
      case IslandStatus.idle:
        return Icons.bolt_rounded;
    }
  }

  String get _pillTitle {
    switch (widget.status) {
      case IslandStatus.dragOver:
        return '松手放入灵动岛';
      case IslandStatus.staged:
        return '已暂存 ${widget.stagedFiles.length} 个文件';
      case IslandStatus.sending:
        return widget.message.isNotEmpty ? widget.message : '正在极速传输…';
      case IslandStatus.success:
        return widget.message.isNotEmpty ? widget.message : '发送成功';
      case IslandStatus.failure:
        return widget.message.isNotEmpty ? widget.message : '发送失败';
      case IslandStatus.received:
      case IslandStatus.info:
        return widget.message.isNotEmpty ? widget.message : 'CenShare';
      case IslandStatus.idle:
        return 'CenShare';
    }
  }

  // ---------- 胶囊 ----------

  Widget _buildStatusBadge() {
    if (widget.status == IslandStatus.sending) {
      return Container(
        width: 24,
        height: 24,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: _accentColor.withValues(alpha: 0.18),
          shape: BoxShape.circle,
        ),
        child: CircularProgressIndicator(
          strokeWidth: 2,
          valueColor: AlwaysStoppedAnimation<Color>(_accentColor),
        ),
      );
    }
    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _accentColor.withValues(alpha: 0.28),
            _accentColor.withValues(alpha: 0.10),
          ],
        ),
        border: Border.all(
          color: _accentColor.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Icon(_statusIcon, color: _accentColor, size: 14),
    );
  }

  Widget _buildPill() {
    final horizontal = widget.position.isHorizontal;
    final onlineCount = widget.sendableDevices.length;
    final content = horizontal
        ? Row(
            children: [
              _buildStatusBadge(),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _pillTitle,
                  style: const TextStyle(
                    color: Color(0xFFF8FAFC),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              if (widget.status == IslandStatus.idle) ...[
                const SizedBox(width: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: onlineCount > 0
                        ? const Color(0xFF10B981).withValues(alpha: 0.16)
                        : Colors.white.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: onlineCount > 0
                          ? const Color(0xFF34D399).withValues(alpha: 0.35)
                          : Colors.white.withValues(alpha: 0.08),
                      width: 0.8,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: onlineCount > 0
                              ? const Color(0xFF34D399)
                              : const Color(0xFF94A3B8),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '$onlineCount 台',
                        style: TextStyle(
                          color: onlineCount > 0
                              ? const Color(0xFFA7F3D0)
                              : const Color(0xFF94A3B8),
                          fontSize: 11,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          )
        : Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _buildStatusBadge(),
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.09),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '$onlineCount',
                  style: const TextStyle(
                    color: Color(0xFFE2E8F0),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          );

    return GestureDetector(
      onTap: widget.onOpenFullWindow,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _pillHovered = true),
        onExit: (_) => setState(() => _pillHovered = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          color: _pillHovered
              ? Colors.white.withValues(alpha: 0.05)
              : Colors.transparent,
          padding: EdgeInsets.symmetric(
            horizontal: horizontal ? 12 : 6,
            vertical: horizontal ? 6 : 12,
          ),
          child: content,
        ),
      ),
    );
  }

  // ---------- 展开面板 ----------

  Widget _buildPanel() {
    final horizontal = widget.position.isHorizontal;
    final children = <Widget>[];

    if (widget.status == IslandStatus.dragOver && widget.stagedFiles.isEmpty) {
      children.add(Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFFFBBF24).withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: const Color(0xFFFBBF24).withValues(alpha: 0.35),
          ),
        ),
        child: const Row(
          children: [
            Icon(Icons.file_upload_outlined,
                color: Color(0xFFFBBF24), size: 16),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                '松开鼠标暂存，或直接拖到下方设备松手即发',
                style: TextStyle(color: Color(0xFFFDE68A), fontSize: 12),
              ),
            ),
          ],
        ),
      ));
    }

    if (widget.stagedFiles.isNotEmpty) {
      children.add(Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
        decoration: BoxDecoration(
          color: const Color(0xFF1A2234),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        ),
        child: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: const Color(0xFF3B82F6).withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(Icons.insert_drive_file_rounded,
                  color: Color(0xFF60A5FA), size: 16),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.stagedFiles.length == 1
                        ? _fileLabel(widget.stagedFiles.first)
                        : '已暂存 ${widget.stagedFiles.length} 个文件',
                    style: const TextStyle(
                      color: Color(0xFFF8FAFC),
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 1),
                  const Text(
                    '悬停或点击下方设备立即发送',
                    style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11),
                  ),
                ],
              ),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: widget.onClearStaged,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text('清空',
                    style: TextStyle(color: Color(0xFFCBD5E1), fontSize: 11)),
              ),
            ),
          ],
        ),
      ));
    }

    if (widget.status == IslandStatus.failure ||
        widget.status == IslandStatus.received ||
        widget.status == IslandStatus.info) {
      final isErr = widget.status == IslandStatus.failure;
      final tone = isErr ? const Color(0xFFF87171) : const Color(0xFF38BDF8);
      children.add(Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: tone.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: tone.withValues(alpha: 0.3)),
          ),
          child: Text(
            widget.message,
            style: TextStyle(color: tone, fontSize: 12),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ));
    }

    children.add(const SizedBox(height: 8));
    if (widget.sendableDevices.isEmpty) {
      children.add(Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            const Expanded(
              child: Text(
                '暂无已配对在线设备',
                style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
              ),
            ),
            TextButton(
              onPressed: widget.onOpenFullWindow,
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFF60A5FA),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('去配对', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ));
    } else {
      for (final d in widget.sendableDevices) {
        children.add(_deviceCard(d));
        children.add(const SizedBox(height: 6));
      }
    }

    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: horizontal && widget.position == IslandPosition.top
              ? BorderSide(color: Colors.white.withValues(alpha: 0.08))
              : BorderSide.none,
          bottom: horizontal && widget.position == IslandPosition.bottom
              ? BorderSide(color: Colors.white.withValues(alpha: 0.08))
              : BorderSide.none,
          left: !horizontal && widget.position == IslandPosition.left
              ? BorderSide(color: Colors.white.withValues(alpha: 0.08))
              : BorderSide.none,
          right: !horizontal && widget.position == IslandPosition.right
              ? BorderSide(color: Colors.white.withValues(alpha: 0.08))
              : BorderSide.none,
        ),
      ),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
        children: children,
      ),
    );
  }

  Color _platformColor(String platform) {
    if (platform == 'android') return const Color(0xFF34D399);
    if (platform == 'harmonyos') return const Color(0xFF38BDF8);
    return const Color(0xFF818CF8);
  }

  IconData _platformIcon(String platform) {
    if (platform == 'windows') return Icons.laptop_windows_rounded;
    if (platform == 'android') return Icons.smartphone_rounded;
    return Icons.phone_android_rounded;
  }

  Widget _deviceCard(Device device) {
    final key = _deviceKeys.putIfAbsent(device.deviceId, () => GlobalKey());
    final hovered = _hoveredDeviceId == device.deviceId;
    final dragHovered = _dragHoveredDeviceId == device.deviceId;
    final active = hovered || dragHovered;
    final canSend = widget.stagedFiles.isNotEmpty &&
        widget.status != IslandStatus.sending;
    final pColor = _platformColor(device.platform);

    return MouseRegion(
      key: key,
      cursor: canSend ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: canSend ? (_) => _onDeviceEnter(device) : null,
      onExit: canSend ? (_) => _onDeviceExit(device) : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        decoration: BoxDecoration(
          color: active
              ? const Color(0xFF1E2E4A)
              : const Color(0xFF151C2B),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: dragHovered
                ? const Color(0xFF60A5FA)
                : active
                    ? const Color(0xFF60A5FA).withValues(alpha: 0.55)
                    : Colors.white.withValues(alpha: 0.07),
            width: dragHovered ? 1.4 : 1,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(11),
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
                              gradient: LinearGradient(
                                colors: [
                                  const Color(0xFF3B82F6)
                                      .withValues(alpha: 0.28),
                                  const Color(0xFF60A5FA)
                                      .withValues(alpha: 0.14),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              InkWell(
                onTap: canSend
                    ? () {
                        _hoverTimer?.cancel();
                        _hoverTimer = null;
                        if (_hoveredDeviceId != null) {
                          setState(() => _hoveredDeviceId = null);
                        }
                        unawaited(widget.onHoverSend(device));
                      }
                    : null,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  child: Row(
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: pColor.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: pColor.withValues(alpha: 0.35),
                            width: 0.8,
                          ),
                        ),
                        child: Icon(_platformIcon(device.platform),
                            color: pColor, size: 18),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              device.deviceName,
                              style: const TextStyle(
                                color: Color(0xFFF8FAFC),
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 1),
                                  decoration: BoxDecoration(
                                    color:
                                        Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    device.bestTier.label,
                                    style: const TextStyle(
                                      color: Color(0xFFCBD5E1),
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ),
                                if (device.model.isNotEmpty) ...[
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: Text(
                                      device.model,
                                      style: const TextStyle(
                                        color: Color(0xFF94A3B8),
                                        fontSize: 11,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (dragHovered)
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: const Color(0xFF3B82F6),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Text(
                            '松手即发',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600),
                          ),
                        )
                      else if (hovered)
                        const Text(
                          '发送中…',
                          style: TextStyle(
                              color: Color(0xFF93C5FD),
                              fontSize: 11,
                              fontWeight: FontWeight.w600),
                        )
                      else if (!canSend && widget.onSendClipboard != null)
                        IconButton(
                          tooltip: '发送剪贴板',
                          iconSize: 17,
                          padding: const EdgeInsets.all(4),
                          constraints: const BoxConstraints(),
                          color: const Color(0xFF94A3B8),
                          onPressed: () =>
                              unawaited(widget.onSendClipboard!(device)),
                          icon: const Icon(Icons.content_paste_go_rounded),
                        )
                      else
                        const Icon(Icons.arrow_forward_ios_rounded,
                            color: Color(0xFF64748B), size: 13),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _fileLabel(File file) {
    final name = file.path.split(Platform.pathSeparator).last;
    int size = 0;
    try {
      if (file.existsSync()) size = file.lengthSync();
    } catch (_) {}
    return '$name · ${formatFileSize(size)}';
  }

  // ---------- 整体 ----------

  @override
  Widget build(BuildContext context) {
    final horizontal = widget.position.isHorizontal;
    final pillFirst = widget.position == IslandPosition.top ||
        widget.position == IslandPosition.left;
    final radius = _expanded ? 18.0 : (horizontal ? 22.0 : 23.0);
    final children = <Widget>[
      SizedBox(
        width: horizontal ? double.infinity : 46,
        height: horizontal ? 44 : double.infinity,
        child: _buildPill(),
      ),
      if (_expanded) Expanded(child: _buildPanel()),
    ];
    return Material(
      color: Colors.transparent,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF0C1018), Color(0xFF131A29)],
          ),
          border: Border.all(color: _borderColor, width: 1),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(radius - 1),
          child: Flex(
            direction: horizontal ? Axis.vertical : Axis.horizontal,
            children: pillFirst ? children : children.reversed.toList(),
          ),
        ),
      ),
    );
  }
}
