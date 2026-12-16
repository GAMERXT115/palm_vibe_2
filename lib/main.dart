import 'package:http/http.dart' as http;
import 'platform_env.dart';
import 'profile_packs/profile_pack.dart';
import 'dart:async';
import 'dart:convert' show base64, jsonDecode, utf8;
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'accessibility.dart';
import 'api.dart';
import 'desktop_notify.dart';
import 'downloads.dart';
import 'firebase_options.dart';
import 'home.dart';
import 'login.dart';
import 'miniplayer.dart';
import 'player.dart';
import 'social.dart';
import 'updater.dart';
import 'splash_screen.dart';
import 'watchlist.dart';
import 'widgets.dart';

/// True while the Face ID screen is blocking the app.
final ValueNotifier<bool> appLocked = ValueNotifier<bool>(false);

class _Qbt {
  static Future<dynamic> get(
    String route, [
    Map<String, String>? query,
  ]) async {
    var base = Api.instance.baseUrl.trim();
    if (!base.startsWith('http')) base = 'http://$base';
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }

    final uri = Uri.parse('$base$route').replace(queryParameters: query);
    final token = base64.encode(
      utf8.encode('${Api.instance.username}:${Api.instance.password}'),
    );
    final response = await http.get(
      uri,
      headers: {
        'Authorization': 'Basic $token',
        'ngrok-skip-browser-warning': 'true',
      },
    ).timeout(const Duration(seconds: 10));

    if (response.statusCode != 200) {
      throw 'Server answered ${response.statusCode}';
    }

    final json = jsonDecode(utf8.decode(response.bodyBytes));
    if (json is Map && json['success'] == true) return json['data'];
    throw 'Unexpected reply from server';
  }

  static String bytes(num value) {
    if (value < 1024) return '${value.toInt()} B';

    const units = ['KB', 'MB', 'GB', 'TB'];
    var amount = value / 1024;
    var unit = 0;

    while (amount >= 1024 && unit < units.length - 1) {
      amount /= 1024;
      unit++;
    }

    final decimals = amount >= 100
        ? 0
        : amount >= 10
            ? 1
            : 2;
    return '${amount.toStringAsFixed(decimals)} ${units[unit]}';
  }

  static String speed(num value) => '${bytes(value)}/s';

  static String eta(num value) {
    if (value >= 8640000) return '∞';

    final seconds = value.toInt();
    final days = seconds ~/ 86400;
    final hours = (seconds % 86400) ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;

    if (days > 0) return '${days}d ${hours}h';
    if (hours > 0) return '${hours}h ${minutes}m';
    if (minutes > 0) return '${minutes}m';
    return '<1m';
  }

  static String status(String value) {
    switch (value) {
      case 'downloading':
        return 'Downloading';
      case 'forcedDL':
        return '[F] Downloading';
      case 'metaDL':
      case 'forcedMetaDL':
        return 'Downloading metadata';
      case 'stalledDL':
        return 'Stalled';
      case 'uploading':
      case 'stalledUP':
        return 'Seeding';
      case 'forcedUP':
        return '[F] Seeding';
      case 'pausedDL':
      case 'stoppedDL':
        return 'Stopped';
      case 'pausedUP':
      case 'stoppedUP':
        return 'Completed';
      case 'queuedDL':
      case 'queuedUP':
        return 'Queued';
      case 'checkingDL':
      case 'checkingUP':
      case 'checkingResumeData':
        return 'Checking';
      case 'allocating':
        return 'Allocating';
      case 'moving':
        return 'Moving';
      case 'error':
        return 'Error';
      case 'missingFiles':
        return 'Missing files';
      default:
        return value.isEmpty ? 'Unknown' : value;
    }
  }
}

class QbtTempScreen extends StatefulWidget {
  const QbtTempScreen({super.key});

  @override
  State<QbtTempScreen> createState() => _QbtTempScreenState();
}

class _QbtTempScreenState extends State<QbtTempScreen> {
  List<dynamic>? _torrents;
  String? _error;
  Timer? _timer;
  bool _busy = false;
  String _sortKey = 'down';
  bool _desc = true;
  bool _qbtPaused = false;
  String _searchQuery = '';
  final TextEditingController _searchCtl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final Map<String, List<double>> _speedHistory = {};

  static const _textColumns = {'name', 'category'};
  static const double _wPoster = 104;
  static const double _wProg = 210;
  static const double _wSeeds = 90;
  static const double _wPeers = 90;
  static const double _wDown = 136;
  static const double _wCat = 96;
  static const double _wEta = 84;
  static const double _minWidth = 1160;

  void _sortBy(String key) {
    setState(() {
      if (_sortKey == key) {
        _desc = !_desc;
      } else {
        _sortKey = key;
        _desc = !_textColumns.contains(key);
      }
    });
  }

  num _n(Map<String, dynamic> torrent, String key) =>
      (torrent[key] ?? 0) as num;

