import 'dart:convert';
import 'dart:io';

/// 本地传输历史：只存在本机，不上传（协议：Relay 不存历史）。
class HistoryEntry {
  final String transferId;
  final String fileName;
  final int fileSize;
  final String peerName;
  final String direction; // 'send' | 'receive'
  final String tier; // 'lan' | 'tailscale' | 'relay'
  final bool ok;
  final DateTime time;

  /// 接收时文件实际保存的完整路径（发送时为空）。
  /// 之前没有这个字段，收到文件后用户不知道存哪了。
  final String savedPath;

  const HistoryEntry({
    required this.transferId,
    required this.fileName,
    required this.fileSize,
    required this.peerName,
    required this.direction,
    required this.tier,
    required this.ok,
    required this.time,
    this.savedPath = '',
  });

  Map<String, dynamic> toJson() => {
        'transferId': transferId,
        'fileName': fileName,
        'fileSize': fileSize,
        'peerName': peerName,
        'direction': direction,
        'tier': tier,
        'ok': ok,
        'timeMs': time.millisecondsSinceEpoch,
        'savedPath': savedPath,
      };

  factory HistoryEntry.fromJson(Map<String, dynamic> json) => HistoryEntry(
        transferId: json['transferId'] as String? ?? '',
        fileName: json['fileName'] as String? ?? '',
        fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
        peerName: json['peerName'] as String? ?? '',
        direction: json['direction'] as String? ?? 'send',
        tier: json['tier'] as String? ?? 'relay',
        ok: json['ok'] as bool? ?? false,
        time: DateTime.fromMillisecondsSinceEpoch(
            (json['timeMs'] as num?)?.toInt() ?? 0),
        savedPath: json['savedPath'] as String? ?? '',
      );

  String get tierLabel {
    switch (tier) {
      case 'lan':
        return '局域网';
      case 'tailscale':
        return 'Tailscale';
      default:
        return '中转';
    }
  }
}

class HistoryService {
  final File _file;
  Future<void> _writeQueue = Future.value();

  HistoryService(this._file);

  static Future<HistoryService> load() async {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    final baseDir = (localAppData != null && localAppData.isNotEmpty)
        ? localAppData
        : '${Platform.environment['USERPROFILE'] ?? r'C:\Users\Public'}\\AppData\\Local';
    final dir = Directory('$baseDir\\CenShare');
    await dir.create(recursive: true);
    return HistoryService(File('${dir.path}\\history.json'));
  }

  Future<List<HistoryEntry>> readAll() async {
    if (!await _file.exists()) return [];
    try {
      final list = jsonDecode(await _file.readAsString()) as List;
      return list
          .whereType<Map>()
          .map((m) => HistoryEntry.fromJson(Map<String, dynamic>.from(m)))
          .toList()
        ..sort((a, b) => b.time.compareTo(a.time));
    } catch (_) {
      return [];
    }
  }

  Future<void> add(HistoryEntry entry) {
    final next = _writeQueue.then((_) async {
      final all = await readAll()..insert(0, entry);
      // 只保留最近 200 条。
      final trimmed = all.take(200).toList();
      await _file.writeAsString(
          jsonEncode(trimmed.map((e) => e.toJson()).toList()));
    });
    _writeQueue = next.catchError((_) {});
    return next;
  }
}
