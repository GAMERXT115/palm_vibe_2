// Clips and stories.
//  - openClipEditor(): C / the clip icon pauses the player and opens the editor
//    on the last 2 minutes. Trim with the two lines (min 10s), add styled text,
//    drop images, then send to a friend or post it as a story.
//  - StoriesRow: the Instagram-style scroller for the home screen (only you and
//    your friends are shown).
//  - StoryViewer: plays a story with its overlays, split progress bar (one
//    segment per story of that person), "2m ago" label, public comments
//    (replies, @tags, pictures), private send, delete + viewers list for your
//    own stories.
//  - ClipEmbed: the clip card that shows up inside a chat.
//
// A clip is NOT re-encoded: it is a pointer (category, path, start, end) plus
// the overlays as JSON. The viewer streams the same file from the media server,
// jumps to `start`, stops at `end` and draws the overlays on top.
//
// pubspec.yaml needs:  google_fonts, http, file_picker, desktop_drop (already there)
import 'dart:async';
import 'dart:convert';
import 'io_compat.dart';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, PointerDeviceKind;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'player.dart';
import 'login.dart' show SessionGate;
import 'social.dart' show SavedSticker, SocialAvatar, SocialService;
import 'widgets.dart';

const Color _accent = Color(0xFFE040FB);
const double kClipMax = 120; // seconds, the hard limit
const double kClipMin = 1; // seconds, the shortest a clip can be

/// Google Fonts names. Add any other family from fonts.google.com here and it
/// shows up in the swipe list. A name that does not exist falls back to the
/// default font instead of crashing.
const List<String> kClipFonts = [
  // clean
  'Inter',
  'Poppins',
  'Montserrat',
  'Raleway',
  'Roboto Slab',
  'Josefin Sans',
  'Nunito',
  'Quicksand',
  'Rubik',
  'Work Sans',
  'Lato',
  'Open Sans',
  // bold / poster
  'Bebas Neue',
  'Anton',
  'Oswald',
  'Archivo Black',
  'Alfa Slab One',
  'Bungee',
  'Staatliches',
  'Teko',
  'Russo One',
  'Fjalla One',
  'Squada One',
  'Black Ops One',
  'Luckiest Guy',
  'Bangers',
  'Chewy',
  'Fredoka',
  'Baloo 2',
  'Righteous',
  'Patua One',
  'Rubik Mono One',
  // elegant / serif
  'Playfair Display',
  'Abril Fatface',
  'Cinzel',
  'Merriweather',
  'Lora',
  'Cormorant Garamond',
  'DM Serif Display',
  'Bodoni Moda',
  // script / handwriting
  'Pacifico',
  'Lobster',
  'Lobster Two',
  'Dancing Script',
  'Satisfy',
  'Great Vibes',
  'Sacramento',
  'Kaushan Script',
  'Yellowtail',
  'Cookie',
  'Courgette',
  'Marck Script',
  'Caveat',
  'Permanent Marker',
  'Shadows Into Light',
  'Indie Flower',
  'Gloria Hallelujah',
  'Rock Salt',
  'Amatic SC',
  'Architects Daughter',
  'Gochi Hand',
  'Covered By Your Grace',
  'Nanum Pen Script',
  // fun / display
  'Monoton',
  'Orbitron',
  'Press Start 2P',
  'Special Elite',
  'Creepster',
  'Nosifer',
  'Faster One',
  'Rubik Glitch',
  'Sedgwick Ave Display',
  'Fascinate',
  'Bungee Shade',
  'Audiowide',
];

/// Quick picks under the colour picker. The picker itself can make any colour.
const List<Color> kClipColors = [
  Colors.white,
  Colors.black,
  Color(0xFFE040FB),
  Color(0xFFFFEB3B),
  Color(0xFFFF5252),
  Color(0xFF40C4FF),
  Color(0xFF69F0AE),
  Color(0xFFFF9100),
];

TextStyle clipFont(String font, double size, Color color) {
  try {
    return GoogleFonts.getFont(font,
        fontSize: size, color: color, fontWeight: FontWeight.w700);
  } catch (_) {
    return TextStyle(fontSize: size, color: color, fontWeight: FontWeight.w700);
  }
}

/// Bump this after posting or deleting a story so the home row reloads.
final ValueNotifier<int> storiesVersion = ValueNotifier(0);

/// All currently loaded stories so avatars across the app can show a story ring.
final ValueNotifier<List<Story>> activeStories = ValueNotifier(const []);
final ValueNotifier<bool> clipViewerOpen = ValueNotifier(false);
final ValueNotifier<Set<String>> watchedStoryIds =
    ValueNotifier<Set<String>>(const {});
void markStoryWatched(String id) {
  if (id.isEmpty || watchedStoryIds.value.contains(id)) return;
  watchedStoryIds.value = {...watchedStoryIds.value, id};
}

Future<void> refreshActiveStories() async {
  try {
    final j = await Api.instance.getJson('/api/stories', {});
    final list = [
      for (final s in (j['stories'] as List? ?? [])) Story.fromJson(s)
    ];
    final byUser = <String, List<Story>>{};
    for (final s in list) {
      byUser.putIfAbsent(s.user, () => []).add(s);
    }
    for (final g in byUser.values) {
      g.sort((a, b) => a.time.compareTo(b.time));
    }
    final me = Api.instance.username.trim().toLowerCase();
    final sortedGroups = byUser.values.toList()
      ..sort((a, b) {
        final aMe = a.first.user.trim().toLowerCase() == me;
        final bMe = b.first.user.trim().toLowerCase() == me;
        if (aMe != bMe) return aMe ? -1 : 1;
        return b.last.time.compareTo(a.last.time);
      });
    activeStories.value = [for (final g in sortedGroups) ...g];
  } catch (_) {}
}

// ====================================================================== models

class ClipOverlay {
  ClipOverlay.text(
      {required this.text, this.font = 'Inter', this.color = Colors.white})
      : kind = 'text';
  ClipOverlay.image({this.bytes, this.url})
      : kind = 'image',
        text = '',
        font = 'Inter',
        color = Colors.white;

  final String kind; // 'text' or 'image'
  String text;
  String font;
  Color color;
  Uint8List? bytes; // a dropped image that is not uploaded yet
  String? url; // the uploaded image
  double x = 0.5; // centre, as a fraction of the video frame
  double y = 0.5;
  double scale = 1;
  double rotation = 0;

  bool get isText => kind == 'text';

  Map<String, dynamic> toJson() => {
        'kind': kind,
        'text': text,
        'font': font,
        'color': color.toARGB32(),
        'url': url,
        'x': x,
        'y': y,
        'scale': scale,
        'rotation': rotation,
      };

  factory ClipOverlay.fromJson(Map j) {
    final o = j['kind'] == 'image'
        ? ClipOverlay.image(url: j['url'] as String?)
        : ClipOverlay.text(
            text: '${j['text']}',
            font: '${j['font'] ?? 'Inter'}',
            color: Color((j['color'] as num?)?.toInt() ?? 0xFFFFFFFF));
    o.x = (j['x'] as num?)?.toDouble() ?? 0.5;
    o.y = (j['y'] as num?)?.toDouble() ?? 0.5;
    o.scale = (j['scale'] as num?)?.toDouble() ?? 1;
    o.rotation = (j['rotation'] as num?)?.toDouble() ?? 0;
    return o;
  }
}

/// Reads a time out of a server object. Accepts milliseconds, seconds or an
/// ISO string, under any of the usual key names. 0 = unknown.
int _readTime(Map j) {
  for (final k in const [
    'time',
    'createdAt',
    'created',
    'at',
    'timestamp',
    'postedAt'
  ]) {
    final v = j[k];
    int? n;
    if (v is num) {
      n = v.toInt();
    } else if (v is String) {
      n = int.tryParse(v) ?? DateTime.tryParse(v)?.millisecondsSinceEpoch;
    }
    if (n != null && n > 0) return n < 100000000000 ? n * 1000 : n;
  }
  return 0;
}

class Story {
  Story({
    required this.id,
    required this.user,
    required this.category,
    required this.path,
    required this.title,
    required this.caption,
    required this.start,
    required this.end,
    required this.overlays,
    required this.comments,
    this.time = 0,
  });

  /// Empty for a clip that was sent in chat (it has no comments of its own).
  final String id;
  final String user;
  final String category;
  final String path;
  final String title;
  final String caption;
  final double start;
  final double end;
  final List<ClipOverlay> overlays;
  final int time; // when it was posted (ms since epoch), 0 = unknown
  int comments;

  bool get isClip => id.isEmpty;
  String get url => Api.instance.streamUrl(category, path);
  String get thumb =>
      Api.instance.sceneUrl(category, path, start.round(), width: 240);

  factory Story.fromJson(Map j) => Story(
        id: '${j['id']}',
        user: '${j['user'] ?? ''}',
        category: '${j['category']}',
        path: '${j['path']}',
        title: '${j['title'] ?? ''}',
        caption: '${j['caption'] ?? ''}',
        start: (j['start'] as num).toDouble(),
        end: (j['end'] as num).toDouble(),
        overlays: [
          for (final o in (j['overlays'] as List? ?? []))
            ClipOverlay.fromJson(o)
        ],
        comments: (j['commentCount'] as num?)?.toInt() ?? 0,
        time: _readTime(j),
      );

  /// A clip that arrived in a chat message.
  factory Story.fromClip(Map j, {String user = ''}) => Story(
        id: '',
        user: user,
        category: '${j['category']}',
        path: '${j['path']}',
        title: '${j['title'] ?? ''}',
        caption: '',
        start: (j['start'] as num).toDouble(),
        end: (j['end'] as num).toDouble(),
        overlays: [
          for (final o in (j['overlays'] as List? ?? []))
            ClipOverlay.fromJson(o)
        ],
        comments: 0,
      );
}

class StoryComment {
  StoryComment({
    required this.id,
    required this.user,
    required this.text,
    this.image = '',
    this.parent = '',
    this.time = 0,
  });

  final String id;
  final String user;
  final String text;
  final String image; // url of a picture, '' = none
  final String parent; // '' = top level, otherwise the comment it answers
  final int time;

  factory StoryComment.fromJson(Map j) => StoryComment(
        id: '${j['id'] ?? ''}',
        user: '${j['user'] ?? ''}',
        text: '${j['text'] ?? ''}',
        image: '${j['image'] ?? ''}',
        parent: '${j['parent'] ?? ''}',
        time: (j['time'] as num?)?.toInt() ?? 0,
      );
}

/// One person who watched a story (only the owner of the story sees these).
class StoryViewEntry {
  StoryViewEntry({required this.user, required this.time});
  final String user;
  final int time;
}

String _fmtFrame(double seconds) {
  final tenths = (seconds * 10).round();
  final totalSec = tenths ~/ 10;
  final d = tenths % 10;
  final h = totalSec ~/ 3600, m = (totalSec % 3600) ~/ 60, r = totalSec % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(r)}.$d' : '${two(m)}:${two(r)}.$d';
}

String _fmt(double seconds) {
  final s = seconds.round();
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, r = s % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(r)}' : '${two(m)}:${two(r)}';
}

/// Short: now, 5m, 3h, 2d (comments).
String _ago(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
  if (d.inMinutes < 1) return 'now';
  if (d.inMinutes < 60) return '${d.inMinutes}m';
  if (d.inHours < 24) return '${d.inHours}h';
  return '${d.inDays}d';
}

/// Long: just now, 2m ago, 12h ago, 3d ago (story header, viewers list).
String _agoFull(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes}m ago';
  if (d.inHours < 24) return '${d.inHours}h ago';
  return '${d.inDays}d ago';
}

// ============================================================ sending helpers

