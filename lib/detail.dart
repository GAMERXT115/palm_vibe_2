import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, lerpDouble;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart'
    show YoutubeExplode;

import 'api.dart';
import 'downloads.dart';
import 'player.dart';
import 'profile_packs/profile_pack.dart';
import 'widgets.dart';

Future<void> showDetailDialog(
  BuildContext context,
  MediaItem item, {
  bool flip = false,
  Rect? fromRect,
  double startAngle = 0.06,
  VoidCallback? onDismissed,
}) {
  var dismissedFired = false;
  void fireDismissed() {
    if (dismissedFired || onDismissed == null) return;
    dismissedFired = true;
    onDismissed();
  }

  final future = showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close',
    barrierColor: Colors.black54,
    transitionDuration: Duration(milliseconds: flip ? 620 : 220),
    pageBuilder: (_, __, ___) => DetailDialog(item: item),
    transitionBuilder: (context, anim, _, child) {
      if (onDismissed != null && !dismissedFired) {
        anim.addStatusListener((status) {
          if (status == AnimationStatus.dismissed) {
            fireDismissed();
          }
        });
      }
      final c = CurvedAnimation(
        parent: anim,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );

      if (!flip || fromRect == null) {
        if (!flip) {
          return FadeTransition(
            opacity: c,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.96, end: 1).animate(c),
              child: child,
            ),
          );
        }
        return AnimatedBuilder(
          animation: c,
          child: child,
          builder: (context, ch) => Transform(
            alignment: Alignment.center,
            transform: Matrix4.identity()
              ..setEntry(3, 2, 0.0010)
              ..rotateY((1 - c.value) * math.pi / 2),
            child: Opacity(
              opacity: c.value.clamp(0.0, 1.0).toDouble(),
              child: ch,
            ),
          ),
        );
      }

      final screen = MediaQuery.of(context).size;
      final isPhone = screen.width < 780;
      final targetW = math.min(940.0, screen.width - (isPhone ? 28 : 48));
      final targetH = screen.height * (isPhone ? 0.72 : 0.94);
      final targetRect = Rect.fromCenter(
        center: Offset(screen.width / 2, screen.height / 2),
        width: targetW,
        height: targetH,
      );

      return AnimatedBuilder(
        animation: c,
        child: child,
        builder: (context, ch) {
          final t = c.value;
          if (t <= 0.001 && anim.status == AnimationStatus.dismissed) {
            return const SizedBox.shrink();
          }
          final rect = Rect.lerp(fromRect, targetRect, t)!;
          final angle = -t * math.pi;
          final showBack = t > 0.5;
          final radius = lerpDouble(16.0, 24.0, t)!;
          final tiltZ = startAngle * (1 - t);

          return Stack(
            children: [
              Positioned.fromRect(
                rect: rect,
                child: Transform.rotate(
                  angle: tiltZ,
                  child: Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..setEntry(3, 2, 0.0011)
                      ..rotateY(angle),
                    child: showBack
                        ? Transform(
                            alignment: Alignment.center,
                            transform: Matrix4.identity()..rotateY(-math.pi),
                            child: OverflowBox(
                              alignment: Alignment.center,
                              minWidth: targetW,
                              maxWidth: targetW,
                              minHeight: targetH,
                              maxHeight: targetH,
                              child: SizedBox(
                                width: targetW,
                                height: targetH,
                                child: MediaQuery.removePadding(
                                  context: context,
                                  removeLeft: true,
                                  removeTop: true,
                                  removeRight: true,
                                  removeBottom: true,
                                  child: ch!,
                                ),
                              ),
                            ),
                          )
                        : DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(radius),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withAlpha(160),
                                  blurRadius: 36,
                                  offset: const Offset(0, 18),
                                ),
                              ],
                            ),
                            child: PosterArt(item: item, radius: radius),
                          ),
                  ),
                ),
              ),
            ],
          );
        },
      );
    },
  );
  return future.whenComplete(() {
    Future<void>.delayed(
        Duration(milliseconds: flip ? 650 : 250), fireDismissed);
  });
}

class DetailDialog extends StatefulWidget {
  const DetailDialog({super.key, required this.item});

  final MediaItem item;

  @override
  State<DetailDialog> createState() => _DetailDialogState();
}

class _DetailDialogState extends State<DetailDialog> {
  static const int _initialSceneCount = 6;
  static const int _maxSceneCount = 20;

  final Player _trailer = Player();
  late final VideoController _trailerVideo = VideoController(_trailer);
  final ScrollController _dialogScrollController = ScrollController();
  final ScrollController _sceneScrollController = ScrollController();

  bool _trailerReady = false;
  bool _trailerFailed = false;
  bool _muted = true;

  List<Season> _seasons = [];
  bool _seasonsLoading = false;
  int _seasonIdx = 0;
  Map<String, double> _episodeProgress = const {};
  String? _resumeEpisodePath;
  bool _hasSavedProgress = false;
  int _visibleSceneCount = _initialSceneCount;
  bool _loadingSceneBatch = false;
  int? _sceneDuration;
  List<double> _sceneFractions = const [];
  final GlobalKey _posterKey = GlobalKey();
  bool _posterHidden = false;
  final List<GlobalKey> _sceneKeys =
      List.generate(_maxSceneCount, (_) => GlobalKey());

