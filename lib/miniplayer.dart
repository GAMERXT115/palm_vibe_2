import 'platform_env.dart';
import 'io_compat.dart';
// Mini player (draggable card that docks to the window edges) and the desktop
// notch (the whole window turns into a small always-on-top player at the top
// of the screen). Modelled on the Palm Tunes overlay / miniplayer.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show Image, ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'smtc_stub.dart'
    if (dart.library.ffi) 'package:smtc_windows/smtc_windows.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'player.dart';
import 'widgets.dart';

const Color _accent = Color(0xFFE040FB);
ValueNotifier<bool> get miniPlayerHovering => _MiniLayerState.hoveringMini;
bool get miniPlayerActive =>
    PlayerHub.instance.hasMedia &&
    !PlayerHub.instance.isPlayerOpen &&
    !DesktopNotch.instance.active;

String _fmt(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  return h > 0
      ? '$h:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}'
      : '${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
}

/// A real phone or tablet-sized touch screen, in either orientation.
bool get _phoneMini {
  if (PlatformEnv.isDesktop) return false;
  final v = WidgetsBinding.instance.platformDispatcher.views.first;
  return (v.physicalSize / v.devicePixelRatio).shortestSide < 600;
}

/// The room the card may move in. The app passes desktop-sized margins, which
/// leave too little height on a phone held sideways.
EdgeInsets _miniSafe(BuildContext context, EdgeInsets given) {
  if (!_phoneMini) return given;
  final pad = MediaQuery.of(context).padding;
  return EdgeInsets.fromLTRB(pad.left + 10, pad.top + 56,
      pad.right + 10 + math.max(0, given.right - 20), pad.bottom + 12);
}

Rect miniPlayerCardRect(BuildContext context) {
  if (_MiniLayerState.lastCardRect != null) {
    return _MiniLayerState.lastCardRect!;
  }
  final area = MediaQuery.of(context).size;
  final isPhone = area.width < 780;
  final safe = _miniSafe(
      context,
      isPhone
          ? const EdgeInsets.fromLTRB(12, 88, 12, 16)
          : const EdgeInsets.fromLTRB(20, 112, 20, 24));
  final subs = PlayerHub.instance.subIndex >= 0;
  final w = _MiniCard.widthFor(area.width);
  final h = _MiniCard.heightFor(subs, screenW: area.width);
  final minX = safe.left;
  final maxX = math.max(minX, area.width - safe.right - w);
  final minY = safe.top;
  final maxY = math.max(minY, area.height - safe.bottom - h);
  final d = _MiniLayerState._dock.value;
  final t = d.t.clamp(0.0, 1.0);
  final x = minX + (maxX - minX) * t;
  final y = minY + (maxY - minY) * t;
  final Offset cardPos;
  switch (d.edge) {
    case MiniEdge.left:
      cardPos = Offset(minX, y);
      break;
    case MiniEdge.right:
      cardPos = Offset(maxX, y);
      break;
    case MiniEdge.top:
      cardPos = Offset(x, minY);
      break;
    case MiniEdge.bottom:
      cardPos = Offset(x, maxY);
      break;
  }
  return Rect.fromLTWH(cardPos.dx, cardPos.dy, w, h);
}

Rect miniPlayerVideoRect(BuildContext context) {
  if (_MiniLayerState.lastVideoRect != null) {
    return _MiniLayerState.lastVideoRect!;
  }
  final card = miniPlayerCardRect(context);
  final w = card.width;
  const pad = _MiniCard._pad;
  const headerH = _MiniCard._headerH;
  const gap = _MiniCard._gap;
  return Rect.fromLTWH(
    card.left + pad + 1,
    card.top + pad + headerH + gap,
    w - 2 - pad * 2,
    _MiniCard.videoHeightFor(w),
  );
}

Route<void> playerRoute({
  required MediaItem item,
  String? episodePath,
  double startSeconds = 0,
  String? localFile,
  String? localTitle,
  String? progressPath,
  Rect? fromRect,
}) {
  return _PlayerRoute(
    pageBuilder: (_, __, ___) => PlayerScreen(
      item: item,
      episodePath: episodePath,
      startSeconds: startSeconds,
      localFile: localFile,
      localTitle: localTitle,
      progressPath: progressPath,
    ),
    transitionsBuilder: (context, animation, _, child) =>
        _buildMorphTransition(context, animation, child, fromRect),
  );
}

/// The player route.
///
/// The animation only exists once the route is installed, so the listeners have
/// to be attached here. They are added before the route's own status listener
/// (which takes the route out of the tree the moment a pop finishes), so the
/// mini card is built in the very same frame in which the morph disappears and
/// the video is never missing for a frame.
class _PlayerRoute extends PageRouteBuilder<void> {
  _PlayerRoute({
    required super.pageBuilder,
    required super.transitionsBuilder,
  }) : super(
          opaque: false,
          transitionDuration: const Duration(milliseconds: 420),
          reverseTransitionDuration: const Duration(milliseconds: 420),
        );

  @override
  Animation<double> createAnimation() {
    final anim = super.createAnimation();
    final h = PlayerHub.instance;
    anim.addListener(() {
      _MiniLayerState.transitionT.value =
          Curves.easeInOutCubic.transform(anim.value);
    });
    anim.addStatusListener((status) {
      if (status == AnimationStatus.dismissed) {
        h.isPlayerOpen = false;
        h.routeTransitioning = false;
        h.routePopping = false;
        _MiniLayerState.transitionT.value = 0;
        h.refresh();
      } else if (status == AnimationStatus.completed) {
        h.routeTransitioning = false;
        h.routePopping = false;
        _MiniLayerState.transitionT.value = 1;
        h.refresh();
      }
    });
    return anim;
  }
}

/// The glass card that the player grows out of / shrinks back into.
Widget _morphChrome(Rect cardRect, Rect miniCard, double m) {
  final cardRadius = (20.0 * m).clamp(0.0, 20.0).toDouble();
  final uiReveal = ((m - 0.35) / 0.65).clamp(0.0, 1.0).toDouble();
  final shadowVeil = (1.0 - uiReveal) * 0.72 * m;

  final Widget panel = DecoratedBox(
    decoration: BoxDecoration(
      color: Color.lerp(
        Colors.black,
        const Color(0xFF14101F).withAlpha(140),
        uiReveal,
      ),
      borderRadius: BorderRadius.circular(cardRadius),
      border: m > 0.02
          ? Border.all(color: _accent.withAlpha((64 * uiReveal).round()))
          : null,
    ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        if (m > 0.05)
          OverflowBox(
            alignment: Alignment.topCenter,
            minWidth: miniCard.width,
            maxWidth: miniCard.width,
            minHeight: miniCard.height,
            maxHeight: miniCard.height,
            child: Opacity(
              opacity: uiReveal,
              child: IgnorePointer(
                child: _MiniCard(
                  dragging: false,
                  onPanStart: (_) {},
                  onPanUpdate: (_) {},
                  onPanEnd: (_) {},
                  hideVideo: true,
                ),
              ),
            ),
          ),
        if (shadowVeil > 0.01)
          IgnorePointer(
            child: ColoredBox(
              color: Colors.black.withAlpha((255 * shadowVeil).round()),
            ),
          ),
      ],
    ),
  );

  return Positioned.fromRect(
    rect: cardRect,
    child: Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(cardRadius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withAlpha((120 * m).round()),
            blurRadius: 28 * m,
            offset: Offset(0, 10 * m),
          ),
          BoxShadow(
            color: _accent.withAlpha((32 * m).round()),
            blurRadius: 24 * m,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(cardRadius),
        // a blur this faint is invisible, but a full-window BackdropFilter is
        // expensive, so it only exists while the card is clearly a card
        child: m > 0.03
            ? BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 20 * m, sigmaY: 20 * m),
                child: panel,
              )
            : panel,
      ),
    ),
  );
}

