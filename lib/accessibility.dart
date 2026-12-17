// Player settings (speed, volume boost, subtitle look), the Accessibility
// panel and the subtitle colour picker (swatches + colour wheel + hex code).
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widgets.dart';

const zoomNames = ['Original', 'Fill', 'Stretch'];
const zoomFits = [BoxFit.contain, BoxFit.cover, BoxFit.fill];

String hexOf(Color c) =>
    '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

class PlayerPrefs extends ChangeNotifier {
  PlayerPrefs._();
  static final PlayerPrefs instance = PlayerPrefs._();

  double speed = 1.0;
  int volume = 100; // "audio boost": 0 to 1000 percent
  int zoom = 0;
  bool glass = true;
  bool autoSkip = false;
  Color subColor = const Color(0xFF7C3AED); // the box behind the subtitle text
  int subSize = 40;
  double subDelay = 0.0;
  int subHeight = 20;
  bool timeComments = true; // timestamp comment bubbles

  // Saving is debounced and only writes the keys that really changed.
  // Before, every key press (and every key repeat while holding one) wrote
  // all 10 keys one after another, and on Windows each write rewrites the
  // whole prefs file, which froze the app for a moment.
  Timer? _saveTimer;
  final Map<String, Object> _saved = {};

  Map<String, Object> _snapshot() => {
        'pv_speed': speed,
        'pv_volume': volume,
        'pv_zoom': zoom,
        'pv_glass': glass,
        'pv_autoskip': autoSkip,
        'pv_sub_color': subColor.toARGB32(),
        'pv_sub_size': subSize,
        'pv_sub_delay': subDelay,
        'pv_sub_height': subHeight,
        'pv_time_comments': timeComments,
      };

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    speed = p.getDouble('pv_speed') ?? 1.0;
    volume = p.getInt('pv_volume') ?? 100;
    zoom = p.getInt('pv_zoom') ?? 0;
    glass = p.getBool('pv_glass') ?? true;
    autoSkip = p.getBool('pv_autoskip') ?? false;
    subColor = Color(p.getInt('pv_sub_color') ?? 0xFF7C3AED);
    subSize = p.getInt('pv_sub_size') ?? 40;
    subDelay = p.getDouble('pv_sub_delay') ?? 0.0;
    subHeight = p.getInt('pv_sub_height') ?? 20;
    timeComments = p.getBool('pv_time_comments') ?? true;
    _saved
      ..clear()
      ..addAll(_snapshot());
  }

  void changed() {
    notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), _save);
  }

  /// Writes any pending change right now (call when the app is closing).
  Future<void> flush() async {
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      await _save();
    }
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    final now = _snapshot();
    for (final e in now.entries) {
      if (_saved[e.key] == e.value) continue;
      final v = e.value;
      if (v is double) {
        await p.setDouble(e.key, v);
      } else if (v is int) {
        await p.setInt(e.key, v);
      } else if (v is bool) {
        await p.setBool(e.key, v);
      }
      _saved[e.key] = v;
    }
  }

  double _r1(double v) => (v * 10).round() / 10;

  void setSpeed(double v) {
    speed = _r1(v).clamp(0.1, 4.0).toDouble();
    changed();
  }

  void setVolume(int v) {
    volume = v.clamp(0, 1000);
    changed();
  }

  void setSubSize(int v) {
    subSize = v.clamp(10, 120);
    changed();
  }

  void setDelay(double v) {
    subDelay = _r1(v).clamp(-60.0, 60.0).toDouble();
    changed();
  }

  void setHeight(int v) {
    subHeight = v.clamp(0, 100);
    changed();
  }

  void stepSpeed(int dir) {
    speed = _r1(speed + dir * 0.1).clamp(0.1, 4.0).toDouble();
    changed();
  }

  void stepVolume(int dir, {int step = 10}) {
    volume = (volume + dir * step).clamp(0, 1000);
    changed();
  }

  void stepSubSize(int dir) {
    subSize = (subSize + dir * 2).clamp(10, 120);
    changed();
  }

  void stepDelay(int dir, {double step = 0.5}) {
    subDelay = _r1(subDelay + dir * step).clamp(-60.0, 60.0).toDouble();
    changed();
  }

  void stepHeight(int dir) {
    subHeight = (subHeight + dir * 2).clamp(0, 100);
    changed();
  }

  void resetDefaults() {
    speed = 1.0;
    volume = 100;
    zoom = 0;
    glass = true;
    autoSkip = false;
    subColor = const Color(0xFF7C3AED);
    subSize = 40;
    subDelay = 0.0;
    subHeight = 20;
    timeComments = true;
    changed();
  }
}

