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

/// 在线更新服务：优先通过 GitHub Release 静态 manifest（全镜像支持、无限流）检查更新，
/// 兜底直连 GitHub API；支持多镜像加速下载并热替换重启。
class UpdateService {
  static const _manifestUrl =
      'https://github.com/willsoncen/CenShare/releases/latest/download/censhare-windows-version.json';
  static const _latestApiPath =
      'https://api.github.com/repos/willsoncen/CenShare/releases/latest';
  static const _mirrors = [
    '',
    'https://ghfast.top/',
    'https://gh-proxy.com/',
    'https://ghproxy.net/',
  ];
  static const _buildTimeStr =
      String.fromEnvironment('CENSHARE_BUILD_TIME', defaultValue: '');
  static const _commitSha =
      String.fromEnvironment('CENSHARE_COMMIT_SHA', defaultValue: '');

  static DateTime? get currentBuildTime =>
      _buildTimeStr.isEmpty ? null : DateTime.tryParse(_buildTimeStr);

  static String? lastCheckError;

  static Future<UpdateInfo?> checkForUpdate() async {
    lastCheckError = null;

    // 1. 优先拉取 Release 静态版本清单（直连 + 国内镜像均 100% 支持，不触发 GitHub API 60次/小时限流）
    for (final prefix in _mirrors) {
      final url = prefix.isEmpty ? _manifestUrl : '$prefix$_manifestUrl';
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.getUrl(Uri.parse(url));
        req.followRedirects = true;
        req.headers.set('User-Agent', 'CenShare-Windows');
        final resp = await req.close().timeout(const Duration(seconds: 12));
        if (resp.statusCode != 200) {
          lastCheckError = 'HTTP ${resp.statusCode}';
          continue;
        }
        final body = await resp.transform(utf8.decoder).join();
        final json = jsonDecode(body) as Map<String, dynamic>;
        final tagName = json['tagName'] as String? ?? '';
        final remoteSha = json['commitSha'] as String? ?? '';
        final buildTimeStr = json['buildTime'] as String? ?? '';
        final downloadUrl = json['downloadUrl'] as String? ?? '';
        if (downloadUrl.isEmpty) continue;
        final updatedAt =
            DateTime.tryParse(buildTimeStr) ?? DateTime.now().toUtc();
        final builtAt = currentBuildTime;
        final bool hasUpdate;
        if (_commitSha.isNotEmpty && remoteSha.isNotEmpty) {
          // 防降级：只有远端 SHA 不同且远端构建时间不早于本机构建时间才提示更新。
          hasUpdate = remoteSha != _commitSha &&
              (builtAt == null || updatedAt.isAfter(builtAt));
        } else {
          hasUpdate = builtAt == null
              ? true
              : updatedAt.isAfter(builtAt.add(const Duration(minutes: 2)));
        }
        final displayTag =
            remoteSha.isNotEmpty ? '$tagName ($remoteSha)' : tagName;
        return UpdateInfo(
          tagName: displayTag,
          downloadUrl: downloadUrl,
          updatedAt: updatedAt,
          sizeBytes: 0,
          hasUpdate: hasUpdate,
        );
      } catch (e) {
        lastCheckError = e.toString();
      } finally {
        client.close(force: true);
      }
    }