Widget _buildMorphTransition(
  BuildContext context,
  Animation<double> animation,
  Widget child,
  Rect? fromRect,
) {
  final h = PlayerHub.instance;
  final isPopping = animation.status == AnimationStatus.reverse;
  if (isPopping) {
    _MiniLayerState.skipEntryAnim = true;
  }
  final isRunning = animation.status == AnimationStatus.forward || isPopping;
  if (h.routeTransitioning != isRunning || h.routePopping != isPopping) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (h.routeTransitioning != isRunning || h.routePopping != isPopping) {
        h.routeTransitioning = isRunning;
        h.routePopping = isPopping;
        h.refresh();
      }
    });
  }

  final t = Curves.easeInOutCubic.transform(animation.value);
  final size = MediaQuery.of(context).size;
  final full = Offset.zero & size;
  final morph =
      !((!isPopping && fromRect == null) || (isPopping && !h.miniOnBack));

  // IMPORTANT: this tree has the same shape in every state (resting, morphing
  // and fading). If the player were returned bare when the animation is done
  // and wrapped while it runs, Flutter would re-parent the whole player (video
  // included) on the first and the last frame, which shows up as a hitch.
  Widget chrome = const SizedBox.shrink();
  var vidRect = full;
  var vidRadius = 0.0;
  var fade = 1.0;
  var scale = 1.0;
  if (t < 0.999) {
    if (morph) {
      final m = 1.0 - t;
      final miniCard = miniPlayerCardRect(context);
      final miniVid = fromRect ?? miniPlayerVideoRect(context);
      vidRect = Rect.lerp(full, miniVid, m)!;
      vidRadius = (13.0 * m).clamp(0.0, 13.0).toDouble();
      // when m is tiny the card is the video rect, so skip it
      final fromFull = fromRect != null && fromRect.width >= size.width * 0.95;
      if (m > 0.03 && !fromFull) {
        chrome = _morphChrome(Rect.lerp(full, miniCard, m)!, miniCard, m);
      }
    } else {
      fade = t.clamp(0.0, 1.0).toDouble();
      scale = 0.96 + 0.04 * t;
    }
  }

  return Stack(
    fit: StackFit.expand,
    clipBehavior: Clip.none,
    children: [
      chrome,
      Positioned.fromRect(
        rect: vidRect,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(vidRadius),
          clipBehavior: vidRadius > 0 ? Clip.antiAlias : Clip.none,
          child: FittedBox(
            fit: BoxFit.fill,
            child: SizedBox(
              width: size.width,
              height: size.height,
              child: Opacity(
                opacity: fade,
                child: Transform.scale(scale: scale, child: child),
              ),
            ),
          ),
        ),
      ),
    ],
  );
}

void _expandToPlayer({Rect? fromRect}) {
  final h = PlayerHub.instance;
  final it = h.item;
  final nav = appNavigatorKey.currentState;
  if (it == null || nav == null) return;
  final capturedFrom = fromRect ??
      _MiniLayerState.lastVideoRect ??
      DesktopNotch.instance.sourceRect ??
      miniPlayerVideoRect(nav.context);

  _MiniLayerState.transitionT.value = 0;
  h.routeTransitioning = true;
  h.routePopping = false;
  nav.push(playerRoute(
    item: it,
    episodePath: h.episode?.path,
    localFile: h.localFile,
    localTitle: h.localTitle,
    progressPath: h.isLocal ? h.currentPath : null,
    fromRect: capturedFrom,
  ));
}

/// Previous / current / next subtitle in three lines: the one that is done and the
/// one coming up are faded, the one playing right now is bright white.
class SubtitleTriple extends StatefulWidget {
  const SubtitleTriple({super.key, this.glassBox = true});
  final bool glassBox;
  static const double height = 84;

  @override
  State<SubtitleTriple> createState() => _SubtitleTripleState();
}

class _SubtitleTripleState extends State<SubtitleTriple> {
  late SubTriple _shown;
  String? _lastMediaPath;

  @override
  void initState() {
    super.initState();
    final hub = PlayerHub.instance;
    _lastMediaPath = hub.currentPath;
    _shown = hub.subTriple.value;
  }

