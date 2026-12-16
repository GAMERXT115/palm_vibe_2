import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../api.dart';
import '../widgets.dart';

double _glitchImpulse(double t) {
  final v = math.sin(t * 2 * math.pi * 7) * math.sin(t * 2 * math.pi * 13);
  return v > 0.58 ? ((v - 0.58) / 0.42) : 0.0;
}

class _DynamicFadedBorderPainter extends CustomPainter {
  const _DynamicFadedBorderPainter(
      {required this.topA,
      required this.topB,
      required this.mid,
      required this.pulse,
      this.glitch = 0.0});
  final Color topA, topB, mid;
  final double pulse, glitch;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect.deflate(0.6), const Radius.circular(22)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color.lerp(topA, topB, pulse)!.withAlpha(glitch > 0.2 ? 255 : 195),
            mid.withAlpha(85),
            Colors.transparent,
          ],
          stops: const [0.0, 0.65, 1.0],
        ).createShader(rect),
    );
    if (glitch > 0.08) {
      final tear = Paint();
      for (int i = 0; i < 4; i++) {
        tear.color = (i.isEven ? topB : topA).withAlpha((135 * glitch).toInt());
        canvas.drawRect(
            Rect.fromLTWH(
                6 + (i.isEven ? 1 : -1) * glitch * 10,
                size.height * (((pulse * 23 + i * 0.27) % 0.85) + 0.05),
                size.width - 12,
                3.0),
            tear);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DynamicFadedBorderPainter old) =>
      old.pulse != pulse || old.glitch != glitch || old.topA != topA;
}

class _DynamicRingPainter extends CustomPainter {
  const _DynamicRingPainter(
      {required this.type,
      required this.colors,
      required this.tickColor,
      required this.tickCount,
      required this.glitch});
  final String type;
  final List<Color> colors;
  final Color tickColor;
  final int tickCount;
  final double glitch;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 2.5;
    final rect = Rect.fromCircle(center: c, radius: r);

