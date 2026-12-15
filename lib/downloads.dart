import 'platform_env.dart';
// Download manager (real files from the server) + the Downloads screen.
// Downloads belong to the signed-in account: each account has its own folder
// and its own list, and nobody else can see them on the same PC.
import 'dart:async';
import 'dart:convert';
import 'io_compat.dart';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:background_downloader/background_downloader.dart' as bg;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'desktop_notify.dart';
import 'social.dart';
import 'player.dart';
import 'widgets.dart';

enum DlStatus { queued, downloading, done, failed }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.category,
    required this.path,
    required this.title,
    required this.subtitle,
    required this.itemPath,
    required this.isTv,
    required this.fileName,
  });

  final String id; // category|path
  final String category;
  final String path; // what /api/stream is asked for
  final String title;
  final String subtitle;
  final String itemPath; // movie folder / TV show folder
  final bool isTv;
  final String fileName;
  int seasonNum = 0;
  int episodeNum = 0;
  int runtimeSeconds = 0;
  List<Map<String, String>> subtitles = [];

  int received = 0;
  int total = 0;
  double speedBps = 0;
  final List<double> speedHistory = [];
  DlStatus status = DlStatus.queued;
  String? localPath;
  bool cancelled = false;

  double? get fraction => total > 0 ? received / total : null;

  Map<String, dynamic> toJson() => {
        'id': id,
        'category': category,
        'path': path,
        'title': title,
        'subtitle': subtitle,
        'itemPath': itemPath,
        'isTv': isTv,
        'fileName': fileName,
        'seasonNum': seasonNum,
        'episodeNum': episodeNum,
        'runtimeSeconds': runtimeSeconds,
        'subtitles': subtitles,
        'status': status.name,
        'localPath': localPath,
        'total': total,
      };

  static DownloadTask fromJson(Map<String, dynamic> j) {
    final t = DownloadTask(
      id: j['id'],
      category: j['category'],
      path: j['path'],
      title: j['title'],
      subtitle: j['subtitle'],
      itemPath: j['itemPath'],
      isTv: j['isTv'] == true,
      fileName: j['fileName'],
    );
    t.seasonNum = (j['seasonNum'] as num?)?.toInt() ?? 0;
    t.episodeNum = (j['episodeNum'] as num?)?.toInt() ?? 0;
    t.runtimeSeconds = (j['runtimeSeconds'] as num?)?.toInt() ?? 0;
    if (j['subtitles'] is List) {
      t.subtitles = [
        for (final s in (j['subtitles'] as List))
          if (s is Map && File('${s['path'] ?? ''}').existsSync())
            {'label': '${s['label'] ?? 'Subtitles'}', 'path': '${s['path']}'},
      ];
    }
    t.total = (j['total'] as num?)?.toInt() ?? 0;
    t.localPath = j['localPath'] as String?;
    final done = j['status'] == 'done' &&
        t.localPath != null &&
        File(t.localPath!).existsSync();
    t.status = done ? DlStatus.done : DlStatus.failed;
    if (done) t.received = t.total;
    return t;
  }
}

class Downloads extends ChangeNotifier {
  Downloads._();
  static final Downloads instance = Downloads._();

  /// The signed-in account's downloads only.
  final List<DownloadTask> tasks = [];

  Directory? _appDir; // app support folder (set by init)
  Directory? _dir; // this account's download folder
  File? _index; // this account's list
  String? _userKey; // account whose list is loaded (null = nobody)
  String? _wantedKey; // account asked for before init() finished
  bool _running = false;

  /// Account whose downloads are loaded right now (null = nobody signed in).
  String? get owner => _userKey;

  /// True while something is queued or downloading (a folder can't be renamed then).
  bool get hasActive => tasks.any(
      (t) => t.status == DlStatus.queued || t.status == DlStatus.downloading);

  Future<void> init() async {
    if (PlatformEnv.isWeb) return;
    _appDir =
        Directory(((await getApplicationSupportDirectory()) as dynamic).path);
    Directory('${_appDir!.path}${Platform.pathSeparator}downloads')
        .createSync(recursive: true);
    if (PlatformEnv.isIOS || PlatformEnv.isAndroid) {
      bg.FileDownloader().configureNotification(
        running: const bg.TaskNotification(
            'Downloading {displayName}', '{progress}'),
        complete:
            const bg.TaskNotification('Download Complete', '{displayName}'),
        error: const bg.TaskNotification('Download Failed', '{displayName}'),
        progressBar: true,
      );
      await bg.FileDownloader().trackTasks();
    }
    // Nothing is loaded until an account signs in (see switchUser).
    _open(_wantedKey);
    notifyListeners();
  }