  Widget _line(String text, double size, double alpha, FontWeight w,
          {double boxHeight = 32, int maxLines = 2}) =>
      SizedBox(
        height: boxHeight,
        child: ClipRect(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) {
              final isIncoming = child.key == ValueKey(text);
              final offsetTween = isIncoming
                  ? Tween<Offset>(begin: const Offset(0, 0.6), end: Offset.zero)
                  : Tween<Offset>(
                      begin: const Offset(0, -0.6), end: Offset.zero);

              return FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: offsetTween.animate(animation),
                  child: child,
                ),
              );
            },
            child: Align(
              key: ValueKey(text),
              alignment: Alignment.center,
              child: Text(
                text,
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: bodyStyle(
                  size,
                  weight: w,
                  height: 1.2,
                  color: Colors.white.withAlpha((255 * alpha).round()),
                ),
              ),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final hub = PlayerHub.instance;
    return ValueListenableBuilder<SubTriple>(
      valueListenable: hub.subTriple,
      builder: (context, t, _) {
        // Reset cached lines when switching to a different video/episode
        if (hub.currentPath != _lastMediaPath) {
          _lastMediaPath = hub.currentPath;
          _shown = const SubTriple('', '', '');
        }

        // Only update when at least one line has text (ignore empty gaps between cues)
        if (t.current.trim().isNotEmpty) {
          _shown = t;
        } else if (_shown.current.isEmpty &&
            (t.prev.trim().isNotEmpty || t.next.trim().isNotEmpty)) {
          // Before the very first subtitle plays, still show the upcoming preview in `next`
          _shown = t;
        }

        return Container(
          height: SubtitleTriple.height,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: widget.glassBox
              ? BoxDecoration(
                  color: Colors.white.withAlpha(13),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white.withAlpha(28)),
                )
              : null,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _line(_shown.prev, 11.5, 0.38, FontWeight.w500,
                  boxHeight: 22, maxLines: 1),
              // two lines of 14px at 1.2 line height need ~34px
              _line(_shown.current, 14, 1.0, FontWeight.w800, boxHeight: 38),
              _line(_shown.next, 11.5, 0.38, FontWeight.w500,
                  boxHeight: 22, maxLines: 1),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================ in-app mini card

enum MiniEdge { left, right, top, bottom }

class MiniDock {
  const MiniDock(this.edge, this.t);
  final MiniEdge edge;
  final double t;
}

/// Shows the mini card while something is loaded and the full player is closed.
class MiniPlayerHost extends StatelessWidget {
  const MiniPlayerHost({super.key, required this.safeArea});
  final EdgeInsets safeArea;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([PlayerHub.instance, DesktopNotch.instance]),
      builder: (context, _) {
        final hub = PlayerHub.instance;
        final show = hub.hasMedia &&
            !hub.isPlayerOpen &&
            !hub.routeTransitioning &&
            !DesktopNotch.instance.active;
        return show
            ? _MiniLayer(key: const ValueKey('mini'), safeArea: safeArea)
            : const SizedBox.shrink();
      },
    );
  }
}

class _MiniLayer extends StatefulWidget {
  const _MiniLayer({super.key, required this.safeArea});
  final EdgeInsets safeArea;

  @override
  State<_MiniLayer> createState() => _MiniLayerState();
}

class _MiniLayerState extends State<_MiniLayer>
    with SingleTickerProviderStateMixin {
  static const double _dismissFactor = 0.6;
  static const double _flickVelocity = 1600;
  static final ValueNotifier<MiniDock> _dock =
      ValueNotifier(const MiniDock(MiniEdge.bottom, 1));

  late final AnimationController _ctrl = AnimationController(vsync: this);
  Animation<Offset>? _anim;
  Offset? _dragPos;
  Size _area = Size.zero;
  bool _dismissing = false;
  double _dismissStartOpacity = 1;
  static bool skipEntryAnim = false;
  static Rect? lastCardRect;
  static Rect? lastVideoRect;
  static final ValueNotifier<double> transitionT = ValueNotifier(0);
  static final ValueNotifier<bool> hoveringMini = ValueNotifier(false);

  @override
  void dispose() {
    hoveringMini.value = false;
    _ctrl.dispose();
    super.dispose();
  }

  double get _w => _MiniCard.widthFor(_area.width > 0 ? _area.width : 1280);
  double get _h => _MiniCard.heightFor(PlayerHub.instance.subIndex >= 0,
      screenW: _area.width > 0 ? _area.width : 1280);
  double get _dismissDistance => _h * _dismissFactor;
  EdgeInsets get _safe => _miniSafe(context, widget.safeArea);
  double get _minX => _safe.left;
  double get _maxX => math.max(_minX, _area.width - _safe.right - _w);
  double get _minY => _safe.top;
  double get _maxY => math.max(_minY, _area.height - _safe.bottom - _h);

  Offset _dockOffset(MiniDock d) {
    final t = d.t.clamp(0.0, 1.0);
    final x = _minX + (_maxX - _minX) * t;
    final y = _minY + (_maxY - _minY) * t;
    switch (d.edge) {
      case MiniEdge.left:
        return Offset(_minX, y);
      case MiniEdge.right:
        return Offset(_maxX, y);
      case MiniEdge.top:
        return Offset(x, _minY);
      case MiniEdge.bottom:
        return Offset(x, _maxY);
    }
  }

  MiniDock _nearestDock(Offset o) {
    final x = o.dx.clamp(_minX, _maxX);
    final y = o.dy.clamp(_minY, _maxY);
    final spanX = _maxX - _minX, spanY = _maxY - _minY;
    final tx = spanX <= 0 ? 0.0 : (x - _minX) / spanX;
    final ty = spanY <= 0 ? 0.0 : (y - _minY) / spanY;
    final distances = {
      MiniEdge.left: x - _minX,
      MiniEdge.right: _maxX - x,
      MiniEdge.top: y - _minY,
      MiniEdge.bottom: _maxY - y,
    };
    final edge =
        distances.entries.reduce((a, b) => a.value <= b.value ? a : b).key;
    final vertical = edge == MiniEdge.left || edge == MiniEdge.right;
    return MiniDock(edge, vertical ? ty : tx);
  }

  Offset _clamp(Offset o) => Offset(
        o.dx.clamp(0.0, math.max(0.0, _area.width - _w)),
        o.dy.clamp(0.0, math.max(0.0, _maxY + _dismissDistance + 24)),
      );

  Offset _currentPos() {
    if (_dragPos != null) return _dragPos!;
    if ((_ctrl.isAnimating || _dismissing) && _anim != null) {
      return _anim!.value;
    }
    return _dockOffset(_dock.value);
  }

  double _pull(Offset pos) =>
      ((pos.dy - _maxY) / _dismissDistance).clamp(0.0, 1.0).toDouble();

  double _opacityFor(Offset pos) {
    if (_dismissing) return _dismissStartOpacity * (1 - _ctrl.value);
    return 1 - _pull(pos) * 0.55;
  }

  void _onPanStart(DragStartDetails d) {
    if (_dismissing) return;
    final pos = _currentPos();
    _ctrl.stop();
    setState(() => _dragPos = pos);
  }

  void _onPanUpdate(DragUpdateDetails d) {
    if (_dragPos == null || _dismissing) return;
    setState(() => _dragPos = _clamp(_dragPos! + d.delta));
  }

  void _onPanEnd(DragEndDetails d) {
    final from = _dragPos;
    if (from == null || _dismissing) return;
    final v = d.velocity.pixelsPerSecond;
    final flickDown = v.dy > _flickVelocity &&
        v.dy.abs() > v.dx.abs() * 1.2 &&
        from.dy > _maxY;
    if (flickDown || from.dy >= _maxY + _dismissDistance) {
      _dismiss(from);
      return;
    }
    final dock = _nearestDock(from + v * 0.08);
    _dock.value = dock;
    _ctrl.duration = const Duration(milliseconds: 380);
    _anim = Tween<Offset>(begin: from, end: _dockOffset(dock))
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic));
    setState(() => _dragPos = null);
    _ctrl.forward(from: 0);
  }

  void _dismiss(Offset from) {
    _dismissStartOpacity = _opacityFor(from);
    _ctrl.duration = const Duration(milliseconds: 260);
    _anim = Tween<Offset>(begin: from, end: Offset(from.dx, _area.height + 40))
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInCubic));
    setState(() {
      _dragPos = null;
      _dismissing = true;
    });
    _ctrl.forward(from: 0).whenComplete(() => PlayerHub.instance.stop());
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      _area = c.biggest;
      return AnimatedBuilder(
        animation: Listenable.merge([_ctrl, _dock]),
        builder: (context, _) {
          final pos = _currentPos();
          lastCardRect = Rect.fromLTWH(pos.dx, pos.dy, _w, _h);
          lastVideoRect = Rect.fromLTWH(
            pos.dx + _MiniCard._pad + 1,
            pos.dy + _MiniCard._pad + _MiniCard._headerH + _MiniCard._gap,
            _w - 2 - _MiniCard._pad * 2,
            _MiniCard.videoHeightFor(_w),
          );
          final opacity = _opacityFor(pos);
          final release = !_dismissing && _dragPos != null && _pull(pos) >= 1;
          return Stack(children: [
            Positioned(
              left: pos.dx,
              top: pos.dy,
              child: Opacity(
                opacity: opacity,
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: skipEntryAnim ? 1.0 : 0.0, end: 1.0),
                  duration: skipEntryAnim
                      ? Duration.zero
                      : const Duration(milliseconds: 300),
                  curve: Curves.easeOutBack,
                  onEnd: () => skipEntryAnim = false,
                  builder: (context, t, child) => Opacity(
                    opacity: t.clamp(0.0, 1.0),
                    child: Transform.scale(scale: 0.9 + 0.1 * t, child: child),
                  ),
                  child: MouseRegion(
                    onEnter: (_) => hoveringMini.value = true,
                    onExit: (_) => hoveringMini.value = false,
                    child: Material(
                      type: MaterialType.transparency,
                      child: Stack(clipBehavior: Clip.none, children: [
                        _MiniCard(
                          dragging: _dragPos != null,
                          onPanStart: _onPanStart,
                          onPanUpdate: _onPanUpdate,
                          onPanEnd: _onPanEnd,
                        ),
                        Positioned(
                          top: -36,
                          left: 0,
                          right: 0,
                          child: IgnorePointer(
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 150),
                              opacity: release ? 1 : 0,
                              child: const Center(child: _ReleasePill()),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ]);
        },
      );
    });
  }
}

class _ReleasePill extends StatelessWidget {
  const _ReleasePill();

  @override
  Widget build(BuildContext context) {
    final danger = Colors.redAccent.shade200;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(180),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: danger.withAlpha(180)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.close_rounded, size: 14, color: danger),
        const SizedBox(width: 6),
        Text('Release to close', style: bodyStyle(12, weight: FontWeight.w600)),
      ]),
    );
  }
}

class _MiniCard extends StatelessWidget {
  const _MiniCard({
    required this.dragging,
    required this.onPanStart,
    required this.onPanUpdate,
    required this.onPanEnd,
    this.hideVideo = false,
  });

  static const double width = 340;
  static double widthFor(double screenW) =>
      _phoneMini ? 208.0 : (screenW < 780 ? 226.0 : width);
  static const double _radius = 20;
  static const double _pad = 8;
  static const double _headerH = 28;
  static const double _gap = 8;
  static const double _titleH = 40;
  static const double _seekH = 22;
  static const double _controlsH = 42;
  static double videoHeightFor(double w) => (w - 2 - _pad * 2) * 9 / 16;
  static double heightFor(bool subs, {double screenW = 1280}) {
    final w = widthFor(screenW);
    if (_phoneMini) {
      return 2 +
          _pad * 2 +
          _headerH +
          _gap +
          videoHeightFor(w) +
          _gap +
          34 + // title
          16 + // seek bar
          8 +
          40; // buttons
    }
    return 2 +
        _pad * 2 +
        _headerH +
        _gap +
        videoHeightFor(w) +
        _gap +
        (subs ? SubtitleTriple.height + 6 : 0) +
        _titleH +
        _seekH +
        12 +
        _controlsH;
  }

  final bool dragging;
  final GestureDragStartCallback onPanStart;
  final GestureDragUpdateCallback onPanUpdate;
  final GestureDragEndCallback onPanEnd;
  final bool hideVideo;