    if (type == 'segmented_glitch') {
      final c1 = colors.isNotEmpty ? colors.first : const Color(0xFFFCE300);
      final c2 = colors.length > 1 ? colors[1] : const Color(0xFF00F0FF);
      final p1 = Paint()
        ..color = c1
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2;
      final p2 = Paint()
        ..color = c2
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2;
      for (int i = 0; i < 6; i++) {
        final st = i * (math.pi / 3);
        canvas.drawArc(rect, st, math.pi * 0.19, false, p1);
        canvas.drawArc(
            rect.deflate(2.5), st + math.pi * 0.22, math.pi * 0.09, false, p2);
      }
      if (glitch > 0.1) {
        canvas.drawCircle(
            c.translate(glitch * 3.5, -glitch * 1.5),
            r,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5
              ..color = c2.withAlpha(190));
      }
      return;
    }

    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2
        ..shader = SweepGradient(colors: colors).createShader(rect),
    );

    if (type == 'sweep_ticks') {
      final tick = Paint()
        ..color = tickColor
        ..strokeWidth = 2.4;
      final n = math.max(4, tickCount);
      for (int i = 0; i < n; i++) {
        final a = i * (2 * math.pi / n);
        canvas.drawLine(
            Offset(
                c.dx + (r - 3.2) * math.cos(a), c.dy + (r - 3.2) * math.sin(a)),
            Offset(
                c.dx + (r + 1.5) * math.cos(a), c.dy + (r + 1.5) * math.sin(a)),
            tick);
      }
    } else if (type == 'sweep_dots') {
      final dot = Paint()..color = tickColor;
      for (int i = 0; i < 4; i++) {
        final a = i * math.pi / 2;
        canvas.drawCircle(
            Offset(c.dx + r * math.cos(a), c.dy + r * math.sin(a)), 2.0, dot);
      }
    } else if (type == 'spider_web') {
      final silk = Paint()
        ..color = Colors.white.withAlpha(210)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.25
        ..strokeCap = StrokeCap.round;
      for (int i = 0; i < 12; i++) {
        final a1 = (i * 2 * math.pi) / 12,
            a2 = ((i + 1) * 2 * math.pi) / 12,
            mid = (a1 + a2) / 2;
        canvas.drawLine(
            Offset(c.dx + (r - 5.5) * math.cos(a1),
                c.dy + (r - 5.5) * math.sin(a1)),
            Offset(c.dx + (r + 2.4) * math.cos(a1),
                c.dy + (r + 2.4) * math.sin(a1)),
            silk);
        for (final rr in [r - 3.4, r - 0.6]) {
          final p1 = Offset(c.dx + rr * math.cos(a1), c.dy + rr * math.sin(a1));
          final p2 = Offset(c.dx + rr * math.cos(a2), c.dy + rr * math.sin(a2));
          final dip = Offset(c.dx + (rr - 1.6) * math.cos(mid),
              c.dy + (rr - 1.6) * math.sin(mid));
          canvas.drawPath(
              Path()
                ..moveTo(p1.dx, p1.dy)
                ..quadraticBezierTo(dip.dx, dip.dy, p2.dx, p2.dy),
              silk);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DynamicRingPainter old) =>
      old.glitch != glitch || old.type != type;
}

class _CardScenePainter extends CustomPainter {
  const _CardScenePainter(
      {required this.effect,
      required this.t,
      required this.wave,
      required this.glitch});
  final String effect;
  final double t, wave, glitch;

  @override
  void paint(Canvas canvas, Size size) {
    if (effect == 'camo_smoke') {
      final patchDark = Paint()..color = const Color(0xFF172113).withAlpha(140);
      final patchMoss = Paint()..color = const Color(0xFF4A5D34).withAlpha(95);
      canvas.drawOval(Rect.fromLTWH(size.width * 0.45, 8, 95, 42), patchDark);
      canvas.drawOval(Rect.fromLTWH(size.width * 0.62, 36, 110, 46), patchMoss);
      canvas.drawOval(Rect.fromLTWH(16, size.height * 0.38, 84, 34), patchDark);
      final stripe = Paint()..color = const Color(0xFF090B08).withAlpha(155);
      for (int i = 0; i < 5; i++) {
        final sx = size.width * (0.28 + i * 0.16);
        canvas.drawPath(
            Path()
              ..moveTo(sx, 0)
              ..lineTo(sx + 14, 0)
              ..lineTo(sx - 26, size.height * 0.72)
              ..lineTo(sx - 40, size.height * 0.72)
              ..close(),
            stripe);
      }
      for (int i = 0; i < 6; i++) {
        final p = (t + i * 0.17) % 1.0;
        final cx = size.width * (0.15 + ((i * 29) % 75) / 100.0) +
            math.sin(p * 2 * math.pi) * 14;
        final cy = size.height * (0.75 - p * 0.55);
        canvas.drawCircle(
            Offset(cx, cy),
            24 + (i % 3) * 10.0,
            Paint()
              ..color = const Color(0xFFC8D1C2).withAlpha(
                  (52 * math.sin(p * math.pi).clamp(0.0, 1.0)).toInt())
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14));
      }
    } else if (effect == 'cyber_circuits') {
      final trace = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..color = const Color(0xFF00F0FF).withAlpha(glitch > 0.2 ? 75 : 34);
      final node = Paint()
        ..color = const Color(0xFFFCE300).withAlpha(glitch > 0.2 ? 110 : 48);
      final w = size.width;
      canvas.drawPath(
          Path()
            ..moveTo(w - 140, 8)
            ..lineTo(w - 92, 8)
            ..lineTo(w - 76, 24)
            ..lineTo(w - 18, 24),
          trace);
      canvas.drawPath(
          Path()
            ..moveTo(w - 115, 38)
            ..lineTo(w - 64, 38)
            ..lineTo(w - 50, 52)
            ..lineTo(w - 14, 52),
          trace);
      for (final pt in [Offset(w - 140, 8), Offset(w - 115, 38)]) {
        canvas.drawCircle(pt, 2.2, node);
      }
    } else if (effect == 'moonlit_wolves') {
      final moon = Offset(size.width - 58, 38);
      canvas.drawCircle(
          moon,
          54,
          Paint()
            ..shader = RadialGradient(colors: [
              const Color(0xFFDCEBFF).withAlpha((70 + 25 * wave).toInt()),
              const Color(0xFF2B5288).withAlpha(32),
              Colors.transparent
            ]).createShader(Rect.fromCircle(center: moon, radius: 54)));
      canvas.drawCircle(
          moon, 19, Paint()..color = const Color(0xFFEAF4FF).withAlpha(58));
    } else if (effect == 'vice_city') {
      final sunC = Offset(size.width - 54, 44);
      canvas.drawCircle(
          sunC,
          34,
          Paint()
            ..shader = const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Color(0xFFFFD54F), Color(0xFFFF2E93)])
                .createShader(Rect.fromCircle(center: sunC, radius: 34)));
      final cut = Paint()..color = const Color(0xFF280938).withAlpha(200);
      for (int i = 0; i < 4; i++) {
        canvas.drawRect(
            Rect.fromLTWH(
                sunC.dx - 36, sunC.dy + 4 + i * 7.5, 72, 2.5 + i * 0.6),
            cut);
      }
    } else if (effect == 'claw_slashes') {
      final glow = Paint()
        ..color = const Color(0xFFFFD600).withAlpha((55 + 45 * wave).toInt())
        ..strokeWidth = 5.0
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5);
      final slash = Paint()
        ..color = const Color(0xFFFFF59D).withAlpha((130 + 60 * wave).toInt())
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round;
      for (int i = 0; i < 3; i++) {
        final ox = size.width - 92 + i * 16.0;
        final p1 = Offset(ox, 12);
        final p2 = Offset(ox - 28, 76);
        canvas.drawLine(p1, p2, glow);
        canvas.drawLine(p1, p2, slash);
      }
    } else if (effect == 'vought_stars') {
      final starPaint = Paint()
        ..color = const Color(0xFFFFD700).withAlpha((70 + 55 * wave).toInt());
      for (int i = 0; i < 5; i++) {
        final cx = size.width - 125 + i * 24.0;
        final cy = 22.0 + (i.isEven ? 0.0 : 16.0);
        final path = Path();
        for (int k = 0; k < 10; k++) {
          final r = k.isEven ? 6.5 : 2.8;
          final a = -math.pi / 2 + k * math.pi / 5;
          final pt = Offset(cx + r * math.cos(a), cy + r * math.sin(a));
          if (k == 0) {
            path.moveTo(pt.dx, pt.dy);
          } else {
            path.lineTo(pt.dx, pt.dy);
          }
        }
        path.close();
        canvas.drawPath(path, starPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CardScenePainter old) =>
      old.t != t || old.wave != wave || old.glitch != glitch;
}

class _UnderlayEffectPainter extends CustomPainter {
  const _UnderlayEffectPainter(
      {required this.effect,
      required this.primary,
      required this.accent,
      required this.t,
      required this.glitch});
  final String effect;
  final Color primary, accent;
  final double t, glitch;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint();
    if (effect == 'biohazard_spores') {
      for (int i = 0; i < 22; i++) {
        final fx = ((i * 67 + 13) % 100) / 100.0;
        final fy = 1.0 -
            ((((i * 37 + 7) % 100) / 100.0 + t * (0.2 + (i % 3) * 0.1)) % 1.0);
        final pulse = 0.4 + 0.6 * (0.5 + 0.5 * math.sin((t * 2 * math.pi) + i));
        p.color = (i % 3 == 0 ? Colors.white : primary)
            .withAlpha((110 * pulse * (1.0 - fy)).toInt().clamp(0, 255));
        canvas.drawCircle(
            Offset(fx * size.width, fy * size.height), i.isEven ? 1.8 : 1.2, p);
      }
      final scanY = size.height * (0.15 + 0.8 * t);
      canvas.drawRect(
          Rect.fromLTWH(0, scanY - 12, size.width, 24),
          Paint()
            ..shader = LinearGradient(colors: [
              Colors.transparent,
              primary.withAlpha(65),
              Colors.transparent
            ]).createShader(Rect.fromLTWH(0, scanY - 12, size.width, 24)));
    } else if (effect == 'glitch_rain') {
      final streak = Paint()..strokeWidth = 2.0;
      for (int i = 0; i < 24; i++) {
        final fx = ((i * 53 + 11) % 100) / 100.0;
        final fy =
            (((i * 37 + 7) % 100) / 100.0 + t * (1.6 + (i % 5) * 0.55)) % 1.0;
        final y = size.height * (0.14 + 0.86 * fy);
        streak.color = (i % 3 == 0 ? primary : accent)
            .withAlpha((155 * math.sin(fy * math.pi).clamp(0.0, 1.0)).toInt());
        canvas.drawLine(Offset(fx * size.width, y - 16),
            Offset(fx * size.width, y), streak);
      }
    } else if (effect == 'rose_petals') {
      for (int i = 0; i < 20; i++) {
        final fx = (((i * 71 + 17) % 100) / 100.0 +
                math.sin(t * 2 * math.pi + i) * 0.04) %
            1.0;
        final fy =
            (((i * 43 + 11) % 100) / 100.0 + t * (0.22 + (i % 3) * 0.08)) % 1.0;
        final fade = math.sin(fy * math.pi).clamp(0.0, 1.0);
        if (i % 3 == 0) {
          p.color = primary.withAlpha((125 * fade).toInt());
          canvas.drawCircle(
              Offset(fx * size.width, size.height * (0.16 + 0.84 * fy)),
              1.4,
              p);
        } else {
          p.color = accent.withAlpha((135 * fade).toInt());
          canvas.save();
          canvas.translate(fx * size.width, size.height * (0.16 + 0.84 * fy));
          canvas.rotate(t * 2 * math.pi + i);
          canvas.drawOval(const Rect.fromLTWH(-3, -1.8, 6, 3.6), p);
          canvas.restore();
        }
      }
    } else if (effect == 'vice_grid') {
      final grid = Paint()
        ..color = primary.withAlpha(32)
        ..strokeWidth = 0.9;
      final horizonY = size.height * 0.45;
      for (int i = 0; i < 6; i++) {
        final prog = ((i / 6.0) + t * 0.5) % 1.0;
        final y = horizonY + (size.height - horizonY) * (prog * prog);
        canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
      }
      for (int i = -4; i <= 4; i++) {
        canvas.drawLine(Offset(size.width / 2 + i * 18, horizonY),
            Offset(size.width / 2 + i * 75, size.height), grid);
      }
    } else if (effect == 'camo_smoke_underlay') {
      for (int i = 0; i < 10; i++) {
        final prog = (t + i * 0.1) % 1.0;
        final cx = size.width * (((i * 47 + 13) % 90 + 5) / 100.0) +
            math.sin(prog * 2 * math.pi + i) * 18;
        final cy = size.height * (0.98 - prog * 0.78);
        canvas.drawCircle(
            Offset(cx, cy),
            34 + (i % 4) * 12.0,
            Paint()
              ..color = accent.withAlpha(
                  (55 * math.sin(prog * math.pi).clamp(0.0, 1.0)).toInt())
              ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 18));
      }
    } else if (effect == 'spider_web_underlay' || effect == 'shadow_eyes') {
      for (int i = 0; i < 18; i++) {
        final fx = ((i * 67 + 13) % 100) / 100.0;
        final fy = (((i * 41 + 9) % 100) / 100.0 + t * 0.25) % 1.0;
        p.color = (i.isEven ? primary : accent)
            .withAlpha((115 * math.sin(fy * math.pi).clamp(0.0, 1.0)).toInt());
        canvas.drawCircle(
            Offset(fx * size.width, size.height * (0.16 + 0.84 * fy)), 1.5, p);
      }
    } else if (effect == 'ember_sparks') {
      for (int i = 0; i < 24; i++) {
        final fx = (((i * 61 + 17) % 100) / 100.0 +
                math.sin(t * 2 * math.pi * 2 + i) * 0.03) %
            1.0;
        final fy = 1.0 -
            ((((i * 31 + 11) % 100) / 100.0 + t * (0.45 + (i % 4) * 0.14)) %
                1.0);
        final fade = math.sin(fy * math.pi).clamp(0.0, 1.0);
        p.color = (i.isEven ? accent : primary).withAlpha((165 * fade).toInt());
        canvas.drawCircle(
            Offset(fx * size.width, size.height * (0.15 + 0.85 * fy)),
            i % 3 == 0 ? 2.1 : 1.4,
            p);
      }
    } else if (effect == 'laser_beams') {
      final beamGlow = Paint()
        ..color = const Color(0xFFFF1744).withAlpha(65)
        ..strokeWidth = 6.0
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6);
      final beamCore = Paint()
        ..color = const Color(0xFFFF8A80).withAlpha(135)
        ..strokeWidth = 1.6;
      final shift = (t * size.width * 1.4) % (size.width * 1.4);
      final p1 = Offset(shift - 60, size.height * 0.18);
      final p2 = Offset(shift + 90, size.height);
      canvas.drawLine(p1, p2, beamGlow);
      canvas.drawLine(p1, p2, beamCore);
    }
  }

  @override
  bool shouldRepaint(covariant _UnderlayEffectPainter old) =>
      old.t != t || old.effect != effect;
}