  List<Map<String, dynamic>> _sorted(List<dynamic> raw) {
    final items = [
      for (final item in raw) Map<String, dynamic>.from(item as Map),
    ];

    String text(Map<String, dynamic> torrent, String key) =>
        '${torrent[key] ?? ''}'.toLowerCase();

    num etaOf(Map<String, dynamic> torrent) =>
        _n(torrent, 'progress') >= 1 ? 8640001 : _n(torrent, 'eta');

    int compare(Map<String, dynamic> a, Map<String, dynamic> b) {
      switch (_sortKey) {
        case 'name':
          return text(a, 'name').compareTo(text(b, 'name'));
        case 'progress':
          return _n(a, 'progress').compareTo(_n(b, 'progress'));
        case 'seeds':
          return _n(a, 'num_seeds').compareTo(_n(b, 'num_seeds'));
        case 'peers':
          return _n(a, 'num_leechs').compareTo(_n(b, 'num_leechs'));
        case 'down':
          return _n(a, 'dlspeed').compareTo(_n(b, 'dlspeed'));
        case 'category':
          return text(a, 'category').compareTo(text(b, 'category'));
        case 'eta':
          return etaOf(a).compareTo(etaOf(b));
      }
      return 0;
    }

    items.sort((a, b) {
      final result = compare(a, b);
      if (result != 0) return _desc ? -result : result;
      return text(a, 'name').compareTo(text(b, 'name'));
    });

    return items;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleKey);
    _load();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _load());
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKey);
    _timer?.cancel();
    _searchCtl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _focusSearch() {
    _searchFocus.requestFocus();
    _searchCtl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _searchCtl.text.length,
    );
  }

  bool _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final kb = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyF && kb.isControlPressed) {
      _focusSearch();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        (_searchFocus.hasFocus || _searchQuery.isNotEmpty)) {
      _searchCtl.clear();
      _searchFocus.unfocus();
      setState(() => _searchQuery = '');
      return true;
    }
    return false;
  }

  Future<void> _load() async {
    if (_busy) return;
    _busy = true;

    try {
      final results = await Future.wait([
        _Qbt.get('/api/qbt/torrents'),
        _Qbt.get('/api/qbt/maindata', {'rid': '0'}).catchError((_) => null),
      ]);
      if (mounted) {
        final list = results[0] as List<dynamic>;
        final maindata = results[1];
        final ss = (maindata is Map && maindata['server_state'] is Map)
            ? maindata['server_state'] as Map
            : const <String, dynamic>{};

        for (final raw in list) {
          if (raw is Map) {
            final key = '${raw['hash'] ?? raw['name'] ?? ''}';
            final spd = ((raw['dlspeed'] ?? 0) as num).toDouble();
            final hist = _speedHistory.putIfAbsent(key, () => <double>[]);
            hist.add(spd);
            if (hist.length > 45) hist.removeAt(0);
          }
        }

        final sessionPaused = ss['session_state'] == true;
        final conn = '${ss['connection_status'] ?? ''}';

        final nonForced = list.where((t) {
          if (t is! Map) return false;
          final st = '${t['state'] ?? ''}';
          return st != 'forcedDL' && st != 'forcedUP' && st != 'forcedMetaDL';
        }).toList();

        final pausedCount = nonForced.where((t) {
          final st = '${(t as Map)['state'] ?? ''}';
          return st == 'pausedDL' ||
              st == 'stoppedDL' ||
              st == 'pausedUP' ||
              st == 'stoppedUP';
        }).length;

        final activeDlCount = nonForced.where((t) {
          final st = '${(t as Map)['state'] ?? ''}';
          return st == 'downloading' || st == 'metaDL' || st == 'stalledDL';
        }).length;

        final isPaused = sessionPaused ||
            conn == 'disconnected' ||
            (pausedCount > 0 && activeDlCount == 0);

        setState(() {
          _torrents = list;
          _qbtPaused = isPaused;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      _busy = false;
    }
  }

  Widget _cell(
    String value,
    double width, {
    bool right = false,
    bool dim = false,
  }) {
    return SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: right ? TextAlign.right : TextAlign.left,
          style: dim ? bodyStyle(13, color: AppColors.textDim) : bodyStyle(13),
        ),
      ),
    );
  }

  Widget _headerLabel(String label, String key) {
    final active = _sortKey == key;

    return InkWell(
      onTap: () => _sortBy(key),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: active
                    ? bodyStyle(13, weight: FontWeight.w800)
                    : bodyStyle(13, color: AppColors.textDim),
              ),
            ),
            if (active)
              Icon(
                _desc
                    ? Icons.arrow_drop_down_rounded
                    : Icons.arrow_drop_up_rounded,
                size: 18,
                color: AppColors.primary,
              ),
          ],
        ),
      ),
    );
  }

  Widget _headerCell(
    String label,
    String key,
    double width, {
    bool right = false,
  }) {
    return SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Align(
          alignment: right ? Alignment.centerRight : Alignment.centerLeft,
          child: _headerLabel(label, key),
        ),
      ),
    );
  }

  Widget _header() {
    return Container(
      color: AppColors.surface,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          SizedBox(
            width: _wPoster,
            child: Text(
              'Poster',
              style: bodyStyle(13, color: AppColors.textDim),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 14),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _headerLabel('Name / Size', 'name'),
              ),
            ),
          ),
          _headerCell('Progress', 'progress', _wProg),
          _headerCell('Seeds', 'seeds', _wSeeds, right: true),
          _headerCell('Peers', 'peers', _wPeers, right: true),
          _headerCell('Down Speed', 'down', _wDown, right: true),
          _headerCell('Category', 'category', _wCat),
          _headerCell('ETA', 'eta', _wEta, right: true),
        ],
      ),
    );
  }

  ({String label, Color bg, Color border}) _statusBadge(
    String state,
    double progress,
  ) {
    final text = _Qbt.status(state);
    final isError = state == 'missingFiles' || state == 'error';
    final isSeeding =
        state == 'uploading' || state == 'stalledUP' || state == 'forcedUP';
    final isDone = progress >= 1.0 ||
        state == 'pausedUP' ||
        state == 'stoppedUP' ||
        state == 'queuedUP' ||
        state == 'checkingUP';
    final isDownloading = state == 'downloading' ||
        state == 'forcedDL' ||
        state == 'metaDL' ||
        state == 'forcedMetaDL';

    if (isError) {
      return (
        label: text,
        bg: Colors.redAccent.shade400.withAlpha(235),
        border: Colors.redAccent.shade100.withAlpha(160),
      );
    }
    if (isSeeding) {
      return (
        label: text,
        bg: Colors.blueAccent.shade400.withAlpha(235),
        border: Colors.lightBlueAccent.withAlpha(160),
      );
    }
    if (isDone) {
      return (
        label: text,
        bg: AppColors.green.withAlpha(235),
        border: Colors.lightGreenAccent.withAlpha(140),
      );
    }
    if (isDownloading) {
      return (
        label: text,
        bg: AppColors.primary.withAlpha(235),
        border: AppColors.primaryLight.withAlpha(160),
      );
    }
    if (state == 'stalledDL') {
      return (
        label: text,
        bg: Colors.blueGrey.shade700.withAlpha(235),
        border: Colors.white.withAlpha(95),
      );
    }
    return (
      label: text,
      bg: Colors.black.withAlpha(200),
      border: Colors.white.withAlpha(55),
    );
  }

  Widget _row(Map<String, dynamic> torrent) {
    final torrentName = '${torrent['name'] ?? ''}';
    final key = '${torrent['hash'] ?? torrentName}';
    final progress = ((torrent['progress'] ?? 0) as num)
        .toDouble()
        .clamp(0.0, 1.0)
        .toDouble();
    final downloadSpeed = (torrent['dlspeed'] ?? 0) as num;
    final etaSeconds = (torrent['eta'] ?? 8640000) as num;
    final size = (torrent['size'] ?? 0) as num;
    final rawCompleted =
        (torrent['completed'] ?? torrent['downloaded'] ?? -1) as num;
    final doneBytes = rawCompleted >= 0 ? rawCompleted : (size * progress);
    final state = '${torrent['state'] ?? ''}';
    final badge = _statusBadge(state, progress);

    final seeds =
        '${torrent['num_seeds'] ?? 0} (${torrent['num_complete'] ?? 0})';
    final peers =
        '${torrent['num_leechs'] ?? 0} (${torrent['num_incomplete'] ?? 0})';

    final posterUrl = Api.instance.uri(
      '/api/qbt/poster',
      {'name': torrentName, 'auth': Api.instance.authToken, 'v': '7'},
    ).toString();

    final percent = progress >= 1
        ? '100%'
        : '${((progress * 1000).floor() / 10).toStringAsFixed(1)}%';

    final sizeLine = size > 0
        ? '${_Qbt.bytes(doneBytes)} / ${_Qbt.bytes(size)}'
        : (doneBytes > 0 ? _Qbt.bytes(doneBytes) : 'Unknown size');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: _wPoster,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Builder(
                builder: (pCtx) => MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () {
                      final box = pCtx.findRenderObject() as RenderBox?;
                      if (box != null && box.hasSize) {
                        _showQbtPosterZoom(context, posterUrl,
                            box.localToGlobal(Offset.zero) & box.size);
                      }
                    },
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: SizedBox(
                        width: 92,
                        height: 138,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.network(
                              posterUrl,
                              headers: Api.instance.headers,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, __, ___) => Container(
                                color: AppColors.surfaceHigh,
                                child: const Icon(
                                  Icons.movie_outlined,
                                  size: 32,
                                  color: AppColors.textDim,
                                ),
                              ),
                            ),
                            Positioned.fill(
                              child: IgnorePointer(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: Colors.white.withAlpha(32),
                                    ),
                                    gradient: LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.center,
                                      colors: [
                                        Colors.black.withAlpha(140),
                                        Colors.transparent,
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Positioned(
                              top: 6,
                              left: 6,
                              right: 6,
                              child: Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: badge.bg,
                                  borderRadius: BorderRadius.circular(7),
                                  border:
                                      Border.all(color: badge.border, width: 1),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black54,
                                      blurRadius: 6,
                                      offset: Offset(0, 2),
                                    ),
                                  ],
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.center,
                                  child: Text(
                                    badge.label,
                                    maxLines: 1,
                                    softWrap: false,
                                    style: bodyStyle(
                                      10,
                                      weight: FontWeight.w800,
                                      color: Colors.white,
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
                ),
              ),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 14, right: 8),
              child: SizedBox(
                height: 138,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.start,
                  children: [
                    const SizedBox(height: 4),
                    SizedBox(
                      width: double.infinity,
                      child: Text(
                        torrentName,
                        maxLines: 2,
                        softWrap: true,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(
                          15.5,
                          weight: FontWeight.w800,
                          height: 1.25,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceHigh,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.line),
                      ),
                      child: Text(
                        sizeLine,
                        style: bodyStyle(
                          12.5,
                          weight: FontWeight.w700,
                          color: AppColors.primaryLight,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SizedBox(
            width: _wProg,
            child: Padding(
              padding: const EdgeInsets.only(left: 12),
              child: _QbtWavyProgressBar(
                fraction: progress,
                samples: _speedHistory[key] ?? const [],
                label: percent,
                completed: progress >= 1.0,
              ),
            ),
          ),
          _cell(seeds, _wSeeds, right: true),
          _cell(peers, _wPeers, right: true),
          _cell(
            downloadSpeed > 0 ? _Qbt.speed(downloadSpeed) : '',
            _wDown,
            right: true,
          ),
          _cell('${torrent['category'] ?? ''}', _wCat),
          _cell(
            progress >= 1 ? '' : _Qbt.eta(etaSeconds),
            _wEta,
            right: true,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final torrents = _torrents;
    late final Widget body;

    if (torrents == null && _error != null) {
      body = Center(
        child: Text(
          _error!,
          style: bodyStyle(14, color: Colors.redAccent),
        ),
      );
    } else if (torrents == null) {
      body = const Center(child: CircularProgressIndicator());
    } else if (torrents.isEmpty) {
      body = Center(
        child: Text(
          'No torrents.',
          style: bodyStyle(15, color: AppColors.textDim),
        ),
      );
    } else {
      final q = _searchQuery.trim().toLowerCase();
      final filtered = q.isEmpty
          ? torrents
          : torrents.where((t) {
              if (t is! Map) return false;
              final name = '${t['name'] ?? ''}'.toLowerCase();
              final cat = '${t['category'] ?? ''}'.toLowerCase();
              return name.contains(q) || cat.contains(q);
            }).toList();
      final rows = _sorted(filtered);

      body = LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth < _minWidth
              ? _minWidth
              : constraints.maxWidth;

          return SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              height: constraints.maxHeight,
              child: Column(
                children: [
                  _header(),
                  const Divider(height: 1, color: AppColors.line),
                  Expanded(
                    child: ListView.separated(
                      itemCount: rows.length,
                      separatorBuilder: (_, __) =>
                          const Divider(height: 1, color: AppColors.line),
                      itemBuilder: (_, index) => _row(rows[index]),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    }

    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Column(
        children: [
          Container(
            height: 52,
            decoration: const BoxDecoration(
              color: AppColors.bg,
              border: Border(bottom: BorderSide(color: AppColors.line)),
            ),
            child: Stack(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: DragToMoveArea(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 20),
                          child: Row(
                            children: [
                              Image.asset(
                                AppConfig.logoAsset,
                                width: 28,
                                height: 28,
                                errorBuilder: (_, __, ___) => const Icon(
                                  Icons.play_circle_fill_rounded,
                                  size: 28,
                                  color: AppColors.primary,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Padding(
                                padding: const EdgeInsets.only(top: 3),
                                child: Text(
                                  AppConfig.appName,
                                  style: GoogleFonts.meddon(
                                    fontSize: 17.5,
                                    height: 1.1,
                                    color: Colors.white,
                                    shadows: const [
                                      Shadow(
                                        color: Color(0x88E040FB),
                                        blurRadius: 12,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const AppUpdateButton(),
                    const _PingIndicator(),
                    if (PlatformEnv.isDesktop) ...[
                      const SizedBox(width: 10),
                      const WindowButtons(),
                    ],
                  ],
                ),
                Center(
                  child: SizedBox(
                    width: 380,
                    height: 38,
                    child: TextField(
                      controller: _searchCtl,
                      focusNode: _searchFocus,
                      onChanged: (v) => setState(() => _searchQuery = v),
                      style: bodyStyle(14),
                      decoration: InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: AppColors.surface,
                        hintText: PlatformEnv.isDesktop
                            ? 'Search torrents or category...  (Ctrl+F)'
                            : 'Search torrents or category...',
                        hintStyle: bodyStyle(13.5, color: AppColors.textDim),
                        prefixIcon: const Icon(Icons.search_rounded, size: 20),
                        suffixIcon: _searchQuery.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear search',
                                icon: const Icon(Icons.close_rounded, size: 18),
                                onPressed: () {
                                  _searchCtl.clear();
                                  setState(() => _searchQuery = '');
                                },
                              ),
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 10),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999),
                          borderSide: const BorderSide(color: AppColors.line),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999),
                          borderSide:
                              const BorderSide(color: AppColors.primary),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Container(
            height: 56,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: const BoxDecoration(
              color: AppColors.bg,
              border: Border(bottom: BorderSide(color: AppColors.line)),
            ),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Back',
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.arrow_back_rounded, size: 22),
                ),
                const SizedBox(width: 6),
                Text('Downloading', style: displayStyle(20)),
                const Spacer(),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: _qbtPaused
                        ? Colors.amber.withAlpha(38)
                        : AppColors.green.withAlpha(42),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: _qbtPaused
                          ? Colors.amberAccent.withAlpha(150)
                          : Colors.lightGreenAccent.withAlpha(140),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _qbtPaused
                              ? Colors.amberAccent
                              : Colors.lightGreenAccent,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _qbtPaused ? 'Paused' : 'Active',
                        style: displayStyle(
                          14.5,
                          color: _qbtPaused ? Colors.amberAccent : Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: body),
        ],
      ),
    );
  }
}

class _QbtWavyProgressBar extends StatelessWidget {
  const _QbtWavyProgressBar({
    required this.fraction,
    required this.samples,
    required this.label,
    this.completed = false,
  });

  final double fraction;
  final List<double> samples;
  final String label;
  final bool completed;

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
              painter: _QbtWavySpeedPainter(
                fraction: fraction,
                samples: List<double>.of(samples),
                completed: completed,
              ),
            ),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(12.5, weight: FontWeight.w800).copyWith(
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

class _QbtWavySpeedPainter extends CustomPainter {
  _QbtWavySpeedPainter({
    required this.fraction,
    required this.samples,
    this.completed = false,
  });

  final double fraction;
  final List<double> samples;
  final bool completed;

  @override
  void paint(Canvas canvas, Size size) {
    if (fraction <= 0.001) return;
    final fillW = (size.width * fraction).clamp(0.0, size.width);
    final topColor = completed ? AppColors.green : const Color(0xFFE040FB);
    final baseColor = completed ? AppColors.green : AppColors.primary;

    final trackFill = Paint()..color = baseColor.withAlpha(36);
    canvas.drawRect(Rect.fromLTWH(0, 0, fillW, size.height), trackFill);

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
      final rel = spread > peak * 0.12
          ? ((raw - floor * 0.65) / (peak * 1.15 - floor * 0.65))
          : (raw / (peak * 1.25));
      final ripple = math.sin(i * 0.55) * 0.11 + math.cos(i * 0.28) * 0.06;
      final norm = completed ? 0.72 : (rel + ripple).clamp(0.22, 0.88);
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

    final waveFill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          topColor.withAlpha(225),
          baseColor.withAlpha(150),
          baseColor.withAlpha(35),
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(Rect.fromLTWH(0, 0, fillW, size.height));
    canvas.drawPath(wavePath, waveFill);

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
      ..color = topColor.withAlpha(160);
    canvas.drawPath(strokePath, glowPaint);

    final linePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..color = Colors.white.withAlpha(210);
    canvas.drawPath(strokePath, linePaint);

    final edgePaint = Paint()
      ..strokeWidth = 2.0
      ..color = Colors.white.withAlpha(160);
    canvas.drawLine(
        Offset(fillW, 2), Offset(fillW, size.height - 2), edgePaint);
  }

  @override
  bool shouldRepaint(covariant _QbtWavySpeedPainter oldDelegate) => true;
}

void _showQbtPosterZoom(BuildContext context, String url, Rect startRect) {
  Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: false,
    barrierDismissible: true,
    barrierColor: Colors.black.withAlpha(215),
    transitionDuration: const Duration(milliseconds: 380),
    reverseTransitionDuration: const Duration(milliseconds: 300),
    pageBuilder: (context, anim, _) {
      final c = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic);
      final s = MediaQuery.of(context).size;
      final h = math.min(s.height * 0.84, s.width * 0.84 * 1.5);
      final endRect = Rect.fromCenter(
          center: Offset(s.width / 2, s.height / 2),
          width: h * 2 / 3,
          height: h);
      return Focus(
        autofocus: true,
        onKeyEvent: (_, e) {
          if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
            Navigator.of(context).pop();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => Navigator.of(context).pop(),
          child: AnimatedBuilder(
            animation: c,
            builder: (_, __) {
              final r = Rect.lerp(startRect, endRect, c.value)!;
              return Stack(children: [
                Positioned.fromRect(
                  rect: r,
                  child: GestureDetector(
                    onTap: () {},
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12 + 10 * c.value),
                      child: Image.network(url,
                          headers: Api.instance.headers,
                          fit: BoxFit.cover,
                          gaplessPlayback: true),
                    ),
                  ),
                ),
              ]);
            },
          ),
        ),
      );
    },
  ));
}

class OfflineDownloadsPage extends StatelessWidget {
  const OfflineDownloadsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Column(
        children: [
          Container(
            height: 44,
            decoration: const BoxDecoration(
              color: AppColors.bg,
              border: Border(bottom: BorderSide(color: AppColors.line)),
            ),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Back',
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.arrow_back_rounded, size: 20),
                ),
                Image.asset(
                  AppConfig.logoAsset,
                  width: 22,
                  height: 22,
                  errorBuilder: (_, __, ___) => const Icon(
                    Icons.play_circle_fill_rounded,
                    size: 22,
                    color: AppColors.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: DragToMoveArea(
                    child: Text(AppConfig.appName, style: bodyStyle(12.5)),
                  ),
                ),
                if (PlatformEnv.isDesktop) const WindowButtons(height: 44),
              ],
            ),
          ),
          const Expanded(child: DownloadsScreen()),
        ],
      ),
    );
  }
}

Future<Widget> _bootApp() async {
  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );
  MediaKit.ensureInitialized();
  await Downloads.instance.init();
  await PlayerPrefs.instance.load();
  await DesktopNotch.instance.load();
  unawaited(DesktopNotify.instance.init());
  await Api.instance.load();
  await SessionGate.load();
  await ProfileStore.instance.loadCached();
  await ProfilePackRegistry.refreshFromServer(force: true);
  if (Api.instance.username.isNotEmpty) {
    unawaited(ProfileStore.instance.refresh());
  }
  AppUpdateService.instance.start();
  return const PalmVibeApp();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prevOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    final msg = '${details.exception}';
    if (msg.contains('completeError') || msg.contains('no_sleep.js')) return;
    prevOnError?.call(details);
  };
  ProfilePackRegistry.refreshFromServer();
  WidgetsFlutterBinding.ensureInitialized();
  if (PlatformEnv.isDesktop) {
    await windowManager.ensureInitialized();
  }
  await SplashWindow.prepare();

  runApp(
    MaterialApp(
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      color: Colors.transparent,
      theme: buildTheme(),
      home: SplashLauncher(
        boot: _bootApp,
        onOfflineDownloads: (_) => const OfflineDownloadsPage(),
      ),
    ),
  );
}

class _DesktopScrollBehavior extends MaterialScrollBehavior {
  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}

class PalmVibeApp extends StatelessWidget {
  const PalmVibeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      scrollBehavior: _DesktopScrollBehavior(),
      navigatorKey: appNavigatorKey,
      builder: (context, child) {
        final notch = DesktopNotch.instance;

        return ListenableBuilder(
          listenable: notch,
          builder: (context, _) {
            final inNotch = notch.active;
            final size = notch.appSize;

            return Stack(
              children: [
                Offstage(
                  offstage: inNotch,
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    minWidth: inNotch ? size.width : null,
                    maxWidth: inNotch ? size.width : null,
                    minHeight: inNotch ? size.height : null,
                    maxHeight: inNotch ? size.height : null,
                    child: RepaintBoundary(
                      key: notch.boundaryKey,
                      child: child ?? const SizedBox.shrink(),
                    ),
                  ),
                ),
                if (!inNotch)
                  Positioned.fill(
                    // hide miniplayer on switch user / sign out / reconnecting
                    child: ListenableBuilder(
                      listenable: Listenable.merge([
                        appLocked,
                        SessionGate.switching,
                        SessionGate.signedOut,
                        SocialService.instance.reconnectingOverlay,
                      ]),
                      builder: (context, _) {
                        if (appLocked.value ||
                            SessionGate.switching.value ||
                            SessionGate.signedOut.value ||
                            SocialService.instance.reconnectingOverlay.value) {
                          return const SizedBox.shrink();
                        }
                        return ValueListenableBuilder<bool>(
                          valueListenable: SocialService.instance.panelOpen,
                          builder: (context, open, _) =>
                              TweenAnimationBuilder<double>(
                            tween: Tween<double>(
                              end: open ? SocialPanel.pushAmount : 0,
                            ),
                            duration: const Duration(milliseconds: 360),
                            curve: Curves.easeOutCubic,
                            builder: (context, push, _) => MiniPlayerHost(
                              safeArea:
                                  EdgeInsets.fromLTRB(20, 112, 20 + push, 24),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                if (!inNotch)
                  Positioned.fill(
                    child: ValueListenableBuilder<bool>(
                      valueListenable: appLocked,
                      builder: (_, locked, __) => locked
                          ? const SizedBox.shrink()
                          : const SocialOverlay(),
                    ),
                  ),
                if (!inNotch) const AppUpdateOverlay(),
                if (inNotch) const Positioned.fill(child: NotchScreen()),
              ],
            );
          },
        );
      },
      home: const _AppFlow(),
    );
  }
}

class _AppFlow extends StatefulWidget {
  const _AppFlow();

  @override
  State<_AppFlow> createState() => _AppFlowState();
}

class _AppFlowState extends State<_AppFlow> {
  static const Duration _graceDuration = Duration(seconds: 4);

  bool _confirmed = false;
  bool _addingAccount = false;
  bool _biometricPending = false;
  String? _verifyingUser;
  String? _confirmError;

  Timer? _graceTimer;
  bool _timedOut = false;
  bool _wasPlayingBeforeTimeout = false;

  @override
  void initState() {
    super.initState();
    Api.instance.addListener(_onConnectionChanged);
    PlayerHub.instance.addListener(_onPlayerChanged);

    final accounts = SessionGate.savedAccounts.value;
    if ((PlatformEnv.isIOS || PlatformEnv.isAndroid) &&
        SessionGate.rememberMe &&
        accounts.isNotEmpty &&
        !SessionGate.signedOut.value &&
        !SessionGate.switching.value) {
      _biometricPending = true;
    } else if (accounts.length == 1 &&
        !SessionGate.signedOut.value &&
        !SessionGate.switching.value &&
        !Api.instance.connected) {
      if (PlatformEnv.isIOS || PlatformEnv.isAndroid) {
        _biometricPending = true;
      } else {
        _verifyingUser = accounts.first.username;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _verifyingUser = null;
            _selectAccount(accounts.first);
          }
        });
      }
    }

    if (_biometricPending) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        appLocked.value = true;
      });
    }
  }

  @override
  void dispose() {
    Api.instance.removeListener(_onConnectionChanged);
    PlayerHub.instance.removeListener(_onPlayerChanged);
    _graceTimer?.cancel();
    super.dispose();
  }

  void _onPlayerChanged() {
    if (mounted) setState(() {});
  }

  void _onConnectionChanged() {
    if (Api.instance.connected) {
      _graceTimer?.cancel();
      _graceTimer = null;
      SocialService.instance.reconnectingOverlay.value = false;
      if (_timedOut) {
        if (_wasPlayingBeforeTimeout && PlayerHub.instance.hasMedia) {
          PlayerHub.instance.player.play();
        }
        _wasPlayingBeforeTimeout = false;
        if (mounted) {
          setState(() => _timedOut = false);
        } else {
          _timedOut = false;
        }
      }
      return;
    }

    if (_confirmed &&
        !SessionGate.signedOut.value &&
        !SessionGate.switching.value &&
        !_addingAccount &&
        !_timedOut &&
        _graceTimer == null) {
      _graceTimer = Timer(_graceDuration, () {
        _graceTimer = null;
        if (!mounted || Api.instance.connected) return;
        final hub = PlayerHub.instance;
        final watchingOffline = hub.hasMedia && hub.isLocal;
        if (!watchingOffline) {
          _wasPlayingBeforeTimeout = hub.hasMedia && hub.playing;
          if (_wasPlayingBeforeTimeout) {
            hub.player.pause();
          }
          SocialService.instance.reconnectingOverlay.value = true;
        }
        setState(() => _timedOut = true);
      });
    }
  }

  Future<void> _selectAccount(SavedAccount acc) async {
    if (_verifyingUser != null) return;
    setState(() {
      _verifyingUser = acc.username;
      _confirmError = null;
    });
    if (!Api.instance.serverAvailable) {
      final found = await Api.instance.discover();
      if (!mounted) return;
      if (found != null) {
        Api.instance.baseUrl = found;
        Api.instance.serverAvailable = true;
      } else {
        setState(() {
          _verifyingUser = null;
          _confirmError = 'Server is offline. Open Downloads or try again.';
        });
        return;
      }
    }
    final ok = await Api.instance.connect(
      Api.instance.baseUrl,
      acc.username,
      acc.token,
    );
    if (!mounted) return;
    if (ok) {
      await SessionGate.signIn();
      if (!mounted) return;
      setState(() {
        _verifyingUser = null;
        _confirmed = true;
        _addingAccount = false;
        _timedOut = false;
      });
    } else {
      setState(() {
        _verifyingUser = null;
        _confirmError =
            'Session expired for ${acc.label}. Please sign in again.';
      });
    }
  }

  Future<void> _removeAccount(SavedAccount acc) async {
    final wasCurrent =
        Api.instance.username.toLowerCase() == acc.username.toLowerCase();
    if (wasCurrent) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('server_user');
        await prefs.remove('server_pass');
      } catch (_) {}
      Api.instance.username = '';
      Api.instance.password = '';
      ProfileStore.instance.clear();
    }
    await SessionGate.signOut(removeUser: acc.username);
    if (mounted) {
      setState(() {
        _confirmed = false;
        _confirmError = null;
        _timedOut = false;
      });
    }
  }

  void _openDownloads(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const OfflineDownloadsPage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        Api.instance,
        SessionGate.signedOut,
        SessionGate.savedAccounts,
        SessionGate.switching,
        PlayerHub.instance,
      ]),
      builder: (context, _) {
        final api = Api.instance;
        final accounts = SessionGate.savedAccounts.value;
        final switching = SessionGate.switching.value;
        final hub = PlayerHub.instance;

        // Face ID must pass BEFORE anything else (even if already connected)
        if (_biometricPending &&
            accounts.isNotEmpty &&
            !_addingAccount &&
            !switching) {
          final target = accounts.firstWhere(
            (a) =>
                a.username.toLowerCase() ==
                SessionGate.activeUser.toLowerCase(),
            orElse: () => accounts.first,
          );
          return BiometricLockScreen(
            username: target.username,
            onUnlocked: () {
              appLocked.value = false;
              setState(() => _biometricPending = false);
              if (!Api.instance.connected) {
                _selectAccount(target);
              }
            },
            onUsePassword: () async {
              appLocked.value = false;
              setState(() => _biometricPending = false);
              await SessionGate.signOut();
            },
          );
        }

        if (switching && _confirmed) {
          _confirmed = false;
          _timedOut = false;
          _graceTimer?.cancel();
          _graceTimer = null;
        }

        if (api.connected &&
            !SessionGate.signedOut.value &&
            !switching &&
            !_confirmed) {
          _confirmed = true;
          _addingAccount = false;
          _timedOut = false;
          unawaited(CastService.instance.start());
        }

        final watchingOffline = hub.hasMedia && hub.isLocal;

        if (!api.connected &&
            _confirmed &&
            !SessionGate.signedOut.value &&
            !switching &&
            !_addingAccount) {
          if (!_timedOut || watchingOffline) {
            return const Shell();
          }
          return const _ReconnectingScreen();
        }

        if (api.connected &&
            !SessionGate.signedOut.value &&
            !switching &&
            !_addingAccount &&
            _confirmed) {
          return const Shell();
        }

        if (!_addingAccount &&
            (switching || (accounts.length > 1 && !_confirmed))) {
          return SavedProfileScreen(
            accounts: accounts,
            verifyingUser: _verifyingUser,
            error: _confirmError,
            onSelectAccount: _selectAccount,
            onRemoveAccount: _removeAccount,
            onAddAccount: () {
              Api.instance.connected = false;
              Api.instance.username = '';
              Api.instance.password = '';
              SessionGate.activeUser = '';
              setState(() {
                _addingAccount = true;
                _confirmed = false;
                _confirmError = null;
                _timedOut = false;
              });
            },
            onDownloads: () => _openDownloads(context),
          );
        }


        if (!_addingAccount &&
            !switching &&
            accounts.length == 1 &&
            _verifyingUser != null) {
          return const _LoggingInScreen();
        }

        if (!api.connected || SessionGate.signedOut.value || _addingAccount) {
          if (api.connected && !SessionGate.signedOut.value && _addingAccount) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                setState(() {
                  _addingAccount = false;
                  _confirmed = true;
                  _timedOut = false;
                });
              }
            });
          }
          return LoginScreen(
            onBackToProfiles: accounts.isNotEmpty
                ? () => setState(() {
                      _addingAccount = false;
                      _confirmError = null;
                    })
                : null,
          );
        }

        return const Shell();
      },
    );
  }
}