  MediaItem get item => widget.item;

  @override
  void initState() {
    super.initState();
    final u = Api.instance.username.trim();
    if (u.isNotEmpty) {
      unawaited(PackUnlockStore.instance.ensureLoaded(u));
    }
    _sceneScrollController.addListener(_onSceneScroll);

    item.loadDetails().then((_) {
      if (!mounted) return;

      if (item.trailerId.isNotEmpty) {
        _startTrailer(item.trailerId);
      } else {
        setState(() => _trailerFailed = true);
      }
    });

    if (item.isTv) {
      _seasonsLoading = true;
      item.loadSeasons().then((s) {
        if (!mounted) return;

        setState(() {
          _seasons = s;
          _seasonsLoading = false;
        });
        final normT = item.title.trim().toLowerCase();
        final normP = item.path.replaceAll('\\', '/').toLowerCase();
        if (normT == 'cyberpunk edgerunners' ||
            normT == 'cyberpunk: edgerunners' ||
            normP.contains('cyberpunk edgerunners')) {
          int tot = 0;
          for (final se in s) {
            tot += se.episodes.length;
          }
          if (tot > 0 && Api.instance.username.trim().isNotEmpty) {
            PackUnlockStore.instance
                .setCyberpunkTotal(Api.instance.username.trim(), tot);
          }
        }
      });
      _loadEpisodeProgress();
    } else {
      item.loadRuntime();
      _loadMovieProgress();
    }
  }

  @override
  void dispose() {
    _dialogScrollController.dispose();
    _sceneScrollController
      ..removeListener(_onSceneScroll)
      ..dispose();
    _trailer.dispose();
    super.dispose();
  }

  Future<void> _startTrailer(String id) async {
    final yt = YoutubeExplode();

    try {
      final manifest = await yt.videos.streamsClient
          .getManifest(id)
          .timeout(const Duration(seconds: 25));

      if (manifest.muxed.isEmpty) throw Exception('no stream');

      final stream = manifest.muxed.reduce(
        (a, b) => a.bitrate.bitsPerSecond > b.bitrate.bitsPerSecond ? a : b,
      );

      await _trailer.setVolume(0);
      await _trailer.setPlaylistMode(PlaylistMode.loop);
      await _trailer.open(Media(stream.url.toString()));

      if (mounted) setState(() => _trailerReady = true);
    } catch (_) {
      if (mounted) setState(() => _trailerFailed = true);
    } finally {
      yt.close();
    }
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _trailer.setVolume(_muted ? 0 : 100);
  }