  @override
  Widget build(BuildContext context) {
    final hub = PlayerHub.instance;
    return ListenableBuilder(
      listenable:
          Listenable.merge([hub, DesktopNotch.instance, CastService.instance]),
      builder: (context, _) {
        if (!hub.hasMedia) return const SizedBox.shrink();
        final subsOn = hub.subIndex >= 0 && !_phoneMini;
        final cardW = widthFor(MediaQuery.of(context).size.width);
        return MouseRegion(
          cursor:
              dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.basic,
          child: GestureDetector(
            onPanStart: onPanStart,
            onPanUpdate: onPanUpdate,
            onPanEnd: onPanEnd,
            child: AnimatedScale(
              duration: const Duration(milliseconds: 160),
              scale: dragging ? 1.03 : 1,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(_radius),
                  boxShadow: [
                    BoxShadow(
                        color: Colors.black.withAlpha(dragging ? 130 : 95),
                        blurRadius: dragging ? 36 : 26,
                        offset: const Offset(0, 10)),
                    BoxShadow(
                        color: _accent.withAlpha(dragging ? 46 : 26),
                        blurRadius: 24),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(_radius),
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                    child: Container(
                      width: cardW,
                      padding: const EdgeInsets.all(_pad),
                      decoration: BoxDecoration(
                        // more see-through than before; the blur keeps the text readable
                        color: const Color(0xFF14101F).withAlpha(140),
                        borderRadius: BorderRadius.circular(_radius),
                        border: Border.all(
                            color: _accent.withAlpha(dragging ? 115 : 64)),
                      ),
                      child: AnimatedSize(
                        duration: const Duration(milliseconds: 260),
                        curve: Curves.easeOutCubic,
                        alignment: Alignment.topCenter,
                        child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SizedBox(height: _headerH, child: _header(hub)),
                              const SizedBox(height: _gap),
                              _video(hub),
                              const SizedBox(height: _gap),
                              if (subsOn) ...[
                                const SubtitleTriple(),
                                const SizedBox(height: 6),
                              ],
                              if (_phoneMini) ...[
                                SizedBox(height: 34, child: _titles(hub)),
                                SizedBox(height: 16, child: _seek(hub, 16)),
                                const SizedBox(height: 8),
                                SizedBox(height: 40, child: _controls(hub)),
                              ] else ...[
                                SizedBox(height: _titleH, child: _titles(hub)),
                                SizedBox(
                                  height: _seekH + 12 + _controlsH,
                                  child: Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      Positioned(
                                        left: 0,
                                        right: 0,
                                        top: _seekH + 12,
                                        height: _controlsH,
                                        child: _controls(hub),
                                      ),
                                      Positioned(
                                        left: 0,
                                        right: 0,
                                        top: -20,
                                        height: _seekH + 24,
                                        child: _seek(hub, _seekH),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ]),
                      ),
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

  Widget _seek(PlayerHub hub, double height) {
    return ValueListenableBuilder<Duration>(
      valueListenable: hub.position,
      builder: (_, pos, __) => SeekBar(
        position: pos,
        duration: hub.duration,
        onSeek: (d) {
          final cast = CastService.instance;
          if (cast.isCasting) {
            hub.position.value = d;
            cast.sendControl('SEEK', d.inMilliseconds / 1000.0);
          } else {
            hub.player.seek(d);
          }
        },
        onActive: (_) {},
        showTimes: false,
        height: height,
      ),
    );
  }

  Widget _header(PlayerHub hub) {
    final notch = DesktopNotch.instance;
    return Container(
      padding: const EdgeInsets.only(left: 6, right: 2),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(13),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.white.withAlpha(15)),
      ),
      child: Row(children: [
        const MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: Icon(Icons.drag_indicator_rounded,
              size: 16, color: Colors.white38),
        ),
        const SizedBox(width: 8),
        // status: a play / pause / seek icon with its text
        Expanded(
          child: ValueListenableBuilder<SeekNote?>(
            valueListenable: hub.seekNote,
            builder: (context, note, _) {
              final IconData icon;
              final String label;
              if (note != null) {
                icon = note.forward
                    ? Icons.fast_forward_rounded
                    : Icons.fast_rewind_rounded;
                label = note.text;
              } else if (hub.buffering) {
                icon = Icons.hourglass_top_rounded;
                label = 'LOADING';
              } else if (hub.playing) {
                icon = Icons.play_arrow_rounded;
                label = 'NOW PLAYING';
              } else {
                icon = Icons.pause_rounded;
                label = 'PAUSED';
              }
              return Row(children: [
                Icon(icon, size: 16, color: _accent),
                const SizedBox(width: 6),
                Flexible(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 160),
                    child: Text(label,
                        key: ValueKey(label),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(10.5,
                                weight: FontWeight.w700, color: Colors.white70)
                            .copyWith(letterSpacing: note != null ? 0.6 : 1.5)),
                  ),
                ),
              ]);
            },
          ),
        ),
        if (hub.isMuted)
          const Padding(
            padding: EdgeInsets.only(right: 4),
            child:
                Icon(Icons.volume_off_rounded, size: 15, color: Colors.white60),
          ),
        if (PlatformEnv.isDesktop) ...[
          _MiniBtn(
            icon:
                notch.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
            active: notch.pinned,
            onTap: notch.togglePinned,
          ),
          const SizedBox(width: 2),
        ],
        const _MiniBtn(
            icon: Icons.open_in_full_rounded, onTap: _expandToPlayer),
        const SizedBox(width: 2),
        _MiniBtn(icon: Icons.close_rounded, onTap: hub.stop),
      ]),
    );
  }

  Widget _video(PlayerHub hub) {
    return HoverExpand(
      onTap: _expandToPlayer,
      radius: 13,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(13),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: RectReporter(
            child: Stack(fit: StackFit.expand, children: [
              const ColoredBox(color: Colors.black),
              if (!hideVideo)
                Video(
                  pauseUponEnteringBackgroundMode: !PlatformEnv.isIOS,
                  controller: hub.video,
                  controls: NoVideoControls,
                  subtitleViewConfiguration:
                      const SubtitleViewConfiguration(visible: false),
                ),
              if (_phoneMini && hub.subIndex >= 0)
                Positioned(
                  left: 6,
                  right: 6,
                  bottom: 4,
                  child: ValueListenableBuilder<String>(
                    valueListenable: hub.subtitleText,
                    builder: (_, text, __) => Text(
                      text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: bodyStyle(10, weight: FontWeight.w800).copyWith(
                          shadows: const [
                            Shadow(color: Colors.black, blurRadius: 4)
                          ]),
                    ),
                  ),
                ),
              if (hub.buffering)
                const ColoredBox(
                  color: Colors.black45,
                  child: Center(
                      child: SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                              strokeWidth: 2.4, color: _accent))),
                ),
              if (CastService.instance.isCasting)
                ColoredBox(
                  color: Colors.black.withAlpha(225),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.cast_connected_rounded,
                              size: 20, color: _accent),
                          const SizedBox(height: 4),
                          Text(
                            'Casting to ${CastService.instance.castTarget}',
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(10.5, weight: FontWeight.w800),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (hub.iosPipActive.value && !CastService.instance.isCasting)
                ColoredBox(
                  color: Colors.black.withAlpha(215),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.picture_in_picture_alt_rounded,
                              size: 20, color: _accent),
                          const SizedBox(height: 4),
                          Text(
                            'Playing in Picture-in-Picture',
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(10.5, weight: FontWeight.w800),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _titles(PlayerHub hub) {
    final it = hub.item!;
    final tv = it.isTv && hub.episode != null && !hub.isLocal;
    return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
      tv
          ? EpisodeTitle(hub.title,
              style: bodyStyle(13, weight: FontWeight.w700),
              maxLines: 1,
              center: true)
          : Text(hub.title.isEmpty ? it.title : hub.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: bodyStyle(13, weight: FontWeight.w700)),
      if (_phoneMini)
        ValueListenableBuilder<Duration>(
          valueListenable: hub.position,
          builder: (_, pos, __) => Text('${_fmt(pos)} / ${_fmt(hub.duration)}',
              maxLines: 1, style: bodyStyle(10, color: Colors.white54)),
        ),
      // movies show nothing under the title; shows show the show name
      if (it.isTv && !_phoneMini) ...[
        const SizedBox(height: 2),
        Text(it.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: bodyStyle(11.5, color: Colors.white54)),
      ],
    ]);
  }

  Widget _controls(PlayerHub hub) {
    return ValueListenableBuilder<Duration>(
      valueListenable: hub.position,
      builder: (context, pos, _) => Row(children: [
        if (!_phoneMini)
          SizedBox(
              width: 52,
              child: Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text(_fmt(pos),
                      style: bodyStyle(10.5,
                          color: Colors.white54, weight: FontWeight.w600)))),
        Expanded(
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            _CtrlBtn(
                icon: Icons.replay_10_rounded, onTap: () => hub.seekBy(-10)),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: hub.togglePlay,
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _accent,
                  boxShadow: [
                    BoxShadow(color: _accent.withAlpha(90), blurRadius: 10)
                  ],
                ),
                child: Icon(
                    hub.playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 23),
              ),
            ),
            const SizedBox(width: 8),
            _CtrlBtn(
                icon: Icons.forward_10_rounded, onTap: () => hub.seekBy(10)),
          ]),
        ),
        if (!_phoneMini)
          SizedBox(
              width: 52,
              child: Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(_fmt(hub.duration),
                      textAlign: TextAlign.right,
                      style: bodyStyle(10.5,
                          color: Colors.white54, weight: FontWeight.w600)))),
      ]),
    );
  }
}

class _MiniBtn extends StatefulWidget {
  const _MiniBtn(
      {required this.icon, required this.onTap, this.active = false});
  final IconData icon;
  final VoidCallback onTap;
  final bool active;

  @override
  State<_MiniBtn> createState() => _MiniBtnState();
}

