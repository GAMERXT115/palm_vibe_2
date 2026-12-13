import 'platform_env.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'detail.dart';
import 'miniplayer.dart';
import 'social.dart';

final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();

class AppConfig {
  static const String appName = 'Palm Vibe';
  static const String logoAsset = 'assets/icon/app_icon.png';
}

class AppColors {
  static const Color bg = Color(0xFF0A0612);
  static const Color surface = Color(0xFF140D22);
  static const Color surfaceHigh = Color(0xFF1F1533);
  static const Color line = Color(0xFF2D2046);
  static const Color primary = Color(0xFF8B5CF6);
  static const Color primaryLight = Color(0xFFC4B5FD);
  static const Color text = Color(0xFFF3EEFF);
  static const Color textDim = Color(0xFF9C8FBF);
  static const Color green = Color(0xFF16A34A);
}

TextStyle displayStyle(
  double size, {
  Color color = AppColors.text,
  FontWeight weight = FontWeight.w700,
  double? height,
  double letterSpacing = -0.4,
}) =>
    GoogleFonts.sora(
      fontSize: size,
      fontWeight: weight,
      color: color,
      height: height,
      letterSpacing: letterSpacing,
    );

TextStyle bodyStyle(
  double size, {
  Color color = AppColors.text,
  FontWeight weight = FontWeight.w500,
  double? height,
}) =>
    GoogleFonts.manrope(
      fontSize: size,
      fontWeight: weight,
      color: color,
      height: height,
    );

ThemeData buildTheme() {
  final base = ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    scaffoldBackgroundColor: AppColors.bg,
    colorScheme: const ColorScheme.dark(
      primary: AppColors.primary,
      onPrimary: Colors.white,
      surface: AppColors.surface,
      onSurface: AppColors.text,
    ),
  );
  final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(14),
  );

  return base.copyWith(
    textTheme: GoogleFonts.manropeTextTheme(base.textTheme)
        .apply(bodyColor: AppColors.text, displayColor: AppColors.text),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
        shape: shape,
        textStyle: bodyStyle(15, weight: FontWeight.w700),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.text,
        side: const BorderSide(color: AppColors.line),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
        shape: shape,
        textStyle: bodyStyle(15, weight: FontWeight.w700),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: AppColors.primaryLight,
        textStyle: bodyStyle(14, weight: FontWeight.w700),
      ),
    ),

  );
}

void showToast(BuildContext context, String message) {
  SocialService.instance.toast(message);
}

void toggleWatchlist(BuildContext context, MediaItem item) {
  final adding = !Watchlist.instance.contains(item);
  Watchlist.instance.toggle(item);
  showToast(
    context,
    adding ? 'Added to watchlist' : 'Removed from watchlist',
  );
}

void openPlayer(
  BuildContext context,
  MediaItem item, {
  String? episodePath,
  double startSeconds = 0,
}) {
  Navigator.of(context).push(
    playerRoute(
      item: item,
      episodePath: episodePath,
      startSeconds: startSeconds,
    ),
  );
}

String releaseCountdown(Duration left) {
  String two(int n) => n.toString().padLeft(2, '0');

  if (left.inHours < 24) {
    return '${two(left.inHours)}:${two(left.inMinutes % 60)}:${two(left.inSeconds % 60)}';
  }

  final days = left.inDays;

  if (days <= 31) {
    return '$days ${days == 1 ? 'day' : 'days'}';
  }

  if (days < 365) {
    final months = math.max(1, days ~/ 30);
    return '$months ${months == 1 ? 'month' : 'months'}';
  }

  final years = math.max(1, days ~/ 365);
  return '$years ${years == 1 ? 'year' : 'years'}';
}

class WindowButtons extends StatelessWidget {
  const WindowButtons({super.key, this.height = 52});

  final double height;

  @override
  Widget build(BuildContext context) {
    if (!PlatformEnv.isDesktop) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _WinBtn(
          Icons.remove_rounded,
          'Minimize',
          () => DesktopNotch.instance.minimizeOrNotch(),
          height: height,
        ),
        _WinBtn(
          Icons.crop_square_rounded,
          'Maximize',
          height: height,
          () async {
            if (await windowManager.isMaximized()) {
              await windowManager.unmaximize();
            } else {
              await windowManager.maximize();
            }
          },
        ),
        _WinBtn(
          Icons.close_rounded,
          'Close',
          () => windowManager.close(),
          danger: true,
          height: height,
        ),
      ],
    );
  }
}