class ProfileCustomCache extends ChangeNotifier {
  ProfileCustomCache._();
  static final ProfileCustomCache instance = ProfileCustomCache._();

  final Map<String, ({String packId, String ringId, String badge, DateTime at})>
      _cache = {};
  final Set<String> _inflight = {};

  ({String packId, String ringId, String badge})? get(String username) {
    final k = username.trim().toLowerCase();
    if (k.isEmpty) return null;
    final hit = _cache[k];
    if (hit == null || DateTime.now().difference(hit.at).inSeconds > 45) {
      _fetch(username.trim(), k);
    }
    return hit == null
        ? null
        : (packId: hit.packId, ringId: hit.ringId, badge: hit.badge);
  }

  void notifyChanged() => notifyListeners();

  void updateLocal(String username, String packId, String ringId,
      [String? badge]) {
    final k = username.trim().toLowerCase();
    if (k.isEmpty) return;
    final prevBadge = _cache[k]?.badge ?? 'Member';
    _cache[k] = (
      packId: packId,
      ringId: ringId,
      badge: badge ?? prevBadge,
      at: DateTime.now()
    );
    notifyListeners();
  }

  Future<void> _fetch(String raw, String k) async {
    if (!_inflight.add(k)) return;
    try {
      final res = await http
          .get(Api.instance.uri('/api/profile/${Uri.encodeComponent(raw)}'),
              headers: Api.instance.headers)
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final j = jsonDecode(utf8.decode(res.bodyBytes));
        if (j is Map && j['profile'] is Map) {
          final p = j['profile'] as Map;
          _cache[k] = (
            packId: '${p['packId'] ?? 'default'}',
            ringId: '${p['ringId'] ?? 'violet'}',
            badge: '${p['badge'] ?? 'Member'}',
            at: DateTime.now()
          );
          notifyListeners();
        }
      }
    } catch (_) {
    } finally {
      _inflight.remove(k);
    }
  }
}