/// Lets the user pick a friend (online or not), then sends them the clip, or the
/// story when [payload] is {'storyId': id}. Goes through the same chat as the
/// friends panel (/api/social/messages), so an offline friend finds it waiting.
Future<int?> pickFriendAndSend(
    BuildContext context, Map<String, dynamic> payload) async {
  final svc = SocialService.instance;
  try {
    await svc.refresh();
  } catch (_) {}
  if (!context.mounted) return null;
  final friends = svc.sortedFriendsByRecent();
  final presetMsg = '${payload['message'] ?? ''}'.trim();
  final hasPresetMsg = presetMsg.isNotEmpty;
  final searchCtl = TextEditingController();
  final msgCtl = TextEditingController();
  final selected = <String>{};
  final res = await showDialog<({List<String> recipients, String message})>(
    context: context,
    barrierColor: Colors.black54,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) {
        final q = searchCtl.text.trim().toLowerCase();
        final filtered = q.isEmpty
            ? friends
            : [
                for (final f in friends)
                  if (f.username.toLowerCase().contains(q)) f
              ];
        final hasSelection = selected.isNotEmpty;
        final canSend = hasSelection;
        final multi = selected.length > 1;

        void submit() {
          if (!canSend) return;
          Navigator.pop(ctx, (
            recipients: selected.toList(),
            message: hasPresetMsg ? presetMsg : msgCtl.text.trim(),
          ));
        }

        return Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(26),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: Container(
                width: 390,
                padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(26),
                  color: const Color(0xFF120D1F).withAlpha(210),
                  gradient: const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0x48FFFFFF), Color(0x38E040FB)],
                  ),
                  border:
                      Border.all(color: Colors.white.withAlpha(90), width: 1.4),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child:
                              Text('Send to a friend', style: displayStyle(19)),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: searchCtl,
                      onChanged: (_) => setD(() {}),
                      style: bodyStyle(13.5),
                      decoration: InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: Colors.black.withAlpha(70),
                        hintText: 'Search friends...',
                        hintStyle: bodyStyle(13.5, color: Colors.white54),
                        prefixIcon: const Icon(Icons.search_rounded, size: 19),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (filtered.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          friends.isEmpty
                              ? 'No friends yet.'
                              : 'No matching friends.',
                          textAlign: TextAlign.center,
                          style: bodyStyle(14, color: Colors.white70),
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 280),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: filtered.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (_, i) {
                            final f = filtered[i];
                            final checked = selected.contains(f.username);
                            void toggle() => setD(() {
                                  if (checked) {
                                    selected.remove(f.username);
                                  } else {
                                    selected.add(f.username);
                                  }
                                });
                            return InkWell(
                              borderRadius: BorderRadius.circular(16),
                              onTap: toggle,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 10),
                                decoration: BoxDecoration(
                                  color: checked
                                      ? _accent.withAlpha(42)
                                      : Colors.black.withAlpha(65),
                                  borderRadius: BorderRadius.circular(16),
                                  border: Border.all(
                                    color: checked
                                        ? _accent
                                        : Colors.white.withAlpha(38),
                                    width: checked ? 1.4 : 1.1,
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    SocialAvatar(
                                      username: f.username,
                                      size: 38,
                                      online: f.online,
                                      showBadge: false,
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            f.username,
                                            style: bodyStyle(14.5,
                                                weight: FontWeight.w800),
                                          ),
                                          Text(
                                            f.online ? 'Online' : 'Offline',
                                            style: bodyStyle(
                                              11.5,
                                              weight: FontWeight.w600,
                                              color: f.online
                                                  ? const Color(0xFF00E676)
                                                  : Colors.white54,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Checkbox(
                                      value: checked,
                                      onChanged: (_) => toggle(),
                                      activeColor: _accent,
                                      checkColor: Colors.white,
                                      side: BorderSide(
                                        color: Colors.white.withAlpha(140),
                                        width: 1.5,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (hasSelection && !hasPresetMsg) ...[
                          Expanded(
                            child: TextField(
                              controller: msgCtl,
                              autofocus: true,
                              maxLength: 140,
                              onChanged: (_) => setD(() {}),
                              onSubmitted: (_) => submit(),
                              style: bodyStyle(13.5),
                              decoration: InputDecoration(
                                isDense: true,
                                filled: true,
                                fillColor: Colors.black.withAlpha(70),
                                counterText: '',
                                hintText: 'Add a message (optional)...',
                                hintStyle:
                                    bodyStyle(13.5, color: Colors.white54),
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 11),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(14),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        MouseRegion(
                          cursor: canSend
                              ? SystemMouseCursors.click
                              : SystemMouseCursors.basic,
                          child: GestureDetector(
                            onTap: canSend ? submit : null,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 240),
                              curve: Curves.easeOutCubic,
                              width: multi ? 136 : 44,
                              height: 42,
                              decoration: BoxDecoration(
                                color: canSend
                                    ? _accent
                                    : Colors.white.withAlpha(22),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: canSend
                                      ? Colors.white.withAlpha(70)
                                      : Colors.white.withAlpha(24),
                                ),
                              ),
                              alignment: Alignment.center,
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 220),
                                switchInCurve: Curves.easeOutBack,
                                switchOutCurve: Curves.easeIn,
                                transitionBuilder: (child, anim) =>
                                    FadeTransition(
                                  opacity: anim,
                                  child: ScaleTransition(
                                      scale: anim, child: child),
                                ),
                                child: multi
                                    ? FittedBox(
                                        key: const ValueKey('multi'),
                                        fit: BoxFit.scaleDown,
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 10),
                                          child: Text(
                                            'Send separately',
                                            style: bodyStyle(12.5,
                                                weight: FontWeight.w800),
                                          ),
                                        ),
                                      )
                                    : Icon(
                                        Icons.send_rounded,
                                        key: const ValueKey('single'),
                                        size: 19,
                                        color: canSend
                                            ? Colors.white
                                            : Colors.white38,
                                      ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
  searchCtl.dispose();
  msgCtl.dispose();
  if (res == null) return null;

  final storyId = payload['storyId'];
  final clip = Map<String, dynamic>.from(payload)
    ..remove('message')
    ..remove('caption')
    ..remove('storyId');
  String? firstErr;
  var sentCount = 0;
  for (final to in res.recipients) {
    final err = await svc.sendMessage(
      to,
      text: res.message,
      clip: storyId == null ? clip : null,
      storyId: storyId?.toString(),
    );
    if (err == null) {
      sentCount++;
    } else {
      firstErr ??= err;
    }
  }
  if (firstErr != null) {
    SocialService.instance.toast(firstErr, error: true);
  }
  return sentCount > 0 ? sentCount : null;
}

// ================================================================ the overlays

/// Draws the text / image overlays on top of a video frame. With [editable]
/// they can be dragged (and pinched on a touch screen), tapped to select, and the
/// selected one gets handles: drag a corner or an edge to resize it, drag the
/// round knob on top to rotate it. The degree box lives in the editor's tool row.
class OverlayCanvas extends StatefulWidget {
  const OverlayCanvas({
    super.key,
    required this.overlays,
    this.editable = false,
    this.selected,
    this.onSelect,
    this.onChanged,
  });

  final List<ClipOverlay> overlays;
  final bool editable;
  final ClipOverlay? selected;
  final ValueChanged<ClipOverlay>? onSelect;
  final VoidCallback? onChanged;

  @override
  State<OverlayCanvas> createState() => _OverlayCanvasState();
}

class _OverlayCanvasState extends State<OverlayCanvas> {
  static const double _pad = 46; // room around the item for the handles
  static const double _hit = 24; // size of a handle's grab area
  final Map<ClipOverlay, GlobalKey> _keys = {};
  // gesture start values live in the state: the widgets rebuild on every move
  double _baseScale = 1, _baseRot = 0, _d0 = 1;
  GlobalKey _key(ClipOverlay o) => _keys.putIfAbsent(o, () => GlobalKey());

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth, h = c.maxHeight;
      return Stack(clipBehavior: Clip.hardEdge, children: [
        for (final o in widget.overlays) _item(o, w, h),
      ]);
    });
  }

  Widget _content(ClipOverlay o, double w, double h) {
    if (o.isText) {
      return Text(
        o.text,
        textAlign: TextAlign.center,
        style: clipFont(o.font, h * 0.075 * o.scale, o.color).copyWith(
            shadows: const [Shadow(color: Colors.black54, blurRadius: 8)]),
      );
    }
    final width = w * 0.3 * o.scale;
    if (o.bytes != null) {
      return Image.memory(o.bytes!, width: width, fit: BoxFit.contain);
    }
    return Image.network(Api.instance.absolute(o.url ?? ''),
        headers: Api.instance.headers,
        width: width,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => const SizedBox.shrink());
  }

  Offset? _centre(ClipOverlay o) {
    final rb = _key(o).currentContext?.findRenderObject() as RenderBox?;
    if (rb == null || !rb.attached) return null;
    return rb.localToGlobal(rb.size.center(Offset.zero));
  }

  Widget _item(ClipOverlay o, double w, double h) {
    final content = _content(o, w, h);
    final Widget child;
    if (widget.editable) {
      final isSel = identical(o, widget.selected);
      final box = MouseRegion(
        cursor: SystemMouseCursors.move,
        child: GestureDetector(
          onTap: () => widget.onSelect?.call(o),
          onScaleStart: (_) {
            _baseScale = o.scale;
            _baseRot = o.rotation;
            widget.onSelect?.call(o);
          },
          onScaleUpdate: (d) {
            o.x = (o.x + d.focalPointDelta.dx / w).clamp(0.0, 1.0).toDouble();
            o.y = (o.y + d.focalPointDelta.dy / h).clamp(0.0, 1.0).toDouble();
            if (d.pointerCount > 1) {
              o.scale = (_baseScale * d.scale).clamp(0.3, 6.0).toDouble();
              o.rotation = _baseRot + d.rotation;
            }
            widget.onChanged?.call();
          },
          child: Container(
            key: _key(o),
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              border: Border.all(
                  color: isSel ? _accent : Colors.transparent, width: 1.5),
              borderRadius: BorderRadius.circular(6),
            ),
            child: content,
          ),
        ),
      );
      const edge = _pad - _hit / 2; // a handle sits centred on the border
      child = Transform.rotate(
        angle: o.rotation,
        child: Stack(alignment: Alignment.center, children: [
          Padding(padding: const EdgeInsets.all(_pad), child: box),
          if (isSel) ...[
            // corners
            Positioned(
                left: edge,
                top: edge,
                child:
                    _resizeHandle(o, SystemMouseCursors.resizeUpLeftDownRight)),
            Positioned(
                right: edge,
                top: edge,
                child:
                    _resizeHandle(o, SystemMouseCursors.resizeUpRightDownLeft)),
            Positioned(
                left: edge,
                bottom: edge,
                child:
                    _resizeHandle(o, SystemMouseCursors.resizeUpRightDownLeft)),
            Positioned(
                right: edge,
                bottom: edge,
                child:
                    _resizeHandle(o, SystemMouseCursors.resizeUpLeftDownRight)),
            // edges
            Positioned(
                top: edge,
                left: 0,
                right: 0,
                child: Center(
                    child: _resizeHandle(o, SystemMouseCursors.resizeUpDown,
                        edgeHandle: true))),
            Positioned(
                bottom: edge,
                left: 0,
                right: 0,
                child: Center(
                    child: _resizeHandle(o, SystemMouseCursors.resizeUpDown,
                        edgeHandle: true))),
            Positioned(
                left: edge,
                top: 0,
                bottom: 0,
                child: Center(
                    child: _resizeHandle(o, SystemMouseCursors.resizeLeftRight,
                        edgeHandle: true))),
            Positioned(
                right: edge,
                top: 0,
                bottom: 0,
                child: Center(
                    child: _resizeHandle(o, SystemMouseCursors.resizeLeftRight,
                        edgeHandle: true))),
            // rotate
            Positioned(
                top: 2, left: 0, right: 0, child: Center(child: _knob(o))),
          ],
        ]),
      );
    } else {
      child = IgnorePointer(
          child: Transform.rotate(angle: o.rotation, child: content));
    }
    return Positioned(
      left: o.x * w,
      top: o.y * h,
      child: FractionalTranslation(
          translation: const Offset(-0.5, -0.5), child: child),
    );
  }

  /// Drag a corner or an edge: the size follows how far the pointer is from the
  /// item's centre, so pulling outwards grows it and pushing inwards shrinks it.
  Widget _resizeHandle(ClipOverlay o, MouseCursor cursor,
      {bool edgeHandle = false}) {
    double dist(Offset g) {
      final c = _centre(o);
      return c == null ? _d0 : (g - c).distance;
    }

    return MouseRegion(
      cursor: cursor,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (d) {
          _baseScale = o.scale;
          _d0 = math.max(12.0, dist(d.globalPosition));
        },
        onPanUpdate: (d) {
          o.scale = (_baseScale * dist(d.globalPosition) / _d0)
              .clamp(0.3, 6.0)
              .toDouble();
          widget.onChanged?.call();
        },
        child: SizedBox(
          width: _hit,
          height: _hit,
          child: Center(
            child: Container(
              width: edgeHandle ? 10 : 13,
              height: edgeHandle ? 10 : 13,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(edgeHandle ? 5 : 3),
                border: Border.all(color: _accent, width: 2),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Hold and turn: the angle follows the pointer around the item's centre.
  Widget _knob(ClipOverlay o) {
    return MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (d) {
          final c = _centre(o);
          if (c == null) return;
          final a = math.atan2(
                  d.globalPosition.dy - c.dy, d.globalPosition.dx - c.dx) +
              math.pi / 2;
          var deg = (a * 180 / math.pi + 180) % 360 - 180;
          final snap = (deg / 45).round() * 45.0;
          if ((deg - snap).abs() < 2) deg = snap; // clicks into 0, 45, 90 ...
          o.rotation = deg * math.pi / 180;
          widget.onChanged?.call();
        },
        child: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: _accent,
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 1.5),
          ),
          child: const Icon(Icons.rotate_right_rounded,
              size: 15, color: Colors.white),
        ),
      ),
    );
  }
}

class _DegField extends StatefulWidget {
  const _DegField({super.key, required this.degrees, required this.onSubmit});
  final int degrees;
  final ValueChanged<double> onSubmit;

  @override
  State<_DegField> createState() => _DegFieldState();
}

class _DegFieldState extends State<_DegField> {
  late final TextEditingController _ctl =
      TextEditingController(text: '${widget.degrees}');
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _apply(_ctl.text);
    });
  }

  @override
  void didUpdateWidget(_DegField old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus) _ctl.text = '${widget.degrees}';
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _apply(String v) {
    final d = double.tryParse(v.trim());
    if (d != null) widget.onSubmit(d);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 74,
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(170),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: _accent.withAlpha(180)),
      ),
      child: Row(children: [
        Expanded(
          child: TextField(
            controller: _ctl,
            focusNode: _focus,
            textAlign: TextAlign.right,
            keyboardType: const TextInputType.numberWithOptions(
                signed: true, decimal: true),
            style: bodyStyle(13, weight: FontWeight.w800),
            onSubmitted: _apply,
            decoration: const InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: EdgeInsets.zero,
            ),
          ),
        ),
        Text('\u00B0', style: bodyStyle(13, weight: FontWeight.w800)),
      ]),
    );
  }
}

// ============================================================== clip editor

Future<void> openClipEditor(BuildContext context) async {
  final hub = PlayerHub.instance;
  if (!hub.hasMedia || hub.duration <= Duration.zero) return;
  if (hub.currentPath.isEmpty) {
    hub.flash('This video cannot be clipped',
        icon: Icons.error_outline_rounded);
    return;
  }
  final wasPlaying = hub.playing;
  hub.clipEditorOpen = true;
  hub.player.pause();
  String? posted;
  try {
    posted = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: false,
      barrierLabel: 'Clip',
      barrierColor: Colors.black87,
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (_, __, ___) => ClipEditor(
        category: hub.item!.category,
        path: hub.currentPath,
        title: hub.title,
        previewUrl: hub.isLocal
            ? hub.localFile!
            : Api.instance.streamUrl(hub.item!.category, hub.currentPath),
        position: hub.position.value.inMilliseconds / 1000,
        duration: hub.duration.inMilliseconds / 1000,
      ),
      transitionBuilder: (_, a, __, child) => FadeTransition(
        opacity: CurvedAnimation(parent: a, curve: Curves.easeOut),
        child: ScaleTransition(
            scale: Tween(begin: 0.96, end: 1.0).animate(
                CurvedAnimation(parent: a, curve: Curves.easeOutCubic)),
            child: child),
      ),
    );
  } finally {
    hub.clipEditorOpen = false;
  }
  if (posted != null) hub.flash(posted, icon: Icons.check_circle_rounded);
  if (wasPlaying) hub.player.play();
}

class ClipEditor extends StatefulWidget {
  const ClipEditor({
    super.key,
    required this.category,
    required this.path,
    required this.title,
    required this.previewUrl,
    required this.position,
    required this.duration,
  });

  final String category;
  final String path;
  final String title;
  final String previewUrl;
  final double position; // seconds, where the main player was paused
  final double duration;

  @override
  State<ClipEditor> createState() => _ClipEditorState();
}

class _ClipEditorState extends State<ClipEditor> {
  final Player _p = Player();
  late final VideoController _vc = VideoController(_p);
  final _caption = TextEditingController();
  final _captionFocus = FocusNode();
  final List<ClipOverlay> _overlays = [];
  ClipOverlay? _sel;

  late double _winStart; // the window is the last 2 minutes before the pause
  late double _winEnd;
  late double _start;
  late double _end;
  double _now = 0;
  bool _dragging = false;
  bool _scrubbingHead = false;
  bool _dropping = false;
  bool _busy = false;
  bool _playing = true;
  bool _muted = false;
  bool _stickerTrayOpen = false;
  bool _resume = true;
  DateTime _lastSeek = DateTime.fromMillisecondsSinceEpoch(0);
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<bool>? _playSub;