// ----------------------------------------------------------------- panel

/// "1.5x", "120%", "-1.0s" -> the number inside.
double? _num(String t) =>
    double.tryParse(t.replaceAll(RegExp(r'[^0-9.\-]'), ''));

/// The number box between - and +: click it to type a value yourself.
class _EditableValue extends StatefulWidget {
  const _EditableValue(
      {required this.text, required this.onSubmit, this.width = 72});
  final String text;
  final ValueChanged<String> onSubmit;
  final double width;

  @override
  State<_EditableValue> createState() => _EditableValueState();
}

class _EditableValueState extends State<_EditableValue> {
  bool _editing = false;
  final TextEditingController _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _finish(String v) {
    if (!_editing) return;
    widget.onSubmit(v);
    setState(() => _editing = false);
  }

  @override
  Widget build(BuildContext context) {
    if (!_editing) {
      return MouseRegion(
        cursor: SystemMouseCursors.text,
        child: GestureDetector(
          onTap: () {
            _c.text = widget.text.replaceAll(RegExp(r'[^0-9.\-]'), '');
            _c.selection =
                TextSelection(baseOffset: 0, extentOffset: _c.text.length);
            setState(() => _editing = true);
          },
          child: Container(
            width: widget.width,
            padding: const EdgeInsets.symmetric(vertical: 5),
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(18),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white.withAlpha(34)),
            ),
            child: Center(
                child: Text(widget.text,
                    style: bodyStyle(13.5, weight: FontWeight.w800))),
          ),
        ),
      );
    }
    return SizedBox(
      width: widget.width,
      child: TextField(
        controller: _c,
        autofocus: true,
        textAlign: TextAlign.center,
        keyboardType:
            const TextInputType.numberWithOptions(decimal: true, signed: true),
        style: bodyStyle(13.5, weight: FontWeight.w800),
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(vertical: 6),
          enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFFE040FB))),
          focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFFE040FB), width: 2)),
        ),
        onSubmitted: _finish,
        onTapOutside: (_) => _finish(_c.text),
      ),
    );
  }
}

Future<void> showAccessibilityPanel(BuildContext context,
    {required VoidCallback onReport}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black26,
    builder: (_) => _Panel(onReport: onReport),
  );
}

/// Round - / + button. Tap once for one step; hold it and it keeps going,
/// faster the longer you hold, so big changes (volume boost, delay) are quick.
class _StepCircleButton extends StatefulWidget {
  const _StepCircleButton(
      {required this.icon, required this.onTap, this.size = 30});
  final IconData icon;
  final VoidCallback onTap;
  final double size;

  @override
  State<_StepCircleButton> createState() => _StepCircleButtonState();
}

class _StepCircleButtonState extends State<_StepCircleButton> {
  bool _hover = false;
  bool _down = false;
  Timer? _timer;
  int _ticks = 0;

  void _start() {
    _stop();
    _ticks = 0;
    widget.onTap();
    _timer = Timer(const Duration(milliseconds: 380), _repeat);
  }

