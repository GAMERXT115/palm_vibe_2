import 'platform_env.dart';
import 'dart:async';
import 'dart:convert';
import 'io_compat.dart';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'player.dart' show DropBubble;
import 'widgets.dart';

class AppUpdateService extends ChangeNotifier {
  AppUpdateService._();
  static final AppUpdateService instance = AppUpdateService._();

  static const String _baseUrl = 'https://netlify.app';
  static const Color _accent = Color(0xFFE040FB);

  String currentVersion = '';
  String? latestVersion;
  String? filename;
  int totalBytes = 0;
  int downloadedBytes = 0;
  double speedBytesPerSec = 0;

  bool promptVisible = false;
  bool downloading = false;
  bool paused = false;
  bool readyToInstall = false;
  String? _savedInstallerPath;
  bool _dismissedThisSession = false;
  Timer? _pollTimer;
  HttpClient? _activeClient;

  double get progress =>
      totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;

  bool get hasUpdate =>
      latestVersion != null &&
      latestVersion!.isNotEmpty &&
      filename != null &&
      filename!.isNotEmpty;

  void showPrompt() {
    if (!hasUpdate) return;
    _dismissedThisSession = false;
    promptVisible = true;
    notifyListeners();
  }

  void start() {
    if (!PlatformEnv.isDesktop) return;
    if (_pollTimer != null) return;
    unawaited(checkNow());
    _pollTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => unawaited(checkNow()),
    );
  }

  static int _compareVersions(String a, String b) {
    final pa = a
        .split('+')[0]
        .split('.')
        .map((s) => int.tryParse(s.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final pb = b
        .split('+')[0]
        .split('.')
        .map((s) => int.tryParse(s.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0)
        .toList();
    final len = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < len; i++) {
      final va = i < pa.length ? pa[i] : 0;
      final vb = i < pb.length ? pb[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }
    return 0;
  }

  Future<void> _ensureCurrentVersion() async {
    if (currentVersion.isNotEmpty) return;
    try {
      final info = await PackageInfo.fromPlatform();
      currentVersion = info.version.trim();
    } catch (_) {
      currentVersion = '1.0.6';
    }
  }

  Future<void> checkNow() async {
    if (!PlatformEnv.isDesktop) return;
    if (downloading || paused || readyToInstall) return;
    try {
      await _ensureCurrentVersion();
      final uri = Uri.parse(
        '$_baseUrl/version.json?t=${DateTime.now().millisecondsSinceEpoch}',
      );
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
      try {
        final req = await client.getUrl(uri);
        req.headers.set('Cache-Control', 'no-cache');
        final res = await req.close().timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) return;
        final raw = await res.transform(utf8.decoder).join();
        final cleaned = raw.replaceFirst('\uFEFF', '').trim();
        final data = jsonDecode(cleaned);
        if (data is! Map) return;

        final ver = '${data['version'] ?? ''}'.trim();
        final file = '${data['filename'] ?? ''}'.trim();
        if (ver.isEmpty || file.isEmpty) return;

        if (_compareVersions(ver, currentVersion) > 0) {
          final isNewerThanDismissed = latestVersion != ver;
          latestVersion = ver;
          filename = file;
          if (!_dismissedThisSession || isNewerThanDismissed) {
            _dismissedThisSession = false;
            promptVisible = true;
            notifyListeners();
          }
        }
      } finally {
        client.close(force: true);
      }
    } catch (_) {}
  }

  void deferUpdate() {
    _dismissedThisSession = true;
    promptVisible = false;
    notifyListeners();
  }

  void togglePause() {
    if (readyToInstall) return;
    if (downloading) {
      downloading = false;
      paused = true;
      speedBytesPerSec = 0;
      try {
        _activeClient?.close(force: true);
      } catch (_) {}
      _activeClient = null;
      notifyListeners();
    } else if (paused) {
      unawaited(startDownload());
    }
  }

  bool _closing = false;

  Future<void> cancelDownload() async {
    if (_closing) return;
    _closing = true;
    final wasReady = readyToInstall;
    final wasDownloading = downloading;
    final wasPaused = paused;
    downloading = false;
    if (!wasReady && (wasDownloading || wasPaused)) {
      paused = true;
    }
    speedBytesPerSec = 0;
    _dismissedThisSession = true;
    promptVisible = false;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
    notifyListeners();

    final file = filename;
    if (file != null) {
      try {
        final tmpDir = await getTemporaryDirectory();
        final safeName = file.split(RegExp(r'[\\/]')).last;
        final partFile = File(
            '${tmpDir.path}${Platform.pathSeparator}$safeName.part');
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
    }

    await Future<void>.delayed(const Duration(milliseconds: 950));
    if (!promptVisible) {
      paused = false;
      readyToInstall = false;
      downloadedBytes = 0;
      totalBytes = 0;
    }
    _closing = false;
  }

  Future<void> startDownload() async {
    final file = filename;
    final ver = latestVersion;
    if (downloading || readyToInstall || file == null || ver == null) return;

    await _ensureCurrentVersion();
    final resuming = paused;
    downloading = true;
    paused = false;
    readyToInstall = false;
    if (!resuming) {
      downloadedBytes = 0;
      totalBytes = 0;
    }
    speedBytesPerSec = 0;
    notifyListeners();

    final tmpDir = await getTemporaryDirectory();
    final safeName = file.split(RegExp(r'[\\/]')).last;
    final finalFile = File('${tmpDir.path}${Platform.pathSeparator}$safeName');
    final partFile = File('${finalFile.path}.part');

    if (!resuming) {
      try {
        if (await finalFile.exists()) await finalFile.delete();
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
    }

    final url = Uri.parse('$_baseUrl/${Uri.encodeComponent(safeName)}');
    var backoffMs = 500;

    while (downloading && !readyToInstall) {
      HttpClient? client;
      IOSink? sink;
      try {
        final existing = await partFile.exists() ? await partFile.length() : 0;
        downloadedBytes = existing;
        notifyListeners();

        client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
        _activeClient = client;
        final req = await client.getUrl(url);
        req.headers.set('Accept-Encoding', 'identity');
        if (existing > 0) {
          req.headers.set('Range', 'bytes=$existing-');
        }
        final res = await req.close().timeout(const Duration(seconds: 30));

        if (res.statusCode == 416) {
          final cr = res.headers.value('content-range') ?? '';
          final match = RegExp(r'/(\d+)$').firstMatch(cr);
          final serverTotal = match != null ? int.tryParse(match.group(1)!) : null;
          if (serverTotal != null && existing >= serverTotal && existing > 0) {
            totalBytes = serverTotal;
            downloadedBytes = serverTotal;
            if (await finalFile.exists()) await finalFile.delete();
            await partFile.rename(finalFile.path);
            _savedInstallerPath = finalFile.path;
            downloading = false;
            readyToInstall = true;
            speedBytesPerSec = 0;
            notifyListeners();
            return;
          }
          if (await partFile.exists()) await partFile.delete();
          downloadedBytes = 0;
          totalBytes = 0;
          continue;
        }

        if (res.statusCode == 200) {
          downloadedBytes = 0;
          if (res.contentLength > 0) totalBytes = res.contentLength;
          sink = partFile.openWrite(mode: FileMode.write);
        } else if (res.statusCode == 206) {
          final cr = res.headers.value('content-range') ?? '';
          final match = RegExp(r'/(\d+)$').firstMatch(cr);
          if (match != null) {
            totalBytes = int.tryParse(match.group(1)!) ?? totalBytes;
          } else if (res.contentLength > 0) {
            totalBytes = existing + res.contentLength;
          }
          sink = partFile.openWrite(mode: FileMode.append);
        } else {
          throw HttpException('HTTP ${res.statusCode}');
        }

        notifyListeners();
        backoffMs = 500;
        var windowBytes = 0;
        var windowStart = DateTime.now();

        await for (final chunk in res) {
          if (!downloading) break;
          sink.add(chunk);
          downloadedBytes += chunk.length;
          windowBytes += chunk.length;

          final elapsedMs =
              DateTime.now().difference(windowStart).inMilliseconds;
          if (elapsedMs >= 350) {
            speedBytesPerSec = (windowBytes * 1000.0) / elapsedMs;
            windowBytes = 0;
            windowStart = DateTime.now();
            notifyListeners();
          }
        }

        await sink.flush();
        await sink.close();
        sink = null;

        if (!downloading) return;

        if (totalBytes <= 0 && downloadedBytes > 0) {
          totalBytes = downloadedBytes;
        }

        if (totalBytes > 0 && downloadedBytes >= totalBytes) {
          if (await finalFile.exists()) await finalFile.delete();
          await partFile.rename(finalFile.path);
          _savedInstallerPath = finalFile.path;
          downloading = false;
          readyToInstall = true;
          speedBytesPerSec = 0;
          notifyListeners();
          return;
        }
      } catch (_) {
        try {
          await sink?.flush();
          await sink?.close();
        } catch (_) {}
        if (!downloading) return;
        speedBytesPerSec = 0;
        notifyListeners();
        await Future<void>.delayed(Duration(milliseconds: backoffMs));
        backoffMs = (backoffMs * 2).clamp(500, 6000);
      } finally {
        _activeClient = null;
        client?.close(force: true);
      }
    }
  }

  Future<void> installAndClose() async {
    if (!Platform.isWindows) {
      try {
        await Process.run('open', [_baseUrl]);
      } catch (_) {}
      return;
    }
    final exe = _savedInstallerPath;
    if (exe == null || !File(exe).existsSync()) return;
    try {
      await Process.start(
        exe,
        const [],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    try {
      await windowManager.destroy();
    } catch (_) {}
    exit(0);
  }

  static String _fmtBytes(int b) {
    if (b <= 0) return '0 B';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(b / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String _fmtSpeed(double bps) {
    if (bps <= 0) return '0 B/s';
    if (bps < 1024) return '${bps.toStringAsFixed(0)} B/s';
    if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(1)} KB/s';
    return '${(bps / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }
}

class AppUpdateOverlay extends StatelessWidget {
  const AppUpdateOverlay({super.key});

  Widget _circleIcon(IconData icon, String tip, VoidCallback onTap,
      {Color color = Colors.white}) {
    return Tooltip(
      message: tip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withAlpha(22),
              border: Border.all(color: Colors.white.withAlpha(65)),
            ),
            child: Icon(icon, size: 17, color: color),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = AppUpdateService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final pct = (svc.progress * 100).clamp(0, 100).round();
        final sizeText = svc.totalBytes > 0
            ? '${AppUpdateService._fmtBytes(svc.downloadedBytes)} / ${AppUpdateService._fmtBytes(svc.totalBytes)}'
            : AppUpdateService._fmtBytes(svc.downloadedBytes);
        final speedText = svc.paused ? 'Paused' : AppUpdateService._fmtSpeed(svc.speedBytesPerSec);
        final inProgress = svc.downloading || svc.paused || svc.readyToInstall;
        final double capsuleWidth = inProgress ? 540 : 560;
        final double capsuleHeight =
            svc.readyToInstall ? 150 : ((svc.downloading || svc.paused) ? 96 : 84);
        final verFrom = svc.currentVersion.isEmpty ? '1.0.6' : svc.currentVersion;
        final verTo = svc.latestVersion ?? '';

        return Positioned.fill(
          child: DefaultTextStyle.merge(
            style: const TextStyle(decoration: TextDecoration.none),
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(end: capsuleHeight),
              duration: const Duration(milliseconds: 700),
              curve: Curves.easeInOutCubic,
              builder: (context, animH, _) {
                final expandT = ((animH - 96.0) / (150.0 - 96.0))
                    .clamp(0.0, 1.0)
                    .toDouble();
                final animR = 42.0 - 12.0 * expandT;
                return DropBubble(
                  visible: svc.promptVisible,
                  width: capsuleWidth,
                  height: animH,
                  ball: 84,
                  radius: animR,
                  gap: 58,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 18, vertical: 12),
                    child: ClipRect(
                      child: OverflowBox(
                        alignment: Alignment.topCenter,
                        minHeight: 0,
                        maxHeight: 160,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: AppUpdateService._accent.withAlpha(140),
                              width: 1.5,
                            ),
                          ),
                          child: ClipOval(
                            child: Image.asset(
                              AppConfig.logoAsset,
                              width: 48,
                              height: 48,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.play_circle_fill_rounded,
                                size: 46,
                                color: AppUpdateService._accent,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                        if (!inProgress) ...[
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Update Available ($verFrom → $verTo)',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(14.5, weight: FontWeight.w800),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  'A newer version of Palm Vibe is ready',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(12,
                                      color: Colors.white70,
                                      weight: FontWeight.w600),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          FilledButton(
                            onPressed: svc.startDownload,
                            style: FilledButton.styleFrom(
                              backgroundColor: AppUpdateService._accent,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            child: Text('Update Now',
                                style: bodyStyle(13, weight: FontWeight.w800)),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: svc.deferUpdate,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: BorderSide(color: Colors.white.withAlpha(75)),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            child: Text('Later',
                                style: bodyStyle(13, weight: FontWeight.w700)),
                          ),
                        ] else ...[
                          Expanded(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  svc.readyToInstall
                                      ? 'Update Ready ($verFrom → $verTo)'
                                      : 'Updating $verFrom → $verTo',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(12.5,
                                      weight: FontWeight.w800,
                                      color: Colors.white),
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    Expanded(
                                      child: _SmoothProgressBar(
                                        value: svc.totalBytes > 0
                                            ? svc.progress
                                            : null,
                                        color: AppUpdateService._accent,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    SizedBox(
                                      width: 38,
                                      child: Text(
                                        '$pct%',
                                        textAlign: TextAlign.right,
                                        style: bodyStyle(12.5,
                                            weight: FontWeight.w900,
                                            color: AppUpdateService._accent),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    if (!svc.readyToInstall)
                                      Text(
                                        speedText,
                                        maxLines: 1,
                                        style: bodyStyle(11,
                                            weight: FontWeight.w700,
                                            color: Colors.white70),
                                      ),
                                    const Spacer(),
                                    Text(
                                      sizeText,
                                      maxLines: 1,
                                      style: bodyStyle(11,
                                          weight: FontWeight.w700,
                                          color: Colors.white60),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          if (!svc.readyToInstall) ...[
                            _circleIcon(
                              svc.paused
                                  ? Icons.play_arrow_rounded
                                  : Icons.pause_rounded,
                              svc.paused ? 'Resume download' : 'Pause download',
                              svc.togglePause,
                            ),
                            const SizedBox(width: 8),
                          ],
                          _circleIcon(
                            Icons.close_rounded,
                            svc.readyToInstall ? 'Dismiss' : 'Cancel update',
                            () => unawaited(svc.cancelDownload()),
                            color: svc.readyToInstall
                                ? Colors.white70
                                : Colors.redAccent,
                          ),
                        ],
                      ],
                    ),
                    if (expandT > 0.01)
                      ClipRect(
                        child: Align(
                          alignment: Alignment.topCenter,
                          heightFactor: expandT,
                          child: Opacity(
                            opacity: ((expandT - 0.35) / 0.65)
                                .clamp(0.0, 1.0)
                                .toDouble(),
                            child: Transform.translate(
                              offset: Offset(0, -10 * (1.0 - expandT)),
                              child: Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(5, 12, 5, 2),
                                child: _AnimatedUpdateNowBtn(
                                  onPressed: svc.installAndClose,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _AnimatedUpdateNowBtn extends StatefulWidget {
  const _AnimatedUpdateNowBtn({required this.onPressed});
  final VoidCallback onPressed;

  @override
  State<_AnimatedUpdateNowBtn> createState() => _AnimatedUpdateNowBtnState();
}

class _AnimatedUpdateNowBtnState extends State<_AnimatedUpdateNowBtn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _shimmer = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1250),
  )..repeat();
  bool _hover = false;

  @override
  void dispose() {
    _shimmer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: _hover ? 1.015 : 1.0,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOutCubic,
        child: SizedBox(
          width: double.infinity,
          height: 42,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Stack(
              fit: StackFit.expand,
              children: [
                FilledButton.icon(
                  onPressed: widget.onPressed,
                  style: FilledButton.styleFrom(
                    enabledMouseCursor: SystemMouseCursors.click,
                    minimumSize: const Size(double.infinity, 42),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    backgroundColor: AppUpdateService._accent,
                    foregroundColor: Colors.white,
                    padding: EdgeInsets.zero,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  icon: const Icon(Icons.system_update_alt_rounded, size: 18),
                  label: Text('Update Now',
                      style: bodyStyle(14, weight: FontWeight.w900)),
                ),
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedBuilder(
                      animation: _shimmer,
                      builder: (context, _) {
                        final eased =
                            Curves.easeInOut.transform(_shimmer.value);
                        final sweep = -1.7 + 3.4 * eased;
                        return DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: Colors.white.withAlpha(_hover ? 150 : 95),
                              width: 1.2,
                            ),
                            gradient: LinearGradient(
                              begin: Alignment(sweep - 0.5, -0.35),
                              end: Alignment(sweep + 0.5, 0.35),
                              colors: [
                                Colors.white.withAlpha(0),
                                Colors.white.withAlpha(105),
                                Colors.white.withAlpha(0),
                              ],
                              stops: const [0.0, 0.5, 1.0],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SmoothProgressBar extends StatelessWidget {
  const _SmoothProgressBar({required this.value, required this.color});
  final double? value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (value == null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: LinearProgressIndicator(
          value: null,
          minHeight: 7,
          backgroundColor: Colors.white.withAlpha(32),
          color: color,
        ),
      );
    }
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: value!.clamp(0.0, 1.0)),
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      builder: (context, v, _) {
        return ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: v,
            minHeight: 7,
            backgroundColor: Colors.white.withAlpha(32),
            color: color,
          ),
        );
      },
    );
  }
}

class AppUpdateButton extends StatefulWidget {
  const AppUpdateButton({super.key});

  @override
  State<AppUpdateButton> createState() => _AppUpdateButtonState();
}

class _AppUpdateButtonState extends State<AppUpdateButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final svc = AppUpdateService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        if (!svc.hasUpdate) return const SizedBox.shrink();
        const green = Color(0xFF00E676);
        return Padding(
          padding: const EdgeInsets.only(right: 10),
          child: Tooltip(
            message: 'Update available (v${svc.latestVersion})',
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: GestureDetector(
                onTap: svc.showPrompt,
                child: AnimatedScale(
                  scale: _hover ? 1.1 : 1.0,
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: green.withAlpha(_hover ? 52 : 30),
                      border: Border.all(
                        color: green.withAlpha(_hover ? 220 : 140),
                        width: 1.3,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: green.withAlpha(_hover ? 120 : 65),
                          blurRadius: _hover ? 10 : 6,
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.system_update_alt_rounded,
                      size: 15,
                      color: green,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