  bool get _isTyping {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    var found = false;
    ctx.visitAncestorElements((el) {
      if (el.widget is EditableText) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  bool _onEditorKey(KeyEvent event) {
    if ((event is! KeyDownEvent && event is! KeyRepeatEvent) || !mounted) {
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    if (_isTyping) return false;

    final key = event.logicalKey;
    if (event is KeyDownEvent) {
      if (key == LogicalKeyboardKey.space) {
        _p.playOrPause();
        return true;
      }
      if (key == LogicalKeyboardKey.escape && !_busy) {
        Navigator.of(context).pop();
        return true;
      }
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      final forward = key == LogicalKeyboardKey.arrowRight;
      if (_playing) _p.pause();
      final native = _p.platform;
      if (native is NativePlayer) {
        try {
          (native as dynamic)
              .command([forward ? 'frame-step' : 'frame-back-step']);
        } catch (_) {}
        Future.delayed(const Duration(milliseconds: 40), () {
          if (!mounted) return;
          final s = (_p.state.position.inMilliseconds / 1000.0)
              .clamp(_start, _end)
              .toDouble();
          setState(() => _now = s);
        });
      } else {
        const frameSec = 1.0 / 24.0;
        final target = (_now + (forward ? frameSec : -frameSec))
            .clamp(_start, _end)
            .toDouble();
        _seekTo(target);
        setState(() => _now = target);
      }
      return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onEditorKey);
    _captionFocus.addListener(() {
      if (mounted) setState(() {});
    });
    _winEnd = math.min(widget.duration,
        math.max(widget.position, math.min(kClipMin, widget.duration)));
    _winStart = math.max(0, _winEnd - kClipMax);
    _end = _winEnd;
    _start =
        math.max(_winStart, _winEnd - 30); // a 30 second clip to begin with
    _now = _start;
    _p.setVolume(100);
    _playSub = _p.stream.playing.listen((v) {
      if (mounted) setState(() => _playing = v);
    });
    _p.open(Media(widget.previewUrl,
        httpHeaders: (!kIsWeb && widget.previewUrl.startsWith('http'))
            ? Api.instance.headers
            : null,
        start: Duration(milliseconds: (_start * 1000).round())));
    _posSub = _p.stream.position.listen((d) {
      final s = d.inMilliseconds / 1000;
      if (_dragging) return;
      if (s >= _end || s < _start - 1) {
        _p.seek(Duration(milliseconds: (_start * 1000).round()));
      }
      if (mounted) setState(() => _now = s.clamp(_start, _end).toDouble());
    });
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onEditorKey);
    _posSub?.cancel();
    _playSub?.cancel();
    _captionFocus.dispose();
    _caption.dispose();
    _p.dispose();
    super.dispose();
  }

  void _seekTo(double s) => _p.seek(Duration(milliseconds: (s * 1000).round()));

  // ------------------------------------------------------------------ trim

  /// Seeking the preview on every pixel of a drag floods the stream, so it is
  /// limited to a few seeks a second while dragging.
  void _seekThrottled(double s) {
    final now = DateTime.now();
    if (now.difference(_lastSeek).inMilliseconds < 90) return;
    _lastSeek = now;
    _seekTo(s);
  }

  void _moveStart(double s) {
    _start = s.clamp(_winStart, _end - kClipMin).toDouble();
    _now = _start;
    _seekThrottled(_start);
    setState(() {});
  }

  void _moveEnd(double s) {
    _end = s.clamp(_start + kClipMin, _winEnd).toDouble();
    _now = _end;
    _seekThrottled(math.max(_start, _end - 0.5));
    setState(() {});
  }

  /// Slide the whole clip (same length) along the window.
  void _moveBoth(double delta) {
    final len = _end - _start;
    _start = (_start + delta).clamp(_winStart, _winEnd - len).toDouble();
    _end = _start + len;
    _now = _start;
    _seekThrottled(_start);
    setState(() {});
  }

  void _trimStart(bool dragging) {
    _dragging = dragging;
    if (dragging) {
      _resume = _playing;
      _p.pause();
    } else {
      _seekTo(_start);
      if (_resume) _p.play();
    }
  }

  // --------------------------------------------------------------- overlays

  Future<void> _addText([ClipOverlay? existing]) async {
    final result = await _textDialog(existing);
    if (result == null) return;
    setState(() {
      if (existing == null) _overlays.add(result);
      _sel = result;
    });
  }

  Future<ClipOverlay?> _textDialog(ClipOverlay? existing) {
    final ctl = TextEditingController(text: existing?.text ?? '');
    var font = existing?.font ?? kClipFonts.first;
    var color = existing?.color ?? Colors.white;
    return showDialog<ClipOverlay>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: Text(existing == null ? 'Add text' : 'Edit text',
              style: displayStyle(18)),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      height: 96,
                      width: double.infinity,
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                          color: const Color(0xFF3A3A46),
                          borderRadius: BorderRadius.circular(12)),
                      child: Text(ctl.text.isEmpty ? 'Preview' : ctl.text,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: clipFont(font, 30, color).copyWith(
                              shadows: const [
                                Shadow(color: Colors.black54, blurRadius: 8)
                              ])),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: ctl,
                      autofocus: true,
                      maxLines: 2,
                      onChanged: (_) => setD(() {}),
                      decoration:
                          const InputDecoration(hintText: 'Type something'),
                    ),
                    const SizedBox(height: 16),
                    Text('Font - swipe to browse',
                        style: bodyStyle(12.5,
                            weight: FontWeight.w800, color: AppColors.textDim)),
                    const SizedBox(height: 8),
                    _FontStrip(
                        selected: font,
                        color: color,
                        onPick: (f) => setD(() => font = f)),
                    const SizedBox(height: 16),
                    Text('Colour',
                        style: bodyStyle(12.5,
                            weight: FontWeight.w800, color: AppColors.textDim)),
                    const SizedBox(height: 8),
                    _ColorPicker(
                        color: color, onChanged: (c) => setD(() => color = c)),
                  ]),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                final t = ctl.text.trim();
                if (t.isEmpty) return;
                if (existing != null) {
                  existing
                    ..text = t
                    ..font = font
                    ..color = color;
                  Navigator.pop(ctx, existing);
                } else {
                  Navigator.pop(
                      ctx, ClipOverlay.text(text: t, font: font, color: color));
                }
              },
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  static const _imageExt = ['png', 'jpg', 'jpeg', 'webp', 'gif'];

  Future<void> _addImageFile(String path) async {
    final ext = path.split('.').last.toLowerCase();
    if (!_imageExt.contains(ext)) {
      _toast('That is not an image');
      return;
    }
    Uint8List bytes;
    try {
      bytes = await File(path).readAsBytes();
    } catch (_) {
      _toast('Could not read the image');
      return;
    }
    if (bytes.length > 6 * 1024 * 1024) {
      _toast('Image is too big (6 MB max)');
      return;
    }
    final o = ClipOverlay.image(bytes: bytes);
    setState(() {
      _overlays.add(o);
      _sel = o;
    });
  }

  Future<void> _pickImage() async {
    final r = await FilePicker.pickFiles(
        type: FileType.custom, allowedExtensions: _imageExt);
    final p = r.isEmpty ? null : r.first.path;
    if (p == null) return;
    if (kIsWeb) {
      try {
        final bytes = (await http.get(Uri.parse(p))).bodyBytes;
        if (bytes.length > 6 * 1024 * 1024) {
          _toast('Image is too big (6 MB max)');
          return;
        }
        final o = ClipOverlay.image(bytes: bytes);
        setState(() {
          _overlays.add(o);
          _sel = o;
        });
      } catch (_) {
        _toast('Could not read the image');
      }
      return;
    }
    await _addImageFile(p);
  }

  void _addStickerOverlay(SavedSticker st) {
    SocialService.instance.bumpRecentSticker(st.url);
    final o = ClipOverlay.image(url: st.url);
    setState(() {
      _overlays.add(o);
      _sel = o;
      _stickerTrayOpen = false;
    });
  }

  Widget _clipStickerTile(SavedSticker st) {
    final fullUrl = st.url.startsWith('http')
        ? st.url
        : Api.instance.uri(st.url).toString();
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _addStickerOverlay(st),
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(70),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white.withAlpha(28)),
          ),
          child: Image.network(fullUrl,
              headers: Api.instance.headers,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => const Icon(
                  Icons.broken_image_outlined,
                  size: 18,
                  color: Colors.white38)),
        ),
      ),
    );
  }

  Widget _clipStickerGrid({double? height}) {
    final svc = SocialService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final recent = svc.recentStickers.take(19).toList();
        final favs = svc.stickers;
        final isPhone = MediaQuery.of(context).size.width < 780;
        return Container(
          height: height,
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          decoration: BoxDecoration(
            color: Colors.white.withAlpha(14),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _accent.withAlpha(95)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(
                      parent: AlwaysScrollableScrollPhysics()),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (recent.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 5),
                          child: Text('RECENT',
                              style: bodyStyle(9.5,
                                      weight: FontWeight.w800,
                                      color: Colors.white54)
                                  .copyWith(letterSpacing: 1.1)),
                        ),
                      GridView.builder(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: isPhone ? 5 : 6,
                          mainAxisSpacing: 6,
                          crossAxisSpacing: 6,
                        ),
                        itemCount: recent.length + 1,
                        itemBuilder: (_, i) {
                          if (i == 0) {
                            return GestureDetector(
                              onTap: () async {
                                setState(() => _stickerTrayOpen = false);
                                await _pickImage();
                              },
                              child: Container(
                                decoration: BoxDecoration(
                                  color: _accent.withAlpha(35),
                                  borderRadius: BorderRadius.circular(12),
                                  border:
                                      Border.all(color: _accent.withAlpha(140)),
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    const Icon(Icons.add_rounded,
                                        size: 20, color: Colors.white),
                                    Text('New',
                                        style: bodyStyle(10,
                                            weight: FontWeight.w800)),
                                  ],
                                ),
                              ),
                            );
                          }
                          return _clipStickerTile(recent[i - 1]);
                        },
                      ),
                      if (favs.isNotEmpty) ...[
                        const Divider(height: 14, color: Colors.white24),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 5),
                          child: Text('FAVORITES (${favs.length})',
                              style: bodyStyle(9.5,
                                      weight: FontWeight.w800,
                                      color: Colors.white54)
                                  .copyWith(letterSpacing: 1.1)),
                        ),
                        GridView.builder(
                          shrinkWrap: true,
                          physics: const NeverScrollableScrollPhysics(),
                          gridDelegate:
                              SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: isPhone ? 5 : 6,
                            mainAxisSpacing: 6,
                            crossAxisSpacing: 6,
                          ),
                          itemCount: favs.length,
                          itemBuilder: (_, i) => _clipStickerTile(favs[i]),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _toast(String m) => SocialService.instance.toast(m);

  // ----------------------------------------------------------------- output

  /// Uploads dropped images first, then builds what the server stores.
  Future<Map<String, dynamic>> _payload({required bool chat}) async {
    for (final o in _overlays) {
      if (!o.isText && o.url == null && o.bytes != null) {
        final j = await Api.instance.postJson('/api/stories/image',
            {'name': 'image.png', 'data': base64Encode(o.bytes!)});
        o.url = '${j['url']}';
      }
    }
    return {
      'category': widget.category,
      'path': widget.path,
      'title': widget.title,
      // to a friend it is a message on the embed, on a story it is the caption
      if (chat)
        'message': _caption.text.trim()
      else
        'caption': _caption.text.trim(),
      'start': _start,
      'end': _end,
      'overlays': [for (final o in _overlays) o.toJson()],
    };
  }

  Future<void> _post() async {
    setState(() => _busy = true);
    try {
      await Api.instance.postJson('/api/stories', await _payload(chat: false));
      storiesVersion.value++;
      if (mounted) Navigator.pop(context, 'Added to your story');
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        _toast('Could not post the story');
      }
    }
  }

  Future<void> _send() async {
    setState(() => _busy = true);
    try {
      final payload = await _payload(chat: true);
      if (!mounted) return;
      final count = await pickFriendAndSend(context, payload);
      if (count != null && count > 0 && mounted) {
        Navigator.pop(
          context,
          count == 1 ? 'Clip sent to 1 friend' : 'Clip sent to $count friends',
        );
      } else if (mounted) {
        setState(() => _busy = false);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        _toast('Could not send the clip');
      }
    }
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final len = _end - _start;
    final mq = MediaQuery.of(context);
    final isLandscapePhone =
        mq.size.width > mq.size.height && mq.size.height < 520;
    final isPhone = mq.size.width < 780 || mq.size.height < 520;
    final header = Row(children: [
      Text('Create a clip', style: displayStyle(isPhone ? 15.5 : 22)),
      SizedBox(width: isPhone ? 8 : 14),
      Expanded(
        child: Text(widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: bodyStyle(isPhone ? 11.5 : 14, color: AppColors.textDim)),
      ),
      IconButton(
          visualDensity:
              isPhone ? VisualDensity.compact : VisualDensity.standard,
          onPressed: _busy ? null : () => Navigator.pop(context),
          icon: Icon(Icons.close_rounded, size: isPhone ? 20 : 24)),
    ]);
    final timeLabels = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 48),
      child: Row(children: [
        Text(_fmt(_start),
            style: bodyStyle(isPhone ? 11 : 13, color: AppColors.textDim)),
        const Spacer(),
        Text('${len.round()}s clip (max ${kClipMax.round()}s)',
            style: bodyStyle(isPhone ? 11 : 13, weight: FontWeight.w800)),
        const Spacer(),
        Text(_fmt(_end),
            style: bodyStyle(isPhone ? 11 : 13, color: AppColors.textDim)),
      ]),
    );

    return Material(
      color: Colors.transparent,
      child: SafeArea(
        child: OverflowBox(
          alignment: Alignment.center,
          minHeight: mq.size.height - mq.padding.vertical,
          maxHeight: mq.size.height - mq.padding.vertical + mq.viewInsets.bottom,
          child: DropTarget(
            onDragEntered: (_) => setState(() => _dropping = true),
            onDragExited: (_) => setState(() => _dropping = false),
            onDragDone: (d) {
              setState(() => _dropping = false);
              for (final f in d.files) {
                _addImageFile(f.path);
              }
            },
            child: Center(
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: 1000, maxHeight: 820),
                child: Padding(
                  padding: EdgeInsets.all(isPhone ? 6 : 24),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(isPhone ? 18 : 28),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                      child: Container(
                        padding: EdgeInsets.all(isPhone ? 10 : 22),
                        decoration: BoxDecoration(
                          color: const Color(0xE6101015),
                          borderRadius:
                              BorderRadius.circular(isPhone ? 18 : 28),
                          border: Border.all(color: Colors.white.withAlpha(60)),
                        ),
                        child: isLandscapePhone
                            ? Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Expanded(
                                    flex: 6,
                                    child: Center(child: _stage()),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    flex: 5,
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        header,
                                        _tools(),
                                        Expanded(
                                          child: Padding(
                                            padding:
                                                const EdgeInsets.only(top: 6),
                                            child: AnimatedSwitcher(
                                              duration: const Duration(
                                                  milliseconds: 220),
                                              child: _stickerTrayOpen
                                                  ? KeyedSubtree(
                                                      key: const ValueKey(
                                                          'stickers_land'),
                                                      child: _clipStickerGrid(),
                                                    )
                                                  : Column(
                                                      key: const ValueKey(
                                                          'controls_land'),
                                                      mainAxisAlignment:
                                                          MainAxisAlignment
                                                              .spaceBetween,
                                                      children: [
                                                        Column(
                                                          mainAxisSize:
                                                              MainAxisSize.min,
                                                          children: [
                                                            const SizedBox(
                                                                height: 14),
                                                            _trimBar(),
                                                            const SizedBox(
                                                                height: 4),
                                                            timeLabels,
                                                          ],
                                                        ),
                                                        _actions(),
                                                      ],
                                                    ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              )
                            : Column(children: [
                                header,
                                SizedBox(height: isPhone ? 6 : 12),
                                Expanded(child: Center(child: _stage())),
                                SizedBox(height: isPhone ? 6 : 12),
                                _tools(),
                                AnimatedSwitcher(
                                  duration: const Duration(milliseconds: 220),
                                  child: _stickerTrayOpen
                                      ? Padding(
                                          key: const ValueKey('stickers_port'),
                                          padding:
                                              const EdgeInsets.only(top: 8),
                                          child: _clipStickerGrid(
                                              height: isPhone ? 165 : 220),
                                        )
                                      : Column(
                                          key: const ValueKey('controls_port'),
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(height: isPhone ? 14 : 22),
                                            _trimBar(),
                                            const SizedBox(height: 4),
                                            timeLabels,
                                            SizedBox(height: isPhone ? 8 : 14),
                                            _actions(),
                                          ],
                                        ),
                                ),
                              ]),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _stage() {
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(fit: StackFit.expand, children: [
          const ColoredBox(color: Colors.black),
          Video(
            controller: _vc,
            controls: NoVideoControls,
            subtitleViewConfiguration:
                const SubtitleViewConfiguration(visible: false),
          ),
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => setState(() => _sel = null),
            child: OverlayCanvas(
              overlays: _overlays,
              editable: true,
              selected: _sel,
              onSelect: (o) => setState(() => _sel = o),
              onChanged: () => setState(() {}),
            ),
          ),
          if (_dropping)
            ColoredBox(
              color: Colors.black54,
              child: Center(
                  child: Text('Drop to add the image',
                      style: bodyStyle(18, weight: FontWeight.w800))),
            ),
        ]),
      ),
    );
  }

  Widget _tools() {
    final s = _sel;
    final isPhone = MediaQuery.of(context).size.width < 780;
    final deg = s == null
        ? 0
        : ((s.rotation * 180 / math.pi + 180) % 360 - 180).round();
    return SizedBox(
      height: isPhone ? 38 : 44,
      child: Row(children: [
        IconButton(
            visualDensity:
                isPhone ? VisualDensity.compact : VisualDensity.standard,
            tooltip: _playing ? 'Pause' : 'Play',
            onPressed: _p.playOrPause,
            icon: Icon(
                _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: isPhone ? 20 : 24)),
        IconButton(
            visualDensity:
                isPhone ? VisualDensity.compact : VisualDensity.standard,
            tooltip: _muted ? 'Unmute' : 'Mute',
            onPressed: () {
              setState(() => _muted = !_muted);
              _p.setVolume(_muted ? 0 : 100);
            },
            icon: Icon(
                _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                size: isPhone ? 20 : 24)),
        const SizedBox(width: 8),
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [
                if (s != null) ...[
                  if (s.isText)
                    IconButton(
                        tooltip: 'Edit text',
                        onPressed: () => _addText(s),
                        icon: const Icon(Icons.edit_rounded)),
                  const Tooltip(
                    message:
                        'Rotation (drag the knob on the item, or type a number)',
                    child: Icon(Icons.rotate_right_rounded, size: 18),
                  ),
                  const SizedBox(width: 6),
                  _DegField(
                    key: ObjectKey(s),
                    degrees: deg,
                    onSubmit: (v) =>
                        setState(() => s.rotation = v * math.pi / 180),
                  ),
                  IconButton(
                      tooltip: 'Delete',
                      onPressed: () => setState(() {
                            _overlays.remove(s);
                            _sel = null;
                          }),
                      icon: const Icon(Icons.delete_outline_rounded,
                          color: Colors.redAccent)),
                  const SizedBox(width: 10),
                ],
                IconButton(
                    tooltip: 'Add text',
                    onPressed: _addText,
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white12,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.text_fields_rounded)),
                const SizedBox(width: 6),
                IconButton(
                    tooltip: 'Add image',
                    onPressed: _pickImage,
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white12,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.image_outlined)),
                const SizedBox(width: 6),
                IconButton(
                    tooltip:
                        _stickerTrayOpen ? 'Close stickers' : 'Add sticker',
                    onPressed: () {
                      setState(() => _stickerTrayOpen = !_stickerTrayOpen);
                      if (_stickerTrayOpen &&
                          SocialService.instance.stickers.isEmpty &&
                          SocialService.instance.recentStickers.isEmpty) {
                        unawaited(SocialService.instance.loadStickers());
                      }
                    },
                    style: IconButton.styleFrom(
                      backgroundColor: _stickerTrayOpen
                          ? _accent.withAlpha(90)
                          : Colors.white12,
                      foregroundColor: Colors.white,
                    ),
                    icon: Icon(
                        _stickerTrayOpen
                            ? Icons.close_rounded
                            : Icons.sticky_note_2_rounded,
                        color: _stickerTrayOpen ? _accent : Colors.white)),
              ]),
            ),
          ),
        ),
      ]),
    );
  }

  /// The bar covers the last 2 minutes. Drag either line to move that end, or
  /// drag the middle to slide the whole clip along (same length).
  Widget _trimBar() {
    final isPhone = MediaQuery.of(context).size.width < 780;
    final pillAreaH = isPhone ? 34.0 : 28.0;
    final barH = isPhone ? 38.0 : 50.0;
    return SizedBox(
      height: barH + pillAreaH,
      child: LayoutBuilder(builder: (context, c) {
        const pad = 48.0;
        final tw = math.max(1.0, c.maxWidth - pad * 2);
        final span = math.max(1.0, _winEnd - _winStart);
        double px(double s) => pad + (s - _winStart) / span * tw;
        double dsec(double dx) => dx / tw * span;
        const hw = 32.0;

        Widget handle({required bool isStart}) {
          return Positioned(
            left: px(isStart ? _start : _end) - hw / 2,
            top: pillAreaH,
            bottom: 0,
            width: hw,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeLeftRight,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _trimStart(true),
                onHorizontalDragUpdate: (d) {
                  final dt = dsec(d.delta.dx);
                  if (isStart) {
                    _moveStart(_start + dt);
                  } else {
                    _moveEnd(_end + dt);
                  }
                },
                onHorizontalDragEnd: (_) => _trimStart(false),
                onHorizontalDragCancel: () => _trimStart(false),
                child: Center(
                  child: Container(
                    width: 8,
                    decoration: BoxDecoration(
                      color: _accent,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: Colors.white, width: 1.2),
                      boxShadow: [
                        BoxShadow(color: _accent.withAlpha(120), blurRadius: 10)
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        return Stack(clipBehavior: Clip.none, children: [
          Positioned(
            left: pad,
            right: pad,
            top: pillAreaH + 10,
            bottom: 10,
            child: Container(
              decoration: BoxDecoration(
                  color: Colors.white12,
                  borderRadius: BorderRadius.circular(8)),
            ),
          ),
          // the middle: grab it to slide the clip
          Positioned(
            left: px(_start),
            width: math.max(0, px(_end) - px(_start)),
            top: pillAreaH + 10,
            bottom: 10,
            child: MouseRegion(
              cursor: SystemMouseCursors.grab,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _trimStart(true),
                onHorizontalDragUpdate: (d) => _moveBoth(dsec(d.delta.dx)),
                onHorizontalDragEnd: (_) => _trimStart(false),
                onHorizontalDragCancel: () => _trimStart(false),
                child: Container(
                  decoration: BoxDecoration(
                    color: _accent.withAlpha(70),
                    borderRadius: BorderRadius.circular(8),
                    border: const Border.symmetric(
                        horizontal: BorderSide(color: _accent, width: 2)),
                  ),
                  child: const Center(
                      child: Icon(Icons.drag_indicator_rounded,
                          size: 18, color: Colors.white54)),
                ),
              ),
            ),
          ),
          Positioned(
            left: px(_now) - 1,
            top: pillAreaH + 4,
            bottom: 6,
            width: 2,
            child: const IgnorePointer(child: ColoredBox(color: Colors.white)),
          ),
          Positioned(
            left: px(_now) - 48,
            top: 0,
            width: 96,
            height: pillAreaH,
            child: MouseRegion(
              cursor: SystemMouseCursors.grab,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) {
                  setState(() => _scrubbingHead = true);
                  _trimStart(true);
                },
                onPointerMove: (e) {
                  final next =
                      (_now + dsec(e.delta.dx)).clamp(_start, _end).toDouble();
                  setState(() => _now = next);
                  _seekThrottled(next);
                },
                onPointerUp: (_) {
                  setState(() => _scrubbingHead = false);
                  _dragging = false;
                  _seekTo(_now);
                  if (_resume) _p.play();
                },
                onPointerCancel: (_) {
                  setState(() => _scrubbingHead = false);
                  _dragging = false;
                  if (_resume) _p.play();
                },
                child: Center(
                  child: AnimatedScale(
                    scale: _scrubbingHead ? 1.12 : 1.0,
                    duration: const Duration(milliseconds: 140),
                    curve: Curves.easeOutBack,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 4, vertical: 2.5),
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [Color(0x3EFFFFFF), Color(0x34E040FB)],
                            ),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: _scrubbingHead
                                  ? Colors.white
                                  : const Color(0x5AFFFFFF),
                              width: 1.2,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.more_vert_rounded,
                                  size: 12, color: Colors.white54),
                              Text(
                                _fmtFrame(_now),
                                style: bodyStyle(10.5,
                                    weight: FontWeight.w800,
                                    color: Colors.white),
                              ),
                              const Icon(Icons.more_vert_rounded,
                                  size: 12, color: Colors.white54),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          handle(isStart: true),
          handle(isStart: false),
        ]);
      }),
    );
  }

  /// One text box, two one-click buttons: the text is the message when it goes to
  /// a friend and the caption when it goes to your story.
  void _insertCaptionEmoji(String emoji) {
    final text = _caption.text;
    final sel = _caption.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final next = text.replaceRange(start, end, emoji);
    if (next.characters.length > 140) return;
    _caption.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + emoji.length),
    );
  }

  Widget _captionEmojiStrip(bool isPhone) {
    final sz = isPhone ? 28.0 : 32.0;
    return SizedBox(
      height: sz,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          scrollbars: false,
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.stylus,
          },
        ),
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          itemCount: _kClipReactionEmojis.length,
          separatorBuilder: (_, __) => const SizedBox(width: 5),
          itemBuilder: (_, i) {
            final emoji = _kClipReactionEmojis[i];
            return MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => _insertCaptionEmoji(emoji),
                child: Container(
                  width: sz,
                  height: sz,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Colors.white.withAlpha(14),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white.withAlpha(24)),
                  ),
                  child: Text(
                    emoji,
                    style: TextStyle(fontSize: isPhone ? 15 : 17, height: 1.1),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _actions() {
    final mq = MediaQuery.of(context);
    final isPhone = mq.size.width < 780 || mq.size.height < 520;
    final kbLift = (isPhone && _captionFocus.hasFocus) ? mq.viewInsets.bottom : 0.0;
    final btnSz = isPhone ? 40.0 : 48.0;
    final bar = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(children: [
          Expanded(
            child: TextField(
              controller: _caption,
              focusNode: _captionFocus,
              maxLength: 140,
              style: bodyStyle(isPhone ? 13 : 13.5),
              onTapOutside: (_) => FocusScope.of(context).unfocus(),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: Colors.white.withAlpha(18),
                hintText: isPhone
                    ? 'Caption or message...'
                    : 'Add a caption or message (optional)',
                hintStyle:
                    bodyStyle(isPhone ? 12.5 : 13, color: Colors.white54),
                counterText: '',
                contentPadding: EdgeInsets.symmetric(
                    horizontal: isPhone ? 12 : 14, vertical: isPhone ? 10 : 12),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide(color: Colors.white.withAlpha(38)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: const BorderSide(color: _accent, width: 1.4),
                ),
                prefixIcon: Icon(Icons.chat_bubble_outline_rounded,
                    size: isPhone ? 18 : 20, color: Colors.white70),
              ),
            ),
          ),
          SizedBox(width: isPhone ? 8 : 14),
          if (_busy)
            const SizedBox(
                width: 26,
                height: 26,
                child:
                    CircularProgressIndicator(strokeWidth: 3, color: _accent))
          else ...[
            IconButton(
              tooltip: 'Send to a friend',
              onPressed: _send,
              iconSize: isPhone ? 20 : 24,
              style: IconButton.styleFrom(
                minimumSize: Size(btnSz, btnSz),
                backgroundColor: Colors.white12,
                foregroundColor: Colors.white,
              ),
              icon: const Icon(Icons.send_rounded),
            ),
            SizedBox(width: isPhone ? 6 : 8),
            IconButton.filled(
              tooltip: 'Add to story',
              onPressed: _post,
              iconSize: isPhone ? 22 : 26,
              style: IconButton.styleFrom(minimumSize: Size(btnSz, btnSz)),
              icon: const Icon(Icons.add_circle_outline_rounded),
            ),
          ],
        ]),
        SizedBox(height: isPhone ? 6 : 8),
        _captionEmojiStrip(isPhone),
      ],
    );
    if (kbLift <= 0) return bar;
    return Transform.translate(
      offset: Offset(0, -kbLift),
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: const Color(0xF0101015),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: _accent.withAlpha(140), width: 1.2),
          boxShadow: const [
            BoxShadow(color: Colors.black87, blurRadius: 18, offset: Offset(0, 6)),
          ],
        ),
        child: bar,
      ),
    );
  }
}

