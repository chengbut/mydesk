import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'update_check.dart';

/// Windows 真自动更新：查 GitHub latest → 自动下载 windows zip
/// （直连不通依次走镜像线路）→ 校验大小与 zip 头 → 写更新脚本，
/// 脚本等本进程退出后备份旧程序、解压覆盖、失败回滚、拉起新版。
/// 配置在 SharedPreferences（AppData），不在程序目录，覆盖不丢
/// 设备 ID / 密码 / 信令密钥。非 Windows 平台不做任何事
/// （iOS 走 SideStore 源更新，安卓走应用内提示下载）。
class WindowsAutoUpdater {
  WindowsAutoUpdater._();

  static bool _running = false;
  static Timer? _timer;

  /// 下载线路：直连优先，失败依次换镜像（与绿果更新下载同思路）。
  static const _mirrors = <String>[
    '',
    'https://gh-proxy.com/',
    'https://ghfast.top/',
  ];

  /// 启动时查一次，之后每 6 小时查一次。发现新版自动下载并应用，
  /// 应用成功会退出本进程由脚本拉起新版；任何失败静默放弃，
  /// 下个周期重试，绝不影响正常使用。[onStatus] 供 UI 显示进度。
  static void start(String currentVersion,
      {void Function(String status)? onStatus}) {
    if (kIsWeb || !Platform.isWindows) return;
    unawaited(_checkOnce(currentVersion, onStatus: onStatus));
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(hours: 6), (_) {
      unawaited(_checkOnce(currentVersion, onStatus: onStatus));
    });
  }

  static Future<void> _checkOnce(String currentVersion,
      {void Function(String status)? onStatus}) async {
    if (_running) return;
    _running = true;
    try {
      final info = await UpdateChecker.check(currentVersion);
      if (info == null) return;
      // 防更新死循环：同一目标版本只应用一次。版本常量若滞后于
      // 实际包版本，更新后仍会误判有新版并反复下载退出重装同版，
      // 标记文件拦住第二次。
      final marker = File(
          '${Directory.systemTemp.path}\\mydesk-update\\applied-version.txt');
      try {
        if (await marker.exists() &&
            (await marker.readAsString()).trim() == info.latestVersion) {
          return;
        }
      } catch (_) {}
      final asset = info.windowsAsset;
      if (asset == null) return;
      onStatus?.call('发现新版本 v${info.latestVersion}，正在自动下载…');
      final zip = await _download(asset);
      if (zip == null) {
        onStatus?.call('新版本 v${info.latestVersion} 下载失败，稍后自动重试');
        return;
      }
      onStatus?.call('新版本 v${info.latestVersion} 已下载，正在自动更新并重启…');
      final launched = await _launchUpdater(zip);
      if (launched) {
        try {
          await marker.parent.create(recursive: true);
          await marker.writeAsString(info.latestVersion);
        } catch (_) {}
        // 给 UI 一点时间显示提示，然后退出，脚本接管替换与重启。
        await Future<void>.delayed(const Duration(seconds: 2));
        exit(0);
      }
      onStatus?.call('自动更新启动失败，请到 GitHub 发布页手动下载');
    } catch (_) {
      // 静默：下个周期重试。
    } finally {
      _running = false;
    }
  }

  /// 依次试各线路下载，校验字节数（Release 给了 size 时）与 PK 头。
  static Future<File?> _download(UpdateAsset asset) async {
    final dir = Directory('${Directory.systemTemp.path}\\mydesk-update');
    await dir.create(recursive: true);
    final target = File('${dir.path}\\${asset.name}');
    for (final mirror in _mirrors) {
      try {
        final ok = await _downloadFrom('$mirror${asset.downloadUrl}', target);
        if (!ok) continue;
        final len = await target.length();
        if (asset.size > 0 && len != asset.size) continue;
        final head = await target.openRead(0, 2).first;
        if (head.length < 2 || head[0] != 0x50 || head[1] != 0x4B) continue;
        return target;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  static Future<bool> _downloadFrom(String url, File target) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set('User-Agent', 'mydesk-auto-update');
      final response = await request.close().timeout(
            const Duration(minutes: 10),
          );
      if (response.statusCode != 200) return false;
      final sink = target.openWrite();
      await response.pipe(sink);
      return true;
    } catch (_) {
      return false;
    } finally {
      client?.close(force: true);
    }
  }

  /// 写 PowerShell 更新脚本并隐藏窗口启动。脚本：等本进程退出 →
  /// 备份程序目录 → 解压到暂存 → 覆盖程序文件 → 拉起新版；
  /// 任一步失败回滚备份并拉起旧版。日志写 temp\mydesk-update\update.log。
  static Future<bool> _launchUpdater(File zip) async {
    try {
      final exe = File(Platform.resolvedExecutable);
      final installDir = exe.parent.path;
      final exeName = exe.uri.pathSegments.last;
      final script = File('${zip.parent.path}\\apply-update.ps1');
      await script.writeAsString(_scriptBody(
        pid: pid,
        zipPath: zip.path,
        installDir: installDir,
        exeName: exeName,
        logPath: '${zip.parent.path}\\update.log',
      ));
      final process = await Process.start(
        'powershell.exe',
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          script.path,
        ],
        mode: ProcessStartMode.detached,
      );
      return process.pid > 0;
    } catch (_) {
      return false;
    }
  }

  static String _ps(String s) => s.replaceAll("'", "''");

  static String _scriptBody({
    required int pid,
    required String zipPath,
    required String installDir,
    required String exeName,
    required String logPath,
  }) {
    return '''
\$ErrorActionPreference = 'Stop'
\$log = '${_ps(logPath)}'
function Log(\$m) { Add-Content -Path \$log -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), \$m) }
\$zip = '${_ps(zipPath)}'
\$install = '${_ps(installDir)}'
\$exeName = '${_ps(exeName)}'
\$parent = Split-Path \$install -Parent
\$backup = Join-Path \$parent 'mydesk-backup'
\$staging = Join-Path \$parent 'mydesk-staging'
try {
  Log "update start, waiting pid $pid"
  for (\$i = 0; \$i -lt 120; \$i++) {
    if (-not (Get-Process -Id $pid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Milliseconds 500
  }
  Start-Sleep -Seconds 1
  if (Test-Path \$backup) { Remove-Item \$backup -Recurse -Force }
  if (Test-Path \$staging) { Remove-Item \$staging -Recurse -Force }
  Copy-Item \$install \$backup -Recurse -Force
  Expand-Archive -Path \$zip -DestinationPath \$staging -Force
  \$src = \$staging
  if (-not (Test-Path (Join-Path \$src \$exeName))) {
    \$sub = Get-ChildItem \$staging -Directory | Select-Object -First 1
    if (\$sub) { \$src = \$sub.FullName }
  }
  if (-not (Test-Path (Join-Path \$src \$exeName))) { throw 'exe not found in zip' }
  Copy-Item (Join-Path \$src '*') \$install -Recurse -Force
  Remove-Item \$staging -Recurse -Force
  Remove-Item \$zip -Force -ErrorAction SilentlyContinue
  Log 'update applied, launching new version'
  Start-Process (Join-Path \$install \$exeName)
} catch {
  Log ("update failed: " + \$_.Exception.Message)
  try {
    if (Test-Path \$backup) {
      Copy-Item (Join-Path \$backup '*') \$install -Recurse -Force
      Log 'rolled back to backup'
    }
  } catch { Log ("rollback failed: " + \$_.Exception.Message) }
  Start-Process (Join-Path \$install \$exeName)
}
''';
  }
}