Color ringColorForId(String id) {
  for (final r in ProfilePackRegistry.defaultRingColors) {
    if (r.id == id) return r.color;
  }
  return switch (id) {
    'crimson' => const Color(0xFFFF1744),
    'cyan' => const Color(0xFF00E5FF),
    'emerald' => const Color(0xFF00E676),
    'gold' => const Color(0xFFFFCA28),
    'sunset' => const Color(0xFFFF6D00),
    'royal' => const Color(0xFF448AFF),
    'rose' => const Color(0xFFFF4081),
    'teal' => const Color(0xFF1DE9B6),
    'obsidian' => const Color(0xFFB0BEC5),
    'anim_prism' => const Color(0xFF00E5FF),
    'anim_pulse' => const Color(0xFFFF1744),
    _ => const Color(0xFFE040FB),
  };
}

class ThemedAvatar extends StatefulWidget {
  const ThemedAvatar(
      {super.key,
      required this.username,
      required this.size,
      required this.child,
      this.showBadge = true});
  final String username;
  final double size;
  final Widget child;
  final bool showBadge;
  @override
  State<ThemedAvatar> createState() => _ThemedAvatarState();
}

class _ThemedAvatarState extends State<ThemedAvatar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl =
      AnimationController(vsync: this, duration: const Duration(seconds: 4))
        ..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(
          [ProfileCustomCache.instance, ProfilePackRegistry.notifier]),
      builder: (context, _) {
        final c = ProfileCustomCache.instance.get(widget.username);
        if (c == null) return widget.child;
        final pack = ProfilePackRegistry.byId(c.packId);
        if (pack != null) {
          final innerSize = math.max(12.0, widget.size - 6.0);
          final innerAvatar = SizedBox.square(
              dimension: innerSize, child: ClipOval(child: widget.child));
          return AnimatedBuilder(
              animation: _ctrl,
              builder: (_, __) => pack.avatarFrameBuilder(
                  context, innerAvatar, innerSize / 2, _ctrl.value,
                  showBadge: widget.showBadge));
        }
        final isAnim = c.ringId.startsWith('anim_');
        final col = ringColorForId(c.ringId);
        if (!isAnim) {
          return Container(
              width: widget.size,
              height: widget.size,
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: col, width: 2)),
              child: ClipOval(child: widget.child));
        }
        return AnimatedBuilder(
          animation: _ctrl,
          builder: (_, __) {
            final t = _ctrl.value;
            final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
            return Transform.rotate(
              angle: c.ringId == 'anim_prism' ? t * 2 * math.pi : 0.0,
              child: Container(
                width: widget.size,
                height: widget.size,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: c.ringId == 'anim_prism'
                      ? const SweepGradient(colors: [
                          Color(0xFFE040FB),
                          Color(0xFF00E5FF),
                          Color(0xFFFFCA28),
                          Color(0xFFE040FB)
                        ])
                      : LinearGradient(colors: [
                          Color.lerp(const Color(0xFFFF1744),
                              const Color(0xFFFFCA28), wave)!,
                          const Color(0xFFE040FB)
                        ]),
                ),
                child: Transform.rotate(
                    angle: c.ringId == 'anim_prism' ? -t * 2 * math.pi : 0.0,
                    child: ClipOval(child: widget.child)),
              ),
            );
          },
        );
      },
    );
  }
}

class PackUnlockTarget {
  final String key, label, searchQuery;
  final bool isTv;
  final List<String> matches;
  const PackUnlockTarget(
      {required this.key,
      required this.label,
      required this.searchQuery,
      required this.isTv,
      required this.matches});
}

class PackUnlockRule {
  final String type, header, title, description, detailProgressText;
  final List<Color> cardBg;
  final Color edgeColor, labelColor, buttonColor, buttonTextColor;
  final List<PackUnlockTarget> targets;
  const PackUnlockRule({
    required this.type,
    required this.header,
    required this.title,
    required this.description,
    required this.detailProgressText,
    required this.cardBg,
    required this.edgeColor,
    required this.labelColor,
    required this.buttonColor,
    required this.buttonTextColor,
    required this.targets,
  });
}

class PackUnlockStore extends ChangeNotifier {
  PackUnlockStore._();
  static final PackUnlockStore instance = PackUnlockStore._();

  final Map<String, Set<String>> _unlocked = {};
  final Map<String, Map<String, Set<String>>> _seriesEpisodes = {};
  final Map<String, Map<String, int>> _seriesTotals = {};
  final Map<String, Map<String, Set<String>>> _targetKeys = {};

  String _userKey(String username) => username.trim().toLowerCase();

  bool isLocked(String packId, String username) {
    if (packId.isEmpty || packId == 'default') return false;
    final pack = ProfilePackRegistry.byId(packId);
    final requiresUnlock = pack != null
        ? pack.unlockRule != null
        : const {
            'resident_evil',
            'cyberpunk',
            'spiderman',
            'godfather',
            'deadpool_wolverine',
            'the_boys',
          }.contains(packId);
    if (!requiresUnlock) return false;
    final u = _userKey(username);
    if (u.isEmpty) return true;
    return !(_unlocked[u]?.contains(packId) ?? false);
  }

  Set<String> completedTargets(String username, String packId) =>
      Set<String>.unmodifiable(
          _targetKeys[_userKey(username)]?[packId] ?? const <String>{});

  int targetCompletedCount(String username, String packId) =>
      _targetKeys[_userKey(username)]?[packId]?.length ?? 0;