// ======================================================= font + colour pickers

/// One row of font samples. Swipe (or drag with the mouse) to browse, tap to pick.
class _FontStrip extends StatefulWidget {
  const _FontStrip(
      {required this.selected, required this.onPick, required this.color});
  final String selected;
  final Color color;
  final ValueChanged<String> onPick;

  @override
  State<_FontStrip> createState() => _FontStripState();
}

class _FontStripState extends State<_FontStrip> {
  static const double _w = 96, _gap = 10;
  late final ScrollController _sc;

  @override
  void initState() {
    super.initState();
    final i = math.max(0, kClipFonts.indexOf(widget.selected));
    _sc = ScrollController(
        initialScrollOffset: math.max(0.0, i * (_w + _gap) - 180));
  }

  @override
  void dispose() {
    _sc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 84,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          scrollbars: false,
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.stylus,
          },
        ),
        child: ListView.separated(
          controller: _sc,
          scrollDirection: Axis.horizontal,
          itemCount: kClipFonts.length,
          separatorBuilder: (_, __) => const SizedBox(width: _gap),
          itemBuilder: (_, i) {
            final f = kClipFonts[i];
            final on = f == widget.selected;
            return GestureDetector(
              onTap: () => widget.onPick(f),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Container(
                  width: _w,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  decoration: BoxDecoration(
                    color: on ? _accent.withAlpha(60) : const Color(0xFF3A3A46),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                        color: on ? _accent : Colors.white24,
                        width: on ? 2 : 1),
                  ),
                  child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text('Aa',
                            maxLines: 1,
                            style: clipFont(f, 28, widget.color).copyWith(
                                shadows: const [
                                  Shadow(color: Colors.black54, blurRadius: 4)
                                ])),
                        const SizedBox(height: 4),
                        Text(f,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(9.5, color: Colors.white70)),
                      ]),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Any colour: drag in the square (saturation / brightness), drag the rainbow bar
/// (hue), or type a hex code. A few quick colours sit underneath.
class _ColorPicker extends StatefulWidget {
  const _ColorPicker({required this.color, required this.onChanged});
  final Color color;
  final ValueChanged<Color> onChanged;

  @override
  State<_ColorPicker> createState() => _ColorPickerState();
}

class _ColorPickerState extends State<_ColorPicker> {
  late HSVColor _hsv = HSVColor.fromColor(widget.color);
  late final TextEditingController _hex =
      TextEditingController(text: _hexOf(widget.color));

  static String _hexOf(Color c) =>
      (c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase();

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor v, {bool fromHex = false}) {
    setState(() => _hsv = v);
    final c = v.toColor();
    if (!fromHex) _hex.text = _hexOf(c);
    widget.onChanged(c);
  }

  @override
  Widget build(BuildContext context) {
    final current = _hsv.toColor();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SizedBox(
        height: 150,
        child: LayoutBuilder(builder: (context, c) {
          final w = c.maxWidth, h = c.maxHeight;
          void pick(Offset p) => _set(_hsv
              .withSaturation((p.dx / w).clamp(0.0, 1.0).toDouble())
              .withValue(1 - (p.dy / h).clamp(0.0, 1.0).toDouble()));
          return GestureDetector(
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Stack(children: [
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(colors: [
                        Colors.white,
                        HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                      ]),
                    ),
                  ),
                ),
                const Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black],
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: _hsv.saturation * w - 9,
                  top: (1 - _hsv.value) * h - 9,
                  child: IgnorePointer(
                    child: Container(
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2.5),
                        boxShadow: const [
                          BoxShadow(color: Colors.black54, blurRadius: 4)
                        ],
                      ),
                    ),
                  ),
                ),
              ]),
            ),
          );
        }),
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 22,
        child: LayoutBuilder(builder: (context, c) {
          final w = c.maxWidth;
          void pick(Offset p) =>
              _set(_hsv.withHue((p.dx / w * 360).clamp(0.0, 360.0).toDouble()));
          return GestureDetector(
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: Stack(clipBehavior: Clip.none, children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(11),
                    gradient: LinearGradient(colors: [
                      for (var i = 0; i <= 6; i++)
                        HSVColor.fromAHSV(1, i * 60.0, 1, 1).toColor()
                    ]),
                  ),
                ),
              ),
              Positioned(
                left: _hsv.hue / 360 * w - 4,
                top: -2,
                bottom: -2,
                width: 8,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(4),
                      boxShadow: const [
                        BoxShadow(color: Colors.black54, blurRadius: 3)
                      ],
                    ),
                  ),
                ),
              ),
            ]),
          );
        }),
      ),
      const SizedBox(height: 12),
      Row(children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: current,
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white54, width: 1.5),
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          width: 118,
          child: TextField(
            controller: _hex,
            maxLength: 6,
            style: bodyStyle(14, weight: FontWeight.w700),
            decoration: const InputDecoration(
                prefixText: '#', counterText: '', isDense: true),
            onChanged: (v) {
              if (v.length != 6) return;
              final n = int.tryParse(v, radix: 16);
              if (n != null) {
                _set(HSVColor.fromColor(Color(0xFF000000 | n)), fromHex: true);
              }
            },
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Wrap(spacing: 7, runSpacing: 7, children: [
            for (final q in kClipColors)
              GestureDetector(
                onTap: () => _set(HSVColor.fromColor(q)),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: q,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white38),
                    ),
                  ),
                ),
              ),
          ]),
        ),
      ]),
    ]);
  }
}

// ============================================================== stories row

/// The scroller of stories at the top of the home screen. Only your own stories
/// and your friends' stories are shown.
class StoriesRow extends StatefulWidget {
  const StoriesRow({super.key});

  @override
  State<StoriesRow> createState() => _StoriesRowState();
}

class _StoriesRowState extends State<StoriesRow> {
  List<Story> _stories = [];

  @override
  void initState() {
    super.initState();
    storiesVersion.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    storiesVersion.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    await refreshActiveStories();
    if (mounted) {
      setState(() => _stories = activeStories.value);
    }
  }