  static String? _keyFor(String? user) {
    final key = (user ?? '')
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]'), '_');
    return key.isEmpty ? null : key;
  }

  /// Call with the signed-in username, or null when nobody is signed in.
  void switchUser(String? user) {
    if (PlatformEnv.isWeb) return;
    final key = _keyFor(user);
    _wantedKey = key;
    if (_appDir == null) return; // init() will pick it up
    _open(key);
    notifyListeners();
  }

  /// Moves an account's downloads to its new username.
  Future<void> renameUser(String oldUser, String newUser) async {
    final oldKey = _keyFor(oldUser);
    final newKey = _keyFor(newUser);
    final base = _appDir;
    if (oldKey == null || newKey == null || oldKey == newKey || base == null) {
      return;
    }

    final sep = Platform.pathSeparator;
    final oldDir = Directory('${base.path}${sep}downloads$sep$oldKey');
    final newDir = Directory('${base.path}${sep}downloads$sep$newKey');
    final oldIndex = File('${base.path}${sep}downloads_$oldKey.json');
    final newIndex = File('${base.path}${sep}downloads_$newKey.json');

    try {
      if (oldDir.existsSync() && !newDir.existsSync()) {
        oldDir.renameSync(newDir.path);
      }
      if (oldIndex.existsSync() && !newIndex.existsSync()) {
        oldIndex.renameSync(newIndex.path);
      }
    } catch (_) {}

    if (_userKey == oldKey) {
      for (final t in tasks) {
        final p = t.localPath;
        if (p != null && p.startsWith(oldDir.path)) {
          t.localPath = newDir.path + p.substring(oldDir.path.length);
        }
      }
      _userKey = newKey;
      _dir = newDir..createSync(recursive: true);
      _index = newIndex;
      _save();
      notifyListeners();
    }
  }

  void _open(String? key) {
    if (key == _userKey) return;

    // Stop whatever is still running for the previous account
    for (final t in tasks) {
      if (t.status == DlStatus.queued || t.status == DlStatus.downloading) {
        t.cancelled = true;
      }
    }
    _save();

    tasks.clear();
    _userKey = key;
    _dir = null;
    _index = null;
    if (key == null) return;

    final base = _appDir!.path;
    final sep = Platform.pathSeparator;
    _dir = Directory('$base${sep}downloads$sep$key')
      ..createSync(recursive: true);
    _index = File('$base${sep}downloads_$key.json');

    try {
      if (_index!.existsSync()) {
        final list = jsonDecode(_index!.readAsStringSync()) as List;
        tasks.addAll(
            list.map((e) => DownloadTask.fromJson(e as Map<String, dynamic>)));
      }
    } catch (_) {}
  }

  void _save() {
    try {
      _index
          ?.writeAsStringSync(jsonEncode([for (final t in tasks) t.toJson()]));
    } catch (_) {}
  }

  String _safe(String s) => s.replaceAll(RegExp(r'[<>:"/\\|?*]'), '').trim();
  String _ext(String p) {
    final m = RegExp(r'\.[A-Za-z0-9]{2,4}$').firstMatch(p);
    return m?.group(0) ?? '.mp4';
  }

  DownloadTask? taskFor(String category, String path) {
    for (final t in tasks) {
      if (t.id == '$category|$path') return t;
    }
    return null;
  }

  bool has(String category, String path) => taskFor(category, path) != null;

  // ---- adding

  void downloadMovie(MediaItem item) {
    _add(DownloadTask(
      id: '${item.category}|${item.path}',
      category: item.category,
      path: item.path,
      title: item.title,
      subtitle: 'Movie',
      itemPath: item.path,
      isTv: false,
      fileName: '${_safe(item.title)}.mp4',
    ));
    unawaited(cacheShowBundle(item));
  }

  void downloadEpisode(MediaItem item, Season s, Episode e) {
    final cleanTitle = splitEpisode(e.name).title;
    final t = DownloadTask(
      id: '${item.category}|${e.path}',
      category: item.category,
      path: e.path,
      title: item.title,
      subtitle: 'S${s.number} E${e.number}  •  $cleanTitle',
      itemPath: item.path,
      isTv: true,
      fileName:
          '${_safe(item.title)} - S${s.number} E${e.number} - ${_safe(cleanTitle)}${_ext(e.path)}',
    )
      ..seasonNum = s.number
      ..episodeNum = e.number;
    _add(t);
    unawaited(cacheShowBundle(item));
  }

  int downloadSeason(MediaItem item, Season s) {
    var n = 0;
    for (final e in s.episodes) {
      if (!has(item.category, e.path)) n++;
      downloadEpisode(item, s, e);
    }
    return n;
  }

  int downloadSeries(MediaItem item, List<Season> seasons) {
    var n = 0;
    for (final s in seasons) {
      n += downloadSeason(item, s);
    }
    return n;
  }

  Directory? metaDirFor(String category, String itemPath) {
    final dir = _dir;
    if (dir == null) return null;
    final slug = _safe('${category}_$itemPath').replaceAll(' ', '_');
    return Directory(
        '${dir.path}${Platform.pathSeparator}meta${Platform.pathSeparator}$slug');
  }

  File? localPosterFile(String category, String itemPath) {
    final m = metaDirFor(category, itemPath);
    if (m == null) return null;
    final f = File('${m.path}${Platform.pathSeparator}poster.jpg');
    return f.existsSync() ? f : null;
  }

  File? localBannerFile(String category, String itemPath) {
    final m = metaDirFor(category, itemPath);
    if (m == null) return null;
    final f = File('${m.path}${Platform.pathSeparator}banner.jpg');
    return f.existsSync() ? f : null;
  }

  File? localEpisodeThumb(String category, String itemPath, String epPath) {
    final m = metaDirFor(category, itemPath);
    if (m == null) return null;
    final key = epPath.hashCode.toUnsigned(32).toRadixString(16);
    final f = File(
        '${m.path}${Platform.pathSeparator}thumbs${Platform.pathSeparator}$key.jpg');
    return f.existsSync() ? f : null;
  }

  Map<String, dynamic>? loadShowMeta(String category, String itemPath) {
    try {
      final m = metaDirFor(category, itemPath);
      if (m == null) return null;
      final f = File('${m.path}${Platform.pathSeparator}meta.json');
      if (!f.existsSync()) return null;
      return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _downloadBytes(String url, File dest) async {
    try {
      final res = await http
          .get(Uri.parse(url), headers: Api.instance.headers)
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        dest.parent.createSync(recursive: true);
        await dest.writeAsBytes(res.bodyBytes);
      }
    } catch (_) {}
  }

  Future<void> cacheShowBundle(MediaItem item) async {
    final metaDir = metaDirFor(item.category, item.path);
    if (metaDir == null) return;
    metaDir.createSync(recursive: true);

    await item.loadDetails();
    final posterFile =
        File('${metaDir.path}${Platform.pathSeparator}poster.jpg');
    if (!posterFile.existsSync()) {
      await _downloadBytes(Api.instance.posterUrl(item), posterFile);
    }
    if (item.bannerPath != null) {
      final bannerFile =
          File('${metaDir.path}${Platform.pathSeparator}banner.jpg');
      if (!bannerFile.existsSync()) {
        await _downloadBytes(Api.instance.bannerUrl(item), bannerFile);
      }
    }

    final seasonsData = <Map<String, dynamic>>[];
    if (item.isTv) {
      final seasons = await item.loadSeasons();
      for (final s in seasons) {
        final eps = <Map<String, dynamic>>[];
        for (final e in s.episodes) {
          int? durSec;
          try {
            final info = await Api.instance.getJson(
                '/api/runtime', {'category': item.category, 'path': e.path});
            if (info['success'] == true) {
              durSec = (info['seconds'] as num?)?.round();
            }
          } catch (_) {}
          final thumb = File(
              '${metaDir.path}${Platform.pathSeparator}thumbs${Platform.pathSeparator}${e.path.hashCode.toUnsigned(32).toRadixString(16)}.jpg');
          if (!thumb.existsSync()) {
            await _downloadBytes(
              Api.instance.sceneUrl(item.category, e.path, 90, width: 480),
              thumb,
            );
          }
          eps.add({
            'number': e.number,
            'name': e.name,
            'path': e.path,
            'duration': durSec,
          });
        }
        seasonsData.add({'number': s.number, 'episodes': eps});
      }
    }

    final metaFile = File('${metaDir.path}${Platform.pathSeparator}meta.json');
    try {
      metaFile.writeAsStringSync(jsonEncode({
        'category': item.category,
        'path': item.path,
        'title': item.title,
        'isTv': item.isTv,
        'description': item.description,
        'year': item.yearDisplay,
        'quality': item.quality,
        'subtitles': item.subtitleLangs,
        'seasons': seasonsData,
      }));
      notifyListeners();
    } catch (_) {}
  }

  void _add(DownloadTask t) {
    if (_userKey == null) return; // nobody signed in
    final existing = taskFor(t.category, t.path);
    if (existing != null && existing.status != DlStatus.failed) return;
    if (existing != null) tasks.remove(existing);
    tasks.add(t);
    _save();
    notifyListeners();
    SocialService.instance.notifyDownloadStarted(t);
    _pump();
  }

  // ---- running

  Future<void> _pump() async {
    if (_running) return;
    _running = true;
    try {
      while (true) {
        final next = tasks.where((t) => t.status == DlStatus.queued).toList();
        if (next.isEmpty) break;
        await _download(next.first);
      }
    } finally {
      _running = false;
    }
  }

  Future<void> _downloadMobileBg(DownloadTask t, Directory dir) async {
    final dest = File('${dir.path}${Platform.pathSeparator}${t.fileName}');
    final streamUrl = Api.instance.streamUrl(t.category, t.path, raw: true);
    try {
      final head = await http
          .head(Uri.parse(streamUrl), headers: Api.instance.headers)
          .timeout(const Duration(seconds: 8));
      final len = int.tryParse(head.headers['content-length'] ?? '') ?? 0;
      if (len > 0) t.total = len;
    } catch (_) {}
    if (t.total <= 0) {
      try {
        final probe = await http.get(Uri.parse(streamUrl), headers: {
          ...Api.instance.headers,
          'Range': 'bytes=0-0'
        }).timeout(const Duration(seconds: 8));
        final cr = probe.headers['content-range'] ?? '';
        final m = RegExp(r'/(\d+)$').firstMatch(cr);
        final len = int.tryParse(m?.group(1) ?? '') ?? 0;
        if (len > 0) t.total = len;
      } catch (_) {}
    }
    final bgTask = bg.DownloadTask(
      taskId: t.id,
      url: streamUrl,
      headers: Api.instance.headers,
      filename: t.fileName,
      directory: 'downloads${Platform.pathSeparator}$_userKey',
      baseDirectory: bg.BaseDirectory.applicationSupport,
      displayName: t.isTv ? '${t.title} (${t.subtitle})' : t.title,
      updates: bg.Updates.statusAndProgress,
      allowPause: true,
    );
    var last = DateTime.now();
    var lastBytes = 0;
    final res = await bg.FileDownloader().download(
      bgTask,
      onProgress: (prog) {
        if (t.cancelled) {
          unawaited(bg.FileDownloader().cancelTaskWithId(t.id));
          return;
        }
        final diskBytes = dest.existsSync() ? dest.lengthSync() : 0;
        if (diskBytes > 0) {
          t.received = diskBytes;
          if (t.total <= 0 && prog > 0.02 && prog <= 1.0) {
            t.total = (diskBytes / prog).round();
          }
        } else if (prog > 0 && prog <= 1.0 && t.total > 0) {
          t.received = (prog * t.total).round();
        }
        final now = DateTime.now();
        final ms = now.difference(last).inMilliseconds;
        if (ms >= 300) {
          final delta = math.max(0, t.received - lastBytes);
          final instant = (delta * 1000.0) / ms;
          t.speedBps =
              t.speedBps <= 0 ? instant : (t.speedBps * 0.45 + instant * 0.55);
          t.speedHistory.add(t.speedBps);
          if (t.speedHistory.length > 60) t.speedHistory.removeAt(0);
          last = now;
          lastBytes = t.received;
          notifyListeners();
        }
      },
    );
    if (t.cancelled) {
      if (dest.existsSync()) dest.deleteSync();
      return;
    }
    if (res.status == bg.TaskStatus.complete && dest.existsSync()) {
      t.localPath = dest.path;
      final actualBytes = dest.lengthSync();
      t.total = actualBytes > 0 ? actualBytes : t.total;
      t.received = t.total;
      await _downloadSubtitlesFor(t, dir);
      t.status = DlStatus.done;
      SocialService.instance.notifyDownloadComplete(t);
    } else {
      t.status = DlStatus.failed;
    }
  }

  Future<void> _download(DownloadTask t) async {
    if (PlatformEnv.isIOS || PlatformEnv.isAndroid) {
      t.status = DlStatus.downloading;
      notifyListeners();
      try {
        final dir = _dir;
        if (dir == null) throw Exception('Not signed in');
        await _downloadMobileBg(t, dir);
      } catch (_) {
        t.status = DlStatus.failed;
      }
      _save();
      notifyListeners();
      return;
    }
    final client = http.Client();
    t.status = DlStatus.downloading;
    notifyListeners();
    IOSink? sink;
    File? file;
    try {
      final dir = _dir;
      if (dir == null) throw Exception('Not signed in');
      file = File('${dir.path}${Platform.pathSeparator}${t.fileName}');
      final req = http.Request('GET',
          Uri.parse(Api.instance.streamUrl(t.category, t.path, raw: true)))
        ..headers.addAll(Api.instance.headers);
      final resp = await client.send(req);
      if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
      t.total = resp.contentLength ?? 0;
      sink = file.openWrite();
      var last = DateTime.now();
      var lastBytes = 0;
      await for (final chunk in resp.stream) {
        if (t.cancelled) break;
        sink.add(chunk);
        t.received += chunk.length;
        final now = DateTime.now();
        final ms = now.difference(last).inMilliseconds;
        if (ms >= 300) {
          final instant = ((t.received - lastBytes) * 1000.0) / ms;
          t.speedBps =
              t.speedBps <= 0 ? instant : (t.speedBps * 0.45 + instant * 0.55);
          t.speedHistory.add(t.speedBps);
          if (t.speedHistory.length > 60) t.speedHistory.removeAt(0);
          last = now;
          lastBytes = t.received;
          notifyListeners();
        }
      }
      await sink.close();
      sink = null;
      if (t.cancelled) {
        if (file.existsSync()) file.deleteSync();
      } else {
        t.localPath = file.path;
        await _downloadSubtitlesFor(t, dir);
        t.status = DlStatus.done;
        final label = t.isTv ? '${t.title} (${t.subtitle})' : t.title;
        final bannerFile = localBannerFile(t.category, t.itemPath) ??
            localPosterFile(t.category, t.itemPath);
        SocialService.instance.notifyDownloadComplete(t);
        DesktopNotify.instance.show(
          title: 'Offline Download Ready',
          body: label,
          imagePath: bannerFile?.path,
        );
      }
    } catch (_) {
      t.status = DlStatus.failed;
      try {
        await sink?.close();
        if (file != null && file.existsSync()) file.deleteSync();
      } catch (_) {}
    } finally {
      client.close();
    }
    _save();
    notifyListeners();
  }

  Future<void> _downloadSubtitlesFor(DownloadTask t, Directory baseDir) async {
    try {
      final res = await Api.instance.getJson(
          '/api/find-subtitles', {'category': t.category, 'path': t.path});
      final list = (res['subtitles'] as List?) ?? const [];
      if (list.isEmpty) return;

      final slug = t.id.hashCode.toUnsigned(32).toRadixString(16);
      final subDir = Directory(
          '${baseDir.path}${Platform.pathSeparator}subs${Platform.pathSeparator}$slug')
        ..createSync(recursive: true);

      final saved = <Map<String, String>>[];
      for (var i = 0; i < list.length; i++) {
        final s = list[i];
        if (s is! Map) continue;
        final rawName = '${s['name'] ?? 'Track ${i + 1}'}';
        final label = rawName.replaceFirst(RegExp(r'\.[^.]+$'), '');
        final subPath = '${s['path'] ?? ''}';
        if (subPath.isEmpty) continue;
        final fullUrl = Api.instance.subtitleUrl(t.category, subPath);
        final dest = File(
            '${subDir.path}${Platform.pathSeparator}${i}_${_safe(label)}.srt');
        await _downloadBytes(fullUrl, dest);
        if (dest.existsSync()) {
          saved.add({'label': label, 'path': dest.path});
        }
      }
      t.subtitles = saved;
    } catch (_) {}
  }

  void retry(DownloadTask t) {
    t.received = 0;
    t.speedBps = 0;
    t.speedHistory.clear();
    t.status = DlStatus.queued;
    notifyListeners();
    _pump();
  }

  void removeShow(String category, String itemPath) {
    final matching = tasks
        .where(
            (t) => t.isTv && t.category == category && t.itemPath == itemPath)
        .toList();
    for (final t in matching) {
      remove(t);
    }
    try {
      final m = metaDirFor(category, itemPath);
      if (m != null && m.existsSync()) {
        m.deleteSync(recursive: true);
      }
    } catch (_) {}
    notifyListeners();
  }

  void remove(DownloadTask t) {
    t.cancelled = true;
    tasks.remove(t);
    try {
      if (t.localPath != null && File(t.localPath!).existsSync()) {
        File(t.localPath!).deleteSync();
      }
      for (final s in t.subtitles) {
        final f = File(s['path'] ?? '');
        if (f.existsSync()) f.deleteSync();
      }
      if (!t.isTv) {
        final m = metaDirFor(t.category, t.itemPath);
        if (m != null && m.existsSync()) {
          m.deleteSync(recursive: true);
        }
      }
    } catch (_) {}
    _save();
    notifyListeners();
  }
}

