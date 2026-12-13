import 'platform_env.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'api.dart';
import 'detail.dart';
import 'downloads.dart';
import 'main.dart' show QbtTempScreen;
import 'widgets.dart';
import 'clips.dart';

enum _Sort {
  none('Default order', null, null),
  addedNew('Date added: newest first', 'added', 'desc'),
  addedOld('Date added: oldest first', 'added', 'asc'),
  releaseNew('Release date: newest first', 'release', 'desc'),
  releaseOld('Release date: oldest first', 'release', 'asc'),
  nameAsc('Name: A to Z', 'name', 'asc'),
  nameDesc('Name: Z to A', 'name', 'desc');

  const _Sort(this.label, this.sort, this.order);
  final String label;
  final String? sort;
  final String? order;
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.industry});

  final Industry industry;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static const int _perPage = 24;

  List<MediaItem> _recent = [];
  List<MediaItem> _upcoming = [];
  List<ProgressEntry> _resume = [];
  List<MediaItem> _shows = [];
  List<MediaItem> _movies = [];
  int _moviesTotal = 0;
  int _page = 1;
  _Sort _sort = _Sort.none;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(refreshActiveStories());
    _loadAll();
  }

  Future<T> _safe<T>(Future<T> f, T fallback) async {
    try {
      return await f;
    } catch (e) {
      _error ??= '$e';
      return fallback;
    }
  }

  Future<void> _loadAll() async {
    final api = Api.instance;
    final ind = widget.industry;
    final emptyPage = LibraryPage([], 0);

    var recent = await _safe(
      api.library(
        industry: ind,
        type: MediaType.movie,
        limit: 500,
        recentOnly: true,
      ),
      emptyPage,
    );

    if (recent.items.isEmpty) {
      recent = await _safe(
        api.library(industry: ind, type: MediaType.movie, limit: 12),
        emptyPage,
      );
    }

    final upcoming = await _safe(api.comingSoon(ind), <MediaItem>[]);
    final resume = await _safe(api.continueWatching(ind), <ProgressEntry>[]);
    final shows = await _safe(
      api.library(industry: ind, type: MediaType.tv, limit: 60),
      emptyPage,
    );
    final movies = await _safe(
      api.library(
        industry: ind,
        type: MediaType.movie,
        page: 1,
        limit: _perPage,
      ),
      emptyPage,
    );

    if (!mounted) return;

    setState(() {
      _recent = recent.items;
      _upcoming = upcoming;
      _resume = resume;
      _shows = shows.items;
      _movies = movies.items;
      _moviesTotal = movies.total;
      _loading = false;
    });
  }

  Future<void> _goToPage(int page) async {
    try {
      final r = await Api.instance.library(
        industry: widget.industry,
        type: MediaType.movie,
        page: page,
        limit: _perPage,
        sort: _sort.sort,
        order: _sort.order,
      );

      if (!mounted) return;

      setState(() {
        _page = page;
        _movies = r.items;
        _moviesTotal = r.total;
      });
    } catch (_) {}
  }

  Map<String, double> get _progressMap =>
      {for (final p in _resume) p.item.id: p.fraction};

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    final name = widget.industry.folder;
    final progressMap = _progressMap;

    return ListView(
      padding: const EdgeInsets.only(top: 24, bottom: 48),
      children: [
        if (_error != null && _recent.isEmpty && _shows.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 0, 32, 24),
            child: Text(
              'Could not load the $name library: $_error',
              style: bodyStyle(14, color: Colors.redAccent),
            ),
          ),
        const StoriesRow(),
        Padding(
          padding: EdgeInsets.symmetric(
              horizontal: MediaQuery.of(context).size.width < 780 ? 18 : 32),
          child: Text('Recently added in $name',
              style: displayStyle(
                  MediaQuery.of(context).size.width < 780 ? 21 : 26)),
        ),
        const SizedBox(height: 18),
        _HeroCarousel(items: _recent, resume: _resume),
        const SizedBox(height: 36),
        Shelf(
          title: 'Coming soon',
          items: _upcoming,
          trailing: TextButton(
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const QbtTempScreen(),
                ),
              );
            },
            style: TextButton.styleFrom(
              foregroundColor: AppColors.primaryLight,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            ),
            child: Text(
              'View downloads',
              style: bodyStyle(
                14,
                weight: FontWeight.w800,
                color: AppColors.primaryLight,
              ),
            ),
          ),
          emptyMessage: 'Nothing is coming soon right now.',
          cardBuilder: (context, item) =>
              MediaCard(item: item, showRelease: true),
        ),
        const SizedBox(height: 28),
        if (_resume.isNotEmpty) ...[
          Shelf(
            title: 'Continue watching',
            items: [for (final p in _resume) p.item],
            cardBuilder: (context, item) {
              final p = _resume.firstWhere((e) => e.item.id == item.id);
              return MediaCard(
                item: item,
                progress: p.fraction,
                caption: p.caption,
                onTap: () => openPlayer(
                  context,
                  item,
                  episodePath: item.isTv ? p.filePath : null,
                  startSeconds: p.position,
                ),
              );
            },
          ),
          const SizedBox(height: 28),
        ],
        Shelf(
          title: 'Recently added',
          items: _recent,
          emptyMessage: 'No movies found.',
          cardBuilder: (_, item) =>
              MediaCard(item: item, progress: progressMap[item.id]),
        ),
        const SizedBox(height: 28),
        Shelf(
          title: 'TV Shows',
          items: _shows,
          emptyMessage: 'No TV shows found.',
          cardBuilder: (_, item) =>
              MediaCard(item: item, progress: progressMap[item.id]),
        ),
        const SizedBox(height: 28),
        _moviesGrid(),
      ],
    );
  }

  void _setSort(_Sort v) {
    setState(() => _sort = v);
    _goToPage(1);
  }

  Widget _sortMenu() {
    final active = _sort != _Sort.none;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (active)
          TextButton.icon(
            onPressed: () => _setSort(_Sort.none),
            icon: const Icon(Icons.close_rounded, size: 18),
            label: const Text('Clear filter'),
          ),
        PopupMenuButton<_Sort>(
          tooltip: 'Sort movies',
          color: AppColors.surfaceHigh,
          onSelected: _setSort,
          itemBuilder: (_) => [
            for (final v in _Sort.values.where((v) => v != _Sort.none))
              PopupMenuItem(
                value: v,
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      child: v == _sort
                          ? const Icon(Icons.check_rounded, size: 18)
                          : null,
                    ),
                    Text(v.label, style: bodyStyle(14)),
                  ],
                ),
              ),
          ],
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              color:
                  active ? AppColors.primary.withAlpha(60) : AppColors.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: active ? AppColors.primary : AppColors.line,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.sort_rounded, size: 18),
                const SizedBox(width: 8),
                Text(
                  active ? _sort.label : 'Sort / filter',
                  style: bodyStyle(13.5, weight: FontWeight.w700),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  List<int?> _pageNumbers(int pages) {
    final out = <int?>[];
    int? last;

    for (var i = 1; i <= pages; i++) {
      final show = i == 1 || i == pages || (i - _page).abs() <= 2;
      if (!show) continue;
      if (last != null && i - last > 1) out.add(null);
      out.add(i);
      last = i;
    }

    return out;
  }

  Widget _moviesGrid() {
    final pages = math.max(1, (_moviesTotal / _perPage).ceil());
    final start = (_page - 1) * _perPage;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(
              horizontal: MediaQuery.of(context).size.width < 780 ? 18 : 32),
          child: Row(
            children: [
              Text('Movies',
                  style: displayStyle(
                      MediaQuery.of(context).size.width < 780 ? 20 : 24)),
              const SizedBox(width: 12),
              if (_moviesTotal > 0)
                Text(
                  '${start + 1}-${start + _movies.length} of $_moviesTotal',
                  style: bodyStyle(14, color: AppColors.textDim),
                ),
              const Spacer(),
              _sortMenu(),
            ],
          ),
        ),
        const SizedBox(height: 16),
        PosterGrid(
            items: _movies, shrinkWrap: true, progressById: _progressMap),
        const SizedBox(height: 24),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              tooltip: 'Previous page',
              onPressed: _page > 1 ? () => _goToPage(_page - 1) : null,
              icon: const Icon(Icons.chevron_left_rounded),
            ),
            for (final n in _pageNumbers(pages))
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: n == null
                    ? Text(
                        '...',
                        style: bodyStyle(14, color: AppColors.textDim),
                      )
                    : Material(
                        color:
                            n == _page ? AppColors.primary : AppColors.surface,
                        borderRadius: BorderRadius.circular(10),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => _goToPage(n),
                          child: SizedBox(
                            width: 38,
                            height: 38,
                            child: Center(
                              child: Text(
                                '$n',
                                style: bodyStyle(14, weight: FontWeight.w800),
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            IconButton(
              tooltip: 'Next page',
              onPressed: _page < pages ? () => _goToPage(_page + 1) : null,
              icon: const Icon(Icons.chevron_right_rounded),
            ),
          ],
        ),
      ],
    );
  }
}

