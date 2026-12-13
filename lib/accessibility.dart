// Player settings (speed, volume boost, subtitle look), the Accessibility
// panel and the subtitle colour picker (swatches + colour wheel + hex code).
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
  }

  void changed() {
    notifyListeners();
    _save();
  }

  Future<void> _save() async {
    final p = await SharedPreferences.getInstance();
    await p.setDouble('pv_speed', speed);
    await p.setInt('pv_volume', volume);
    await p.setInt('pv_zoom', zoom);
    await p.setBool('pv_glass', glass);
    await p.setBool('pv_autoskip', autoSkip);
    await p.setInt('pv_sub_color', subColor.toARGB32());
    await p.setInt('pv_sub_size', subSize);
    await p.setDouble('pv_sub_delay', subDelay);
    await p.setInt('pv_sub_height', subHeight);
    await p.setBool('pv_time_comments', timeComments);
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
  const _EditableValue({required this.text, required this.onSubmit});
  final String text;
  final ValueChanged<String> onSubmit;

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
            width: 72,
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
      width: 72,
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

/// Round - / + button with pointer cursor and hover expansion.
class _StepCircleButton extends StatefulWidget {
  const _StepCircleButton({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  State<_StepCircleButton> createState() => _StepCircleButtonState();
}

class _StepCircleButtonState extends State<_StepCircleButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _hover ? 1.15 : 1.0,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutBack,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: _hover ? Colors.white : Colors.white.withAlpha(230),
              shape: BoxShape.circle,
              boxShadow: _hover
                  ? [
                      BoxShadow(
                          color: const Color(0xFFE040FB).withAlpha(140),
                          blurRadius: 10)
                    ]
                  : null,
            ),
            child: Icon(widget.icon, size: 18, color: Colors.black),
          ),
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.onReport});
  final VoidCallback onReport;

  Widget _sectionHeader(String title) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(
          title.toUpperCase(),
          style: bodyStyle(12,
                  weight: FontWeight.w900, color: const Color(0xFFE040FB))
              .copyWith(letterSpacing: 1.6),
        ),
      );

  Widget _sectionCard(List<Widget> children) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(55),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white.withAlpha(26)),
        ),
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: children),
      );

  Widget _step(String label, String value, VoidCallback minus,
          VoidCallback plus, ValueChanged<String> onEdit) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 11),
        child: Row(children: [
          Expanded(
              child:
                  Text(label, style: bodyStyle(16, weight: FontWeight.w800))),
          _StepCircleButton(icon: Icons.remove_rounded, onTap: minus),
          const SizedBox(width: 8),
          _EditableValue(text: value, onSubmit: onEdit),
          const SizedBox(width: 8),
          _StepCircleButton(icon: Icons.add_rounded, onTap: plus),
        ]),
      );

  Widget _toggle(String label, bool value, ValueChanged<bool> onChanged) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(children: [
          Expanded(
              child:
                  Text(label, style: bodyStyle(16, weight: FontWeight.w800))),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Switch(
              value: value,
              onChanged: onChanged,
              activeThumbColor: Colors.white,
              activeTrackColor: const Color(0xFFE040FB),
            ),
          ),
        ]),
      );
  @override
  Widget build(BuildContext context) {
    final p = PlayerPrefs.instance;
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1020, maxHeight: 680),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(28),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(28),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x3EFFFFFF), Color(0x34E040FB)],
                ),
                border: Border.all(color: const Color(0x5AFFFFFF), width: 1.4),
              ),
              padding: const EdgeInsets.fromLTRB(36, 26, 36, 30),
              child: ListenableBuilder(
                listenable: p,
                builder: (context, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(
                        child: Text('ACCESSIBILITY',
                            style: bodyStyle(22,
                                    weight: FontWeight.w900,
                                    color: const Color(0xFFE040FB))
                                .copyWith(letterSpacing: 2)),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white,
                          backgroundColor: Colors.white.withAlpha(24),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 10),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14)),
                        ),
                        onPressed: () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            barrierColor: Colors.black38,
                            builder: (ctx) => Dialog(
                              backgroundColor: Colors.transparent,
                              elevation: 0,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(24),
                                child: BackdropFilter(
                                  filter:
                                      ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                                  child: Container(
                                    width: 360,
                                    padding: const EdgeInsets.fromLTRB(
                                        24, 22, 24, 20),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(24),
                                      gradient: const LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [
                                          Color(0x3EFFFFFF),
                                          Color(0x34E040FB)
                                        ],
                                      ),
                                      border: Border.all(
                                          color: const Color(0x5AFFFFFF),
                                          width: 1.4),
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text('Reset to defaults?',
                                            style: displayStyle(19)),
                                        const SizedBox(height: 8),
                                        Text(
                                          'This will restore playback speed, volume boost, zoom, and all subtitle settings.',
                                          style: bodyStyle(13.5,
                                              color: Colors.white70,
                                              height: 1.35),
                                        ),
                                        const SizedBox(height: 18),
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.end,
                                          children: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(ctx, false),
                                              child: const Text('Cancel'),
                                            ),
                                            const SizedBox(width: 8),
                                            FilledButton(
                                              style: FilledButton.styleFrom(
                                                backgroundColor:
                                                    const Color(0xFFE040FB),
                                                foregroundColor: Colors.white,
                                              ),
                                              onPressed: () =>
                                                  Navigator.pop(ctx, true),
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
                          if (ok == true) p.resetDefaults();
                        },
                        icon: const Icon(Icons.restart_alt_rounded, size: 18),
                        label: Text('Reset to Defaults',
                            style: bodyStyle(13, weight: FontWeight.w800)),
                      ),
                      const SizedBox(width: 10),
                      IconButton.filled(
                        style: IconButton.styleFrom(
                            backgroundColor: Colors.white.withAlpha(28)),
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ]),
                    const SizedBox(height: 18),
                    Flexible(
                      child: SingleChildScrollView(
                        child: LayoutBuilder(builder: (context, constraints) {
                          final isPhone =
                              MediaQuery.of(context).size.width < 780;
                          final leftCol = Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _sectionHeader('Playback & Video'),
                              _sectionCard([
                                _step(
                                    'Playback Speed',
                                    '${p.speed.toStringAsFixed(1)}x',
                                    () => p.stepSpeed(-1),
                                    () => p.stepSpeed(1), (t) {
                                  final v = _num(t);
                                  if (v != null) p.setSpeed(v);
                                }),
                                _step(
                                    'Audio Boost',
                                    '${p.volume}%',
                                    () => p.stepVolume(-1),
                                    () => p.stepVolume(1), (t) {
                                  final v = _num(t);
                                  if (v != null) p.setVolume(v.round());
                                }),
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 11),
                                  child: Row(children: [
                                    Expanded(
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text('Zoom Level',
                                                style: bodyStyle(16,
                                                    weight: FontWeight.w800)),
                                            Text(zoomNames[p.zoom],
                                                style: bodyStyle(13.5,
                                                    color: Colors.white60)),
                                          ]),
                                    ),
                                    IconButton(
                                      tooltip: 'Cycle zoom mode',
                                      onPressed: () {
                                        p.zoom =
                                            (p.zoom + 1) % zoomNames.length;
                                        p.changed();
                                      },
                                      icon: const Icon(Icons.zoom_in_rounded,
                                          size: 26),
                                    ),
                                  ]),
                                ),
                              ]),
                              const SizedBox(height: 20),
                              _sectionHeader('Experience'),
                              _sectionCard([
                                _toggle('Auto-Skip Intro', p.autoSkip, (v) {
                                  p.autoSkip = v;
                                  p.changed();
                                }),
                                _toggle('Timestamp Comments', p.timeComments,
                                    (v) {
                                  p.timeComments = v;
                                  p.changed();
                                }),
                              ]),
                              const SizedBox(height: 20),
                              SizedBox(
                                width: double.infinity,
                                child: OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: Colors.redAccent,
                                    backgroundColor: const Color(0x663A1010),
                                    side: const BorderSide(
                                        color: Colors.redAccent),
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(16)),
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 18),
                                  ),
                                  onPressed: () {
                                    Navigator.of(context).pop();
                                    onReport();
                                  },
                                  child: Text('REPORT ISSUE',
                                      style: bodyStyle(14.5,
                                          weight: FontWeight.w900,
                                          color: Colors.redAccent)),
                                ),
                              ),
                            ],
                          );
                          final rightCol = Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _sectionHeader('Subtitles'),
                              _sectionCard([
                                _toggle('Glass Subtitles', p.glass, (v) {
                                  p.glass = v;
                                  p.changed();
                                }),
                                _ShadeColorRow(
                                  color: p.subColor,
                                  onChanged: (c) {
                                    p.subColor = c;
                                    p.changed();
                                  },
                                ),
                                _step(
                                    'Subtitle Size',
                                    '${p.subSize}',
                                    () => p.stepSubSize(-1),
                                    () => p.stepSubSize(1), (t) {
                                  final v = _num(t);
                                  if (v != null) p.setSubSize(v.round());
                                }),
                                _step(
                                    'Subtitle Delay',
                                    '${p.subDelay.toStringAsFixed(1)}s',
                                    () => p.stepDelay(-1),
                                    () => p.stepDelay(1), (t) {
                                  final v = _num(t);
                                  if (v != null) p.setDelay(v);
                                }),
                                _step(
                                    'Subtitle Height',
                                    '${p.subHeight}',
                                    () => p.stepHeight(-1),
                                    () => p.stepHeight(1), (t) {
                                  final v = _num(t);
                                  if (v != null) p.setHeight(v.round());
                                }),
                              ]),
                            ],
                          );
                          if (isPhone) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                leftCol,
                                const SizedBox(height: 18),
                                rightCol
                              ],
                            );
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: leftCol),
                              const SizedBox(width: 32),
                              Expanded(child: rightCol),
                            ],
                          );
                        }),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShadeColorRow extends StatefulWidget {
  const _ShadeColorRow({required this.color, required this.onChanged});
  final Color color;
  final ValueChanged<Color> onChanged;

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
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(children: [
        Expanded(
          child: Text('Subtitle Shade Color',
              style: bodyStyle(16, weight: FontWeight.w800)),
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
    final isPhone = MediaQuery.of(context).size.width < 780;
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: EdgeInsets.all(isPhone ? 16 : 32),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: EdgeInsets.all(isPhone ? 18 : 28),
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
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Subtitle background color',
                        style: displayStyle(isPhone ? 18 : 20)),
                    SizedBox(height: isPhone ? 14 : 20),
                    Flex(
                        direction: isPhone ? Axis.vertical : Axis.horizontal,
                        crossAxisAlignment: isPhone
                            ? CrossAxisAlignment.center
                            : CrossAxisAlignment.start,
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
                                style: bodyStyle(12, color: AppColors.textDim)),
                          ]),
                          SizedBox(
                              width: isPhone ? 0 : 32,
                              height: isPhone ? 16 : 0),
                          Flexible(
                            fit: FlexFit.loose,
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('Color chart',
                                      style: bodyStyle(13,
                                          color: AppColors.textDim)),
                                  const SizedBox(height: 10),
                                  Wrap(spacing: 10, runSpacing: 10, children: [
                                    for (final s in _swatches)
                                      InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: () =>
                                            _set(HSVColor.fromColor(Color(s))),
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
                                      border: Border.all(color: Colors.white24),
                                    ),
                                    child: Text('Sample subtitle',
                                        style: bodyStyle(18,
                                            weight: FontWeight.w800)),
                                  ),
                                ]),
                          ),
                        ]),
                    SizedBox(height: isPhone ? 16 : 24),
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