// ----------------------------------------------------------------- screen

class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({super.key});

  static String formatSize(int bytes) {
    if (bytes <= 0) return '';
    const mb = 1024 * 1024;
    const gb = 1024 * 1024 * 1024;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    return '${math.max(1, (bytes / 1024).round())} KB';
  }

  static String formatSpeed(double bytesPerSec) {
    if (bytesPerSec <= 0) return '0 Kbps';
    final bits = bytesPerSec * 8.0;
    if (bits >= 1e9) return '${(bits / 1e9).toStringAsFixed(2)} Gbps';
    if (bits >= 1e6) return '${(bits / 1e6).toStringAsFixed(1)} Mbps';
    return '${math.max(1, (bits / 1e3).round())} Kbps';
  }

  static String formatDuration(int? seconds) {
    if (seconds == null || seconds <= 0) return '';
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    return h > 0 ? '${h}h ${m}m' : '${math.max(1, m)}m';
  }

  @override
  State<DownloadsScreen> createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends State<DownloadsScreen> {
  static const int _pageSize = 24;
  int _page = 0;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Downloads.instance,
      builder: (context, _) {
        if (Downloads.instance.owner == null) {
          return Center(
            child: Text('Sign in to see your downloads',
                style: bodyStyle(14, color: AppColors.textDim)),
          );
        }

        final tasks = Downloads.instance.tasks;
        final showGroups = <String, List<DownloadTask>>{};
        final showOrder = <String>[];
        final movies = <DownloadTask>[];

        for (final t in tasks.reversed) {
          if (t.isTv) {
            final key = '${t.category}|${t.itemPath}';
            if (!showGroups.containsKey(key)) {
              showGroups[key] = [];
              showOrder.add(key);
            }
            showGroups[key]!.add(t);
          } else {
            movies.add(t);
          }
        }

        final isPhone = MediaQuery.of(context).size.width < 780;
        final hPad = isPhone ? 16.0 : 32.0;
        final totalTitles = showOrder.length + movies.length;
        if (totalTitles == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(hPad, isPhone ? 16 : 24, hPad, 12),
                child:
                    Text('Downloads', style: displayStyle(isPhone ? 26 : 34)),
              ),
              Expanded(
                child: Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.download_for_offline_outlined,
                        size: 56, color: AppColors.primary),
                    const SizedBox(height: 14),
                    Text('No downloads yet', style: displayStyle(20)),
                    const SizedBox(height: 6),
                    Text('Use the download buttons on a movie or episode.',
                        style: bodyStyle(14, color: AppColors.textDim)),
                  ]),
                ),
              ),
            ],
          );
        }

        final totalPages = math.max(1, (movies.length / _pageSize).ceil());
        final safePage = math.min(_page, totalPages - 1);
        final pageMovies =
            movies.skip(safePage * _pageSize).take(_pageSize).toList();

        return ListView(
          padding: EdgeInsets.fromLTRB(0, isPhone ? 16 : 24, 0, 48),
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(hPad, 0, hPad, isPhone ? 14 : 20),
              child: Row(children: [
                Text('Downloads', style: displayStyle(isPhone ? 26 : 34)),
                SizedBox(width: isPhone ? 10 : 16),
                Text('$totalTitles ${totalTitles == 1 ? 'title' : 'titles'}',
                    style:
                        bodyStyle(isPhone ? 13 : 14, color: AppColors.textDim)),
              ]),
            ),
            if (showOrder.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 10),
                child: Row(children: [
                  Text('TV Shows', style: displayStyle(isPhone ? 19 : 22)),
                  const SizedBox(width: 10),
                  Text('${showOrder.length}',
                      style: bodyStyle(14, color: AppColors.textDim)),
                ]),
              ),
              SizedBox(
                height: isPhone ? 256 : 328,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(horizontal: hPad),
                  itemCount: showOrder.length,
                  separatorBuilder: (_, __) =>
                      SizedBox(width: isPhone ? 10 : 16),
                  itemBuilder: (context, i) => SizedBox(
                    width: isPhone ? 124 : 170,
                    child: _showPosterCard(context, showGroups[showOrder[i]]!),
                  ),
                ),
              ),
              SizedBox(height: isPhone ? 20 : 28),
            ],
            if (movies.isNotEmpty) ...[
              Padding(
                padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 12),
                child: Row(children: [
                  Text('Movies', style: displayStyle(isPhone ? 19 : 22)),
                  const SizedBox(width: 10),
                  Text('${movies.length}',
                      style: bodyStyle(14, color: AppColors.textDim)),
                ]),
              ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: hPad),
                child: GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: isPhone ? 132 : 210,
                    mainAxisSpacing: isPhone ? 14 : 22,
                    crossAxisSpacing: isPhone ? 10 : 16,
                    childAspectRatio: isPhone ? 0.52 : 0.53,
                  ),
                  itemCount: pageMovies.length,
                  itemBuilder: (context, i) =>
                      _moviePosterCard(context, pageMovies[i]),
                ),
              ),
              if (totalPages > 1) ...[
                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      onPressed: safePage > 0
                          ? () => setState(() => _page = safePage - 1)
                          : null,
                      icon: const Icon(Icons.chevron_left_rounded),
                    ),
                    const SizedBox(width: 8),
                    Text('Page ${safePage + 1} of $totalPages',
                        style: bodyStyle(13.5, weight: FontWeight.w700)),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: safePage < totalPages - 1
                          ? () => setState(() => _page = safePage + 1)
                          : null,
                      icon: const Icon(Icons.chevron_right_rounded),
                    ),
                  ],
                ),
              ],
            ],
          ],
        );
      },
    );
  }

  Widget _posterImage(String category, String itemPath, MediaItem item) {
    final local = Downloads.instance.localPosterFile(category, itemPath);
    if (local != null) {
      return Image.file((local) as dynamic, fit: BoxFit.cover);
    }
    return PosterArt(item: item, radius: 14);
  }

  Widget _showPosterCard(BuildContext context, List<DownloadTask> eps) {
    final first = eps.first;
    final item = MediaItem.make(
      category: first.category,
      path: first.itemPath,
      type: MediaType.tv,
    );
    final doneCount = eps.where((e) => e.status == DlStatus.done).length;
    final totalBytes = eps.fold<int>(0, (sum, e) => sum + e.total);
    final activeTask = eps.cast<DownloadTask?>().firstWhere(
          (e) => e!.status == DlStatus.downloading,
          orElse: () => null,
        );
    final queuedCount = eps.where((e) => e.status == DlStatus.queued).length;
    final sub =
        '$doneCount ${doneCount == 1 ? 'ep' : 'eps'}${totalBytes > 0 ? ' • ${DownloadsScreen.formatSize(totalBytes)}' : ''}';

    return _DownloadPosterCard(
      title: first.title,
      subtitle: sub,
      onTap: () => showDialog<void>(
        context: context,
        builder: (_) => _OfflineShowDialog(
          category: first.category,
          itemPath: first.itemPath,
          fallbackTitle: first.title,
        ),
      ),
      poster: Stack(
        fit: StackFit.expand,
        children: [
          _posterImage(first.category, first.itemPath, item),
          Positioned(
            top: 8,
            left: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(185),
                borderRadius: BorderRadius.circular(7),
              ),
              child:
                  Text('TV', style: bodyStyle(10.5, weight: FontWeight.w800)),
            ),
          ),
          Positioned(
            top: 6,
            right: 6,
            child: Material(
              color: Colors.black.withAlpha(175),
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => _confirmRemoveShow(
                  context,
                  category: first.category,
                  itemPath: first.itemPath,
                  title: first.title,
                  episodeCount: eps.length,
                ),
                child: const Padding(
                  padding: EdgeInsets.all(6),
                  child: Icon(Icons.delete_outline_rounded,
                      size: 16, color: Colors.white),
                ),
              ),
            ),
          ),
          if (activeTask != null || queuedCount > 0)
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: _WavyDownloadBar(
                fraction: activeTask != null
                    ? (activeTask.fraction ?? 0).clamp(0.0, 1.0)
                    : 0,
                samples: activeTask?.speedHistory ?? const [],
                label: activeTask != null
                    ? (activeTask.total > 0
                        ? '${DownloadsScreen.formatSize(activeTask.received)} / ${DownloadsScreen.formatSize(activeTask.total)}'
                        : DownloadsScreen.formatSpeed(activeTask.speedBps))
                    : 'Queued ($queuedCount)',
              ),
            ),
        ],
      ),
    );
  }

  Widget _moviePosterCard(BuildContext context, DownloadTask t) {
    final item = MediaItem.make(
      category: t.category,
      path: t.itemPath,
      type: MediaType.movie,
    );
    final done = t.status == DlStatus.done;
    final active =
        t.status == DlStatus.downloading || t.status == DlStatus.queued;
    final pct = t.total > 0
        ? '${(t.received * 100 / t.total).clamp(0, 100).round()}%'
        : '0%';
    final dlSizeText = t.total > 0
        ? '${DownloadsScreen.formatSize(t.received)} / ${DownloadsScreen.formatSize(t.total)}'
        : (t.received > 0 ? DownloadsScreen.formatSize(t.received) : '');
    final sub = done
        ? (DownloadsScreen.formatSize(t.total).isEmpty
            ? 'Downloaded'
            : DownloadsScreen.formatSize(t.total))
        : t.status == DlStatus.failed
            ? 'Failed'
            : t.status == DlStatus.queued
                ? 'Queued'
                : (dlSizeText.isNotEmpty
                    ? '$pct • $dlSizeText'
                    : '$pct • ${DownloadsScreen.formatSpeed(t.speedBps)}');

    return _DownloadPosterCard(
      title: t.title,
      subtitle: sub,
      subtitleColor: t.status == DlStatus.failed
          ? Colors.redAccent
          : (active ? Colors.white : AppColors.textDim),
      clickable: done,
      onTap: done
          ? () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => PlayerScreen(
                  item: item,
                  localFile: t.localPath,
                  progressPath: t.path,
                  localTitle: t.title,
                ),
              ))
          : null,
      poster: Stack(
        fit: StackFit.expand,
        children: [
          _posterImage(t.category, t.itemPath, item),
          if (done)
            Center(
              child: Icon(
                Icons.play_circle_fill_rounded,
                size: 44,
                color: Colors.white.withAlpha(225),
              ),
            ),
          Positioned(
            top: 6,
            right: 6,
            child: Material(
              color: Colors.black.withAlpha(175),
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => _confirmRemoveDownload(context, t),
                child: const Padding(
                  padding: EdgeInsets.all(6),
                  child: Icon(Icons.delete_outline_rounded,
                      size: 16, color: Colors.white),
                ),
              ),
            ),
          ),
          if (t.status == DlStatus.failed)
            Center(
              child: IconButton.filled(
                onPressed: () => Downloads.instance.retry(t),
                icon: const Icon(Icons.refresh_rounded),
              ),
            ),
          if (active)
            Positioned(
              left: 8,
              right: 8,
              bottom: 8,
              child: _WavyDownloadBar(
                fraction: t.status == DlStatus.downloading
                    ? (t.fraction ?? 0).clamp(0.0, 1.0)
                    : 0,
                samples: t.speedHistory,
                label: t.status == DlStatus.queued
                    ? 'Queued'
                    : DownloadsScreen.formatSpeed(t.speedBps),
              ),
            ),
        ],
      ),
    );
  }
}