  /// Friends and yourself only (the server should also enforce this).
  bool _canSee(Story s) {
    final u = s.user.trim().toLowerCase();
    final me = Api.instance.username.trim().toLowerCase();
    if (me.isNotEmpty && u == me) return true;
    return SocialService.instance.friends
        .any((f) => !f.unknown && f.username.trim().toLowerCase() == u);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([SocialService.instance, activeStories]),
      builder: (context, _) {
        final source =
            activeStories.value.isNotEmpty ? activeStories.value : _stories;
        final stories = [
          for (final s in source)
            if (_canSee(s)) s
        ];
        if (stories.isEmpty) return const SizedBox.shrink();
        final seen = <String>{};
        final firsts = <int>[];
        for (var i = 0; i < stories.length; i++) {
          if (seen.add(stories[i].user)) firsts.add(i);
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text('Stories', style: displayStyle(26)),
            ),
            const SizedBox(height: 14),
            Padding(
              padding: const EdgeInsets.only(bottom: 22),
              child: SizedBox(
                height: 132, // room for the ring AND the full name underneath
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  itemCount: firsts.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 16),
                  itemBuilder: (_, k) {
                    final i = firsts[k];
                    final s = stories[i];
                    return MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        onTap: () => openStoryViewer(context, stories, i),
                        child: SizedBox(
                          width: 96,
                          child: Column(children: [
                            SizedBox(
                              width: 80,
                              height: 80,
                              child: Stack(clipBehavior: Clip.none, children: [
                                Container(
                                  width: 76,
                                  height: 76,
                                  padding: const EdgeInsets.all(3),
                                  decoration: const BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      begin: Alignment.topRight,
                                      end: Alignment.bottomLeft,
                                      colors: [
                                        _accent,
                                        Color(0xFF7C4DFF),
                                        Color(0xFFFF4081)
                                      ],
                                    ),
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.all(2),
                                    decoration: const BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: Colors.black),
                                    child: ClipOval(
                                      child: Image.network(s.thumb,
                                          headers: Api.instance.headers,
                                          width: 66,
                                          height: 66,
                                          fit: BoxFit.cover,
                                          errorBuilder: (_, __, ___) =>
                                              const ColoredBox(
                                                  color: Colors.black38)),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  right: -2,
                                  bottom: -2,
                                  child: Container(
                                    padding: const EdgeInsets.all(2),
                                    decoration: const BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: Colors.black),
                                    child: SocialAvatar(
                                        username: s.user,
                                        size: 26,
                                        showBadge: false),
                                  ),
                                ),
                              ]),
                            ),
                            const SizedBox(height: 10),
                            SizedBox(
                              width: 96,
                              child: Text(s.user,
                                  maxLines: 1,
                                  softWrap: false,
                                  textAlign: TextAlign.center,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(13, weight: FontWeight.w700)
                                      .copyWith(height: 1.3)),
                            ),
                          ]),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

// ============================================================= story viewer

Future<void> openStoryViewer(
    BuildContext context, List<Story> stories, int index,
    {Rect? fromRect, VoidCallback? onDismissed}) async {
  var dismissedFired = false;
  void fireDismissed() {
    if (dismissedFired || onDismissed == null) return;
    dismissedFired = true;
    onDismissed();
  }

  final hub = PlayerHub.instance;
  final wasPlaying = hub.hasMedia && hub.playing;
  final prevEditorOpen = hub.clipEditorOpen;
  if (wasPlaying) {
    hub.player.pause();
  }
  hub.clipEditorOpen = true;
  clipViewerOpen.value = true;

  try {
    await showGeneralDialog(
      context: context,
      useRootNavigator: true,
      barrierDismissible: fromRect != null,
      barrierLabel: 'Close',
      barrierColor:
          fromRect != null ? Colors.black.withAlpha(215) : Colors.black,
      transitionDuration: Duration(milliseconds: fromRect != null ? 420 : 200),
      pageBuilder: (_, animation, __) {
        if (fromRect == null) {
          return StoryViewer(stories: stories, index: index);
        }
        final c = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return StoryViewer(
          stories: stories,
          index: index,
          expandFromRect: fromRect,
          expandAnim: c,
        );
      },
      transitionBuilder: (ctx, animation, __, child) {
        if (onDismissed != null && !dismissedFired) {
          animation.addStatusListener((status) {
            if (status == AnimationStatus.dismissed) {
              fireDismissed();
            }
          });
        }
        if (fromRect == null) {
          return FadeTransition(opacity: animation, child: child);
        }
        final c = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        final screen = MediaQuery.of(ctx).size;
        final maxW =
            math.min(screen.width * 0.82, (screen.height * 0.82) * 16 / 9);
        final targetW = math.max(320.0, maxW);
        final targetH = targetW * 9 / 16;
        final targetRect = Rect.fromCenter(
          center: Offset(screen.width / 2, screen.height / 2),
          width: targetW,
          height: targetH,
        );

        return AnimatedBuilder(
          animation: c,
          child: child,
          builder: (_, ch) {
            final t = c.value;
            if (t <= 0.001 && animation.status == AnimationStatus.dismissed) {
              fireDismissed();
              return const SizedBox.shrink();
            }
            if (animation.status == AnimationStatus.reverse && t <= 0.18) {
              fireDismissed();
            }
            final r = Rect.lerp(fromRect, targetRect, t)!;
            final radius = 12.0 + 10.0 * t;
            final tailFade = (t / 0.14).clamp(0.0, 1.0).toDouble();
            return Stack(
              children: [
                Positioned.fromRect(
                  rect: r,
                  child: Opacity(
                    opacity: tailFade,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(radius),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withAlpha((160 * t).round()),
                            blurRadius: 40,
                            offset: const Offset(0, 20),
                          ),
                        ],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(radius),
                        child: FittedBox(
                          fit: BoxFit.cover,
                          alignment: Alignment.center,
                          child: SizedBox(
                            width: targetW,
                            height: targetH,
                            child: ch,
                          ),
                        ),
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
  } finally {
    fireDismissed();
    clipViewerOpen.value = false;
    hub.clipEditorOpen = prevEditorOpen;
    if (wasPlaying && hub.hasMedia) {
      hub.player.play();
    }
  }
}

/// Plays a clip that arrived in a chat message (no comments, just the clip).
Future<void> openClipViewer(
  BuildContext context,
  Map clip,
  String from, {
  Rect? fromRect,
  VoidCallback? onDismissed,
}) {
  SocialService.instance.markRead(from);
  if (!SocialService.instance.pinned.value) {
    SocialService.instance.panelOpen.value = false;
  }
  final ctx = appNavigatorKey.currentContext ?? context;
  return openStoryViewer(
    ctx,
    [Story.fromClip(clip, user: from)],
    0,
    fromRect: fromRect,
    onDismissed: onDismissed,
  );
}

class _StoryWatchBtn extends StatefulWidget {
  const _StoryWatchBtn(this.label, this.onTap,
      {this.icon, this.filled = false});
  final String label;
  final VoidCallback onTap;
  final IconData? icon;
  final bool filled;

  @override
  State<_StoryWatchBtn> createState() => _StoryWatchBtnState();
}

class _StoryWatchBtnState extends State<_StoryWatchBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.filled
        ? _accent.withAlpha(_hover ? 235 : 205)
        : Colors.white.withAlpha(_hover ? 52 : 30);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: widget.filled
              ? (MediaQuery.of(context).size.width < 780 ? 32 : 44)
              : (MediaQuery.of(context).size.width < 780 ? 28 : 38),
          padding: EdgeInsets.symmetric(
              horizontal: MediaQuery.of(context).size.width < 780 ? 5 : 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(widget.filled ? 12 : 10),
            border: Border.all(
                color: widget.filled
                    ? Colors.transparent
                    : Colors.white.withAlpha(60)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.icon != null) ...[
                Icon(widget.icon,
                    size: MediaQuery.of(context).size.width < 780
                        ? (widget.filled ? 18 : 14)
                        : (widget.filled ? 22 : 18)),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(
                      MediaQuery.of(context).size.width < 780
                          ? (widget.filled ? 12.5 : 10.5)
                          : (widget.filled ? 13.5 : 12.5),
                      weight: FontWeight.w800),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class StoryViewer extends StatefulWidget {
  const StoryViewer({
    super.key,
    required this.stories,
    required this.index,
    this.expandFromRect,
    this.expandAnim,
  });
  final List<Story> stories;
  final int index;
  final Rect? expandFromRect;
  final Animation<double>? expandAnim;

  @override
  State<StoryViewer> createState() => _StoryViewerState();
}

class _StoryViewerState extends State<StoryViewer> {
  static const List<String> _imageExt = ['png', 'jpg', 'jpeg', 'webp', 'gif'];

  /// Replies shown under a comment before "View more replies".
  static const int _repliesStep = 3;

  final Player _p = Player();
  late final VideoController _vc = VideoController(_p);
  final _input = TextEditingController();
  final _focus = FocusNode();
  final PageController _sheetPageCtl = PageController();
  int _sheetPage = 0;
  late final List<Story> _list = List.of(widget.stories);
  List<StoryComment> _comments = [];
  List<StoryViewEntry> _views = [];
  bool _showViewers = false; // owner only: viewers list instead of comments
  late int _i = widget.index;
  double _progress = 0;

  /// True while the comment box has the cursor. The clip then loops and the
  /// left / right tap zones do nothing, so nothing can pull you out of it:
  /// leave with the X, or click the video once to stop typing.
  bool _typing = false;
  bool _sending = false;
  bool _looping = false;

  StoryComment? _replyRoot; // the top level comment a reply goes under
  String _replyName = '';
  Uint8List? _image; // a picture waiting to be sent with the comment
  String? _mention; // the text after an "@" being typed, null = not tagging
  final Map<String, int> _shown = {}; // comment id -> replies currently shown
  StreamSubscription<Duration>? _sub;
  String _viewerToastText = '';
  bool _viewerToastVisible = false;
  bool _viewerToastError = false;
  Timer? _viewerToastTimer;

  Story get _s => _list[_i];
  bool get _mine =>
      !_s.isClip &&
      _s.user.toLowerCase() == Api.instance.username.toLowerCase();

  void _onGateChanged() {
    if (!mounted) return;
    if (SessionGate.switching.value || SessionGate.signedOut.value) {
      Navigator.of(context).maybePop();
      return;
    }
    if (!Api.instance.connected) {
      _p.pause();
    } else if (!_typing) {
      _p.play();
    }
  }

  bool _onViewerKey(KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        mounted &&
        (ModalRoute.of(context)?.isCurrent ?? true)) {
      Navigator.of(context).maybePop();
      return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onViewerKey);
    Api.instance.addListener(_onGateChanged);
    SessionGate.switching.addListener(_onGateChanged);
    SessionGate.signedOut.addListener(_onGateChanged);
    _sub = _p.stream.position.listen(_tick);
    _focus.addListener(() {
      if (mounted) setState(() => _typing = _focus.hasFocus);
    });
    _load(first: true);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onViewerKey);
    Api.instance.removeListener(_onGateChanged);
    SessionGate.switching.removeListener(_onGateChanged);
    SessionGate.signedOut.removeListener(_onGateChanged);
    _viewerToastTimer?.cancel();
    _sub?.cancel();
    _sheetPageCtl.dispose();
    _input.dispose();
    _focus.dispose();
    _p.dispose();
    super.dispose();
  }

  void _snack(String m, {bool error = false}) {
    if (!mounted) return;
    _viewerToastTimer?.cancel();
    setState(() {
      _viewerToastText = m;
      _viewerToastError = error;
      _viewerToastVisible = true;
    });
    _viewerToastTimer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted) setState(() => _viewerToastVisible = false);
    });
  }

  Future<void> _load({bool first = false}) async {
    _progress = 0;
    final s = _s;
    if (mounted && !first) {
      setState(() {
        _comments = [];
        _views = [];
        _showViewers = false;
        _replyRoot = null;
        _replyName = '';
        _mention = null;
      });
    }
    await _p.open(Media(s.url,
        httpHeaders: kIsWeb ? null : Api.instance.headers,
        start: Duration(milliseconds: (s.start * 1000).round())));
    if (s.isClip) return;

    markStoryWatched(s.id);
    if (s.user.toLowerCase() == Api.instance.username.toLowerCase()) {
      unawaited(_loadViews(s));
    } else {
      // tell the server I watched it (the server keeps one entry per person)
      unawaited(Api.instance.postJson('/api/stories/view',
          {'id': s.id}).catchError((_) => <String, dynamic>{}));
    }

    try {
      final j =
          await Api.instance.getJson('/api/stories/comments', {'id': s.id});
      final list = [
        for (final c in (j['comments'] as List? ?? []))
          StoryComment.fromJson(c as Map)
      ];
      if (mounted && !_s.isClip && s.id == _s.id) {
        setState(() => _comments = list);
      }
    } catch (_) {}
  }

  Future<void> _loadViews(Story s) async {
    try {
      final j = await Api.instance.getJson('/api/stories/views', {'id': s.id});
      final list = [
        for (final v in (j['views'] as List? ?? []))
          StoryViewEntry(
              user: '${(v as Map)['user'] ?? ''}',
              time: (v['time'] as num?)?.toInt() ?? _readTime(v)),
      ]..sort((a, b) => b.time.compareTo(a.time));
      if (mounted && s.id == _s.id) setState(() => _views = list);
    } catch (_) {}
  }

  void _tick(Duration d) {
    final s = _s;
    final t = d.inMilliseconds / 1000;
    final span = math.max(1.0, s.end - s.start);
    if (mounted) {
      setState(
          () => _progress = ((t - s.start) / span).clamp(0.0, 1.0).toDouble());
    }
    if (t >= s.end && !_looping) {
      // Loop the story until the viewer taps the right side (next) or closes it.
      _looping = true;
      unawaited(() async {
        try {
          await _p.seek(Duration(milliseconds: (s.start * 1000).round()));
          if (!_p.state.playing) await _p.play();
        } catch (_) {}
        _looping = false;
      }());
    }
  }

  /// A tap on the left / right half of the video. While typing it only stops the
  /// typing: it never leaves the story.
  void _tapSide(int dir) {
    if (_typing) {
      _focus.unfocus();
    } else {
      _go(dir);
    }
  }

  void _go(int dir) {
    if (_typing) return;
    final n = _i + dir;
    if (n < 0) {
      _p.seek(Duration(milliseconds: (_s.start * 1000).round()));
      return;
    }
    if (n >= _list.length) {
      Navigator.of(context).maybePop();
      return;
    }
    setState(() => _i = n);
    _load();
  }

  // ---------------------------------------------------------------- delete

  Future<void> _delete() async {
    final s = _s;
    final yes = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black54,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(26),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: 360,
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(26),
                color: const Color(0xFF120D1F).withAlpha(210),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x48FFFFFF), Color(0x38E040FB)],
                ),
                border:
                    Border.all(color: Colors.white.withAlpha(90), width: 1.4),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text('Delete this story?', style: displayStyle(19)),
                  const SizedBox(height: 8),
                  Text(
                    'It disappears for everyone, along with its comments.',
                    style: bodyStyle(13.5, color: Colors.white70, height: 1.35),
                  ),
                  const SizedBox(height: 20),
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
                          backgroundColor: Colors.redAccent,
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Delete'),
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
    if (yes != true || !mounted) return;
    try {
      final r = await http
          .delete(Api.instance.uri('/api/stories/${Uri.encodeComponent(s.id)}'),
              headers: Api.instance.headers)
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) {
        var msg = 'Could not delete the story';
        try {
          final j = jsonDecode(utf8.decode(r.bodyBytes));
          if (j is Map && j['error'] != null) msg = '${j['error']}';
        } catch (_) {}
        _snack(msg);
        return;
      }
    } catch (_) {
      _snack('Could not reach the server');
      return;
    }
    storiesVersion.value++;
    if (!mounted) return;
    _snack('Story deleted');
    setState(() => _list.removeAt(_i));
    if (_list.isEmpty) {
      Navigator.of(context).maybePop();
      return;
    }
    if (_i >= _list.length) _i = _list.length - 1;
    _load();
  }

  // -------------------------------------------------------------- comments

  void _updateMention() {
    final text = _input.text;
    final sel = _input.selection;
    final pos = (sel.isValid ? sel.baseOffset : text.length)
        .clamp(0, text.length)
        .toInt();
    final m =
        RegExp(r'(?:^|\s)@([A-Za-z0-9_]*)$').firstMatch(text.substring(0, pos));
    setState(() => _mention = m?.group(1));
  }

  /// Friends (and the person who posted the story) that match what follows the "@".
  List<String> _mentionCandidates() {
    final q = (_mention ?? '').toLowerCase();
    final me = Api.instance.username.toLowerCase();
    final names = <String>[
      for (final f in SocialService.instance.friends)
        if (!f.unknown) f.username
    ];
    if (!_s.isClip &&
        _s.user.isNotEmpty &&
        !names.any((n) => n.toLowerCase() == _s.user.toLowerCase())) {
      names.add(_s.user);
    }
    return [
      for (final n in names)
        if (n.toLowerCase() != me && n.toLowerCase().contains(q)) n
    ].take(5).toList();
  }

  void _pickMention(String name) {
    final text = _input.text;
    final sel = _input.selection;
    final pos = (sel.isValid ? sel.baseOffset : text.length)
        .clamp(0, text.length)
        .toInt();
    final before = text.substring(0, pos);
    final at = before.lastIndexOf('@');
    if (at < 0) return;
    _input.value = TextEditingValue(
      text: '${before.substring(0, at)}@$name ${text.substring(pos)}',
      selection: TextSelection.collapsed(offset: at + name.length + 2),
    );
    setState(() => _mention = null);
    _focus.requestFocus();
  }

  void _reply(StoryComment c, StoryComment root) {
    final mine = c.user.toLowerCase() == Api.instance.username.toLowerCase();
    final pre = mine ? '' : '@${c.user} ';
    setState(() {
      _replyRoot = root;
      _replyName = c.user;
    });
    _input.value = TextEditingValue(
        text: pre, selection: TextSelection.collapsed(offset: pre.length));
    _focus.requestFocus();
  }

  void _cancelReply() {
    setState(() {
      _replyRoot = null;
      _replyName = '';
    });
    _input.clear();
  }

  Future<void> _pickImage() async {
    final r = await FilePicker.pickFiles(
        type: FileType.custom, allowedExtensions: _imageExt);
    final p = r.isEmpty ? null : r.first.path;
    if (p == null) return;
    try {
      final raw = kIsWeb
          ? (await http.get(Uri.parse(p))).bodyBytes
          : await File(p).readAsBytes();
      var bytes = await SocialService.prepareImage(raw);
      if (bytes.length > 6 * 1024 * 1024) {
        _snack('Image is too big (6 MB max)');
        return;
      }
      if (mounted) setState(() => _image = bytes);
    } catch (_) {
      _snack('Could not read the image');
    }
  }

  Future<void> _comment() async {
    final t = _input.text.trim();
    if ((t.isEmpty && _image == null) || _sending || _s.isClip) return;
    final s = _s;
    setState(() => _sending = true);
    try {
      var img = '';
      if (_image != null) {
        final up = await Api.instance.postJson('/api/stories/image',
            {'name': 'comment.png', 'data': base64Encode(_image!)});
        img = '${up['url']}';
      }
      final j = await Api.instance.postJson('/api/stories/comment', {
        'id': s.id,
        'text': t,
        if (img.isNotEmpty) 'image': img,
        if (_replyRoot != null) 'parent': _replyRoot!.id,
      });
      final c = j['comment'] is Map
          ? StoryComment.fromJson(j['comment'] as Map)
          : StoryComment(
              id: '${DateTime.now().microsecondsSinceEpoch}',
              user: '${j['user'] ?? Api.instance.username}',
              text: t,
              image: img,
              parent: _replyRoot?.id ?? '',
              time: DateTime.now().millisecondsSinceEpoch);
      if (!mounted) return;
      _input.clear();
      setState(() {
        if (s.id == _s.id) _comments = [..._comments, c];
        s.comments = _comments.length;
        // show the reply I just wrote, even when the thread is long
        final root = _replyRoot;
        if (root != null) {
          final count = _comments.where((x) => x.parent == root.id).length;
          if (count > (_shown[root.id] ?? _repliesStep)) {
            _shown[root.id] = count;
          }
        }
        _image = null;
        _replyRoot = null;
        _replyName = '';
        _mention = null;
        _sending = false;
      });
      _focus.requestFocus();
    } catch (_) {
      if (mounted) {
        setState(() => _sending = false);
        _snack('Could not post the comment');
      }
    }
  }

  Future<void> _sendPrivately() async {
    _p.pause();
    final count = await pickFriendAndSend(context, {'storyId': _s.id});
    if (mounted) {
      if (count != null && count > 0) {
        _snack(count == 1 ? 'Sent to 1 friend' : 'Sent to $count friends');
      }
      _p.play();
    }
  }

  void _viewImage(String url) {
    showDialog<void>(
      context: context,
      builder: (ctx) => GestureDetector(
        onTap: () => Navigator.pop(ctx),
        child: Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.all(24),
          child: InteractiveViewer(
            child: Image.network(Api.instance.absolute(url),
                headers: Api.instance.headers),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ build

  Widget _titleStrip() {
    return Container(
      height: 30,
      color: const Color(0xFF0B0B0F),
      child: Row(children: [
        Expanded(
          child: DragToMoveArea(
            child: Padding(
              padding: const EdgeInsets.only(left: 10),
              child: Row(children: [
                Image.asset(AppConfig.logoAsset,
                    width: 16,
                    height: 16,
                    errorBuilder: (_, __, ___) => const Icon(
                        Icons.play_circle_fill_rounded,
                        size: 16,
                        color: _accent)),
                const SizedBox(width: 8),
                Text(AppConfig.appName, style: bodyStyle(12.5)),
              ]),
            ),
          ),
        ),
        const WindowButtons(height: 30),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    if (widget.expandFromRect != null) {
      return Material(
        color: Colors.black,
        child: Container(
          decoration: BoxDecoration(
            color: Colors.black,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withAlpha(75), width: 1.4),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withAlpha(180),
                blurRadius: 36,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(21),
            child: _stage(s),
          ),
        ),
      );
    }
    final isPhone = MediaQuery.of(context).size.width < 780;
    return Scaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          if (isPhone)
            _mobileStoryBody(s)
          else
            Column(children: [
              if (!kIsWeb) _titleStrip(),
              Expanded(
                child: Row(children: [
                  Expanded(
                    child: Center(
                      child: AspectRatio(aspectRatio: 16 / 9, child: _stage(s)),
                    ),
                  ),
                  if (!s.isClip) _panel(s),
                ]),
              ),
            ]),
          if (_viewerToastText.isNotEmpty)
            Positioned.fill(
              child: Builder(
                builder: (_) {
                  final tp = TextPainter(
                    text: TextSpan(
                      text: _viewerToastText,
                      style: bodyStyle(15, weight: FontWeight.w800),
                    ),
                    textDirection: TextDirection.ltr,
                    maxLines: 1,
                  )..layout();
                  final fullW = 22 + 22 + 10 + tp.width + 22;
                  return DropBubble(
                    visible: _viewerToastVisible,
                    width: fullW,
                    height: 44,
                    ball: 44,
                    radius: 22,
                    gap: 44,
                    child: Center(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _viewerToastError
                                ? Icons.error_outline_rounded
                                : Icons.check_circle_rounded,
                            size: 22,
                            color: _viewerToastError
                                ? Colors.redAccent
                                : Colors.white,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            _viewerToastText,
                            style: bodyStyle(15, weight: FontWeight.w800),
                            maxLines: 1,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  /// One segment per story of the person being watched, like Instagram: done
  /// ones are full, the current one fills up, the rest are empty.
  Widget _segments(Story s) {
    final idxs = [
      for (var k = 0; k < _list.length; k++)
        if (_list[k].user == s.user) k
    ];
    if (idxs.isEmpty) idxs.add(_i);
    return Row(children: [
      for (var n = 0; n < idxs.length; n++) ...[
        if (n > 0) const SizedBox(width: 4),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
                value: idxs[n] < _i ? 1.0 : (idxs[n] == _i ? _progress : 0.0),
                minHeight: 4,
                color: _accent,
                backgroundColor: Colors.white24),
          ),
        ),
      ],
    ]);
  }

  Widget _mobileStoryBody(Story s) {
    final when = _agoFull(s.time);
    final mq = MediaQuery.of(context);
    final kbInset = mq.viewInsets.bottom;
    final fullH = mq.size.height;
    final sheetH = (fullH * 0.41).clamp(285.0, 355.0);

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availH = constraints.maxHeight;
          final effectiveSheetH = s.isClip
              ? 0.0
              : math.min(sheetH, math.max(170.0, availH - 135.0));

          return Stack(children: [
            Column(children: [
              Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                  child: _segments(s)),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 8, 8),
                child: Row(children: [
                  SocialAvatar(username: s.user, size: 34, showBadge: false),
                  const SizedBox(width: 10),
                  Expanded(
                      child: Row(children: [
                    Flexible(
                        child: Text(s.user,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(14.5, weight: FontWeight.w800))),
                    if (when.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(when,
                          style: bodyStyle(12,
                              weight: FontWeight.w600, color: Colors.white60))
                    ],
                  ])),
                  if (!s.isClip)
                    IconButton(
                        onPressed: _sendPrivately,
                        icon: const Icon(Icons.send_rounded, size: 20)),
                  if (_mine)
                    IconButton(
                        onPressed: _delete,
                        icon: const Icon(Icons.delete_outline_rounded,
                            size: 20, color: Colors.redAccent)),
                  IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const Icon(Icons.close_rounded, size: 22)),
                ]),
              ),
              const Spacer(),
              Center(
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(fit: StackFit.expand, children: [
                    Video(
                        controller: _vc,
                        controls: NoVideoControls,
                        subtitleViewConfiguration:
                            const SubtitleViewConfiguration(visible: false)),
                    OverlayCanvas(overlays: s.overlays),
                    Row(children: [
                      Expanded(
                          child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onTap: () => _tapSide(-1))),
                      Expanded(
                          child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onTap: () => _tapSide(1))),
                    ]),
                  ]),
                ),
              ),
              const Spacer(),
              if (!s.isClip) SizedBox(height: effectiveSheetH),
            ]),
            if (!s.isClip)
              Positioned(
                left: 0,
                right: 0,
                bottom: kbInset,
                height: effectiveSheetH,
                child: _mobileGlassSheet(s),
              ),
          ]);
        },
      ),
    );
  }

  Widget _mobileCommentsPage(Story s) {
    final ids = {for (final c in _comments) c.id};
    final tops = [
      for (final c in _comments)
        if (c.parent.isEmpty || !ids.contains(c.parent)) c
    ];
    final replies = <String, List<StoryComment>>{};
    for (final c in _comments) {
      if (c.parent.isNotEmpty && ids.contains(c.parent)) {
        replies.putIfAbsent(c.parent, () => []).add(c);
      }
    }
    final viewers = _mine && _showViewers;
    final cands = _mention == null ? const <String>[] : _mentionCandidates();
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
              child: Text(
                  viewers
                      ? 'Viewers (${_views.length})'
                      : 'Comments (${_comments.length})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: displayStyle(13.5))),
          if (_mine) ...[
            _tabChip('Comments', !_showViewers,
                () => setState(() => _showViewers = false)),
            const SizedBox(width: 6),
            _tabChip('Viewers', _showViewers, () {
              setState(() => _showViewers = true);
              _loadViews(s);
            })
          ],
        ]),
        const SizedBox(height: 8),
        Expanded(
            child: viewers
                ? _viewersList()
                : _comments.isEmpty
                    ? Center(
                        child: Text('Be the first to comment',
                            style: bodyStyle(13, color: AppColors.textDim)))
                    : ListView(children: [
                        for (final c in tops)
                          ..._thread(c, replies[c.id] ?? const [])
                      ])),
        if (!viewers) ...[
          if (_replyRoot != null)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(children: [
                const Icon(Icons.subdirectory_arrow_right_rounded,
                    size: 15, color: _accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text('Replying to $_replyName',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: bodyStyle(11.5, color: Colors.white70)),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: _cancelReply,
                  icon: const Icon(Icons.close_rounded, size: 15),
                ),
              ]),
            ),
          if (cands.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              constraints: const BoxConstraints(maxHeight: 130),
              decoration: BoxDecoration(
                color: const Color(0xFF17171F),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.white12),
              ),
              child: ListView(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                children: [
                  for (final n in cands)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _pickMention(n),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 5),
                        child: Row(children: [
                          SocialAvatar(username: n, size: 22),
                          const SizedBox(width: 8),
                          Text('@$n',
                              style: bodyStyle(12.5, weight: FontWeight.w700)),
                        ]),
                      ),
                    ),
                ],
              ),
            ),
          if (_image != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                margin: const EdgeInsets.only(bottom: 6),
                child: Stack(clipBehavior: Clip.none, children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(_image!,
                        height: 54, width: 72, fit: BoxFit.cover),
                  ),
                  Positioned(
                    right: -8,
                    top: -8,
                    child: GestureDetector(
                      onTap: () => setState(() => _image = null),
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: const BoxDecoration(
                            color: Colors.black, shape: BoxShape.circle),
                        child: const Icon(Icons.close_rounded, size: 14),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          Row(children: [
            SocialAvatar(
                username: Api.instance.username, size: 30, showBadge: false),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _input,
                focusNode: _focus,
                maxLength: 300,
                style: bodyStyle(13),
                textInputAction: TextInputAction.send,
                onTapOutside: (_) {},
                onChanged: (_) => _updateMention(),
                onSubmitted: (_) {
                  _comment();
                  _focus.requestFocus();
                },
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: Colors.white.withAlpha(18),
                  hintText: _replyRoot == null
                      ? 'Comment | Tag | Reply'
                      : 'Reply to $_replyName',
                  hintStyle: bodyStyle(12.5, color: Colors.white54),
                  counterText: '',
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(18),
                    borderSide: BorderSide(color: Colors.white.withAlpha(38)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(18),
                    borderSide: const BorderSide(color: _accent, width: 1.3),
                  ),
                  prefixIcon: IconButton(
                    tooltip: 'Add a picture',
                    onPressed: _pickImage,
                    icon: const Icon(Icons.image_outlined, size: 18),
                  ),
                  suffixIcon: _sending
                      ? const Padding(
                          padding: EdgeInsets.all(10),
                          child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2)),
                        )
                      : IconButton(
                          onPressed: _comment,
                          icon: const Icon(Icons.send_rounded,
                              size: 19, color: _accent),
                        ),
                ),
              ),
            ),
          ]),
        ],
      ]),
    );
  }

  Widget _mobileDetailsPage(Story s) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          SocialAvatar(username: s.user, size: 30, showBadge: false),
          const SizedBox(width: 8),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(s.user, style: bodyStyle(13, weight: FontWeight.w800)),
              if (s.title.isNotEmpty)
                Text(s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(11, color: AppColors.textDim)),
            ]),
          ),
        ]),
        if (s.caption.isNotEmpty)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 7),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(16),
              borderRadius: BorderRadius.circular(10),
            ),
            child: _mentionText(s.caption, 12.5),
          ),
        _watchCard(s),
      ]),
    );
  }

  Widget _mobileGlassSheet(Story s) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              color: const Color(0xFF120D1F).withAlpha(205),
              gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0x36FFFFFF), Color(0x2AE040FB)]),
              border: Border.all(color: Colors.white.withAlpha(65), width: 1.2),
            ),
            child: Column(children: [
              Expanded(
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context)
                      .copyWith(scrollbars: false, dragDevices: {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                    PointerDeviceKind.stylus
                  }),
                  child: PageView(
                    controller: _sheetPageCtl,
                    onPageChanged: (p) => setState(() => _sheetPage = p),
                    children: [_mobileCommentsPage(s), _mobileDetailsPage(s)],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 10),
                child:
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  for (var idx = 0; idx < 2; idx++)
                    GestureDetector(
                      onTap: () => _sheetPageCtl.animateToPage(idx,
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutCubic),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        margin: const EdgeInsets.symmetric(horizontal: 4),
                        width: _sheetPage == idx ? 18 : 7,
                        height: 7,
                        decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            color:
                                _sheetPage == idx ? _accent : Colors.white30),
                      ),
                    ),
                ]),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _stage(Story s) {
    final when = _agoFull(s.time);
    final anim = widget.expandAnim ?? const AlwaysStoppedAnimation<double>(1.0);
    return Stack(fit: StackFit.expand, children: [
      IgnorePointer(
        child: Video(
          controller: _vc,
          controls: NoVideoControls,
          subtitleViewConfiguration:
              const SubtitleViewConfiguration(visible: false),
        ),
      ),
      OverlayCanvas(overlays: s.overlays),
      Row(children: [
        Expanded(
            child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => _tapSide(-1))),
        Expanded(
            child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => _tapSide(1))),
      ]),
      Positioned.fill(
        child: AnimatedBuilder(
          animation: anim,
          builder: (_, child) {
            final op = ((anim.value - 0.55) / 0.45).clamp(0.0, 1.0).toDouble();
            return Opacity(opacity: op, child: child);
          },
          child: Stack(
            children: [
              Positioned(
                left: 16,
                right: 16,
                top: 14,
                child: IgnorePointer(child: _segments(s)),
              ),
              Positioned(
                left: 16,
                top: 28,
                child: IgnorePointer(
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    SocialAvatar(username: s.user, size: 34, showBadge: false),
                    const SizedBox(width: 10),
                    Text(s.user,
                        style: bodyStyle(15, weight: FontWeight.w800).copyWith(
                            shadows: const [
                              Shadow(color: Colors.black87, blurRadius: 8)
                            ])),
                    if (when.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(when,
                          style: bodyStyle(12.5,
                                  weight: FontWeight.w600,
                                  color: Colors.white70)
                              .copyWith(shadows: const [
                            Shadow(color: Colors.black87, blurRadius: 8)
                          ])),
                    ],
                  ]),
                ),
              ),
              if (s.isClip)
                Positioned(
                  right: 10,
                  top: 22,
                  child: IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).maybePop(),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black54,
                      foregroundColor: Colors.white,
                    ),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ),
            ],
          ),
        ),
      ),
    ]);
  }

  Widget _tabChip(String label, bool on, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: EdgeInsets.symmetric(
              horizontal: MediaQuery.of(context).size.width < 780 ? 10 : 14,
              vertical: MediaQuery.of(context).size.width < 780 ? 5 : 7),
          decoration: BoxDecoration(
            color: on ? _accent.withAlpha(70) : Colors.white.withAlpha(14),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: on ? _accent : Colors.white24),
          ),
          child: Text(label,
              style: bodyStyle(12.5,
                  weight: FontWeight.w800,
                  color: on ? Colors.white : Colors.white70)),
        ),
      ),
    );
  }

  Widget _viewersList() {
    if (_views.isEmpty) {
      return Center(
          child: Text('Nobody has watched this yet',
              style: bodyStyle(13.5, color: AppColors.textDim)));
    }
    return ListView(children: [
      for (final v in _views)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Row(children: [
            SocialAvatar(username: v.user, size: 38),
            const SizedBox(width: 12),
            Expanded(
              child: Text(v.user,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(14, weight: FontWeight.w800)),
            ),
            Text(_agoFull(v.time),
                style: bodyStyle(12, color: AppColors.textDim)),
          ]),
        ),
    ]);
  }

  /// "Start show / Watch episode / Watch from 1:23" for the story's source.
  Widget _watchCard(Story s) {
    final segs = s.path.split('/').where((e) => e.isNotEmpty).toList();
    if (segs.isEmpty) return const SizedBox.shrink();

    final tvAt = segs.indexOf('TV Shows');
    final isTv = tvAt >= 0 && segs.length > tvAt + 1;
    final isFile = RegExp(r'\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts)$',
            caseSensitive: false)
        .hasMatch(segs.last);

    final String showPath;
    final String name;
    if (isTv) {
      showPath = segs.take(tvAt + 2).join('/');
      name = segs[tvAt + 1];
    } else if (isFile && segs.length > 1) {
      showPath = segs.sublist(0, segs.length - 1).join('/');
      name = segs[segs.length - 2];
    } else {
      showPath = s.path;
      name = segs.last;
    }
    final episodePath = isTv ? s.path : '';
    final type = isTv ? MediaType.tv : MediaType.movie;

    String two(int n) => n.toString().padLeft(2, '0');
    final t = s.start.floor();
    final h = t ~/ 3600;
    final m = (t % 3600) ~/ 60;
    final clock = h > 0 ? '$h:${two(m)}:${two(t % 60)}' : '$m:${two(t % 60)}';

    final svc = SocialService.instance;

    final mob = MediaQuery.of(context).size.width < 780;

    return Container(
      width: double.infinity,
      margin: EdgeInsets.only(top: mob ? 7 : 10),
      padding: EdgeInsets.all(mob ? 8 : 10),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(12),
        borderRadius: BorderRadius.circular(mob ? 12 : 14),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(mob ? 6 : 8),
            child: SizedBox(
              width: mob ? 66 : 88,
              height: mob ? 38 : 50,
              child: Image.network(
                s.thumb,
                headers: Api.instance.headers,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(color: Colors.white10),
              ),
            ),
          ),
          SizedBox(width: mob ? 8 : 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(mob ? 12 : 13.5, weight: FontWeight.w800)),
              if (isTv && s.title.isNotEmpty)
                Text(s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(mob ? 10.5 : 12, color: Colors.white70)),
            ]),
          ),
        ]),
        SizedBox(height: mob ? 7 : 10),
        // main action: jump in exactly where the story is from
        SizedBox(
          width: double.infinity,
          child: _StoryWatchBtn(
            'Watch from $clock',
            () => svc.watchOwn(
                category: s.category,
                path: showPath,
                type: type,
                episodePath: episodePath,
                start: s.start),
            icon: Icons.play_arrow_rounded,
            filled: true,
          ),
        ),
        SizedBox(height: mob ? 6 : 8),
        // secondary: 3-button pyramid base (Start show / Watch episode / Watchlist)
        ListenableBuilder(
          listenable: Watchlist.instance,
          builder: (context, _) {
            final watchItem = MediaItem.make(
                category: s.category, path: showPath, type: type);
            final inList = Watchlist.instance.contains(watchItem);
            return Row(children: [
              if (isTv) ...[
                Expanded(
                  child: _StoryWatchBtn(
                    'Start show',
                    () => svc.watchOwn(
                        category: s.category, path: showPath, type: type),
                    icon: Icons.skip_previous_rounded,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: _StoryWatchBtn(
                  isTv ? 'Watch episode' : 'Watch movie',
                  () => svc.watchOwn(
                      category: s.category,
                      path: showPath,
                      type: type,
                      episodePath: episodePath,
                      restart: true),
                  icon: Icons.play_circle_outline_rounded,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: _StoryWatchBtn(
                  inList ? 'In Watchlist' : 'Watchlist',
                  () async {
                    await Watchlist.instance.toggle(watchItem);
                    _snack(inList
                        ? 'Removed from watchlist'
                        : 'Added to watchlist');
                  },
                  icon: inList
                      ? Icons.bookmark_added_rounded
                      : Icons.bookmark_add_outlined,
                ),
              ),
            ]);
          },
        ),
      ]),
    );
  }

  Widget _panel(Story s) {
    // top level comments, with their replies grouped underneath
    final ids = {for (final c in _comments) c.id};
    final tops = <StoryComment>[];
    final replies = <String, List<StoryComment>>{};
    for (final c in _comments) {
      if (c.parent.isNotEmpty && ids.contains(c.parent)) {
        replies.putIfAbsent(c.parent, () => []).add(c);
      } else {
        tops.add(c);
      }
    }
    final cands = _mention == null ? const <String>[] : _mentionCandidates();
    final viewers = _mine && _showViewers;

    return Container(
      width: 350,
      color: const Color(0xFF0B0B0F),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
              child: Text(
                  viewers
                      ? 'Viewers (${_views.length})'
                      : 'Comments (${_comments.length})',
                  style: displayStyle(17))),
          IconButton(
              tooltip: 'Send privately',
              onPressed: _sendPrivately,
              icon: const Icon(Icons.send_rounded)),
          if (_mine)
            IconButton(
                tooltip: 'Delete story',
                onPressed: _delete,
                icon: const Icon(Icons.delete_outline_rounded,
                    color: Colors.redAccent)),
          IconButton(
              tooltip: 'Close',
              onPressed: () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.close_rounded)),
        ]),
        const SizedBox(height: 6),
        // the poster and the caption live here, in the panel
        Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          SocialAvatar(username: s.user, size: 38, showBadge: false),
          const SizedBox(width: 10),
          Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(s.user, style: bodyStyle(14.5, weight: FontWeight.w800)),
              if (s.title.isNotEmpty)
                Text(s.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(12, color: AppColors.textDim)),
            ]),
          ),
        ]),
        if (s.caption.isNotEmpty)
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(top: 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                color: Colors.white.withAlpha(16),
                borderRadius: BorderRadius.circular(12)),
            child: _mentionText(s.caption, 14.5),
          ),
        _watchCard(s),
        if (_mine) ...[
          const SizedBox(height: 12),
          Row(children: [
            _tabChip('Comments', !_showViewers,
                () => setState(() => _showViewers = false)),
            const SizedBox(width: 8),
            _tabChip('Viewers', _showViewers, () {
              setState(() => _showViewers = true);
              _loadViews(s);
            }),
          ]),
        ],
        const Divider(height: 24),
        Expanded(
          child: viewers
              ? _viewersList()
              : _comments.isEmpty
                  ? Center(
                      child: Text('Be the first to comment',
                          style: bodyStyle(13.5, color: AppColors.textDim)))
                  : ListView(children: [
                      for (final c in tops)
                        ..._thread(c, replies[c.id] ?? const []),
                    ]),
        ),
        if (!viewers) ...[
          const SizedBox(height: 8),
          if (_replyRoot != null)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
              decoration: BoxDecoration(
                  color: Colors.white.withAlpha(14),
                  borderRadius: BorderRadius.circular(10)),
              child: Row(children: [
                const Icon(Icons.subdirectory_arrow_right_rounded,
                    size: 16, color: _accent),
                const SizedBox(width: 6),
                Expanded(
                    child: Text('Replying to $_replyName',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(12.5, color: Colors.white70))),
                IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Cancel reply',
                    onPressed: _cancelReply,
                    icon: const Icon(Icons.close_rounded, size: 16)),
              ]),
            ),
          if (cands.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              decoration: BoxDecoration(
                  color: const Color(0xFF17171F),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.white12)),
              child: Column(children: [
                for (final n in cands)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _pickMention(n),
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        child: Row(children: [
                          SocialAvatar(username: n, size: 26),
                          const SizedBox(width: 10),
                          Text('@$n',
                              style: bodyStyle(13.5, weight: FontWeight.w700)),
                        ]),
                      ),
                    ),
                  ),
              ]),
            ),
          if (_image != null)
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                margin: const EdgeInsets.only(bottom: 6),
                child: Stack(clipBehavior: Clip.none, children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(_image!,
                        height: 70, width: 90, fit: BoxFit.cover),
                  ),
                  Positioned(
                    right: -8,
                    top: -8,
                    child: GestureDetector(
                      onTap: () => setState(() => _image = null),
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: const BoxDecoration(
                            color: Colors.black, shape: BoxShape.circle),
                        child: const Icon(Icons.close_rounded, size: 16),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          TextField(
            controller: _input,
            focusNode: _focus,
            maxLength: 300,
            style: bodyStyle(13.5),
            textInputAction: TextInputAction.send,
            // a click elsewhere must not stop the typing (the video click does)
            onTapOutside: (_) {},
            onChanged: (_) => _updateMention(),
            onSubmitted: (_) {
              _comment();
              _focus.requestFocus();
            },
            decoration: InputDecoration(
              isDense: true,
              filled: true,
              fillColor: Colors.white.withAlpha(16),
              hintText: _replyRoot == null
                  ? 'Comment | Tag | Reply'
                  : 'Reply to $_replyName',
              hintStyle: bodyStyle(13, color: Colors.white54),
              counterText: '',
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(18),
                borderSide: BorderSide(color: Colors.white.withAlpha(36)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(18),
                borderSide: const BorderSide(color: _accent, width: 1.4),
              ),
              prefixIcon: IconButton(
                  tooltip: 'Add a picture',
                  onPressed: _pickImage,
                  icon: const Icon(Icons.image_outlined)),
              suffixIcon: _sending
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2.5)))
                  : IconButton(
                      onPressed: _comment,
                      icon: const Icon(Icons.send_rounded, color: _accent)),
            ),
          ),
        ],
      ]),
    );
  }

  /// A comment, then up to 3 replies, then "View N more replies" (or "Hide
  /// replies" once everything is open).
  List<Widget> _thread(StoryComment c, List<StoryComment> rs) {
    final shown = math.min(rs.length, _shown[c.id] ?? _repliesStep);
    final remaining = rs.length - shown;
    return [
      _commentTile(c, c, reply: false),
      for (final r in rs.take(shown)) _commentTile(r, c, reply: true),
      if (remaining > 0)
        _repliesToggle(
            'View $remaining more ${remaining == 1 ? 'reply' : 'replies'}',
            () => setState(() => _shown[c.id] = shown + _repliesStep))
      else if (rs.length > _repliesStep)
        _repliesToggle(
            'Hide replies', () => setState(() => _shown.remove(c.id))),
    ];
  }

  /// The small "arrow + label" action used by Reply and the replies toggle, so
  /// both always have the same icon size, spacing and text style.
  Widget _miniAction(String label, VoidCallback onTap) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.subdirectory_arrow_right_rounded,
              size: 16, color: AppColors.textDim),
          const SizedBox(width: 6),
          Text(label,
              style: bodyStyle(12,
                  weight: FontWeight.w700, color: AppColors.textDim)),
        ]),
      ),
    );
  }

  /// Sits under the replies, lined up with the reply text (44 indent + 26 avatar + 10 gap).
  Widget _repliesToggle(String label, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(left: 80, top: 10),
      child: _miniAction(label, onTap),
    );
  }

  Widget _commentTile(StoryComment c, StoryComment root,
      {required bool reply}) {
    final mob = MediaQuery.of(context).size.width < 780;
    return Padding(
      padding:
          EdgeInsets.only(left: reply ? (mob ? 28 : 44) : 0, top: mob ? 6 : 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SocialAvatar(
            username: c.user, size: reply ? (mob ? 20 : 26) : (mob ? 24 : 34)),
        SizedBox(width: mob ? 7 : 10),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(
                child: Text(c.user,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: bodyStyle(mob ? 11 : 12.5,
                        weight: FontWeight.w800, color: _accent)),
              ),
              const SizedBox(width: 6),
              Text(_ago(c.time),
                  style: bodyStyle(mob ? 10 : 11, color: AppColors.textDim)),
            ]),
            SizedBox(height: mob ? 1 : 2),
            if (c.text.isNotEmpty) _mentionText(c.text, mob ? 12 : 14),
            if (c.image.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: GestureDetector(
                  onTap: () => _viewImage(c.image),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: ConstrainedBox(
                        constraints:
                            const BoxConstraints(maxWidth: 220, maxHeight: 170),
                        child: Image.network(Api.instance.absolute(c.image),
                            headers: Api.instance.headers,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => const SizedBox(
                                width: 120,
                                height: 60,
                                child: Center(
                                    child: Icon(Icons.broken_image_outlined)))),
                      ),
                    ),
                  ),
                ),
              ),
            SizedBox(height: MediaQuery.of(context).size.width < 780 ? 2 : 6),
            _miniAction('Reply', () => _reply(c, root)),
          ]),
        ),
      ]),
    );
  }

  /// Text with the @tags painted in the accent colour.
  Widget _mentionText(String text, double size) {
    final spans = <InlineSpan>[];
    var last = 0;
    for (final m in RegExp(r'@[A-Za-z0-9_]{3,20}').allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      spans.add(TextSpan(
          text: m.group(0),
          style: const TextStyle(color: _accent, fontWeight: FontWeight.w800)));
      last = m.end;
    }
    if (last < text.length) spans.add(TextSpan(text: text.substring(last)));
    return Text.rich(
        TextSpan(style: bodyStyle(size, height: 1.3), children: spans));
  }
}

