import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

enum MediaType { movie, tv }

enum Industry { hollywood, bollywood }

extension IndustryX on Industry {
  String get folder => this == Industry.hollywood ? 'Hollywood' : 'Bollywood';
}

Industry? industryFromFolder(String s) {
  if (s == 'Hollywood') return Industry.hollywood;
  if (s == 'Bollywood') return Industry.bollywood;
  return null;
}

String formatRuntime(int seconds) {
  final m = (seconds / 60).round();
  return m >= 60 ? '${m ~/ 60}h ${m % 60}m' : '${m}m';
}

class Api extends ChangeNotifier {
  Api._();

  static final Api instance = Api._();

  static const String _firebaseDb =
      'https://palmvibe-59ae2-default-rtdb.europe-west1.firebasedatabase.app';

  String baseUrl = 'http://localhost:8080';
  String username = '';
  String password = '';
  String connectionStatus = 'Trying localhost...';
  bool connected = false;
  bool serverAvailable = false;
  int? pingMs;

  bool _autoConnectStarted = false;

  String get authToken => base64Encode(utf8.encode('$username:$password'));

  Map<String, String> get _apiHeaders => {
        'Authorization': 'Basic $authToken',
      };

  Map<String, String> get headers => kIsWeb
      ? const <String, String>{}
      : _apiHeaders;

  Uri uri(String path, [Map<String, String>? query]) {
    final base = _trimUrl(baseUrl);
    final result = Uri.parse('$base$path');
    return query == null ? result : result.replace(queryParameters: query);
  }

  String _trimUrl(String value) {
    var result = value.trim();
    while (result.endsWith('/')) {
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    baseUrl = prefs.getString('server_url') ?? baseUrl;
    username = prefs.getString('server_user') ?? '';
    password = prefs.getString('server_pass') ?? '';
    unawaited(autoConnect());
  }

  Future<bool> connect(String url, String user, String pass) async {
    baseUrl = _trimUrl(url);
    username = user.trim();
    password = pass;

    final status = await _probeUrl(baseUrl);
    serverAvailable = status != null;
    connected = status == 200;

    if (connected) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('server_url', baseUrl);
      await prefs.setString('server_user', username);
      await prefs.setString('server_pass', password);
      connectionStatus = 'Connected';
      unawaited(Watchlist.instance.load());
    } else {
      connectionStatus = serverAvailable ? 'Sign-in failed' : 'Retrying...';
    }

    notifyListeners();
    return connected;
  }

  Future<void> autoConnect() async {
    if (_autoConnectStarted) return;
    _autoConnectStarted = true;

    while (true) {
      if (serverAvailable) {
        await Future<void>.delayed(const Duration(seconds: 8));
        final status = await _probeUrl(baseUrl);

        if (status == null) {
          serverAvailable = false;
          connected = false;
          _setStatus('Retrying...');
        } else {
          final wasConnected = connected;
          connected = status == 200;

          if (connected && !wasConnected) {
            unawaited(Watchlist.instance.load());
          }

          _setStatus(connected ? 'Connected' : 'Server found');
        }

        continue;
      }

      final candidates = await _serverCandidates();

      for (final candidate in candidates) {
        _setStatus(candidate.label);

        final status = await _probeUrl(candidate.url);
        if (status == null) continue;

        baseUrl = candidate.url;
        serverAvailable = true;
        connected = false;

        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('server_url', baseUrl);

        _setStatus('Server found');
        break;
      }

      if (!serverAvailable) {
        _setStatus('Retrying...');
        await Future<void>.delayed(const Duration(seconds: 5));
      }
    }
  }