  Future<bool> recordTargetCompletion(String username, String packId,
      String targetKey, int totalTargets) async {
    final u = _userKey(username);
    if (u.isEmpty || packId.isEmpty || targetKey.isEmpty) return false;
    final byPack = _targetKeys.putIfAbsent(u, () => <String, Set<String>>{});
    final set = byPack.putIfAbsent(packId, () => <String>{});
    if (set.add(targetKey)) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(
            'palmvibe_pack_targets_${u}_$packId', set.toList());
      } catch (_) {}
      notifyListeners();
    }
    return set.length >= math.max(1, totalTargets)
        ? await unlock(username, packId)
        : false;
  }

  Set<String> completedSeriesEpisodes(String username, String packId) =>
      Set<String>.unmodifiable(
          _seriesEpisodes[_userKey(username)]?[packId] ?? const <String>{});

  int seriesCompletedCount(String username, String packId) =>
      _seriesEpisodes[_userKey(username)]?[packId]?.length ?? 0;

  int seriesTotalCount(String username, String packId) =>
      _seriesTotals[_userKey(username)]?[packId] ?? 0;

  void setSeriesTotal(String username, String packId, int total) {
    final u = _userKey(username);
    if (u.isEmpty || packId.isEmpty || total <= 0) return;
    final byPack = _seriesTotals.putIfAbsent(u, () => <String, int>{});
    if (byPack[packId] != total) {
      byPack[packId] = total;
      if ((_seriesEpisodes[u]?[packId]?.length ?? 0) >= total) {
        unlock(username, packId);
      } else {
        notifyListeners();
      }
    }
  }

  Future<bool> recordSeriesEpisode(
      String username, String packId, String episodePath,
      {int totalEpisodes = 0}) async {
    final u = _userKey(username);
    final ep = episodePath.replaceAll('\\', '/').trim().toLowerCase();
    if (u.isEmpty || packId.isEmpty || ep.isEmpty) return false;
    final byPack =
        _seriesEpisodes.putIfAbsent(u, () => <String, Set<String>>{});
    final eps = byPack.putIfAbsent(packId, () => <String>{});
    if (eps.add(ep)) {
      if (totalEpisodes > 0) {
        _seriesTotals.putIfAbsent(u, () => <String, int>{})[packId] =
            totalEpisodes;
      }
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(
            'palmvibe_pack_eps_${u}_$packId', eps.toList());
      } catch (_) {}
      notifyListeners();
    }
    final target = _seriesTotals[u]?[packId] ?? totalEpisodes;
    return (target > 0 && eps.length >= target)
        ? await unlock(username, packId)
        : false;
  }

  // Legacy wrappers so existing callers keep working
  Set<String> completedGodfatherMovies(String username) =>
      completedTargets(username, 'godfather');
  int godfatherCompletedCount(String username) =>
      targetCompletedCount(username, 'godfather');
  Future<bool> recordGodfatherMovie(String username, String movieKey) =>
      recordTargetCompletion(username, 'godfather', movieKey, 3);

  static String? canonicalGodfatherKey(String rawTitleOrPath) {
    final s = rawTitleOrPath.replaceAll('\\', '/').toLowerCase();
    if (s.contains('part iii') ||
        s.contains('part 3') ||
        s.contains('godfather 3') ||
        s.contains('1990')) {
      return s.contains('godfather') ? 'gf3' : null;
    }
    if (s.contains('part ii') ||
        s.contains('part 2') ||
        s.contains('godfather 2') ||
        s.contains('1974')) {
      return s.contains('godfather') ? 'gf2' : null;
    }
    if (s.contains('the godfather') ||
        s.contains('godfather 1972') ||
        s.contains('godfather 1')) {
      return 'gf1';
    }
    return null;
  }

  Set<String> completedCyberpunkEpisodes(String username) =>
      completedSeriesEpisodes(username, 'cyberpunk');
  int cyberpunkCompletedCount(String username) =>
      seriesCompletedCount(username, 'cyberpunk');
  int cyberpunkTotalCount(String username) =>
      seriesTotalCount(username, 'cyberpunk');
  void setCyberpunkTotal(String username, int total) =>
      setSeriesTotal(username, 'cyberpunk', total);
  Future<bool> recordCyberpunkEpisode(String username, String episodePath,
          {int totalEpisodes = 0}) =>
      recordSeriesEpisode(username, 'cyberpunk', episodePath,
          totalEpisodes: totalEpisodes);

  int boysCompletedCount(String username) =>
      seriesCompletedCount(username, 'the_boys');
  int boysTotalCount(String username) => seriesTotalCount(username, 'the_boys');
  void setBoysTotal(String username, int total) =>
      setSeriesTotal(username, 'the_boys', total);
  Future<bool> recordBoysEpisode(String username, String episodePath,
          {int totalEpisodes = 0}) =>
      recordSeriesEpisode(username, 'the_boys', episodePath,
          totalEpisodes: totalEpisodes);

  static String? matchTargetKey(PackUnlockRule rule, String rawTitleOrPath) {
    final norm = rawTitleOrPath.replaceAll('\\', '/').trim().toLowerCase();
    // Longer phrases first so "part iii" matches before "part ii" or "the godfather"
    final ordered = <({String key, String m})>[
      for (final tg in rule.targets)
        for (final m in tg.matches) (key: tg.key, m: m),
    ]..sort((a, b) => b.m.length.compareTo(a.m.length));
    for (final entry in ordered) {
      if (norm == entry.m || norm.contains(entry.m)) return entry.key;
    }
    return null;
  }

  Future<void> ensureLoaded(String username,
      {Iterable<String> completedTitles = const []}) async {
    final u = _userKey(username);
    if (u.isEmpty) return;
    // Pack rules come from the server, so have them before checking progress
    await ProfilePackRegistry.refreshFromServer();
    final set = _unlocked.putIfAbsent(u, () => <String>{});
    final epsMap =
        _seriesEpisodes.putIfAbsent(u, () => <String, Set<String>>{});
    final tgtMap = _targetKeys.putIfAbsent(u, () => <String, Set<String>>{});
    try {
      final prefs = await SharedPreferences.getInstance();
      set.addAll(prefs.getStringList('palmvibe_unlocked_packs_$u') ?? const []);
      // Carry over progress saved under the old keys
      void legacy(Map<String, Set<String>> into, String id, String key) {
        final saved = prefs.getStringList(key);
        if (saved != null && saved.isNotEmpty) {
          into.putIfAbsent(id, () => <String>{}).addAll(saved);
        }
      }

      legacy(epsMap, 'cyberpunk', 'palmvibe_cp_eps_$u');
      legacy(epsMap, 'the_boys', 'palmvibe_boys_eps_$u');
      legacy(tgtMap, 'godfather', 'palmvibe_gf_movies_$u');
      for (final p in ProfilePackRegistry.packs) {
        legacy(epsMap, p.id, 'palmvibe_pack_eps_${u}_${p.id}');
        legacy(tgtMap, p.id, 'palmvibe_pack_targets_${u}_${p.id}');
      }
    } catch (_) {}
    for (final t in completedTitles) {
      final norm = t.trim().toLowerCase();
      for (final p in ProfilePackRegistry.packs) {
        final r = p.unlockRule;
        if (r == null || p.id == 'godfather') continue;
        if (r.targets.length > 1) {
          final hitKey = matchTargetKey(r, norm);
          if (hitKey != null) {
            tgtMap.putIfAbsent(p.id, () => <String>{}).add(hitKey);
          }
        } else if (r.targets.any((tg) => tg.matches.contains(norm))) {
          set.add(p.id);
        }
      }
      // Built-in titles, so unlocks work even before the server packs load
      if (norm == 'resident evil 2026') set.add('resident_evil');
      if (norm.contains('spider-man brand new day 2026') ||
          norm.contains('spiderman brand new day 2026')) {
        set.add('spiderman');
      }
      if (norm == 'cyberpunk edgerunners' || norm == 'cyberpunk: edgerunners') {
        set.add('cyberpunk');
      }
      final gfKey = canonicalGodfatherKey(norm);
      if (gfKey != null) {
        tgtMap.putIfAbsent('godfather', () => <String>{}).add(gfKey);
      }
    }
    final gf = tgtMap['godfather'];
    if (gf != null && gf.isNotEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setStringList(
            'palmvibe_pack_targets_${u}_godfather', gf.toList());
      } catch (_) {}
      if (gf.length >= 3) set.add('godfather');
    }
    for (final p in ProfilePackRegistry.packs) {
      final r = p.unlockRule;
      if (r != null && p.id != 'godfather' && r.targets.length > 1) {
        final done = tgtMap[p.id] ?? const <String>{};
        if (done.isNotEmpty) {
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setStringList(
                'palmvibe_pack_targets_${u}_${p.id}', done.toList());
          } catch (_) {}
          if (done.length >= r.targets.length) set.add(p.id);
        }
      }
    }
    if (set.isNotEmpty || tgtMap.isNotEmpty) {
      await _persist(u, set);
      notifyListeners();
    }
  }

  Future<bool> unlock(String username, String packId) async {
    final u = _userKey(username);
    if (u.isEmpty) return false;
    final set = _unlocked.putIfAbsent(u, () => <String>{});
    if (!set.add(packId)) return false;
    await _persist(u, set);
    notifyListeners();
    return true;
  }

  Future<void> _persist(String u, Set<String> set) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('palmvibe_unlocked_packs_$u', set.toList());
    } catch (_) {}
  }
}