class _MiniBtnState extends State<_MiniBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 22,
          height: 22,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: widget.active
                ? _accent.withAlpha(_hover ? 66 : 41)
                : Colors.white.withAlpha(_hover ? 36 : 0),
          ),
          child: Icon(widget.icon,
              size: 14,
              color: widget.active
                  ? _accent
                  : (_hover ? Colors.white : Colors.white60)),
        ),
      ),
    );
  }
}

class _CtrlBtn extends StatelessWidget {
  const _CtrlBtn({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onTap,
      icon: Icon(icon, size: 24, color: Colors.white),
      padding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
    );
  }
}

/// Video with the hover "expand" button (used by the mini card and the notch).
class HoverExpand extends StatefulWidget {
  const HoverExpand(
      {super.key, required this.child, required this.onTap, this.radius = 13});
  final Widget child;
  final VoidCallback onTap;
  final double radius;

  @override
  State<HoverExpand> createState() => _HoverExpandState();
}

class _HoverExpandState extends State<HoverExpand> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Stack(children: [
          widget.child,
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                opacity: _hover ? 1 : 0,
                child: Container(
                  decoration: BoxDecoration(
                      color: Colors.black38,
                      borderRadius: BorderRadius.circular(widget.radius)),
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.black.withAlpha(115),
                        border: Border.all(color: Colors.white.withAlpha(77)),
                      ),
                      child: const Icon(Icons.open_in_full_rounded,
                          color: Colors.white, size: 18),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ]),
      ),
    );
  }
}

// ================================================================ desktop notch

class DesktopNotch extends ChangeNotifier {
  DesktopNotch._();
  static final DesktopNotch instance = DesktopNotch._();

  void showActionToast(IconData icon, String label) {
    hub.flash(label, icon: icon);
  }

  static const double width = 380;
  static const double base = 128;
  static double get videoHeight => (width - 20) * 9 / 16;
  static double get videoFull => videoHeight + 10;
  static const double subsFull = SubtitleTriple.height;

  static const _kPinned = 'pv_notch_pinned';
  static const _kVideo = 'pv_notch_video';
  static const _kMiniOnBack = 'pv_mini_on_back';
  static const _kScale = 'pv_notch_scale';
  static const double minScale = 0.8;
  static const double maxScale = 2.0;

  final GlobalKey boundaryKey = GlobalKey();
  final PlayerHub hub = PlayerHub.instance;

  /// Where the app's own video (player or mini card) is drawn, reported by RectReporter.
  Rect? sourceRect;
  Rect? videoFrom;

  SharedPreferences? _prefs;
  bool pinned = false;
  bool videoOn = false;
  bool active = false;
  bool entering = false;
  bool exiting = false;
  bool _busy = false;
  bool _animating = false;
  bool _pushedPlayer = false;

  /// The size the user picked (1 = 380 px wide) and the size the window has
  /// right now (always 1 while the notch flies in or out).
  double scale = 1;
  double _curScale = 1;
  bool _resizing = false;
  bool _dragBusy = false;
  double _dragStartW = 0, _dragStartX = 0, _dragDir = 1;
  Rect _dragArea = Rect.zero;
  bool _wasMaximized = false;
  Rect? _saved;
  ui.Image? snapshot;
  Size snapshotSize = Size.zero;

  /// 0 = full app, 1 = notch (the enter animation; the exit plays it backwards).
  final ValueNotifier<double> t = ValueNotifier(0);
  final ValueNotifier<double> videoH = ValueNotifier(0);
  final ValueNotifier<double> subsH = ValueNotifier(0);

  /// The hidden app keeps its old size so it does not re-layout into the tiny window.
  Size get appSize => _saved?.size ?? const Size(1360, 860);

  double get _videoTarget => videoOn ? videoFull : 0;
  double get _subsTarget => hub.subIndex >= 0 ? subsFull : 0;