  void _repeat() {
    if (!mounted) return;
    widget.onTap();
    _ticks++;
    final ms = _ticks < 12 ? 90 : (_ticks < 30 ? 55 : 30);
    _timer = Timer(Duration(milliseconds: ms), _repeat);
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lit = _hover || _down;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) {
          setState(() => _down = true);
          _start();
        },
        onPointerUp: (_) {
          _stop();
          if (mounted) setState(() => _down = false);
        },
        onPointerCancel: (_) {
          _stop();
          if (mounted) setState(() => _down = false);
        },
        child: AnimatedScale(
          scale: _down ? 0.92 : (_hover ? 1.15 : 1.0),
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutBack,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              color: lit ? Colors.white : Colors.white.withAlpha(230),
              shape: BoxShape.circle,
              boxShadow: lit
                  ? [
                      BoxShadow(
                          color: const Color(0xFFE040FB).withAlpha(140),
                          blurRadius: 10)
                    ]
                  : null,
            ),
            child:
                Icon(widget.icon, size: widget.size * 0.6, color: Colors.black),
          ),
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.onReport});
  final VoidCallback onReport;

  static const _accent = Color(0xFFE040FB);

  Widget _sectionHeader(String title, bool c) => Padding(
        padding: EdgeInsets.only(bottom: c ? 5 : 10),
        child: Text(
          title.toUpperCase(),
          style: bodyStyle(c ? 11 : 12, weight: FontWeight.w900, color: _accent)
              .copyWith(letterSpacing: 1.6),
        ),
      );

  Widget _sectionCard(List<Widget> children, bool c) => Container(
        padding:
            EdgeInsets.symmetric(horizontal: c ? 14 : 20, vertical: c ? 4 : 10),
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(55),
          borderRadius: BorderRadius.circular(c ? 16 : 20),
          border: Border.all(color: Colors.white.withAlpha(26)),
        ),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: children),
      );

  Widget _step(String label, String value, VoidCallback minus,
          VoidCallback plus, ValueChanged<String> onEdit, bool c) =>
      Padding(
        padding: EdgeInsets.symmetric(vertical: c ? 4 : 11),
        child: Row(children: [
          Expanded(
              child: Text(label,
                  style: bodyStyle(c ? 14 : 16, weight: FontWeight.w800))),
          _StepCircleButton(
              icon: Icons.remove_rounded, onTap: minus, size: c ? 28 : 30),
          SizedBox(width: c ? 6 : 8),
          _EditableValue(text: value, onSubmit: onEdit, width: c ? 62 : 72),
          SizedBox(width: c ? 6 : 8),
          _StepCircleButton(
              icon: Icons.add_rounded, onTap: plus, size: c ? 28 : 30),
        ]),
      );

  Widget _toggle(
          String label, bool value, ValueChanged<bool> onChanged, bool c) =>
      Padding(
        padding: EdgeInsets.symmetric(vertical: c ? 0 : 4),
        child: Row(children: [
          Expanded(
              child: Text(label,
                  style: bodyStyle(c ? 14 : 16, weight: FontWeight.w800))),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Switch(
              value: value,
              onChanged: onChanged,
              materialTapTargetSize:
                  c ? MaterialTapTargetSize.shrinkWrap : null,
              activeThumbColor: Colors.white,
              activeTrackColor: _accent,
            ),
          ),
        ]),
      );

  Future<bool?> _confirmReset(BuildContext context) {
    return showDialog<bool>(
      context: context,
      barrierColor: Colors.black38,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              width: 360,
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x3EFFFFFF), Color(0x34E040FB)],
                ),
                border: Border.all(color: const Color(0x5AFFFFFF), width: 1.4),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Reset to defaults?', style: displayStyle(19)),
                  const SizedBox(height: 8),
                  Text(
                    'This will restore playback speed, volume boost, zoom, and all subtitle settings.',
                    style: bodyStyle(13.5, color: Colors.white70, height: 1.35),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: _accent,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Reset'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, PlayerPrefs p, bool c) {
    return Row(children: [
      Expanded(
        child: Text('ACCESSIBILITY',
            style:
                bodyStyle(c ? 16 : 22, weight: FontWeight.w900, color: _accent)
                    .copyWith(letterSpacing: c ? 1.5 : 2)),
      ),
      if (c) ...[
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.redAccent,
            backgroundColor: const Color(0x663A1010),
            side: const BorderSide(color: Colors.redAccent),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
          onPressed: () {
            Navigator.of(context).pop();
            onReport();
          },
          icon: const Icon(Icons.flag_rounded, size: 15),
          label: Text('Report',
              style: bodyStyle(12,
                  weight: FontWeight.w900, color: Colors.redAccent)),
        ),
        const SizedBox(width: 8),
      ],
      TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: Colors.white.withAlpha(24),
          padding: EdgeInsets.symmetric(
              horizontal: c ? 10 : 14, vertical: c ? 6 : 10),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(c ? 12 : 14)),
        ),
        onPressed: () async {
          final ok = await _confirmReset(context);
          if (ok == true) p.resetDefaults();
        },
        icon: Icon(Icons.restart_alt_rounded, size: c ? 16 : 18),
        label: Text(c ? 'Reset' : 'Reset to Defaults',
            style: bodyStyle(c ? 12 : 13, weight: FontWeight.w800)),
      ),
      SizedBox(width: c ? 6 : 10),
      IconButton.filled(
        style:
            IconButton.styleFrom(backgroundColor: Colors.white.withAlpha(28)),
        padding: c ? EdgeInsets.zero : null,
        constraints:
            c ? const BoxConstraints(minWidth: 32, minHeight: 32) : null,
        iconSize: c ? 18 : 24,
        onPressed: () => Navigator.of(context).pop(),
        icon: const Icon(Icons.close_rounded),
      ),
    ]);
  }

  Widget _columns(BuildContext context, PlayerPrefs p, bool c, bool twoCol) {
    final gap = SizedBox(height: c ? 8 : 20);
    final left = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionHeader('Playback & Video', c),
        _sectionCard([
          _step('Playback Speed', '${p.speed.toStringAsFixed(1)}x',
              () => p.stepSpeed(-1), () => p.stepSpeed(1), (t) {
            final v = _num(t);
            if (v != null) p.setSpeed(v);
          }, c),
          _step('Audio Boost', '${p.volume}%', () => p.stepVolume(-1),
              () => p.stepVolume(1), (t) {
            final v = _num(t);
            if (v != null) p.setVolume(v.round());
          }, c),
          Padding(
            padding: EdgeInsets.symmetric(vertical: c ? 2 : 11),
            child: Row(children: [
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Zoom Level',
                          style:
                              bodyStyle(c ? 14 : 16, weight: FontWeight.w800)),
                      Text(zoomNames[p.zoom],
                          style:
                              bodyStyle(c ? 12 : 13.5, color: Colors.white60)),
                    ]),
              ),
              IconButton(
                tooltip: 'Cycle zoom mode',
                padding: c ? EdgeInsets.zero : null,
                constraints: c
                    ? const BoxConstraints(minWidth: 34, minHeight: 34)
                    : null,
                onPressed: () {
                  p.zoom = (p.zoom + 1) % zoomNames.length;
                  p.changed();
                },
                icon: Icon(Icons.zoom_in_rounded, size: c ? 22 : 26),
              ),
            ]),
          ),
        ], c),
        gap,
        _sectionHeader('Experience', c),
        _sectionCard([
          _toggle('Auto-Skip Intro', p.autoSkip, (v) {
            p.autoSkip = v;
            p.changed();
          }, c),
          _toggle('Timestamp Comments', p.timeComments, (v) {
            p.timeComments = v;
            p.changed();
          }, c),
        ], c),
        if (!c) ...[
          gap,
          SizedBox(
            width: double.infinity,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.redAccent,
                backgroundColor: const Color(0x663A1010),
                side: const BorderSide(color: Colors.redAccent),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
                padding: const EdgeInsets.symmetric(vertical: 18),
              ),
              onPressed: () {
                Navigator.of(context).pop();
                onReport();
              },
              child: Text('REPORT ISSUE',
                  style: bodyStyle(14.5,
                      weight: FontWeight.w900, color: Colors.redAccent)),
            ),
          ),
        ],
      ],
    );
    final right = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionHeader('Subtitles', c),
        _sectionCard([
          _toggle('Glass Subtitles', p.glass, (v) {
            p.glass = v;
            p.changed();
          }, c),
          _ShadeColorRow(
            color: p.subColor,
            compact: c,
            onChanged: (col) {
              p.subColor = col;
              p.changed();
            },
          ),
          _step('Subtitle Size', '${p.subSize}', () => p.stepSubSize(-1),
              () => p.stepSubSize(1), (t) {
            final v = _num(t);
            if (v != null) p.setSubSize(v.round());
          }, c),
          _step('Subtitle Delay', '${p.subDelay.toStringAsFixed(1)}s',
              () => p.stepDelay(-1), () => p.stepDelay(1), (t) {
            final v = _num(t);
            if (v != null) p.setDelay(v);
          }, c),
          _step('Subtitle Height', '${p.subHeight}', () => p.stepHeight(-1),
              () => p.stepHeight(1), (t) {
            final v = _num(t);
            if (v != null) p.setHeight(v.round());
          }, c),
        ], c),
      ],
    );
    if (!twoCol) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [left, SizedBox(height: c ? 8 : 18), right],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: left),
        SizedBox(width: c ? 16 : 32),
        Expanded(child: right),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PlayerPrefs.instance;
    final mq = MediaQuery.of(context).size;
    // Phones (portrait or landscape): everything is shrunk to fit the screen,
    // so there is nothing to scroll.
    final c = mq.width < 780 || mq.height < 600;
    final twoCol = mq.width >= 560;

    final panel = ListenableBuilder(
      listenable: p,
      builder: (context, _) {
        final header = _header(context, p, c);
        final cols = _columns(context, p, c, twoCol);
        if (c) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [header, const SizedBox(height: 8), cols],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            header,
            const SizedBox(height: 18),
            Flexible(child: SingleChildScrollView(child: cols)),
          ],
        );
      },
    );

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: EdgeInsets.all(c ? 8 : 32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1020, maxHeight: 680),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(c ? 22 : 28),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(c ? 22 : 28),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x3EFFFFFF), Color(0x34E040FB)],
                ),
                border: Border.all(color: const Color(0x5AFFFFFF), width: 1.4),
              ),
              padding: c
                  ? const EdgeInsets.all(14)
                  : const EdgeInsets.fromLTRB(36, 26, 36, 30),
              child: c
                  ? FittedBox(
                      fit: BoxFit.scaleDown,
                      child: SizedBox(width: twoCol ? 700 : 360, child: panel),
                    )
                  : panel,
            ),
          ),
        ),
      ),
    );
  }
}

