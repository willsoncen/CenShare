import 'dart:async';
import 'dart:convert';
import 'dart:io';

class UpdateInfo {
  final String tagName;
  final String downloadUrl;
  final DateTime updatedAt;
  final int sizeBytes;
  final bool hasUpdate;

  const UpdateInfo({
    required this.tagName,
    required this.downloadUrl,
    required this.updatedAt,
    required this.sizeBytes,
    required this.hasUpdate,
  });
}

/// 在线更新服务：检查 GitHub Releases 最新版本，下载并热替换重启。
class UpdateService {
  static const _latestApiPath =
      'https://api.github.com/repos/willsoncen/CenShare/releases/latest';
  static const _mirrors = [
    '',
    'https://gh-proxy.com/',
    'https://ghfast.top/',
  ];
  static const _buildTimeStr =
      String.fromEnvironment('CENSHARE_BUILD_TIME', defaultValue: '');

  static DateTime? get currentBuildTime =>
      _buildTimeStr.isEmpty ? null : DateTime.tryParse(_buildTimeStr);

  static String? lastCheckError;

  static Future<UpdateInfo?> checkForUpdate() async {
    lastCheckError = null;
    for (final prefix in _mirrors) {
      final url = prefix.isEmpty ? _latestApiPath : '$prefix$_latestApiPath';
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('Accept', 'application/vnd.github+json');
        req.headers.set('User-Agent', 'CenShare-Windows');
        final resp = await req.close().timeout(const Duration(seconds: 12));
        if (resp.statusCode != 200) {
          lastCheckError = 'HTTP ${resp.statusCode}';
          continue;
        }
        final body = await resp.transform(utf8.decoder).join();
        final json = jsonDecode(body) as Map<String, dynamic>;
        final tagName = json['tag_name'] as String? ?? '';
        final assets = (json['assets'] as List? ?? const []).whereType<Map>();
        Map? winAsset;
        for (final a in assets) {
          if (a['name'] == 'CenShare-Windows.zip') {
            winAsset = a;
            break;
          }
        }
        if (winAsset == null) {
          lastCheckError = 'Release 中未找到 CenShare-Windows.zip';
          return null;
        }
        final downloadUrl = winAsset['browser_download_url'] as String? ?? '';
        final updatedAtStr = winAsset['updated_at'] as String? ?? '';
        final updatedAt =
            DateTime.tryParse(updatedAtStr) ?? DateTime.now().toUtc();
        final sizeBytes = (winAsset['size'] as num?)?.toInt() ?? 0;
        if (downloadUrl.isEmpty) {
          lastCheckError = '下载地址为空';
          return null;
        }

        final builtAt = currentBuildTime;
        final hasUpdate = builtAt == null
            ? true
            : updatedAt.isAfter(builtAt.add(const Duration(minutes: 5)));
        return UpdateInfo(
          tagName: tagName,
          downloadUrl: downloadUrl,
          updatedAt: updatedAt,
          sizeBytes: sizeBytes,
          hasUpdate: hasUpdate,
        );
      } catch (e) {
        lastCheckError = e.toString();
      } finally {
        client.close(force: true);
      }
    }
    return null;
  }

  /// 下载 CenShare-Windows.zip，解压并用 PowerShell 脚本在退出后覆盖并重启。
  static Future<void> downloadAndInstall(
    String downloadUrl, {
    void Function(double fraction)? onProgress,
  }) async {
    final tempDir = Directory.systemTemp.path;
    final zipFile = File('$tempDir\\censhare-update.zip');
    final extractDir = Directory('$tempDir\\censhare-update-extract');
    if (await zipFile.exists()) await zipFile.delete();
    if (await extractDir.exists()) await extractDir.delete(recursive: true);

    Object? lastErr;
    var downloaded = false;
    for (final prefix in _mirrors) {
      final url = prefix.isEmpty ? downloadUrl : '$prefix$downloadUrl';
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 10);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.headers.set('User-Agent', 'CenShare-Windows');
        final resp = await req.close().timeout(const Duration(minutes: 5));
        if (resp.statusCode != 200) {
          lastErr = 'HTTP ${resp.statusCode}';
          continue;
        }
        final total = resp.contentLength;
        var received = 0;
        final sink = zipFile.openWrite();
        await for (final chunk in resp) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) {
            onProgress?.call((received / total).clamp(0.0, 1.0));
          }
        }
        await sink.close();
        downloaded = true;
        break;
      } catch (e) {
        lastErr = e;
        if (await zipFile.exists()) await zipFile.delete();
      } finally {
        client.close(force: true);
      }
    }
    if (!downloaded) {
      throw Exception('下载失败：$lastErr');
    }

    final unzipRes = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      'Expand-Archive -Force -Path "${zipFile.path}" -DestinationPath "${extractDir.path}"',
    ]);
    if (unzipRes.exitCode != 0) {
      throw Exception('解压更新包失败：${unzipRes.stderr}');
    }

    final srcRelease = Directory('${extractDir.path}\\Release');
    final srcPath =
        await srcRelease.exists() ? srcRelease.path : extractDir.path;
    final dstDir = File(Platform.resolvedExecutable).parent.path;

    final scriptFile = File('$tempDir\\censhare-apply-update.ps1');
    await scriptFile.writeAsString('''
param([int]\$AppPid, [string]\$SrcDir, [string]\$DstDir)
\$deadline = (Get-Date).AddSeconds(15)
while ((Get-Process -Id \$AppPid -ErrorAction SilentlyContinue) -and ((Get-Date) -lt \$deadline)) {
  Start-Sleep -Milliseconds 200
}
Get-Process -Name 'censhare-tsnet' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 500
for (\$i = 0; \$i -lt 5; \$i++) {
  try {
    Copy-Item -Path (Join-Path \$SrcDir '*') -Destination \$DstDir -Recurse -Force -ErrorAction Stop
    break
  } catch {
    Start-Sleep -Milliseconds 500
  }
}
Start-Process -FilePath (Join-Path \$DstDir 'censhare.exe')
''');

    await Process.start(
      'powershell',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        scriptFile.path,
        '-AppPid',
        '$pid',
        '-SrcDir',
        srcPath,
        '-DstDir',
        dstDir,
      ],
      mode: ProcessStartMode.detached,
    );
    exit(0);
  }
}