// ================================================================ chat embed

const List<String> _kClipReactionEmojis = [
  '😂',
  '🤣',
  '😭',
  '😍',
  '🔥',
  '💀',
  '🤯',
  '😱',
  '👏',
  '❤️',
  '💯',
  '👍',
  '👎',
  '🥳',
  '😎',
  '🤩',
  '😳',
  '🥺',
  '😤',
  '😡',
  '🤮',
  '😴',
  '🤔',
  '🙄',
  '😏',
  '😬',
  '👻',
  '🤡',
  '💩',
  '🙌',
  '🫶',
  '🙏',
  '🎉',
  '💥',
  '✨',
  '🍿',
  '🎬',
  '⚡',
  '👀',
  '💔',
];

/// The clip card inside a chat bubble. Tap it to watch the clip, or react
/// with an emoji from the horizontal bar underneath (displayed on the top-right).
class ClipEmbed extends StatefulWidget {
  const ClipEmbed({
    super.key,
    required this.clip,
    required this.from,
    required this.fromMe,
    this.msgId = '',
    this.peer = '',
    this.caption = '',
    this.highlightQuery = '',
    this.activeHighlight = false,
  });
  final Map<String, dynamic> clip;
  final String from;
  final bool fromMe;
  final String msgId;
  final String peer;
  final String caption;
  final String highlightQuery;
  final bool activeHighlight;