  Future<void> _preloadImage(String url) {
    final completer = Completer<void>();
    final stream = NetworkImage(url, headers: Api.instance.headers)
        .resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (_, __) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete();
      },
      onError: (_, __) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete();
      },
    );
    stream.addListener(listener);
    return completer.future.timeout(
      const Duration(seconds: 12),
      onTimeout: () => stream.removeListener(listener),
    );
  }

  Future<void> _onSceneScroll() async {
    if (!_sceneScrollController.hasClients ||
        _loadingSceneBatch ||
        _visibleSceneCount >= _maxSceneCount) {
      return;
    }

    final pos = _sceneScrollController.position;
    if (pos.maxScrollExtent <= 0 || pos.pixels < pos.maxScrollExtent + 36) {
      return;
    }

    final secs = item.runtimeSeconds;
    if (secs == null) return;

    final start = _visibleSceneCount;
    final end = math.min(_maxSceneCount, start + _initialSceneCount);
    final fractions = _sceneFractionsFor(secs);

    _loadingSceneBatch = true;
    try {
      await Future.wait([
        for (var i = start; i < end; i++)
          _preloadImage(
            Api.instance
                .sceneUrl(item.category, item.path, secs * fractions[i]),
          ),
      ]);
      if (!mounted) return;
      setState(() {
        _visibleSceneCount = end;
      });
    } finally {
      _loadingSceneBatch = false;
    }
  }

  void _play({String? episodePath, bool restart = false}) {
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          item: item,
          episodePath: episodePath ?? (restart ? null : _resumeEpisodePath),
          startSeconds: restart ? 0.001 : 0,
        ),
      ),
    );
  }

  Future<void> _loadMovieProgress() async {
    try {
      final j = await Api.instance.getJson(
          '/api/get-progress', {'path': '${item.category}/${item.path}'});
      if (!mounted) return;
      if (j['success'] == true && j['progress'] is Map) {
        final pr = j['progress'] as Map;
        var pos = (pr['position'] as num?)?.toDouble() ?? 0;
        var dur = (pr['duration'] as num?)?.toDouble() ?? 0;
        if (dur > 100000) {
          pos /= 1000;
          dur /= 1000;
        }
        if (pos > 10 && (dur <= 0 || pos / dur < 0.92)) {
          setState(() => _hasSavedProgress = true);
        }
      }
    } catch (_) {}
  }

  Future<void> _loadEpisodeProgress() async {
    final progress = await Api.instance.progressForShow(item);
    if (!mounted) return;
    String? resumeEp;
    for (final entry in progress.entries) {
      if (entry.value > 0.01 && entry.value < 0.92) {
        resumeEp = entry.key;
      }
    }
    setState(() {
      _episodeProgress = progress;
      _resumeEpisodePath = resumeEp;
      _hasSavedProgress =
          resumeEp != null || progress.values.any((v) => v > 0.01);
    });
  }

  List<double> _sceneFractionsFor(int seconds) {
    if (_sceneDuration == seconds && _sceneFractions.isNotEmpty) {
      return _sceneFractions;
    }

    final random = math.Random(item.path.hashCode ^ seconds);
    _sceneFractions = List<double>.generate(
      _maxSceneCount,
      (i) => (i + 0.15 + random.nextDouble() * 0.7) / _maxSceneCount,
      growable: false,
    );
    _sceneDuration = seconds;

    return _sceneFractions;
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final isPhone = size.width < 780;
    final width = math.min(940.0, size.width - (isPhone ? 28 : 48));

    return Dialog(
      backgroundColor: AppColors.surface,
      insetPadding: isPhone
          ? const EdgeInsets.symmetric(horizontal: 14, vertical: 20)
          : const EdgeInsets.all(24),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(isPhone ? 20 : 24),
      ),
      child: SizedBox(
        width: width,
        height: size.height * (isPhone ? 0.72 : 0.94),
        child: ListenableBuilder(
          listenable: item,
          builder: (context, _) => GestureDetector(
            behavior: HitTestBehavior.translucent,
            onVerticalDragUpdate: (d) {
              if (!_dialogScrollController.hasClients) return;
              final pos = _dialogScrollController.position;
              final next = (pos.pixels - d.delta.dy)
                  .clamp(pos.minScrollExtent, pos.maxScrollExtent);
              _dialogScrollController.jumpTo(next);
            },
            child: SingleChildScrollView(
              controller: _dialogScrollController,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _trailerArea(),
                  Padding(
                    padding: size.width < 780
                        ? const EdgeInsets.fromLTRB(18, 8, 18, 24)
                        : const EdgeInsets.fromLTRB(32, 8, 32, 32),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        LayoutBuilder(
                          builder: (context, c) {
                            final compact = c.maxWidth < 720;
                            final posterW = compact ? 86.0 : 250.0;
                            final posterH = compact ? 129.0 : 375.0;
                            final posterWidget = MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                onTap: () async {
                                  if (_posterHidden) return;
                                  final box = _posterKey.currentContext
                                      ?.findRenderObject() as RenderBox?;
                                  if (box == null || !box.hasSize) return;
                                  final rect =
                                      box.localToGlobal(Offset.zero) & box.size;
                                  setState(() => _posterHidden = true);
                                  await showSceneZoom(
                                    context,
                                    urls: [Api.instance.posterUrl(item)],
                                    initialIndex: 0,
                                    initialRect: rect,
                                    aspectRatio: 2 / 3,
                                    onDismissed: () {
                                      if (mounted) {
                                        setState(() => _posterHidden = false);
                                      }
                                    },
                                  );
                                },
                                child: Opacity(
                                  opacity: _posterHidden ? 0.0 : 1.0,
                                  child: SizedBox(
                                    key: _posterKey,
                                    width: posterW,
                                    height: posterH,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(
                                            compact ? 12 : 16),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withAlpha(120),
                                            blurRadius: compact ? 16 : 28,
                                            offset: const Offset(0, 10),
                                          ),
                                        ],
                                      ),
                                      child: PosterArt(
                                          item: item,
                                          radius: compact ? 12 : 16),
                                    ),
                                  ),
                                ),
                              ),
                            );

                            if (compact) {
                              return _infoColumn(
                                  compact: true, trailingPoster: posterWidget);
                            }

                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(child: _infoColumn()),
                                const SizedBox(width: 28),
                                posterWidget,
                              ],
                            );
                          },
                        ),
                        if (item.isTv) ...[
                          const SizedBox(height: 32),
                          _episodes(),
                        ] else ...[
                          const SizedBox(height: 32),
                          _scenesSection(),
                        ],
                      ],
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

  Widget _unlockBanner() {
    final normT = item.title.trim().toLowerCase();
    final normP = item.path.replaceAll('\\', '/').toLowerCase();

    return ListenableBuilder(
      listenable: Listenable.merge(
          [PackUnlockStore.instance, ProfilePackRegistry.notifier]),
      builder: (context, _) {
        final pack =
            ProfilePackRegistry.matchTitle(normT, normP, isTv: item.isTv);
        if (pack == null ||
            pack.unlockRule == null ||
            pack.unlockRewardBuilder == null) {
          return const SizedBox.shrink();
        }
        final rule = pack.unlockRule!;
        final user = Api.instance.username.trim();
        final unlocked = !PackUnlockStore.instance.isLocked(pack.id, user);
        String progressText = rule.detailProgressText;
        if (rule.type == 'trilogy') {
          final done = PackUnlockStore.instance.godfatherCompletedCount(user);
          progressText =
              '${rule.detailProgressText} ($done/${rule.targets.length} completed).';
        } else if (rule.type == 'series') {
          final done = PackUnlockStore.instance.cyberpunkCompletedCount(user);
          int tot = PackUnlockStore.instance.cyberpunkTotalCount(user);
          if (tot <= 0 && _seasons.isNotEmpty) {
            for (final s in _seasons) {
              tot += s.episodes.length;
            }
          }
          progressText = tot > 0
              ? 'Watch all episodes to unlock ($done/$tot completed).'
              : 'Watch all episodes to unlock ($done completed).';
        }
        return Padding(
          padding: const EdgeInsets.only(top: 18),
          child: pack.unlockRewardBuilder!(context, unlocked, progressText),
        );
      },
    );
  }

  Widget _infoColumn({bool compact = false, Widget? trailingPoster}) {
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(item.title, style: displayStyle(compact ? 21 : 32, height: 1.1)),
        SizedBox(height: compact ? 6 : 12),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            Tag(item.typeLabel),
            if (item.industryLabel.isNotEmpty) Tag(item.industryLabel),
          ],
        ),
        if (compact) ...[
          const SizedBox(height: 10),
          _infoRow(),
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (trailingPoster != null)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: header),
              const SizedBox(width: 10),
              trailingPoster,
            ],
          )
        else
          header,
        if (!compact) ...[
          const SizedBox(height: 20),
          _infoRow(),
        ],
        if (item.description.isNotEmpty) ...[
          SizedBox(height: compact ? 14 : 20),
          Text(
            item.description,
            style: bodyStyle(
              compact ? 13.5 : 15.5,
              color: AppColors.textDim,
              height: compact ? 1.45 : 1.55,
            ),
          ),
        ],
        _unlockBanner(),
        SizedBox(height: compact ? 16 : 24),
        _actions(),
      ],
    );
  }

  Widget _trailerArea() {
    final banner =
        item.bannerPath != null ? Api.instance.bannerUrl(item) : null;
    final isPhone = MediaQuery.of(context).size.width < 780;

    return AspectRatio(
      aspectRatio: isPhone ? 21 / 9 : 16 / 9,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Colors.black),
          if (_trailerReady)
            Video(
              controller: _trailerVideo,
              controls: NoVideoControls,
              fit: BoxFit.cover,
            )
          else ...[
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [item.colorA, item.colorB],
                ),
              ),
            ),
            if (banner != null)
              Image.network(
                banner,
                headers: Api.instance.headers,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => const SizedBox.shrink(),
              ),
            if (!_trailerFailed)
              const Center(child: CircularProgressIndicator()),
          ],
          const Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 70,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, AppColors.surface],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            top: 14,
            right: 14,
            child: Row(
              children: [
                if (_trailerReady) ...[
                  _RoundButton(
                    icon: _muted
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    tooltip: _muted ? 'Unmute trailer' : 'Mute trailer',
                    onTap: _toggleMute,
                  ),
                  const SizedBox(width: 10),
                ],
                _RoundButton(
                  icon: Icons.close_rounded,
                  tooltip: 'Close',
                  onTap: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, String value) {
    final isPhone = MediaQuery.of(context).size.width < 780;
    return Container(
      padding: isPhone
          ? const EdgeInsets.symmetric(horizontal: 8, vertical: 5)
          : const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(isPhone ? 9 : 14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label,
              style: bodyStyle(isPhone ? 9.5 : 12, color: AppColors.textDim)),
          const SizedBox(height: 2),
          Text(value,
              style: bodyStyle(isPhone ? 11.5 : 15, weight: FontWeight.w800)),
        ],
      ),
    );
  }

  Widget _infoRow() {
    final seasons = _seasons.isNotEmpty ? _seasons.length : item.seasonCount;
    final hasVideo = item.hasVideo;
    final isPhone = MediaQuery.of(context).size.width < 780;

    return Wrap(
      spacing: isPhone ? 6 : 12,
      runSpacing: isPhone ? 6 : 12,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (item.isTv) ...[
          if (seasons != null) _stat('Seasons', seasons.toString()),
        ] else if (hasVideo)
          _stat('Runtime', item.runtimeLabel ?? 'Calculating...'),
        if (hasVideo && item.detailsLoaded && item.quality.isNotEmpty)
          _stat('Quality', item.quality),
        _stat('Release date', item.releaseLabel),
        if (item.detailsLoaded && !item.comingSoon)
          _stat(
            'Subtitles',
            item.hasSubtitles ? item.subtitleLangs.join(', ') : 'None',
          ),
        if (item.comingSoon) ReleaseBadge(item: item),
      ],
    );
  }

  Widget _actions() {
    final playable = item.hasVideo && item.isReleased;
    final isPhone = MediaQuery.of(context).size.width < 780;

    return ListenableBuilder(
      listenable: Listenable.merge([Watchlist.instance, Downloads.instance]),
      builder: (context, _) {
        final saved = Watchlist.instance.contains(item);
        final compactStyle = isPhone
            ? ButtonStyle(
                padding: WidgetStateProperty.all(
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
                minimumSize: WidgetStateProperty.all(const Size(0, 40)),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              )
            : null;

        final playBtn = FilledButton.icon(
          style: compactStyle,
          onPressed: playable ? () => _play() : null,
          icon: const Icon(Icons.play_arrow_rounded, size: 20),
          label: Text(
            _hasSavedProgress
                ? (isPhone ? 'Continue' : 'Continue watching')
                : 'Play',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );

        final restartBtn = OutlinedButton.icon(
          style: compactStyle,
          onPressed: playable ? () => _play(restart: true) : null,
          icon: const Icon(Icons.replay_rounded, size: 18),
          label: const Text('Play', maxLines: 1),
        );

        final watchlistBtn = OutlinedButton.icon(
          style: compactStyle,
          onPressed: () => toggleWatchlist(context, item),
          icon: Icon(
            saved ? Icons.bookmark_added_rounded : Icons.bookmark_add_outlined,
            size: 19,
          ),
          label: Text(
            saved
                ? (isPhone ? 'Watchlisted' : 'In your watchlist')
                : (isPhone ? 'Watchlist' : 'Add to watchlist'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );

        if (isPhone) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: playBtn),
                  if (_hasSavedProgress) ...[
                    const SizedBox(width: 8),
                    restartBtn,
                  ],
                  const SizedBox(width: 8),
                  Expanded(child: watchlistBtn),
                ],
              ),
              if (!kIsWeb) ...[
                const SizedBox(height: 10),
                item.isTv
                    ? _downloadShowButton(playable)
                    : _downloadMovieButton(playable),
              ],
            ],
          );
        }

        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            playBtn,
            if (_hasSavedProgress) restartBtn,
            watchlistBtn,
            if (!kIsWeb)
              item.isTv
                  ? _downloadShowButton(playable)
                  : _downloadMovieButton(playable),
          ],
        );
      },
    );
  }

  Widget _downloadMovieButton(bool playable) {
    final task = Downloads.instance.taskFor(item.category, item.path);
    final done = task?.status == DlStatus.done;
    final busy = task != null &&
        (task.status == DlStatus.queued || task.status == DlStatus.downloading);

    return OutlinedButton.icon(
      onPressed: playable && !done && !busy
          ? () {
              Downloads.instance.downloadMovie(item);
            }
          : null,
      icon: Icon(
        done
            ? Icons.download_done_rounded
            : busy
                ? Icons.downloading_rounded
                : Icons.download_rounded,
      ),
      label: Text(done
          ? 'Downloaded'
          : busy
              ? 'Downloading'
              : 'Download'),
    );
  }

  Widget _downloadShowButton(bool playable) {
    final allQueued = _seasons.isNotEmpty &&
        _seasons.every(
          (s) => s.episodes.every(
            (e) => Downloads.instance.has(item.category, e.path),
          ),
        );

    return OutlinedButton.icon(
      onPressed: playable && _seasons.isNotEmpty && !allQueued
          ? () {
              Downloads.instance.downloadSeries(item, _seasons);
            }
          : null,
      icon: Icon(
        allQueued ? Icons.download_done_rounded : Icons.download_rounded,
      ),
      label: Text(allQueued ? 'Show downloaded' : 'Download show'),
    );
  }

  Widget _scenesSection() {
    final secs = item.runtimeSeconds;
    final isPhone = MediaQuery.of(context).size.width < 780;
    final sceneW = isPhone ? 142.0 : 184.0;
    final sceneH = isPhone ? 80.0 : 104.0;
    if (!item.hasVideo || !item.isReleased) {
      return const SizedBox.shrink();
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Scenes', style: displayStyle(isPhone ? 18 : 20)),
        const SizedBox(height: 10),
        SizedBox(
          height: sceneH,
          child: secs == null
              ? const Center(child: CircularProgressIndicator())
              : Builder(
                  builder: (context) {
                    final shown = math.min(_visibleSceneCount, _maxSceneCount);
                    final hasMore = shown < _maxSceneCount;
                    return ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context).copyWith(
                        dragDevices: {
                          PointerDeviceKind.touch,
                          PointerDeviceKind.mouse,
                          PointerDeviceKind.trackpad,
                          PointerDeviceKind.stylus,
                        },
                      ),
                      child: ListView.separated(
                        controller: _sceneScrollController,
                        scrollDirection: Axis.horizontal,
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        itemCount: shown + (hasMore ? 1 : 0),
                        separatorBuilder: (_, __) => const SizedBox(width: 12),
                        itemBuilder: (_, i) {
                          if (hasMore && i == shown) {
                            return const SizedBox(
                              width: 72,
                              height: 104,
                              child: Center(
                                child: SizedBox(
                                  width: 34,
                                  height: 34,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 3.2,
                                  ),
                                ),
                              ),
                            );
                          }
                          final urls = [
                            for (var k = 0; k < _maxSceneCount; k++)
                              Api.instance.sceneUrl(
                                item.category,
                                item.path,
                                secs * _sceneFractionsFor(secs)[k],
                              ),
                          ];
                          return _SceneTile(
                            key: _sceneKeys[i],
                            url: urls[i],
                            label: '',
                            width: sceneW,
                            height: sceneH,
                            onZoom: (rect) => showSceneZoom(
                              context,
                              urls: urls,
                              initialIndex: i,
                              initialRect: rect,
                              rectForIndex: (idx) => _rectForScene(idx, secs),
                            ),
                          );
                        },
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<Rect?> _rectForScene(int index, int secs) async {
    if (index >= _visibleSceneCount && _visibleSceneCount < _maxSceneCount) {
      final targetCount = math.min(_maxSceneCount, index + _initialSceneCount);
      if (mounted) {
        setState(() => _visibleSceneCount = targetCount);
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    if (_sceneScrollController.hasClients) {
      const tileExtent = 184.0 + 12.0;
      final viewport = _sceneScrollController.position.viewportDimension;
      final desired = (index * tileExtent - (viewport - 184.0) / 2)
          .clamp(0.0, _sceneScrollController.position.maxScrollExtent);
      _sceneScrollController.jumpTo(desired);
      await WidgetsBinding.instance.endOfFrame;
    }
    final box =
        _sceneKeys[index].currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  Widget _episodes() {
    if (_seasonsLoading) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    if (_seasons.isEmpty) {
      return Text(
        'No episodes found for this show.',
        style: bodyStyle(14, color: AppColors.textDim),
      );
    }

    final season = _seasons[math.min(_seasonIdx, _seasons.length - 1)];
    final isPhone = MediaQuery.of(context).size.width < 780;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('Episodes', style: displayStyle(isPhone ? 18 : 22)),
            SizedBox(width: isPhone ? 10 : 20),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: AppColors.surfaceHigh,
                borderRadius: BorderRadius.circular(12),
              ),
              child: DropdownButton<int>(
                value: math.min(_seasonIdx, _seasons.length - 1),
                underline: const SizedBox.shrink(),
                dropdownColor: AppColors.surfaceHigh,
                borderRadius: BorderRadius.circular(12),
                items: [
                  for (var i = 0; i < _seasons.length; i++)
                    DropdownMenuItem(
                      value: i,
                      child: Builder(
                        builder: (_) {
                          final sq = _seasons[i].quality ??
                              item.qualityForSeason(_seasons[i].name);
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text('Season ${_seasons[i].number}'),
                              if (sq.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(8),
                                  child: BackdropFilter(
                                    filter: ImageFilter.blur(
                                      sigmaX: 12,
                                      sigmaY: 12,
                                    ),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2.5,
                                      ),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(8),
                                        gradient: const LinearGradient(
                                          begin: Alignment.topLeft,
                                          end: Alignment.bottomRight,
                                          colors: [
                                            Color(0x3EFFFFFF),
                                            Color(0x34E040FB),
                                          ],
                                        ),
                                        border: Border.all(
                                          color: const Color(0x5AFFFFFF),
                                          width: 1.1,
                                        ),
                                      ),
                                      child: Text(
                                        sq,
                                        style: bodyStyle(
                                          11.5,
                                          weight: FontWeight.w800,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    )
                ],
                onChanged: (v) => setState(() => _seasonIdx = v ?? 0),
              ),
            ),
            if (!kIsWeb)
              ListenableBuilder(
                listenable: Downloads.instance,
                builder: (context, _) {
                  final allQueued = season.episodes.every(
                    (e) => Downloads.instance.has(item.category, e.path),
                  );

                  return IconButton(
                    tooltip: allQueued
                        ? 'Season downloaded'
                        : 'Download season ${season.number}',
                    onPressed: item.isReleased && !allQueued
                        ? () {
                            Downloads.instance.downloadSeason(
                              item,
                              season,
                            );
                          }
                        : null,
                    icon: Icon(
                      allQueued
                          ? Icons.download_done_rounded
                          : Icons.download_rounded,
                    ),
                  );
                },
              ),
          ],
        ),
        const SizedBox(height: 14),
        for (final e in season.episodes) _episodeTile(season, e),
      ],
    );
  }

  Widget _episodeTile(Season season, Episode e) {
    final playable = item.hasVideo && item.isReleased;
    final isPhone = MediaQuery.of(context).size.width < 780;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: EdgeInsets.all(isPhone ? 8 : 10),
      decoration: BoxDecoration(
        color: AppColors.surfaceHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          _SceneTile(
            url: Api.instance.sceneUrl(
              item.category,
              e.path,
              90,
              width: 480,
            ),
            label: '',
            width: isPhone ? 92 : 132,
            height: isPhone ? 52 : 74,
            zoomable: false,
            progress: _episodeProgress[e.path],
            onTap: playable ? () => _play(episodePath: e.path) : null,
          ),
          SizedBox(width: isPhone ? 10 : 16),
          Expanded(
            child: EpisodeTitle(
              e.name,
              style: bodyStyle(isPhone ? 13 : 15, weight: FontWeight.w800),
              maxLines: isPhone ? 2 : 1,
            ),
          ),
          if (!kIsWeb)
            ListenableBuilder(
              listenable: Downloads.instance,
              builder: (context, _) {
                final task = Downloads.instance.taskFor(item.category, e.path);
                final done = task?.status == DlStatus.done;
                final busy = task != null &&
                    (task.status == DlStatus.queued ||
                        task.status == DlStatus.downloading);

                return IconButton(
                  visualDensity:
                      isPhone ? VisualDensity.compact : VisualDensity.standard,
                  tooltip: done
                      ? 'Downloaded'
                      : busy
                          ? 'Downloading'
                          : 'Download episode',
                  onPressed: playable && task == null
                      ? () {
                          Downloads.instance.downloadEpisode(item, season, e);
                        }
                      : null,
                  icon: Icon(
                    done
                        ? Icons.download_done_rounded
                        : busy
                            ? Icons.downloading_rounded
                            : Icons.download_rounded,
                    size: isPhone ? 20 : 24,
                  ),
                );
              },
            ),
          IconButton(
            visualDensity:
                isPhone ? VisualDensity.compact : VisualDensity.standard,
            tooltip: 'Play episode',
            onPressed: playable ? () => _play(episodePath: e.path) : null,
            icon: Icon(Icons.play_circle_outline_rounded,
                size: isPhone ? 22 : 24),
          ),
        ],
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.black.withAlpha(150),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Icon(icon, size: 22, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

class _SceneTile extends StatelessWidget {
  const _SceneTile({
    super.key,
    required this.url,
    required this.label,
    this.width = 184,
    this.height = 104,
    this.zoomable = true,
    this.progress,
    this.onTap,
    this.onZoom,
  });

  final String url;
  final String label;
  final double width;
  final double height;
  final bool zoomable;
  final double? progress;
  final VoidCallback? onTap;
  final ValueChanged<Rect>? onZoom;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (tileContext) => MouseRegion(
        cursor: (zoomable || onTap != null)
            ? SystemMouseCursors.click
            : MouseCursor.defer,
        child: GestureDetector(
          onTap: () {
            if (zoomable) {
              final box = tileContext.findRenderObject() as RenderBox;
              final rect = box.localToGlobal(Offset.zero) & box.size;
              if (onZoom != null) {
                onZoom!(rect);
              } else {
                showSceneZoom(
                  context,
                  urls: [url],
                  initialIndex: 0,
                  initialRect: rect,
                );
              }
            } else {
              onTap?.call();
            }
          },
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(
              width: width,
              height: height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: AppColors.line),
                  Image.network(
                    url,
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    frameBuilder: (c, child, frame, sync) => sync
                        ? child
                        : AnimatedOpacity(
                            opacity: frame == null ? 0 : 1,
                            duration: const Duration(milliseconds: 250),
                            child: child,
                          ),
                    errorBuilder: (_, __, ___) => const Center(
                      child: Icon(
                        Icons.image_not_supported_outlined,
                        color: AppColors.textDim,
                      ),
                    ),
                  ),
                  if (!zoomable)
                    Center(
                      child: Icon(
                        Icons.play_circle_outline_rounded,
                        size: 30,
                        color: Colors.white.withAlpha(220),
                      ),
                    ),
                  if (progress != null)
                    Positioned(
                      left: 6,
                      right: 6,
                      bottom: 6,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 5,
                          backgroundColor: Colors.white.withAlpha(60),
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                  if (label.isNotEmpty)
                    Positioned(
                      left: 10,
                      bottom: 8,
                      child: Text(
                        label,
                        style: bodyStyle(
                          12,
                          weight: FontWeight.w700,
                          color: Colors.white,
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
}

final ValueNotifier<bool> sceneZoomOpen = ValueNotifier<bool>(false);

Future<void> showSceneZoom(
  BuildContext context, {
  required List<String> urls,
  required int initialIndex,
  required Rect initialRect,
  Future<Rect?> Function(int index)? rectForIndex,
  double aspectRatio = 16 / 9,
  VoidCallback? onDismissed,
}) {
  var dismissedFired = false;
  void fireDismissed() {
    if (dismissedFired || onDismissed == null) return;
    dismissedFired = true;
    onDismissed();
  }

  final future = Navigator.of(context).push(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: true,
      barrierColor: Colors.black.withAlpha(215),
      transitionDuration: const Duration(milliseconds: 420),
      reverseTransitionDuration: const Duration(milliseconds: 340),
      pageBuilder: (context, animation, _) {
        if (onDismissed != null && !dismissedFired) {
          animation.addStatusListener((status) {
            if (status == AnimationStatus.dismissed) {
              fireDismissed();
            }
          });
        }
        return _SceneZoomPage(
          urls: urls,
          initialIndex: initialIndex,
          initialRect: initialRect,
          rectForIndex: rectForIndex,
          aspectRatio: aspectRatio,
          animation: animation,
        );
      },
    ),
  );

  return future.whenComplete(() {
    Future<void>.delayed(const Duration(milliseconds: 360), fireDismissed);
  });
}

class _SceneZoomPage extends StatefulWidget {
  const _SceneZoomPage({
    required this.urls,
    required this.initialIndex,
    required this.initialRect,
    required this.animation,
    this.rectForIndex,
    this.aspectRatio = 16 / 9,
  });

  final List<String> urls;
  final int initialIndex;
  final Rect initialRect;
  final Future<Rect?> Function(int index)? rectForIndex;
  final double aspectRatio;
  final Animation<double> animation;

  @override
  State<_SceneZoomPage> createState() => _SceneZoomPageState();
}

class _SceneZoomPageState extends State<_SceneZoomPage> {
  final FocusNode _focusNode = FocusNode();
  late int _index = widget.initialIndex;
  late Rect _activeRect = widget.initialRect;
  int _dir = 1;

  @override
  void initState() {
    super.initState();
    sceneZoomOpen.value = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    sceneZoomOpen.value = false;
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _step(int delta) async {
    if (widget.urls.length <= 1) return;
    final next = _index + delta;
    if (next < 0 || next >= widget.urls.length) return;
    setState(() {
      _dir = delta;
      _index = next;
    });
    if (widget.rectForIndex != null) {
      final updated = await widget.rectForIndex!(next);
      if (mounted && _index == next && updated != null) {
        setState(() => _activeRect = updated);
      }
    }
  }

  Widget _navArrow(
      IconData icon, String tip, bool enabled, VoidCallback onTap) {
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 160),
      opacity: enabled ? 1.0 : 0.25,
      child: Tooltip(
        message: tip,
        child: GlassCircle(
          size: 52,
          onTap: enabled ? onTap : () {},
          child: Icon(icon, size: 30, color: Colors.white),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final curved = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    final size = MediaQuery.of(context).size;
    final ar = widget.aspectRatio;
    final w = math.min(size.width * 0.82, size.height * 0.82 * ar);
    final target = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2),
      width: w,
      height: w / ar,
    );
    final hasPrev = _index > 0;
    final hasNext = _index < widget.urls.length - 1;

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
          return KeyEventResult.ignored;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
          _step(-1);
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
          _step(1);
          return KeyEventResult.handled;
        }
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).pop(),
        child: AnimatedBuilder(
          animation: curved,
          builder: (context, _) {
            final t = curved.value;
            final rect = Rect.lerp(_activeRect, target, t)!;
            final radius = lerpDouble(12, 20, t)!;
            final controlsOpacity = ((t - 0.6) / 0.4).clamp(0.0, 1.0);

            return Stack(
              children: [
                Positioned.fromRect(
                  rect: rect,
                  child: GestureDetector(
                    onTap: () {},
                    onHorizontalDragEnd: (details) {
                      final v = details.primaryVelocity ?? 0;
                      if (v < -180) {
                        _step(1);
                      } else if (v > 180) {
                        _step(-1);
                      }
                    },
                    child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(radius),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withAlpha((120 * t).round()),
                          blurRadius: 40,
                          offset: const Offset(0, 20),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(radius),
                      child: AnimatedSwitcher(
                        duration: const Duration(milliseconds: 220),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        transitionBuilder: (child, anim) {
                          final isIncoming = child.key == ValueKey(_index);
                          final beginOffset = Offset(
                            isIncoming ? 0.08 * _dir : -0.08 * _dir,
                            0,
                          );
                          return FadeTransition(
                            opacity: anim,
                            child: SlideTransition(
                              position: Tween<Offset>(
                                begin: beginOffset,
                                end: Offset.zero,
                              ).animate(anim),
                              child: child,
                            ),
                          );
                        },
                        child: SizedBox.expand(
                          key: ValueKey(_index),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              const ColoredBox(color: AppColors.surfaceHigh),
                              const Center(
                                child: CircularProgressIndicator(),
                              ),
                              Image.network(
                                widget.urls[_index],
                                headers: Api.instance.headers,
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                                errorBuilder: (_, __, ___) =>
                                    const ColoredBox(color: AppColors.line),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  ),
                ),
                if (widget.urls.length > 1 && controlsOpacity > 0.01) ...[
                  Positioned(
                    left: math.max(20.0, target.left - 76),
                    top: target.center.dy - 26,
                    child: Opacity(
                      opacity: controlsOpacity,
                      child: _navArrow(
                        Icons.chevron_left_rounded,
                        'Previous scene (Left arrow)',
                        hasPrev,
                        () => _step(-1),
                      ),
                    ),
                  ),
                  Positioned(
                    right: math.max(20.0, size.width - target.right - 76),
                    top: target.center.dy - 26,
                    child: Opacity(
                      opacity: controlsOpacity,
                      child: _navArrow(
                        Icons.chevron_right_rounded,
                        'Next scene (Right arrow)',
                        hasNext,
                        () => _step(1),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    top: target.bottom + 16,
                    child: IgnorePointer(
                      child: Opacity(
                        opacity: controlsOpacity,
                        child: Center(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 6),
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(999),
                                  gradient: const LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: [
                                      Color(0x3EFFFFFF),
                                      Color(0x34E040FB),
                                    ],
                                  ),
                                  border: Border.all(
                                    color: const Color(0x5AFFFFFF),
                                    width: 1.4,
                                  ),
                                ),
                                child: Text(
                                  '${_index + 1} / ${widget.urls.length}',
                                  style: bodyStyle(13, weight: FontWeight.w800),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}
