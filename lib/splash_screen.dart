import 'platform_env.dart';
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'widgets.dart';

/// The native window while the splash is on: small, borderless, see-through
/// and centred, so only the logo, title, and sparkles are drawn on the desktop.
class SplashWindow {
  static const double width = 480;
  static const double height = 560;
  static const Size appMinimum = Size(1000, 640);

  static Future<void> prepare() async {
    if (!PlatformEnv.isDesktop) return;
    await windowManager.waitUntilReadyToShow(
      const WindowOptions(
        size: Size(width, height),
        minimumSize: Size(width, height),
        title: AppConfig.appName,
        backgroundColor: Colors.transparent,
      ),
      () async {
        await windowManager.setAsFrameless();
        await windowManager.setHasShadow(false);
        await windowManager.setBackgroundColor(Colors.transparent);
        await windowManager.setResizable(false);
        await windowManager.setSize(const Size(width, height));
        await windowManager.setAlignment(Alignment.center);
        await windowManager.show();
        await windowManager.focus();
      },
    );
  }

  /// Gives the app window its frame back: no Windows title bar (the app draws
  /// its own), with the usual shadow and resize edges.
  static Future<void> restoreFrame() async {
    if (!PlatformEnv.isDesktop) return;
    await windowManager.setHasShadow(true);
    await windowManager.setTitleBarStyle(
      TitleBarStyle.hidden,
      windowButtonVisibility: false,
    );
  }
}

/// Shows the windowless splash while [boot] loads the app, then turns the
/// logo into a window: text and sparks collapse, the transparent window grows
/// to the app's size around the logo, and the logo zooms open to reveal the app.
class SplashLauncher extends StatefulWidget {
  const SplashLauncher({
    super.key,
    required this.boot,
    this.onOfflineDownloads,
  });

  final Future<Widget> Function() boot;
  final Widget Function(BuildContext context)? onOfflineDownloads;

  @override
  State<SplashLauncher> createState() => _SplashLauncherState();
}