class _LoggingInScreen extends StatelessWidget {
  const _LoggingInScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Column(
        children: [
          if (PlatformEnv.isDesktop)
            Container(
              height: 52,
              decoration: const BoxDecoration(
                color: AppColors.bg,
                border: Border(bottom: BorderSide(color: AppColors.line)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: DragToMoveArea(
                      child: Padding(
                        padding: const EdgeInsets.only(left: 20),
                        child: Row(
                          children: [
                            Image.asset(
                              AppConfig.logoAsset,
                              width: 28,
                              height: 28,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.play_circle_fill_rounded,
                                size: 28,
                                color: AppColors.primary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(AppConfig.appName, style: bodyStyle(12.5)),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const WindowButtons(),
                ],
              ),
            ),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: AppColors.primaryLight,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Logging in',
                    style: bodyStyle(15, color: AppColors.textDim),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReconnectingScreen extends StatelessWidget {
  const _ReconnectingScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: Column(
        children: [
          if (PlatformEnv.isDesktop)
            Container(
              height: 52,
              decoration: const BoxDecoration(
                color: AppColors.bg,
                border: Border(bottom: BorderSide(color: AppColors.line)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: DragToMoveArea(
                      child: Padding(
                        padding: const EdgeInsets.only(left: 20),
                        child: Row(
                          children: [
                            Image.asset(
                              AppConfig.logoAsset,
                              width: 28,
                              height: 28,
                              errorBuilder: (_, __, ___) => const Icon(
                                Icons.play_circle_fill_rounded,
                                size: 28,
                                color: AppColors.primary,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(AppConfig.appName, style: bodyStyle(12.5)),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const WindowButtons(),
                ],
              ),
            ),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Connection timed out',
                    style: displayStyle(24),
                  ),
                  const SizedBox(height: 24),
                  const SizedBox(
                    width: 26,
                    height: 26,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: AppColors.primaryLight,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Reconnecting...',
                    style: bodyStyle(14.5, color: AppColors.textDim),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum AppTab { hollywood, bollywood, watchlist, downloads }

class Shell extends StatefulWidget {
  const Shell({super.key});

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  AppTab _tab = AppTab.hollywood;
  bool _searchOpen = false;
  bool _headerCollapsed = false;
  _SearchTypeFilter _searchType = _SearchTypeFilter.all;
  _SearchRegionFilter _searchRegion = _SearchRegionFilter.all;
  String _query = '';
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onGlobalKey);
    _searchFocus.addListener(() {
      if (_searchFocus.hasFocus && !_searchOpen && mounted) {
        setState(() => _searchOpen = true);
      }
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onGlobalKey);
    _debounce?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  bool _onGlobalKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    final kb = HardwareKeyboard.instance;
    final svc = SocialService.instance;
    if (kb.isControlPressed && svc.panelOpen.value && svc.currentChat != null) {
      if (event.logicalKey == LogicalKeyboardKey.keyF) {
        svc.chatSearchTrigger.value++;
        return true;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyR) {
        svc.chatReplyTrigger.value++;
        return true;
      }
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    if (event.logicalKey == LogicalKeyboardKey.keyR && kb.isControlPressed) {
      final svc = SocialService.instance;
      if (svc.panelOpen.value && svc.currentChat != null) {
        svc.chatReplyTrigger.value++;
        return true;
      }
    }
    if (event.logicalKey == LogicalKeyboardKey.keyF && kb.isControlPressed) {
      final svc = SocialService.instance;
      if (svc.panelOpen.value && svc.currentChat != null) {
        svc.chatSearchTrigger.value++;
        return true;
      }
      if (_searchOpen) {
        _closeSearch();
      } else {
        _openSearch();
      }
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape && _searchOpen) {
      _closeSearch();
      return true;
    }
    return false;
  }

  void _openSearch() {
    setState(() => _searchOpen = true);
    _searchFocus.requestFocus();
  }

  void _closeSearch() {
    _debounce?.cancel();
    _search.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _query = '';
    });
  }

  void _onSearch(String value) {
    _debounce?.cancel();
    if (!_searchOpen) setState(() => _searchOpen = true);
    _debounce = Timer(const Duration(milliseconds: 240), () {
      if (mounted) setState(() => _query = value.trim());
    });
  }

  void _setQueryImmediate(String value) {
    _debounce?.cancel();
    _search.text = value;
    _search.selection = TextSelection.collapsed(offset: value.length);
    setState(() {
      _searchOpen = true;
      _query = value.trim();
    });
    _searchFocus.requestFocus();
  }

  void _go(AppTab tab) {
    _closeSearch();
    setState(() {
      _tab = tab;
      _headerCollapsed = false;
    });
  }

  Widget _body() {
    if (_searchOpen) {
      return _SearchEnginePage(
        query: _query,
        onPickRecent: _setQueryImmediate,
        externalType: _isWebPhone ? _searchType : null,
        externalRegion: _isWebPhone ? _searchRegion : null,
      );
    }
    switch (_tab) {
      case AppTab.hollywood:
        return const HomeScreen(
          key: ValueKey('hollywood'),
          industry: Industry.hollywood,
        );
      case AppTab.bollywood:
        return const HomeScreen(
          key: ValueKey('bollywood'),
          industry: Industry.bollywood,
        );
      case AppTab.watchlist:
        return const WatchlistScreen(key: ValueKey('watchlist'));
      case AppTab.downloads:
        return const DownloadsScreen(key: ValueKey('downloads'));
    }
  }

  bool get _isHomePage =>
      !_searchOpen && (_tab == AppTab.hollywood || _tab == AppTab.bollywood);

  bool get _isWebPhone =>
      !PlatformEnv.isDesktop && MediaQuery.of(context).size.shortestSide < 600;

  Widget _titleBar() {
    if (_isWebPhone) {
      final hide = _headerCollapsed && !_searchOpen;
      final exp = _searchOpen;
      return AnimatedContainer(
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        height: hide ? 0 : 76,
        decoration: BoxDecoration(
          color: AppColors.bg,
          border: hide
              ? null
              : const Border(bottom: BorderSide(color: AppColors.line)),
        ),
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: 76,
            maxHeight: 76,
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 180),
              opacity: hide ? 0 : 1,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                child: Row(
                  children: [
                    // Logo + title: collapses away when search is expanded
                    AnimatedSize(
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      child: exp
                          ? const SizedBox.shrink()
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Image.asset(
                                  AppConfig.logoAsset,
                                  width: 24,
                                  height: 24,
                                  errorBuilder: (_, __, ___) => const Icon(
                                    Icons.play_circle_fill_rounded,
                                    size: 24,
                                    color: AppColors.primary,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  AppConfig.appName,
                                  style: GoogleFonts.meddon(
                                    fontSize: 14,
                                    height: 1.1,
                                    color: Colors.white,
                                    shadows: const [
                                      Shadow(
                                        color: Color(0x88E040FB),
                                        blurRadius: 10,
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 10),
                              ],
                            ),
                    ),
                    Expanded(
                      child: SizedBox(
                        height: 36,
                        child: TextField(
                          controller: _search,
                          focusNode: _searchFocus,
                          onTap: _openSearch,
                          onChanged: _onSearch,
                          style: bodyStyle(13.5),
                          decoration: InputDecoration(
                            isDense: true,
                            filled: true,
                            fillColor: AppColors.surface,
                            hintText: exp
                                ? 'Search movies, shows & episodes...'
                                : 'Search...',
                            hintStyle:
                                bodyStyle(12.5, color: AppColors.textDim),
                            prefixIcon:
                                const Icon(Icons.search_rounded, size: 18),
                            prefixIconConstraints: const BoxConstraints(
                              minWidth: 34,
                              minHeight: 34,
                            ),
                            suffixIcon: (_search.text.isEmpty && !_searchOpen)
                                ? null
                                : IconButton(
                                    tooltip: 'Close search',
                                    padding: EdgeInsets.zero,
                                    icon: const Icon(Icons.close_rounded,
                                        size: 17),
                                    onPressed: _closeSearch,
                                  ),
                            contentPadding:
                                const EdgeInsets.symmetric(vertical: 8),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(999),
                              borderSide: BorderSide(
                                color: _searchOpen
                                    ? AppColors.primary
                                    : AppColors.line,
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(999),
                              borderSide:
                                  const BorderSide(color: AppColors.primary),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Shrunk ProfileMenu stacked over compact Ping on Web Phone
                    AnimatedSize(
                      duration: const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      child: exp
                          ? const SizedBox.shrink()
                          : const Padding(
                              padding: EdgeInsets.only(left: 8),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  ProfileMenu(compact: true),
                                  SizedBox(height: 3),
                                  _PingIndicator(compact: true),
                                ],
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      height: PlatformEnv.isDesktop ? 52 : 62,
      padding: EdgeInsets.only(top: PlatformEnv.isDesktop ? 0 : 8),
      decoration: const BoxDecoration(
        color: AppColors.bg,
        border: Border(bottom: BorderSide(color: AppColors.line)),
      ),
      child: Stack(
        children: [
          Row(
            children: [
              Expanded(
                child: DragToMoveArea(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 20),
                    child: Row(
                      children: [
                        Image.asset(
                          AppConfig.logoAsset,
                          width: 28,
                          height: 28,
                          errorBuilder: (_, __, ___) => const Icon(
                            Icons.play_circle_fill_rounded,
                            size: 28,
                            color: AppColors.primary,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Padding(
                          padding: const EdgeInsets.only(top: 3),
                          child: Text(
                            AppConfig.appName,
                            style: GoogleFonts.meddon(
                              fontSize: 17.5,
                              height: 1.1,
                              color: Colors.white,
                              shadows: const [
                                Shadow(
                                  color: Color(0x88E040FB),
                                  blurRadius: 12,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_isHomePage) ...[
                const AppUpdateButton(),
                const _PingIndicator(),
                const SizedBox(width: 10),
              ],
              const WindowButtons(),
            ],
          ),
          Center(
            child: SizedBox(
              width: 380,
              height: 38,
              child: TextField(
                controller: _search,
                focusNode: _searchFocus,
                onTap: _openSearch,
                onChanged: _onSearch,
                style: bodyStyle(14),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: AppColors.surface,
                  hintText: PlatformEnv.isDesktop
                      ? 'Search movies and TV shows  (Ctrl+F)'
                      : 'Search movies and TV shows',
                  hintStyle: bodyStyle(13.5, color: AppColors.textDim),
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: (_search.text.isEmpty && !_searchOpen)
                      ? null
                      : IconButton(
                          tooltip: 'Close search',
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: _closeSearch,
                        ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: BorderSide(
                      color: _searchOpen ? AppColors.primary : AppColors.line,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: const BorderSide(color: AppColors.primary),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _navBar() {
    if (_isWebPhone) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 2),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: _searchOpen
              ? Row(children: [
                  PillTabs<_SearchTypeFilter>(
                    options: const {
                      _SearchTypeFilter.all: 'All',
                      _SearchTypeFilter.movie: 'Movies',
                      _SearchTypeFilter.tv: 'TV Shows',
                      _SearchTypeFilter.episodes: 'Episodes',
                    },
                    value: _searchType,
                    onChanged: (v) => setState(() => _searchType = v),
                  ),
                  const SizedBox(width: 8),
                  PillTabs<_SearchRegionFilter>(
                    options: const {
                      _SearchRegionFilter.all: 'All Libraries',
                      _SearchRegionFilter.hollywood: 'Hollywood',
                      _SearchRegionFilter.bollywood: 'Bollywood',
                    },
                    value: _searchRegion,
                    onChanged: (v) => setState(() => _searchRegion = v),
                  ),
                ])
              : PillTabs<AppTab>(
                  options: {
                    AppTab.hollywood: 'Hollywood',
                    AppTab.bollywood: 'Bollywood',
                    AppTab.watchlist: 'Watchlist',
                    if (!PlatformEnv.isWeb) AppTab.downloads: 'Downloads',
                  },
                  value: _tab,
                  onChanged: _go,
                ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 14, 32, 0),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: PillTabs<AppTab>(
                options: {
                  AppTab.hollywood: 'Hollywood',
                  AppTab.bollywood: 'Bollywood',
                  AppTab.watchlist: 'Watchlist',
                  if (!PlatformEnv.isWeb) AppTab.downloads: 'Downloads',
                },
                value: _tab,
                onChanged: _go,
              ),
            ),
          ),
          const ProfileMenu(),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _titleBar(),
            _navBar(),
            Expanded(
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (!_isWebPhone || _searchOpen) return false;
                  if (n.metrics.axis != Axis.vertical) return false;
                  if (n is ScrollUpdateNotification && n.scrollDelta != null) {
                    final d = n.scrollDelta!;
                    if (n.metrics.pixels <= 16) {
                      if (_headerCollapsed) {
                        setState(() => _headerCollapsed = false);
                      }
                    } else if (d > 6 && !_headerCollapsed) {
                      setState(() => _headerCollapsed = true);
                    } else if (d < -6 && _headerCollapsed) {
                      setState(() => _headerCollapsed = false);
                    }
                  }
                  return false;
                },
                child: _body(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _SearchTypeFilter { all, movie, tv, episodes }

enum _SearchRegionFilter { all, hollywood, bollywood }

class _EpisodeSearchHit {
  const _EpisodeSearchHit({
    required this.showName,
    required this.showPath,
    required this.category,
    required this.seasonNumber,
    required this.episodeNumber,
    required this.episodeName,
    required this.episodePath,
  });

  final String showName;
  final String showPath;
  final String category;
  final int seasonNumber;
  final int episodeNumber;
  final String episodeName;
  final String episodePath;

  MediaItem get showItem =>
      MediaItem.make(category: category, path: showPath, type: MediaType.tv);

  factory _EpisodeSearchHit.fromJson(Map<String, dynamic> j) =>
      _EpisodeSearchHit(
        showName: '${j['showName'] ?? ''}',
        showPath: '${j['showPath'] ?? ''}',
        category: '${j['category'] ?? ''}',
        seasonNumber: (j['seasonNumber'] as num?)?.toInt() ?? 1,
        episodeNumber: (j['episodeNumber'] as num?)?.toInt() ?? 1,
        episodeName: '${j['episodeName'] ?? ''}',
        episodePath: '${j['episodePath'] ?? ''}',
      );
}

class _RecentSearchStore {
  static String get _prefKey {
    final u = Api.instance.username.trim().toLowerCase();
    return u.isEmpty ? 'palmvibe_recent_searches' : 'palmvibe_recent_$u';
  }

  static Future<List<String>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return List<String>.of(prefs.getStringList(_prefKey) ?? const []);
    } catch (_) {
      return [];
    }
  }

  static Future<List<String>> add(String term) async {
    final q = term.trim();
    if (q.isEmpty) return load();
    final list = await load();
    list.removeWhere((r) => r.toLowerCase() == q.toLowerCase());
    list.insert(0, q);
    if (list.length > 10) list.removeRange(10, list.length);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_prefKey, list);
    } catch (_) {}
    return list;
  }

  static Future<List<String>> remove(String term) async {
    final list = await load();
    list.removeWhere((r) => r.toLowerCase() == term.toLowerCase());
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_prefKey, list);
    } catch (_) {}
    return list;
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefKey);
    } catch (_) {}
  }
}

class _SearchEnginePage extends StatefulWidget {
  const _SearchEnginePage({
    required this.query,
    required this.onPickRecent,
    this.externalType,
    this.externalRegion,
  });

  final String query;
  final ValueChanged<String> onPickRecent;
  final _SearchTypeFilter? externalType;
  final _SearchRegionFilter? externalRegion;

  @override
  State<_SearchEnginePage> createState() => _SearchEnginePageState();
}

class _SearchEnginePageState extends State<_SearchEnginePage> {
  _SearchTypeFilter _type = _SearchTypeFilter.all;
  _SearchRegionFilter _region = _SearchRegionFilter.all;

  List<String> _recent = [];
  List<MediaItem> _allMatches = [];
  List<_EpisodeSearchHit> _episodeMatches = [];
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadRecent();
    if (widget.query.isNotEmpty) _search(widget.query);
  }

  Future<void> _loadRecent() async {
    final list = await _RecentSearchStore.load();
    if (mounted) setState(() => _recent = list);
  }

  @override
  void didUpdateWidget(covariant _SearchEnginePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.query != widget.query) {
      if (widget.query.isEmpty) {
        setState(() {
          _allMatches = [];
          _episodeMatches = [];
          _loading = false;
          _error = null;
        });
      } else {
        _search(widget.query);
      }
    }
  }

  int _scoreMatch(String title, String q) {
    final t = title.toLowerCase();
    final needle = q.toLowerCase();
    if (t == needle) return 0;
    if (t.startsWith(needle)) return 1;
    if (t.split(RegExp(r'\s+')).any((w) => w.startsWith(needle))) return 2;
    return 3;
  }

  Future<void> _search(String q) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await Future.wait([
        Api.instance.library(q: q, limit: 150),
        Api.instance.getJson('/api/search-episodes', {'q': q}),
      ]);
      if (!mounted || widget.query != q) return;

      final libRes = results[0] as dynamic;
      final sortedTitles = List<MediaItem>.of(libRes.items as List<MediaItem>)
        ..sort((a, b) {
          final cmp =
              _scoreMatch(a.title, q).compareTo(_scoreMatch(b.title, q));
          return cmp != 0 ? cmp : a.title.compareTo(b.title);
        });

      final epJson = results[1] as Map<String, dynamic>;
      final rawEps = (epJson['episodes'] as List?) ?? const [];
      final eps = [
        for (final e in rawEps)
          if (e is Map)
            _EpisodeSearchHit.fromJson(Map<String, dynamic>.from(e)),
      ];

      final updatedRecent = await _RecentSearchStore.add(q);
      if (!mounted) return;
      setState(() {
        _allMatches = sortedTitles;
        _episodeMatches = eps;
        _recent = updatedRecent;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  List<MediaItem> get _filteredTitles {
    if (_type == _SearchTypeFilter.episodes) return const [];
    return _allMatches.where((item) {
      if (_type == _SearchTypeFilter.movie && item.isTv) return false;
      if (_type == _SearchTypeFilter.tv && !item.isTv) return false;
      if (_region == _SearchRegionFilter.hollywood &&
          item.category.toLowerCase() != 'hollywood') {
        return false;
      }
      if (_region == _SearchRegionFilter.bollywood &&
          item.category.toLowerCase() != 'bollywood') {
        return false;
      }
      return true;
    }).toList();
  }

  List<_EpisodeSearchHit> get _filteredEpisodes {
    if (_type == _SearchTypeFilter.movie || _type == _SearchTypeFilter.tv) {
      return const [];
    }
    return _episodeMatches.where((ep) {
      if (_region == _SearchRegionFilter.hollywood &&
          ep.category.toLowerCase() != 'hollywood') {
        return false;
      }
      if (_region == _SearchRegionFilter.bollywood &&
          ep.category.toLowerCase() != 'bollywood') {
        return false;
      }
      return true;
    }).toList();
  }

  Widget _recentSearchesView() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.search_rounded,
                  size: 52, color: AppColors.primary.withAlpha(180)),
              const SizedBox(height: 12),
              Text('Search Movies, Shows & Episodes', style: displayStyle(22)),
              const SizedBox(height: 6),
              Text(
                'Type in the search bar above — closest matching titles and episodes appear first.',
                textAlign: TextAlign.center,
                style: bodyStyle(14, color: AppColors.textDim),
              ),
              if (_recent.isNotEmpty) ...[
                const SizedBox(height: 28),
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: AppColors.line),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.history_rounded,
                              size: 16, color: AppColors.textDim),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Recent Searches',
                              style: bodyStyle(13,
                                  weight: FontWeight.w800,
                                  color: AppColors.textDim),
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              await _RecentSearchStore.clear();
                              if (mounted) setState(() => _recent = []);
                            },
                            child: const Text('Clear all'),
                          ),
                        ],
                      ),
                      const Divider(height: 12, color: AppColors.line),
                      for (final term in _recent)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Row(
                            children: [
                              Expanded(
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(10),
                                  onTap: () => widget.onPickRecent(term),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 8),
                                    child: Row(
                                      children: [
                                        const Icon(Icons.north_west_rounded,
                                            size: 15, color: AppColors.textDim),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(
                                            term,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: bodyStyle(14,
                                                weight: FontWeight.w600),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Remove "$term"',
                                visualDensity: VisualDensity.compact,
                                onPressed: () async {
                                  final updated =
                                      await _RecentSearchStore.remove(term);
                                  if (mounted) {
                                    setState(() => _recent = updated);
                                  }
                                },
                                icon: const Icon(Icons.close_rounded,
                                    size: 17, color: AppColors.textDim),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _episodeTile(_EpisodeSearchHit ep) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.line),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => PlayerScreen(
                item: ep.showItem,
                episodePath: ep.episodePath,
              ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 136,
                  height: 76,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const ColoredBox(color: AppColors.line),
                      Image.network(
                        Api.instance.sceneUrl(
                          ep.category,
                          ep.episodePath,
                          90,
                          width: 480,
                        ),
                        headers: Api.instance.headers,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(Icons.movie_outlined,
                              color: AppColors.textDim),
                        ),
                      ),
                      Center(
                        child: Icon(
                          Icons.play_circle_fill_rounded,
                          size: 32,
                          color: Colors.white.withAlpha(225),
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
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withAlpha(45),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                                color: AppColors.primary.withAlpha(110)),
                          ),
                          child: Text(
                            'S${ep.seasonNumber} E${ep.episodeNumber}',
                            style: bodyStyle(11.5,
                                weight: FontWeight.w800,
                                color: AppColors.primaryLight),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ep.showName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(13,
                                weight: FontWeight.w700,
                                color: AppColors.textDim),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    EpisodeTitle(
                      ep.episodeName,
                      style: bodyStyle(15.5, weight: FontWeight.w800),
                      maxLines: 1,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              const Icon(Icons.play_arrow_rounded,
                  size: 24, color: AppColors.primaryLight),
            ],
          ),
        ),
      ),
    );
  }

  Widget _posterGrid(List<MediaItem> items) {
    return LayoutBuilder(
      builder: (context, c) {
        final isPhone = MediaQuery.of(context).size.width < 780;
        final cols = (c.maxWidth / (isPhone ? 120 : 210))
            .floor()
            .clamp(isPhone ? 3 : 2, 8);
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: items.length,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: cols,
            mainAxisSpacing: 18,
            crossAxisSpacing: 18,
            childAspectRatio: 0.56,
          ),
          itemBuilder: (_, i) => MediaCard(item: items[i]),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final q = widget.query;
    if (widget.externalType != null) _type = widget.externalType!;
    if (widget.externalRegion != null) _region = widget.externalRegion!;
    final titles = _filteredTitles;
    final movies = titles.where((t) => !t.isTv).toList();
    final shows = titles.where((t) => t.isTv).toList();
    final episodes = _filteredEpisodes;
    final total = titles.length + episodes.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Builder(
          builder: (context) {
            final narrow = MediaQuery.of(context).size.width < 780;
            final titleCol = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  q.isEmpty ? 'Search' : 'Results for "$q"',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: displayStyle(narrow ? 22 : 28),
                ),
                if (q.isNotEmpty && !_loading && _error == null) ...[
                  const SizedBox(height: 2),
                  Text(
                    '$total ${total == 1 ? 'result' : 'results'}',
                    style: bodyStyle(13.5, color: AppColors.textDim),
                  ),
                ],
              ],
            );
            final typePills = PillTabs<_SearchTypeFilter>(
              options: const {
                _SearchTypeFilter.all: 'All',
                _SearchTypeFilter.movie: 'Movies',
                _SearchTypeFilter.tv: 'TV Shows',
                _SearchTypeFilter.episodes: 'Episodes',
              },
              value: _type,
              onChanged: (v) => setState(() => _type = v),
            );
            final regionPills = PillTabs<_SearchRegionFilter>(
              options: const {
                _SearchRegionFilter.all: 'All Libraries',
                _SearchRegionFilter.hollywood: 'Hollywood',
                _SearchRegionFilter.bollywood: 'Bollywood',
              },
              value: _region,
              onChanged: (v) => setState(() => _region = v),
            );
            if (narrow) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                child: titleCol,
              );
            }
            return Padding(
              padding: const EdgeInsets.fromLTRB(32, 20, 32, 10),
              child: Row(
                children: [
                  Expanded(child: titleCol),
                  Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    children: [typePills, regionPills],
                  ),
                ],
              ),
            );
          },
        ),
        Expanded(
          child: q.isEmpty
              ? _recentSearchesView()
              : _error != null
                  ? Center(
                      child: Text(
                        _error!,
                        style: bodyStyle(14, color: Colors.redAccent),
                      ),
                    )
                  : _loading
                      ? const Center(child: CircularProgressIndicator())
                      : total == 0
                          ? Center(
                              child: Text(
                                'No titles or episodes match "$q" with those filters.',
                                style: bodyStyle(15, color: AppColors.textDim),
                              ),
                            )
                          : ListView(
                              padding: EdgeInsets.fromLTRB(
                                MediaQuery.of(context).size.width < 780
                                    ? 16
                                    : 32,
                                8,
                                MediaQuery.of(context).size.width < 780
                                    ? 16
                                    : 32,
                                32,
                              ),
                              children: [
                                if (movies.isNotEmpty) ...[
                                  Text('Movies (${movies.length})',
                                      style: displayStyle(19)),
                                  const SizedBox(height: 12),
                                  _posterGrid(movies),
                                ],
                                if (shows.isNotEmpty) ...[
                                  if (movies.isNotEmpty)
                                    const SizedBox(height: 28),
                                  Text('TV Shows (${shows.length})',
                                      style: displayStyle(19)),
                                  const SizedBox(height: 12),
                                  _posterGrid(shows),
                                ],
                                if (episodes.isNotEmpty) ...[
                                  if (titles.isNotEmpty)
                                    const SizedBox(height: 28),
                                  Text('Episodes (${episodes.length})',
                                      style: displayStyle(19)),
                                  const SizedBox(height: 12),
                                  for (final ep in episodes) _episodeTile(ep),
                                ],
                              ],
                            ),
        ),
      ],
    );
  }
}

class _PingIndicator extends StatefulWidget {
  const _PingIndicator({this.compact = false});
  final bool compact;

  @override
  State<_PingIndicator> createState() => _PingIndicatorState();
}

class _PingIndicatorState extends State<_PingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    Api.instance.measurePing();
    _pollTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => Api.instance.measurePing(),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  Color _colorFor(int? ms) {
    if (ms == null) return Colors.redAccent;
    if (ms < 100) return const Color(0xFF00E676);
    if (ms < 250) return Colors.amberAccent;
    return Colors.redAccent;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Api.instance,
      builder: (context, _) {
        final ms = Api.instance.pingMs;
        final color = _colorFor(ms);
        final label = ms == null ? '---ms' : '${ms}ms';

        return Tooltip(
          message: ms == null ? 'Server unreachable' : 'Server latency: $label',
          child: Container(
            padding: widget.compact
                ? const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5)
                : const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: color.withAlpha(24),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: color.withAlpha(95), width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: AnimatedBuilder(
                    animation: _pulse,
                    builder: (_, __) {
                      final t = _pulse.value;
                      return Stack(
                        alignment: Alignment.center,
                        children: [
                          Transform.scale(
                            scale: 0.6 + (t * 1.1),
                            child: Container(
                              width: 10,
                              height: 10,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: color.withAlpha(
                                  ((1.0 - t) * 160).round().clamp(0, 255),
                                ),
                              ),
                            ),
                          ),
                          Container(
                            width: 6.5,
                            height: 6.5,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: color,
                              boxShadow: [
                                BoxShadow(
                                  color: color.withAlpha(180),
                                  blurRadius: 6,
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: bodyStyle(
                    widget.compact ? 9.0 : 11.5,
                    weight: FontWeight.w800,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