class _WinBtn extends StatelessWidget {
  const _WinBtn(
    this.icon,
    this.tooltip,
    this.onTap, {
    this.danger = false,
    this.height = 52,
  });

  final double height;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        hoverColor:
            danger ? Colors.red.withAlpha(200) : Colors.white.withAlpha(30),
        onTap: onTap,
        child: SizedBox(
          width: 46,
          height: height,
          child: Icon(icon, size: 16, color: Colors.white),
        ),
      ),
    );
  }
}

class PosterArt extends StatefulWidget {
  const PosterArt({super.key, required this.item, this.radius = 16});

  final MediaItem item;
  final double radius;

  @override
  State<PosterArt> createState() => _PosterArtState();
}

class _PosterArtState extends State<PosterArt> {
  static final Map<String, List<Color>> _paletteCache = {};

  late String _url;
  late List<Color> _colors;

  int _attempt = 0;
  bool _paletteReady = false;

  Timer? _retryTimer;
  ImageStream? _paletteStream;
  ImageStreamListener? _paletteListener;

  @override
  void initState() {
    super.initState();
    _setPosterUrl(Api.instance.posterUrl(widget.item));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _attachPaletteListener();
  }

  @override
  void didUpdateWidget(covariant PosterArt oldWidget) {
    super.didUpdateWidget(oldWidget);

    final nextUrl = Api.instance.posterUrl(widget.item);
    if (nextUrl == _url) return;

    _removePaletteListener();
    _retryTimer?.cancel();
    _attempt = 0;
    _setPosterUrl(nextUrl);
    _attachPaletteListener();
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _removePaletteListener();
    super.dispose();
  }

  void _setPosterUrl(String url) {
    _url = url;
    final cached = _paletteCache[url];

    if (cached == null) {
      _colors = [widget.item.colorA, widget.item.colorB];
      _paletteReady = false;
    } else {
      _colors = cached;
      _paletteReady = true;
    }
  }

  void _removePaletteListener() {
    final stream = _paletteStream;
    final listener = _paletteListener;

    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }

    _paletteStream = null;
    _paletteListener = null;
  }

  void _attachPaletteListener() {
    if (_paletteReady || !mounted) return;

    _removePaletteListener();

    final stream = NetworkImage(_url, headers: Api.instance.headers).resolve(
      createLocalImageConfiguration(context),
    );

    final listener = ImageStreamListener(
      (imageInfo, synchronousCall) => _handlePaletteImage(imageInfo),
      onError: (Object error, StackTrace? stackTrace) {},
    );

    _paletteStream = stream;
    _paletteListener = listener;
    stream.addListener(listener);
  }

  void _handlePaletteImage(ImageInfo imageInfo) {
    final url = _url;
    _retryTimer?.cancel();
    _retryTimer = null;

    _extractPalette(imageInfo.image).then((palette) {
      if (!mounted || url != _url) return;

      final colors = palette ?? [widget.item.colorA, widget.item.colorB];

      if (palette != null) {
        if (_paletteCache.length >= 300 && !_paletteCache.containsKey(url)) {
          _paletteCache.remove(_paletteCache.keys.first);
        }
        _paletteCache[url] = palette;
      }

      setState(() {
        _colors = colors;
        _paletteReady = true;
      });
    });
  }

  Future<List<Color>?> _extractPalette(ui.Image source) async {
    try {
      const sampleWidth = 16;
      const sampleHeight = 24;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);

      canvas.drawImageRect(
        source,
        Rect.fromLTWH(
          0,
          0,
          source.width.toDouble(),
          source.height.toDouble(),
        ),
        Rect.fromLTWH(
          0,
          0,
          sampleWidth.toDouble(),
          sampleHeight.toDouble(),
        ),
        Paint()..filterQuality = FilterQuality.low,
      );

      final thumbnail =
          await recorder.endRecording().toImage(sampleWidth, sampleHeight);
      final data = await thumbnail.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      thumbnail.dispose();

      if (data == null) return null;

      final pixels = <List<double>>[];

      for (var i = 0; i < sampleWidth * sampleHeight; i++) {
        final offset = i * 4;
        if (data.getUint8(offset + 3) < 32) continue;

        pixels.add([
          data.getUint8(offset).toDouble(),
          data.getUint8(offset + 1).toDouble(),
          data.getUint8(offset + 2).toDouble(),
        ]);
      }

      if (pixels.isEmpty) return null;

      final centers = [
        List<double>.from(pixels.first),
        List<double>.from(pixels[pixels.length ~/ 2]),
      ];

      for (var iteration = 0; iteration < 6; iteration++) {
        final sums = [
          [0.0, 0.0, 0.0],
          [0.0, 0.0, 0.0],
        ];
        final counts = [0, 0];

        for (final pixel in pixels) {
          final firstDistance = _colorDistance(pixel, centers[0]);
          final secondDistance = _colorDistance(pixel, centers[1]);
          final group = firstDistance <= secondDistance ? 0 : 1;

          for (var channel = 0; channel < 3; channel++) {
            sums[group][channel] += pixel[channel];
          }

          counts[group]++;
        }

        for (var group = 0; group < 2; group++) {
          if (counts[group] == 0) continue;

          for (var channel = 0; channel < 3; channel++) {
            centers[group][channel] = sums[group][channel] / counts[group];
          }
        }
      }

      return [
        Color.fromARGB(
          255,
          _channel(centers[0][0]),
          _channel(centers[0][1]),
          _channel(centers[0][2]),
        ),
        Color.fromARGB(
          255,
          _channel(centers[1][0]),
          _channel(centers[1][1]),
          _channel(centers[1][2]),
        ),
      ];
    } catch (_) {
      return null;
    }
  }

  double _colorDistance(List<double> a, List<double> b) {
    final red = a[0] - b[0];
    final green = a[1] - b[1];
    final blue = a[2] - b[2];

    return red * red + green * green + blue * blue;
  }

  int _channel(double value) => value.round().clamp(0, 255).toInt();

  void _scheduleRetry() {
    if (_retryTimer != null || !mounted) return;

    final exponent = _attempt > 5 ? 5 : _attempt;
    final seconds = 1 << exponent;

    _retryTimer = Timer(Duration(seconds: seconds), () {
      if (!mounted) return;
      setState(() => _attempt++);
      _attachPaletteListener();
    });
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: _colors,
              ),
            ),
          ),
          Positioned(
            right: -8,
            bottom: -36,
            child: Text(
              widget.item.initial,
              style: displayStyle(170, color: Colors.white.withAlpha(46)),
            ),
          ),
          Image(
            key: ValueKey('$_url-$_attempt'),
            image: NetworkImage(_url, headers: Api.instance.headers),
            fit: BoxFit.cover,
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, synchronousCall) {
              return AnimatedOpacity(
                opacity: frame != null && _paletteReady ? 1 : 0,
                duration: const Duration(milliseconds: 250),
                child: child,
              );
            },
            errorBuilder: (_, __, ___) {
              _scheduleRetry();
              return const SizedBox.shrink();
            },
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.center,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withAlpha(150),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class SubtitleBadge extends StatelessWidget {
  const SubtitleBadge({super.key, required this.item, this.expanded = false});

  final MediaItem item;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: item,
      builder: (context, _) {
        if (!item.hasSubtitles) return const SizedBox.shrink();

        final langs = item.subtitleLangs.join(', ');

        return Tooltip(
          message: 'Subtitles: $langs',
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: expanded ? 10 : 7,
              vertical: expanded ? 5 : 3,
            ),
            decoration: BoxDecoration(
              color: AppColors.primary.withAlpha(expanded ? 70 : 230),
              borderRadius: BorderRadius.circular(8),
              border: expanded
                  ? Border.all(color: AppColors.primaryLight.withAlpha(140))
                  : null,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (expanded) ...[
                  const Icon(
                    Icons.subtitles_rounded,
                    size: 15,
                    color: AppColors.primaryLight,
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  expanded ? 'Subtitles: $langs' : 'CC',
                  style: bodyStyle(
                    expanded ? 13 : 11,
                    weight: FontWeight.w800,
                    color: Colors.white,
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

class MetaLine extends StatelessWidget {
  const MetaLine({super.key, required this.item, this.size = 14});

  final MediaItem item;
  final double size;

  @override
  Widget build(BuildContext context) {
    final style = bodyStyle(size, color: AppColors.textDim);

    return ListenableBuilder(
      listenable: item,
      builder: (context, _) => Wrap(
        spacing: 16,
        runSpacing: 4,
        children: [
          if (item.yearDisplay != null) Text(item.yearDisplay!, style: style),
          if (item.hasVideo && item.runtimeLabel != null)
            Text(item.runtimeLabel!, style: style),
          if (item.isTv && item.seasonCount != null)
            Text(
              '${item.seasonCount} ${item.seasonCount == 1 ? 'season' : 'seasons'}',
              style: style,
            ),
          if (item.detailsLoaded && item.hasVideo)
            Text(item.quality, style: style),
        ],
      ),
    );
  }
}

class Tag extends StatelessWidget {
  const Tag(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(24),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(label, style: bodyStyle(12.5, weight: FontWeight.w700)),
    );
  }
}

/// Pill tab bar with a "fluid" selection: when the selection changes, the
/// purple pill stretches toward the new tab (leading edge moves fast, trailing
/// edge lags), gets a bit shorter while stretched, then bounces back to its
/// normal size on the new tab.
class PillTabs<T> extends StatefulWidget {
  const PillTabs({
    super.key,
    required this.options,
    required this.value,
    required this.onChanged,
  });

  final Map<T, String> options;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  State<PillTabs<T>> createState() => _PillTabsState<T>();
}

class _PillTabsState<T> extends State<PillTabs<T>>
    with TickerProviderStateMixin {
  // Fast edge: snappy with a small overshoot.
  static const _fast = SpringDescription(mass: 1, stiffness: 520, damping: 24);
  // Slow edge: lags behind, which creates the stretch, then bounces.
  static const _slow = SpringDescription(mass: 1, stiffness: 170, damping: 13);

  late final AnimationController _left = AnimationController.unbounded(
    vsync: this,
  );
  late final AnimationController _right = AnimationController.unbounded(
    vsync: this,
  );

  final GlobalKey _stackKey = GlobalKey();
  List<GlobalKey> _itemKeys = [];

  List<double> _x = [];
  List<double> _w = [];
  double _h = 0;
  bool _ready = false;

  int get _index => widget.options.keys.toList().indexOf(widget.value);

  @override
  void initState() {
    super.initState();
    _itemKeys = [for (final _ in widget.options.keys) GlobalKey()];
  }

  @override
  void didUpdateWidget(covariant PillTabs<T> oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.options.length != widget.options.length) {
      _itemKeys = [for (final _ in widget.options.keys) GlobalKey()];
      _ready = false;
      return;
    }

    if (oldWidget.value != widget.value && _ready) {
      final keys = widget.options.keys.toList();
      final from = keys.indexOf(oldWidget.value);
      final to = keys.indexOf(widget.value);
      if (from >= 0 && to >= 0) _animate(from, to);
    }
  }

  @override
  void dispose() {
    _left.dispose();
    _right.dispose();
    super.dispose();
  }

  void _animate(int from, int to) {
    if (to < 0 || to >= _x.length) return;

    final goingRight = to > from;
    final targetL = _x[to];
    final targetR = _x[to] + _w[to];

    _left.animateWith(
      SpringSimulation(
        goingRight ? _slow : _fast,
        _left.value,
        targetL,
        _left.velocity,
      ),
    );
    _right.animateWith(
      SpringSimulation(
        goingRight ? _fast : _slow,
        _right.value,
        targetR,
        _right.velocity,
      ),
    );
  }

  // Reads the real laid-out position of every tab, so the pill always matches
  // the actual text widths (even after the fonts finish loading).
  bool _measure() {
    final stackBox = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (stackBox == null || !stackBox.hasSize) return false;

    final xs = <double>[];
    final ws = <double>[];
    var h = 0.0;

    for (final key in _itemKeys) {
      final box = key.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return false;

      final offset = box.localToGlobal(Offset.zero, ancestor: stackBox);
      xs.add(offset.dx);
      ws.add(box.size.width);
      h = box.size.height;
    }

    var changed = xs.length != _x.length || (h - _h).abs() > 0.5;

    if (!changed) {
      for (var i = 0; i < xs.length; i++) {
        if ((xs[i] - _x[i]).abs() > 0.5 || (ws[i] - _w[i]).abs() > 0.5) {
          changed = true;
          break;
        }
      }
    }

    if (changed) {
      _x = xs;
      _w = ws;
      _h = h;
    }

    return changed;
  }

  void _sync() {
    if (!mounted) return;

    final changed = _measure();
    final idx = _index;

    if (_x.isEmpty || idx < 0 || idx >= _x.length) return;

    if (!_ready) {
      _left.value = _x[idx];
      _right.value = _x[idx] + _w[idx];
      setState(() => _ready = true);
      return;
    }

    if (changed && !_left.isAnimating && !_right.isAnimating) {
      _left.value = _x[idx];
      _right.value = _x[idx] + _w[idx];
      setState(() {});
    }
  }

  Widget _pill() {
    return AnimatedBuilder(
      animation: Listenable.merge([_left, _right]),
      builder: (context, _) {
        final idx = _index;
        final l = _left.value;
        final r = math.max(_right.value, l + 24);
        final width = r - l;
        final targetW = (idx >= 0 && idx < _w.length) ? _w[idx] : width;

        // Wider than normal -> a bit shorter. Narrower -> a bit taller.
        final stretch = width - targetW;
        final pillH = (_h - stretch * 0.12).clamp(_h - 12, _h + 4).toDouble();

        return Positioned(
          left: l,
          top: (_h - pillH) / 2,
          width: width,
          height: pillH,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: AppColors.primary,
              borderRadius: BorderRadius.circular(pillH / 2),
              boxShadow: [
                BoxShadow(
                  color: AppColors.primary.withAlpha(90),
                  blurRadius: 16,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());

    final entries = widget.options.entries.toList();

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.line),
      ),
      child: Stack(
        key: _stackKey,
        clipBehavior: Clip.none,
        children: [
          if (_ready) _pill(),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < entries.length; i++)
                Material(
                  key: _itemKeys[i],
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => widget.onChanged(entries[i].key),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 9,
                      ),
                      child: AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 220),
                        style: GoogleFonts.sarpanch(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.6,
                          color: entries[i].key == widget.value
                              ? Colors.white
                              : AppColors.textDim,
                        ),
                        child: Text(entries[i].value),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class WatchlistButton extends StatelessWidget {
  const WatchlistButton({super.key, required this.item});

  final MediaItem item;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Watchlist.instance,
      builder: (context, _) {
        final saved = Watchlist.instance.contains(item);

        return Tooltip(
          message: saved ? 'Remove from watchlist' : 'Add to watchlist',
          child: Material(
            color: Colors.black.withAlpha(150),
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: () => toggleWatchlist(context, item),
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  saved
                      ? Icons.bookmark_added_rounded
                      : Icons.bookmark_add_outlined,
                  size: 18,
                  color: saved ? AppColors.primaryLight : Colors.white,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class ReleaseBadge extends StatefulWidget {
  const ReleaseBadge({
    super.key,
    required this.item,
    this.fillWidth = false,
  });

  final MediaItem item;
  final bool fillWidth;

  @override
  State<ReleaseBadge> createState() => _ReleaseBadgeState();
}

class _ReleaseBadgeState extends State<ReleaseBadge> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final date = widget.item.releaseDate;
    final left = date?.difference(DateTime.now());
    final released = left != null && left.inSeconds <= 0;
    final label = date == null
        ? 'Coming soon'
        : released
            ? 'Released'
            : releaseCountdown(left!);

    final labelText = Text(
      label,
      softWrap: false,
      style: bodyStyle(
        11.5,
        weight: FontWeight.w800,
        color: Colors.white,
      ),
    );

    return AnimatedContainer(
      width: widget.fillWidth ? double.infinity : null,
      duration: const Duration(milliseconds: 300),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: released ? AppColors.green : AppColors.primary,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: widget.fillWidth ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Icon(
            released ? Icons.check_circle_rounded : Icons.schedule_rounded,
            size: 14,
            color: Colors.white,
          ),
          const SizedBox(width: 5),
          if (widget.fillWidth)
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: labelText,
              ),
            )
          else
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: labelText,
            ),
        ],
      ),
    );
  }
}

class MediaCard extends StatefulWidget {
  const MediaCard({
    super.key,
    required this.item,
    this.progress,
    this.caption,
    this.onTap,
    this.showRelease = false,
  });

  final MediaItem item;
  final double? progress;
  final String? caption;
  final VoidCallback? onTap;
  final bool showRelease;

  @override
  State<MediaCard> createState() => _MediaCardState();
}

class _MediaCardState extends State<MediaCard> {
  final GlobalKey _posterKey = GlobalKey();
  bool _hover = false;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    widget.item.loadDetails();
  }

  Future<void> _openWithFlip() async {
    if (widget.onTap != null) {
      widget.onTap!();
      return;
    }
    if (_hidden) return;
    final box = _posterKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      showDetailDialog(context, widget.item);
      return;
    }
    final rect = box.localToGlobal(Offset.zero) & box.size;
    setState(() {
      _hidden = true;
      _hover = false;
    });
    await showDetailDialog(
      context,
      widget.item,
      flip: true,
      fromRect: rect,
      startAngle: 0.0,
      onDismissed: () {
        if (mounted) setState(() => _hidden = false);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;

    return GestureDetector(
      behavior: HitTestBehavior.deferToChild,
      onTap: _openWithFlip,
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: AnimatedScale(
          scale: _hover ? 1.03 : 1,
          duration: const Duration(milliseconds: 140),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 2 / 3,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onEnter: (_) => setState(() => _hover = true),
                  onExit: (_) => setState(() => _hover = false),
                  child: Opacity(
                    key: _posterKey,
                    opacity: _hidden ? 0.0 : 1.0,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        PosterArt(item: item),
                        Positioned(
                          left: 8,
                          top: 8,
                          child: SubtitleBadge(item: item),
                        ),
                        Positioned(
                          right: 6,
                          top: 6,
                          child: WatchlistButton(item: item),
                        ),
                        if (widget.progress != null)
                          Center(
                            child: Icon(
                              Icons.play_circle_fill_rounded,
                              size: 44,
                              color: Colors.white.withAlpha(225),
                            ),
                          ),
                        if (widget.progress != null)
                          Positioned(
                            left: 10,
                            right: 10,
                            bottom: 10,
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: widget.progress,
                                minHeight: 5,
                                backgroundColor: Colors.white.withAlpha(60),
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                        if (widget.showRelease)
                          Positioned(
                            left: 8,
                            right: 8,
                            bottom: 8,
                            child: ReleaseBadge(
                              item: item,
                              fillWidth: true,
                            ),
                          ),
                        if (widget.progress == null && !widget.showRelease)
                          Positioned(
                            left: 8,
                            right: 8,
                            bottom: 8,
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: _DateBadge(item: item),
                            ),
                          ),
                        Positioned.fill(
                          child: IgnorePointer(
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: _hover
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
              if (widget.caption != null) ...[
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  onEnter: (_) => setState(() => _hover = true),
                  onExit: (_) => setState(() => _hover = false),
                  child: Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(14.5, weight: FontWeight.w800, height: 1.2),
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  widget.caption!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(12.5, color: AppColors.textDim),
                ),
              ] else
                SizedBox(
                  height: 35,
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      onEnter: (_) => setState(() => _hover = true),
                      onExit: (_) => setState(() => _hover = false),
                      child: Text(
                        item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(14.5, weight: FontWeight.w800, height: 1.2),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DateBadge extends StatelessWidget {
  const _DateBadge({required this.item});

  final MediaItem item;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: item,
      builder: (context, _) {
        final label = item.badgeLabel;
        if (label == null) return const SizedBox.shrink();

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(170),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: bodyStyle(
              11.5,
              weight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
        );
      },
    );
  }
}

class PosterGrid extends StatelessWidget {
  const PosterGrid({
    super.key,
    required this.items,
    this.shrinkWrap = false,
    this.progressById = const {},
  });

  final List<MediaItem> items;
  final bool shrinkWrap;
  final Map<String, double> progressById;

  @override
  Widget build(BuildContext context) {
    final isPhone = MediaQuery.of(context).size.width < 780;
    final hPad = isPhone ? 16.0 : 32.0;

    return GridView.builder(
      shrinkWrap: shrinkWrap,
      physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
      padding: shrinkWrap
          ? EdgeInsets.symmetric(horizontal: hPad)
          : EdgeInsets.fromLTRB(hPad, 12, hPad, 40),
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: isPhone ? 132 : 190,
        childAspectRatio: isPhone ? 0.52 : 0.53,
        crossAxisSpacing: isPhone ? 10 : 20,
        mainAxisSpacing: isPhone ? 14 : 24,
      ),
      itemCount: items.length,
      itemBuilder: (_, i) => MediaCard(item: items[i], progress: progressById[items[i].id]),
    );
  }
}

class Shelf extends StatefulWidget {
  const Shelf({
    super.key,
    required this.title,
    required this.items,
    this.trailing,
    this.loading = false,
    this.emptyMessage = 'Nothing here yet.',
    this.cardBuilder,
  });

  final String title;
  final List<MediaItem> items;
  final Widget? trailing;
  final bool loading;
  final String emptyMessage;
  final Widget Function(BuildContext context, MediaItem item)? cardBuilder;

  @override
  State<Shelf> createState() => _ShelfState();
}

class _ShelfState extends State<Shelf> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _scroll(double delta) {
    if (!_controller.hasClients) return;

    final target = (_controller.offset + delta)
        .clamp(0.0, _controller.position.maxScrollExtent);

    _controller.animateTo(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isPhone = MediaQuery.of(context).size.width < 780;
    final hPad = isPhone ? 18.0 : 32.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: hPad),
          child: Row(
            children: [
              Text(widget.title, style: displayStyle(isPhone ? 20 : 24)),
              if (widget.trailing != null) ...[
                const Spacer(),
                widget.trailing!,
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        if (widget.loading)
          const SizedBox(
            height: 120,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (widget.items.isEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 8, hPad, 24),
            child: Text(
              widget.emptyMessage,
              style: bodyStyle(14, color: AppColors.textDim),
            ),
          )
        else
          SizedBox(
            height: isPhone ? 256 : 328,
            child: Stack(
              children: [
                ListView.separated(
                  controller: _controller,
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(horizontal: hPad),
                  itemCount: widget.items.length,
                  separatorBuilder: (_, __) => SizedBox(width: isPhone ? 10 : 16),
                  itemBuilder: (context, i) => SizedBox(
                    width: isPhone ? 124 : 170,
                    child: widget.cardBuilder?.call(context, widget.items[i]) ??
                        MediaCard(item: widget.items[i]),
                  ),
                ),
                Positioned(
                  left: 14,
                  top: 0,
                  bottom: 58,
                  child: Center(
                    child: Tooltip(
                      message: 'Scroll left',
                      child: Material(
                        color: AppColors.surfaceHigh.withAlpha(225),
                        shape: CircleBorder(
                          side: BorderSide(
                            color: Colors.white.withAlpha(55),
                            width: 1.2,
                          ),
                        ),
                        elevation: 6,
                        shadowColor: Colors.black87,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => _scroll(-640),
                          child: const SizedBox(
                            width: 44,
                            height: 44,
                            child: Icon(
                              Icons.chevron_left_rounded,
                              size: 28,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: 14,
                  top: 0,
                  bottom: 58,
                  child: Center(
                    child: Tooltip(
                      message: 'Scroll right',
                      child: Material(
                        color: AppColors.surfaceHigh.withAlpha(225),
                        shape: CircleBorder(
                          side: BorderSide(
                            color: Colors.white.withAlpha(55),
                            width: 1.2,
                          ),
                        ),
                        elevation: 6,
                        shadowColor: Colors.black87,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => _scroll(640),
                          child: const SizedBox(
                            width: 44,
                            height: 44,
                            child: Icon(
                              Icons.chevron_right_rounded,
                              size: 28,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

({String label, String title}) splitEpisode(String name) {
  final match = RegExp(
    r'^\s*(Episode\s*\d+)\s*[-\u2013\u2014:.]*\s*(.*)$',
    caseSensitive: false,
  ).firstMatch(name);

  if (match == null) return (label: '', title: name);

  final rest = (match.group(2) ?? '').trim();

  return (
    label: match.group(1)!.trim(),
    title: rest.isEmpty ? match.group(1)!.trim() : rest,
  );
}

class EpisodeTitle extends StatelessWidget {
  const EpisodeTitle(
    this.name, {
    super.key,
    required this.style,
    this.accent,
    this.maxLines = 1,
    this.center = false,
  });

  final String name;
  final TextStyle style;
  final Color? accent;
  final int maxLines;
  final bool center;

  @override
  Widget build(BuildContext context) {
    final align = center ? TextAlign.center : TextAlign.start;
    final match = RegExp(
      r'^\s*(Episode\s*\d+)\s*[-\u2013\u2014:.]*\s*(.*)$',
      caseSensitive: false,
    ).firstMatch(name);

    if (match == null) {
      return Text(
        name,
        style: style,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        textAlign: align,
      );
    }

    final label = match.group(1)!.trim();
    final rest = (match.group(2) ?? '').trim();

    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: rest.isEmpty ? label : '$label:',
            style: style.copyWith(color: accent ?? AppColors.primary),
          ),
          if (rest.isNotEmpty) TextSpan(text: ' $rest'),
        ],
      ),
      style: style,
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
      textAlign: align,
    );
  }
}