class _SplashLauncherState extends State<SplashLauncher>
    with TickerProviderStateMixin {
  static const double _logoSize = 120;
  static const double _ringSize = 150;

  static const Color _primary = Color(0xFF8A2BE2);
  static const Color _light = Color(0xFFB19CD9);
  static const Color _dark = Color(0xFF4B0082);
  static const Color _soft = Color(0xFFD8BFD8);

  static const double _zoomMax = 140;
  static const Alignment _zoomAnchor = Alignment(0, -0.2);

  static const ColorFilter _whiteMask = ColorFilter.matrix(<double>[
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    1.5,
    2.95,
    0.55,
    0,
    -918,
  ]);

  static const ColorFilter _notWhiteMask = ColorFilter.matrix(<double>[
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    -1.5,
    -2.95,
    -0.55,
    0,
    1173,
  ]);

  late final AnimationController _main = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2800),
  );
  late final AnimationController _welding = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4000),
  )..repeat();
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  )..repeat(reverse: true);
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2000),
  )..repeat(reverse: true);
  late final AnimationController _card = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 520),
  );
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  late final Animation<double> _fadeIn = CurvedAnimation(
    parent: _main,
    curve: const Interval(0.0, 0.4, curve: Curves.easeIn),
  );
  late final Animation<double> _scaleAnim =
      Tween<double>(begin: 0.2, end: 1).animate(
    CurvedAnimation(
      parent: _main,
      curve: const Interval(0.0, 0.6, curve: Curves.elasticOut),
    ),
  );
  late final Animation<double> _rotation =
      Tween<double>(begin: 0, end: pi * 2).animate(
    CurvedAnimation(
      parent: _main,
      curve: const Interval(0.0, 0.5, curve: Curves.easeInOutBack),
    ),
  );
  late final Animation<double> _titleOpacity = CurvedAnimation(
    parent: _main,
    curve: const Interval(0.45, 0.65, curve: Curves.easeIn),
  );
  late final Animation<Offset> _titleSlide =
      Tween<Offset>(begin: const Offset(0, 0.5), end: Offset.zero).animate(
    CurvedAnimation(
      parent: _main,
      curve: const Interval(0.45, 0.72, curve: Curves.easeOutCubic),
    ),
  );
  late final Animation<double> _subtitleOpacity = CurvedAnimation(
    parent: _main,
    curve: const Interval(0.68, 0.88, curve: Curves.easeIn),
  );
  late final Animation<Offset> _subtitleSlide =
      Tween<Offset>(begin: const Offset(0, 1), end: Offset.zero).animate(
    CurvedAnimation(
      parent: _main,
      curve: const Interval(0.68, 0.95, curve: Curves.easeOutCubic),
    ),
  );
  late final Animation<double> _glow = Tween<double>(begin: 1, end: 1.5)
      .animate(CurvedAnimation(parent: _pulse, curve: Curves.easeInOut));
  late final Animation<double> _bounce = Tween<double>(begin: -6, end: 6)
      .animate(CurvedAnimation(parent: _wave, curve: Curves.easeInOut));

  Widget? _app;
  Size _finalSize = const Size(1360, 860);
  bool _fit = false;
  bool _done = false;
  bool _zooming = false;
  bool _showOfflineControls = false;
  String _appVersion = '1.0.0';
  Object? _error;

  @override
  void initState() {
    super.initState();
    _loadAppVersion();
    _main.forward();
    unawaited(_run());
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _appVersion = info.version);
    } catch (_) {}
  }

  @override
  void dispose() {
    _main.dispose();
    _welding.dispose();
    _pulse.dispose();
    _wave.dispose();
    _card.dispose();
    _reveal.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    try {
      final minSplash =
          Future<void>.delayed(const Duration(milliseconds: 3000));
      final app = await widget.boot();
      await minSplash;
      if (!mounted) return;
      if (!Api.instance.serverAvailable &&
          Api.instance.username.trim().isEmpty) {
        setState(() => _showOfflineControls = true);
        while (mounted && !Api.instance.serverAvailable) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        if (!mounted) return;
        setState(() => _showOfflineControls = false);
      }
      await _transition(app);
    } catch (e, st) {
      debugPrint('[PalmVibe] Startup failed -> $e\n$st');
      await _fail(e);
    }
  }

  Future<void> _fail(Object e) async {
    try {
      await windowManager.setHasShadow(true);
      await windowManager.setTitleBarStyle(TitleBarStyle.normal);
      await windowManager.setBackgroundColor(Colors.black);
      await windowManager.setResizable(true);
    } catch (_) {}
    if (mounted) setState(() => _error = e);
  }

  Future<Rect> _targetBounds(Rect current) async {
    try {
      final d = await screenRetriever.getPrimaryDisplay();
      final pos = d.visiblePosition ?? Offset.zero;
      final vs = d.visibleSize ?? d.size;
      return Rect.fromLTWH(pos.dx, pos.dy, vs.width, vs.height);
    } catch (_) {
      return Rect.fromCenter(center: current.center, width: 1920, height: 1080);
    }
  }

  Future<void> _transition(Widget app) async {
    await _card.forward();
    if (!mounted) return;

    if (!PlatformEnv.isDesktop) {
      setState(() {
        _app = app;
        _finalSize = MediaQuery.of(context).size;
        _zooming = true;
      });
      await _reveal.forward();
      if (mounted) {
        setState(() {
          _done = true;
          _fit = true;
        });
      }
      return;
    }
    final from = await windowManager.getBounds();
    final target = await _targetBounds(from);
    setState(() {
      _app = app;
      _finalSize = target.size;
    });
    await WidgetsBinding.instance.endOfFrame;

    const growMs = 520;
    final grow = Stopwatch()..start();
    while (mounted) {
      final t = (grow.elapsedMilliseconds / growMs).clamp(0.0, 1.0);
      final e = Curves.easeInOutCubic.transform(t);
      await windowManager.setBounds(Rect.lerp(from, target, e)!);
      if (t >= 1) break;
      await Future<void>.delayed(Duration.zero);
    }
    if (!mounted) return;

    setState(() => _zooming = true);
    await _reveal.forward();
    if (!mounted) return;
    setState(() => _done = true);

    await SplashWindow.restoreFrame();
    await windowManager.setBackgroundColor(AppColors.bg);
    await windowManager.setResizable(true);
    await windowManager.setMinimumSize(SplashWindow.appMinimum);
    await windowManager.setBounds(target);
    await windowManager.maximize();
    await windowManager.focus();
    if (mounted) setState(() => _fit = true);
  }

  double _zoomScale(double t) =>
      0.88 * pow(_zoomMax / 0.88, Curves.easeInQuad.transform(t)).toDouble();

  Path _portal(Size size) {
    if (_done) return Path()..addRect(Offset.zero & size);
    const half = _logoSize / 2;
    final s = _zoomScale(_reveal.value);
    final center = size.center(Offset.zero) +
        Offset(_zoomAnchor.x * half, _zoomAnchor.y * half) * (1 - s);
    return Path()..addOval(Rect.fromCircle(center: center, radius: half * s));
  }

  Widget _logoImage() {
    return Image.asset(
      AppConfig.logoAsset,
      width: _logoSize,
      height: _logoSize,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.high,
      errorBuilder: (_, __, ___) => const Icon(
        Icons.play_circle_fill_rounded,
        size: _logoSize * 0.7,
        color: _primary,
      ),
    );
  }

  Widget _zoomLayer() {
    final t = _reveal.value;
    final scale = _zoomScale(t);
    final fade =
        1 - Curves.easeIn.transform(((t - 0.80) / 0.20).clamp(0.0, 1.0));
    final palm = 1 - (t / 0.12).clamp(0.0, 1.0);

    Widget scaled(Widget child) => SizedBox.expand(
          child: Center(
            child: Transform.scale(
              scale: scale,
              alignment: _zoomAnchor,
              child:
                  SizedBox(width: _logoSize, height: _logoSize, child: child),
            ),
          ),
        );

    return Stack(
      fit: StackFit.expand,
      children: [
        Opacity(
          opacity: fade,
          child: scaled(
            ClipOval(
              child: ColorFiltered(
                colorFilter: _notWhiteMask,
                child: _logoImage(),
              ),
            ),
          ),
        ),
        if (palm > 0)
          Opacity(
            opacity: palm,
            child: scaled(
              ColorFiltered(colorFilter: _whiteMask, child: _logoImage()),
            ),
          ),
      ],
    );
  }

  Widget _splashLayer() {
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final h = c.maxHeight;
        return AnimatedBuilder(
          animation: Listenable.merge([
            _main,
            _welding,
            _pulse,
            _wave,
            _card,
            _reveal,
            Api.instance,
          ]),
          builder: (context, _) {
            if (_zooming) return _zoomLayer();
            final a = Curves.easeInOutCubic.transform(_card.value);
            final rest = (1 - a).clamp(0.0, 1.0);
            final home = Offset(w / 2, h * 0.36);
            final logoC = Offset.lerp(home, Offset(w / 2, h / 2), a)!;

            final stack = Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: home.dy + _ringSize / 2 + 28,
                  child: Opacity(
                    opacity: rest,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        FadeTransition(
                          opacity: _titleOpacity,
                          child: SlideTransition(
                            position: _titleSlide,
                            child: ShaderMask(
                              shaderCallback: (bounds) => const LinearGradient(
                                colors: [_light, _primary, _dark],
                                stops: [0.0, 0.5, 1.0],
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                              ).createShader(bounds),
                              child: const Text(
                                'Palm Vibe',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 28,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 1.2,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        FadeTransition(
                          opacity: _subtitleOpacity,
                          child: SlideTransition(
                            position: _subtitleSlide,
                            child: const Text(
                              'Cinema in Your Pocket.',
                              style: TextStyle(
                                color: _soft,
                                fontSize: 14,
                                letterSpacing: 0.5,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 28),
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Color(0xFFB19CD9),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Text(
                            Api.instance.connectionStatus,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.grey,
                              fontSize: 12.5,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                        if (_showOfflineControls &&
                            widget.onOfflineDownloads != null) ...[
                          const SizedBox(height: 12),
                          Material(
                            type: MaterialType.transparency,
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                await SplashWindow.restoreFrame();
                                await windowManager
                                    .setBackgroundColor(AppColors.bg);
                                await windowManager.setResizable(true);
                                await windowManager
                                    .setMinimumSize(SplashWindow.appMinimum);
                                await windowManager
                                    .setSize(const Size(1200, 780));
                                await windowManager
                                    .setAlignment(Alignment.center);
                                if (!context.mounted) return;
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: widget.onOfflineDownloads!,
                                  ),
                                );
                              },
                              icon: const Icon(Icons.download_rounded),
                              label: const Text('Downloads'),
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Text(
                          'Version $_appVersion',
                          style: const TextStyle(
                            color: Colors.grey,
                            fontSize: 10,
                            letterSpacing: 0.3,
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: logoC.dx - _ringSize / 2,
                  top: logoC.dy - _ringSize / 2,
                  width: _ringSize,
                  height: _ringSize,
                  child: Transform.translate(
                    offset: Offset(0, _bounce.value * rest),
                    child: FadeTransition(
                      opacity: _fadeIn,
                      child: Transform.scale(
                        scale: _scaleAnim.value * (1 - 0.12 * a),
                        child: Transform.rotate(
                          angle: _rotation.value,
                          child: Stack(
                            alignment: Alignment.center,
                            clipBehavior: Clip.none,
                            children: [
                              _logo(rest),
                              CustomPaint(
                                size: const Size(_ringSize, _ringSize),
                                painter: _WeldingRingPainter(
                                  t: _welding.value,
                                  color: _light.withValues(alpha: 0.6 * rest),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                IgnorePointer(
                  child: RepaintBoundary(
                    child: CustomPaint(
                      size: Size.infinite,
                      painter: _SparkPainter(
                        t: _welding.value,
                        center: logoC,
                        color: _light,
                        fade: rest * _fadeIn.value * 0.65,
                      ),
                    ),
                  ),
                ),
              ],
            );
            return PlatformEnv.isDesktop
                ? stack
                : ColoredBox(color: AppColors.bg, child: stack);
          },
        );
      },
    );
  }

  Widget _logo(double fade) {
    return Container(
      width: _logoSize,
      height: _logoSize,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: _primary.withValues(
              alpha: (0.5 * _glow.value * fade).clamp(0.0, 1.0),
            ),
            blurRadius: 30 * _glow.value,
            spreadRadius: 5 * _glow.value,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(_logoSize / 2),
        child: _logoImage(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fs = _finalSize;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_app != null)
            Positioned.fill(
              child: Offstage(
                offstage: !_zooming,
                child: ClipPath(
                  clipper: _PortalClipper(_portal, _reveal),
                  child: ClipRect(
                    child: OverflowBox(
                      alignment: Alignment.center,
                      minWidth: _fit ? null : fs.width,
                      maxWidth: _fit ? null : fs.width,
                      minHeight: _fit ? null : fs.height,
                      maxHeight: _fit ? null : fs.height,
                      child: _app,
                    ),
                  ),
                ),
              ),
            ),
          if (_error != null)
            Positioned.fill(
              child: ColoredBox(
                color: AppColors.bg,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'Palm Vibe could not start.\n$_error',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 14,
                        height: 1.4,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
                ),
              ),
            )
          else if (!_done)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: _card.value >= 1,
                child: _splashLayer(),
              ),
            ),
        ],
      ),
    );
  }
}

class _PortalClipper extends CustomClipper<Path> {
  _PortalClipper(this.build, Listenable reclip) : super(reclip: reclip);

  final Path Function(Size) build;

  @override
  Path getClip(Size size) => build(size);

  @override
  bool shouldReclip(covariant _PortalClipper oldClipper) => true;
}

class _SparkParticle {
  const _SparkParticle(this.angle, this.speed, this.offset, this.size);

  final double angle;
  final double speed;
  final double offset;
  final double size;
}

class _WeldingRingPainter extends CustomPainter {
  const _WeldingRingPainter({required this.t, required this.color});

  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;
    final paint = Paint()
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    const segmentCount = 25;
    const segmentLength = 12.0;
    const emptyLength = 8.0;

    for (var i = 0; i < segmentCount; i++) {
      final start = (t * 360 + i * (segmentLength + emptyLength)) * pi / 180;
      paint.color = color.withValues(alpha: color.a * (1.0 - i / segmentCount));
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        start,
        segmentLength * pi / 180,
        false,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_WeldingRingPainter old) =>
      old.t != t || old.color != color;
}

class _SparkPainter extends CustomPainter {
  const _SparkPainter({
    required this.t,
    required this.center,
    required this.color,
    required this.fade,
  });

  final double t;
  final Offset center;
  final Color color;
  final double fade;

  static final List<_SparkParticle> _particles = () {
    final r = Random(5);
    return List.generate(
      50,
      (_) => _SparkParticle(
        r.nextDouble() * 2 * pi,
        r.nextDouble() * 2 + 1,
        r.nextDouble(),
        r.nextDouble() * 2 + 1,
      ),
    );
  }();

  @override
  void paint(Canvas canvas, Size size) {
    if (fade <= 0) return;
    final paint = Paint()..style = PaintingStyle.fill;
    for (final p in _particles) {
      final progress = (t + p.offset) % 1.0;
      final distance = progress * (70 + p.speed * 50);
      final pos = center + Offset(cos(p.angle), sin(p.angle)) * distance;
      paint.color = color.withValues(
        alpha: ((1.0 - progress) * fade).clamp(0.0, 1.0),
      );
      canvas.drawCircle(pos, p.size, paint);
    }
  }

  @override
  bool shouldRepaint(_SparkPainter old) => true;
}

/// Shown instead of the login form when a login is already remembered on this
/// PC and the app is signing it in with the server.
/// Face ID / Fingerprint gate shown on mobile before auto-signing in.
class BiometricLockScreen extends StatefulWidget {
  const BiometricLockScreen({
    super.key,
    required this.username,
    required this.onUnlocked,
    required this.onUsePassword,
  });

  final String username;
  final VoidCallback onUnlocked;
  final VoidCallback onUsePassword;

  @override
  State<BiometricLockScreen> createState() => _BiometricLockScreenState();
}

class _BiometricLockScreenState extends State<BiometricLockScreen>
    with SingleTickerProviderStateMixin {
  static const Color _primaryPurple = Color(0xFF8A2BE2);
  static const Color _lightPurple = Color(0xFFB19CD9);
  final LocalAuthentication _auth = LocalAuthentication();
  late final AnimationController _pulse = AnimationController(
    duration: const Duration(milliseconds: 1500),
    vsync: this,
  )..repeat(reverse: true);
  late final Animation<double> _glow = Tween<double>(begin: 1, end: 1.5)
      .animate(CurvedAnimation(parent: _pulse, curve: Curves.easeInOut));

  bool _checking = false;
  String? _status;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _authenticate());
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _authenticate() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _status = null;
    });
    try {
      final supported = await _auth.isDeviceSupported();
      final canCheck = await _auth.canCheckBiometrics;
      if (!supported && !canCheck) {
        if (mounted) widget.onUnlocked();
        return;
      }
      final ok = await _auth.authenticate(
        localizedReason: 'Verify your identity to sign in to Palm Vibe',
        options: const AuthenticationOptions(
          stickyAuth: true,
          biometricOnly: false,
        ),
      );
      if (!mounted) return;
      if (ok) {
        widget.onUnlocked();
        return;
      }
      setState(() {
        _checking = false;
        _status = 'Authentication failed or cancelled. Tap below to retry.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _status = 'Biometric check failed. Tap below or sign in with password.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = widget.username.trim();
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedBuilder(
                  animation: _glow,
                  builder: (context, child) => Container(
                    width: 112,
                    height: 112,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: _primaryPurple.withValues(
                              alpha: 0.5 * _glow.value),
                          blurRadius: 30 * _glow.value,
                          spreadRadius: 5 * _glow.value,
                        ),
                      ],
                    ),
                    child: child,
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(56),
                    child: Image.asset(AppConfig.logoAsset,
                        width: 112, height: 112, fit: BoxFit.cover),
                  ),
                ),
                const SizedBox(height: 34),
                Text(PlatformEnv.isIOS ? 'Face ID' : 'Biometric Unlock',
                    style: displayStyle(24)),
                if (user.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text('@$user',
                      style: bodyStyle(14, color: AppColors.textDim)),
                ],
                const SizedBox(height: 22),
                FilledButton.icon(
                  onPressed: _checking ? null : _authenticate,
                  icon: Icon(
                    PlatformEnv.isIOS
                        ? Icons.face_rounded
                        : Icons.fingerprint_rounded,
                    size: 22,
                  ),
                  label: Text(_checking
                      ? 'Verifying...'
                      : (PlatformEnv.isIOS
                          ? 'Unlock with Face ID'
                          : 'Unlock with Biometrics')),
                ),
                if (_status != null) ...[
                  const SizedBox(height: 14),
                  Text(_status!,
                      textAlign: TextAlign.center,
                      style: bodyStyle(13, color: _lightPurple)),
                ],
                const SizedBox(height: 12),
                TextButton(
                  onPressed: widget.onUsePassword,
                  child: const Text('Sign in with password instead'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class LoggingInScreen extends StatefulWidget {
  const LoggingInScreen({super.key});

  @override
  State<LoggingInScreen> createState() => _LoggingInScreenState();
}

class _LoggingInScreenState extends State<LoggingInScreen>
    with SingleTickerProviderStateMixin {
  static const Color _primaryPurple = Color(0xFF8A2BE2);
  static const Color _lightPurple = Color(0xFFB19CD9);

  late final AnimationController _pulse = AnimationController(
    duration: const Duration(milliseconds: 1500),
    vsync: this,
  )..repeat(reverse: true);

  late final Animation<double> _glow = Tween<double>(begin: 1, end: 1.5)
      .animate(CurvedAnimation(parent: _pulse, curve: Curves.easeInOut));

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final user = Api.instance.username.trim();

    return Scaffold(
      backgroundColor: Colors.black,
      body: Column(
        children: [
          Container(
            height: 36,
            color: Colors.black,
            child: Row(
              children: [
                Expanded(
                  child: DragToMoveArea(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 14),
                      child: Row(
                        children: [
                          Image.asset(
                            AppConfig.logoAsset,
                            width: 18,
                            height: 18,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.play_circle_fill_rounded,
                              size: 18,
                              color: AppColors.primary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(AppConfig.appName, style: bodyStyle(12.5)),
                        ],
                      ),
                    ),
                  ),
                ),
                const WindowButtons(height: 36),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedBuilder(
                    animation: _glow,
                    builder: (context, child) => Container(
                      width: 120,
                      height: 120,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: _primaryPurple.withValues(
                                alpha: 0.5 * _glow.value),
                            blurRadius: 30 * _glow.value,
                            spreadRadius: 5 * _glow.value,
                          ),
                        ],
                      ),
                      child: child,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(60),
                      child: Image.asset(
                        AppConfig.logoAsset,
                        width: 120,
                        height: 120,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  const SizedBox(height: 40),
                  const Text(
                    'Logging in...',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 1.0,
                    ),
                  ),
                  if (user.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      user,
                      style: TextStyle(
                        color: Colors.grey[400],
                        fontSize: 14,
                      ),
                    ),
                  ],
                  const SizedBox(height: 28),
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _lightPurple,
                    ),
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