class ProfilePackDef {
  final String id, name, tagline;
  final Color primaryColor, accentColor;
  final List<String> badges;
  final Set<String> animatedBadges;
  final PackUnlockRule? unlockRule;
  final Widget Function(BuildContext context, double size) emblemBuilder;
  final Widget Function(
      BuildContext context, Widget avatar, double radius, double t,
      {bool showBadge}) avatarFrameBuilder;
  final Widget Function(BuildContext context, Widget child, double t,
      {bool hasBanner}) headerCardBuilder;
  final Widget Function(BuildContext context, double t)? panelUnderlayBuilder;
  final Widget Function(
          BuildContext context, bool unlocked, String progressText)?
      unlockRewardBuilder;
  final BoxDecoration Function(double t, bool open)? pillDecorationBuilder;

  const ProfilePackDef({
    required this.id,
    required this.name,
    required this.tagline,
    required this.primaryColor,
    required this.accentColor,
    required this.badges,
    this.animatedBadges = const {},
    this.unlockRule,
    required this.emblemBuilder,
    required this.avatarFrameBuilder,
    required this.headerCardBuilder,
    this.panelUnderlayBuilder,
    this.unlockRewardBuilder,
    this.pillDecorationBuilder,
  });
}

class ProfilePackRegistry {
  static final ChangeNotifier notifier = ChangeNotifier();
  static List<ProfilePackDef> packs = [];
  static List<String> defaultBadges = [];
  static Set<String> defaultAnimatedBadges = {};
  static List<({String id, String name, Color top, Color mid, Color accent})>
      defaultCardBackgrounds = [];
  static List<({String id, String name, Color color})> defaultRingColors = [];
  static List<({String id, String name, Color c1, Color c2})>
      defaultPanelUnderlays = [];
  static bool _loaded = false;
  static Future<void>? _inFlight;

  static ProfilePackDef? byId(String? id) {
    if (id == null || id == 'default') return null;
    for (final p in packs) {
      if (p.id == id) return p;
    }
    return null;
  }

  static ProfilePackDef? matchTitle(String normTitle, String normPath,
      {required bool isTv}) {
    for (final p in packs) {
      final r = p.unlockRule;
      if (r == null) continue;
      for (final tg in r.targets) {
        if (tg.isTv != isTv) continue;
        if (tg.matches.any((m) => normTitle == m || normPath.contains(m))) {
          return p;
        }
      }
    }
    return null;
  }

  // Callers that arrive during a fetch wait for that same fetch
  static Future<void> refreshFromServer({bool force = false}) {
    final running = _inFlight;
    if (running != null) return running;
    if (_loaded && !force) return Future<void>.value();
    return _inFlight = _fetchPacks().whenComplete(() {
      _inFlight = null;
    });
  }