  static bool _smtcInitialized = false;
  static bool _mediaKeyHooked = false;
  SMTCWindows? _smtc;
  String _lastSmtcMeta = '';
  bool? _lastSmtcPlaying;

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    pinned = _prefs!.getBool(_kPinned) ?? false;
    videoOn = _prefs!.getBool(_kVideo) ?? false;
    hub.miniOnBack = _prefs!.getBool(_kMiniOnBack) ?? false;
    scale = (_prefs!.getDouble(_kScale) ?? 1.0)
        .clamp(minScale, maxScale)
        .toDouble();
    hub.removeListener(_onHub);
    hub.addListener(_onHub);
    if (!_mediaKeyHooked) {
      _mediaKeyHooked = true;
      HardwareKeyboard.instance.addHandler(_onMediaKey);
    }
    await _initSmtc();
  }

  Future<void> _initSmtc() async {
    if (!Platform.isWindows) return;
    try {
      if (!_smtcInitialized) {
        await SMTCWindows.initialize();
        _smtcInitialized = true;
      }
      _smtc?.dispose();
      _smtc = SMTCWindows(
        metadata: const MusicMetadata(
          title: 'Palm Vibe',
          artist: 'Ready to play',
        ),
        config: const SMTCConfig(
          fastForwardEnabled: true,
          nextEnabled: true,
          pauseEnabled: true,
          playEnabled: true,
          rewindEnabled: true,
          prevEnabled: true,
          stopEnabled: true,
        ),
      );
      _smtc!.setPlaybackStatus(PlaybackStatus.stopped);
      _smtc!.buttonPressStream.listen((button) {
        if (!hub.hasMedia) return;
        switch (button) {
          case PressedButton.play:
            if (!hub.playing) hub.togglePlay();
            showActionToast(Icons.play_arrow_rounded, 'Playing');
            break;
          case PressedButton.pause:
            if (hub.playing) hub.togglePlay();
            showActionToast(Icons.pause_rounded, 'Paused');
            break;
          case PressedButton.next:
            _triggerNext();
            break;
          case PressedButton.previous:
            _triggerPrev();
            break;
          case PressedButton.fastForward:
            hub.seekBy(10);
            showActionToast(Icons.fast_forward_rounded, '+10s');
            break;
          case PressedButton.rewind:
            hub.seekBy(-10);
            showActionToast(Icons.fast_rewind_rounded, '-10s');
            break;
          case PressedButton.stop:
            hub.stop();
            break;
          default:
            break;
        }
      });
    } catch (e) {
      debugPrint('[PalmVibe] SMTC init failed: $e');
    }
  }

  void _triggerNext() {
    if (hub.next != null) {
      hub.playNext();
      hub.flash('Next episode', icon: Icons.skip_next_rounded);
    } else {
      hub.seekBy(15);
      hub.flash('Next (+15s)', icon: Icons.fast_forward_rounded);
    }
  }

  void _triggerPrev() {
    if (hub.previous != null) {
      hub.playPrevious();
      hub.flash('Previous episode', icon: Icons.skip_previous_rounded);
    } else {
      hub.seekBy(-15);
      hub.flash('Previous (-15s)', icon: Icons.fast_rewind_rounded);
    }
  }

  bool _onMediaKey(KeyEvent event) {
    if (event is! KeyDownEvent || !hub.hasMedia) return false;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.mediaPlayPause) {
      final willPlay = !hub.playing;
      hub.togglePlay();
      showActionToast(
        willPlay ? Icons.play_arrow_rounded : Icons.pause_rounded,
        willPlay ? 'Playing' : 'Paused',
      );
      return true;
    }
    if (k == LogicalKeyboardKey.mediaPlay) {
      if (!hub.playing) hub.togglePlay();
      showActionToast(Icons.play_arrow_rounded, 'Playing');
      return true;
    }
    if (k == LogicalKeyboardKey.mediaPause) {
      if (hub.playing) hub.togglePlay();
      showActionToast(Icons.pause_rounded, 'Paused');
      return true;
    }
    if (k == LogicalKeyboardKey.mediaTrackNext) {
      _triggerNext();
      return true;
    }
    if (k == LogicalKeyboardKey.mediaTrackPrevious) {
      _triggerPrev();
      return true;
    }
    if (k == LogicalKeyboardKey.mediaFastForward) {
      hub.seekBy(10);
      showActionToast(Icons.fast_forward_rounded, '+10s');
      return true;
    }
    if (k == LogicalKeyboardKey.mediaRewind) {
      hub.seekBy(-10);
      showActionToast(Icons.fast_rewind_rounded, '-10s');
      return true;
    }
    if (k == LogicalKeyboardKey.mediaStop) {
      hub.stop();
      return true;
    }
    return false;
  }

  void _syncSmtc() {
    final smtc = _smtc;
    if (smtc == null) return;
    if (!hub.hasMedia || hub.item == null) {
      if (_lastSmtcPlaying != null) {
        _lastSmtcPlaying = null;
        _lastSmtcMeta = '';
        smtc.setPlaybackStatus(PlaybackStatus.stopped);
        smtc.disableSmtc();
      }
      return;
    }
    final it = hub.item!;
    final title = hub.title.isEmpty ? it.title : hub.title;
    final artist = it.isTv ? it.title : 'Palm Vibe';
    final thumb = Api.instance.posterUrl(it);
    final metaKey = '$title|$artist|$thumb';
    if (metaKey != _lastSmtcMeta) {
      _lastSmtcMeta = metaKey;
      smtc.enableSmtc();
      smtc.updateMetadata(
        MusicMetadata(
          title: title,
          artist: artist,
          album: it.category,
          thumbnail: thumb,
        ),
      );
    }
    if (_lastSmtcPlaying != hub.playing) {
      _lastSmtcPlaying = hub.playing;
      smtc.setPlaybackStatus(
        hub.playing ? PlaybackStatus.playing : PlaybackStatus.paused,
      );
    }
  }

  void saveMiniOnBack(bool v) {
    _prefs?.setBool(_kMiniOnBack, v);
  }

  void togglePinned() {
    pinned = !pinned;
    _prefs?.setBool(_kPinned, pinned);
    notifyListeners();
    if (!pinned && active) unawaited(hideQuietly());
  }

  void _onHub() {
    _syncSmtc();
    if (!active || _busy) return;
    if (!hub.hasMedia) {
      unawaited(hideQuietly());
    } else {
      unawaited(
          _sync()); // subtitles switched on / off: the notch grows or shrinks
    }
  }

  /// What the minimize button does: with the pin on and something loaded the
  /// window shrinks into the notch, otherwise it minimizes as usual.
  Future<void> minimizeOrNotch() async {
    if (!PlatformEnv.isDesktop) return;
    if (pinned && hub.hasMedia && !active && !_busy) {
      await enter();
    } else {
      await windowManager.minimize();
    }
  }

  Rect _rect(Display d) {
    final p = d.visiblePosition ?? Offset.zero;
    final s = d.visibleSize ?? d.size;
    return Rect.fromLTWH(p.dx, p.dy, s.width, s.height);
  }

  Future<Rect> _workArea(Offset near) async {
    try {
      for (final d in await screenRetriever.getAllDisplays()) {
        if (_rect(d).contains(near)) return _rect(d);
      }
      return _rect(await screenRetriever.getPrimaryDisplay());
    } catch (_) {
      return const Rect.fromLTWH(0, 0, 1920, 1080);
    }
  }

  /// Plays [apply] with an eased 0..1 that follows the clock instead of a fixed
  /// number of steps: a slow window call now skips ahead instead of stretching
  /// the whole animation, and every step waits for a frame, so the picture and
  /// the window stay in step.
  Future<void> _play(Duration d, Future<void> Function(double k) apply) async {
    final sw = Stopwatch()..start();
    while (true) {
      final p = (sw.elapsedMicroseconds / d.inMicroseconds)
          .clamp(0.0, 1.0)
          .toDouble();
      await apply(Curves.easeInOutCubic.transform(p));
      if (p >= 1.0) return;
      await WidgetsBinding.instance.endOfFrame
          .timeout(const Duration(milliseconds: 60), onTimeout: () {});
    }
  }

  Rect _scaledRect(Rect area, double sc) {
    final w = width * sc;
    final h = (base + videoH.value + subsH.value) * sc;
    return Rect.fromLTWH(area.left + (area.width - w) / 2, area.top, w, h);
  }

  /// Animates the notch to [to] times its normal size, centred on top.
  Future<void> _rescale(double to) async {
    _animating = true;
    try {
      final b = await windowManager.getBounds();
      final area = await _workArea(b.center);
      final from = _curScale;
      await windowManager.setMinimumSize(const Size(1, 1));
      await _play(const Duration(milliseconds: 220), (k) async {
        _curScale = from + (to - from) * k;
        await windowManager.setBounds(_scaledRect(area, _curScale));
      });
      _curScale = to;
      final r = _scaledRect(area, to);
      await windowManager.setMinimumSize(r.size);
    } finally {
      _animating = false;
    }
  }

  // Drag an edge of the notch to resize it; it stays centred on top.
  Future<void> beginResize(bool leftEdge) async {
    if (!active || _busy || entering || exiting || _animating) return;
    _animating = true; // keeps the video/subtitle resize out of the way
    try {
      final b = await windowManager.getBounds();
      _dragArea = await _workArea(b.center);
      _dragStartW = b.width;
      _dragDir = leftEdge ? -1 : 1;
      _dragStartX = (await screenRetriever.getCursorScreenPoint()).dx;
      await windowManager.setMinimumSize(const Size(1, 1));
      _resizing = true;
    } catch (_) {
      _animating = false;
    }
  }

  Future<void> updateResize() async {
    if (!_resizing || _dragBusy) return;
    _dragBusy = true;
    try {
      final cx = (await screenRetriever.getCursorScreenPoint()).dx;
      final maxW = math.min(width * maxScale, _dragArea.width * 0.9);
      final w = (_dragStartW + _dragDir * (cx - _dragStartX) * 2)
          .clamp(width * minScale, maxW)
          .toDouble();
      _curScale = w / width;
      scale = _curScale;
      await windowManager.setBounds(_scaledRect(_dragArea, _curScale));
    } catch (_) {
    } finally {
      _dragBusy = false;
    }
  }

  Future<void> endResize() async {
    if (!_resizing) return;
    while (_dragBusy) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await updateResize();
    _resizing = false;
    try {
      await windowManager
          .setMinimumSize(_scaledRect(_dragArea, _curScale).size);
      _prefs?.setDouble(_kScale, scale);
    } finally {
      _animating = false;
    }
    unawaited(_sync());
  }

  void _release() {
    final img = snapshot;
    snapshot = null;
    if (img != null) {
      unawaited(WidgetsBinding.instance.endOfFrame.then((_) => img.dispose()));
    }
  }

  Future<void> enter() async {
    if (active || _busy) return;
    _busy = true;
    _curScale = 1;
    try {
      ui.Image? img;
      var imgSize = Size.zero;
      final boundary = boundaryKey.currentContext?.findRenderObject();
      if (boundary is RenderRepaintBoundary && boundary.attached) {
        img = await boundary.toImage(pixelRatio: 1.0);
        imgSize = boundary.size;
      }

      _wasMaximized = await windowManager.isMaximized();
      final Rect start;
      if (_wasMaximized) {
        await windowManager.setOpacity(0);
        await windowManager.unmaximize();
        _saved = await windowManager.getBounds();
        start = await _workArea(_saved!.center);
        await windowManager.setBounds(start);
      } else {
        _saved = await windowManager.getBounds();
        start = _saved!;
      }

      final size = Size(width, base + _videoTarget + _subsTarget);
      final area = await _workArea(start.center);
      final end = Rect.fromLTWH(area.left + (area.width - size.width) / 2,
          area.top, size.width, size.height);

      snapshot = img;
      snapshotSize = imgSize;
      videoFrom = (videoOn && hub.hasMedia) ? sourceRect : null;
      t.value = 0;
      videoH.value = _videoTarget;
      subsH.value = _subsTarget;
      entering = true;
      active = true;
      notifyListeners();
      await WidgetsBinding.instance.endOfFrame;
      if (_wasMaximized) await windowManager.setOpacity(1);

      await windowManager.setMinimumSize(const Size(1, 1));
      await windowManager.setResizable(false);
      // Frameless + no shadow + see-through: otherwise Windows draws a square glass
      // border behind the notch's rounded corners.
      await windowManager.setAsFrameless();
      await windowManager.setHasShadow(false);
      await windowManager.setBackgroundColor(Colors.transparent);
      await windowManager.setAlwaysOnTop(true);
      await windowManager.setSkipTaskbar(true);

      await _play(const Duration(milliseconds: 420), (k) async {
        t.value = k;
        await windowManager.setBounds(Rect.lerp(start, end, k)!);
      });
      await windowManager.setMinimumSize(size);
      t.value = 1;
      entering = false;
      notifyListeners();
      _release();
      _curScale = 1;
      if ((scale - 1).abs() > 0.001) await _rescale(scale);
    } catch (e) {
      debugPrint('[PalmVibe] could not enter the notch: $e');
      entering = false;
      _busy = false;
      await _restore(front: true);
    } finally {
      _busy = false;
    }
  }

  /// Restores the app window and expands into the full PlayerScreen directly from the notch video position.
  Future<void> exitAndOpenPlayer() async {
    if (!active || _busy) return;
    final b = await windowManager.getBounds();
    final area = await _workArea(_saved?.center ?? b.center);
    final target = _wasMaximized ? area : (_saved ?? area);
    // Where the video ends up: the player's stage (below its 32px title strip).
    // The notch grows straight into this, so the app (and its mini card) is
    // never shown on the way.
    final notchVidRect = Rect.fromLTWH(
      0,
      32,
      target.width,
      math.max(1.0, target.height - 32),
    );

    _pushedPlayer = false;
    // the player is pushed from inside the hand-over (see _restore), in the
    // same frame in which the notch disappears
    await exit(openPlayerFrom: notchVidRect);
    if (!_pushedPlayer && !hub.isPlayerOpen && hub.hasMedia) {
      _expandToPlayer(fromRect: notchVidRect);
    }
    _pushedPlayer = false;
  }

  /// The notch grows back into the app (the enter animation played in reverse).
  Future<void> exit({Rect? openPlayerFrom}) async {
    if (!active || _busy) return;
    _busy = true;
    try {
      if ((_curScale - 1).abs() > 0.001) await _rescale(1.0);
      final b = await windowManager.getBounds();
      final area = await _workArea(_saved?.center ?? b.center);
      final target = _wasMaximized ? area : (_saved ?? area);
      if (openPlayerFrom != null && videoOn && hub.hasMedia) {
        // no picture of the app (it shows the mini card); the live video flies
        // to the player's video area instead
        snapshot = null;
        videoFrom = openPlayerFrom;
      }
      exiting = true;
      t.value = 1;
      notifyListeners();
      await WidgetsBinding.instance.endOfFrame;
      await windowManager.setMinimumSize(const Size(1, 1));
      await _play(const Duration(milliseconds: 420), (k) async {
        t.value = 1 - k;
        await windowManager.setBounds(Rect.lerp(b, target, k)!);
      });
      await _restore(
          front: true, alreadyAtSize: true, openPlayerFrom: openPlayerFrom);
    } catch (e) {
      debugPrint('[PalmVibe] could not leave the notch: $e');
      await _restore(front: true);
    } finally {
      _busy = false;
    }
  }

  Future<void> hideQuietly() async {
    if (!active) return;
    await _restore(front: false);
  }

  Future<void> _restore({
    required bool front,
    bool alreadyAtSize = false,
    Rect? openPlayerFrom,
  }) async {
    var handedOver = false;
    // Gives the window back to the app (and, when asked, opens the player in
    // the same frame so the mini card never flashes up in between).
    void handOver() {
      if (handedOver) return;
      handedOver = true;
      final open = openPlayerFrom != null && hub.hasMedia && !hub.isPlayerOpen;
      if (open) {
        hub.routeTransitioning = true;
        hub.routePopping = false;
      }
      active = false;
      entering = false;
      exiting = false;
      notifyListeners();
      if (open) {
        _pushedPlayer = true;
        _expandToPlayer(fromRect: openPlayerFrom);
      }
    }

    try {
      if (alreadyAtSize) {
        // The window already has the app's size, so show the live app right
        // away. Doing it after the window-style calls below left a frozen
        // frame on screen while Windows re-styled the window.
        handOver();
        await WidgetsBinding.instance.endOfFrame;
      } else {
        await windowManager.setOpacity(0);
      }
      await windowManager.setSkipTaskbar(false);
      await windowManager.setAlwaysOnTop(false);
      await windowManager.setHasShadow(true);
      // the app draws its own title bar, so the Windows one stays off
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden,
          windowButtonVisibility: false);
      await windowManager.setBackgroundColor(Colors.transparent);
      await windowManager.setResizable(true);
      await windowManager.setMinimumSize(const Size(1000, 640));
      if (!alreadyAtSize && _saved != null) {
        await windowManager.setBounds(_saved!);
      }
      if (_wasMaximized) await windowManager.maximize();
      handOver();
      if (front) {
        await windowManager.show();
        await windowManager.focus();
      } else {
        await windowManager.minimize();
      }
      await windowManager.setOpacity(1);
    } catch (e) {
      debugPrint('[PalmVibe] could not restore the window: $e');
      try {
        await windowManager.setOpacity(1);
      } catch (_) {}
    } finally {
      _curScale = 1;
      active = false;
      entering = false;
      exiting = false;
      _release();
      notifyListeners();
    }
  }

  Future<void> toggleVideo() async {
    videoOn = !videoOn;
    _prefs?.setBool(_kVideo, videoOn);
    notifyListeners();
    await _sync();
  }

  /// Grows / shrinks the window so it fits the video slot and the subtitle lines.
  Future<void> _sync() async {
    if (!active || entering || exiting || _animating) return;
    final v1 = _videoTarget, s1 = _subsTarget;
    if ((videoH.value - v1).abs() < 0.5 && (subsH.value - s1).abs() < 0.5) {
      return;
    }
    _animating = true;
    try {
      final b = await windowManager.getBounds();
      final v0 = videoH.value, s0 = subsH.value;
      const steps = 14;
      for (var i = 1; i <= steps; i++) {
        if (!active) return;
        final k = Curves.easeInOutCubic.transform(i / steps);
        videoH.value = v0 + (v1 - v0) * k;
        subsH.value = s0 + (s1 - s0) * k;
        final h = (base + videoH.value + subsH.value) * _curScale;
        await windowManager.setMinimumSize(Size(width * _curScale, h));
        await windowManager
            .setBounds(Rect.fromLTWH(b.left, b.top, width * _curScale, h));
        await Future<void>.delayed(const Duration(milliseconds: 12));
      }
    } finally {
      _animating = false;
    }
    unawaited(_sync()); // targets may have changed while it was animating
  }
}