Future<bool> _showGlassDeleteDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
}) async {
  final isPhone = MediaQuery.of(context).size.width < 780;
  final ok = await showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withAlpha(165),
    builder: (ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.all(isPhone ? 16 : 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26),
            child: Container(
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
              decoration: BoxDecoration(
                color: const Color(0xFF120D1F).withAlpha(215),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                  color: const Color(0xFFE040FB).withAlpha(80),
                  width: 1.2,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: displayStyle(21)),
                  const SizedBox(height: 10),
                  Text(
                    message,
                    style: bodyStyle(14,
                        color: Colors.white.withAlpha(205), height: 1.45),
                  ),
                  const SizedBox(height: 22),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        child: Text('Cancel',
                            style: bodyStyle(14, weight: FontWeight.w700)),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.redAccent,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: Text(confirmLabel,
                            style: bodyStyle(14, weight: FontWeight.w800)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return ok == true;
}

Future<void> _confirmRemoveShow(
  BuildContext context, {
  required String category,
  required String itemPath,
  required String title,
  required int episodeCount,
}) async {
  final ok = await _showGlassDeleteDialog(
    context,
    title: 'Delete TV show?',
    message:
        'Remove all $episodeCount downloaded ${episodeCount == 1 ? 'episode' : 'episodes'} of "$title" from your offline downloads?',
    confirmLabel: 'Delete $title',
  );
  if (ok) {
    Downloads.instance.removeShow(category, itemPath);
  }
}

Future<void> _confirmRemoveDownload(
    BuildContext context, DownloadTask t) async {
  final isActive =
      t.status == DlStatus.downloading || t.status == DlStatus.queued;
  final ok = await _showGlassDeleteDialog(
    context,
    title: isActive ? 'Cancel download?' : 'Delete download?',
    message: isActive
        ? (t.isTv
            ? 'Stop and remove ${t.title} (${t.subtitle}) from your download queue?'
            : 'Stop and remove "${t.title}" from your download queue?')
        : (t.isTv
            ? 'Remove ${t.title} (${t.subtitle}) from your offline downloads?'
            : 'Remove "${t.title}" from your offline downloads?'),
    confirmLabel: isActive ? 'Cancel download' : 'Delete',
  );
  if (ok) {
    Downloads.instance.remove(t);
  }
}

class _OfflineShowDialog extends StatefulWidget {
  const _OfflineShowDialog({
    required this.category,
    required this.itemPath,
    required this.fallbackTitle,
  });

  final String category;
  final String itemPath;
  final String fallbackTitle;

  @override
  State<_OfflineShowDialog> createState() => _OfflineShowDialogState();
}

class _OfflineShowDialogState extends State<_OfflineShowDialog> {
  int _seasonIdx = 0;
  bool _pickedInitialSeason = false;

  @override
  void initState() {
    super.initState();
    _selectInitialSeason();
    if (Api.instance.connected && Api.instance.serverAvailable) {
      final item = MediaItem.make(
        category: widget.category,
        path: widget.itemPath,
        type: MediaType.tv,
      );
      unawaited(Downloads.instance.cacheShowBundle(item).then((_) {
        if (mounted && !_pickedInitialSeason) {
          setState(_selectInitialSeason);
        }
      }));
    }
  }

  void _selectInitialSeason() {
    final dl = Downloads.instance;
    final meta = dl.loadShowMeta(widget.category, widget.itemPath);
    final rawSeasons = (meta?['seasons'] as List?) ?? const [];
    if (rawSeasons.isEmpty) return;

    for (var i = 0; i < rawSeasons.length; i++) {
      final s = rawSeasons[i];
      if (s is! Map) continue;
      final eps = (s['episodes'] as List?) ?? const [];
      for (final e in eps) {
        if (e is Map && dl.has(widget.category, '${e['path'] ?? ''}')) {
          _seasonIdx = i;
          _pickedInitialSeason = true;
          return;
        }
      }
    }
    _pickedInitialSeason = true;
  }

  Season _seasonFromMap(Map<String, dynamic> m) {
    final seasonNum = (m['number'] as num?)?.toInt() ?? 1;
    final rawEps = (m['episodes'] as List?) ?? const [];
    return Season(
      number: seasonNum,
      name: 'Season $seasonNum',
      episodes: [
        for (final e in rawEps)
          if (e is Map)
            Episode(
              number: (e['number'] as num?)?.toInt() ?? 0,
              name: '${e['name'] ?? ''}',
              path: '${e['path'] ?? ''}',
            ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final width = math.min(900.0, size.width - 48);

    return Dialog(
      backgroundColor: AppColors.surface,
      insetPadding: const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: SizedBox(
        width: width,
        height: size.height * 0.90,
        child: ListenableBuilder(
          listenable: Listenable.merge([Downloads.instance, Api.instance]),
          builder: (context, _) {
            final dl = Downloads.instance;
            final meta = dl.loadShowMeta(widget.category, widget.itemPath);
            final bannerFile =
                dl.localBannerFile(widget.category, widget.itemPath);
            final posterFile =
                dl.localPosterFile(widget.category, widget.itemPath);
            final item = MediaItem.make(
              category: widget.category,
              path: widget.itemPath,
              type: MediaType.tv,
            );
            final title = '${meta?['title'] ?? widget.fallbackTitle}';
            final desc = '${meta?['description'] ?? ''}';
            final year = meta?['year'] as String?;
            final quality = meta?['quality'] as String?;
            final online =
                Api.instance.connected && Api.instance.serverAvailable;

            final rawSeasons = (meta?['seasons'] as List?) ?? const [];
            final seasons = <Map<String, dynamic>>[
              for (final s in rawSeasons)
                if (s is Map) Map<String, dynamic>.from(s),
            ];
            final safeIdx =
                seasons.isEmpty ? 0 : math.min(_seasonIdx, seasons.length - 1);
            final currentSeason = seasons.isEmpty ? null : seasons[safeIdx];
            final rawEpisodes =
                (currentSeason?['episodes'] as List?) ?? const [];

            return SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AspectRatio(
                    aspectRatio: 16 / 7,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        const ColoredBox(color: AppColors.surfaceHigh),
                        if (bannerFile != null)
                          Image.file((bannerFile) as dynamic, fit: BoxFit.cover)
                        else if (posterFile != null)
                          Image.file((posterFile) as dynamic,
                              fit: BoxFit.cover),
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.black.withAlpha(60),
                                  AppColors.surface
                                ],
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          top: 14,
                          right: 14,
                          child: Material(
                            color: Colors.black.withAlpha(150),
                            shape: const CircleBorder(),
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: () => Navigator.of(context).pop(),
                              child: const Padding(
                                padding: EdgeInsets.all(10),
                                child: Icon(Icons.close_rounded,
                                    size: 22, color: Colors.white),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(32, 0, 32, 32),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(title,
                                      style: displayStyle(30, height: 1.1)),
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      const Tag('TV Show'),
                                      if (year != null && year.isNotEmpty)
                                        Tag(year),
                                      if (quality != null && quality.isNotEmpty)
                                        Tag(quality),
                                      if (!online) const Tag('Offline mode'),
                                    ],
                                  ),
                                  if (desc.isNotEmpty) ...[
                                    const SizedBox(height: 16),
                                    Text(desc,
                                        style: bodyStyle(14.5,
                                            color: AppColors.textDim,
                                            height: 1.5)),
                                  ],
                                  if (seasons.isNotEmpty) ...[
                                    const SizedBox(height: 18),
                                    Builder(builder: (context) {
                                      final allSeasons = [
                                        for (final s in seasons)
                                          _seasonFromMap(s)
                                      ];
                                      final totalEps = allSeasons.fold<int>(
                                          0, (n, s) => n + s.episodes.length);
                                      final haveEps = allSeasons.fold<int>(
                                        0,
                                        (n, s) =>
                                            n +
                                            s.episodes
                                                .where((e) => dl.has(
                                                    widget.category, e.path))
                                                .length,
                                      );
                                      final allQueued =
                                          totalEps > 0 && haveEps >= totalEps;
                                      return OutlinedButton.icon(
                                        onPressed: (online && !allQueued)
                                            ? () {
                                                dl.downloadSeries(
                                                    item, allSeasons);
                                              }
                                            : null,
                                        icon: Icon(allQueued
                                            ? Icons.download_done_rounded
                                            : Icons.download_rounded),
                                        label: Text(allQueued
                                            ? 'All downloaded'
                                            : 'Download show'),
                                      );
                                    }),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 24),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(14),
                              child: SizedBox(
                                width: 150,
                                height: 225,
                                child: posterFile != null
                                    ? Image.file((posterFile) as dynamic,
                                        fit: BoxFit.cover)
                                    : PosterArt(item: item),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 28),
                        Row(
                          children: [
                            Text('Episodes', style: displayStyle(22)),
                            const SizedBox(width: 18),
                            if (seasons.isNotEmpty)
                              Container(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                                decoration: BoxDecoration(
                                  color: AppColors.surfaceHigh,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: DropdownButton<int>(
                                  value: safeIdx,
                                  underline: const SizedBox.shrink(),
                                  dropdownColor: AppColors.surfaceHigh,
                                  items: [
                                    for (var i = 0; i < seasons.length; i++)
                                      DropdownMenuItem(
                                        value: i,
                                        child: Text(
                                            'Season ${seasons[i]['number']}'),
                                      ),
                                  ],
                                  onChanged: (v) =>
                                      setState(() => _seasonIdx = v ?? 0),
                                ),
                              ),
                            if (currentSeason != null) ...[
                              const SizedBox(width: 8),
                              Builder(builder: (context) {
                                final sObj = _seasonFromMap(currentSeason);
                                final allSeasonQueued = sObj
                                        .episodes.isNotEmpty &&
                                    sObj.episodes.every(
                                        (e) => dl.has(widget.category, e.path));
                                return IconButton(
                                  tooltip: allSeasonQueued
                                      ? 'Season ${sObj.number} downloaded'
                                      : 'Download Season ${sObj.number}',
                                  onPressed: (online && !allSeasonQueued)
                                      ? () {
                                          dl.downloadSeason(item, sObj);
                                        }
                                      : null,
                                  icon: Icon(
                                    allSeasonQueued
                                        ? Icons.download_done_rounded
                                        : Icons.download_rounded,
                                    color: allSeasonQueued
                                        ? AppColors.primaryLight
                                        : (online
                                            ? Colors.white
                                            : AppColors.textDim),
                                  ),
                                );
                              }),
                            ],
                          ],
                        ),
                        const SizedBox(height: 14),
                        if (rawEpisodes.isEmpty)
                          for (final t in dl.tasks.where((x) =>
                              x.isTv &&
                              x.category == widget.category &&
                              x.itemPath == widget.itemPath))
                            _fallbackTile(context, item, t)
                        else
                          for (final rawEp in rawEpisodes)
                            if (rawEp is Map)
                              _episodeTile(
                                context,
                                item,
                                (currentSeason?['number'] as num?)?.toInt() ??
                                    1,
                                Map<String, dynamic>.from(rawEp),
                                online,
                              ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _fallbackTile(BuildContext context, MediaItem item, DownloadTask t) {
    final thumb = Downloads.instance
        .localEpisodeThumb(widget.category, widget.itemPath, t.path);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
          color: AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(14)),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 132,
              height: 74,
              child: thumb != null
                  ? Image.file((thumb) as dynamic, fit: BoxFit.cover)
                  : const ColoredBox(color: AppColors.line),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
              child: Text(t.subtitle,
                  style: bodyStyle(14.5, weight: FontWeight.w800))),
          if (t.status == DlStatus.done)
            IconButton(
              tooltip: 'Play',
              onPressed: () {
                Navigator.of(context).pop();
                Navigator.of(context).push(MaterialPageRoute<void>(
                  builder: (_) => PlayerScreen(
                    item: item,
                    localFile: t.localPath,
                    progressPath: t.path,
                    localTitle: '${t.title}  ${t.subtitle}',
                  ),
                ));
              },
              icon: const Icon(Icons.play_circle_fill_rounded, size: 30),
            ),
          IconButton(
            tooltip: 'Remove',
            onPressed: () => _confirmRemoveDownload(context, t),
            icon: const Icon(Icons.delete_outline_rounded),
          ),
        ],
      ),
    );
  }

  Widget _episodeTile(BuildContext context, MediaItem item, int seasonNum,
      Map<String, dynamic> ep, bool online) {
    final epNum = (ep['number'] as num?)?.toInt() ?? 0;
    final epName = '${ep['name'] ?? 'Episode $epNum'}';
    final epPath = '${ep['path'] ?? ''}';
    final cachedDur = (ep['duration'] as num?)?.toInt();
    final epObj = Episode(number: epNum, name: epName, path: epPath);
    if (cachedDur != null && cachedDur > 0) {
      epObj.seconds.value = cachedDur;
    } else if (online) {
      epObj.loadRuntime(item);
    }

    final task = Downloads.instance.taskFor(widget.category, epPath);
    final done = task?.status == DlStatus.done;
    final busy = task != null &&
        (task.status == DlStatus.queued || task.status == DlStatus.downloading);
    final isGhost = task == null || task.status == DlStatus.failed;

    final thumbFile = Downloads.instance
        .localEpisodeThumb(widget.category, widget.itemPath, epPath);
    final cleanTitle = splitEpisode(epName).title.trim();
    final hasRealTitle = cleanTitle.isNotEmpty &&
        !RegExp(r'^episode\s*\d+$', caseSensitive: false).hasMatch(cleanTitle);
    final pct = (task != null && task.total > 0)
        ? '${(task.received * 100 / task.total).clamp(0, 100).round()}%'
        : '0%';
    final busyStatus = !busy
        ? ''
        : task.status == DlStatus.queued
            ? 'Waiting in queue...'
            : task.total > 0
                ? '$pct   ${DownloadsScreen.formatSize(task.received)} of ${DownloadsScreen.formatSize(task.total)}   •   ${DownloadsScreen.formatSpeed(task.speedBps)}'
                : '${DownloadsScreen.formatSize(task.received)}   •   ${DownloadsScreen.formatSpeed(task.speedBps)}';

    return Opacity(
      opacity: isGhost ? 0.52 : 1.0,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: isGhost
              ? AppColors.surfaceHigh.withAlpha(110)
              : AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
              color:
                  isGhost ? AppColors.line : AppColors.primary.withAlpha(90)),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            if (busy && task.status == DlStatus.downloading)
              Positioned.fill(
                child: CustomPaint(
                  painter: _WavySpeedPainter(
                    fraction: (task.fraction ?? 0).clamp(0.0, 1.0),
                    samples: List<double>.of(task.speedHistory),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: SizedBox(
                      width: 138,
                      height: 78,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          const ColoredBox(color: AppColors.line),
                          if (thumbFile != null)
                            Image.file((thumbFile) as dynamic,
                                fit: BoxFit.cover)
                          else if (online)
                            Image.network(
                              Api.instance.sceneUrl(widget.category, epPath, 90,
                                  width: 480),
                              headers: Api.instance.headers,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) =>
                                  const SizedBox.shrink(),
                            ),
                          Positioned(
                            right: 6,
                            bottom: 6,
                            child: ValueListenableBuilder<int?>(
                              valueListenable: epObj.seconds,
                              builder: (_, sec, __) {
                                final txt = DownloadsScreen.formatDuration(sec);
                                if (txt.isEmpty) return const SizedBox.shrink();
                                return Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                      color: Colors.black.withAlpha(190),
                                      borderRadius: BorderRadius.circular(6)),
                                  child: Text(txt,
                                      style: bodyStyle(11,
                                          weight: FontWeight.w800)),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (hasRealTitle) ...[
                          Text('Episode $epNum',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(12,
                                  weight: FontWeight.w800,
                                  color: AppColors.primary)),
                          const SizedBox(height: 2),
                        ],
                        Text(hasRealTitle ? cleanTitle : 'Episode $epNum',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(15, weight: FontWeight.w800)),
                        const SizedBox(height: 4),
                        Text(
                          done
                              ? 'Downloaded${task!.total > 0 ? '  •  ${DownloadsScreen.formatSize(task.total)}' : ''}'
                              : busy
                                  ? busyStatus
                                  : (online
                                      ? 'Not downloaded — tap download to save offline'
                                      : 'Not downloaded (connect to Wi-Fi to download)'),
                          style: bodyStyle(
                            12.5,
                            weight: busy ? FontWeight.w700 : FontWeight.w500,
                            color: busy ? Colors.white : AppColors.textDim,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (done) ...[
                    IconButton(
                      tooltip: 'Play offline',
                      onPressed: () {
                        Navigator.of(context).pop();
                        Navigator.of(context).push(MaterialPageRoute<void>(
                          builder: (_) => PlayerScreen(
                            item: item,
                            localFile: task!.localPath,
                            progressPath: task.path,
                            localTitle:
                                '${task.title}  S$seasonNum E$epNum  •  $cleanTitle',
                          ),
                        ));
                      },
                      icon: const Icon(Icons.play_circle_fill_rounded,
                          size: 32, color: AppColors.primaryLight),
                    ),
                    IconButton(
                      tooltip: 'Delete download',
                      onPressed: () => _confirmRemoveDownload(context, task!),
                      icon: const Icon(Icons.delete_outline_rounded),
                    ),
                  ] else if (busy) ...[
                    IconButton(
                      tooltip: 'Cancel',
                      onPressed: () => Downloads.instance.remove(task),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ] else ...[
                    IconButton(
                      tooltip: online
                          ? 'Download episode'
                          : 'Connect to server to download',
                      onPressed: online
                          ? () {
                              final sObj = Season(
                                  number: seasonNum,
                                  name: 'Season $seasonNum',
                                  episodes: [
                                    Episode(
                                        number: epNum,
                                        name: epName,
                                        path: epPath),
                                  ]);
                              Downloads.instance.downloadEpisode(
                                  item, sObj, sObj.episodes.first);
                            }
                          : null,
                      icon: Icon(Icons.download_rounded,
                          color: online
                              ? AppColors.primaryLight
                              : AppColors.textDim),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WavyDownloadBar extends StatelessWidget {
  const _WavyDownloadBar({
    required this.fraction,
    required this.samples,
    required this.label,
  });

  final double fraction;
  final List<double> samples;
  final String label;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        height: 36,
        width: double.infinity,
        child: Stack(
          fit: StackFit.expand,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: AppColors.surfaceHigh,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.line),
              ),
            ),
            CustomPaint(
              painter: _WavySpeedPainter(
                fraction: fraction,
                samples: List<double>.of(samples),
              ),
            ),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(12, weight: FontWeight.w800).copyWith(
                    shadows: const [
                      Shadow(
                        color: Colors.black87,
                        blurRadius: 6,
                        offset: Offset(0, 1),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WavySpeedPainter extends CustomPainter {
  _WavySpeedPainter({required this.fraction, required this.samples});

  final double fraction;
  final List<double> samples;

  @override
  void paint(Canvas canvas, Size size) {
    if (fraction <= 0.001) return;
    final fillW = (size.width * fraction).clamp(0.0, size.width);

    // Subtle background tint for the completed region
    final trackFill = Paint()..color = AppColors.primary.withAlpha(36);
    canvas.drawRect(Rect.fromLTWH(0, 0, fillW, size.height), trackFill);

    // Build wave points (works even on the first sample, and creates real crests on steady LAN speeds)
    var peak = 1.0;
    var floor = double.infinity;
    for (final s in samples) {
      if (s > peak) peak = s;
      if (s < floor) floor = s;
    }
    if (!floor.isFinite) floor = 0;
    final spread = (peak - floor).abs();

    final count = math.max(12, samples.length);
    final pts = <Offset>[];
    for (var i = 0; i < count; i++) {
      final x = (i / (count - 1)) * fillW;
      final raw =
          samples.isEmpty ? 0.5 : samples[(i * samples.length) ~/ count];
      // Normalize against dynamic range when speed fluctuates, plus organic ripple so steady speeds still wave
      final rel = spread > peak * 0.12
          ? ((raw - floor * 0.65) / (peak * 1.15 - floor * 0.65))
          : (raw / (peak * 1.25));
      final ripple = math.sin(i * 0.55) * 0.11 + math.cos(i * 0.28) * 0.06;
      final norm = (rel + ripple).clamp(0.22, 0.88);
      final y = size.height * (1.0 - norm);
      pts.add(Offset(x, y));
    }

    final wavePath = Path()..moveTo(0, size.height);
    wavePath.lineTo(pts.first.dx, pts.first.dy);
    for (var i = 0; i < pts.length - 1; i++) {
      final mid = Offset(
        (pts[i].dx + pts[i + 1].dx) / 2,
        (pts[i].dy + pts[i + 1].dy) / 2,
      );
      wavePath.quadraticBezierTo(pts[i].dx, pts[i].dy, mid.dx, mid.dy);
    }
    wavePath.lineTo(pts.last.dx, pts.last.dy);
    wavePath.lineTo(fillW, size.height);
    wavePath.close();

    // Rich vertical + horizontal color fade under the wave
    final waveFill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          const Color(0xFFE040FB).withAlpha(225),
          AppColors.primary.withAlpha(150),
          AppColors.primary.withAlpha(35),
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, fillW, size.height));
    canvas.drawPath(wavePath, waveFill);

    // Glowing crest stroke along the top of the wave
    final strokePath = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 0; i < pts.length - 1; i++) {
      final mid = Offset(
        (pts[i].dx + pts[i + 1].dx) / 2,
        (pts[i].dy + pts[i + 1].dy) / 2,
      );
      strokePath.quadraticBezierTo(pts[i].dx, pts[i].dy, mid.dx, mid.dy);
    }
    strokePath.lineTo(pts.last.dx, pts.last.dy);

    final glowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3)
      ..color = const Color(0xFFE040FB).withAlpha(160);
    canvas.drawPath(strokePath, glowPaint);

    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..color = Colors.white.withAlpha(210);
    canvas.drawPath(strokePath, linePaint);

    // Crisp leading-edge vertical marker at the current progress head
    final edgePaint = Paint()
      ..strokeWidth = 2.0
      ..color = Colors.white.withAlpha(160);
    canvas.drawLine(
        Offset(fillW, 2), Offset(fillW, size.height - 2), edgePaint);
  }

  @override
  bool shouldRepaint(covariant _WavySpeedPainter oldDelegate) => true;
}

class _DownloadPosterCard extends StatefulWidget {
  const _DownloadPosterCard({
    required this.poster,
    required this.title,
    required this.subtitle,
    this.subtitleColor = AppColors.textDim,
    this.clickable = true,
    this.onTap,
  });

  final Widget poster;
  final String title;
  final String subtitle;
  final Color subtitleColor;
  final bool clickable;
  final VoidCallback? onTap;

  @override
  State<_DownloadPosterCard> createState() => _DownloadPosterCardState();
}

class _DownloadPosterCardState extends State<_DownloadPosterCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final activeHover = _hover && widget.clickable;
    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onTap: widget.onTap,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: AnimatedScale(
          scale: activeHover ? 1.03 : 1,
          duration: const Duration(milliseconds: 140),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 2 / 3,
                child: MouseRegion(
                  cursor: widget.clickable
                      ? SystemMouseCursors.click
                      : SystemMouseCursors.basic,
                  onEnter: (_) => setState(() => _hover = true),
                  onExit: (_) => setState(() => _hover = false),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        widget.poster,
                        Positioned.fill(
                          child: IgnorePointer(
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: activeHover
                                      ? AppColors.primary
                                      : Colors.transparent,
                                  width: 2,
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
              const SizedBox(height: 8),
              MouseRegion(
                cursor: widget.clickable
                    ? SystemMouseCursors.click
                    : SystemMouseCursors.basic,
                onEnter: (_) => setState(() => _hover = true),
                onExit: (_) => setState(() => _hover = false),
                child: Text(
                  widget.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(14, weight: FontWeight.w700, height: 1.2),
                ),
              ),
              const SizedBox(height: 3),
              Text(
                widget.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: bodyStyle(12.5, color: widget.subtitleColor),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