  static Future<void> _fetchPacks() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (packs.isEmpty) {
        final cached = prefs.getString('palmvibe_profile_packs_json');
        if (cached != null && cached.isNotEmpty) _applyJson(cached);
      }
      final res = await http
          .get(Api.instance.uri('/api/profile-packs'),
              headers: Api.instance.headers)
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final body = utf8.decode(res.bodyBytes);
        if (_applyJson(body)) {
          await prefs.setString('palmvibe_profile_packs_json', body);
          _loaded = true;
        }
      }
    } catch (_) {}
  }

  static bool _applyJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return false;
      if (decoded['defaults'] is Map) {
        final d = Map<String, dynamic>.from(decoded['defaults'] as Map);
        defaultBadges = [
          for (final b in (d['badges'] as List? ?? const [])) '$b'
        ];
        defaultAnimatedBadges = {
          for (final b in (d['animatedBadges'] as List? ?? const [])) '$b'
        };
        defaultCardBackgrounds = [
          for (final item in (d['cardBackgrounds'] as List? ?? const []))
            if (item is Map)
              (
                id: '${item['id']}',
                name: '${item['name']}',
                top: _hex(item['top']),
                mid: _hex(item['mid']),
                accent: _hex(item['acc'])
              ),
        ];
        defaultRingColors = [
          for (final item in (d['ringColors'] as List? ?? const []))
            if (item is Map)
              (
                id: '${item['id']}',
                name: '${item['name']}',
                color: _hex(item['col'])
              ),
        ];
        defaultPanelUnderlays = [
          for (final item in (d['panelUnderlays'] as List? ?? const []))
            if (item is Map)
              (
                id: '${item['id']}',
                name: '${item['name']}',
                c1: _hex(item['c1'], Colors.transparent),
                c2: _hex(item['c2'], Colors.transparent)
              ),
        ];
      }
      if (decoded['packs'] is List) {
        final parsed = <ProfilePackDef>[];
        for (final item in decoded['packs'] as List) {
          if (item is Map) {
            parsed.add(_fromServerJson(Map<String, dynamic>.from(item)));
          }
        }
        if (parsed.isNotEmpty) {
          packs = parsed;
          // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
          notifier.notifyListeners();
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  static Color _hex(Object? v, [Color fallback = const Color(0xFFE040FB)]) {
    final s = '$v'.replaceAll('#', '').trim();
    if (s.length == 6) {
      return Color(int.tryParse('FF$s', radix: 16) ?? fallback.toARGB32());
    }
    if (s.length == 8) {
      return Color(int.tryParse(s, radix: 16) ?? fallback.toARGB32());
    }
    return fallback;
  }

  static List<Color> _hexList(Object? v, List<Color> fallback) =>
      (v is List && v.isNotEmpty)
          ? [for (final c in v) _hex(c, fallback.first)]
          : fallback;

  static PackUnlockRule? _parseRule(Object? raw, Color primary) {
    if (raw is! Map) return null;
    final r = Map<String, dynamic>.from(raw);
    final targets = <PackUnlockTarget>[
      for (final t in (r['targets'] as List? ?? const []))
        if (t is Map)
          PackUnlockTarget(
            key: '${t['key'] ?? ''}',
            label: '${t['label'] ?? ''}',
            searchQuery: '${t['searchQuery'] ?? ''}',
            isTv: '${t['mediaType'] ?? ''}' == 'tv',
            matches: [
              for (final m in (t['matches'] as List? ?? const []))
                '$m'.trim().toLowerCase()
            ],
          ),
    ];
    return PackUnlockRule(
      type: '${r['type'] ?? 'movie'}',
      header: '${r['header'] ?? ''}',
      title: '${r['title'] ?? ''}',
      description: '${r['description'] ?? ''}',
      detailProgressText: '${r['detailProgressText'] ?? 'Watch to unlock.'}',
      cardBg: _hexList(
          r['cardBg'], [primary.withAlpha(70), const Color(0xFF10131C)]),
      edgeColor: _hex(r['edgeColor'], primary),
      labelColor: _hex(r['labelColor'], primary),
      buttonColor: _hex(r['buttonColor'], primary),
      buttonTextColor: _hex(r['buttonTextColor'], Colors.white),
      targets: targets,
    );
  }

  static ProfilePackDef _fromServerJson(Map<String, dynamic> j) {
    final primary = _hex(j['primaryColor']);
    final accent = _hex(j['accentColor'], const Color(0xFF00E5FF));
    final badgeBg = _hex(j['badgeBg'], const Color(0xFF0D111A));
    final svg = '${j['emblemSvg'] ?? ''}';

    final ring = j['ring'] is Map
        ? Map<String, dynamic>.from(j['ring'] as Map)
        : const <String, dynamic>{};
    final ringType = '${ring['type'] ?? 'sweep'}';
    final ringColors = _hexList(ring['colors'], [primary, accent, primary]);
    final tickColor = _hex(ring['tickColor'] ?? ring['dotColor'], accent);
    final tickCount = (ring['tickCount'] as num?)?.toInt() ?? 8;
    final ringGlow = _hex(ring['glowColor'], primary);
    final ringSpeed = (ring['speed'] as num?)?.toDouble() ?? 1.0;

    final card = j['card'] is Map
        ? Map<String, dynamic>.from(j['card'] as Map)
        : const <String, dynamic>{};
    final cardTop = _hexList(
        card['gradientTop'], [primary.withAlpha(90), accent.withAlpha(90)]);
    final cardMid = _hex(card['gradientMid'], const Color(0xFF10131C));
    final borderTop = _hexList(card['borderTop'], [primary, accent]);
    final borderMid = _hex(card['borderMid'], primary);
    final tagBg = _hex(card['tagBg'], const Color(0xFF0A0D14));
    final tagBorder = _hex(card['tagBorder'], primary);
    final tagText = _hex(card['tagTextColor'], accent);
    final sceneEffect = '${card['sceneEffect'] ?? 'none'}';
    final headerTag = '${j['headerTag'] ?? j['name'] ?? ''}';
    final glitchTag = '${j['headerGlitchTag'] ?? ''}';

    final underlay = j['underlay'] is Map
        ? Map<String, dynamic>.from(j['underlay'] as Map)
        : const <String, dynamic>{};
    final underEffect = '${underlay['effect'] ?? 'none'}';
    final underMid = _hex(underlay['gradientMid'], cardMid);
    final underBot = _hex(underlay['gradientBottom'], const Color(0xFF07090F));

    final pill = j['pill'] is Map
        ? Map<String, dynamic>.from(j['pill'] as Map)
        : const <String, dynamic>{};
    final pillGrad = _hexList(pill['gradient'], [cardMid, badgeBg]);
    final pillBorder = _hexList(pill['borderColors'], [primary, accent]);
    final pillGlow = _hex(pill['glowColor'], primary);
    final rule = _parseRule(j['unlockRule'], primary);

    Widget buildEmblem(double size) => svg.isEmpty
        ? Icon(Icons.shield_rounded, size: size, color: primary)
        : SizedBox.square(
            dimension: size,
            child: SvgPicture.string(svg,
                width: size, height: size, fit: BoxFit.contain));

    return ProfilePackDef(
      id: '${j['id'] ?? ''}',
      name: '${j['name'] ?? ''}',
      tagline: '${j['tagline'] ?? ''}',
      primaryColor: primary,
      accentColor: accent,
      // An empty list from the server would crash the badge picker
      badges: (j['badges'] as List?)?.isNotEmpty == true
          ? [for (final b in j['badges'] as List) '$b']
          : const ['Member'],
      animatedBadges: {
        for (final b in (j['animatedBadges'] as List? ?? const [])) '$b'
      },
      unlockRule: rule,
      emblemBuilder: (_, size) => buildEmblem(size),
      avatarFrameBuilder: (_, avatar, radius, t, {bool showBadge = true}) {
        final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
        final g = ringType == 'segmented_glitch' ? _glitchImpulse(t) : 0.0;
        final outer = (radius + 6) * 2;
        return Transform.translate(
          offset: Offset(g * math.sin(t * 90) * 3.2, 0),
          child: SizedBox(
            width: outer,
            height: outer,
            child: Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: outer,
                  height: outer,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                          color: ringGlow.withAlpha((75 + 70 * wave).toInt()),
                          blurRadius: 12 + 5 * wave)
                    ],
                  ),
                ),
                Transform.rotate(
                  angle: t * 2 * math.pi * ringSpeed,
                  child: CustomPaint(
                    size: Size.square(outer),
                    painter: _DynamicRingPainter(
                        type: ringType,
                        colors: ringColors,
                        tickColor: tickColor,
                        tickCount: tickCount,
                        glitch: g),
                  ),
                ),
                avatar,
                if (showBadge)
                  Positioned(
                    right: -1,
                    bottom: -1,
                    child: Container(
                      padding: const EdgeInsets.all(2),
                      decoration:
                          BoxDecoration(color: badgeBg, shape: BoxShape.circle),
                      child: buildEmblem(18),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
      headerCardBuilder: (_, child, t, {bool hasBanner = false}) {
        final wave = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
        final g = sceneEffect == 'cyber_circuits' ? _glitchImpulse(t) : 0.0;
        final topCol =
            Color.lerp(cardTop.first, cardTop.last, g > 0 ? g : wave)!;
        final tagStr =
            (g > 0.25 && glitchTag.isNotEmpty) ? glitchTag : headerTag;
        return Transform.translate(
          offset: Offset(g * math.cos(t * 110) * 2.5, 0),
          child: CustomPaint(
            painter: _DynamicFadedBorderPainter(
                topA: borderTop.first,
                topB: borderTop.last,
                mid: borderMid,
                pulse: wave,
                glitch: g),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(22),
              child: Container(
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 22),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      topCol.withAlpha(hasBanner ? 115 : 215),
                      cardMid.withAlpha(hasBanner ? 74 : 140),
                      Colors.transparent
                    ],
                    stops: const [0.0, 0.64, 1.0],
                  ),
                ),
                child: Stack(
                  children: [
                    if (sceneEffect == 'umbrella_watermark')
                      Positioned(
                          right: -14,
                          top: -12,
                          child: Transform.rotate(
                              angle: t * 2 * math.pi,
                              child: Opacity(
                                  opacity: 0.14, child: buildEmblem(112))))
                    else if (sceneEffect != 'none')
                      Positioned.fill(
                          child: IgnorePointer(
                              child: CustomPaint(
                                  painter: _CardScenePainter(
                                      effect: sceneEffect,
                                      t: t,
                                      wave: wave,
                                      glitch: g)))),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (tagStr.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2.5),
                            decoration: BoxDecoration(
                              color: tagBg.withAlpha(hasBanner ? 105 : 195),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                  color: (g > 0.2 ? accent : tagBorder)
                                      .withAlpha(hasBanner ? 96 : 180)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                buildEmblem(11),
                                const SizedBox(width: 5),
                                Text(tagStr,
                                    style: bodyStyle(9,
                                            weight: FontWeight.w800,
                                            color: g > 0.25 ? primary : tagText)
                                        .copyWith(letterSpacing: 1.1)),
                              ],
                            ),
                          ),
                        child,
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
      panelUnderlayBuilder: (_, t) => CustomPaint(
        painter: _UnderlayEffectPainter(
            effect: underEffect,
            primary: primary,
            accent: accent,
            t: t,
            glitch: _glitchImpulse(t)),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                underMid.withAlpha(135),
                underBot.withAlpha(215)
              ],
              stops: const [0.0, 0.35, 1.0],
            ),
          ),
        ),
      ),
      unlockRewardBuilder: rule == null
          ? null
          : (_, unlocked, progressText) => Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  gradient: LinearGradient(colors: rule.cardBg),
                  border: Border.all(
                      color: unlocked
                          ? const Color(0xFF00E676)
                          : rule.edgeColor.withAlpha(185),
                      width: 1.3),
                  boxShadow: [
                    BoxShadow(
                        color: rule.edgeColor.withAlpha(65), blurRadius: 14)
                  ],
                ),
                child: Row(
                  children: [
                    buildEmblem(30),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(rule.header,
                                  style: bodyStyle(10,
                                          weight: FontWeight.w900,
                                          color: rule.labelColor)
                                      .copyWith(letterSpacing: 0.9)),
                              const Spacer(),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 7, vertical: 2),
                                decoration: BoxDecoration(
                                  color: unlocked
                                      ? const Color(0xFF00E676).withAlpha(45)
                                      : Colors.black54,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                      color: unlocked
                                          ? const Color(0xFF00E676)
                                          : rule.edgeColor.withAlpha(140)),
                                ),
                                child: Text(
                                  unlocked ? 'UNLOCKED' : 'LOCKED',
                                  style: bodyStyle(9.5,
                                      weight: FontWeight.w900,
                                      color: unlocked
                                          ? const Color(0xFF00E676)
                                          : rule.labelColor),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(rule.title,
                              style: bodyStyle(14,
                                  weight: FontWeight.w800,
                                  color: Colors.white)),
                          const SizedBox(height: 2),
                          Text(
                              unlocked
                                  ? 'Unlocked! Equip it in your Profile Editor.'
                                  : progressText,
                              style: bodyStyle(11.5, color: Colors.white70)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
      pillDecorationBuilder: (t, open) {
        final pulse = 0.5 + 0.5 * math.sin(t * 2 * math.pi);
        return BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          gradient: LinearGradient(colors: [
            pillGrad.first.withAlpha(open ? 235 : 210),
            pillGrad.last.withAlpha(open ? 245 : 225)
          ]),
          border: Border.all(
              color: Color.lerp(pillBorder.first, pillBorder.last, pulse)!
                  .withAlpha(open ? 240 : 185),
              width: 1.4),
          boxShadow: [
            BoxShadow(
                color: pillGlow.withAlpha((50 + 40 * pulse).round()),
                blurRadius: 12)
          ],
        );
      },
    );
  }
}