  @override
  State<ClipEmbed> createState() => _ClipEmbedState();
}

class _ClipEmbedState extends State<ClipEmbed> {
  final GlobalKey _thumbKey = GlobalKey();
  bool _sending = false;
  bool _hidden = false;

  Future<void> _react(String emoji) async {
    if (_sending || widget.fromMe || widget.msgId.isEmpty) return;
    final svc = SocialService.instance;
    final targetPeer = widget.peer.isNotEmpty ? widget.peer : widget.from;
    final current = svc.clipReactions[widget.msgId];
    final next = (current == emoji) ? '' : emoji;
    setState(() => _sending = true);
    await svc.reactToClip(
      to: targetPeer,
      messageId: widget.msgId,
      emoji: next,
    );
    if (mounted) setState(() => _sending = false);
  }

  ({
    String showPath,
    String displayTitle,
    String seasonEpLine,
    String epTitle,
    int seasonNum,
    bool isTv,
    MediaItem mediaItem,
  }) _resolveMedia(Story s) {
    final segs = s.path.split('/').where((e) => e.isNotEmpty).toList();
    final tvAt = segs.indexOf('TV Shows');
    final isTv = tvAt >= 0 && segs.length > tvAt + 1;
    final isFile = segs.isNotEmpty &&
        RegExp(r'\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts)$',
                caseSensitive: false)
            .hasMatch(segs.last);

    final String showPath;
    final String displayTitle;
    if (isTv) {
      showPath = segs.take(tvAt + 2).join('/');
      displayTitle = segs[tvAt + 1];
    } else if (isFile && segs.length > 1) {
      showPath = segs.sublist(0, segs.length - 1).join('/');
      displayTitle = segs[segs.length - 2];
    } else {
      showPath = s.path;
      displayTitle = segs.isNotEmpty ? segs.last : s.title;
    }

    int seasonNum = 1;
    String seasonEpLine = '';
    String epTitle = '';
    if (isTv) {
      String seasonLabel = '';
      for (final seg in segs.skip(tvAt + 2)) {
        final sm =
            RegExp(r'season\s*(\d+)', caseSensitive: false).firstMatch(seg);
        if (sm != null) {
          seasonNum = int.tryParse(sm.group(1)!) ?? 1;
          seasonLabel = 'Season $seasonNum';
          break;
        }
      }
      final rawEp = s.title.trim().isNotEmpty
          ? s.title.trim()
          : (segs.isNotEmpty
              ? segs.last.replaceFirst(RegExp(r'\.[^.]+$'), '')
              : '');
      final parts = splitEpisode(rawEp);
      seasonEpLine = [
        if (seasonLabel.isNotEmpty) seasonLabel,
        if (parts.label.isNotEmpty) parts.label,
      ].join(' - ');
      if (parts.title.isNotEmpty && parts.title != parts.label) {
        epTitle = parts.title;
      }
    }

    final mediaItem = MediaItem.make(
      category: s.category,
      path: showPath,
      type: isTv ? MediaType.tv : MediaType.movie,
    );

    return (
      showPath: showPath,
      displayTitle: displayTitle,
      seasonEpLine: seasonEpLine,
      epTitle: epTitle,
      seasonNum: seasonNum,
      isTv: isTv,
      mediaItem: mediaItem,
    );
  }