/// What the window shows while it is the notch. The body is laid out at its
/// normal 380 px width and scaled to the window, so resizing the window
/// resizes the whole notch.
class NotchScreen extends StatelessWidget {
  const NotchScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final notch = DesktopNotch.instance;
    return Material(
      type: MaterialType.transparency,
      child: ListenableBuilder(
        listenable: notch,
        builder: (context, _) {
          if (notch.entering || notch.exiting) return const _NotchTransition();
          return LayoutBuilder(builder: (context, c) {
            final sc = c.maxWidth <= 0 ? 1.0 : c.maxWidth / DesktopNotch.width;
            return Stack(children: [
              Positioned.fill(
                child: FittedBox(
                  fit: BoxFit.fill,
                  child: SizedBox(
                    width: DesktopNotch.width,
                    height: c.maxHeight / sc,
                    child: const _NotchBody(),
                  ),
                ),
              ),
              const Positioned(
                  left: 0,
                  top: 44,
                  bottom: 44,
                  width: 14,
                  child: _NotchGrip(leftEdge: true)),
              const Positioned(
                  right: 0,
                  top: 44,
                  bottom: 44,
                  width: 14,
                  child: _NotchGrip(leftEdge: false)),
            ]);
          });
        },
      ),
    );
  }
}

class _NotchGrip extends StatefulWidget {
  const _NotchGrip({required this.leftEdge});
  final bool leftEdge;

  @override
  State<_NotchGrip> createState() => _NotchGripState();
}

class _NotchGripState extends State<_NotchGrip> {
  bool _hover = false;
  bool _drag = false;

  void _end() {
    if (mounted) setState(() => _drag = false);
    DesktopNotch.instance.endResize();
  }