    // 2. 兜底直连 GitHub Releases API（不拼 gh-proxy 镜像前缀，避免 403/404）
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(Uri.parse(_latestApiPath));
      req.headers.set('Accept', 'application/vnd.github+json');
      req.headers.set('User-Agent', 'CenShare-Windows');
      final resp = await req.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        lastCheckError = 'HTTP ${resp.statusCode}';
        return null;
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
          : updatedAt.isAfter(builtAt.add(const Duration(minutes: 2)));
      return UpdateInfo(
        tagName: tagName,
        downloadUrl: downloadUrl,
        updatedAt: updatedAt,
        sizeBytes: sizeBytes,
        hasUpdate: hasUpdate,
      );
    } catch (e) {
      lastCheckError = e.toString();
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static String _psQuote(String value) => "'${value.replaceAll("'", "''")}'";

  /// 下载 CenShare-Windows.zip，解压并用 PowerShell 脚本在退出后覆盖并重启。
  static Future<void> downloadAndInstall(
    String downloadUrl, {
    void Function(double fraction)? onProgress,
    Future<void> Function()? onBeforeExit,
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
        req.followRedirects = true;
        req.headers.set('User-Agent', 'CenShare-Windows');
        final resp = await req.close().timeout(const Duration(seconds: 30));
        if (resp.statusCode != 200) {
          lastErr = 'HTTP ${resp.statusCode}';
          continue;
        }
        final total = resp.contentLength;
        var received = 0;
        final sink = zipFile.openWrite();
        try {
          await for (final chunk
              in resp.timeout(const Duration(seconds: 30))) {
            sink.add(chunk);
            received += chunk.length;
            if (total > 0) {
              onProgress?.call((received / total).clamp(0.0, 1.0));
            }
          }
        } finally {
          await sink.close();
        }
        if (received < 1024 * 100 || (total > 0 && received != total)) {
          lastErr = '下载文件不完整 ($received/$total)';
          if (await zipFile.exists()) await zipFile.delete();
          continue;
        }
        final head = await zipFile.openRead(0, 2).first;
        if (head.length < 2 || head[0] != 0x50 || head[1] != 0x4B) {
          lastErr = '下载的不是有效 ZIP 更新包';
          await zipFile.delete();
          continue;
        }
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
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      'Expand-Archive -Force -LiteralPath ${_psQuote(zipFile.path)} -DestinationPath ${_psQuote(extractDir.path)}',
    ]);
    if (unzipRes.exitCode != 0) {
      throw Exception('解压更新包失败：${unzipRes.stderr}');
    }

    final srcRelease = Directory('${extractDir.path}\\Release');
    final srcPath =
        await srcRelease.exists() ? srcRelease.path : extractDir.path;
    final newExe = File('$srcPath\\censhare.exe');
    if (!await newExe.exists()) {
      throw Exception('更新包结构异常，未找到 censhare.exe');
    }
    final dstDir = File(Platform.resolvedExecutable).parent.path;
    final logFile = '$tempDir\\censhare-update.log';

    // 用 UTF-8 BOM 写 PowerShell 脚本并用 robocopy 覆盖整个目录（避免 Copy-Item 嵌套 data\data 或静默失败）。
    final scriptFile = File('$tempDir\\censhare-apply-update.ps1');
    const scriptBody = '''
param([int]\$AppPid, [string]\$SrcDir, [string]\$DstDir, [string]\$LogFile, [string]\$ZipPath, [string]\$ExtractRoot)
Start-Transcript -Path \$LogFile -Force | Out-Null
\$deadline = (Get-Date).AddSeconds(20)
while ((Get-Process -Id \$AppPid -ErrorAction SilentlyContinue) -and ((Get-Date) -lt \$deadline)) {
  Start-Sleep -Milliseconds 200
}
Get-Process -Name 'censhare-tsnet' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Get-Process -Name 'censhare' -ErrorAction SilentlyContinue | Where-Object { \$_.Id -eq \$AppPid } | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 600
& robocopy \$SrcDir \$DstDir /E /IS /IT /R:10 /W:1 /NP
\$rc = \$LASTEXITCODE
Write-Output "robocopy exit code: \$rc"
Remove-Item -LiteralPath \$ZipPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath \$ExtractRoot -Recurse -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
\$exe = Join-Path \$DstDir 'censhare.exe'
Start-Process -FilePath \$exe -WorkingDirectory \$DstDir
Stop-Transcript | Out-Null
''';
    await scriptFile.writeAsBytes([0xEF, 0xBB, 0xBF, ...utf8.encode(scriptBody)]);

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
        '-LogFile',
        logFile,
        '-ZipPath',
        zipFile.path,
        '-ExtractRoot',
        extractDir.path,
      ],
      mode: ProcessStartMode.detached,
    );
    if (onBeforeExit != null) {
      try {
        await onBeforeExit();
      } catch (_) {}
    }
    await Future.delayed(const Duration(milliseconds: 400));
    exit(0);
  }
}