class _HeroCarousel extends StatefulWidget {
  const _HeroCarousel({required this.items, this.resume = const []});

  final List<MediaItem> items;
  final List<ProgressEntry> resume;

  @override
  State<_HeroCarousel> createState() => _HeroCarouselState();
}

class _HeroCarouselState extends State<_HeroCarousel> {
  PageController? _pagesCtrl;
  double _lastFraction = 0.75;

  PageController _controllerFor(double fraction) {
    if (_pagesCtrl == null || (_lastFraction - fraction).abs() > 0.01) {
      final initial = _pagesCtrl != null && _pagesCtrl!.hasClients
          ? (_pagesCtrl!.page?.round() ?? _index)
          : _index;
      _pagesCtrl?.dispose();
      _lastFraction = fraction;
      _pagesCtrl =
          PageController(viewportFraction: fraction, initialPage: initial);
    }
    return _pagesCtrl!;
  }

  PageController get _pages => _pagesCtrl!;
  Timer? _timer;
  int _index = 0;
  bool _hovering = false;
  DateTime _lastActivity = DateTime.now();

  @override
  void initState() {
    super.initState();
    _controllerFor(0.75);
    _prefetch(0);

    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final frac = MediaQuery.of(context).size.width < 780 ? 0.86 : 0.75;
      _controllerFor(frac);
      final n = widget.items.length;
      if (_hovering || !_pages.hasClients || n < 2) return;
      if (DateTime.now().difference(_lastActivity) <
          const Duration(seconds: 9)) {
        return;
      }

      _lastActivity = DateTime.now();

      if (_index + 1 >= n) {
        _pages.jumpToPage(0);
      } else {
        _go(_index + 1, user: false);
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pages.dispose();
    super.dispose();
  }

  void _touch() => _lastActivity = DateTime.now();

  void _go(int i, {bool user = true}) {
    if (user) _touch();

    _pages.animateToPage(
      i,
      duration: const Duration(milliseconds: 620),
      curve: Curves.easeOutCubic,
    );
  }

  void _prefetch(int i) {
    for (var j = i - 1; j <= i + 2; j++) {
      if (j < 0 || j >= widget.items.length) continue;
      final m = widget.items[j];
      m.loadDetails().then((_) => m.loadRuntime());
    }
  }

  double _pageValue() {
    if (_pages.hasClients && _pages.position.haveDimensions) {
      return _pages.page ?? _index.toDouble();
    }

    return _index.toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final screenW = MediaQuery.of(context).size.width;
    final isPhone = screenW < 780;
    final frac = isPhone ? 0.86 : 0.75;
    _controllerFor(frac);
    final cardW = screenW * frac;
    final n = widget.items.length;

    if (n == 0) {
      return SizedBox(
        height: 120,
        child: Center(
          child: Text(
            'No movies in this library yet.',
            style: bodyStyle(14, color: AppColors.textDim),
          ),
        ),
      );
    }

    return MouseRegion(
      onEnter: (_) => _hovering = true,
      onExit: (_) {
        _hovering = false;
        _touch();
      },
      child: Column(
        children: [
          ClipRect(
            child: ShaderMask(
              shaderCallback: (bounds) => const LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [
                  Colors.transparent,
                  Colors.white,
                  Colors.white,
                  Colors.transparent,
                ],
                stops: [0.0, 0.035, 0.965, 1.0],
              ).createShader(bounds),
              blendMode: BlendMode.dstIn,
              child: SizedBox(
                height: isPhone ? (cardW / 1.72).clamp(192.0, 260.0) : 444.0,
                child: NotificationListener<ScrollNotification>(
                  onNotification: (note) {
                    if ((note is ScrollStartNotification &&
                            note.dragDetails != null) ||
                        (note is ScrollUpdateNotification &&
                            note.dragDetails != null) ||
                        note is UserScrollNotification) {
                      _touch();
                    }

                    return false;
                  },
                  child: PageView.builder(
                    controller: _pages,
                    physics: const _EasyPageScrollPhysics(),
                    allowImplicitScrolling: true,
                    clipBehavior: Clip.none,
                    itemCount: n,
                    onPageChanged: (i) {
                      setState(() => _index = i);
                      _prefetch(i);
                    },
                    itemBuilder: (_, i) => AnimatedBuilder(
                      animation: _pages,
                      builder: (context, _) {
                        final delta =
                            (i - _pageValue()).clamp(-1.0, 1.0).toDouble();

                        ProgressEntry? prog;
                        for (final r in widget.resume) {
                          if (r.item.id == widget.items[i].id) {
                            prog = r;
                            break;
                          }
                        }
                        return _HeroSlide(
                          item: widget.items[i],
                          progress: prog,
                          delta: delta,
                          onTapSide: () => _go(i),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: 'Previous',
                onPressed: () => _go((_index - 1 + n) % n),
                icon: const Icon(Icons.chevron_left_rounded),
              ),
              if (n <= 12)
                for (var i = 0; i < n; i++)
                  GestureDetector(
                    onTap: () => _go(i),
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 250),
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        width: i == _index ? 28 : 8,
                        height: 8,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(4),
                          color:
                              i == _index ? AppColors.primary : AppColors.line,
                        ),
                      ),
                    ),
                  )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(
                    '${_index + 1} / $n',
                    style: bodyStyle(
                      14,
                      weight: FontWeight.w700,
                      color: AppColors.textDim,
                    ),
                  ),
                ),
              IconButton(
                tooltip: 'Next',
                onPressed: () => _go((_index + 1) % n),
                icon: const Icon(Icons.chevron_right_rounded),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _HeroSlide extends StatefulWidget {
  const _HeroSlide({
    required this.item,
    this.progress,
    required this.delta,
    required this.onTapSide,
  });

  final MediaItem item;
  final ProgressEntry? progress;
  final double delta;
  final VoidCallback onTapSide;

  @override
  State<_HeroSlide> createState() => _HeroSlideState();
}

class _HeroSlideState extends State<_HeroSlide> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final delta = widget.delta;
    final dist = delta.abs();
    final hv = _hover ? 1.0 : 0.0;

    final screenW = MediaQuery.of(context).size.width;
    final scale = (screenW / 1280.0).clamp(0.32, 1.0);
    final shiftX = -delta * 108.0 * scale;
    final rotY = delta * 0.48;

    final card = Transform(
      alignment: Alignment.center,
      transform: Matrix4.identity()
        ..setEntry(3, 2, 0.00075)
        ..translateByDouble(shiftX, dist * 6.0, 0.0, 1.0)
        ..rotateY(rotY)
        ..scaleByDouble(1 - dist * 0.08, 1 - dist * 0.08, 1.0, 1.0),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
        child: RepaintBoundary(
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(30),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withAlpha(140),
                  blurRadius: 28,
                  offset: const Offset(0, 16),
                ),
                if (dist < 0.5)
                  BoxShadow(
                    color: const Color(0xFFE040FB)
                        .withAlpha((38 + 42 * hv).round()),
                    blurRadius: 36,
                    offset: const Offset(0, 12),
                  ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(30),
              child: ListenableBuilder(
                listenable: item,
                builder: (context, _) => Stack(
                  fit: StackFit.expand,
                  children: [
                    _background(item, delta),
                    Positioned.fill(
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(30),
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                Colors.white.withAlpha(32),
                                const Color(0xFFE040FB).withAlpha(20),
                                Colors.black.withAlpha(40),
                              ],
                              stops: const [0.0, 0.45, 1.0],
                            ),
                            border: Border.all(
                              color: Colors.white
                                  .withAlpha((72 - 30 * dist).round()),
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                    LayoutBuilder(
                      builder: (context, c) {
                        final s = (c.maxWidth / 960.0).clamp(0.42, 1.0);
                        final posterBtn = _PosterButton(
                          item: item,
                          delta: delta,
                          hover: hv,
                          onHover: (h) {
                            if (h != _hover) setState(() => _hover = h);
                          },
                          onOpen: (rect, onDismissed) => showDetailDialog(
                            context,
                            item,
                            flip: true,
                            fromRect: rect,
                            onDismissed: onDismissed,
                          ),
                        );

                        final compact = s < 0.72;
                        return Stack(
                          children: [
                            Positioned(
                              right: compact ? 14.0 : 54 * s,
                              top: compact ? 14.0 : 32 * s,
                              bottom: compact ? 46.0 : 32 * s,
                              child: AspectRatio(
                                aspectRatio: 2 / 3,
                                child: posterBtn,
                              ),
                            ),
                            Padding(
                              padding: compact
                                  ? const EdgeInsets.fromLTRB(16, 14, 14, 12)
                                  : EdgeInsets.fromLTRB(
                                      52 * s, 36 * s, 52 * s, 36 * s),
                              child: Opacity(
                                opacity:
                                    (1 - dist * 1.8).clamp(0.0, 1.0).toDouble(),
                                child: IgnorePointer(
                                  ignoring: dist > 0.4,
                                  child: _SlideText(
                                    item: item,
                                    progress: widget.progress,
                                    scale: s,
                                    textWidthFraction: compact ? 0.62 : null,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    return dist > 0.5
        ? MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: widget.onTapSide,
              child: card,
            ),
          )
        : card;
  }

  Widget _background(MediaItem item, double delta) {
    final banner =
        item.bannerPath != null ? Api.instance.bannerUrl(item) : null;

    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.lerp(item.colorA, AppColors.bg, 0.42)!,
                Color.lerp(item.colorB, AppColors.bg, 0.62)!,
              ],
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
        ColoredBox(
          color: AppColors.primary.withAlpha(banner != null ? 24 : 42),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [
                AppColors.bg.withAlpha(235),
                AppColors.bg.withAlpha(125),
                Colors.transparent,
              ],
              stops: const [0, 0.55, 1],
            ),
          ),
        ),
      ],
    );
  }
}

class _PosterButton extends StatefulWidget {
  const _PosterButton({
    required this.item,
    required this.delta,
    required this.hover,
    required this.onHover,
    required this.onOpen,
  });

  final MediaItem item;
  final double delta;
  final double hover;
  final ValueChanged<bool> onHover;
  final Future<void> Function(Rect rect, VoidCallback onDismissed) onOpen;

  @override
  State<_PosterButton> createState() => _PosterButtonState();
}

class _PosterButtonState extends State<_PosterButton> {
  final GlobalKey _slotKey = GlobalKey();
  bool _hidden = false;
  bool _isHovered = false;

  Future<void> _tap() async {
    if (_hidden) return;
    final box = _slotKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final topLeft = box.localToGlobal(Offset.zero);
    final bottomRight = box.localToGlobal(box.size.bottomRight(Offset.zero));
    final rect = Rect.fromPoints(topLeft, bottomRight);
    setState(() {
      _hidden = true;
      _isHovered = false;
    });
    widget.onHover(false);
    await widget.onOpen(rect, () {
      if (mounted) setState(() => _hidden = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final swipeTilt = -widget.delta * 0.25;

    return SizedBox.expand(
      key: _slotKey,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hidden) {
            setState(() => _isHovered = true);
            widget.onHover(true);
          }
        },
        onExit: (_) {
          setState(() => _isHovered = false);
          widget.onHover(false);
        },
        child: GestureDetector(
          onTap: _tap,
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(end: _isHovered ? 1.0 : 0.0),
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
            builder: (context, h, child) {
              return Opacity(
                opacity: _hidden ? 0.0 : 1.0,
                child: Transform.rotate(
                  angle: 0.06 * (1 - 0.5 * h),
                  child: Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..setEntry(3, 2, 0.0012)
                      ..rotateY(swipeTilt - 0.18 * h)
                      ..rotateX(0.06 * h)
                      ..scaleByDouble(1.0 + 0.06 * h, 1.0 + 0.06 * h, 1.0, 1.0),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withAlpha(140),
                            blurRadius: 32,
                            offset: const Offset(0, 16),
                          ),
                          if (h > 0.01)
                            BoxShadow(
                              color: AppColors.primary
                                  .withAlpha((190 * h).round()),
                              blurRadius: 64 * h + 1,
                              spreadRadius: 6 * h,
                            ),
                        ],
                      ),
                      child: child,
                    ),
                  ),
                ),
              );
            },
            child: PosterArt(item: widget.item),
          ),
        ),
      ),
    );
  }
}

class _SlideText extends StatelessWidget {
  const _SlideText({
    required this.item,
    this.progress,
    this.scale = 1.0,
    this.textWidthFraction,
  });

  final MediaItem item;
  final ProgressEntry? progress;
  final double scale;
  final double? textWidthFraction;

  @override
  Widget build(BuildContext context) {
    final s = scale;
    final compact = s < 0.72;
    final badges = Wrap(
      spacing: 6 * s,
      runSpacing: 6 * s,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (item.industryLabel.isNotEmpty) Tag(item.industryLabel),
        SubtitleBadge(item: item, expanded: !compact),
      ],
    );
    final headerBlock = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (compact)
          Transform.scale(
            scale: 0.78,
            alignment: Alignment.centerLeft,
            child: badges,
          )
        else
          badges,
        SizedBox(height: 14 * s),
        Text(
          item.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: displayStyle((44 * s).clamp(18.0, 44.0), height: 1.05),
        ),
        SizedBox(height: 10 * s),
        MetaLine(item: item, size: (15 * s).clamp(11.0, 15.0)),
      ],
    );

    final upperContent = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        headerBlock,
        SizedBox(height: compact ? 8 : 12 * s),
        Expanded(
          child: item.description.isEmpty
              ? const SizedBox.shrink()
              : Container(
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(55),
                    borderRadius: BorderRadius.circular(compact ? 10 : 14 * s),
                    border: Border.all(color: Colors.white.withAlpha(36)),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (_) => true,
                    child: SingleChildScrollView(
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      padding: EdgeInsets.fromLTRB(
                        compact ? 10 : 14 * s,
                        compact ? 7 : 10 * s,
                        compact ? 10 : 14 * s,
                        compact ? 7 : 10 * s,
                      ),
                      child: Text(
                        item.description,
                        style: bodyStyle((15.0 * s).clamp(11.0, 15.0),
                            height: 1.32),
                      ),
                    ),
                  ),
                ),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: textWidthFraction != null
              ? FractionallySizedBox(
                  widthFactor: textWidthFraction,
                  alignment: Alignment.centerLeft,
                  child: upperContent,
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 540),
                  child: upperContent,
                ),
        ),
        SizedBox(height: compact ? 10 : 14 * s),
        ListenableBuilder(
          listenable:
              Listenable.merge([Watchlist.instance, Downloads.instance]),
          builder: (context, _) {
            final saved = Watchlist.instance.contains(item);
            final playable = item.hasVideo && item.isReleased;
            final task = Downloads.instance.taskFor(item.category, item.path);
            final done = task?.status == DlStatus.done;
            final busy = task != null &&
                (task.status == DlStatus.queued ||
                    task.status == DlStatus.downloading);

            final btnPad = EdgeInsets.symmetric(
              horizontal: compact ? 10.0 : 16.0,
              vertical: compact ? 6.5 : 10.0,
            );
            final btnText =
                bodyStyle(compact ? 11.0 : 13.5, weight: FontWeight.w800);
            final iconSz = compact ? 14.5 : 18.0;
            final filledSt = FilledButton.styleFrom(
              enabledMouseCursor: SystemMouseCursors.click,
              padding: btnPad,
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              textStyle: btnText,
            );
            final outlinedSt = OutlinedButton.styleFrom(
              enabledMouseCursor: SystemMouseCursors.click,
              padding: btnPad,
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              textStyle: btnText,
            );

            return FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (progress != null) ...[
                    FilledButton.icon(
                      style: filledSt,
                      onPressed: () => openPlayer(
                        context,
                        item,
                        episodePath: item.isTv ? progress!.filePath : null,
                        startSeconds: progress!.position,
                      ),
                      icon: Icon(Icons.play_arrow_rounded, size: iconSz),
                      label: Text(compact ? 'Continue' : 'Continue watching'),
                    ),
                    SizedBox(width: 10 * s),
                    OutlinedButton.icon(
                      style: outlinedSt,
                      onPressed: () => openPlayer(
                        context,
                        item,
                        startSeconds: 0.001,
                      ),
                      icon: Icon(Icons.replay_rounded, size: iconSz),
                      label: const Text('Play'),
                    ),
                  ] else
                    FilledButton.icon(
                      style: filledSt,
                      onPressed: () => openPlayer(context, item),
                      icon: Icon(Icons.play_arrow_rounded, size: iconSz),
                      label: const Text('Play'),
                    ),
                  SizedBox(width: 10 * s),
                  OutlinedButton.icon(
                    style: outlinedSt,
                    onPressed: () => toggleWatchlist(context, item),
                    icon: Icon(
                      saved
                          ? Icons.bookmark_added_rounded
                          : Icons.bookmark_add_outlined,
                      size: iconSz,
                    ),
                    label: Text(
                      saved
                          ? (compact ? 'Watchlisted' : 'In your watchlist')
                          : 'Watchlist',
                    ),
                  ),
                  if (!item.isTv && !PlatformEnv.isWeb) ...[
                    SizedBox(width: 10 * s),
                    OutlinedButton.icon(
                      style: outlinedSt,
                      onPressed: playable && !done && !busy
                          ? () => Downloads.instance.downloadMovie(item)
                          : null,
                      icon: Icon(
                        done
                            ? Icons.download_done_rounded
                            : busy
                                ? Icons.downloading_rounded
                                : Icons.download_rounded,
                        size: iconSz,
                      ),
                      label: Text(
                        done
                            ? 'Downloaded'
                            : busy
                                ? 'Downloading'
                                : 'Download',
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ],
    );
  }
}

class _EasyPageScrollPhysics extends PageScrollPhysics {
  const _EasyPageScrollPhysics({super.parent});

  @override
  _EasyPageScrollPhysics applyTo(ScrollPhysics? ancestor) {
    return _EasyPageScrollPhysics(parent: buildParent(ancestor));
  }

  @override
  double get minFlingVelocity => 120.0;

  @override
  double get dragStartDistanceMotionThreshold => 4.0;

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    if ((velocity <= 0.0 && position.pixels <= position.minScrollExtent) ||
        (velocity >= 0.0 && position.pixels >= position.maxScrollExtent)) {
      return super.createBallisticSimulation(position, velocity);
    }
    final tolerance = toleranceFor(position);
    final pageWidth = position.viewportDimension;
    final currentPage = position.pixels / pageWidth;
    double targetPage;
    if (velocity.abs() >= minFlingVelocity) {
      targetPage = velocity > 0
          ? currentPage.ceilToDouble()
          : currentPage.floorToDouble();
    } else {
      final frac = currentPage - currentPage.floorToDouble();
      if (frac > 0.18 && frac < 0.5) {
        targetPage = currentPage.ceilToDouble();
      } else if (frac >= 0.5 && frac < 0.82) {
        targetPage = currentPage.floorToDouble();
      } else {
        targetPage = currentPage.roundToDouble();
      }
    }
    final target = (targetPage * pageWidth)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() < tolerance.distance &&
        velocity.abs() < tolerance.velocity) {
      return null;
    }
    return ScrollSpringSimulation(
      spring,
      position.pixels,
      target,
      velocity,
      tolerance: tolerance,
    );
  }
}