class _ShadeColorRow extends StatefulWidget {
  const _ShadeColorRow(
      {required this.color, required this.onChanged, this.compact = false});
  final Color color;
  final ValueChanged<Color> onChanged;
  final bool compact;

  @override
  State<_ShadeColorRow> createState() => _ShadeColorRowState();
}

class _ShadeColorRowState extends State<_ShadeColorRow> {
  final TextEditingController _hex = TextEditingController();
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _hex.text = hexOf(widget.color);
    _focus.addListener(() {
      if (!_focus.hasFocus) _commitHex(_hex.text);
    });
  }

  @override
  void didUpdateWidget(_ShadeColorRow old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus && old.color != widget.color) {
      _hex.text = hexOf(widget.color);
    }
  }

  @override
  void dispose() {
    _hex.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _commitHex(String raw) {
    final t = raw.replaceAll('#', '').trim();
    if (t.length == 6) {
      final n = int.tryParse(t, radix: 16);
      if (n != null) {
        final next = Color(0xFF000000 | n);
        _hex.text = hexOf(next);
        if (next.toARGB32() != widget.color.toARGB32()) {
          widget.onChanged(next);
        }
        return;
      }
    }
    _hex.text = hexOf(widget.color);
  }

  Future<void> _openPicker() async {
    _focus.unfocus();
    final c = await showSubtitleColorPicker(context, widget.color);
    if (c != null) widget.onChanged(c);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: widget.compact ? 5 : 14),
      child: Row(children: [
        Expanded(
          child: Text(widget.compact ? 'Shade Color' : 'Subtitle Shade Color',
              style:
                  bodyStyle(widget.compact ? 14 : 16, weight: FontWeight.w800)),
        ),
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _openPicker,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 5, 10, 5),
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(20),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withAlpha(42)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 102,
                    child: TextField(
                      controller: _hex,
                      focusNode: _focus,
                      maxLength: 7,
                      textAlign: TextAlign.center,
                      onTap: () {
                        _hex.selection = TextSelection(
                            baseOffset: 0, extentOffset: _hex.text.length);
                      },
                      onSubmitted: _commitHex,
                      onTapOutside: (_) => _focus.unfocus(),
                      style: bodyStyle(13.5, weight: FontWeight.w800),
                      decoration: InputDecoration(
                        counterText: '',
                        isDense: true,
                        filled: true,
                        fillColor: Colors.black.withAlpha(55),
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 6),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide:
                              BorderSide(color: Colors.white.withAlpha(30)),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: const BorderSide(
                              color: Color(0xFFE040FB), width: 1.8),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: widget.color,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white70, width: 1.5),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

// ---------------------------------------------------------- colour picker

Future<Color?> showSubtitleColorPicker(BuildContext context, Color initial) {
  return showDialog<Color>(
      context: context, builder: (_) => _ColorPicker(initial: initial));
}

const _swatches = <int>[
  0xFF7C3AED,
  0xFFE040FB,
  0xFFF472B6,
  0xFFEF4444,
  0xFFF97316,
  0xFFFBBF24,
  0xFFFDE047,
  0xFFA3E635,
  0xFF22C55E,
  0xFF14B8A6,
  0xFF22D3EE,
  0xFF3B82F6,
  0xFF6366F1,
  0xFF8B5CF6,
  0xFF92400E,
  0xFF9CA3AF,
  0xFF374151,
  0xFF1F2937,
  0xFF111827,
  0xFF000000,
  0xFFFFFFFF,
  0xFFFDA4AF,
  0xFFBAE6FD,
  0xFFBBF7D0,
];

class _ColorPicker extends StatefulWidget {
  const _ColorPicker({required this.initial});
  final Color initial;

  @override
  State<_ColorPicker> createState() => _ColorPickerState();
}

class _ColorPickerState extends State<_ColorPicker> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial);
  late final TextEditingController _hex =
      TextEditingController(text: hexOf(widget.initial));

  Color get _color => _hsv.toColor();

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor h) {
    setState(() => _hsv = h);
    _hex.text = hexOf(_color);
  }

  void _onHex(String v) {
    final t = v.replaceAll('#', '').trim();
    if (t.length != 6) return;
    final n = int.tryParse(t, radix: 16);
    if (n == null) return;
    setState(() => _hsv = HSVColor.fromColor(Color(0xFF000000 | n)));
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context).size;
    final isPhone = mq.width < 780 || mq.height < 600;
    final twoCol = mq.width >= 560;
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: EdgeInsets.all(isPhone ? 8 : 32),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: EdgeInsets.all(isPhone ? 14 : 28),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0x3EFFFFFF), Color(0x34E040FB)],
              ),
              border: Border.all(color: const Color(0x5AFFFFFF), width: 1.4),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                  width: twoCol ? 600 : 340,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Subtitle background color',
                          style: displayStyle(isPhone ? 18 : 20)),
                      SizedBox(height: isPhone ? 10 : 20),
                      Flex(
                          direction: twoCol ? Axis.horizontal : Axis.vertical,
                          crossAxisAlignment: twoCol
                              ? CrossAxisAlignment.start
                              : CrossAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // colour wheel + brightness
                            Column(children: [
                              _Wheel(hsv: _hsv, onChanged: _set),
                              const SizedBox(height: 12),
                              SizedBox(
                                width: 220,
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                      activeTrackColor: _color,
                                      thumbColor: Colors.white,
                                      trackHeight: 6),
                                  child: Slider(
                                    value: _hsv.value,
                                    onChanged: (v) => _set(_hsv.withValue(v)),
                                  ),
                                ),
                              ),
                              Text('Brightness',
                                  style:
                                      bodyStyle(12, color: AppColors.textDim)),
                            ]),
                            SizedBox(
                                width: twoCol ? 32 : 0,
                                height: twoCol ? 0 : 16),
                            Flexible(
                              fit: FlexFit.loose,
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Color chart',
                                        style: bodyStyle(13,
                                            color: AppColors.textDim)),
                                    const SizedBox(height: 10),
                                    Wrap(
                                        spacing: 10,
                                        runSpacing: 10,
                                        children: [
                                          for (final s in _swatches)
                                            InkWell(
                                              customBorder:
                                                  const CircleBorder(),
                                              onTap: () => _set(
                                                  HSVColor.fromColor(Color(s))),
                                              child: Container(
                                                width: 30,
                                                height: 30,
                                                decoration: BoxDecoration(
                                                  color: Color(s),
                                                  shape: BoxShape.circle,
                                                  border: Border.all(
                                                      color: (_color.toARGB32() &
                                                                  0xFFFFFF) ==
                                                              (s & 0xFFFFFF)
                                                          ? Colors.white
                                                          : Colors.white24,
                                                      width: (_color.toARGB32() &
                                                                  0xFFFFFF) ==
                                                              (s & 0xFFFFFF)
                                                          ? 3
                                                          : 1),
                                                ),
                                              ),
                                            ),
                                        ]),
                                    const SizedBox(height: 20),
                                    Text('Hex code',
                                        style: bodyStyle(13,
                                            color: AppColors.textDim)),
                                    const SizedBox(height: 8),
                                    SizedBox(
                                      width: 160,
                                      child: TextField(
                                        controller: _hex,
                                        onChanged: _onHex,
                                        maxLength: 7,
                                        style: bodyStyle(15,
                                            weight: FontWeight.w700),
                                        decoration: InputDecoration(
                                          counterText: '',
                                          isDense: true,
                                          filled: true,
                                          fillColor: Colors.white.withAlpha(22),
                                          border: OutlineInputBorder(
                                              borderRadius:
                                                  BorderRadius.circular(12),
                                              borderSide: BorderSide(
                                                  color: Colors.white
                                                      .withAlpha(45))),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 20),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 18, vertical: 10),
                                      decoration: BoxDecoration(
                                        color: _color.withAlpha(150),
                                        borderRadius: BorderRadius.circular(14),
                                        border:
                                            Border.all(color: Colors.white24),
                                      ),
                                      child: Text('Sample subtitle',
                                          style: bodyStyle(18,
                                              weight: FontWeight.w800)),
                                    ),
                                  ]),
                            ),
                          ]),
                      SizedBox(height: isPhone ? 10 : 24),
                      Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                        TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('Cancel')),
                        const SizedBox(width: 8),
                        FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFFE040FB),
                              foregroundColor: Colors.white,
                            ),
                            onPressed: () => Navigator.pop(context, _color),
                            child: const Text('Apply')),
                      ]),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Wheel extends StatelessWidget {
  const _Wheel({required this.hsv, required this.onChanged});
  final HSVColor hsv;
  final ValueChanged<HSVColor> onChanged;
  static const double size = 220;

  void _pick(Offset p) {
    final v = p - const Offset(size / 2, size / 2);
    final r = (v.distance / (size / 2)).clamp(0.0, 1.0).toDouble();
    var h = math.atan2(v.dy, v.dx) * 180 / math.pi;
    if (h < 0) h += 360;
    onChanged(hsv.withHue(h).withSaturation(r));
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onPanDown: (d) => _pick(d.localPosition),
      onPanUpdate: (d) => _pick(d.localPosition),
      child: CustomPaint(
          size: const Size.square(size), painter: _WheelPainter(hsv)),
    );
  }
}

class _WheelPainter extends CustomPainter {
  _WheelPainter(this.hsv);
  final HSVColor hsv;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final c = rect.center;
    final r = size.width / 2;
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = SweepGradient(colors: [
          for (var h = 0; h <= 360; h += 30)
            HSVColor.fromAHSV(1, h.toDouble() % 360, 1, 1).toColor(),
        ]).createShader(rect),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader =
            RadialGradient(colors: [Colors.white, Colors.white.withAlpha(0)])
                .createShader(rect),
    );
    canvas.drawCircle(
        c,
        r,
        Paint()
          ..color = Colors.black.withAlpha(((1 - hsv.value) * 255).round()));
    final a = hsv.hue * math.pi / 180;
    final m = c + Offset(math.cos(a), math.sin(a)) * (hsv.saturation * r);
    canvas.drawCircle(
        m,
        9,
        Paint()
          ..color = Colors.black54
          ..style = PaintingStyle.stroke
          ..strokeWidth = 4);
    canvas.drawCircle(
        m,
        9,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(_WheelPainter old) => old.hsv != hsv;
}