  Future<void> _watchSeason(
    Story s,
    String showPath,
    MediaItem mediaItem,
    int seasonNum,
  ) async {
    final svc = SocialService.instance;
    final seasons = await mediaItem.loadSeasons();
    String epPath = '';
    if (seasons.isNotEmpty) {
      final targetSeason = seasons.firstWhere(
        (se) => se.number == seasonNum,
        orElse: () => seasons.first,
      );
      if (targetSeason.episodes.isNotEmpty) {
        epPath = targetSeason.episodes.first.path;
      }
    }
    await svc.watchOwn(
      category: s.category,
      path: showPath,
      type: MediaType.tv,
      episodePath: epPath,
      restart: true,
    );
  }

  Widget _embedBtn({
    required String label,
    required IconData icon,
    required VoidCallback onTap,
    bool filled = false,
    bool compact = false,
  }) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: filled ? (compact ? 34 : 38) : (compact ? 31 : 34),
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 10),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: filled ? _accent.withAlpha(220) : Colors.white.withAlpha(22),
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: filled
                  ? Colors.white.withAlpha(95)
                  : Colors.white.withAlpha(42),
            ),
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: compact ? 14 : 15, color: Colors.white),
                const SizedBox(width: 5),
                Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  style: bodyStyle(
                    compact ? 11 : 11.8,
                    weight: FontWeight.w800,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Story s;
    try {
      s = Story.fromClip(widget.clip, user: widget.from);
    } catch (_) {
      return const SizedBox.shrink();
    }
    final info = _resolveMedia(s);
    final thumb =
        Api.instance.sceneUrl(s.category, s.path, s.start.round(), width: 480);
    final svc = SocialService.instance;

    return ListenableBuilder(
      listenable: Listenable.merge([svc, Watchlist.instance]),
      builder: (context, _) {
        final reaction =
            widget.msgId.isEmpty ? null : svc.clipReactions[widget.msgId];
        final inWatchlist = Watchlist.instance.contains(info.mediaItem);
        final screenW = MediaQuery.of(context).size.width;
        final isPhone = screenW < 780;
        final cardW = isPhone
            ? math.min(292.0, screenW - 76.0).clamp(220.0, 292.0)
            : 292.0;

        return Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              width: cardW,
              padding: EdgeInsets.all(isPhone ? 8 : 10),
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(90),
                borderRadius: BorderRadius.circular(16),
                border:
                    const Border(left: BorderSide(color: _accent, width: 4)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.fromMe
                        ? 'You sent a clip'
                        : '${widget.from} sent a clip',
                    style: bodyStyle(
                      isPhone ? 11 : 11.5,
                      weight: FontWeight.w700,
                      color: Colors.white60,
                    ),
                  ),
                  const SizedBox(height: 8),
                  GestureDetector(
                    onTap: () {
                      if (_hidden) return;
                      final box = _thumbKey.currentContext?.findRenderObject()
                          as RenderBox?;
                      final rect = (box != null && box.hasSize)
                          ? (box.localToGlobal(Offset.zero) & box.size)
                          : null;
                      if (rect != null) setState(() => _hidden = true);
                      openClipViewer(
                        context,
                        widget.clip,
                        widget.from,
                        fromRect: rect,
                        onDismissed: () {
                          if (mounted) setState(() => _hidden = false);
                        },
                      );
                    },
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: ClipRRect(
                        key: _thumbKey,
                        borderRadius: BorderRadius.circular(12),
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: ColoredBox(
                            color: Colors.black,
                            child: AnimatedOpacity(
                              duration:
                                  Duration(milliseconds: _hidden ? 60 : 280),
                              opacity: _hidden ? 0.0 : 1.0,
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  const ColoredBox(color: Colors.black),
                                  Image.network(
                                    thumb,
                                    fit: BoxFit.cover,
                                    headers: Api.instance.headers,
                                    errorBuilder: (_, __, ___) =>
                                        const ColoredBox(
                                            color: Colors.black38),
                                  ),
                                  OverlayCanvas(overlays: s.overlays),
                                  const Center(
                                    child: CircleAvatar(
                                      radius: 22,
                                      backgroundColor: Colors.black54,
                                      child: Icon(
Icons.play_arrow_rounded,
size: 30,
color: Colors.white,
),
),
),
Positioned(
right: 8,
bottom: 8,
child: Container(
padding: const EdgeInsets.symmetric(
horizontal: 7, vertical: 2),
decoration: BoxDecoration(
color: Colors.black54,
borderRadius: BorderRadius.circular(8),
),
child: Text(
_fmt(s.end - s.start),
style: bodyStyle(11,
weight: FontWeight.w700),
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
if (widget.caption.trim().isNotEmpty) ...[
  SizedBox(height: isPhone ? 8 : 10),
  Container(
    width: double.infinity,
    padding: EdgeInsets.symmetric(
      horizontal: isPhone ? 10 : 12,
      vertical: isPhone ? 7 : 8,
    ),
    decoration: BoxDecoration(
      color: widget.fromMe
          ? _accent.withAlpha(46)
          : Colors.white.withAlpha(18),
      borderRadius: BorderRadius.circular(11),
      border: Border.all(
        color: widget.activeHighlight && widget.highlightQuery.isNotEmpty
            ? const Color(0xFFFFD54F)
            : (widget.fromMe
                ? _accent.withAlpha(110)
                : Colors.white.withAlpha(32)),
        width: widget.activeHighlight && widget.highlightQuery.isNotEmpty
            ? 1.5
            : 1.0,
      ),
    ),
    child: Builder(
      builder: (_) {
        final rawText = widget.caption.trim();
        final q = widget.highlightQuery.trim();
        final baseStyle = bodyStyle(
          isPhone ? 12.5 : 13.5,
          weight: FontWeight.w600,
          height: 1.3,
        );
        if (q.isEmpty) return Text(rawText, style: baseStyle);
        final lower = rawText.toLowerCase();
        final needle = q.toLowerCase();
        final spans = <InlineSpan>[];
        int start = 0;
        while (true) {
          final idx = lower.indexOf(needle, start);
          if (idx < 0) {
            if (start < rawText.length) {
              spans.add(TextSpan(text: rawText.substring(start)));
            }
            break;
          }
          if (idx > start) {
            spans.add(TextSpan(text: rawText.substring(start, idx)));
          }
          spans.add(
            TextSpan(
              text: rawText.substring(idx, idx + needle.length),
              style: TextStyle(
                backgroundColor: widget.activeHighlight
                    ? const Color(0xFFFFD54F)
                    : const Color(0xFFFFD54F).withAlpha(115),
                color: widget.activeHighlight ? Colors.black : Colors.white,
                fontWeight: FontWeight.w800,
              ),
            ),
          );
          start = idx + needle.length;
        }
        return Text.rich(TextSpan(style: baseStyle, children: spans));
      },
    ),
  ),
],
SizedBox(height: isPhone ? 8 : 10),
Container(
padding: EdgeInsets.all(isPhone ? 8 : 9),
decoration: BoxDecoration(
color: Colors.white.withAlpha(14),
borderRadius: BorderRadius.circular(12),
border: Border.all(color: Colors.white.withAlpha(28)),
),
child: Column(
crossAxisAlignment: CrossAxisAlignment.stretch,
children: [
Row(
children: [
SizedBox(
width: isPhone ? 38 : 44,
height: isPhone ? 57 : 66,
child:
PosterArt(item: info.mediaItem, radius: 7),
),
SizedBox(width: isPhone ? 8 : 10),
Expanded(
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(
                                    info.displayTitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: bodyStyle(
                                      isPhone ? 12.5 : 13.5,
                                      weight: FontWeight.w800,
                                      height: 1.2,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    info.isTv
                                        ? (info.seasonEpLine.isNotEmpty
                                            ? info.seasonEpLine
                                            : 'TV Show')
                                        : 'Movie',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: bodyStyle(
                                      isPhone ? 10.5 : 11.5,
                                      weight: FontWeight.w700,
                                      color: _accent,
                                    ),
                                  ),
                                  if (info.isTv && info.epTitle.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      info.epTitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: bodyStyle(
                                        isPhone ? 11.5 : 12.5,
                                        weight: FontWeight.w700,
                                        color: Colors.white.withAlpha(220),
                                      ),
                                    ),
                                  ],
],
),
),
],
),
SizedBox(height: isPhone ? 8 : 9),
                        if (info.isTv) ...[
                          Row(
                            children: [
                              Expanded(
                                child: _embedBtn(
                                  label: 'From ${_fmt(s.start)}',
                                  icon: Icons.play_arrow_rounded,
                                  filled: true,
                                  compact: isPhone,
                                  onTap: () => svc.watchOwn(
                                    category: s.category,
                                    path: info.showPath,
                                    type: MediaType.tv,
                                    episodePath: s.path,
                                    start: s.start,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: _embedBtn(
                                  label: 'Watch episode',
                                  icon: Icons.replay_rounded,
                                  compact: isPhone,
                                  onTap: () => svc.watchOwn(
                                    category: s.category,
                                    path: info.showPath,
                                    type: MediaType.tv,
                                    episodePath: s.path,
                                    restart: true,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: _embedBtn(
                                  label: 'Watch season',
                                  icon: Icons.playlist_play_rounded,
                                  compact: isPhone,
                                  onTap: () => _watchSeason(
                                    s,
                                    info.showPath,
                                    info.mediaItem,
                                    info.seasonNum,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: _embedBtn(
                                  label:
                                      inWatchlist ? 'Watchlisted' : 'Watchlist',
                                  icon: inWatchlist
                                      ? Icons.bookmark_added_rounded
                                      : Icons.bookmark_add_outlined,
                                  compact: isPhone,
                                  onTap: () async {
                                    await Watchlist.instance
                                        .toggle(info.mediaItem);
                                    svc.toast(
                                      inWatchlist
                                          ? 'Removed from watchlist'
                                          : 'Added to watchlist',
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ] else ...[
                          _embedBtn(
                            label: 'Watch from ${_fmt(s.start)}',
                            icon: Icons.play_arrow_rounded,
                            filled: true,
                            compact: isPhone,
                            onTap: () => svc.watchOwn(
                              category: s.category,
                              path: info.showPath,
                              type: MediaType.movie,
                              start: s.start,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Expanded(
                                child: _embedBtn(
                                  label: 'From start',
                                  icon: Icons.replay_rounded,
                                  compact: isPhone,
                                  onTap: () => svc.watchOwn(
                                    category: s.category,
                                    path: info.showPath,
                                    type: MediaType.movie,
                                    restart: true,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: _embedBtn(
                                  label:
                                      inWatchlist ? 'Watchlisted' : 'Watchlist',
                                  icon: inWatchlist
                                      ? Icons.bookmark_added_rounded
                                      : Icons.bookmark_add_outlined,
                                  compact: isPhone,
                                  onTap: () async {
                                    await Watchlist.instance
                                        .toggle(info.mediaItem);
                                    svc.toast(
                                      inWatchlist
                                          ? 'Removed from watchlist'
                                          : 'Added to watchlist',
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!widget.fromMe) ...[
const SizedBox(height: 8),
SizedBox(
height: 34,
child: ScrollConfiguration(
behavior: ScrollConfiguration.of(context).copyWith(
scrollbars: false,
dragDevices: {
PointerDeviceKind.touch,
PointerDeviceKind.mouse,
PointerDeviceKind.trackpad,
PointerDeviceKind.stylus,
},
),
child: ListView.separated(
scrollDirection: Axis.horizontal,
itemCount: _kClipReactionEmojis.length,
separatorBuilder: (_, __) =>
const SizedBox(width: 6),
itemBuilder: (_, i) {
final emoji = _kClipReactionEmojis[i];
final selected = reaction == emoji;
return MouseRegion(
cursor: SystemMouseCursors.click,
child: GestureDetector(
onTap: () => _react(emoji),
child: AnimatedContainer(
duration: const Duration(milliseconds: 140),
width: 34,
height: 34,
alignment: Alignment.center,
decoration: BoxDecoration(
color: selected
? _accent.withAlpha(80)
: Colors.white.withAlpha(16),
shape: BoxShape.circle,
border: Border.all(
color:
selected ? _accent : Colors.white12,
width: selected ? 1.5 : 1,
),
),
child: Text(
emoji,
style: const TextStyle(
fontSize: 18, height: 1.1),
),
),
),
);
},
),
),
),
],
],
),
),
if (reaction != null && reaction.isNotEmpty)
Positioned(
top: -8,
right: -6,
child: MouseRegion(
cursor: widget.fromMe
? MouseCursor.defer
: SystemMouseCursors.click,
child: GestureDetector(
onTap: widget.fromMe ? null : () => _react(reaction),
child: Container(
padding: const EdgeInsets.symmetric(
horizontal: 8, vertical: 4),
decoration: BoxDecoration(
color: const Color(0xFF1F1533),
borderRadius: BorderRadius.circular(14),
border: Border.all(color: _accent, width: 1.4),
boxShadow: const [
BoxShadow(
color: Colors.black54,
blurRadius: 6,
offset: Offset(0, 2),
),
],
),
child: Text(
reaction,
style: const TextStyle(fontSize: 16, height: 1.1),
),
),
),
),
),
],
);
},
);
}
}
/// Wraps [SocialAvatar] with a purple gradient ring when [username] has an
/// active story. Tapping opens the story viewer for that user's stories.
class StoryAvatar extends StatelessWidget {
const StoryAvatar({
super.key,
required this.username,
this.unknown = false,
this.size = 40,
this.rounded = false,
this.online,
this.showBadge = false,
this.onTap,
});
final String username;
final bool unknown;
final double size;
final bool rounded;
final bool? online;
final bool showBadge;
final VoidCallback? onTap;
@override
Widget build(BuildContext context) {
final base = SocialAvatar(
username: username,
unknown: unknown,
size: size,
rounded: rounded,
online: online,
showBadge: showBadge,
);
if (unknown || username.isEmpty) return base;
void openProfileFallback() {
if (onTap != null) {
onTap!();
} else {
SocialService.instance.openProfile(username);
}
}
return ListenableBuilder(
listenable: Listenable.merge([activeStories, watchedStoryIds]),
builder: (context, _) {
final u = username.trim().toLowerCase();
final watched = watchedStoryIds.value;
final userStories = [
for (final s in activeStories.value)
if (s.user.trim().toLowerCase() == u) s
];
final firstUnwatched =
userStories.indexWhere((s) => !watched.contains(s.id));
if (userStories.isEmpty || firstUnwatched < 0) {
return MouseRegion(
cursor: SystemMouseCursors.click,
child: GestureDetector(
behavior: HitTestBehavior.opaque,
onTap: openProfileFallback,
child: base,
),
);
}
final activeStory = userStories[firstUnwatched];
final innerSize = math.max(16.0, size - 7);
final miniPfpSize = math.max(13.0, size * 0.36);
return Tooltip(
message: 'Watch ${activeStory.user}\'s story',
child: MouseRegion(
cursor: SystemMouseCursors.click,
child: GestureDetector(
behavior: HitTestBehavior.opaque,
onTap: () {
if (!SocialService.instance.pinned.value) {
SocialService.instance.panelOpen.value = false;
}
final ctx = appNavigatorKey.currentContext ?? context;
openStoryViewer(ctx, userStories, firstUnwatched);
},
child: SizedBox(
width: size,
height: size,
child: Stack(
clipBehavior: Clip.none,
children: [
Container(
width: size,
height: size,
padding: const EdgeInsets.all(2.2),
decoration: const BoxDecoration(
shape: BoxShape.circle,
gradient: LinearGradient(
begin: Alignment.topRight,
end: Alignment.bottomLeft,
colors: [
_accent,
Color(0xFF7C4DFF),
Color(0xFFFF4081)
],
),
),
child: Container(
padding: const EdgeInsets.all(1.5),
decoration: const BoxDecoration(
shape: BoxShape.circle,
color: Colors.black,
),
child: ClipOval(
child: Image.network(
activeStory.thumb,
headers: Api.instance.headers,
width: innerSize,
height: innerSize,
fit: BoxFit.cover,
errorBuilder: (_, __, ___) => SocialAvatar(
username: username,
size: innerSize,
showFrame: false,
),
),
),
),
),
Positioned(
right: -2,
bottom: -2,
child: Container(
padding: const EdgeInsets.all(1.2),
decoration: const BoxDecoration(
shape: BoxShape.circle,
color: Colors.black,
),
child: SocialAvatar(
username: username,
size: miniPfpSize,
showFrame: false,
),
),
),
],
),
),
),
),
);
},
);
}
}