  Future<List<({String url, String label})>> _serverCandidates() async {
    final candidates = <({String url, String label})>[
      (url: 'http://127.0.0.1:8080', label: 'Trying localhost...'),
      (url: 'http://localhost:8080', label: 'Trying localhost...'),
    ];

    try {
      final response = await http
          .get(Uri.parse('$_firebaseDb/serverInfo.json'))
          .timeout(const Duration(seconds: 6));

      if (response.statusCode != 200) return candidates;

      final data = jsonDecode(response.body);
      if (data is! Map) return candidates;

      final port = _port(data['port'], 8080);
      final privateIp = data['privateIp'];
      final ngrokUrl = data['ngrokUrl'];
      final publicIp = data['ip'];

      if (privateIp is String && privateIp.trim().isNotEmpty) {
        candidates.add((
          url: 'http://${privateIp.trim()}:$port',
          label: 'Trying local IP...',
        ));
      }

      if (ngrokUrl is String && ngrokUrl.trim().isNotEmpty) {
        candidates.add((
          url: _trimUrl(ngrokUrl),
          label: 'Trying ngrok...',
        ));
      }

      if (publicIp is String && publicIp.trim().isNotEmpty) {
        candidates.add((
          url: 'http://${publicIp.trim()}:$port',
          label: 'Trying public IP...',
        ));
      }
    } catch (_) {}

    final seen = <String>{};
    return candidates.where((candidate) => seen.add(candidate.url)).toList();
  }

  int _port(dynamic value, int fallback) {
    if (value is num && value > 0) return value.toInt();
    return int.tryParse('$value') ?? fallback;
  }

  Future<int?> _probeUrl(String url) async {
    final sw = Stopwatch()..start();
    try {
      final response = await http
          .get(
            Uri.parse('${_trimUrl(url)}/api/test'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 6));

      sw.stop();
      if (response.statusCode == 200 || response.statusCode == 401) {
        pingMs = sw.elapsedMilliseconds;
        return response.statusCode;
      }

      pingMs = null;
      return null;
    } catch (_) {
      pingMs = null;
      return null;
    }
  }

  void _setStatus(String value) {
    connectionStatus = value;
    notifyListeners();
  }