  @override
  Widget build(BuildContext context) {
    final n = DesktopNotch.instance;
    final lit = _hover || _drag;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) {
          setState(() => _drag = true);
          n.beginResize(widget.leftEdge);
        },
        onPanUpdate: (_) => n.updateResize(),
        onPanEnd: (_) => _end(),
        onPanCancel: _end,
        child: Align(
          alignment:
              widget.leftEdge ? Alignment.centerLeft : Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              width: 3,
              height: lit ? 56 : 34,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(2),
                color: lit ? _accent : Colors.white.withAlpha(46),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The app's picture shrinking into (or growing out of) the notch. The live video
/// stays bright and flies between its place in the app and its slot in the notch.
class _NotchTransition extends StatelessWidget {
  const _NotchTransition();

  @override
  Widget build(BuildContext context) {
    final notch = DesktopNotch.instance;
    final hub = PlayerHub.instance;
    final img = notch.snapshot;
    final s0 = notch.snapshotSize;
    final finalH = DesktopNotch.base + notch.videoH.value + notch.subsH.value;
    final showVideo = notch.videoOn && hub.hasMedia;
    final slot = Rect.fromLTWH(
        10, 10, DesktopNotch.width - 20, DesktopNotch.videoHeight);
    final from = notch.videoFrom;
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      final scale = s0.width <= 0 ? 1.0 : w / s0.width;
      return ValueListenableBuilder<double>(
        valueListenable: notch.t,
        builder: (context, t, _) {
          double lerp(double a, double b) => a + (b - a) * t;
          final radius = Radius.circular(36 * t);
          final titleUp = 52 * scale * (t * 2).clamp(0.0, 1.0);
          final dark = 0.9 * Curves.easeOut.transform(t.clamp(0.0, 1.0));
          final snapOpacity =
              (1 - (t - 0.72) / 0.28).clamp(0.0, 1.0).toDouble();
          final bodyOpacity = ((t - 0.55) / 0.45).clamp(0.0, 1.0).toDouble();
          return DecoratedBox(
            decoration: BoxDecoration(
                color: const Color(0xFF0B0B0F),
                borderRadius: BorderRadius.vertical(bottom: radius)),
            child: ClipRRect(
              borderRadius: BorderRadius.vertical(bottom: radius),
              child: Stack(children: [
                if (img != null)
                  Positioned(
                    left: 0,
                    top: -titleUp,
                    width: w,
                    height: s0.height * scale,
                    child: Opacity(
                      opacity: snapOpacity,
                      child: Stack(fit: StackFit.expand, children: [
                        RawImage(
                            image: img,
                            fit: BoxFit.fill,
                            filterQuality: FilterQuality.medium),
                        ColoredBox(
                            color:
                                Colors.black.withAlpha((255 * dark).round())),
                      ]),
                    ),
                  ),
                Positioned(
                  top: 0,
                  left: (w - DesktopNotch.width) / 2,
                  width: DesktopNotch.width,
                  height: finalH,
                  child: Opacity(
                      opacity: bodyOpacity,
                      child:
                          const IgnorePointer(child: _NotchBody(face: true))),
                ),
                if (showVideo)
                  Positioned.fromRect(
                    rect: Rect.lerp(from ?? slot, slot, t)!,
                    child: Opacity(
                      opacity: from == null ? t : 1,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(lerp(13, 24)),
                        child: ColoredBox(
                          color: Colors.black,
                          child: Video(
                            pauseUponEnteringBackgroundMode: !PlatformEnv.isIOS,
                            controller: hub.video,
                            controls: NoVideoControls,
                            subtitleViewConfiguration:
                                const SubtitleViewConfiguration(visible: false),
                          ),
                        ),
                      ),
                    ),
                  ),
              ]),
            ),
          );
        },
      );
    });
  }
}

class _NotchBody extends StatelessWidget {
  const _NotchBody({this.face = false});
  final bool face;

  @override
  Widget build(BuildContext context) {
    final notch = DesktopNotch.instance;
    final hub = PlayerHub.instance;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(36)),
        border: Border.all(color: _accent.withAlpha(70)),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            const Color(0xFF0B0B0F),
            Color.lerp(const Color(0xFF0B0B0F), _accent, 0.08)!
          ],
        ),
      ),
      child: ClipRRect(
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(35)),
        child: OverflowBox(
          alignment: Alignment.topCenter,
          minHeight: 0,
          maxHeight: double.infinity,
          child: ListenableBuilder(
            listenable:
                Listenable.merge([hub, notch, notch.videoH, notch.subsH]),
            builder: (context, _) {
              final vp = notch.videoH.value;
              final sp = notch.subsH.value;
              return Column(mainAxisSize: MainAxisSize.min, children: [
                // video slot (slides up out of the top edge when hidden)
                SizedBox(
                  height: vp,
                  child: vp > 1
                      ? ClipRect(
                          child: OverflowBox(
                            alignment: Alignment.bottomCenter,
                            minHeight: DesktopNotch.videoFull,
                            maxHeight: DesktopNotch.videoFull,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(24),
                                child: SizedBox(
                                  width: DesktopNotch.width - 20,
                                  height: DesktopNotch.videoHeight,
                                  child: face || !hub.hasMedia
                                      ? const ColoredBox(color: Colors.black)
                                      : HoverExpand(
                                          onTap: notch.exitAndOpenPlayer,
                                          radius: 24,
                                          child: Video(
                                            pauseUponEnteringBackgroundMode:
                                                !PlatformEnv.isIOS,
                                            controller: hub.video,
                                            controls: NoVideoControls,
                                            subtitleViewConfiguration:
                                                const SubtitleViewConfiguration(
                                                    visible: false),
                                          ),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        )
                      : null,
                ),
                // subtitles: between the video and the title
                SizedBox(
                  height: sp,
                  child: sp > 1
                      ? ClipRect(
                          child: OverflowBox(
                            alignment: Alignment.center,
                            minHeight: DesktopNotch.subsFull,
                            maxHeight: DesktopNotch.subsFull,
                            child: Opacity(
                              opacity: (sp / DesktopNotch.subsFull)
                                  .clamp(0.0, 1.0)
                                  .toDouble(),
                              child: const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 16),
                                child: SubtitleTriple(glassBox: false),
                              ),
                            ),
                          ),
                        )
                      : null,
                ),
                SizedBox(
                    height: DesktopNotch.base, child: _controls(hub, notch)),
              ]);
            },
          ),
        ),
      ),
    );
  }

  Widget _controls(PlayerHub hub, DesktopNotch notch) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
        Row(children: [
          Expanded(
            child: hub.item != null &&
                    hub.item!.isTv &&
                    hub.episode != null &&
                    !hub.isLocal
                ? EpisodeTitle(hub.title,
                    style: bodyStyle(13, weight: FontWeight.w700), maxLines: 1)
                : Text(
                    hub.item == null
                        ? 'Nothing playing'
                        : (hub.title.isEmpty ? hub.item!.title : hub.title),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(13, weight: FontWeight.w700)),
          ),
          const SizedBox(width: 10),
          ValueListenableBuilder<Duration>(
            valueListenable: hub.position,
            builder: (_, pos, __) => Text(
                '${_fmt(pos)} / ${_fmt(hub.duration)}',
                style: bodyStyle(11.5,
                    color: Colors.white60, weight: FontWeight.w600)),
          ),
        ]),
        const SizedBox(height: 4),
        SizedBox(
          height: 24,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                left: 0,
                right: 0,
                top: -22,
                height: 46,
                child: ValueListenableBuilder<Duration>(
                  valueListenable: hub.position,
                  builder: (_, pos, __) => SeekBar(
                    position: pos,
                    duration: hub.duration,
                    onSeek: hub.player.seek,
                    onActive: (_) {},
                    showTimes: false,
                    height: 22,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          height: 44,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    _NIcon(
                        icon: hub.isMuted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        active: hub.isMuted,
                        size: 18,
                        onTap: hub.toggleMute),
                    _NIcon(
                        icon: notch.videoOn
                            ? Icons.videocam_rounded
                            : Icons.videocam_off_rounded,
                        active: notch.videoOn,
                        size: 18,
                        onTap: notch.toggleVideo),
                  ]),
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    if (!PlatformEnv.isWeb)
                      _NIcon(
                          icon: Icons.push_pin_rounded,
                          active: true,
                          size: 17,
                          onTap: notch.togglePinned),
                    _NIcon(
                        icon: Icons.open_in_full_rounded,
                        size: 17,
                        onTap: notch.exit),
                    _NIcon(
                        icon: Icons.close_rounded, size: 18, onTap: hub.stop),
                  ]),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GlassCircle(
                    size: 32,
                    onTap: () => hub.seekBy(-10),
                    child: const Icon(Icons.replay_10_rounded,
                        size: 18, color: Colors.white),
                  ),
                  const SizedBox(width: 10),
                  GlassCircle(
                    size: 44,
                    onTap: hub.togglePlay,
                    child: hub.buffering
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                                strokeWidth: 2.2, color: Colors.white))
                        : Icon(
                            hub.playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 25),
                  ),
                  const SizedBox(width: 10),
                  GlassCircle(
                    size: 32,
                    onTap: () => hub.seekBy(10),
                    child: const Icon(Icons.forward_10_rounded,
                        size: 18, color: Colors.white),
                  ),
                ],
              ),
            ],
          ),
        ),
      ]),
    );
  }
}

class _NIcon extends StatefulWidget {
  const _NIcon(
      {required this.icon,
      required this.onTap,
      this.active = false,
      this.size = 19});
  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final double size;

  @override
  State<_NIcon> createState() => _NIconState();
}

class _NIconState extends State<_NIcon> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _hover ? Colors.white.withAlpha(23) : Colors.transparent,
          ),
          child: Icon(widget.icon,
              size: widget.size,
              color: widget.active ? _accent : Colors.white70),
        ),
      ),
    );
  }
}