  Future<void> setManualServer(String raw) async {
    var url = raw.trim();
    if (url.isEmpty) return;
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'http://$url';
    }
    baseUrl = _trimUrl(url);
    serverAvailable = true;
    connected = false;
    connectionStatus = 'Server found';
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('server_url', baseUrl);
    } catch (_) {}
  }

  Future<bool> check() async {
    final status = await _probeUrl(baseUrl);
    serverAvailable = status != null;
    connected = status == 200;

    if (connected) {
      unawaited(Watchlist.instance.load());
    }

    notifyListeners();
    return connected;
  }

  bool _pinging = false;

  Future<void> measurePing() async {
    if (_pinging) return;
    _pinging = true;
    try {
      await _probeUrl(baseUrl);
      notifyListeners();
    } finally {
      _pinging = false;
    }
  }

  Future<String?> discover() async {
    for (final candidate in await _serverCandidates()) {
      if (await _probeUrl(candidate.url) != null) return candidate.url;
    }
    return null;
  }

  Future<Map<String, dynamic>> getJson(
    String path, [
    Map<String, String>? query,
  ]) async {
    final response = await http
        .get(uri(path, query), headers: _apiHeaders)
        .timeout(const Duration(seconds: 40));

    if (response.statusCode != 200) {
      throw Exception('Server returned ${response.statusCode}');
    }

    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body,
  ) async {
    final response = await http
        .post(
          uri(path),
          headers: {..._apiHeaders, 'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 30));

    if (response.statusCode != 200) {
      throw Exception('Server returned ${response.statusCode}');
    }

    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  String _url(String path, Map<String, String> query) =>
      uri(path, {...query, 'auth': authToken}).toString();

  String absolute(String path) {
    if (path.isEmpty) return '';
    if (path.startsWith('http')) return path;
    return uri(path, {'auth': authToken}).toString();
  }

  String posterUrl(MediaItem item) =>
      _url('/api/poster', {'category': item.category, 'path': item.path});

  String bannerUrl(MediaItem item) => _url(
        '/api/poster',
        {'category': item.category, 'path': item.bannerPath ?? ''},
      );

  String streamUrl(String category, String path, {bool raw = false}) => _url(
        '/api/stream',
        {
          'category': category,
          'path': path,
          if (raw) 'raw': '1',
        },
      );

  String sceneUrl(
    String category,
    String path,
    num seconds, {
    int width = 1280,
  }) =>
      _url(
        '/api/scene',
        {
          'category': category,
          'path': path,
          'time': seconds.toStringAsFixed(0),
          'w': '$width',
        },
      );

  String subtitleUrl(String category, String path) =>
      _url('/api/subtitle', {'category': category, 'path': path});

  Future<LibraryPage> library({
    Industry? industry,
    MediaType? type,
    String q = '',
    int page = 1,
    int limit = 40,
    String? sort,
    String? order,
    bool recentOnly = false,
  }) async {
    final json = await getJson('/api/library', {
      'category': industry?.folder ?? 'all',
      'type': type == null ? 'all' : (type == MediaType.tv ? 'tv' : 'movie'),
      'q': q,
      'page': '$page',
      'limit': '$limit',
      if (sort != null) 'sort': sort,
      if (order != null) 'order': order,
      if (recentOnly) 'recent': '1',
    });

    final items = [
      for (final media in (json['items'] as List? ?? []))
        MediaItem.fromJson(media as Map<String, dynamic>),
    ];

    return LibraryPage(
      items,
      (json['total'] as num?)?.toInt() ?? items.length,
    );
  }

  Future<List<MediaItem>> comingSoon(Industry industry) async {
    final json = await getJson(
      '/api/coming-soon',
      {'category': industry.folder},
    );

    return [
      for (final media in (json['items'] as List? ?? []))
        MediaItem.fromJson(media as Map<String, dynamic>)..comingSoon = true,
    ];
  }

  Future<void> saveProgress({
    required String videoPath,
    required String title,
    required double position,
    required double duration,
  }) async {
    try {
      await postJson('/api/save-progress', {
        'videoPath': videoPath,
        'title': title,
        'position': position,
        'duration': duration,
      });
    } catch (_) {}
  }

  Future<List<ProgressEntry>> continueWatching(Industry industry) async {
    final json = await getJson('/api/get-userdata');
    final userData = json['userData'];
    final progress = userData is Map ? userData['progress'] : null;
    if (progress is! Map) return [];

    final seen = <String>{};
    final entries = <ProgressEntry>[];
    final existing = <String>{
      for (final v in progress.values)
        if (v is Map)
          '${v['videoPath']}'
              .replaceAll('\\', '/')
              .split('/')
              .where((s) => s.isNotEmpty)
              .join('/'),
    };
    final videoExt = RegExp(
      r'\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts)$',
      caseSensitive: false,
    );

    for (final value in progress.values) {
      if (value is! Map) continue;

      final videoPath = '${value['videoPath']}'.replaceAll('\\', '/');
      if (!seen.add(videoPath)) continue;

      var duration = (value['duration'] as num?)?.toDouble() ?? 0;
      var position = (value['position'] as num?)?.toDouble() ?? 0;

      if (duration > 100000) {
        duration /= 1000;
        position /= 1000;
      }

      if (duration <= 0) continue;

      final fraction = position / duration;
      if (fraction < 0.02 || fraction > 0.92) continue;

      var segments =
          videoPath.split('/').where((segment) => segment.isNotEmpty).toList();

      if (segments.length < 2 ||
          industryFromFolder(segments.first) != industry) {
        continue;
      }

      final moved = await _movedMovie(segments);
      if (moved != null) {
        final newVideoPath = moved.join('/');
        // the new location already has its own progress: never overwrite it
        if (existing.contains(newVideoPath)) continue;

        existing.add(newVideoPath);
        unawaited(
          saveProgress(
            videoPath: newVideoPath,
            title: '${value['title'] ?? moved.last}',
            position: (value['position'] as num?)?.toDouble() ?? 0,
            duration: (value['duration'] as num?)?.toDouble() ?? 0,
          ),
        );
        segments = moved;
      }

      final rest = segments.sublist(1);
      final tvIndex = rest.indexOf('TV Shows');

      final MediaItem item;
      final String filePath;

      if (tvIndex >= 0 && rest.length > tvIndex + 1) {
        item = MediaItem.make(
          category: segments.first,
          path: rest.take(tvIndex + 2).join('/'),
          type: MediaType.tv,
        );
        filePath = rest.join('/');
      } else {
        final folder = videoExt.hasMatch(rest.last)
            ? rest.sublist(0, rest.length - 1)
            : rest;
        if (folder.isEmpty) continue;

        item = MediaItem.make(
          category: segments.first,
          path: folder.join('/'),
          type: MediaType.movie,
        );
        filePath = folder.join('/');
      }

      entries.add(
        ProgressEntry(
          item: item,
          filePath: filePath,
          fraction: fraction,
          position: position,
          duration: duration,
          updated: DateTime.tryParse('${value['lastUpdated']}') ??
              DateTime.fromMillisecondsSinceEpoch(0),
        ),
      );
    }

    entries.sort((a, b) => b.updated.compareTo(a.updated));
    final byItem = <String>{};
    return entries.where((entry) => byItem.add(entry.item.id)).toList();
  }

  static const _markerFolders = ['1RECENTLY ADDED', '2COMINGSOON'];
  final Map<String, List<String>?> _movedCache = {};

  Future<bool?> _titleExists(String category, String path) async {
    try {
      final json = await getJson(
        '/api/title-info',
        {'category': category, 'path': path},
      );
      return json['success'] == true;
    } catch (_) {
      return null;
    }
  }

  /// Movie progress saved from inside 1RECENTLY ADDED / 2COMINGSOON: if that
  /// folder is gone and the title now sits one directory up, returns the new
  /// path segments (category first). Otherwise null.
  Future<List<String>?> _movedMovie(List<String> segments) async {
    final rest = segments.sublist(1);
    if (rest.contains('TV Shows')) return null;

    final at = rest.indexWhere(_markerFolders.contains);
    if (at < 0 || rest.length < at + 2) return null;

    final key = segments.join('/');
    if (_movedCache.containsKey(key)) return _movedCache[key];

    final category = segments.first;
    final oldFolder = rest.take(at + 2).join('/');
    final newParts = [...rest.sublist(0, at), ...rest.sublist(at + 1)];
    final newFolder = newParts.take(at + 1).join('/');

    final stillThere = await _titleExists(category, oldFolder);
    if (stillThere == null) return null; // couldn't tell, try again later

    List<String>? result;
    if (!stillThere) {
      final nowThere = await _titleExists(category, newFolder);
      if (nowThere == null) return null;
      if (nowThere) result = [category, ...newParts];
    }

    _movedCache[key] = result;
    return result;
  }

  Future<Map<String, double>> progressForShow(MediaItem show) async {
    try {
      final json = await getJson('/api/get-userdata');
      final userData = json['userData'];
      final progress = userData is Map ? userData['progress'] : null;
      if (progress is! Map) return {};

      final prefix = '${show.category}/'.replaceAll('\\', '/');
      final showPrefix = '${show.path}/'.replaceAll('\\', '/');
      final result = <String, double>{};

      for (final value in progress.values) {
        if (value is! Map) continue;

        final videoPath = '${value['videoPath']}'.replaceAll('\\', '/');
        if (!videoPath.startsWith(prefix)) continue;

        final relPath = videoPath.substring(prefix.length);
        if (!relPath.startsWith(showPrefix)) continue;

        var duration = (value['duration'] as num?)?.toDouble() ?? 0;
        var position = (value['position'] as num?)?.toDouble() ?? 0;

        if (duration > 100000) {
          duration /= 1000;
          position /= 1000;
        }

        if (duration <= 0) continue;

        final fraction = (position / duration).clamp(0.0, 1.0).toDouble();
        if (fraction < 0.02) continue;

        final existing = result[relPath];
        if (existing == null || fraction > existing) {
          result[relPath] = fraction;
        }
      }

      return result;
    } catch (_) {
      return {};
    }
  }
}

class LibraryPage {
  LibraryPage(this.items, this.total);

  final List<MediaItem> items;
  final int total;
}

class ProgressEntry {
  ProgressEntry({
    required this.item,
    required this.filePath,
    required this.fraction,
    required this.position,
    required this.duration,
    required this.updated,
  });

  final MediaItem item;
  final String filePath;
  final double fraction;
  final double position;
  final double duration;
  final DateTime updated;

  String get caption {
    if (item.isTv) {
      return filePath.split('/').last.replaceAll(RegExp(r'\.[^.]+$'), '');
    }

    final left = ((duration - position) / 60).round();
    return left >= 60 ? '${left ~/ 60}h ${left % 60}m left' : '${left}m left';
  }
}

class Episode {
  Episode({
    required this.number,
    required this.name,
    required this.path,
  });

  final int number;
  final String name;
  final String path;
  final ValueNotifier<int?> seconds = ValueNotifier<int?>(null);
  Future<void>? _loading;

  Future<void> loadRuntime(MediaItem item) => _loading ??= () async {
        try {
          final json = await Api.instance.getJson(
            '/api/runtime',
            {'category': item.category, 'path': path},
          );
          if (json['success'] == true) {
            seconds.value = (json['seconds'] as num).toInt();
          }
        } catch (_) {}
      }();
}

class Season {
  Season({
    required this.number,
    required this.name,
    required this.episodes,
    this.quality,
  });

  final int number;
  final String name;
  final List<Episode> episodes;
  final String? quality;
}

class MediaItem extends ChangeNotifier {
  MediaItem._(this.category, this.path, this.name, this.type);

  static final Map<String, MediaItem> _cache = {};

  factory MediaItem.make({
    required String category,
    required String path,
    required MediaType type,
    String? name,
    DateTime? modified,
    DateTime? release,
  }) {
    final item = _cache.putIfAbsent(
      '$category|$path',
      () => MediaItem._(category, path, name ?? path.split('/').last, type),
    );

    if (modified != null) item.modified = modified;
    if (release != null) item.releaseDate = release;
    return item;
  }

  factory MediaItem.fromJson(Map<String, dynamic> json) => MediaItem.make(
        category: '${json['category'] ?? ''}',
        path: '${json['path']}',
        name: '${json['name']}',
        type: json['type'] == 'tv' ? MediaType.tv : MediaType.movie,
        modified: json['mtime'] is num
            ? DateTime.fromMillisecondsSinceEpoch(
                (json['mtime'] as num).toInt(),
              )
            : null,
        release: DateTime.tryParse('${json['release'] ?? ''}')?.toLocal(),
      );

  final String category;
  final String path;
  final String name;
  final MediaType type;

  DateTime? modified;
  bool detailsLoaded = false;
  String description = '';
  String? yearText;
  String quality = '';
  Map<String, String> seasonQualities = const {};

  String qualityForSeason(String seasonName) =>
      seasonQualities[seasonName] ?? quality;
  String trailerId = '';
  String? bannerPath;
  List<String> subtitleLangs = [];
  bool hasVideo = true;
  int? seasonCount;
  int? runtimeSeconds;
  DateTime? releaseDate;
  bool comingSoon = false;
  String? watchPath;
  Industry? industryHint;

  String get id => '$category/$path';
  bool get isTv => type == MediaType.tv;
  String get typeLabel => isTv ? 'TV Show' : 'Movie';
  Industry? get industry => industryFromFolder(category) ?? industryHint;
  String get industryLabel => industry?.folder ?? '';

  String get title {
    final match =
        RegExp(r'^(.+?)\s*\(?(?:19\d{2}|20[0-3]\d)\)?\s*$').firstMatch(name);
    return match == null ? name : match.group(1)!.trim();
  }

  String get initial =>
      title.isEmpty ? '?' : title.substring(0, 1).toUpperCase();
  bool get hasSubtitles => subtitleLangs.isNotEmpty;
  bool get isReleased =>
      releaseDate == null || !releaseDate!.isAfter(DateTime.now());

  String? get yearDisplay {
    final text = yearText?.trim();

    if (text != null && text.isNotEmpty && text.toLowerCase() != 'n/a') {
      final open =
          RegExp(r'^((?:19|20)\d{2})\s*[-\u2013]\s*$').firstMatch(text);
      if (open != null) return '${open.group(1)} - Present';
      return text;
    }

    final match = RegExp(
      r'(?:\(((?:19|20)\d{2})\)|\s((?:19|20)\d{2}))\s*$',
    ).firstMatch(name);

    return match == null ? null : (match.group(1) ?? match.group(2));
  }

  int? get year {
    final text = yearDisplay;
    final match =
        text == null ? null : RegExp(r'(?:19|20)\d{2}').firstMatch(text);
    return match == null ? null : int.parse(match.group(0)!);
  }

  String? get runtimeLabel =>
      runtimeSeconds == null ? null : formatRuntime(runtimeSeconds!);

  static String _formatDate(DateTime date) {
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    return '${date.day} ${months[date.month - 1]} ${date.year}';
  }

  String get releaseLabel => releaseDate == null
      ? yearDisplay ?? 'Unknown'
      : _formatDate(releaseDate!);

  String? get badgeLabel =>
      releaseDate == null ? yearDisplay : _formatDate(releaseDate!);

  static const _palettes = [
    [Color(0xFF3B1B6B), Color(0xFFF472B6)],
    [Color(0xFF0F3D6B), Color(0xFF67E8F9)],
    [Color(0xFF4A1233), Color(0xFFFCA5A5)],
    [Color(0xFF1E1B4B), Color(0xFFA78BFA)],
    [Color(0xFF14394A), Color(0xFFFDE68A)],
    [Color(0xFF3F1D2E), Color(0xFFFB923C)],
  ];

  int get _seed => name.codeUnits.fold<int>(0, (a, b) => a + b);
  Color get colorA => _palettes[_seed % _palettes.length][0];
  Color get colorB => _palettes[_seed % _palettes.length][1];

  Future<void>? _detailsFuture;

  Future<void> loadDetails() => _detailsFuture ??= _fetchDetails();

  Future<void> _fetchDetails() async {
    try {
      final json = await Api.instance.getJson(
        '/api/title-info',
        {'category': category, 'path': path},
      );

      if (json['success'] == true) {
        description = '${json['description'] ?? ''}';
        final year = json['year'];
        yearText = year == null ? null : '$year'.trim();
        final rawQ = '${json['quality'] ?? ''}'.trim();
        quality = (rawQ.toUpperCase() == 'HD' || rawQ.toLowerCase() == 'null') ? '' : rawQ;
        final sq = json['seasonQualities'];
        if (sq is Map) {
          seasonQualities = {
            for (final e in sq.entries) '${e.key}': '${e.value}',
          };
        } else {
          seasonQualities = const {};
        }
        trailerId = '${json['trailer'] ?? ''}';
        bannerPath = json['banner'] as String?;
        subtitleLangs = [
          for (final subtitle in (json['subtitles'] as List? ?? []))
            '$subtitle',
        ];
        hasVideo = json['hasVideo'] != false;
        seasonCount = (json['seasons'] as num?)?.toInt();
        runtimeSeconds ??= (json['runtimeSeconds'] as num?)?.toInt();
        releaseDate ??=
            DateTime.tryParse('${json['release'] ?? ''}')?.toLocal();
      }
    } catch (_) {}

    detailsLoaded = true;
    notifyListeners();
  }

  Future<void>? _runtimeFuture;

  Future<void> loadRuntime() => _runtimeFuture ??= () async {
        if (isTv) return;
        await loadDetails();
        if (!hasVideo || runtimeSeconds != null) return;

        try {
          final json = await Api.instance.getJson(
            '/api/runtime',
            {'category': category, 'path': path},
          );
          if (json['success'] == true) {
            runtimeSeconds = (json['seconds'] as num).toInt();
            notifyListeners();
          }
        } catch (_) {}
      }();

  Future<List<Season>>? _seasonsFuture;

  Future<List<Season>> loadSeasons() => _seasonsFuture ??= () async {
        try {
          final json = await Api.instance.getJson(
            '/api/episodes',
            {'category': category, 'path': path},
          );

          return [
            for (final season in (json['seasons'] as List? ?? []))
              Season(
                number: (season['number'] as num).toInt(),
                name: '${season['name']}',
                quality: season['quality'] as String?,
                episodes: [
                  for (final episode in (season['episodes'] as List))
                    Episode(
                      number: (episode['number'] as num).toInt(),
                      name: '${episode['name']}',
                      path: '${episode['path']}',
                    ),
                ],
              ),
          ];
        } catch (_) {
          _seasonsFuture = null;
          return <Season>[];
        }
      }();
}

class Watchlist extends ChangeNotifier {
  Watchlist._();

  static final Watchlist instance = Watchlist._();

  final List<MediaItem> _items = [];
  List<MediaItem> get items => List.unmodifiable(_items);

  // Titles confirmed to exist at their saved path during this run.
  final Set<String> _verified = {};
  bool _relocating = false;

  bool contains(MediaItem item) => _items.any((entry) => entry.id == item.id);

  static String _norm(String p) =>
      p.replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');

  Future<void> load() async {
    try {
      final json = await Api.instance.getJson('/api/get-userdata');
      final userData = json['userData'];
      final list = userData is Map
          ? (userData['watchlist'] as List? ?? [])
          : <dynamic>[];
      final loaded = <MediaItem>[];

      for (final entry in list) {
        if (entry is! Map) continue;

        final raw =
            '${entry['itemPath'] ?? entry['path'] ?? ''}'.replaceAll('\\', '/');
        final segments =
            raw.split('/').where((segment) => segment.isNotEmpty).toList();
        if (segments.isEmpty) continue;

        var category = '${entry['category'] ?? ''}';
        var relativePath = segments.join('/');

        if (industryFromFolder(segments.first) != null && segments.length > 1) {
          if (category.isEmpty) category = segments.first;
          if (category == segments.first) {
            relativePath = segments.sublist(1).join('/');
          }
        }

        final isTv =
            entry['mediaType'] == 'tv' || relativePath.contains('TV Shows');
        final item = MediaItem.make(
          category: category,
          path: relativePath,
          type: isTv ? MediaType.tv : MediaType.movie,
        );

        item.watchPath = '${entry['path'] ?? relativePath}';
        item.industryHint ??= _industryFromPath(segments);
        loaded.add(item);
      }

      _items
        ..clear()
        ..addAll(loaded);
      notifyListeners();
      unawaited(_resolveIndustries(loaded));

      unawaited(_relocateMoved(loaded));
    } catch (_) {}
  }

  /// true = still at its saved path, false = gone from there, null = couldn't tell.
  Future<bool?> _exists(MediaItem item) async {
    try {
      final json = await Api.instance.getJson(
        '/api/title-info',
        {'category': item.category, 'path': item.path},
      );
      return json['success'] == true;
    } catch (_) {
      return null;
    }
  }

  /// Looks the title up by its folder name anywhere in the library.
  Future<MediaItem?> _find(MediaItem item) async {
    try {
      final page = await Api.instance.library(q: item.name, limit: 200);
      final wanted = item.name.toLowerCase();
      MediaItem? best;
      var bestScore = -1;

      for (final candidate in page.items) {
        if (candidate.name.toLowerCase() != wanted) continue;
        final score = (candidate.category == item.category ? 2 : 0) +
            (candidate.type == item.type ? 1 : 0);
        if (score > bestScore) {
          best = candidate;
          bestScore = score;
        }
      }

      return best;
    } catch (_) {
      return null;
    }
  }

  /// The path to store for the moved title, in the same style the entry already used.
  static String _movedPath(String oldKey, String oldCategory, MediaItem to) {
    final first = oldKey.split('/').first;
    final prefixed = oldKey.contains('/') &&
        industryFromFolder(first) != null &&
        (oldCategory.isEmpty || oldCategory == first);
    return prefixed ? '${to.category}/${to.path}' : to.path;
  }

  Future<void> _relocateMoved(List<MediaItem> loaded) async {
    if (_relocating) return;
    _relocating = true;

    try {
      final todo = [
        for (final item in loaded)
          if (!_verified.contains(item.id)) item,
      ];
      if (todo.isEmpty) return;

      final exists = await Future.wait(todo.map(_exists));
      final moves = <String, ({String path, String category})>{};

      for (var n = 0; n < todo.length; n++) {
        final item = todo[n];
        final here = exists[n];

        if (here == null) continue; // server hiccup, check again next time
        if (here) {
          _verified.add(item.id);
          continue;
        }

        final found = await _find(item);
        if (found == null) continue; // not in the library now: keep it saved as is

        final oldKey = _norm(item.watchPath ?? item.path);
        final newPath = _movedPath(oldKey, item.category, found);
        moves[oldKey] = (path: newPath, category: found.category);

        final at = _items.indexWhere((e) => identical(e, item));
        final duplicate = _items.any((e) => e.id == found.id && !identical(e, item));
        if (at >= 0) {
          if (duplicate) {
            _items.removeAt(at);
          } else {
            found.watchPath = newPath;
            _items[at] = found;
          }
        }
        _verified.add(found.id);
      }

      if (moves.isEmpty) return;
      notifyListeners();
      await _persist(moves);
    } catch (_) {
    } finally {
      _relocating = false;
    }
  }

  /// Saves the new locations on the server (re-reads the list first so nothing
  /// added or removed in the meantime is lost, and keeps the saved order).
  Future<void> _persist(Map<String, ({String path, String category})> moves) async {
    try {
      final json = await Api.instance.getJson('/api/get-userdata');
      final userData = json['userData'];
      final list = userData is Map
          ? (userData['watchlist'] as List? ?? [])
          : <dynamic>[];

      String keyOf(Map e) => _norm('${e['path'] ?? e['itemPath'] ?? ''}');

      final untouched = <String>{
        for (final e in list)
          if (e is Map && !moves.containsKey(keyOf(e))) keyOf(e),
      };

      final out = <dynamic>[];
      var changed = false;

      for (final e in list) {
        if (e is! Map) {
          out.add(e);
          continue;
        }

        final move = moves[keyOf(e)];
        if (move == null) {
          out.add(e);
          continue;
        }

        changed = true;
        if (untouched.contains(_norm(move.path))) continue; // already saved there

        e['path'] = move.path;
        if (e.containsKey('itemPath')) e['itemPath'] = move.path;
        e['category'] = move.category;
        untouched.add(_norm(move.path));
        out.add(e);
      }

      if (changed) {
        await Api.instance.postJson('/api/save-userdata', {'watchlist': out});
      }
    } catch (_) {}
  }

  static Industry? _industryFromPath(List<String> segments) {
    for (final segment in segments) {
      final industry = industryFromFolder(segment);
      if (industry != null) return industry;
    }
    return null;
  }

  final Set<String> _industryTried = {};

  /// Titles saved without a Hollywood/Bollywood category would vanish from those
  /// filters, so work the category out from the library by folder name.
  Future<void> _resolveIndustries(List<MediaItem> loaded) async {
    var changed = false;

    for (final item in loaded) {
      if (item.industry != null || !_industryTried.add(item.id)) continue;

      try {
        final page = await Api.instance.library(q: item.name, limit: 200);
        final wanted = item.name.toLowerCase();

        for (final candidate in page.items) {
          if (candidate.name.toLowerCase() == wanted &&
              candidate.industry != null) {
            item.industryHint = candidate.industry;
            changed = true;
            break;
          }
        }
      } catch (_) {
        _industryTried.remove(item.id); // try again on the next load
      }
    }

    if (changed) notifyListeners();
  }

  Future<void> toggle(MediaItem item) async {
    final had = contains(item);

    if (had) {
      _items.removeWhere((entry) => entry.id == item.id);
    } else {
      _items.insert(0, item);
    }

    notifyListeners();

    try {
      await Api.instance.postJson(
        had ? '/api/watchlist-remove' : '/api/watchlist-add',
        {
          'path': had ? (item.watchPath ?? item.path) : item.path,
          'name': item.title,
          'type': 'directory',
          'category': item.category,
          'mediaType': item.isTv ? 'tv' : 'movie',
        },
      );
    } catch (_) {}
  }
}
