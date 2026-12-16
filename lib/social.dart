import 'platform_env.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:qr_flutter/qr_flutter.dart';
// Friends, chat and watch-together for Palm Vibe.
//
// SocialService  : state + networking (REST + one WebSocket) + sync logic
// SocialOverlay  : hover icon on the right edge, the glass panel, notification
//                  cards and the image viewer. Mounted once in main.dart.
//
// Everything lives in its own Overlay, because the app's MaterialApp.builder
// sits above the Navigator (so no showDialog / popup menus in here, only inline UI).
//
// Watch together: nobody streams video to anybody. Every viewer plays the file
// from the media server on their own; only { media, position, playing } is
// shared. Play / pause / seek by ANY participant is mirrored to everyone else,
// and "Sync now" pulls the session's current state.
import 'dart:async';
import 'io_compat.dart';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui
    show ImageFilter, PointerDeviceKind, instantiateImageCodec, ImageByteFormat;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:http/http.dart' as http;
import 'package:pasteboard/pasteboard.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:window_manager/window_manager.dart';

import 'api.dart';
import 'profile_packs/profile_pack.dart';
import 'desktop_notify.dart';
import 'downloads.dart';
import 'detail.dart' show sceneZoomOpen, showDetailDialog;
import 'clips.dart'
    show
        ClipEmbed,
        StoryAvatar,
        clipViewerOpen,
        refreshActiveStories,
        storiesVersion;
import 'login.dart' show SessionGate, ProfilePanelView;
import 'miniplayer.dart'
    show miniPlayerHovering, miniPlayerCardRect, miniPlayerActive;
import 'player.dart';
import 'widgets.dart';

const Color _accent = Color(0xFFE040FB);
const Color _panelBase = Color(0xFF120D1F);

/// A phone held sideways: very little height, so the panel packs its rows
/// tighter. Desktop windows and portrait phones keep the normal sizes.
bool _tight(BuildContext context) {
  final s = MediaQuery.of(context).size;
  return !PlatformEnv.isDesktop && s.width > s.height && s.shortestSide < 600;
}

bool _compactChat(BuildContext context) {
  final s = MediaQuery.of(context).size;
  return s.width < 780 || (!PlatformEnv.isDesktop && s.shortestSide < 600);
}

/// Backdrop blur of the right panel only (0 = none, ~40 = very frosted).
/// Change this number to adjust it. Nothing else in the app uses it.
const double _panelBlur = 26;

const LinearGradient _glass = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [Color(0x52FFFFFF), Color(0x42E040FB)],
);

class SocialPanel {
  static const double width = 380;

  /// How far the mini player is pushed left while the panel is open.
  static const double pushAmount = 404;
}

// =============================================================== models

/// hidden  : nobody can see that you are watching anything
/// view    : friends can see you are watching, but cannot join or be invited
/// friends : friends are notified and can join
/// invite  : only friends you invite from the player can join
/// public  : friends are notified and anyone with the invite can join
enum WatchVisibility { hidden, view, friends, invite, public }

extension WatchVisibilityX on WatchVisibility {
  String get wire => name;

  /// Invite buttons only make sense in these modes.
  bool get canInvite =>
      this == WatchVisibility.friends ||
      this == WatchVisibility.invite ||
      this == WatchVisibility.public;

  String get label => switch (this) {
        WatchVisibility.hidden => 'Hidden',
        WatchVisibility.view => 'Visible only',
        WatchVisibility.friends => 'Friends only',
        WatchVisibility.invite => 'Invite only',
        WatchVisibility.public => 'Public',
      };

  IconData get icon => switch (this) {
        WatchVisibility.hidden => Icons.visibility_off_rounded,
        WatchVisibility.view => Icons.visibility_rounded,
        WatchVisibility.friends => Icons.group_rounded,
        WatchVisibility.invite => Icons.mail_rounded,
        WatchVisibility.public => Icons.public_rounded,
      };

  String get blurb => switch (this) {
        WatchVisibility.hidden =>
          'Nobody can see that you are watching anything.',
        WatchVisibility.view =>
          'Friends are notified and can see what you watch, but cannot join.',
        WatchVisibility.friends => 'Friends get a notification and can join.',
        WatchVisibility.invite =>
          'Friends are notified and see what you watch, but need an invite to join.',
        WatchVisibility.public =>
          'Friends are notified and anyone with the invite can join.',
      };

  static WatchVisibility parse(Object? v) {
    final t = '$v';
    if (t == 'private') return WatchVisibility.hidden;
    if (t == 'visible') return WatchVisibility.friends;
    return WatchVisibility.values.firstWhere(
      (e) => e.name == t,
      orElse: () => WatchVisibility.friends,
    );
  }
}

class SocialError implements Exception {
  SocialError(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What a watch card shows. Built from a live session or from an invite.
class _WatchInfo {
  _WatchInfo({
    required this.category,
    required this.path,
    required this.episodePath,
    required this.type,
    required this.label,
  });

  final String category, path, episodePath, label;
  final MediaType type;

  factory _WatchInfo.fromSession(WatchSession s) => _WatchInfo(
        category: s.category,
        path: s.path,
        episodePath: s.episodePath,
        type: s.type,
        label: s.label,
      );

  MediaItem get item =>
      MediaItem.make(category: category, path: path, type: type);

  // labels look like "Show Season 1 Episode 4" or "Show - Episode 4"
  static final RegExp _se = RegExp(
      r'^(.*?)\s+Season\s+(\d+)\s+Episode\s+(\d+)$',
      caseSensitive: false);

  String get showTitle {
    final m = _se.firstMatch(label);
    if (m != null) return m.group(1)!;
    if (type == MediaType.tv && label.contains(' - ')) {
      return label.split(' - ').first;
    }
    return label;
  }

  String get episodeLine {
    if (type != MediaType.tv) return '';
    final m = _se.firstMatch(label);
    if (m != null) return 'Season ${m.group(2)} - Episode ${m.group(3)}';
    final i = label.indexOf(' - ');
    return i >= 0 ? label.substring(i + 3) : '';
  }
}

class SocialUser {
  SocialUser(
    this.username, {
    this.unknown = false,
    this.online = false,
    this.watchingId = '',
    this.watchingLabel = '',
    this.watchingJoinable = false,
  });

  final String username;

  /// The server says this person must be shown as a generic "Unknown User".
  final bool unknown;
  final bool online;

  /// Set when this (visible) friend is watching something right now.
  final String watchingId;
  final String watchingLabel;

  /// Whether the visibility mode lets this friend join without an invite.
  final bool watchingJoinable;

  String get name => unknown ? 'Unknown User' : username;

  factory SocialUser.fromJson(Object? j) {
    if (j is Map) {
      final w = j['watching'];
      return SocialUser(
        '${j['username'] ?? ''}',
        unknown: j['unknown'] == true,
        online: j['online'] == true,
        watchingId: w is Map ? '${w['sessionId'] ?? ''}' : '',
        watchingLabel: w is Map ? '${w['label'] ?? ''}' : '',
        watchingJoinable: w is Map && w['joinable'] == true,
      );
    }
    return SocialUser('$j');
  }
}

class SocialHit {
  SocialHit(this.username, this.relation);
  final String username;

  /// none | friend | outgoing | incoming
  final String relation;
}

class InviteInfo {
  InviteInfo({
    required this.sessionId,
    required this.host,
    required this.category,
    required this.path,
    required this.episodePath,
    required this.type,
    required this.label,
    required this.visibility,
  });

  final String sessionId;
  final String host;
  final String category;
  final String path;
  final String episodePath;
  final MediaType type;
  final String label;
  final WatchVisibility visibility;

  MediaItem get item =>
      MediaItem.make(category: category, path: path, type: type);

  factory InviteInfo.fromJson(Map j) => InviteInfo(
        sessionId: '${j['sessionId'] ?? j['id'] ?? ''}',
        host: '${j['host'] ?? ''}',
        category: '${j['category'] ?? ''}',
        path: '${j['path'] ?? ''}',
        episodePath: '${j['episodePath'] ?? ''}',
        type: j['type'] == 'tv' ? MediaType.tv : MediaType.movie,
        label: '${j['label'] ?? ''}',
        visibility: WatchVisibilityX.parse(j['visibility'] ?? 'invite'),
      );
}

class ReplyRef {
  const ReplyRef({
    required this.id,
    required this.from,
    required this.text,
    this.hasImage = false,
    this.hasVideo = false,
    this.hasClip = false,
    this.hasSticker = false,
  });

  final String id;
  final String from;
  final String text;
  final bool hasImage;
  final bool hasVideo;
  final bool hasClip;
  final bool hasSticker;

  String get summary {
    final t = text.trim();
    if (t.startsWith('[pv_user:')) return 'Shared profile';
    if (t.startsWith('[pv_media:')) return 'Shared movie/show';
    if (t.startsWith('[pv_ep:')) return 'Shared episode';
    if (t.isNotEmpty) return t;
    if (hasSticker) return 'Sticker';
    if (hasClip) return 'Clip';
    if (hasVideo) return 'Video';
    if (hasImage) return 'Photo';
    return 'Message';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'from': from,
        'text': text,
        'hasImage': hasImage,
        'hasVideo': hasVideo,
        'hasClip': hasClip,
      };

  factory ReplyRef.fromMsg(ChatMsg m) => ReplyRef(
        id: m.id,
        from: m.from,
        text: m.text,
        hasImage: m.imageUrl.isNotEmpty,
        hasVideo: m.videoUrl.isNotEmpty,
        hasClip: m.clip != null,
        hasSticker: m.stickerUrl.isNotEmpty,
      );

  factory ReplyRef.fromJson(Map j) => ReplyRef(
        id: '${j['id'] ?? ''}',
        from: '${j['from'] ?? ''}',
        text: '${j['text'] ?? ''}',
        hasImage: j['hasImage'] == true,
        hasVideo: j['hasVideo'] == true,
        hasClip: j['hasClip'] == true,
        hasSticker: j['hasSticker'] == true,
      );
}

/// What the sender sees under a message.
enum MsgStatus { sent, delivered, read }

class SavedSticker {
  const SavedSticker({required this.id, required this.url, this.saved = true});
  final String id;
  final String url;
  final bool? saved;
  bool get isSaved => saved != false;

  factory SavedSticker.fromJson(Map j) => SavedSticker(
        id: '${j['id'] ?? ''}',
        url: '${j['url'] ?? ''}',
        saved: j['saved'] != false,
      );
}

class ChatMsg {
  ChatMsg({
    required this.id,
    required this.from,
    required this.to,
    required this.text,
    required this.imageUrl,
    this.videoUrl = '',
    this.stickerUrl = '',
    required this.at,
    this.invite,
    this.clip,
    this.replyTo,
    this.forwarded = false,
    this.reaction = '',
    this.deliveredAt = 0,
    this.readAt = 0,
  });

  final String id;
  final String from;
  final String to;
  final String text;
  final String imageUrl;
  final String videoUrl;
  final String stickerUrl;
  final int at;
  final InviteInfo? invite;

  /// A clip (source file + range + overlays) sent from the clip editor or a story.
  final Map<String, dynamic>? clip;
  final ReplyRef? replyTo;
  final bool forwarded;
  final String reaction;

  /// Receipts, ms since epoch (0 = not yet). Delivered = the other person's app
  /// received it. Read = they opened the chat.
  int deliveredAt;
  int readAt;

  MsgStatus get status => readAt > 0
      ? MsgStatus.read
      : deliveredAt > 0
          ? MsgStatus.delivered
          : MsgStatus.sent;

  bool get mine => from.toLowerCase() == Api.instance.username.toLowerCase();

  bool get isBigEmoji {
    if (invite != null || clip != null || imageUrl.isNotEmpty || videoUrl.isNotEmpty) return false;
    final t = text.trim();
    if (t.isEmpty || t.length > 16 || t.contains(' ')) return false;
    return !RegExp(r'[A-Za-z0-9\[\]@/_]').hasMatch(t);
  }

  factory ChatMsg.fromJson(Map j) => ChatMsg(
        id: '${j['id']}',
        from: '${j['from'] ?? ''}',
        to: '${j['to'] ?? ''}',
        text: '${j['text'] ?? ''}',
        imageUrl: '${j['image'] ?? ''}',
        videoUrl: '${j['video'] ?? ''}',
        stickerUrl: '${j['sticker'] ?? ''}',
        at: (j['at'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch,
        invite:
            j['invite'] is Map ? InviteInfo.fromJson(j['invite'] as Map) : null,
        clip: j['clip'] is Map
            ? Map<String, dynamic>.from(j['clip'] as Map)
            : null,
        replyTo:
            j['replyTo'] is Map ? ReplyRef.fromJson(j['replyTo'] as Map) : null,
        forwarded: j['forwarded'] == true,
        reaction: '${j['reaction'] ?? ''}',
        deliveredAt: (j['deliveredAt'] as num?)?.toInt() ?? 0,
        readAt: (j['readAt'] as num?)?.toInt() ?? 0,
      );

  String? get sharedUsername {
    final m = RegExp(r'^\[pv_user:([^\]]+)\]$').firstMatch(text.trim());
    return m?.group(1)?.trim();
  }

  ({String category, String path, MediaType type, String title})?
      get sharedMedia {
    final m = RegExp(r'^\[pv_media:([^|]+)\|([^|]+)\|(tv|movie)\|([^\]]*)\]$')
        .firstMatch(text.trim());
    if (m == null) return null;
    return (
      category: m.group(1)!,
      path: m.group(2)!,
      type: m.group(3) == 'tv' ? MediaType.tv : MediaType.movie,
      title: m.group(4)!,
    );
  }

  ({
    String category,
    String showPath,
    String episodePath,
    int season,
    int episode,
    String showName,
    String episodeName,
  })? get sharedEpisode {
    final m = RegExp(
            r'^\[pv_ep:([^|]+)\|([^|]+)\|([^|]+)\|(\d+)\|(\d+)\|([^|]*)\|([^\]]*)\]$')
        .firstMatch(text.trim());
    if (m == null) return null;
    return (
      category: m.group(1)!,
      showPath: m.group(2)!,
      episodePath: m.group(3)!,
      season: int.tryParse(m.group(4)!) ?? 1,
      episode: int.tryParse(m.group(5)!) ?? 1,
      showName: m.group(6)!,
      episodeName: m.group(7)!,
    );
  }

  String get preview {
    if (invite != null) return 'Watch invitation';
    if (sharedUsername != null) return 'Shared profile: @$sharedUsername';
    final sm = sharedMedia;
    if (sm != null) return 'Shared: ${sm.title}';
    final se = sharedEpisode;
    if (se != null) return 'Shared: ${se.showName} S${se.season}E${se.episode}';
    if (stickerUrl.isNotEmpty && text.isEmpty) return 'Sticker';
    if (clip != null && text.isEmpty) return 'Clip';
    if (videoUrl.isNotEmpty && text.isEmpty) return 'Video';
    if (imageUrl.isNotEmpty && text.isEmpty) return 'Photo';
    return text;
  }
}

class ChatPreview {
  ChatPreview(this.user, this.last, this.unread);
  final SocialUser user;
  ChatMsg? last;
  int unread;
}

class SessionMember {
  SessionMember(this.username, this.canControl);
  final String username;
  final bool canControl;
}

class WatchSession {
  WatchSession({
    required this.id,
    required this.host,
    required this.hostUnknown,
    required this.category,
    required this.path,
    required this.episodePath,
    required this.label,
    required this.type,
    required this.visibility,
    required this.position,
    required this.playing,
    required this.active,
    required this.recvAt,
    this.by = '',
    this.viewers = 1,
    this.canControl = true,
    this.lockAll = false,
    this.members = const [],
  });

  final String id;
  final String host;
  final bool hostUnknown;
  final String category;
  final String path;
  final String episodePath;
  final String label;
  final MediaType type;
  final WatchVisibility visibility;
  final double position;
  final bool playing;
  final bool active;
  final DateTime recvAt;

  /// who sent the last play / pause / seek, and how many people are in the session
  final String by;
  final int viewers;

  /// Host-set restrictions: can I pause / seek for everyone? (the host always can)
  final bool canControl;
  final bool lockAll;

  /// Only filled for the host: everyone else in the session and their controls.
  final List<SessionMember> members;

  String get hostName => hostUnknown ? 'Unknown User' : host;
  String get mediaKey => '$category/$path|$episodePath';
  MediaItem get item =>
      MediaItem.make(category: category, path: path, type: type);

  /// Where the session is right now: ticks while playing, frozen while paused.
  double get livePosition =>
      position +
      (playing && active
          ? DateTime.now().difference(recvAt).inMilliseconds / 1000.0
          : 0);

  WatchSession ended() => WatchSession(
        id: id,
        host: host,
        hostUnknown: hostUnknown,
        category: category,
        path: path,
        episodePath: episodePath,
        label: label,
        type: type,
        visibility: visibility,
        position: livePosition,
        playing: false,
        active: false,
        recvAt: DateTime.now(),
        by: by,
        viewers: viewers,
        canControl: canControl,
        lockAll: lockAll,
        members: members,
      );

  factory WatchSession.fromJson(Map j) => WatchSession(
        id: '${j['id']}',
        host: '${j['host'] ?? ''}',
        hostUnknown: j['unknown'] == true || j['hostUnknown'] == true,
        category: '${j['category'] ?? ''}',
        path: '${j['path'] ?? ''}',
        episodePath: '${j['episodePath'] ?? ''}',
        label: '${j['label'] ?? ''}',
        type: j['type'] == 'tv' ? MediaType.tv : MediaType.movie,
        visibility: WatchVisibilityX.parse(j['visibility']),
        position: (j['position'] as num?)?.toDouble() ?? 0,
        playing: j['playing'] == true,
        active: j['active'] != false,
        recvAt: DateTime.now(),
        by: '${j['by'] ?? ''}',
        viewers: (j['viewers'] as num?)?.toInt() ?? 1,
        canControl: j['canControl'] != false,
        lockAll: j['lockAll'] == true,
        members: [
          for (final m in (j['members'] as List? ?? []))
            if (m is Map)
              SessionMember('${m['username'] ?? ''}', m['canControl'] != false),
        ],
      );
}

/// What a notification card is about.
enum NoteKind {
  watch,
  invite,
  friendRequest,
  friendAccepted,
  message,
  downloading,
  download
}

class SocialNote {
  SocialNote({
    required this.kind,
    required this.host,
    this.sessionId = '',
    this.label = '',
    this.visibility = WatchVisibility.friends,
    this.downloadTask,
  });

  final NoteKind kind;

  /// The person the card is about (session host, requester, sender ...).
  final SocialUser host;
  final String sessionId;

  /// Session title, or the message preview.
  final String label;
  final WatchVisibility visibility;
  final DownloadTask? downloadTask;

  bool get isWatch => kind == NoteKind.watch || kind == NoteKind.invite;
}

// ============================================================== service

class SocialService extends ChangeNotifier {
  SocialService._();
  static final SocialService instance = SocialService._();

  final ValueNotifier<bool> panelOpen = ValueNotifier(false);
  final ValueNotifier<bool> reconnectingOverlay = ValueNotifier(false);
  final ValueNotifier<bool> pinned = ValueNotifier(false);
  final ValueNotifier<bool> composerFocused = ValueNotifier(false);
  final ValueNotifier<int> chatSearchTrigger = ValueNotifier(0);
  final ValueNotifier<int> chatReplyTrigger = ValueNotifier(0);
  final ValueNotifier<String?> viewing = ValueNotifier(null);
  final ValueNotifier<String?> viewingVideo = ValueNotifier(null);
  final ValueNotifier<({String text, int serial, bool error})?> statusToast =
      ValueNotifier(null);
  final StreamController<Map<String, dynamic>> wsEvents =
      StreamController<Map<String, dynamic>>.broadcast();
  final ValueNotifier<({String emoji, int serial})?> emojiBurst =
      ValueNotifier(null);
  int _emojiSerial = 0;
  final Map<String, DateTime> _emojiCooldownUntil = {};

  int emojiCooldownRemaining(String peer) {
    final until = _emojiCooldownUntil[peer.trim().toLowerCase()];
    if (until == null) return 0;
    final diff = until.difference(DateTime.now()).inMilliseconds;
    return diff <= 0 ? 0 : (diff / 1000).ceil();
  }

  bool isInSameSessionWith(String peer) {
    final p = peer.trim().toLowerCase();
    if (p.isEmpty) return false;
    final id = _sessionId;
    if (id == null) return false;
    final s = sessions[id];
    if (s == null || !s.active) return false;
    if (s.host.toLowerCase() == p) return true;
    return s.members.any((m) => m.username.toLowerCase() == p);
  }

  void triggerEmojiBurst(String emoji, {String? peer}) {
    if (emoji.trim().isEmpty) return;
    if (peer != null && !isInSameSessionWith(peer)) return;
    emojiBurst.value = (emoji: emoji.trim(), serial: ++_emojiSerial);
  }

  int _toastSerial = 0;

  void Function(Offset globalPos)? onProfileDragUpdate;
  VoidCallback? onProfileDragExit;
  Future<void> Function(List<String> paths, Offset globalPos)?
      onProfileFileDrop;
  bool _nativeDropBound = false;

  void bindNativeDrop() {
    if (_nativeDropBound) return;
    _nativeDropBound = true;
    const MethodChannel('palmvibe/native_file_drop')
        .setMethodCallHandler((call) async {
      if (call.method != 'onFileDrop') return;
      final m = Map<String, dynamic>.from(call.arguments as Map);
      final phase = (m['phase'] as num?)?.toInt() ?? 0;
      final pos = Offset(
          (m['x'] as num?)?.toDouble() ?? 0, (m['y'] as num?)?.toDouble() ?? 0);
      final files = [for (final x in (m['files'] as List? ?? const [])) '$x'];
      if (phase == 0 || phase == 1) {
        onProfileDragUpdate?.call(pos);
      } else if (phase == 2) {
        onProfileDragExit?.call();
      } else if (phase == 3) {
        final fn = onProfileFileDrop;
        if (fn != null) await fn(files, pos);
      }
    });
  }

  /// True while something outside the panel (the file picker) is open, so the
  /// panel must not slide away.
  final ValueNotifier<bool> holdOpen = ValueNotifier(false);

  List<SocialUser> friends = [];
  List<SavedSticker> stickers = [];
  List<SavedSticker> recentStickers = [];
  List<String> incoming = [];
  List<String> outgoing = [];
  List<String> blocked = [];
  List<ChatPreview> conversations = [];
  WatchVisibility visibility = WatchVisibility.friends;
  final Map<String, List<ChatMsg>> chats = {};

  /// Chats whose messages were fetched at least once. Lets the chat page tell
  /// "still loading" apart from "really empty".
  final Set<String> chatsLoaded = {};
  final Set<String> _surfacedRequests = {};
  final Set<String> _surfacedAccepted = {};
  final Set<String> _surfacedUnreadIds = {};
  final Map<String, String> clipReactions = {};
  final Map<String, Timer> _typingExpiry = {};
  final Set<String> typingUsers = {};
  DateTime _lastTypingSent = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastTypingTo = '';
  final Map<String, WatchSession> sessions = {};
  final List<SocialNote> notes = [];

  /// lowercase username -> epoch ms when mute expires (-1 = until turned back on)
  final Map<String, int> mutedUntil = {};
  final ValueNotifier<String?> mutePromptUser = ValueNotifier(null);
  final ValueNotifier<String?> deletePromptUser = ValueNotifier(null);
  final ValueNotifier<ChatMsg?> forwardMsg = ValueNotifier(null);
  String? currentChat;
  String? profileUser;
  String? _chatBeforeProfile;
  bool connected = false;

  /// The session I am hosting (null when I am not watching or it is hidden).
  WatchSession? mySession;

  /// The session I joined and keep in sync with.
  String? followId;

  bool _started = false;
  String _activeUser = '';
  bool _connecting = false;
  bool _opening = false;
  WebSocketChannel? _ws;
  Timer? _reconnect;
  Timer? _beat;
  Timer? _poll;

  String? _hostKey;
  String? _hostItemId;
  String? _hostId;
  int _hostSeq = 0;
  double _lastPos = 0;
  DateTime _lastPosAt = DateTime.now();
  DateTime _lastPush = DateTime.fromMillisecondsSinceEpoch(0);
  bool _lastPlaying = false;
  String? _followKey;

  bool _followSeen = false;
  Timer? _leaveT;
  DateTime _suppressUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool get _suppressed => DateTime.now().isBefore(_suppressUntil);

  /// The session I am in right now, as host or as a joined viewer.
  String? get _sessionId => _hostId ?? followId;

  String get me => Api.instance.username;

  // ------------------------------------------------------------- lifecycle

  void start() {
    bindNativeDrop();
    final current = Api.instance.username.trim().toLowerCase();
    if (_started && _activeUser == current) return;
    if (_started) stop();
    _started = true;
    _activeUser = current;
    final hub = PlayerHub.instance;
    hub.addListener(_onHub);
    hub.position.addListener(_onPos);
    _beat = Timer.periodic(const Duration(seconds: 8), (_) {
      if (_hostId != null) _pushState();
    });
    _poll = Timer.periodic(const Duration(seconds: 15), (_) => _pollSessions());
    storiesVersion.addListener(refreshActiveStories);
    unawaited(refreshActiveStories());
    unawaited(_loadMutes());
    unawaited(refresh());
    unawaited(_connect());
    _onHub();
  }

  void stop() {
    if (!_started) return;
    _started = false;
    _activeUser = '';
    storiesVersion.removeListener(refreshActiveStories);
    final hub = PlayerHub.instance;
    hub.removeListener(_onHub);
    hub.position.removeListener(_onPos);
    _beat?.cancel();
    _poll?.cancel();
    _reconnect?.cancel();
    try {
      _ws?.sink.close();
    } catch (_) {}
    _ws = null;
    connected = false;
    friends = [];
    stickers = [];
    recentStickers = [];
    incoming = [];
    outgoing = [];
    blocked = [];
    conversations = [];
    chats.clear();
    chatsLoaded.clear();
    _surfacedRequests.clear();
    _surfacedAccepted.clear();
    _surfacedUnreadIds.clear();
    for (final t in _typingExpiry.values) {
      t.cancel();
    }
    _typingExpiry.clear();
    typingUsers.clear();
    sessions.clear();
    notes.clear();
    mutedUntil.clear();
    mutePromptUser.value = null;
    deletePromptUser.value = null;
    currentChat = null;
    profileUser = null;
    mySession = null;
    followId = null;
    _followKey = null;
    _leaveT?.cancel();
    _revertT?.cancel();
    _followSeen = false;
    _hostId = null;
    _hostKey = null;
    _hostItemId = null;
    _hostSeq++;
    panelOpen.value = false;
    pinned.value = false;
    holdOpen.value = false;
    viewing.value = null;
    notifyListeners();
  }

  // ------------------------------------------------------------ networking

  Future<Map<String, dynamic>> _call(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final uri = Api.instance.uri(path, query);
    final headers = {
      ...Api.instance.headers,
      if (method != 'GET') 'Content-Type': 'application/json',
    };
    final response = method == 'GET'
        ? await http
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 15))
        : await http
            .post(uri, headers: headers, body: jsonEncode(body ?? {}))
            .timeout(const Duration(seconds: 120));

    Map<String, dynamic> json = {};
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) json = Map<String, dynamic>.from(decoded);
    } catch (_) {}

    if (response.statusCode != 200 || json['success'] == false) {
      throw SocialError(
        '${json['error'] ?? 'The server answered ${response.statusCode}.'}',
      );
    }
    return json;
  }

  void markRead(String user) {
    final u = user.trim().toLowerCase();
    if (u.isEmpty) return;
    var changed = false;
    for (final c in conversations) {
      if (c.user.username.toLowerCase() == u && c.unread > 0) {
        c.unread = 0;
        changed = true;
      }
    }
    if (changed) notifyListeners();
    unawaited(_fire('/api/social/read', {'with': user}));
  }

  Future<void> _fire(String path, Map<String, dynamic> body) async {
    try {
      await _call('POST', path, body: body);
    } catch (_) {}
  }

  Future<String?> _simple(String path, Map<String, dynamic> body) async {
    try {
      await _call('POST', path, body: body);
      await refresh();
      return null;
    } on SocialError catch (e) {
      return e.message;
    } catch (_) {
      return 'Could not reach the server.';
    }
  }

  Future<void> _connect() async {
    if (!_started || _connecting || _ws != null) return;
    _connecting = true;
    try {
      final base = Api.instance.uri(
        '/api/social/ws',
        {'auth': Api.instance.authToken},
      );
      final wsUri = base.replace(scheme: base.scheme == 'https' ? 'wss' : 'ws');
      final ws = WebSocketChannel.connect(wsUri);
      await ws.ready.timeout(const Duration(seconds: 10));

      if (!_started) {
        await ws.sink.close();
        return;
      }

      _ws = ws;
      connected = true;
      notifyListeners();
      ws.stream.listen(
        _onWs,
        onDone: _onWsClosed,
        onError: (Object _) => _onWsClosed(),
        cancelOnError: true,
      );
      unawaited(refresh());
      if (currentChat != null) unawaited(loadMessages(currentChat!));
    } catch (_) {
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _onWsClosed() {
    _ws = null;
    connected = false;
    notifyListeners();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (!_started) return;
    _reconnect?.cancel();
    _reconnect = Timer(const Duration(seconds: 4), _connect);
  }

  void _onWs(dynamic raw) {
    try {
      final m = jsonDecode(raw as String);
      if (m is! Map) return;
      wsEvents.add(Map<String, dynamic>.from(m));
      switch ('${m['type']}') {
        case 'typing':
          final who = '${m['from'] ?? m['user'] ?? ''}'.trim().toLowerCase();
          final isTyping = m['typing'] != false;
          if (who.isNotEmpty) {
            _typingExpiry.remove(who)?.cancel();
            if (isTyping) {
              typingUsers.add(who);
              _typingExpiry[who] = Timer(const Duration(seconds: 5), () {
                _typingExpiry.remove(who);
                if (typingUsers.remove(who)) notifyListeners();
              });
            } else {
              typingUsers.remove(who);
            }
            notifyListeners();
          }
          break;
        case 'message':
          final parsed = ChatMsg.fromJson(m['message'] as Map);
          if (!parsed.mine) {
            final senderKey = parsed.from.trim().toLowerCase();
            _typingExpiry.remove(senderKey)?.cancel();
            typingUsers.remove(senderKey);
          }
          _addMessage(parsed, live: true);
          break;
        case 'receipts':
          _applyReceipts(m);
          break;
        case 'reaction':
          final targetId = '${m['messageId'] ?? ''}';
          final emoji = '${m['reaction'] ?? ''}';
          if (targetId.isNotEmpty) {
            if (emoji.isEmpty) {
              clipReactions.remove(targetId);
            } else {
              clipReactions[targetId] = emoji;
            }
            notifyListeners();
          }
          break;
        case 'friends_changed':
          unawaited(refresh());
          break;
        case 'friend_request':
          final reqUser = '${m['user'] ?? ''}';
          if (reqUser.isNotEmpty) _surfacedRequests.add(reqUser.toLowerCase());
          unawaited(refresh());
          _pushNote(SocialNote(
            kind: NoteKind.friendRequest,
            host: SocialUser(reqUser),
          ));
          if (reqUser.isNotEmpty) {
            DesktopNotify.instance.show(
              title: 'Friend Request',
              body: '$reqUser sent you a friend request',
              avatarUser: reqUser,
              onClick: () => _focusAppAndOpen(),
            );
          }
          break;
        case 'friend_accepted':
          final accUser = '${m['user'] ?? ''}';
          if (accUser.isNotEmpty) _surfacedAccepted.add(accUser.toLowerCase());
          unawaited(refresh());
          _pushNote(SocialNote(
            kind: NoteKind.friendAccepted,
            host: SocialUser(accUser),
          ));
          if (accUser.isNotEmpty) {
            DesktopNotify.instance.show(
              title: 'Friend Request Accepted',
              body: '$accUser accepted your friend request',
              avatarUser: accUser,
              replyUser: accUser,
              onClick: () => _focusAppAndOpen(chatUser: accUser),
            );
          }
          break;
        case 'member':
          final id = '${m['id']}';
          final who = '${m['user'] ?? 'Someone'}';
          final joined = m['joined'] == true;
          if (id == _sessionId) {
            final hub = PlayerHub.instance;
            final text = joined ? '$who joined' : '$who left';
            if (hub.isPlayerOpen) {
              // same capsule as the volume / subtitle indicators
              hub.flash(text,
                  icon: joined
                      ? Icons.person_add_alt_1_rounded
                      : Icons.person_remove_rounded);
            } else {
              toast(text);
            }
            DesktopNotify.instance.show(
              title: 'Watch Party',
              body: text,
              onClick: () => _focusAppAndOpen(),
            );
          }
          unawaited(ensureSession(id, force: true));
          break;
        case 'session_started':
          final s = WatchSession.fromJson(m['session'] as Map);
          sessions[s.id] = s;
          if (s.host.toLowerCase() != me.toLowerCase()) {
            final hostUser = SocialUser(s.host, unknown: s.hostUnknown);
            _pushNote(SocialNote(
              kind: NoteKind.watch,
              sessionId: s.id,
              host: hostUser,
              label: s.label,
              visibility: s.visibility,
            ));
            if (!isMuted(s.host)) {
              DesktopNotify.instance.show(
                title: '${hostUser.name} started watching',
                body: s.label,
                avatarUser: s.hostUnknown ? null : s.host,
                onClick: () => _focusAppAndOpen(),
              );
            }
          }
          notifyListeners();
          break;
        case 'session':
          final s = WatchSession.fromJson(m['session'] as Map);
          sessions[s.id] = s;
          if (s.host.toLowerCase() == me.toLowerCase() && s.id == _hostId) {
            mySession = s;
          }
          if (s.id == followId || s.id == _hostId) _applyState(s);
          notifyListeners();
          break;
        case 'session_ended':
          final id = '${m['id']}';
          final old = sessions[id];
          if (old != null) sessions[id] = old.ended();
          notes.removeWhere((n) => n.sessionId == id);
          if (id == followId) {
            _endFollow('${old?.hostName ?? 'The host'} stopped watching');
          }
          notifyListeners();
          break;
      }
    } catch (_) {}
  }

  // ------------------------------------------------------------ state sync

  Future<void> refresh() async {
    if (!_started) return;
    try {
      final j = await _call('GET', '/api/social/state');
      friends = [
        for (final f in (j['friends'] as List? ?? [])) SocialUser.fromJson(f),
      ];
      incoming = [for (final u in (j['incoming'] as List? ?? [])) '$u'];
      outgoing = [for (final u in (j['outgoing'] as List? ?? [])) '$u'];
      blocked = [for (final u in (j['blocked'] as List? ?? [])) '$u'];
      visibility = WatchVisibilityX.parse(j['visibility']);
      conversations = [
        for (final c in (j['conversations'] as List? ?? []))
          if (c is Map)
            ChatPreview(
              SocialUser.fromJson(c['user'] ?? c['username']),
              c['last'] is Map ? ChatMsg.fromJson(c['last'] as Map) : null,
              (c['unread'] as num?)?.toInt() ?? 0,
            ),
      ]..sort((a, b) => (b.last?.at ?? 0).compareTo(a.last?.at ?? 0));
      // Detect friends who accepted our request while we were offline
      try {
        final prefs = await SharedPreferences.getInstance();
        final cacheKey = 'palmvibe_known_friends_$_activeUser';
        final prevRaw = prefs.getStringList(cacheKey);
        final currentLow = {
          for (final f in friends)
            if (f.username.isNotEmpty) f.username.toLowerCase(): f.username
        };
        if (prevRaw != null) {
          final prevSet = {for (final u in prevRaw) u.toLowerCase()};
          for (final entry in currentLow.entries) {
            if (!prevSet.contains(entry.key) &&
                _surfacedAccepted.add(entry.key)) {
              final who = entry.value;
              _pushNote(SocialNote(
                kind: NoteKind.friendAccepted,
                host: SocialUser(who),
              ));
              DesktopNotify.instance.show(
                title: 'Friend Request Accepted',
                body: '$who accepted your friend request',
                avatarUser: who,
                replyUser: who,
                onClick: () => _focusAppAndOpen(chatUser: who),
              );
            }
          }
        }
        await prefs.setStringList(cacheKey, currentLow.values.toList());
      } catch (_) {}

      // Surface pending incoming friend requests on login / account switch
      for (final reqUser in incoming) {
        final key = reqUser.toLowerCase();
        if (key.isNotEmpty && _surfacedRequests.add(key)) {
          _pushNote(SocialNote(
            kind: NoteKind.friendRequest,
            host: SocialUser(reqUser),
          ));
          DesktopNotify.instance.show(
            title: 'Friend Request',
            body: '$reqUser sent you a friend request',
            onClick: () => _focusAppAndOpen(),
          );
        }
      }

      // Surface unread messages & watch-party invites on login / account switch
      for (final c in conversations) {
        final last = c.last;
        final viewingIt =
            currentChat?.toLowerCase() == c.user.username.toLowerCase() &&
                panelOpen.value;
        if (viewingIt && c.unread > 0) {
          c.unread = 0;
          unawaited(loadMessages(c.user.username));
        }
        if (c.unread > 0 &&
            last != null &&
            !last.mine &&
            !viewingIt &&
            !isMuted(c.user.username) &&
            _surfacedUnreadIds.add(last.id)) {
          if (last.invite != null) {
            unawaited(ensureSession(last.invite!.sessionId, force: true));
            _pushNote(SocialNote(
              kind: NoteKind.invite,
              sessionId: last.invite!.sessionId,
              host: c.user,
              label: last.invite!.label,
              visibility: last.invite!.visibility,
            ));
            DesktopNotify.instance.show(
              title: 'Watch Party Invite from ${c.user.name}',
              body: last.invite!.label,
              avatarUser: c.user.unknown ? null : c.user.username,
              onClick: () => _focusAppAndOpen(chatUser: c.user.username),
            );
          } else {
            _pushNote(SocialNote(
              kind: NoteKind.message,
              host: c.user,
              label: last.preview,
            ));
            DesktopNotify.instance.show(
              title: c.user.name,
              body: last.preview,
              avatarUser: c.user.unknown ? null : c.user.username,
              replyUser: c.user.unknown ? null : c.user.username,
              onClick: () => _focusAppAndOpen(chatUser: c.user.username),
            );
          }
        }
      }
      // friends who are watching: load their sessions so the card can show them
      for (final f in friends) {
        if (f.watchingId.isNotEmpty) {
          unawaited(ensureSession(f.watchingId, force: true));
        }
      }
      unawaited(loadStickers());
      notifyListeners();
    } catch (_) {}
  }

  Future<void> loadStickers() async {
    try {
      final j = await _call('GET', '/api/social/stickers');
      stickers = [
        for (final s in (j['stickers'] as List? ?? []))
          if (s is Map) SavedSticker.fromJson(s),
      ];
      recentStickers = [
        for (final s in (j['recent'] as List? ?? []))
          if (s is Map) SavedSticker.fromJson(s),
      ];
      notifyListeners();
    } catch (_) {}
  }

  void bumpRecentSticker(String url) {
    final hit = recentStickers.where((s) => s.url == url).firstOrNull ??
        stickers.where((s) => s.url == url).firstOrNull;
    if (hit == null) return;
    recentStickers = [
      hit,
      ...recentStickers.where((s) => s.id != hit.id),
    ].take(19).toList();
    notifyListeners();
  }

  Future<Uint8List?> fetchStickerUrl(String url) async {
    try {
      final j = await _call('POST', '/api/social/stickers/fetch-url',
          body: {'url': url});
      final b64 = '${j['image'] ?? ''}';
      if (b64.isNotEmpty) return base64Decode(b64);
    } on SocialError catch (e) {
      toast(e.message, error: true);
    } catch (_) {
      toast('Could not download image.', error: true);
    }
    return null;
  }

  Future<Uint8List?> cutoutStickerBytes(Uint8List rawBytes) async {
    try {
      final prepared = await prepareImage(rawBytes);
      final j = await _call('POST', '/api/social/stickers/cutout', body: {
        'image': base64Encode(prepared),
      });
      final b64 = '${j['cutout'] ?? ''}';
      if (b64.isNotEmpty) return base64Decode(b64);
    } on SocialError catch (e) {
      toast(e.message, error: true);
    } catch (_) {
      toast('Background removal timed out.', error: true);
    }
    return null;
  }

  Future<SavedSticker?> commitRecentSticker(Uint8List rawBytes) async {
    try {
      final prepared = await prepareImage(rawBytes);
      final j = await _call('POST', '/api/social/stickers/commit', body: {
        'image': base64Encode(prepared),
      });
      if (j['sticker'] is Map) {
        final created = SavedSticker.fromJson(j['sticker'] as Map);
        recentStickers = [
          created,
          ...recentStickers.where((s) => s.id != created.id),
        ].take(19).toList();
        notifyListeners();
        return created;
      }
    } on SocialError catch (e) {
      toast(e.message, error: true);
    } catch (_) {
      toast('Could not prepare sticker.', error: true);
    }
    return null;
  }

  Future<void> favoriteSticker(String id) async {
    try {
      final j = await _call('POST', '/api/social/stickers/favorite',
          body: {'id': id});
      if (j['sticker'] is Map) {
        final fav = SavedSticker.fromJson(j['sticker'] as Map);
        stickers = [fav, ...stickers.where((s) => s.id != fav.id)];
        recentStickers = [
          for (final r in recentStickers)
            if (r.id == id) fav else r,
        ];
        notifyListeners();
        toast('Added to Favorites!');
      }
    } on SocialError catch (e) {
      toast(e.message, error: true);
    } catch (_) {}
  }

  Future<({String url, String token})?> createPhoneImportSession() async {
    try {
      final j = await _call('POST', '/api/social/stickers/qr-session');
      final url = '${j['url'] ?? ''}';
      final token = '${j['token'] ?? ''}';
      if (url.isNotEmpty && token.isNotEmpty) return (url: url, token: token);
    } on SocialError catch (e) {
      toast(e.message, error: true);
    } catch (_) {}
    return null;
  }

  Future<Map<String, dynamic>?> fetchQrImportStatus(String token) async {
    try {
      return await _call('GET',
          '/api/social/stickers/qr-status/${Uri.encodeComponent(token)}');
    } catch (_) {
      return null;
    }
  }

  Future<void> deleteSticker(String id) async {
    stickers = stickers.where((s) => s.id != id).toList();
    recentStickers = [
      for (final r in recentStickers)
        if (r.id == id) SavedSticker(id: r.id, url: r.url, saved: false) else r,
    ];
    notifyListeners();
    await _fire('/api/social/stickers/delete', {'id': id});
  }

  List<SocialUser> sortedFriendsByRecent() {
    final lastAt = <String, int>{};
    for (final c in conversations) {
      final at = c.last?.at ?? 0;
      if (at > 0) {
        lastAt[c.user.username.trim().toLowerCase()] = at;
      }
    }
    final list = [
      for (final f in friends)
        if (!f.unknown) f,
    ];
    list.sort((a, b) {
      final ta = lastAt[a.username.trim().toLowerCase()] ?? 0;
      final tb = lastAt[b.username.trim().toLowerCase()] ?? 0;
      if (ta != tb) return tb.compareTo(ta);
      return a.username.toLowerCase().compareTo(b.username.toLowerCase());
    });
    return list;
  }

  SocialUser userFor(String username) {
    for (final f in friends) {
      if (f.username == username) return f;
    }
    for (final c in conversations) {
      if (c.user.username == username) return c.user;
    }
    return SocialUser(username);
  }

  bool isBlockedByMe(String username) =>
      blocked.any((b) => b.toLowerCase() == username.toLowerCase());

  String get _mutePrefKey => 'palmvibe_muted_$_activeUser';

  Future<void> _loadMutes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_mutePrefKey) ?? '';
      mutedUntil.clear();
      if (raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          decoded.forEach((k, v) {
            final exp = (v as num?)?.toInt() ?? 0;
            if (exp == -1 || exp > now) {
              mutedUntil['$k'.toLowerCase()] = exp;
            }
          });
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _saveMutes() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_mutePrefKey, jsonEncode(mutedUntil));
    } catch (_) {}
  }

  bool isMuted(String username) {
    final key = username.trim().toLowerCase();
    final exp = mutedUntil[key];
    if (exp == null) return false;
    if (exp == -1) return true;
    if (DateTime.now().millisecondsSinceEpoch >= exp) {
      mutedUntil.remove(key);
      unawaited(_saveMutes());
      return false;
    }
    return true;
  }

  Future<void> muteChat(String username, Duration? duration) async {
    final key = username.trim().toLowerCase();
    if (key.isEmpty) return;
    mutedUntil[key] = duration == null
        ? -1
        : DateTime.now().add(duration).millisecondsSinceEpoch;
    notes.removeWhere((n) =>
        n.kind == NoteKind.message && n.host.username.toLowerCase() == key);
    notifyListeners();
    await _saveMutes();
  }

  Future<void> unmuteChat(String username) async {
    final key = username.trim().toLowerCase();
    if (mutedUntil.remove(key) != null) {
      notifyListeners();
      await _saveMutes();
    }
  }

  Future<void> deleteChat(String username) async {
    final key = username.trim().toLowerCase();
    chats.removeWhere((k, _) => k.toLowerCase() == key);
    chatsLoaded.removeWhere((k) => k.toLowerCase() == key);
    conversations.removeWhere((c) => c.user.username.toLowerCase() == key);
    if (currentChat?.toLowerCase() == key) currentChat = null;
    notifyListeners();
    await _fire('/api/social/messages/delete', {'with': username});
  }

  // ---------------------------------------------------------------- friends

  Future<List<SocialHit>> search(String q) async {
    try {
      final j = await _call('GET', '/api/social/users/search', query: {'q': q});
      return [
        for (final u in (j['users'] as List? ?? []))
          if (u is Map)
            SocialHit('${u['username']}', '${u['relation'] ?? 'none'}'),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<String?> addFriend(String u) =>
      _simple('/api/social/friends/request', {'username': u});
  Future<String?> acceptFriend(String u) =>
      _simple('/api/social/friends/accept', {'username': u});
  Future<String?> declineFriend(String u) =>
      _simple('/api/social/friends/decline', {'username': u});
  Future<String?> cancelRequest(String u) =>
      _simple('/api/social/friends/cancel', {'username': u});
  Future<String?> removeFriend(String u) =>
      _simple('/api/social/friends/remove', {'username': u});
  Future<String?> blockUser(String u) =>
      _simple('/api/social/block', {'username': u});
  Future<String?> unblockUser(String u) =>
      _simple('/api/social/unblock', {'username': u});

  // ------------------------------------------------------------------- chat

  void openProfile(String user) {
    final target = user.trim();
    if (target.isEmpty) return;
    _chatBeforeProfile = currentChat;
    profileUser = target;
    currentChat = null;
    panelOpen.value = true;
    notifyListeners();
  }

  void closeProfile() {
    profileUser = null;
    if (_chatBeforeProfile != null) {
      currentChat = _chatBeforeProfile;
      _chatBeforeProfile = null;
    }
    notifyListeners();
  }

  Future<void> openChat(String user) async {
    currentChat = user;
    for (final c in conversations) {
      if (c.user.username.toLowerCase() == user.toLowerCase()) c.unread = 0;
    }
    notifyListeners();
    unawaited(_fire('/api/social/read', {'with': user}));
    await loadMessages(user);
  }

  void closeChat() {
    currentChat = null;
    composerFocused.value = false;
    notifyListeners();
    unawaited(refresh());
  }

  Future<void> loadMessages(String user) async {
    try {
      await _loadMessages(user);
    } finally {
      chatsLoaded.add(user);
      notifyListeners();
    }
  }

  Future<void> _loadMessages(String user) async {
    try {
      final j =
          await _call('GET', '/api/social/messages', query: {'with': user});
      final fetched = [
        for (final m in (j['messages'] as List? ?? []))
          if (m is Map) ChatMsg.fromJson(m),
      ];
      final existing = chats[user] ?? const <ChatMsg>[];
      final byId = <String, ChatMsg>{
        for (final m in existing) m.id: m,
        for (final m in fetched) m.id: m,
      };
      final merged = byId.values.toList()..sort((a, b) => a.at.compareTo(b.at));
      final hadNewFromPeer = merged.length > existing.length &&
          currentChat?.toLowerCase() == user.toLowerCase() &&
          panelOpen.value;
      chats[user] = merged;
      for (final m in merged) {
        if (m.invite != null) unawaited(ensureSession(m.invite!.sessionId));
      }
      if (hadNewFromPeer) {
        unawaited(_fire('/api/social/read', {'with': user}));
      }
      notifyListeners();
    } catch (_) {}
  }

  /// The other person's app received / opened my messages: update the ticks.
  void _applyReceipts(Map m) {
    final at =
        (m['at'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch;
    final delivered = <String>{
      for (final id in (m['delivered'] as List? ?? const [])) '$id',
    };
    final read = <String>{
      for (final id in (m['read'] as List? ?? const [])) '$id',
    };
    if (delivered.isEmpty && read.isEmpty) return;

    var changed = false;
    void touch(ChatMsg x) {
      if (!x.mine) return;
      final isRead = read.contains(x.id);
      if ((isRead || delivered.contains(x.id)) && x.deliveredAt == 0) {
        x.deliveredAt = at;
        changed = true;
      }
      if (isRead && x.readAt == 0) {
        x.readAt = at;
        changed = true;
      }
    }

    for (final list in chats.values) {
      list.forEach(touch);
    }
    for (final c in conversations) {
      final last = c.last;
      if (last != null) touch(last);
    }
    if (changed) notifyListeners();
  }

  void _addMessage(ChatMsg m, {bool live = false}) {
    final peer = m.mine ? m.to : m.from;
    final list = chats.putIfAbsent(peer, () => []);
    if (list.any((x) => x.id == m.id)) return;
    list.add(m);
    if (live) _surfacedUnreadIds.add(m.id);

    final viewingIt = currentChat == peer && panelOpen.value;
    var found = false;
    for (final c in conversations) {
      if (c.user.username == peer) {
        c.last = m;
        if (!m.mine && !viewingIt) c.unread++;
        found = true;
      }
    }
    conversations.sort((a, b) => (b.last?.at ?? 0).compareTo(a.last?.at ?? 0));
    if (!found) unawaited(refresh());
    if (viewingIt && !m.mine) {
      unawaited(_fire('/api/social/read', {'with': peer}));
    }

    if (m.invite != null) {
      unawaited(ensureSession(m.invite!.sessionId, force: true));
      if (live && !m.mine && !viewingIt) {
        final sender = userFor(m.from);
        _pushNote(SocialNote(
          kind: NoteKind.invite,
          sessionId: m.invite!.sessionId,
          host: sender,
          label: m.invite!.label,
          visibility: m.invite!.visibility,
        ));
        if (!isMuted(m.from)) {
          DesktopNotify.instance.show(
            title: 'Watch Party Invite from ${sender.name}',
            body: m.invite!.label,
            avatarUser: sender.unknown ? null : m.from,
            onClick: () => _focusAppAndOpen(chatUser: m.from),
          );
        }
      }
    }
    if (live && m.isBigEmoji) {
      triggerEmojiBurst(m.text.trim(), peer: peer);
    }
    if (m.invite == null && live && !m.mine && !viewingIt && !isMuted(m.from)) {
      final sender = userFor(m.from);
      _pushNote(SocialNote(
        kind: NoteKind.message,
        host: sender,
        label: m.preview,
      ));
      DesktopNotify.instance.show(
        title: sender.name,
        body: m.preview,
        avatarUser: sender.unknown ? null : m.from,
        replyUser: sender.unknown ? null : m.from,
        onClick: () => _focusAppAndOpen(chatUser: m.from),
      );
    }
    notifyListeners();
  }

  Future<void> reactToClip({
    required String to,
    required String messageId,
    required String emoji,
  }) async {
    if (emoji.isEmpty) {
      clipReactions.remove(messageId);
    } else {
      clipReactions[messageId] = emoji;
    }
    notifyListeners();
    try {
      await _call('POST', '/api/social/messages/react', body: {
        'to': to,
        'messageId': messageId,
        'reaction': emoji,
      });
    } catch (_) {}
  }

  bool isPeerTyping(String username) =>
      typingUsers.contains(username.trim().toLowerCase());

  void sendTyping(String to, {bool typing = true}) {
    final ws = _ws;
    final target = to.trim();
    if (ws == null || target.isEmpty) return;
    final now = DateTime.now();
    if (typing &&
        _lastTypingTo.toLowerCase() == target.toLowerCase() &&
        now.difference(_lastTypingSent).inMilliseconds < 1800) {
      return;
    }
    _lastTypingTo = typing ? target : '';
    _lastTypingSent = typing ? now : DateTime.fromMillisecondsSinceEpoch(0);
    try {
      ws.sink.add(jsonEncode({
        'type': 'typing',
        'to': target,
        'typing': typing,
      }));
    } catch (_) {}
  }

  Future<String?> sendMessage(
    String to, {
    String text = '',
    Uint8List? image,
    Uint8List? video,
    String? stickerUrl,
    String? inviteSessionId,
    Map<String, dynamic>? clip,
    String? storyId,
    ReplyRef? replyTo,
    bool forwarded = false,
  }) async {
    final clientId =
        '${DateTime.now().microsecondsSinceEpoch}_${math.Random().nextInt(999999)}';
    final payload = <String, dynamic>{
      'to': to,
      'text': text,
      'clientId': clientId,
      if (image != null) 'image': base64Encode(image),
      if (video != null) 'video': base64Encode(video),
      if (stickerUrl != null && stickerUrl.isNotEmpty) 'sticker': stickerUrl,
      if (inviteSessionId != null) 'sessionId': inviteSessionId,
      if (clip != null) 'clip': clip,
      if (storyId != null) 'storyId': storyId,
      if (replyTo != null) 'replyTo': replyTo.toJson(),
      if (forwarded) 'forwarded': true,
    };

    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final j = await _call('POST', '/api/social/messages', body: payload);
        if (j['message'] is Map) {
          _addMessage(ChatMsg.fromJson(j['message'] as Map));
        }
        return null;
      } on SocialError catch (e) {
        return e.message;
      } catch (_) {
        if (attempt == 2) return 'Could not reach the server.';
        await Future<void>.delayed(Duration(milliseconds: 600 * (attempt + 1)));
      }
    }
    return 'Could not reach the server.';
  }

  Future<String?> forwardMessage(ChatMsg msg, List<String> recipients) async {
    if (recipients.isEmpty) return 'Pick at least one friend.';
    Uint8List? imgBytes;
    Uint8List? vidBytes;

    try {
      if (msg.imageUrl.isNotEmpty) {
        final r = await http
            .get(Uri.parse(_mediaUrl(msg.imageUrl)), headers: Api.instance.headers)
            .timeout(const Duration(seconds: 30));
        if (r.statusCode == 200 && r.bodyBytes.isNotEmpty) {
          imgBytes = r.bodyBytes;
        } else {
          return 'Could not load that photo to forward.';
        }
      }
      if (msg.videoUrl.isNotEmpty) {
        final r = await http
            .get(Uri.parse(_mediaUrl(msg.videoUrl)), headers: Api.instance.headers)
            .timeout(const Duration(seconds: 60));
        if (r.statusCode == 200 && r.bodyBytes.isNotEmpty) {
          vidBytes = r.bodyBytes;
        } else {
          return 'Could not load that video to forward.';
        }
      }
    } catch (_) {
      return 'Could not download media to forward.';
    }

    String? firstErr;
    var okCount = 0;
    for (final to in recipients) {
      final err = await sendMessage(
        to,
        text: msg.invite != null ? '' : msg.text,
        image: imgBytes,
        video: vidBytes,
        stickerUrl: msg.stickerUrl.isNotEmpty ? msg.stickerUrl : null,
        clip: msg.clip,
        forwarded: true,
      );
      if (err == null) {
        okCount++;
      } else {
        firstErr ??= err;
      }
    }
    if (okCount > 0) {
      toast(okCount == 1
          ? 'Forwarded to ${recipients.first}'
          : 'Forwarded to $okCount friends');
      return null;
    }
    return firstErr ?? 'Could not forward message.';
  }

  static bool _isAnimatedImage(Uint8List b) {
    if (b.length >= 6 &&
        b[0] == 0x47 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x38) {
      return true;
    }
    if (b.length >= 16 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      if (b.length > 20 &&
          b[12] == 0x56 &&
          b[13] == 0x50 &&
          b[14] == 0x38 &&
          b[15] == 0x58 &&
          (b[20] & 0x02) != 0) {
        return true;
      }
      final head = String.fromCharCodes(b.take(64));
      if (head.contains('ANIM')) return true;
    }
    return false;
  }

  /// Big pictures are shrunk before they are sent (the server limit is small).
  static Future<Uint8List> prepareImage(Uint8List bytes) async {
    if (_isAnimatedImage(bytes)) return bytes;
    try {
      var codec = await ui.instantiateImageCodec(bytes);
      var frame = await codec.getNextFrame();
      final w = frame.image.width, h = frame.image.height;
      frame.image.dispose();
      final big = math.max(w, h) > 1600;
      if (!big && bytes.length < 1500 * 1024) return bytes;
      final scale = big ? 1600 / math.max(w, h) : 1.0;
      codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: math.max(1, (w * scale).round()),
        targetHeight: math.max(1, (h * scale).round()),
      );
      frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      if (data != null) return data.buffer.asUint8List();
    } catch (_) {}
    return bytes;
  }

  // --------------------------------------------------------------- sessions

  Future<void> ensureSession(String id, {bool force = false}) async {
    if (!force && sessions.containsKey(id)) return;
    try {
      final j =
          await _call('GET', '/api/social/sessions/info', query: {'id': id});
      final s = j['session'];
      if (s is Map) {
        final parsed = WatchSession.fromJson(s);
        sessions[id] = parsed;
        // keep the host card (viewer count, controls) in step with the server
        if (id == _hostId && parsed.active) mySession = parsed;
      } else if (sessions[id] != null) {
        sessions[id] = sessions[id]!.ended();
      }
      notifyListeners();
    } catch (_) {}
  }

  void _pollSessions() {
    final activeChat = currentChat;
    if (activeChat != null && panelOpen.value) {
      unawaited(loadMessages(activeChat));
    }
    // the session I am in: re-read it so the panel never shows a stale viewer list
    final mine = _sessionId;
    if (mine != null) unawaited(ensureSession(mine, force: true));

    // friends who are watching: keep their card's timestamp fresh
    if (panelOpen.value) {
      for (final f in friends) {
        if (f.watchingId.isNotEmpty && f.watchingId != mine) {
          unawaited(ensureSession(f.watchingId, force: true));
        }
      }
    }

    if (!panelOpen.value || currentChat == null) return;
    for (final m in chats[currentChat] ?? const <ChatMsg>[]) {
      final inv = m.invite;
      if (inv != null &&
          inv.sessionId != mine &&
          sessions[inv.sessionId]?.active != false) {
        unawaited(ensureSession(inv.sessionId, force: true));
      }
    }
  }

  void _pushNote(SocialNote n) {
    final who = n.host.username.toLowerCase();
    if (n.kind == NoteKind.message) {
      // a newer message from the same person replaces the older card
      notes.removeWhere((x) =>
          x.kind == NoteKind.message && x.host.username.toLowerCase() == who);
    } else if (notes.any((x) =>
        x.kind == n.kind &&
        x.sessionId == n.sessionId &&
        x.host.username.toLowerCase() == who)) {
      return;
    }
    notes.add(n);
    if (notes.length > 5) notes.removeAt(0);
    notifyListeners();
  }

  void dismissNote(SocialNote n) {
    notes.remove(n);
    notifyListeners();
  }

  void notifyDownloadStarted(DownloadTask task) {
    _pushNote(SocialNote(
      kind: NoteKind.downloading,
      host: SocialUser('Offline Download'),
      label: task.isTv ? '${task.title} (${task.subtitle})' : task.title,
      downloadTask: task,
    ));
  }

  void notifyDownloadComplete(DownloadTask task) {
    notes.removeWhere(
        (n) => n.kind == NoteKind.downloading && n.downloadTask?.id == task.id);
    _pushNote(SocialNote(
      kind: NoteKind.download,
      host: SocialUser('Offline Download'),
      label: task.isTv ? '${task.title} (${task.subtitle})' : task.title,
      downloadTask: task,
    ));
  }

  Future<void> setVisibility(WatchVisibility v) async {
    visibility = v;
    notifyListeners();
    await _fire('/api/social/status', {'visibility': v.wire});
  }

  Future<String?> inviteFriend(String friend) async {
    final s = mySession;
    if (s == null) return 'Start watching something first.';
    return sendMessage(friend, inviteSessionId: s.id);
  }

  void toast(String msg, {bool error = false}) {
    final hub = PlayerHub.instance;
    if (hub.isPlayerOpen && hub.hasMedia) {
      hub.flash(msg,
          icon:
              error ? Icons.error_outline_rounded : Icons.check_circle_rounded);
      return;
    }
    statusToast.value = (text: msg, serial: ++_toastSerial, error: error);
  }

  Future<void> _focusAppAndOpen({String? chatUser}) async {
    if (PlatformEnv.isDesktop) {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
    panelOpen.value = true;
    if (chatUser != null && chatUser.isNotEmpty) {
      unawaited(openChat(chatUser));
    }
  }

  // ----------------------------------------------------------- hosting side

  /// Same format as WatchSession.mediaKey, so host and guests always agree.
  String? _keyOf(PlayerHub hub) {
    final it = hub.item;
    if (it == null) return null;
    if (it.isTv && hub.currentPath.isEmpty) return null;
    return '${it.category}/${it.path}|${it.isTv ? hub.currentPath : ''}';
  }

  String _labelFor(PlayerHub hub) {
    final it = hub.item!;
    if (!it.isTv) return it.title;
    final s = hub.season, e = hub.episode;
    if (s != null && e != null && !hub.isLocal) {
      return '${it.title} Season ${s.number} Episode ${e.number}';
    }
    return hub.title.isEmpty || hub.title == it.title
        ? it.title
        : '${it.title} - ${hub.title}';
  }

  bool _followMatches(String? key) {
    final s = followId == null ? null : sessions[followId!];
    return s != null && s.active && s.mediaKey == key;
  }

  void _onHub() {
    if (!_started) return;
    final hub = PlayerHub.instance;
    final key = _keyOf(hub);
    if (key != _hostKey) {
      _hostKey = key;
      unawaited(_hostChanged(hub));
    } else if (_sessionId != null &&
        hub.playing != _lastPlaying &&
        !_suppressed) {
      _pushOrRevert();
    }
  }

  void _onPos() {
    if (_sessionId == null || _suppressed) return;
    final hub = PlayerHub.instance;
    if (hub.buffering) return;
    final now = DateTime.now();
    if (now.difference(_lastPush).inMilliseconds < 1200) return;
    final cur = hub.position.value.inMilliseconds / 1000.0;
    final expected = _lastPos +
        (_lastPlaying ? now.difference(_lastPosAt).inMilliseconds / 1000.0 : 0);
    if ((cur - expected).abs() > 2.5) _pushOrRevert();
  }

  Timer? _revertT;
  DateTime _lastLockToast = DateTime.fromMillisecondsSinceEpoch(0);

  /// The host can switch a viewer's (or everyone's) controls off.
  bool get _canControl {
    final id = _sessionId;
    if (id == null || id == _hostId) return true;
    return sessions[id]?.canControl != false;
  }

  /// My own play / pause / seek: share it, or, when my controls are off, undo it.
  void _pushOrRevert() {
    if (_canControl) {
      _pushState();
      return;
    }
    _revertT?.cancel();
    _revertT = Timer(const Duration(milliseconds: 300), () {
      final id = _sessionId;
      final s = id == null ? null : sessions[id];
      if (s == null || !s.active) return;
      if (DateTime.now().difference(_lastLockToast).inSeconds >= 5) {
        _lastLockToast = DateTime.now();
        toast('The host turned off your controls');
      }
      _applyState(s, force: true);
    });
  }

  /// Host only: [user] null = everyone. allowed=false takes the controls away.
  Future<String?> setControls({String? user, required bool allowed}) async {
    final id = _hostId;
    if (id == null) return 'You are not hosting.';
    try {
      await _call('POST', '/api/social/sessions/controls', body: {
        'id': id,
        if (user != null) 'user': user,
        'allowed': allowed,
      });
      return null;
    } on SocialError catch (e) {
      return e.message;
    } catch (_) {
      return 'Could not reach the server.';
    }
  }

  /// Hosts and joined viewers both send their play / pause / seek here.
  void _pushState() {
    final id = _sessionId;
    if (id == null || _suppressed) return;
    final hub = PlayerHub.instance;
    _lastPos = hub.position.value.inMilliseconds / 1000.0;
    _lastPosAt = DateTime.now();
    _lastPush = _lastPosAt;
    _lastPlaying = hub.playing;
    unawaited(_fire('/api/social/sessions/state', {
      'id': id,
      'position': _lastPos,
      'playing': _lastPlaying,
    }));
  }

  void _stopHosting(String? old) {
    _hostId = null;
    _hostItemId = null;
    if (mySession != null) {
      mySession = null;
      notifyListeners();
    }
    if (old != null) {
      unawaited(_fire('/api/social/sessions/end', {'id': old}));
    }
  }

  Future<void> _hostChanged(PlayerHub hub) async {
    final seq = ++_hostSeq;
    final old = _hostId;
    final key = _hostKey;
    final item = hub.item;

    // Joined to someone: never host, and leave if I really moved away.
    if (followId != null) {
      if (_followMatches(key)) {
        _leaveT?.cancel();
        if (!_followSeen) {
          _followSeen = true;
          _settleAfterOpen();
        }
        _stopHosting(old);
        return;
      }
      if (!_followSeen) return; // still opening the host's media
      _leaveT?.cancel();
      _leaveT = Timer(const Duration(seconds: 4), () {
        if (followId == null || _followMatches(_keyOf(PlayerHub.instance))) {
          return;
        }
        _leaveFollow();
        _hostKey = null;
        _onHub();
      });
      return;
    }

    if (key == null || item == null) {
      _stopHosting(old);
      return;
    }

    final continues = old != null && _hostItemId == item.id;
    _hostItemId = item.id;
    try {
      final j = await _call('POST', '/api/social/sessions/start', body: {
        'category': item.category,
        'path': item.path,
        'type': item.isTv ? 'tv' : 'movie',
        'episodePath': item.isTv ? hub.currentPath : '',
        'label': _labelFor(hub),
        'position': hub.position.value.inMilliseconds / 1000.0,
        'playing': hub.playing,
        if (continues) 'continuesId': old,
      });
      if (seq != _hostSeq || !_started) return;
      final s = WatchSession.fromJson(j['session'] as Map);
      _hostId = s.id;
      mySession = s;
      sessions[s.id] = s;
      _lastPos = hub.position.value.inMilliseconds / 1000.0;
      _lastPosAt = DateTime.now();
      _lastPlaying = hub.playing;
      notifyListeners();
    } catch (_) {}
  }

  // ------------------------------------------------------------- joined side

  /// Watch something on my own (no syncing): the start of a show, an episode,
  /// or an episode from a given second.
  Future<void> watchOwn({
    required String category,
    required String path,
    required MediaType type,
    String episodePath = '',
    double start = 0,
    bool restart = false,
  }) async {
    if (_opening) return;
    _opening = true;
    try {
      if (followId != null) _leaveFollow();
      final hub = PlayerHub.instance;
      if (hub.hasMedia) await hub.stop();

      final nav = appNavigatorKey.currentState;
      if (nav == null) return;
      nav.popUntil((r) => r.isFirst);
      await _waitPlayerClosed();

      final nav2 = appNavigatorKey.currentState;
      if (nav2 == null) return;
      nav2.push(MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          item: MediaItem.make(category: category, path: path, type: type),
          episodePath: episodePath.isEmpty ? null : episodePath,
          // 0 = continue where I left off, so a restart uses a tiny offset
          startSeconds: restart && start <= 0 ? 0.001 : start,
        ),
      ));
    } finally {
      _opening = false;
    }
  }

  Future<bool> joinSession(String id) async {
    try {
      final j =
          await _call('POST', '/api/social/sessions/join', body: {'id': id});
      final s = WatchSession.fromJson(j['session'] as Map);
      sessions[s.id] = s;
      followId = s.id;
      _followKey = s.mediaKey;
      _followSeen = false;
      _leaveT?.cancel();

      // while joined I do not announce my own session
      _hostSeq++;
      final old = _hostId;
      _hostId = null;
      mySession = null;
      if (old != null) {
        unawaited(_fire('/api/social/sessions/end', {'id': old}));
      }

      notifyListeners();
      unawaited(_openMedia(s));
      return true;
    } on SocialError catch (e) {
      toast(e.message, error: true);
      return false;
    } catch (_) {
      toast('Could not join that session.');
      return false;
    }
  }

  /// Waits until the previous full player has really been disposed. Its dispose
  /// reports "player closed" one frame late, which used to land AFTER the new
  /// player opened and made the mini player appear on top of the full player.
  Future<void> _waitPlayerClosed() async {
    final hub = PlayerHub.instance;
    if (!hub.isPlayerOpen) return;
    final done = Completer<void>();
    void check() {
      if (!hub.isPlayerOpen && !done.isCompleted) done.complete();
    }

    hub.addListener(check);
    try {
      await done.future.timeout(const Duration(seconds: 2));
    } catch (_) {
    } finally {
      hub.removeListener(check);
    }
  }

  Future<void> _openMedia(WatchSession s) async {
    if (_opening) return;
    _opening = true;
    try {
      final hub = PlayerHub.instance;
      // whatever I was watching ends here: no mini player, no second video
      if (hub.hasMedia) await hub.stop();

      final nav = appNavigatorKey.currentState;
      if (nav == null) return;
      nav.popUntil((r) => r.isFirst);
      await _waitPlayerClosed();

      final nav2 = appNavigatorKey.currentState;
      if (nav2 == null) return;
      nav2.push(MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          item: s.item,
          episodePath: s.episodePath.isEmpty ? null : s.episodePath,
          startSeconds: s.livePosition,
        ),
      ));
    } finally {
      _opening = false;
    }
  }

  /// Right after the player opens it autoplays: swallow that, then match the session.
  void _settleAfterOpen() {
    _suppressUntil = DateTime.now().add(const Duration(milliseconds: 2500));
    Timer(const Duration(milliseconds: 1800), () {
      final s = followId == null ? null : sessions[followId!];
      if (s != null && s.active) _applyState(s, force: true);
    });
  }

  /// Mirror what somebody else did (or, with [force], what the session says right now).
  void _applyState(WatchSession s, {bool force = false}) {
    final isFollower = s.id == followId;
    if (!s.active) {
      if (isFollower) _endFollow('${s.hostName} stopped watching');
      return;
    }
    if (!force && s.by.toLowerCase() == me.toLowerCase()) return;

    final hub = PlayerHub.instance;
    if (isFollower && _followKey != s.mediaKey) {
      // the host moved on (next episode): come along
      _followKey = s.mediaKey;
      if (_keyOf(hub) != s.mediaKey) {
        _followSeen = false;
        unawaited(_openMedia(s));
        return;
      }
      _followSeen = true;
    }
    if (_keyOf(hub) != s.mediaKey) return;

    // our own player will report these changes: do not echo them back
    _suppressUntil = DateTime.now().add(const Duration(milliseconds: 1500));
    if (s.playing && !hub.playing) {
      hub.player.play();
    } else if (!s.playing && hub.playing) {
      hub.player.pause();
    }
    final live = s.livePosition;
    final drift = (hub.position.value.inMilliseconds / 1000.0 - live).abs();
    if (drift > (force ? 0.4 : 2.5)) {
      hub.player.seek(Duration(milliseconds: (live * 1000).round()));
    }
    _lastPos = live;
    _lastPosAt = DateTime.now();
    _lastPush = _lastPosAt;
    _lastPlaying = s.playing;
  }

  /// The manual "Sync now" button.
  Future<void> syncNow() async {
    final id = _sessionId;
    if (id == null) return;
    await ensureSession(id, force: true);
    final s = sessions[id];
    if (s == null || !s.active) {
      toast('That session has ended');
      return;
    }
    final hub = PlayerHub.instance;
    if (_keyOf(hub) != s.mediaKey) {
      if (id == followId) {
        _followKey = s.mediaKey;
        _followSeen = false;
        unawaited(_openMedia(s));
      }
      return;
    }
    _applyState(s, force: true);
    toast('Synced');
  }

  void _leaveFollow() {
    final id = followId;
    followId = null;
    _followKey = null;
    _followSeen = false;
    _leaveT?.cancel();
    if (id != null) unawaited(_fire('/api/social/sessions/leave', {'id': id}));
    notifyListeners();
  }

  void _endFollow(String message) {
    _leaveFollow();
    toast(message);
    _hostKey = null;
    _onHub();
  }

  void stopFollowing() => _endFollow('Stopped syncing');
}

// ============================================================ small widgets

String _clock(double seconds) {
  final d = Duration(seconds: seconds.isFinite ? seconds.floor() : 0);
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  return h > 0
      ? '$h:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}'
      : '${d.inMinutes}:${two(d.inSeconds % 60)}';
}

String _hm(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${d.minute.toString().padLeft(2, '0')} ${d.hour >= 12 ? 'PM' : 'AM'}';
}

String _fullTime(int ms) {
  if (ms <= 0) return 'Pending';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final sameDay =
      d.year == now.year && d.month == now.month && d.day == now.day;
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final datePart = sameDay ? 'Today' : '${months[d.month - 1]} ${d.day}';
  return '$datePart, ${_hm(ms)}';
}

bool _sameDay(int msA, int msB) {
  final a = DateTime.fromMillisecondsSinceEpoch(msA);
  final b = DateTime.fromMillisecondsSinceEpoch(msB);
  return a.year == b.year && a.month == b.month && a.day == b.day;
}

String _dateSeparatorLabel(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final target = DateTime(d.year, d.month, d.day);
  final diff = today.difference(target).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${d.day} ${months[d.month - 1]} ${d.year}';
}

String _mediaUrl(String path) =>
    path.startsWith('http') ? path : Api.instance.uri(path).toString();

/// Profile picture. [unknown] (or no name) = the generic empty avatar.
class SocialAvatar extends StatelessWidget {
  const SocialAvatar({
    super.key,
    required this.username,
    this.unknown = false,
    this.size = 40,
    this.rounded = false,
    this.online,
    this.showFrame = true,
    this.showBadge = false,
  });

  final String username;
  final bool unknown;
  final double size;
  final bool rounded;
  final bool? online;
  final bool showFrame;
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(rounded ? size * 0.26 : size / 2);
    final fallback = Container(
      color: const Color(0xFF2A2140),
      child:
          Icon(Icons.person_rounded, size: size * 0.62, color: Colors.white30),
    );
    final Widget image = (unknown || username.isEmpty)
        ? fallback
        : Image.network(
            Api.instance
                .uri('/api/social/avatar/${Uri.encodeComponent(username)}')
                .toString(),
            headers: Api.instance.headers,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => fallback,
          );

    final core = ClipRRect(borderRadius: radius, child: image);
    final framed = (showFrame && !rounded && !unknown && username.isNotEmpty)
        ? ThemedAvatar(
            username: username, size: size, showBadge: showBadge, child: core)
        : core;

    return SizedBox(
      width: size,
      height: size,
      child: Stack(clipBehavior: Clip.none, children: [
        Positioned.fill(child: framed),
        if (online != null)
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              width: size * 0.28,
              height: size * 0.28,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: online! ? const Color(0xFF22C55E) : Colors.grey.shade600,
                border: Border.all(color: _panelBase, width: 2),
              ),
            ),
          ),
      ]),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip(this.v, {this.small = false});
  final WatchVisibility v;
  final bool small;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(
          horizontal: small ? 7 : 9, vertical: small ? 3 : 4),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(26),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withAlpha(46)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(v.icon, size: small ? 11 : 13, color: Colors.white70),
        const SizedBox(width: 4),
        Text(v.label,
            style: bodyStyle(small ? 10.5 : 11.5, weight: FontWeight.w700)),
      ]),
    );
  }
}

class _SBtn extends StatefulWidget {
  const _SBtn(this.label, this.onTap,
      {this.filled = false, this.danger = false});
  final String label;
  final VoidCallback? onTap;
  final bool filled;
  final bool danger;

  @override
  State<_SBtn> createState() => _SBtnState();
}

class _SBtnState extends State<_SBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final base = widget.danger ? Colors.redAccent : _accent;
    final Color bg = widget.filled
        ? base.withAlpha(enabled ? (_hover ? 235 : 205) : 60)
        : Colors.white.withAlpha(enabled ? (_hover ? 52 : 30) : 14);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
            border:
                Border.all(color: Colors.white.withAlpha(enabled ? 70 : 24)),
          ),
          child: Text(
            widget.label,
            style: bodyStyle(12.5,
                weight: FontWeight.w800,
                color: enabled ? Colors.white : Colors.white38),
          ),
        ),
      ),
    );
  }
}

class _Icon extends StatefulWidget {
  const _Icon(this.icon, this.onTap, {this.active = false, this.size = 20});
  final IconData icon;
  final VoidCallback onTap;
  final bool active;
  final double size;

  @override
  State<_Icon> createState() => _IconState();
}

class _IconState extends State<_Icon> {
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
          duration: const Duration(milliseconds: 120),
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _hover ? Colors.white.withAlpha(26) : Colors.transparent,
          ),
          child: Icon(widget.icon,
              size: widget.size,
              color: widget.active ? _accent : Colors.white70),
        ),
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(4, _tight(context) ? 8 : 14, 4, 6),
        child: Text(title.toUpperCase(),
            style: bodyStyle(11, weight: FontWeight.w800, color: Colors.white54)
                .copyWith(letterSpacing: 1.2)),
      );
}

class _Empty extends StatelessWidget {
  const _Empty(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.all(28),
        child: Center(
          child: Text(text,
              textAlign: TextAlign.center,
              style: bodyStyle(13.5, color: Colors.white54, height: 1.4)),
        ),
      );
}

/// Chats / Friends / Status switcher: same fluid spring motion as the main
/// PillTabs (the pill stretches toward the new tab, the leading edge moves
/// fast, the trailing edge lags, then it bounces), in the panel's glass +
/// magenta look.
class _GlassTabs<T> extends StatefulWidget {
  const _GlassTabs({
    required this.options,
    required this.value,
    required this.onChanged,
  });

  final Map<T, String> options;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  State<_GlassTabs<T>> createState() => _GlassTabsState<T>();
}

class _GlassTabsState<T> extends State<_GlassTabs<T>>
    with TickerProviderStateMixin {
  static const _fast = SpringDescription(mass: 1, stiffness: 520, damping: 24);
  static const _slow = SpringDescription(mass: 1, stiffness: 170, damping: 13);

  late final AnimationController _left =
      AnimationController.unbounded(vsync: this);
  late final AnimationController _right =
      AnimationController.unbounded(vsync: this);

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
  void didUpdateWidget(covariant _GlassTabs<T> oldWidget) {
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

    _left.animateWith(SpringSimulation(
      goingRight ? _slow : _fast,
      _left.value,
      targetL,
      _left.velocity,
    ));
    _right.animateWith(SpringSimulation(
      goingRight ? _fast : _slow,
      _right.value,
      targetR,
      _right.velocity,
    ));
  }

  // Reads the real laid-out position of every tab.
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
              borderRadius: BorderRadius.circular(pillH / 2),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [_accent.withAlpha(215), _accent.withAlpha(140)],
              ),
              border:
                  Border.all(color: Colors.white.withAlpha(110), width: 1.2),
              boxShadow: [
                BoxShadow(color: _accent.withAlpha(70), blurRadius: 12),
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
        color: Colors.white.withAlpha(16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withAlpha(46)),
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
                      padding: EdgeInsets.symmetric(
                        horizontal: _tight(context) ? 11 : 13,
                        vertical: _tight(context) ? 5 : 8,
                      ),
                      child: AnimatedDefaultTextStyle(
                        duration: const Duration(milliseconds: 220),
                        style: bodyStyle(
                          _tight(context) ? 12 : 13,
                          weight: FontWeight.w800,
                          color: entries[i].key == widget.value
                              ? Colors.white
                              : Colors.white70,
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

// ========================================================= invite embed

/// The invite card in a chat. Same card as the one in the friends list.
class InviteEmbed extends StatelessWidget {
  const InviteEmbed({super.key, required this.invite, required this.fromMe});
  final InviteInfo invite;
  final bool fromMe;

  @override
  Widget build(BuildContext context) {
    return _WatchCard(
      sessionId: invite.sessionId,
      info: _WatchInfo(
        category: invite.category,
        path: invite.path,
        episodePath: invite.episodePath,
        type: invite.type,
        label: invite.label,
      ),
      header: fromMe ? 'You invited them to watch' : "You're invited to watch",
      canJoin: true,
      mine: fromMe,
      width: _compactChat(context) ? 240 : 292,
      compact: true,
    );
  }
}

/// Poster, show title, "Season N - Episode X" and three buttons:
///   Start show      -> the show from the beginning, on your own
///   Watch episode   -> that episode from the start, on your own
///   Join at 12:34   -> jump in at the live position (synced when joinable,
///                      otherwise opens the episode there on your own)
class _WatchCard extends StatefulWidget {
  const _WatchCard({
    required this.sessionId,
    required this.info,
    required this.header,
    required this.canJoin,
    this.mine = false,
    this.width,
    this.compact = false,
  });

  final String sessionId;
  final _WatchInfo info;
  final String header;
  final bool canJoin;
  final bool mine;
  final double? width;

  /// Chat version: only a single Join button (no Start show / Watch episode).
  final bool compact;

  @override
  State<_WatchCard> createState() => _WatchCardState();
}

class _WatchCardState extends State<_WatchCard> {
  final svc = SocialService.instance;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    widget.info.item.loadDetails();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.info.item;

    return ListenableBuilder(
      listenable: Listenable.merge([svc, item]),
      builder: (context, _) {
        final s = svc.sessions[widget.sessionId];
        final active = s != null && s.active;
        // while the session lives, show what it is playing right now
        final data = active ? _WatchInfo.fromSession(s) : widget.info;
        final isTv = data.type == MediaType.tv;
        final hosting = svc.mySession?.id == widget.sessionId;

        String tsLabel;
        VoidCallback? tsTap;
        if (s == null) {
          tsLabel = 'Checking...';
        } else if (!s.active) {
          tsLabel = 'Ended';
        } else if (hosting || widget.mine) {
          tsLabel = 'Hosting';
        } else {
          final t = _clock(s.livePosition);
          tsLabel = widget.canJoin ? 'Join at $t' : 'Watch at $t';
          tsTap = () {
            if (widget.canJoin) {
              svc.joinSession(widget.sessionId);
            } else {
              svc.watchOwn(
                category: data.category,
                path: data.path,
                type: data.type,
                episodePath: data.episodePath,
                start: s.livePosition,
              );
            }
          };
        }

        return Container(
          width: widget.width,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(90),
            borderRadius: BorderRadius.circular(16),
            border: Border(
                left: BorderSide(
                    color: active ? _accent : Colors.white24, width: 4)),
          ),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(widget.header,
                style: bodyStyle(11.5,
                    weight: FontWeight.w700, color: Colors.white60)),
            const SizedBox(height: 10),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 78,
                height: 117,
                child: Opacity(
                  opacity: active || s == null ? 1 : 0.5,
                  child: PosterArt(item: item, radius: 10),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: SizedBox(
                  height: 117,
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(data.showTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(14.5,
                                weight: FontWeight.w800, height: 1.2)),
                        if (isTv && data.episodeLine.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(data.episodeLine,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(12.5,
                                  weight: FontWeight.w700,
                                  color: Colors.white70)),
                        ],
                        const SizedBox(height: 5),
                        Expanded(
                          child: Text(
                            item.description.isEmpty ? ' ' : item.description,
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(12,
                                color: Colors.white60, height: 1.35),
                          ),
                        ),
                      ]),
                ),
              ),
            ]),
            const SizedBox(height: 12),
            Wrap(spacing: 8, runSpacing: 8, children: [
              if (!widget.compact) ...[
                if (isTv)
                  _SBtn(
                    'Start show',
                    () => svc.watchOwn(
                      category: data.category,
                      path: data.path,
                      type: data.type,
                    ),
                  ),
                _SBtn(
                  isTv ? 'Watch episode' : 'Watch movie',
                  () => svc.watchOwn(
                    category: data.category,
                    path: data.path,
                    type: data.type,
                    episodePath: data.episodePath,
                    restart: true,
                  ),
                ),
              ],
              _SBtn(
                widget.compact && tsTap != null
                    ? (widget.canJoin ? 'Join' : 'Watch')
                    : tsLabel,
                tsTap,
                filled: true,
              ),
            ]),
          ]),
        );
      },
    );
  }
}

// ============================================================ chat page

class _ChatPage extends StatefulWidget {
  const _ChatPage({super.key, required this.user});
  final String user;

  @override
  State<_ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<_ChatPage> {
  final svc = SocialService.instance;
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _searchCtl = TextEditingController();
  final _searchFocus = FocusNode();
  final Map<String, GlobalKey> _msgKeys = {};
  String _searchQuery = '';
  int _matchCursor = 0;
  ReplyRef? _replyTo;
  String _flashMsgId = '';
  Timer? _flashMsgT;
  Uint8List? _pending;
  Uint8List? _pendingVideo;
  String _pendingVideoName = '';
  bool _sending = false;
  bool _drop = false;
  bool _showScrollBottom = false;
  int _scrollBurstId = 0;
  bool _scrollBursting = false;
  bool _stickerTrayOpen = false;
  bool _makingSticker = false;
  Uint8List? _previewOriginal;
  Uint8List? _previewCutout;
  bool _previewSaveOnly = false;
  String? _error;
  Timer? _cmdDeb;
  String _cmdMode = '';
  List<SocialHit> _userHits = [];
  List<MediaItem> _mediaHits = [];
  List<Map<String, dynamic>> _epHits = [];

  void _syncFocus() {
    svc.composerFocused.value = _focus.hasFocus || _searchFocus.hasFocus;
  }

  void _onFocusChatSearch() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchFocus.requestFocus();
      _searchCtl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _searchCtl.text.length,
      );
    });
  }

  void _replyToMessage(ChatMsg m) {
    setState(() => _replyTo = ReplyRef.fromMsg(m));
    _focus.requestFocus();
  }

  void _onReplyLatestFromFriend() {
    if (!mounted) return;
    final msgs = svc.chats[widget.user] ?? const <ChatMsg>[];
    for (int i = msgs.length - 1; i >= 0; i--) {
      if (!msgs[i].mine) {
        _replyToMessage(msgs[i]);
        return;
      }
    }
  }

  void _jumpToMessageId(String targetId) {
    if (targetId.isEmpty) return;
    final msgs = svc.chats[widget.user] ?? const <ChatMsg>[];
    final idx = msgs.indexWhere((m) => m.id == targetId);
    if (idx < 0) return;
    _scrollToMsg(msgs, idx);
    _flashMsgT?.cancel();
    _emojiCdTimer?.cancel();
    setState(() => _flashMsgId = targetId);
    _flashMsgT = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _flashMsgId = '');
    });
  }

  @override
  void initState() {
    super.initState();
    _focus.addListener(_syncFocus);
    _searchFocus.addListener(_syncFocus);
    svc.chatSearchTrigger.addListener(_onFocusChatSearch);
    svc.chatReplyTrigger.addListener(_onReplyLatestFromFriend);
    _text.addListener(_onText);
    _scroll.addListener(_onScroll);
    const MethodChannel('palmvibe/browser_drop')
        .setMethodCallHandler((call) async {
      if (call.method == 'onUrlDropped' && mounted) {
        var urlStr = '${call.arguments ?? ''}'.trim();
        urlStr = urlStr.replaceAll('&amp;', '&');
        final parsed = Uri.tryParse(urlStr);
        if (parsed != null && parsed.queryParameters.containsKey('imgurl')) {
          urlStr = parsed.queryParameters['imgurl']!;
        }
        try {
          if (urlStr.contains('%3A') || urlStr.contains('%2F')) {
            urlStr = Uri.decodeComponent(urlStr);
          }
        } catch (_) {}
        if (urlStr.isNotEmpty) {
          await _startStickerPreview(url: urlStr);
        }
      }
    });
  }

  Timer? _typingIdleT;

  @override
  void dispose() {
    _cmdDeb?.cancel();
    _typingIdleT?.cancel();
    _flashMsgT?.cancel();
    svc.sendTyping(widget.user, typing: false);
    svc.composerFocused.value = false;
    _focus.removeListener(_syncFocus);
    _searchFocus.removeListener(_syncFocus);
    svc.chatSearchTrigger.removeListener(_onFocusChatSearch);
    svc.chatReplyTrigger.removeListener(_onReplyLatestFromFriend);
    _text.removeListener(_onText);
    _scroll.removeListener(_onScroll);
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    _searchCtl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final show = _scroll.offset > 160;
    if (show != _showScrollBottom && mounted) {
      setState(() => _showScrollBottom = show);
    }
  }

  void _scrollToBottom() {
    if (!_scroll.hasClients) return;
    setState(() {
      _showScrollBottom = false;
      _scrollBursting = true;
      _scrollBurstId++;
    });
    _scroll.animateTo(
      0,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  void _onText() {
    final raw = _text.text;
    _cmdDeb?.cancel();
    _typingIdleT?.cancel();
    if (raw.trim().isNotEmpty) {
      svc.sendTyping(widget.user, typing: true);
      _typingIdleT = Timer(const Duration(seconds: 3), () {
        svc.sendTyping(widget.user, typing: false);
      });
    } else {
      svc.sendTyping(widget.user, typing: false);
    }
    if (raw.startsWith('@') && !raw.contains(' ')) {
      final q = raw.substring(1).trim();
      _cmdMode = '@';
      _mediaHits = [];
      if (q.isEmpty) {
        _userHits = [
          for (final f in svc.friends)
            if (!f.unknown &&
                f.username.toLowerCase() != widget.user.toLowerCase())
              SocialHit(f.username, 'friend'),
        ];
      } else {
        _cmdDeb = Timer(const Duration(milliseconds: 220), () async {
          final hits = await svc.search(q);
          if (mounted && _text.text == raw) setState(() => _userHits = hits);
        });
      }
    } else if (raw.startsWith('/')) {
      final q = raw.substring(1).trim();
      _cmdMode = '/';
      _userHits = [];
      if (q.isEmpty) {
        _mediaHits = [];
        _epHits = [];
      } else {
        _cmdDeb = Timer(const Duration(milliseconds: 240), () async {
          try {
            final both = await Future.wait([
              Api.instance.library(q: q, limit: 6),
              Api.instance.getJson('/api/search-episodes', {'q': q}),
            ]);
            if (!mounted || _text.text != raw) return;
            final lib = both[0] as dynamic;
            final epMap = both[1] as Map<String, dynamic>;
            final rawEps = (epMap['episodes'] as List?) ?? const [];
            setState(() {
              _mediaHits = List<MediaItem>.of(lib.items as List<MediaItem>);
              _epHits = [
                for (final e in rawEps.take(6))
                  if (e is Map) Map<String, dynamic>.from(e),
              ];
            });
          } catch (_) {}
        });
      }
    } else {
      _cmdMode = '';
      _userHits = [];
      _mediaHits = [];
      _epHits = [];
    }
    if (mounted) setState(() {});
  }

  Future<void> _sendSharedUser(String username) async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _error = null;
      _cmdMode = '';
      _userHits = [];
    });
    final err = await svc.sendMessage(widget.user, text: '[pv_user:$username]');
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _text.clear();
      } else {
        _error = err;
      }
    });
    _focus.requestFocus();
  }

  Future<void> _sendSharedMedia(MediaItem item) async {
    if (_sending) return;
    final kind = item.isTv ? 'tv' : 'movie';
    final payload =
        '[pv_media:${item.category}|${item.path}|$kind|${item.title}]';
    setState(() {
      _sending = true;
      _error = null;
      _cmdMode = '';
      _mediaHits = [];
      _epHits = [];
    });
    final err = await svc.sendMessage(widget.user, text: payload);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _text.clear();
      } else {
        _error = err;
      }
    });
    _focus.requestFocus();
  }

  Future<void> _sendSharedEpisode(Map<String, dynamic> ep) async {
    if (_sending) return;
    final payload =
        '[pv_ep:${ep['category']}|${ep['showPath']}|${ep['episodePath']}|${ep['seasonNumber']}|${ep['episodeNumber']}|${ep['showName']}|${ep['episodeName']}]';
    setState(() {
      _sending = true;
      _error = null;
      _cmdMode = '';
      _mediaHits = [];
      _epHits = [];
    });
    final err = await svc.sendMessage(widget.user, text: payload);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _text.clear();
      } else {
        _error = err;
      }
    });
    _focus.requestFocus();
  }

  static bool _isVideoName(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.mp4') ||
        l.endsWith('.mov') ||
        l.endsWith('.webm') ||
        l.endsWith('.avi') ||
        l.endsWith('.m4v');
  }

  Future<void> _attach(Uint8List raw) async {
    final bytes = await SocialService.prepareImage(raw);
    if (mounted) {
      setState(() {
        _pending = bytes;
        _pendingVideo = null;
        _pendingVideoName = '';
        _error = null;
      });
    }
  }

  Future<void> _attachVideo(Uint8List raw, String name) async {
    if (raw.length > 50 * 1024 * 1024) {
      if (mounted) setState(() => _error = 'Video must be under 50 MB.');
      return;
    }
    if (mounted) {
      setState(() {
        _pendingVideo = raw;
        _pendingVideoName = name;
        _pending = null;
        _error = null;
      });
    }
  }

  Future<void> _pick() async {
    svc.holdOpen.value = true;
    try {
      final PlatformFile? f = await FilePicker.pickFile(type: FileType.media);
      if (f != null) {
        final bytes = await f.readAsBytes();
        if (_isVideoName(f.name)) {
          await _attachVideo(bytes, f.name);
        } else {
          await _attach(bytes);
        }
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open that media file.');
    } finally {
      if (mounted) _focus.requestFocus();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      svc.holdOpen.value = false;
    }
  }

  Future<void> _pasteImage() async {
    try {
      Uint8List? bytes = await Pasteboard.image;
      if ((bytes == null || bytes.isEmpty) && !PlatformEnv.isWeb) {
        final files = await Pasteboard.files();
        if (files.isNotEmpty) {
          final p = files.first;
          final lower = p.toLowerCase();
          if (_isVideoName(lower)) {
            if (_stickerTrayOpen) {
              if (mounted) {
                setState(() => _error = 'Only pictures can become stickers.');
              }
              return;
            }
            final vBytes = await File(p).readAsBytes();
            final name = p.split(RegExp(r'[\\/]')).last;
            await _attachVideo(vBytes, name);
            return;
          }
          if (lower.endsWith('.png') ||
              lower.endsWith('.jpg') ||
              lower.endsWith('.jpeg') ||
              lower.endsWith('.gif') ||
              lower.endsWith('.webp') ||
              lower.endsWith('.bmp')) {
            bytes = await File(p).readAsBytes();
          }
        }
      }
      if (bytes != null && bytes.isNotEmpty) {
        if (_stickerTrayOpen) {
          await _startStickerPreview(bytes: bytes);
        } else {
          await _attach(bytes);
        }
      }
    } catch (_) {}
  }

  Future<void> _send() async {
    final raw = _text.text.trim();
    final image = _pending;
    final video = _pendingVideo;
    final reply = _replyTo;
    if (_sending || (raw.isEmpty && image == null && video == null)) return;
    final atMatch = RegExp(r'^@([A-Za-z0-9_]{3,20})$').firstMatch(raw);
    final text = (atMatch != null && image == null && video == null)
        ? '[pv_user:${atMatch.group(1)}]'
        : raw;
    setState(() {
      _sending = true;
      _error = null;
    });
    final err = await svc.sendMessage(widget.user,
        text: text, image: image, video: video, replyTo: reply);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _text.clear();
        _pending = null;
        _pendingVideo = null;
        _pendingVideoName = '';
        _replyTo = null;
      } else {
        _error = err;
      }
    });
    _focus.requestFocus();
  }

  Future<void> _invite() async {
    if (_sending) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final err = await svc.inviteFriend(widget.user);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _error = err;
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    if (e.logicalKey == LogicalKeyboardKey.keyF && kb.isControlPressed) {
      _onFocusChatSearch();
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyR && kb.isControlPressed) {
      _onReplyLatestFromFriend();
      return KeyEventResult.handled;
    }
    if ((e.logicalKey == LogicalKeyboardKey.escape ||
            (e.logicalKey == LogicalKeyboardKey.backspace &&
                _text.text.isEmpty)) &&
        _replyTo != null) {
      setState(() => _replyTo = null);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.keyV && kb.isControlPressed) {
      unawaited(_pasteImage()); // normal text paste still happens
      return KeyEventResult.ignored;
    }
    if ((e.logicalKey == LogicalKeyboardKey.enter ||
            e.logicalKey == LogicalKeyboardKey.numpadEnter) &&
        !kb.isShiftPressed) {
      unawaited(_send());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _msgMatches(ChatMsg m, String q) {
    if (q.isEmpty) return false;
    if (m.sharedUsername != null ||
        m.sharedMedia != null ||
        m.sharedEpisode != null) {
      return false;
    }
    return m.text.toLowerCase().contains(q);
  }

  List<int> _findMatches(List<ChatMsg> msgs) {
    final q = _searchQuery.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final out = <int>[];
    for (int i = msgs.length - 1; i >= 0; i--) {
      if (_msgMatches(msgs[i], q)) out.add(i);
    }
    return out;
  }

  void _scrollToMsg(List<ChatMsg> msgs, int msgIdx) {
    if (msgIdx < 0 || msgIdx >= msgs.length) return;
    final id = msgs[msgIdx].id;
    void attempt([int retries = 4]) {
      if (!mounted) return;
      final ctx = _msgKeys[id]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          alignment: 0.45,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        );
        return;
      }
      if (!_scroll.hasClients || retries <= 0) return;
      final revIdx = msgs.length - 1 - msgIdx;
      final est = (revIdx * 68.0)
          .clamp(0.0, _scroll.position.maxScrollExtent)
          .toDouble();
      _scroll.jumpTo(est);
      WidgetsBinding.instance.addPostFrameCallback((_) => attempt(retries - 1));
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => attempt());
  }

  void _onSearchChanged(String val, List<ChatMsg> msgs) {
    setState(() {
      _searchQuery = val;
      _matchCursor = 0;
    });
    final matches = _findMatches(msgs);
    if (matches.isNotEmpty) {
      _scrollToMsg(msgs, matches[0]);
    }
  }

  void _stepMatch(int delta, List<ChatMsg> msgs, List<int> matches) {
    if (matches.isEmpty) return;
    final next = (_matchCursor + delta) % matches.length;
    setState(() => _matchCursor = next);
    _scrollToMsg(msgs, matches[next]);
  }

  void _clearSearch() {
    _searchCtl.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchQuery = '';
      _matchCursor = 0;
    });
  }

  Widget _searchBar(List<ChatMsg> msgs, List<int> matches) {
    final hasQuery = _searchQuery.trim().isNotEmpty;
    final total = matches.length;
    final current = total == 0 ? 0 : (_matchCursor.clamp(0, total - 1) + 1);

    return Padding(
      padding: EdgeInsets.fromLTRB(
          _tight(context) ? 10 : 12,
          _tight(context) ? 2 : 4,
          _tight(context) ? 10 : 12,
          _tight(context) ? 3 : 6),
      child: Container(
        height: _tight(context) ? 30 : 36,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: Colors.white.withAlpha(18),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color:
                hasQuery ? _accent.withAlpha(120) : Colors.white.withAlpha(32),
          ),
        ),
        child: Row(
          children: [
            const Icon(Icons.search_rounded, size: 17, color: Colors.white54),
            const SizedBox(width: 8),
            Expanded(
              child: Focus(
                onKeyEvent: (_, e) {
                  if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
                    return KeyEventResult.ignored;
                  }
                  if (e.logicalKey == LogicalKeyboardKey.enter ||
                      e.logicalKey == LogicalKeyboardKey.numpadEnter) {
                    if (total > 0) {
                      final shift = HardwareKeyboard.instance.isShiftPressed;
                      _stepMatch(shift ? -1 : 1, msgs, matches);
                    }
                    _searchFocus.requestFocus();
                    return KeyEventResult.handled;
                  }
                  if (e.logicalKey == LogicalKeyboardKey.escape && hasQuery) {
                    _clearSearch();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  controller: _searchCtl,
                  focusNode: _searchFocus,
                  onTapOutside: (_) => _searchFocus.unfocus(),
                  onChanged: (v) => _onSearchChanged(v, msgs),
                  onSubmitted: (_) {
                    if (total > 0) _stepMatch(1, msgs, matches);
                    _searchFocus.requestFocus();
                  },
                  style: bodyStyle(12.5),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Search in conversation...',
                    hintStyle: bodyStyle(12.5, color: Colors.white38),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ),
            ),
            if (hasQuery) ...[
              Text(
                total == 0 ? '0 of 0' : '$current of $total',
                style: bodyStyle(11,
                    weight: FontWeight.w700,
                    color: total == 0 ? Colors.white38 : Colors.white70),
              ),
              const SizedBox(width: 4),
              _SearchNavBtn(
                icon: Icons.keyboard_arrow_up_rounded,
                enabled: total > 0,
                onTap: () => _stepMatch(1, msgs, matches),
              ),
              _SearchNavBtn(
                icon: Icons.keyboard_arrow_down_rounded,
                enabled: total > 0,
                onTap: () => _stepMatch(-1, msgs, matches),
              ),
              _SearchNavBtn(
                icon: Icons.close_rounded,
                enabled: true,
                onTap: _clearSearch,
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final user = svc.userFor(widget.user);
        final msgs = svc.chats[widget.user] ?? const <ChatMsg>[];
        final blockedByMe = svc.isBlockedByMe(widget.user);
        final locked = blockedByMe || user.unknown;
        final matches = _findMatches(msgs);
        final safeCursor = matches.isEmpty
            ? 0
            : _matchCursor.clamp(0, matches.length - 1).toInt();
        final activeMatchId =
            matches.isEmpty ? '' : msgs[matches[safeCursor]].id;
        final peerTyping = !locked && svc.isPeerTyping(widget.user);

        return DropTarget(
          onDragEntered: (_) => setState(() => _drop = true),
          onDragExited: (_) => setState(() => _drop = false),
          onDragDone: (d) async {
            setState(() => _drop = false);
            if (d.files.isEmpty || locked) return;
            final f = d.files.first;
            final n = f.name.toLowerCase();
            if (n.endsWith('.url')) {
              final rawTxt = await f.readAsString();
              final m =
                  RegExp(r'^URL=(.+)$', multiLine: true).firstMatch(rawTxt);
              var urlStr = m?.group(1)?.trim() ?? '';
              final parsed = Uri.tryParse(urlStr);
              if (parsed != null &&
                  parsed.queryParameters.containsKey('imgurl')) {
                urlStr = parsed.queryParameters['imgurl']!;
              }
              if (urlStr.isNotEmpty) {
                await _startStickerPreview(url: urlStr);
              }
              return;
            }
            final bytes = await f.readAsBytes();
            if (bytes.isEmpty) return;
            if (_isVideoName(f.name)) {
              if (_stickerTrayOpen) {
                setState(() => _error = 'Only pictures can become stickers.');
              } else {
                await _attachVideo(bytes, f.name);
              }
              return;
            }
            if (_stickerTrayOpen) {
              await _startStickerPreview(bytes: bytes);
            } else {
              await _attach(bytes);
            }
          },
          child: Stack(children: [
            Column(children: [
              if (msgs.isNotEmpty) _searchBar(msgs, matches),
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: (msgs.isEmpty && !peerTyping)
                          ? (svc.chatsLoaded.contains(widget.user)
                              ? const _Empty('No messages yet.\nSay hi!')
                              : const Center(
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2.5, color: _accent)))
                          : ListView.builder(
                              controller: _scroll,
                              reverse: true,
                              keyboardDismissBehavior:
                                  ScrollViewKeyboardDismissBehavior.onDrag,
                              scrollCacheExtent:
                                  const ScrollCacheExtent.pixels(1400),
                              padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
                              itemCount: msgs.length + (peerTyping ? 1 : 0),
                              itemBuilder: (_, i) {
                                if (peerTyping && i == 0) {
                                  return const _TypingBubble();
                                }
                                final msgOffset = peerTyping ? i - 1 : i;
                                final idx = msgs.length - 1 - msgOffset;
                                final msg = msgs[idx];
                                final key = _msgKeys.putIfAbsent(
                                    msg.id, () => GlobalKey());
                                final isMatch = _msgMatches(
                                    msg, _searchQuery.trim().toLowerCase());
                                final isActive = msg.id == activeMatchId ||
                                    msg.id == _flashMsgId;
                                final bubble = Container(
                                  key: key,
                                  child: _Bubble(
                                    msg: msg,
                                    highlightQuery:
                                        isMatch ? _searchQuery.trim() : '',
                                    activeHighlight: isActive,
                                    onReply: !locked
                                        ? () => _replyToMessage(msg)
                                        : null,
                                    onForward: msg.invite == null
                                        ? () => svc.forwardMsg.value = msg
                                        : null,
                                    onTapQuote: msg.replyTo != null
                                        ? () =>
                                            _jumpToMessageId(msg.replyTo!.id)
                                        : null,
                                  ),
                                );
                                final showDate = idx == 0 ||
                                    !_sameDay(msgs[idx - 1].at, msg.at);
                                if (!showDate) return bubble;
                                return Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _DateSeparator(
                                        label: _dateSeparatorLabel(msg.at)),
                                    bubble,
                                  ],
                                );
                              },
                            ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: -12,
                      child: Center(
                        child: _ScrollBottomBubble(
                          visible: _showScrollBottom,
                          bursting: _scrollBursting,
                          burstId: _scrollBurstId,
                          onTap: _scrollToBottom,
                          onBurstDone: () {
                            if (mounted) {
                              setState(() => _scrollBursting = false);
                            }
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Text(_error!,
                      style: bodyStyle(12, color: Colors.redAccent)),
                ),
              if (locked)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    blockedByMe
                        ? 'You blocked this user. Unblock them in Friends to chat.'
                        : "You can't message this user.",
                    textAlign: TextAlign.center,
                    style: bodyStyle(12.5, color: Colors.white54),
                  ),
                )
              else
                _composer(),
            ]),
            if (_drop)
              Positioned.fill(
                child: IgnorePointer(
                  child: Container(
                    margin: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: _accent.withAlpha(50),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: _accent, width: 2),
                    ),
                    child: Center(
                      child: Text(
                          _stickerTrayOpen
                              ? 'Drop photo to preview As-Is vs No-BG sticker'
                              : 'Drop photo or video to attach',
                          style: bodyStyle(14, weight: FontWeight.w800)),
                    ),
                  ),
                ),
              ),
          ]),
        );
      },
    );
  }

  /// Round Send button that widens into an "Invite" pill while the box is empty
  /// and I am hosting something friends can be invited to.
  Widget _actionButton() {
    final hasContent =
        _text.text.trim().isNotEmpty || _pending != null || _pendingVideo != null;
    final canInvite = svc.mySession != null && svc.visibility.canInvite;
    final showInvite = !hasContent && canInvite;

    final Widget face = _sending
        ? const Padding(
            padding: EdgeInsets.all(10),
            child:
                CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
          )
        : AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            switchInCurve: Curves.easeOutBack,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: ScaleTransition(
                scale: anim,
                child: RotationTransition(
                  turns: Tween<double>(begin: 0.8, end: 1).animate(anim),
                  child: child,
                ),
              ),
            ),
            child: showInvite
                ? FittedBox(
                    key: const ValueKey('invite'),
                    fit: BoxFit.scaleDown,
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.person_add_alt_1_rounded,
                          size: 17, color: Colors.white),
                      const SizedBox(width: 6),
                      Text('Invite',
                          style: bodyStyle(12.5, weight: FontWeight.w800)),
                    ]),
                  )
                : const FittedBox(
                    key: ValueKey('send'),
                    fit: BoxFit.scaleDown,
                    child:
                        Icon(Icons.send_rounded, size: 18, color: Colors.white),
                  ),
          );

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: showInvite ? _invite : _send,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          width: showInvite ? 88 : 38,
          height: 38,
          decoration: BoxDecoration(
            color: _accent,
            borderRadius: BorderRadius.circular(19),
          ),
          alignment: Alignment.center,
          child: face,
        ),
      ),
    );
  }

  Widget _commandPopup() {
    if (_cmdMode == '@' && _userHits.isNotEmpty) {
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        constraints: const BoxConstraints(maxHeight: 190),
        decoration: BoxDecoration(
          color: _panelBase.withAlpha(235),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: _accent.withAlpha(85)),
        ),
        child: ListView.builder(
          shrinkWrap: true,
          padding: const EdgeInsets.all(6),
          itemCount: _userHits.length,
          itemBuilder: (_, i) {
            final u = _userHits[i];
            return MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _sendSharedUser(u.username),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Row(
                    children: [
                      SocialAvatar(username: u.username, size: 30),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text('@${u.username}',
                            style: bodyStyle(13, weight: FontWeight.w700)),
                      ),
                      Text('Share profile',
                          style: bodyStyle(11, color: Colors.white54)),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    }
    if (_cmdMode == '/' && (_mediaHits.isNotEmpty || _epHits.isNotEmpty)) {
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        constraints: const BoxConstraints(maxHeight: 240),
        decoration: BoxDecoration(
          color: _panelBase.withAlpha(235),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: _accent.withAlpha(85)),
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(6),
          children: [
            for (final m in _mediaHits)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _sendSharedMedia(m),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 34,
                          height: 50,
                          child: PosterArt(item: m, radius: 6),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(m.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      bodyStyle(13, weight: FontWeight.w800)),
                              Text(m.isTv ? 'TV Show' : 'Movie',
                                  style: bodyStyle(11, color: Colors.white54)),
                            ],
                          ),
                        ),
                        const Icon(Icons.send_rounded,
                            size: 15, color: _accent),
                      ],
                    ),
                  ),
                ),
              ),
            for (final ep in _epHits)
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _sendSharedEpisode(ep),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 58,
                            height: 36,
                            child: Image.network(
                              Api.instance.sceneUrl(
                                '${ep['category']}',
                                '${ep['episodePath']}',
                                90,
                                width: 320,
                              ),
                              headers: Api.instance.headers,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const ColoredBox(
                                color: AppColors.line,
                                child: Icon(Icons.movie_outlined, size: 16),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${ep['episodeName']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: bodyStyle(12.5, weight: FontWeight.w800),
                              ),
                              Text(
                                '${ep['showName']} • S${ep['seasonNumber']} E${ep['episodeNumber']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: bodyStyle(11, color: Colors.white54),
                              ),
                            ],
                          ),
                        ),
                        const Icon(Icons.send_rounded,
                            size: 15, color: _accent),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _replyBanner() {
    final r = _replyTo;
    if (r == null) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(18),
        borderRadius: BorderRadius.circular(14),
        border: const Border(left: BorderSide(color: _accent, width: 3.5)),
      ),
      child: Row(
        children: [
          const Icon(Icons.reply_rounded, size: 16, color: _accent),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Replying to ${r.from}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      bodyStyle(11.5, weight: FontWeight.w800, color: _accent),
                ),
                const SizedBox(height: 1),
                Text(
                  r.summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(12, color: Colors.white70),
                ),
              ],
            ),
          ),
          _SearchNavBtn(
            icon: Icons.close_rounded,
            enabled: true,
            onTap: () => setState(() => _replyTo = null),
          ),
        ],
      ),
    );
  }

  static const List<String> _kChatEmojis = [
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
    '🤔',
    '🙄',
    '😏',
    '😬',
    '👻',
    '🤡',
    '🙌',
    '🫶',
    '🙏',
    '🎉',
    '✨',
    '🍿',
    '🎬',
    '⚡',
    '👀',
    '💔',
    '😅',
    '😴',
    '🤮',
    '🤝',
  ];

  Timer? _emojiCdTimer;

  Future<void> _sendQuickEmoji(String emoji) async {
    if (_sending) return;
    final left = svc.emojiCooldownRemaining(widget.user);
    if (left > 0) return;

    final reply = _replyTo;
    svc._emojiCooldownUntil[widget.user.trim().toLowerCase()] =
        DateTime.now().add(const Duration(seconds: 10));
    _emojiCdTimer?.cancel();
    _emojiCdTimer = Timer.periodic(const Duration(milliseconds: 250), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() {});
      if (svc.emojiCooldownRemaining(widget.user) <= 0) t.cancel();
    });

    svc.triggerEmojiBurst(emoji, peer: widget.user);
    setState(() {
      _sending = true;
      _error = null;
    });
    final err = await svc.sendMessage(widget.user, text: emoji, replyTo: reply);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _replyTo = null;
      } else {
        _error = err;
      }
    });
  }

  Widget _emojiStrip() {
    final cd = svc.emojiCooldownRemaining(widget.user);
    final cooling = cd > 0;
    final tight = _tight(context);
    return Padding(
      padding: EdgeInsets.only(bottom: tight ? 3 : 7),
      child: Row(
        children: [
          Expanded(
            child: SizedBox(
              height: tight ? 26 : 32,
              child: Opacity(
                opacity: cooling ? 0.42 : 1.0,
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(
                    scrollbars: false,
                    dragDevices: {
                      ui.PointerDeviceKind.touch,
                      ui.PointerDeviceKind.mouse,
                      ui.PointerDeviceKind.trackpad,
                      ui.PointerDeviceKind.stylus,
                    },
                  ),
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.only(right: 6),
                    physics: const BouncingScrollPhysics(
                      parent: AlwaysScrollableScrollPhysics(),
                    ),
                    itemCount: _kChatEmojis.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 5),
                    itemBuilder: (_, i) {
                      final emoji = _kChatEmojis[i];
                      return MouseRegion(
                        cursor: cooling
                            ? SystemMouseCursors.basic
                            : SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: cooling ? null : () => _sendQuickEmoji(emoji),
                          child: Container(
                            width: tight ? 26 : 32,
                            height: tight ? 26 : 32,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white.withAlpha(14),
                              shape: BoxShape.circle,
                              border:
                                  Border.all(color: Colors.white.withAlpha(24)),
                            ),
                            child: Text(
                              emoji,
                              style: TextStyle(fontSize: tight ? 14 : 17, height: 1.1),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          if (cooling) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(16),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: _accent.withAlpha(90)),
              ),
              child: Text(
                '${cd}s',
                style: bodyStyle(11, weight: FontWeight.w800, color: _accent),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _captureFrameSticker() async {
    final hub = PlayerHub.instance;
    if (_makingSticker || !hub.isPlayerOpen || !hub.hasMedia) return;
    setState(() {
      _stickerTrayOpen = true;
      _makingSticker = true;
      _previewSaveOnly = true;
      _previewOriginal = null;
      _previewCutout = null;
      _error = null;
    });
    try {
      final raw = await hub.player.screenshot(format: 'image/png');
      if (!mounted) return;
      if (raw == null || raw.isEmpty) {
        setState(() {
          _makingSticker = false;
          _previewSaveOnly = false;
          _error = 'Could not capture the current video frame.';
        });
        return;
      }
      setState(() => _previewOriginal = raw);
      final cut = await svc.cutoutStickerBytes(raw);
      if (!mounted) return;
      setState(() {
        _makingSticker = false;
        _previewCutout = cut;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _makingSticker = false;
          _previewSaveOnly = false;
          _error = 'Could not capture frame sticker.';
        });
      }
    }
  }

  Future<void> _pickNewSticker() async {
    svc.holdOpen.value = true;
    try {
      final PlatformFile? f = await FilePicker.pickFile(type: FileType.image);
      if (f != null) await _startStickerPreview(bytes: await f.readAsBytes());
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not open that picture.');
    } finally {
      if (mounted) _focus.requestFocus();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      svc.holdOpen.value = false;
    }
  }

  Future<void> _startStickerPreview({Uint8List? bytes, String? url}) async {
    if (_makingSticker) return;
    setState(() {
      _stickerTrayOpen = true;
      _makingSticker = true;
      _previewSaveOnly = false;
      _previewOriginal = bytes;
      _previewCutout = null;
      _error = null;
    });

    Uint8List? orig = bytes;
    if (orig == null && url != null && url.isNotEmpty) {
      orig = await svc.fetchStickerUrl(url);
      if (!mounted) return;
      if (orig == null) {
        setState(() {
          _makingSticker = false;
          _previewOriginal = null;
          _previewCutout = null;
        });
        return;
      }
      setState(() => _previewOriginal = orig);
    }

    if (orig == null) {
      if (mounted) setState(() => _makingSticker = false);
      return;
    }

    final cut = await svc.cutoutStickerBytes(orig);
    if (!mounted) return;
    setState(() {
      _makingSticker = false;
      _previewCutout = cut;
    });
  }

  Future<void> _choosePreviewSticker(Uint8List chosenBytes) async {
    if (_sending) return;
    final saveOnly = _previewSaveOnly;
    setState(() {
      _sending = true;
      _previewSaveOnly = false;
      _previewOriginal = null;
      _previewCutout = null;
    });
    final created = await svc.commitRecentSticker(chosenBytes);
    if (!mounted) return;
    setState(() => _sending = false);
    if (created != null) {
      if (saveOnly) {
        await svc.favoriteSticker(created.id);
      } else {
        await _sendSticker(created.url);
      }
    }
  }

  Future<void> _sendSticker(String url) async {
    if (_sending || url.isEmpty) return;
    final reply = _replyTo;
    setState(() {
      _sending = true;
      _error = null;
    });
    svc.bumpRecentSticker(url);
    final err =
        await svc.sendMessage(widget.user, stickerUrl: url, replyTo: reply);
    if (!mounted) return;
    setState(() {
      _sending = false;
      if (err == null) {
        _replyTo = null;
      } else {
        _error = err;
      }
    });
  }

  void _openStickerPreviewLightbox(String title, Uint8List bytes) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black.withAlpha(200),
      builder: (ctx) => Dialog(
        backgroundColor: const Color(0xFF16131D),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: _accent.withAlpha(140), width: 1.4),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Icon(Icons.zoom_in_rounded, size: 18, color: _accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(title,
                        style: bodyStyle(14, weight: FontWeight.w800)),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    icon: const Icon(Icons.close_rounded,
                        size: 20, color: Colors.white70),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                constraints:
                    const BoxConstraints(maxWidth: 340, maxHeight: 340),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black.withAlpha(110),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Colors.white.withAlpha(28)),
                ),
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: Text('Close',
                        style: bodyStyle(12.5,
                            weight: FontWeight.w700, color: Colors.white60)),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _accent,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      _choosePreviewSticker(bytes);
                    },
                    icon: const Icon(Icons.send_rounded, size: 16),
                    label: Text(
                        _previewSaveOnly ? 'Save Sticker' : 'Send Sticker',
                        style: bodyStyle(12.5, weight: FontWeight.w800)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _previewChoiceCard({
    required String label,
    required String loadingLabel,
    required Uint8List? bytes,
    required bool loading,
  }) {
    final enabled = bytes != null && !loading;
    final compact = _compactChat(context);
    final tight = _tight(context);
    return Expanded(
      child: Container(
        height: tight ? 78 : (compact ? 94 : 118),
        padding: EdgeInsets.all(compact ? 5 : 7),
        decoration: BoxDecoration(
          color: Colors.black.withAlpha(85),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color:
                enabled ? _accent.withAlpha(150) : Colors.white.withAlpha(28),
            width: 1.3,
          ),
        ),
        child: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  MouseRegion(
                    cursor: enabled
                        ? SystemMouseCursors.zoomIn
                        : SystemMouseCursors.basic,
                    child: GestureDetector(
                      onTap: enabled
                          ? () => _openStickerPreviewLightbox(label, bytes)
                          : null,
                      child: Center(
                        child: loading
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2.2, color: _accent),
                              )
                            : (bytes != null
                                ? Image.memory(bytes,
                                    fit: BoxFit.contain, cacheWidth: 320)
                                : const Icon(Icons.image_outlined,
                                    color: Colors.white38)),
                      ),
                    ),
                  ),
                  if (enabled)
                    Positioned(
                      right: 0,
                      top: 0,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.zoomIn,
                        child: GestureDetector(
                          onTap: () =>
                              _openStickerPreviewLightbox(label, bytes),
                          child: Container(
                            width: 22,
                            height: 22,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.black.withAlpha(190),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(color: Colors.white24),
                            ),
                            child: const Icon(Icons.open_in_full_rounded,
                                size: 12, color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 5),
            MouseRegion(
              cursor:
                  enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
              child: GestureDetector(
                onTap: enabled ? () => _choosePreviewSticker(bytes) : null,
                child: Container(
                  width: double.infinity,
                  alignment: Alignment.center,
                  padding: EdgeInsets.symmetric(
                      horizontal: _compactChat(context) ? 6 : 10,
                      vertical: _compactChat(context) ? 3 : 4),
                  decoration: BoxDecoration(
                    color: enabled
                        ? _accent.withAlpha(220)
                        : Colors.white.withAlpha(20),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      loading ? loadingLabel : label,
                      maxLines: 1,
                      style: bodyStyle(_compactChat(context) ? 9.5 : 10.5,
                          weight: FontWeight.w800),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _qrMode = 'idle'; // idle | qr | importing | done
  String? _qrUrl;
  String? _qrToken;
  int _qrPercent = 0;
  int _qrImportedCount = 0;
  Timer? _qrPollTimer;

  void _cancelPhoneImport() {
    _qrPollTimer?.cancel();
    _qrPollTimer = null;
    if (mounted) {
      setState(() {
        _qrMode = 'idle';
        _qrUrl = null;
        _qrToken = null;
        _qrPercent = 0;
        _qrImportedCount = 0;
      });
    }
  }

  Future<void> _openPhoneImportDialog() async {
    if (_qrMode != 'idle') {
      _cancelPhoneImport();
      return;
    }
    setState(() {
      _qrMode = 'qr';
      _qrUrl = null;
      _qrToken = null;
      _qrPercent = 0;
      _qrImportedCount = 0;
    });
    final session = await svc.createPhoneImportSession();
    if (!mounted || _qrMode == 'idle') return;
    if (session == null) {
      _cancelPhoneImport();
      return;
    }
    setState(() {
      _qrUrl = session.url;
      _qrToken = session.token;
    });
    _qrPollTimer?.cancel();
    _qrPollTimer =
        Timer.periodic(const Duration(milliseconds: 1200), (_) async {
      final tok = _qrToken;
      if (!mounted || tok == null || _qrMode == 'idle' || _qrMode == 'done') {
        return;
      }
      final st = await svc.fetchQrImportStatus(tok);
      if (!mounted || st == null || _qrToken != tok) return;
      final status = '${st['status'] ?? 'waiting'}';
      final pct = (st['percent'] as num?)?.toInt() ?? 0;
      final cnt = (st['importedCount'] as num?)?.toInt() ?? 0;

      if (status == 'transferring') {
        setState(() {
          _qrMode = 'importing';
          _qrPercent = pct;
          _qrImportedCount = cnt;
        });
      } else if (status == 'done') {
        _qrPollTimer?.cancel();
        _qrPollTimer = null;
        await svc.loadStickers();
        if (!mounted) return;
        setState(() {
          _qrMode = 'done';
          _qrPercent = 100;
          _qrImportedCount = cnt;
        });
        Future.delayed(const Duration(milliseconds: 1400), () {
          if (mounted && _qrMode == 'done') _cancelPhoneImport();
        });
      }
    });
  }

  Future<void> _confirmRemoveFavorite(SavedSticker st) async {
    final yes = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withAlpha(185),
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 300),
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(24),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(
                  color: Colors.white.withAlpha(55),
                  width: 1.2,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 68,
                    height: 68,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(70),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.white.withAlpha(32)),
                    ),
                    child: Image.network(
                      _mediaUrl(st.url),
                      headers: Api.instance.headers,
                      fit: BoxFit.contain,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Remove Sticker from Favorites?',
                    textAlign: TextAlign.center,
                    style: bodyStyle(14.5, weight: FontWeight.w800),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'It will stay in Recents until pushed out by newer stickers.',
                    textAlign: TextAlign.center,
                    style: bodyStyle(11.5, color: Colors.white70),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: TextButton(
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            backgroundColor: Colors.white.withAlpha(18),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => Navigator.of(ctx).pop(false),
                          child: Text('Cancel',
                              style: bodyStyle(12.5,
                                  weight: FontWeight.w700,
                                  color: Colors.white70)),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            backgroundColor: Colors.redAccent.withAlpha(210),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => Navigator.of(ctx).pop(true),
                          child: Text('Remove',
                              style: bodyStyle(12.5, weight: FontWeight.w800)),
                        ),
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
    if (yes == true) {
      await svc.deleteSticker(st.id);
    }
  }

  Widget _glassBadge({
    required IconData icon,
    required double iconSize,
    required VoidCallback onTap,
    double size = 22,
  }) {
    return _HoverScaleBadge(
      icon: icon,
      iconSize: iconSize,
      size: size,
      onTap: onTap,
    );
  }

  Widget _stickerTile(SavedSticker st, {required bool allowDelete}) {
    final alreadyFav = st.isSaved || svc.stickers.any((s) => s.id == st.id);
    final showStar = !allowDelete && !alreadyFav;
    return Stack(
      fit: StackFit.expand,
      children: [
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _sendSticker(st.url),
            onSecondaryTap:
                allowDelete ? () => _confirmRemoveFavorite(st) : null,
            child: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(55),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white.withAlpha(26)),
              ),
              child: Image.network(
                _mediaUrl(st.url),
                headers: Api.instance.headers,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const Icon(
                    Icons.broken_image_outlined,
                    size: 20,
                    color: Colors.white38),
              ),
            ),
          ),
        ),
        if (showStar)
          Positioned(
            right: 4,
            top: 4,
            child: _glassBadge(
              icon: Icons.star_rounded,
              iconSize: 13.5,
              size: 22,
              onTap: () => svc.favoriteSticker(st.id),
            ),
          ),
        if (allowDelete)
          Positioned(
            right: 4,
            top: 4,
            child: _glassBadge(
              icon: Icons.close_rounded,
              iconSize: 12,
              size: 21,
              onTap: () => _confirmRemoveFavorite(st),
            ),
          ),
      ],
    );
  }

  Widget _stickerTray() {
    final recent = svc.recentStickers.take(14).toList();
    final hasPreview =
        _previewOriginal != null || _previewCutout != null || _makingSticker;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: _stickerTrayOpen ? 1.0 : 0.0),
      duration: Duration(milliseconds: _stickerTrayOpen ? 420 : 260),
      curve: _stickerTrayOpen ? Curves.easeOutBack : Curves.easeInCubic,
      builder: (context, t, child) {
        if (t <= 0.001 && !_stickerTrayOpen) return const SizedBox.shrink();
        final hFactor = t.clamp(0.0, 1.15);
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: hFactor.clamp(0.0, 1.0),
            child: Transform.translate(
              offset: Offset(0, (1.0 - t) * 48),
              child: Opacity(
                opacity: t.clamp(0.0, 1.0),
                child: child,
              ),
            ),
          ),
        );
      },
      child: Container(
        margin: EdgeInsets.only(top: _compactChat(context) ? 6 : 10),
        padding: EdgeInsets.fromLTRB(
            _compactChat(context) ? 8 : 10,
            _compactChat(context) ? 8 : 10,
            _compactChat(context) ? 8 : 10,
            _compactChat(context) ? 6 : 8),
        constraints: BoxConstraints(
            maxHeight: _tight(context)
                ? 150
                : (_compactChat(context) ? 215 : 310)),
        decoration: BoxDecoration(
          color: Colors.white.withAlpha(14),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: _accent.withAlpha(85)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.auto_awesome_rounded,
                    size: 14, color: _accent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _qrMode == 'qr'
                        ? 'Scan QR on your phone'
                        : _qrMode == 'importing'
                            ? 'Importing Stickers...'
                            : _qrMode == 'done'
                                ? 'Import Complete'
                                : hasPreview
                                    ? (_previewSaveOnly
                                        ? 'Choose version to save'
                                        : 'Choose version to send')
                                    : 'Stickers (drag & drop or paste photo)',
                    style: bodyStyle(11,
                        weight: FontWeight.w700, color: Colors.white70),
                  ),
                ),
                if (!hasPreview && !_compactChat(context) && _qrMode != 'importing' && _qrMode != 'done')
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: _openPhoneImportDialog,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 3.5),
                        decoration: BoxDecoration(
                          color: Colors.white.withAlpha(24),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                              color: Colors.white.withAlpha(70), width: 1),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                                _qrMode == 'qr'
                                    ? Icons.close_rounded
                                    : Icons.qr_code_2_rounded,
                                size: 13,
                                color: Colors.white),
                            const SizedBox(width: 4),
                            Text(_qrMode == 'qr' ? 'Cancel' : 'From Phone',
                                style: bodyStyle(10,
                                    weight: FontWeight.w800,
                                    color: Colors.white)),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (hasPreview)
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () => setState(() {
                        _previewOriginal = null;
                        _previewCutout = null;
                        _makingSticker = false;
                        _previewSaveOnly = false;
                      }),
                      child: const Icon(Icons.close_rounded,
                          size: 16, color: Colors.white54),
                    ),
                  ),
              ],
            ),
            if (hasPreview) ...[
              SizedBox(height: _compactChat(context) ? 6 : 8),
              Row(
                children: [
                  _previewChoiceCard(
                    label: 'Original',
                    loadingLabel: 'Loading...',
                    bytes: _previewOriginal,
                    loading: _makingSticker && _previewOriginal == null,
                  ),
                  const SizedBox(width: 8),
                  _previewChoiceCard(
                    label: 'No Background',
                    loadingLabel: 'Removing BG...',
                    bytes: _previewCutout,
                    loading: _makingSticker,
                  ),
                ],
              ),
              if (!_compactChat(context)) const SizedBox(height: 8),
            ],
            if (!(hasPreview && _compactChat(context))) ...[
            const SizedBox(height: 4),
            Flexible(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 380),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: _qrMode != 'idle'
                    ? KeyedSubtree(
                        key: ValueKey('qr_$_qrMode'),
                        child: _qrTrayBody(),
                      )
                    : KeyedSubtree(
                        key: const ValueKey('sticker_grid_body'),
                        child: ScrollConfiguration(
                          behavior: ScrollConfiguration.of(context).copyWith(
                            scrollbars: false,
                            dragDevices: {
                              ui.PointerDeviceKind.touch,
                              ui.PointerDeviceKind.mouse,
                              ui.PointerDeviceKind.trackpad,
                              ui.PointerDeviceKind.stylus,
                            },
                          ),
                          child: SingleChildScrollView(
                            physics: const BouncingScrollPhysics(
                              parent: AlwaysScrollableScrollPhysics(),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (recent.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 6),
                                    child: Text('RECENT (TAP ★ TO FAVORITE)',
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
                                    crossAxisCount:
                                        _compactChat(context) ? 5 : 4,
                                    mainAxisSpacing:
                                        _compactChat(context) ? 6 : 8,
                                    crossAxisSpacing:
                                        _compactChat(context) ? 6 : 8,
                                  ),
                                  itemCount: recent.length + 2,
                                  itemBuilder: (_, i) {
                                    if (i == 0) {
                                      return MouseRegion(
                                        cursor: SystemMouseCursors.click,
                                        child: GestureDetector(
                                          onTap: _makingSticker
                                              ? null
                                              : _pickNewSticker,
                                          child: Container(
                                            decoration: BoxDecoration(
                                              color: _accent.withAlpha(35),
                                              borderRadius:
                                                  BorderRadius.circular(14),
                                              border: Border.all(
                                                  color:
                                                      _accent.withAlpha(140)),
                                            ),
                                            child: Column(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                const Icon(Icons.add_rounded,
                                                    size: 22,
                                                    color: Colors.white),
                                                const SizedBox(height: 2),
                                                Text('New',
                                                    style: bodyStyle(10.5,
                                                        weight:
                                                            FontWeight.w800)),
                                              ],
                                            ),
                                          ),
                                        ),
                                      );
                                    }
                                    if (i == 1) {
                                      return ListenableBuilder(
                                        listenable: PlayerHub.instance,
                                        builder: (_, __) {
                                          final hub = PlayerHub.instance;
                                          final canFrame = hub.isPlayerOpen &&
                                              hub.hasMedia &&
                                              !_makingSticker;
                                          return Opacity(
                                            opacity: canFrame ? 1.0 : 0.38,
                                            child: MouseRegion(
                                              cursor: canFrame
                                                  ? SystemMouseCursors.click
                                                  : SystemMouseCursors.basic,
                                              child: GestureDetector(
                                                onTap: canFrame
                                                    ? _captureFrameSticker
                                                    : null,
                                                child: Container(
                                                  decoration: BoxDecoration(
                                                    color: canFrame
                                                        ? _accent.withAlpha(35)
                                                        : Colors.white
                                                            .withAlpha(12),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                            14),
                                                    border: Border.all(
                                                      color: canFrame
                                                          ? _accent
                                                              .withAlpha(140)
                                                          : Colors.white
                                                              .withAlpha(35),
                                                    ),
                                                  ),
                                                  child: Column(
                                                    mainAxisAlignment:
                                                        MainAxisAlignment
                                                            .center,
                                                    children: [
                                                      Icon(
                                                        Icons
                                                            .crop_free_rounded,
                                                        size: 20,
                                                        color: canFrame
                                                            ? Colors.white
                                                            : Colors.white54,
                                                      ),
                                                      const SizedBox(height: 2),
                                                      Text(
                                                        'Frame',
                                                        style: bodyStyle(
                                                        10.5,
weight:
FontWeight.w800,
color: canFrame
? Colors.white
: Colors.white54,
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
return _stickerTile(recent[i - 2],
allowDelete: false);
},
                                ),
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 10),
                                  child: Divider(
                                      height: 1,
                                      thickness: 1,
                                      color: Colors.white.withAlpha(28)),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: Text(
                                      'FAVORITES (${svc.stickers.length})',
                                      style: bodyStyle(9.5,
                                              weight: FontWeight.w800,
                                              color: Colors.white54)
                                          .copyWith(letterSpacing: 1.1)),
                                ),
                                if (svc.stickers.isEmpty)
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                        vertical: 12),
                                    child: Center(
                                      child: Text(
                                          'No favorite stickers yet. Tap ★ on a recent one!',
                                          style: bodyStyle(11.5,
                                              color: Colors.white38)),
                                    ),
                                  )
                                else
                                  GridView.builder(
                                    shrinkWrap: true,
                                    physics:
                                        const NeverScrollableScrollPhysics(),
                                    gridDelegate:
                                        SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount:
                                        _compactChat(context) ? 5 : 4,
                                    mainAxisSpacing:
                                        _compactChat(context) ? 6 : 8,
                                    crossAxisSpacing:
                                        _compactChat(context) ? 6 : 8,
                                  ),
                                    itemCount: svc.stickers.length,
                                    itemBuilder: (_, i) => _stickerTile(
                                        svc.stickers[i],
                                        allowDelete: true),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _qrTrayBody() {
    if (_qrMode == 'qr') {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 148,
                height: 148,
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: _qrUrl == null
                    ? const Center(
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: _accent,
                        ),
                      )
                    : QrImageView(
                        data: _qrUrl!,
                        version: QrVersions.auto,
                        size: 130,
                        backgroundColor: Colors.white,
                      ),
              ),
              const SizedBox(height: 10),
              Text(
                'Scan with phone camera & sign in to import stickers',
                textAlign: TextAlign.center,
                style: bodyStyle(11, color: Colors.white70),
              ),
            ],
          ),
        ),
      );
    }

    if (_qrMode == 'importing') {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 64,
                height: 64,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: 64,
                      height: 64,
                      child: CircularProgressIndicator(
                        value: _qrPercent > 0 ? (_qrPercent / 100.0) : null,
                        strokeWidth: 4.5,
                        backgroundColor: Colors.white.withAlpha(26),
                        color: _accent,
                      ),
                    ),
                    Text(
                      '$_qrPercent%',
                      style: bodyStyle(13,
                          weight: FontWeight.w800, color: Colors.white),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Importing Stickers${_qrImportedCount > 0 ? ' ($_qrImportedCount)' : '...'}',
                style: bodyStyle(12.5,
                    weight: FontWeight.w800, color: Colors.white),
              ),
              const SizedBox(height: 4),
              Text(
                'Keep this window open until transfer finishes',
                style: bodyStyle(10.5, color: Colors.white54),
              ),
            ],
          ),
        ),
      );
    }

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0.3, end: 1.0),
          duration: const Duration(milliseconds: 450),
          curve: Curves.elasticOut,
          builder: (context, scale, _) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Transform.scale(
                  scale: scale,
                  child: Container(
                    width: 66,
                    height: 66,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.greenAccent.withAlpha(36),
                      border: Border.all(color: Colors.greenAccent, width: 2.5),
                    ),
                    child: const Icon(
                      Icons.check_rounded,
                      size: 38,
                      color: Colors.greenAccent,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Imported $_qrImportedCount sticker${_qrImportedCount == 1 ? '' : 's'}!',
                  style: bodyStyle(12.5,
                      weight: FontWeight.w800, color: Colors.greenAccent),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _composer() {
    return Padding(
      padding: EdgeInsets.fromLTRB(
          _tight(context) ? 8 : 12,
          _tight(context) ? 2 : 4,
          _tight(context) ? 8 : 12,
          _tight(context) ? 5 : 12),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        _commandPopup(),
        _replyBanner(),
        _emojiStrip(),
        if (_pending != null)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8, left: 4),
              child: Stack(clipBehavior: Clip.none, children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.memory(_pending!, height: 84, fit: BoxFit.cover),
                ),
                Positioned(
                  right: -8,
                  top: -8,
                  child: GestureDetector(
                    onTap: () => setState(() => _pending = null),
                    child: Container(
                      width: 22,
                      height: 22,
                      decoration: const BoxDecoration(
                          color: Colors.black87, shape: BoxShape.circle),
                      child: const Icon(Icons.close_rounded,
                          size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        if (_pendingVideo != null)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8, left: 4),
              child: Stack(clipBehavior: Clip.none, children: [
                Container(
                  constraints: const BoxConstraints(maxWidth: 250),
                  padding: const EdgeInsets.fromLTRB(10, 8, 12, 8),
                  decoration: BoxDecoration(
                    color: Colors.white.withAlpha(22),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: _accent.withAlpha(140)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.videocam_rounded,
                          size: 20, color: _accent),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _pendingVideoName.isEmpty
                                  ? 'Video attachment'
                                  : _pendingVideoName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(12, weight: FontWeight.w800),
                            ),
                            Text(
                              '${(_pendingVideo!.length / (1024 * 1024)).toStringAsFixed(1)} MB',
                              style: bodyStyle(10.5, color: Colors.white60),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  right: -8,
                  top: -8,
                  child: GestureDetector(
                    onTap: () => setState(() {
                      _pendingVideo = null;
                      _pendingVideoName = '';
                    }),
                    child: Container(
                      width: 22,
                      height: 22,
                      decoration: const BoxDecoration(
                          color: Colors.black87, shape: BoxShape.circle),
                      child: const Icon(Icons.close_rounded,
                          size: 14, color: Colors.white),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          _Icon(Icons.add_photo_alternate_rounded, _pick, size: 21),
          _Icon(
            Icons.sticky_note_2_rounded,
            () {
              setState(() => _stickerTrayOpen = !_stickerTrayOpen);
              if (_stickerTrayOpen) {
                _focus.requestFocus();
                if (svc.stickers.isEmpty) {
                  unawaited(svc.loadStickers());
                }
              }
            },
            active: _stickerTrayOpen,
            size: 21,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Focus(
              onKeyEvent: _onKey,
              child: TextField(
                controller: _text,
                focusNode: _focus,
                onTapOutside: (_) => _focus.unfocus(),
                minLines: 1,
                maxLines: 5,
                style: bodyStyle(13.5),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: Colors.white.withAlpha(20),
                  hintText: 'Message',
                  hintStyle: bodyStyle(13.5, color: Colors.white38),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _actionButton(),
        ]),
        _stickerTray(),
      ]),
    );
  }
}

/// One tick = sent, two grey ticks = delivered, two blue ticks = read.
class _ReceiptTicks extends StatelessWidget {
  const _ReceiptTicks({required this.msg});
  final ChatMsg msg;

  static const Color _readColor = Color(0xFF4FC3F7);

  @override
  Widget build(BuildContext context) {
    final s = msg.status;
    return Icon(
      s == MsgStatus.sent ? Icons.done_rounded : Icons.done_all_rounded,
      size: 14,
      color: s == MsgStatus.read ? _readColor : Colors.white38,
    );
  }
}

class _ReceiptDetails extends StatelessWidget {
  const _ReceiptDetails({required this.msg, required this.expanded});
  final ChatMsg msg;
  final bool expanded;

  Widget _row(IconData icon, Color color, String label, String val) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 12, color: color),
        const SizedBox(width: 5),
        Text('$label: ', style: bodyStyle(10.5, color: Colors.white54)),
        Text(val,
            style: bodyStyle(10.5,
                weight: FontWeight.w700, color: Colors.white.withAlpha(220))),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      alignment: msg.mine ? Alignment.topRight : Alignment.topLeft,
      child: !expanded
          ? const SizedBox.shrink()
          : Container(
              margin: const EdgeInsets.only(top: 4, left: 4, right: 4),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(14),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white.withAlpha(32)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _row(Icons.done_rounded, Colors.white54, 'Sent',
                      _fullTime(msg.at)),
                  if (msg.mine) ...[
                    const SizedBox(height: 3),
                    _row(
                      Icons.done_all_rounded,
                      msg.deliveredAt > 0 ? Colors.white70 : Colors.white30,
                      'Delivered',
                      msg.deliveredAt > 0
                          ? _fullTime(msg.deliveredAt)
                          : 'Pending',
                    ),
                    const SizedBox(height: 3),
                    _row(
                      Icons.done_all_rounded,
                      msg.readAt > 0 ? const Color(0xFF4FC3F7) : Colors.white30,
                      'Read',
                      msg.readAt > 0 ? _fullTime(msg.readAt) : 'Not yet',
                    ),
                  ],
                ],
              ),
            ),
    );
  }
}

class _SearchNavBtn extends StatelessWidget {
  const _SearchNavBtn({
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: 24,
          height: 24,
          child: Icon(
            icon,
            size: 17,
            color: enabled ? Colors.white70 : Colors.white24,
          ),
        ),
      ),
    );
  }
}

class _TypingBubble extends StatefulWidget {
  const _TypingBubble();

  @override
  State<_TypingBubble> createState() => _TypingBubbleState();
}

class _TypingBubbleState extends State<_TypingBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Widget _dot(int index) {
    final start = index * 0.18;
    final end = start + 0.52;
    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, __) {
        final t = _ctrl.value;
        double bounce = 0.0;
        if (t >= start && t <= end) {
          final p = (t - start) / (end - start);
          bounce = math.sin(p * math.pi);
        }
        return Transform.translate(
          offset: Offset(0, -4.5 * bounce),
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withAlpha((135 + 120 * bounce).round()),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.white.withAlpha(24),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white.withAlpha(28)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _dot(0),
              const SizedBox(width: 5),
              _dot(1),
              const SizedBox(width: 5),
              _dot(2),
            ],
          ),
        ),
      ),
    );
  }
}

class _Bubble extends StatefulWidget {
  const _Bubble({
    required this.msg,
    this.highlightQuery = '',
    this.activeHighlight = false,
    this.onReply,
    this.onForward,
    this.onTapQuote,
  });
  final ChatMsg msg;
  final String highlightQuery;
  final bool activeHighlight;
  final VoidCallback? onReply;
  final VoidCallback? onForward;
  final VoidCallback? onTapQuote;

  @override
  State<_Bubble> createState() => _BubbleState();
}

class _BubbleState extends State<_Bubble> {
  bool _expanded = false;
  bool _hovering = false;

  Widget _highlightedText(String text, String query, bool active) {
    final base = bodyStyle(13.5, height: 1.3);
    if (query.isEmpty) return Text(text, style: base);
    final lower = text.toLowerCase();
    final needle = query.toLowerCase();
    final spans = <InlineSpan>[];
    int start = 0;
    while (true) {
      final idx = lower.indexOf(needle, start);
      if (idx < 0) {
        if (start < text.length) {
          spans.add(TextSpan(text: text.substring(start)));
        }
        break;
      }
      if (idx > start) {
        spans.add(TextSpan(text: text.substring(start, idx)));
      }
      spans.add(
        TextSpan(
          text: text.substring(idx, idx + needle.length),
          style: TextStyle(
            backgroundColor: active
                ? const Color(0xFFFFD54F)
                : const Color(0xFFFFD54F).withAlpha(115),
            color: active ? Colors.black : Colors.white,
            fontWeight: FontWeight.w800,
          ),
        ),
      );
      start = idx + needle.length;
    }
    return Text.rich(TextSpan(style: base, children: spans));
  }

  @override
  Widget build(BuildContext context) {
    final msg = widget.msg;
    final mine = msg.mine;
    final sharedUser = msg.sharedUsername;
    final sharedMedia = msg.sharedMedia;
    final sharedEp = msg.sharedEpisode;
    final isSpecialCard =
        sharedUser != null || sharedMedia != null || sharedEp != null;
    final isBigEmoji = msg.isBigEmoji;
    final hasSticker = msg.stickerUrl.isNotEmpty;
    final hasBubble = !isSpecialCard &&
        !isBigEmoji &&
        !hasSticker &&
        msg.clip == null &&
        (msg.text.isNotEmpty ||
            msg.imageUrl.isNotEmpty ||
            msg.videoUrl.isNotEmpty);

    final canForward = widget.onForward != null;
    final fwdBtn = canForward
        ? AnimatedOpacity(
            duration: const Duration(milliseconds: 130),
            opacity: _hovering ? 1.0 : 0.0,
            child: IgnorePointer(
              ignoring: !_hovering,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Tooltip(
                  message: 'Forward',
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: widget.onForward,
                      child: Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.white.withAlpha(22),
                          border: Border.all(color: Colors.white.withAlpha(38)),
                        ),
                        child: const Icon(
                          Icons.shortcut_rounded,
                          size: 15,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          )
        : const SizedBox.shrink();

    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        onSecondaryTap: widget.onForward,
        onLongPress: widget.onForward,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            mainAxisAlignment:
                mine ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (mine) fwdBtn,
              Flexible(
                child: Column(
          crossAxisAlignment:
              mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            if (msg.forwarded &&
                !isSpecialCard &&
                !hasSticker &&
                msg.invite == null &&
                (msg.clip != null ||
                    msg.imageUrl.isNotEmpty ||
                    msg.videoUrl.isNotEmpty ||
                    msg.text.trim().isNotEmpty))
              Padding(
                padding: const EdgeInsets.only(bottom: 3, left: 6, right: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.shortcut_rounded,
                        size: 11, color: Colors.white38),
                    const SizedBox(width: 4),
                    Text(
                      'Forwarded',
                      style: bodyStyle(10.5,
                          weight: FontWeight.w600, color: Colors.white38),
                    ),
                  ],
                ),
              ),
            if (msg.invite != null)
              InviteEmbed(invite: msg.invite!, fromMe: mine),
            if (sharedUser != null)
              _UserShareCard(username: sharedUser, fromMe: mine),
            if (sharedMedia != null)
              _MediaShareCard(
                category: sharedMedia.category,
                path: sharedMedia.path,
                type: sharedMedia.type,
                title: sharedMedia.title,
              ),
            if (sharedEp != null)
              _EpisodeShareCard(
                category: sharedEp.category,
                showPath: sharedEp.showPath,
                episodePath: sharedEp.episodePath,
                season: sharedEp.season,
                episode: sharedEp.episode,
                showName: sharedEp.showName,
                episodeName: sharedEp.episodeName,
              ),
            if (msg.clip != null)
              GestureDetector(
                onTap:
                    mine ? () => setState(() => _expanded = !_expanded) : null,
                onDoubleTap: widget.onReply,
                child: MouseRegion(
                  cursor: (mine || widget.onReply != null)
                      ? SystemMouseCursors.click
                      : MouseCursor.defer,
                  child: Column(
                    crossAxisAlignment: mine
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      if (msg.replyTo != null)
                        GestureDetector(
                          onTap: widget.onTapQuote,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 270),
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                            decoration: BoxDecoration(
                              color: Colors.white.withAlpha(18),
                              borderRadius: BorderRadius.circular(10),
                              border: const Border(
                                left: BorderSide(color: _accent, width: 3),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  msg.replyTo!.from,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11,
                                      weight: FontWeight.w800, color: _accent),
                                ),
                                Text(
                                  msg.replyTo!.summary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11.5, color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ClipEmbed(
                        clip: msg.clip!,
                        from: msg.from,
                        fromMe: mine,
                        msgId: msg.id,
                        peer: mine ? msg.to : msg.from,
                        caption: msg.text,
                        highlightQuery: widget.highlightQuery,
                        activeHighlight: widget.activeHighlight,
                      ),
                    ],
                  ),
                ),
              ),
            if (hasSticker)
              GestureDetector(
                onTap: () =>
                    SocialService.instance.viewing.value = msg.stickerUrl,
                onDoubleTap: widget.onReply,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Column(
                    crossAxisAlignment: mine
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      if (msg.replyTo != null)
                        GestureDetector(
                          onTap: widget.onTapQuote,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 230),
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                            decoration: BoxDecoration(
                              color: Colors.white.withAlpha(18),
                              borderRadius: BorderRadius.circular(10),
                              border: const Border(
                                left: BorderSide(color: _accent, width: 3),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  msg.replyTo!.from,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11,
                                      weight: FontWeight.w800, color: _accent),
                                ),
                                Text(
                                  msg.replyTo!.summary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11.5, color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: ListenableBuilder(
                          listenable: SocialService.instance,
                          builder: (_, __) {
                            final svc = SocialService.instance;
                            final stId = msg.stickerUrl.split('/').last;
                            final isValidId =
                                RegExp(r'^[a-f0-9]{24}$').hasMatch(stId);
                            final alreadyFav =
                                svc.stickers.any((s) => s.id == stId);
                            return Stack(
                              clipBehavior: Clip.none,
                              children: [
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                      maxWidth:
                                          _compactChat(context) ? 112 : 164,
                                      maxHeight:
                                          _compactChat(context) ? 112 : 164),
                                  child: Image.network(
                                    _mediaUrl(msg.stickerUrl),
                                    headers: Api.instance.headers,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, __, ___) =>
                                        const SizedBox(
                                      width: 80,
                                      height: 80,
                                      child: Center(
                                          child: Icon(
                                              Icons.broken_image_outlined)),
                                    ),
                                  ),
                                ),
                                if (isValidId && !alreadyFav)
                                  Positioned(
                                    right: -4,
                                    top: -4,
                                    child: _HoverScaleBadge(
                                      icon: Icons.star_rounded,
                                      iconSize: 14,
                                      size: 24,
                                      onTap: () => svc.favoriteSticker(stId),
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (isBigEmoji)
              GestureDetector(
                onTap:
                    mine ? () => setState(() => _expanded = !_expanded) : null,
                onDoubleTap: widget.onReply,
                child: MouseRegion(
                  cursor: (mine || widget.onReply != null)
                      ? SystemMouseCursors.click
                      : MouseCursor.defer,
                  child: Column(
                    crossAxisAlignment: mine
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      if (msg.replyTo != null)
                        GestureDetector(
                          onTap: widget.onTapQuote,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 230),
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                            decoration: BoxDecoration(
                              color: Colors.white.withAlpha(18),
                              borderRadius: BorderRadius.circular(10),
                              border: const Border(
                                left: BorderSide(color: _accent, width: 3),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  msg.replyTo!.from,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11,
                                      weight: FontWeight.w800, color: _accent),
                                ),
                                Text(
                                  msg.replyTo!.summary,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: bodyStyle(11.5, color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 4, vertical: 2),
                        child: Text(
                          msg.text.trim(),
                          style: const TextStyle(fontSize: 44, height: 1.1),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (hasBubble)
              GestureDetector(
                onTap:
                    mine ? () => setState(() => _expanded = !_expanded) : null,
                onDoubleTap: widget.onReply,
                child: MouseRegion(
                  cursor: (mine || widget.onReply != null)
                      ? SystemMouseCursors.click
                      : MouseCursor.defer,
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 270),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: mine
                          ? _accent.withAlpha(150)
                          : Colors.white.withAlpha(24),
                      borderRadius: BorderRadius.circular(16),
                      border: widget.activeHighlight
                          ? Border.all(
                              color: const Color(0xFFFFD54F), width: 1.6)
                          : null,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (msg.replyTo != null)
                          GestureDetector(
                            onTap: widget.onTapQuote,
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 6),
                              padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                              decoration: BoxDecoration(
                                color: Colors.black.withAlpha(75),
                                borderRadius: BorderRadius.circular(10),
                                border: Border(
                                  left: BorderSide(
                                    color: mine ? Colors.white : _accent,
                                    width: 3,
                                  ),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    msg.replyTo!.from,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: bodyStyle(11,
                                        weight: FontWeight.w800,
                                        color: mine ? Colors.white : _accent),
                                  ),
                                  Text(
                                    msg.replyTo!.summary,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: bodyStyle(11.5,
                                        color: Colors.white70, height: 1.25),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (msg.imageUrl.isNotEmpty)
                          GestureDetector(
                            onTap: () => SocialService.instance.viewing.value =
                                msg.imageUrl,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: ConstrainedBox(
                                  constraints: BoxConstraints(
                                      maxWidth:
                                          _compactChat(context) ? 190 : 250,
                                      maxHeight:
                                          _compactChat(context) ? 185 : 240),
                                  child: Image.network(
                                    _mediaUrl(msg.imageUrl),
                                    headers: Api.instance.headers,
                                    fit: BoxFit.contain,
                                    loadingBuilder: (c, child, p) => p == null
                                        ? child
                                        : const SizedBox(
                                            width: 160,
                                            height: 110,
                                            child: Center(
                                              child: CircularProgressIndicator(
                                                  strokeWidth: 2),
                                            ),
                                          ),
                                    errorBuilder: (_, __, ___) =>
                                        const SizedBox(
                                      width: 160,
                                      height: 80,
                                      child: Center(
                                          child: Icon(
                                              Icons.broken_image_outlined)),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (msg.videoUrl.isNotEmpty)
                          _ChatVideoPlayer(url: _mediaUrl(msg.videoUrl)),
                        if (msg.text.isNotEmpty)
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                                4,
                                (msg.imageUrl.isNotEmpty ||
                                        msg.videoUrl.isNotEmpty)
                                    ? 6
                                    : 2,
                                4,
                                2),
                            child: _highlightedText(
                              msg.text,
                              widget.highlightQuery,
                              widget.activeHighlight,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            GestureDetector(
              onTap: mine ? () => setState(() => _expanded = !_expanded) : null,
              child: MouseRegion(
                cursor: mine ? SystemMouseCursors.click : MouseCursor.defer,
                child: Padding(
                  padding: const EdgeInsets.only(top: 2, left: 4, right: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_hm(msg.at),
                          style: bodyStyle(10.5, color: Colors.white38)),
                      if (mine) ...[
                        const SizedBox(width: 4),
                        _ReceiptTicks(msg: msg),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (mine) _ReceiptDetails(msg: msg, expanded: _expanded),
          ],
                ),
              ),
              if (!mine) fwdBtn,
            ],
          ),
        ),
      ),
    );
  }
}

// ========================================================= panel pages

enum _Tab { chats, friends, status, profile }

class _PanelBody extends StatefulWidget {
  const _PanelBody();

  @override
  State<_PanelBody> createState() => _PanelBodyState();
}

class _PanelBodyState extends State<_PanelBody> {
  final svc = SocialService.instance;
  _Tab _tab = _Tab.chats;
  bool _inviting = false;

  Widget _header(String? chat, String? prof) {
    final inChat = chat != null;
    final inProfile = prof != null;
    final user = inChat ? svc.userFor(chat) : null;
    final tight = _tight(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
          tight ? 10 : 14, tight ? 4 : 12, tight ? 6 : 10, tight ? 0 : 4),
      child: Row(children: [
        if (inChat || inProfile || _inviting)
          _Icon(Icons.arrow_back_rounded, () {
            if (inProfile) {
              svc.closeProfile();
            } else if (inChat) {
              svc.closeChat();
            } else {
              setState(() => _inviting = false);
            }
          }),
        if (inChat)
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap:
                  user!.unknown ? null : () => svc.openProfile(user.username),
              child: MouseRegion(
                cursor:
                    user.unknown ? MouseCursor.defer : SystemMouseCursors.click,
                child: Row(children: [
                  const SizedBox(width: 4),
                  StoryAvatar(
                      username: user.username,
                      unknown: user.unknown,
                      size: 32,
                      online: user.unknown ? null : user.online),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            user.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: displayStyle(16),
                          ),
                        ),
                        if (!user.unknown) ...[
                          const SizedBox(width: 6),
                          _UserTitleBadge(
                              username: user.username, fontSize: 9.5),
                        ],
                      ],
                    ),
                  ),
                ]),
              ),
            ),
          )
        else
          Expanded(
            child: Text(
              inProfile
                  ? (prof.toLowerCase() == svc.me.toLowerCase()
                      ? 'My Profile'
                      : prof)
                  : (_inviting ? 'Invite friends' : 'Friends & Chat'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: displayStyle(inProfile || _inviting ? 16 : (tight ? 15 : 19)),
            ),
          ),
        ValueListenableBuilder<bool>(
          valueListenable: svc.pinned,
          builder: (_, pinned, __) => _Icon(
            pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
            () => svc.pinned.value = !svc.pinned.value,
            active: pinned,
            size: 19,
          ),
        ),
        _Icon(Icons.close_rounded, () {
          svc.pinned.value = false;
          svc.panelOpen.value = false;
        }),
      ]),
    );
  }

  Widget _hostCard() {
    final s = svc.mySession;
    if (s == null) return const SizedBox.shrink();
    return Container(
      margin: EdgeInsets.fromLTRB(_tight(context) ? 10 : 14,
          _tight(context) ? 3 : 6, _tight(context) ? 10 : 14,
          _tight(context) ? 2 : 4),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(18),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _accent.withAlpha(110)),
      ),
      child: Row(children: [
        SizedBox(
            width: 38, height: 57, child: PosterArt(item: s.item, radius: 8)),
        const SizedBox(width: 10),
        Expanded(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
                s.viewers > 1
                    ? '${s.viewers - 1} watching with you'
                    : 'You are watching',
                style: bodyStyle(11,
                    color: Colors.white54, weight: FontWeight.w700)),
            Text(s.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: bodyStyle(13, weight: FontWeight.w800, height: 1.2)),
            const SizedBox(height: 5),
            _StatusChip(svc.visibility, small: true),
          ]),
        ),
        const SizedBox(width: 8),
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (svc.visibility.canInvite)
              _SBtn('Invite', () => setState(() => _inviting = true),
                  filled: true),
            if (s.viewers > 1) ...[
              if (svc.visibility.canInvite) const SizedBox(height: 6),
              _SBtn('Sync now', svc.syncNow),
            ],
          ],
        ),
      ]),
    );
  }

  Widget _controlsCard() {
    final s = svc.mySession;
    if (s == null || s.viewers < 2) return const SizedBox.shrink();
    return Container(
      margin: EdgeInsets.fromLTRB(_tight(context) ? 10 : 14,
          _tight(context) ? 3 : 6, _tight(context) ? 10 : 14,
          _tight(context) ? 2 : 4),
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(18),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white.withAlpha(40)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text('Viewer controls',
                style: bodyStyle(12.5, weight: FontWeight.w800)),
          ),
          _SBtn(
            s.lockAll ? 'Unlock everyone' : 'Lock everyone',
            () => svc.setControls(allowed: s.lockAll),
            filled: !s.lockAll,
          ),
        ]),
        for (final m in s.members)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => svc.openProfile(m.username),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: Text(m.username,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(13, weight: FontWeight.w700)),
                  ),
                ),
              ),
              _SBtn(
                m.canControl ? 'Controls on' : 'Controls off',
                () => svc.setControls(user: m.username, allowed: !m.canControl),
                filled: !m.canControl,
                danger: !m.canControl,
              ),
            ]),
          ),
      ]),
    );
  }

  Widget _followCard() {
    final id = svc.followId;
    if (id == null) return const SizedBox.shrink();
    final s = svc.sessions[id];
    return Container(
      margin: EdgeInsets.fromLTRB(_tight(context) ? 10 : 14,
          _tight(context) ? 3 : 6, _tight(context) ? 10 : 14,
          _tight(context) ? 2 : 4),
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(18),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white.withAlpha(40)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.sync_rounded, size: 20, color: _accent),
          const SizedBox(width: 10),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: (s != null && !s.hostUnknown)
                  ? () => svc.openProfile(s.host)
                  : null,
              child: MouseRegion(
                cursor: (s != null && !s.hostUnknown)
                    ? SystemMouseCursors.click
                    : MouseCursor.defer,
                child: Text(
                    'Watching together with ${s?.hostName ?? 'a friend'}',
                    style: bodyStyle(12.5, weight: FontWeight.w700)),
              ),
            ),
          ),
        ]),
        if (s != null && !s.canControl)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 30),
            child: Text('The host turned off your controls.',
                style: bodyStyle(11.5, color: Colors.white54)),
          ),
        const SizedBox(height: 10),
        Row(children: [
          _SBtn('Sync now', svc.syncNow, filled: true),
          const SizedBox(width: 8),
          _SBtn('Stop syncing', svc.stopFollowing),
        ]),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final chat = svc.currentChat;
        final prof = svc.profileUser;
        final browsing = chat == null && prof == null && !_inviting;

        final Widget page;
        if (prof != null) {
          page = ProfilePanelView(
            key: ValueKey('prof-$prof'),
            username: prof,
            isOwnProfile: prof.toLowerCase() == svc.me.toLowerCase(),
          );
        } else if (chat != null) {
          page = _ChatPage(key: ValueKey('chat-$chat'), user: chat);
        } else if (_inviting) {
          page = _InvitePage(onDone: () => setState(() => _inviting = false));
        } else {
          switch (_tab) {
            case _Tab.chats:
              page = const _ChatsPage();
            case _Tab.friends:
              page = const _FriendsPage();
            case _Tab.status:
              page = const _StatusPage();
            case _Tab.profile:
              page = ProfilePanelView(
                key: ValueKey('my-prof-${svc.me}'),
                username: svc.me,
                isOwnProfile: true,
              );
          }
        }

        return Column(children: [
          _header(chat, prof),
          if (browsing) ...[
            _hostCard(),
            _controlsCard(),
            _followCard(),
            Padding(
              padding: EdgeInsets.fromLTRB(
                  _tight(context) ? 10 : 14,
                  _tight(context) ? 2 : 8,
                  _tight(context) ? 10 : 14,
                  _tight(context) ? 2 : 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _GlassTabs<_Tab>(
                  options: const {
                    _Tab.chats: 'Chats',
                    _Tab.friends: 'Friends',
                    _Tab.status: 'Status',
                    _Tab.profile: 'Profile',
                  },
                  value: _tab,
                  onChanged: (t) => setState(() => _tab = t),
                ),
              ),
            ),
          ],
          Expanded(child: page),
          if (!svc.connected)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 6),
              color: Colors.black.withAlpha(90),
              child: Text('Reconnecting...',
                  textAlign: TextAlign.center,
                  style: bodyStyle(11.5, color: Colors.white54)),
            ),
        ]);
      },
    );
  }
}

class _ChatsPage extends StatelessWidget {
  const _ChatsPage();

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final list = svc.conversations;
        if (list.isEmpty) {
          return const _Empty(
              'No chats yet.\nOpen Friends and tap a friend to start one.');
        }
        return ListView.builder(
          padding: EdgeInsets.fromLTRB(
              8, _tight(context) ? 2 : 6, 8, _tight(context) ? 6 : 10),
          itemCount: list.length,
          itemBuilder: (_, i) => _ChatRow(preview: list[i]),
        );
      },
    );
  }
}

class _ChatRow extends StatefulWidget {
  const _ChatRow({required this.preview});
  final ChatPreview preview;

  @override
  State<_ChatRow> createState() => _ChatRowState();
}

class _ChatRowState extends State<_ChatRow>
    with SingleTickerProviderStateMixin {
  static const double _revealW = 148;
  bool _hover = false;
  double _dragX = 0;
  late final AnimationController _slideC = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );

  @override
  void dispose() {
    _slideC.dispose();
    super.dispose();
  }

  void _animateTo(double target) {
    final anim = Tween<double>(begin: _dragX, end: target).animate(
      CurvedAnimation(parent: _slideC, curve: Curves.easeOutCubic),
    );
    void tick() {
      if (mounted) setState(() => _dragX = anim.value);
    }

    anim.addListener(tick);
    _slideC.forward(from: 0).whenComplete(() => anim.removeListener(tick));
  }

  void _onPanUpdate(DragUpdateDetails d) {
    if (_slideC.isAnimating) _slideC.stop();
    setState(() => _dragX = (_dragX + d.delta.dx).clamp(-_revealW, 0.0));
  }

  void _onPanEnd(DragEndDetails d) {
    final vx = d.velocity.pixelsPerSecond.dx;
    final open = vx < -250 || (vx <= 250 && _dragX < -_revealW * 0.45);
    _animateTo(open ? -_revealW : 0.0);
  }

  Widget _actionPill(
      IconData icon, String label, Color color, VoidCallback onTap) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () {
          _animateTo(0);
          onTap();
        },
        child: Container(
          width: 68,
          height: _tight(context) ? 42 : 54,
          decoration: BoxDecoration(
            color: color.withAlpha(210),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withAlpha(55)),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: Colors.white),
              const SizedBox(height: 2),
              Text(label, style: bodyStyle(10.5, weight: FontWeight.w800)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    final c = widget.preview;
    final muted = svc.isMuted(c.user.username);
    final revealed = (-_dragX / _revealW).clamp(0.0, 1.0);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: _tight(context) ? 1 : 2),
      child: Stack(
        alignment: Alignment.centerRight,
        children: [
          if (revealed > 0.02)
            Opacity(
              opacity: revealed,
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _actionPill(
                      muted
                          ? Icons.notifications_active_rounded
                          : Icons.notifications_off_rounded,
                      muted ? 'Unmute' : 'Mute',
                      const Color(0xFF7C3AED),
                      () => muted
                          ? svc.unmuteChat(c.user.username)
                          : svc.mutePromptUser.value = c.user.username,
                    ),
                    const SizedBox(width: 6),
                    _actionPill(
                      Icons.delete_outline_rounded,
                      'Delete',
                      Colors.redAccent,
                      () => svc.deletePromptUser.value = c.user.username,
                    ),
                  ],
                ),
              ),
            ),
          Transform.translate(
            offset: Offset(_dragX, 0),
            child: _ChatRowTile(
              preview: c,
              muted: muted,
              hover: _hover,
              swiped: _dragX < -2,
              onHover: (v) => setState(() => _hover = v),
              onDragUpdate: _onPanUpdate,
              onDragEnd: _onPanEnd,
              onTap: () =>
                  _dragX < -8 ? _animateTo(0) : svc.openChat(c.user.username),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChatRowTile extends StatelessWidget {
  const _ChatRowTile({
    required this.preview,
    required this.muted,
    required this.hover,
    required this.swiped,
    required this.onHover,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onTap,
  });

  final ChatPreview preview;
  final bool muted;
  final bool hover;
  final bool swiped;
  final ValueChanged<bool> onHover;
  final GestureDragUpdateCallback onDragUpdate;
  final GestureDragEndCallback onDragEnd;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = preview;
    final tight = _tight(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: onDragUpdate,
        onHorizontalDragEnd: onDragEnd,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: EdgeInsets.symmetric(horizontal: 10, vertical: tight ? 5 : 9),
          decoration: BoxDecoration(
            color: Colors.white.withAlpha(swiped ? 22 : (hover ? 26 : 0)),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(children: [
            StoryAvatar(
              username: c.user.username,
              unknown: c.user.unknown,
              size: tight ? 34 : 44,
              online: c.user.unknown ? null : c.user.online,
              onTap: c.user.unknown
                  ? null
                  : () => SocialService.instance.openProfile(c.user.username),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Flexible(
                        child: Text(c.user.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(tight ? 13 : 14,
                                weight: FontWeight.w800)),
                      ),
                      if (!c.user.unknown) ...[
                        const SizedBox(width: 6),
                        _UserTitleBadge(username: c.user.username, fontSize: 9),
                      ],
                      if (muted) ...[
                        const SizedBox(width: 6),
                        const Icon(Icons.notifications_off_rounded,
                            size: 14, color: Colors.white38),
                      ],
                    ]),
                    const SizedBox(height: 2),
                    Builder(builder: (_) {
                      final typing =
                          SocialService.instance.isPeerTyping(c.user.username);
                      if (typing) {
                        return Text(
                          'typing...',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: bodyStyle(12.5,
                              color: _accent, weight: FontWeight.w700),
                        );
                      }
                      return Row(children: [
                        if (c.last != null && c.last!.mine) ...[
                          _ReceiptTicks(msg: c.last!),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Text(c.last?.preview ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(tight ? 11.5 : 12.5,
                                  color: c.unread > 0
                                      ? Colors.white
                                      : Colors.white54,
                                  weight: c.unread > 0
                                      ? FontWeight.w700
                                      : FontWeight.w500)),
                        ),
                      ]);
                    }),
                  ]),
            ),
            if (c.unread > 0)
              Container(
                constraints: const BoxConstraints(minWidth: 20),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                    color: muted ? Colors.white24 : _accent,
                    borderRadius: BorderRadius.circular(10)),
                child: Text('${c.unread}',
                    textAlign: TextAlign.center,
                    style: bodyStyle(11, weight: FontWeight.w800)),
              ),
          ]),
        ),
      ),
    );
  }
}

class _FriendsPage extends StatefulWidget {
  const _FriendsPage();

  @override
  State<_FriendsPage> createState() => _FriendsPageState();
}

class _FriendsPageState extends State<_FriendsPage> {
  final svc = SocialService.instance;
  final _q = TextEditingController();
  Timer? _deb;
  List<SocialHit>? _hits;
  String? _msg;
  String? _open;

  @override
  void dispose() {
    _deb?.cancel();
    _q.dispose();
    super.dispose();
  }

  Future<void> _runSearch() async {
    final t = _q.text.trim();
    if (t.isEmpty) {
      if (mounted) setState(() => _hits = null);
      return;
    }
    final r = await svc.search(t);
    final exact = r
        .where((h) => h.username.trim().toLowerCase() == t.toLowerCase())
        .toList();
    if (mounted && _q.text.trim() == t) setState(() => _hits = exact);
  }

  void _onQ(String v) {
    _deb?.cancel();
    if (v.trim().isEmpty) {
      setState(() => _hits = null);
      return;
    }
    _deb = Timer(const Duration(milliseconds: 350), _runSearch);
  }

  Future<void> _do(Future<String?> job, {String? ok}) async {
    final err = await job;
    if (!mounted) return;
    setState(() {
      _msg = err ?? ok;
      _open = null;
    });
    if (_hits != null) unawaited(_runSearch());
  }

  Widget _row({
    required String username,
    bool unknown = false,
    bool? online,
    String? subtitle,
    required List<Widget> actions,
    VoidCallback? onTap,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: EdgeInsets.symmetric(
          horizontal: 10, vertical: _tight(context) ? 5 : 8),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(14),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(children: [
        GestureDetector(
          onTap: onTap,
          child: MouseRegion(
            cursor:
                onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
            child: StoryAvatar(
                username: username,
                unknown: unknown,
                size: _tight(context) ? 32 : 38,
                online: online),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: GestureDetector(
            onTap: onTap,
            child: MouseRegion(
              cursor:
                  onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(unknown ? 'Unknown User' : username,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(13.5, weight: FontWeight.w800)),
                        ),
                        if (!unknown) ...[
                          const SizedBox(width: 6),
                          _UserTitleBadge(username: username, fontSize: 9),
                        ],
                      ],
                    ),
                    if (subtitle != null)
                      Text(subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: bodyStyle(11.5, color: Colors.white54)),
                  ]),
            ),
          ),
        ),
        ...actions,
      ]),
    );
  }

  Widget _hitRow(SocialHit h) {
    Widget action;
    switch (h.relation) {
      case 'friend':
        action = const _SBtn('Friends', null);
      case 'outgoing':
        action = const _SBtn('Requested', null);
      case 'incoming':
        action = _SBtn('Accept', () => _do(svc.acceptFriend(h.username)),
            filled: true);
      case 'blocked':
        action = const _SBtn('Blocked', null);
      default:
        action = _SBtn(
            'Add',
            () => _do(
                svc.addFriend(
                  h.username,
                ),
                ok: 'Request sent to ${h.username}'),
            filled: true);
    }
    return _row(username: h.username, actions: [action]);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        return ListView(
          padding: EdgeInsets.fromLTRB(
              _tight(context) ? 10 : 14, _tight(context) ? 2 : 6,
              _tight(context) ? 10 : 14, 16),
          children: [
            TextField(
              controller: _q,
              onChanged: _onQ,
              style: bodyStyle(13.5),
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: Colors.white.withAlpha(20),
                hintText: 'Find a friend by username',
                hintStyle: bodyStyle(13.5, color: Colors.white38),
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
                contentPadding: const EdgeInsets.symmetric(vertical: 11),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(20),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            if (_msg != null)
              Padding(
                padding: const EdgeInsets.only(top: 8, left: 4),
                child: Text(_msg!, style: bodyStyle(12, color: Colors.white70)),
              ),
            if (_hits != null) ...[
              const _Section('Search results'),
              if (_hits!.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text('Nobody found.',
                      style: bodyStyle(12.5, color: Colors.white54)),
                ),
              for (final h in _hits!) _hitRow(h),
            ],
            if (svc.incoming.isNotEmpty) ...[
              _Section('Requests (${svc.incoming.length})'),
              for (final u in svc.incoming)
                _row(username: u, subtitle: 'wants to be friends', actions: [
                  _SBtn('Accept', () => _do(svc.acceptFriend(u)), filled: true),
                  const SizedBox(width: 6),
                  _SBtn('Decline', () => _do(svc.declineFriend(u))),
                ]),
            ],
            _Section('Friends (${svc.friends.length})'),
            if (svc.friends.isEmpty)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text('No friends yet. Search for a username above.',
                    style: bodyStyle(12.5, color: Colors.white54)),
              ),
            for (final f in svc.friends) ...[
              const SizedBox(height: 4),
              _row(
                username: f.username,
                unknown: f.unknown,
                online: f.unknown ? null : f.online,
                subtitle: (f.watchingId.isNotEmpty &&
                        svc.sessions[f.watchingId]?.active == true)
                    ? 'Watching now'
                    : (f.watchingLabel.isNotEmpty
                        ? 'Watching ${f.watchingLabel}'
                        : (f.online ? 'Online' : 'Offline')),
                onTap: f.unknown ? null : () => svc.openProfile(f.username),
                actions: [
                  _Icon(Icons.chat_bubble_outline_rounded,
                      () => svc.openChat(f.username),
                      size: 19),
                  _Icon(
                      Icons.more_horiz_rounded,
                      () => setState(() =>
                          _open = _open == f.username ? null : f.username),
                      active: _open == f.username),
                ],
              ),
              if (f.watchingId.isNotEmpty &&
                  svc.sessions[f.watchingId]?.active == true)
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 14),
                  child: _WatchCard(
                    sessionId: f.watchingId,
                    info: _WatchInfo.fromSession(svc.sessions[f.watchingId]!),
                    header: '${f.username} is watching',
                    canJoin: f.watchingJoinable,
                  ),
                ),
              if (_open == f.username)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 10),
                  child: Row(children: [
                    _SBtn(
                        'Remove friend',
                        () => _do(svc.removeFriend(f.username),
                            ok: 'Removed ${f.username}')),
                    const SizedBox(width: 8),
                    _SBtn(
                        'Block',
                        () => _do(svc.blockUser(f.username),
                            ok: 'Blocked ${f.username}'),
                        danger: true),
                  ]),
                ),
            ],
            if (svc.outgoing.isNotEmpty) ...[
              const _Section('Sent requests'),
              for (final u in svc.outgoing)
                _row(username: u, actions: [
                  _SBtn('Cancel', () => _do(svc.cancelRequest(u)))
                ]),
            ],
            if (svc.blocked.isNotEmpty) ...[
              const _Section('Blocked'),
              for (final u in svc.blocked)
                _row(
                    username: u,
                    actions: [_SBtn('Unblock', () => _do(svc.unblockUser(u)))]),
            ],
          ],
        );
      },
    );
  }
}

class _StatusPage extends StatelessWidget {
  const _StatusPage();

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
            child: Text('Who can see and join what you watch',
                style: bodyStyle(12.5, color: Colors.white60)),
          ),
          for (final v in WatchVisibility.values)
            GestureDetector(
              onTap: () => svc.setVisibility(v),
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: svc.visibility == v
                        ? _accent.withAlpha(46)
                        : Colors.white.withAlpha(14),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: svc.visibility == v
                          ? _accent
                          : Colors.white.withAlpha(24),
                      width: svc.visibility == v ? 1.6 : 1,
                    ),
                  ),
                  child: Row(children: [
                    Icon(v.icon,
                        size: 22,
                        color: svc.visibility == v ? _accent : Colors.white70),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(v.label,
                                style: bodyStyle(14, weight: FontWeight.w800)),
                            const SizedBox(height: 2),
                            Text(v.blurb,
                                style: bodyStyle(12,
                                    color: Colors.white60, height: 1.3)),
                          ]),
                    ),
                    if (svc.visibility == v)
                      const Icon(Icons.check_circle_rounded,
                          size: 20, color: _accent),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _InvitePage extends StatefulWidget {
  const _InvitePage({required this.onDone});
  final VoidCallback onDone;

  @override
  State<_InvitePage> createState() => _InvitePageState();
}

class _InvitePageState extends State<_InvitePage> {
  final svc = SocialService.instance;
  final Set<String> _sent = {};
  String? _error;

  @override
  Widget build(BuildContext context) {
    final list = [
      for (final f in svc.friends)
        if (!f.unknown) f
    ];
    if (svc.mySession == null) {
      return const _Empty('Start watching something to invite friends.');
    }
    if (list.isEmpty) return const _Empty('Add some friends first.');
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 16),
      children: [
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_error!, style: bodyStyle(12, color: Colors.redAccent)),
          ),
        for (final f in list)
          Container(
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(14),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(children: [
              SocialAvatar(username: f.username, size: 38, online: f.online),
              const SizedBox(width: 10),
              Expanded(
                child: Text(f.username,
                    style: bodyStyle(13.5, weight: FontWeight.w800)),
              ),
              _sent.contains(f.username)
                  ? const _SBtn('Sent', null)
                  : _SBtn('Invite', () async {
                      final err = await svc.inviteFriend(f.username);
                      if (!mounted) return;
                      setState(() {
                        if (err == null) {
                          _sent.add(f.username);
                          _error = null;
                        } else {
                          _error = err;
                        }
                      });
                    }, filled: true),
            ]),
          ),
      ],
    );
  }
}

// ============================================================ notifications

class _NoteContent extends StatefulWidget {
  const _NoteContent({required this.note, required this.timer});
  final SocialNote note;
  final AnimationController timer;

  @override
  State<_NoteContent> createState() => _NoteContentState();
}

class _NoteContentState extends State<_NoteContent> {
  final TextEditingController _ctl = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _sending = false;
  SocialNote get note => widget.note;
  AnimationController get timer => widget.timer;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (_focus.hasFocus) {
        timer.stop();
      } else if (mounted && timer.status != AnimationStatus.completed) {
        timer.forward();
      }
    });
  }

  @override
  void didUpdateWidget(covariant _NoteContent old) {
    super.didUpdateWidget(old);
    if (old.note != widget.note) {
      _ctl.clear();
      _sending = false;
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _sendReply() async {
    final text = _ctl.text.trim();
    if (text.isEmpty || _sending) return;
    final svc = SocialService.instance;
    final to = note.host.username;
    setState(() => _sending = true);
    final err = await svc.sendMessage(to, text: text);
    if (!mounted) return;
    if (err == null) {
      svc.markRead(to);
      svc.dismissNote(note);
      svc.toast('Reply sent to ${note.host.name}');
    } else {
      setState(() => _sending = false);
      svc.toast(err);
    }
  }

  List<TextSpan> _message() {
    final dim = bodyStyle(13, color: Colors.white70);
    final bold = bodyStyle(13, weight: FontWeight.w800);
    switch (note.kind) {
      case NoteKind.watch:
        return [
          TextSpan(text: 'Started Watching ', style: dim),
          TextSpan(text: note.label, style: bold),
        ];
      case NoteKind.invite:
        return [
          TextSpan(text: 'Invited you to watch ', style: dim),
          TextSpan(text: note.label, style: bold),
        ];
      case NoteKind.friendRequest:
        return [TextSpan(text: 'Sent you a friend request', style: bold)];
      case NoteKind.friendAccepted:
        return [TextSpan(text: 'Accepted your friend request', style: bold)];
      case NoteKind.message:
        return [
          TextSpan(text: 'Sent: ', style: dim),
          TextSpan(text: note.label, style: bold),
        ];
      case NoteKind.downloading:
        return [
          TextSpan(text: 'Downloading Now: ', style: dim),
          TextSpan(text: note.label, style: bold),
        ];
      case NoteKind.download:
        return [
          TextSpan(text: 'Ready to watch offline: ', style: dim),
          TextSpan(text: note.label, style: bold),
        ];
    }
  }

  List<Widget> _buttons(SocialService svc) {
    void openChat() {
      svc.dismissNote(note);
      svc.panelOpen.value = true;
      unawaited(svc.openChat(note.host.username));
    }

    switch (note.kind) {
      case NoteKind.watch:
        final canDirectJoin = note.visibility == WatchVisibility.friends ||
            note.visibility == WatchVisibility.public;
        return [
          _SBtn(canDirectJoin ? 'Not now' : 'Dismiss',
              () => svc.dismissNote(note)),
          if (canDirectJoin) ...[
            const SizedBox(width: 8),
            _SBtn('Join', () {
              svc.dismissNote(note);
              svc.joinSession(note.sessionId);
            }, filled: true),
          ],
        ];
      case NoteKind.invite:
        return [
          _SBtn('Not now', () => svc.dismissNote(note)),
          const SizedBox(width: 8),
          _SBtn('Join', () {
            svc.dismissNote(note);
            svc.joinSession(note.sessionId);
          }, filled: true),
        ];
      case NoteKind.friendRequest:
        return [
          _SBtn('Not now', () => svc.dismissNote(note)),
          const SizedBox(width: 8),
          _SBtn('Accept', () {
            svc.dismissNote(note);
            svc.acceptFriend(note.host.username);
          }, filled: true),
        ];
      case NoteKind.friendAccepted:
        return [
          _SBtn('Dismiss', () => svc.dismissNote(note)),
          const SizedBox(width: 8),
          _SBtn('Message', openChat, filled: true),
        ];
      case NoteKind.message:
        return [
          Expanded(
            child: SizedBox(
              height: 34,
              child: TextField(
                controller: _ctl,
                focusNode: _focus,
                enabled: !_sending,
                onSubmitted: (_) => _sendReply(),
                style: bodyStyle(12.5),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: Colors.white.withAlpha(24),
                  hintText: 'Type a reply...',
                  hintStyle: bodyStyle(12.5, color: Colors.white38),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: Colors.white.withAlpha(45)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: _accent, width: 1.3),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          _SBtn(_sending ? '...' : 'Reply', _sending ? null : _sendReply,
              filled: true),
          const SizedBox(width: 4),
          _Icon(Icons.close_rounded, () => svc.dismissNote(note), size: 18),
        ];
      case NoteKind.downloading:
        return [
          _SBtn('Dismiss', () => svc.dismissNote(note)),
        ];
      case NoteKind.download:
        final t = note.downloadTask;
        return [
          _SBtn('Dismiss', () => svc.dismissNote(note)),
          if (t != null && t.localPath != null) ...[
            const SizedBox(width: 8),
            _SBtn('Play now', () {
              svc.dismissNote(note);
              final nav = appNavigatorKey.currentState;
              if (nav != null) {
                final item = MediaItem.make(
                  category: t.category,
                  path: t.itemPath,
                  type: t.isTv ? MediaType.tv : MediaType.movie,
                );
                nav.push(MaterialPageRoute<void>(
                  builder: (_) => PlayerScreen(
                    item: item,
                    localFile: t.localPath,
                    progressPath: t.path,
                    localTitle: t.isTv ? '${t.title}  ${t.subtitle}' : t.title,
                  ),
                ));
              }
            }, filled: true),
          ],
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    return Stack(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (note.kind != NoteKind.download &&
                note.kind != NoteKind.downloading) ...[
              SocialAvatar(
                username: note.host.username,
                unknown: note.host.unknown,
                size: 60,
                rounded: note.kind != NoteKind.message,
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(
                        child: Text(
                            note.kind == NoteKind.download
                                ? 'Download Complete'
                                : note.kind == NoteKind.downloading
                                    ? 'Downloading'
                                    : note.host.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(13.5, weight: FontWeight.w800)),
                      ),
                      if (note.isWatch)
                        _StatusChip(note.visibility, small: true),
                    ]),
                    const SizedBox(height: 4),
                    Text.rich(
                      TextSpan(children: _message()),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ]),
            ),
          ]),
          const Spacer(),
          Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: _buttons(svc)),
        ]),
      ),
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: AnimatedBuilder(
          animation: timer,
          builder: (_, __) => LinearProgressIndicator(
            value: (1 - timer.value).clamp(0.0, 1.0),
            minHeight: 4,
            color: _accent,
            backgroundColor: Colors.transparent,
          ),
        ),
      ),
    ]);
  }
}

class _NoteLayer extends StatefulWidget {
  const _NoteLayer();

  @override
  State<_NoteLayer> createState() => _NoteLayerState();
}

class _NoteLayerState extends State<_NoteLayer>
    with SingleTickerProviderStateMixin {
  static const Duration _life = Duration(seconds: 9);
  final svc = SocialService.instance;
  late final AnimationController _timer =
      AnimationController(vsync: this, duration: _life);
  SocialNote? _current;
  bool _visible = false;
  bool _hiding = false;

  @override
  void initState() {
    super.initState();
    svc.addListener(_sync);
    _timer.addStatusListener((s) {
      if (s == AnimationStatus.completed && _current != null) {
        svc.dismissNote(_current!);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    svc.removeListener(_sync);
    _timer.dispose();
    super.dispose();
  }

  void _sync() {
    if (!mounted || _hiding) return;
    final cur = _current;
    if (cur != null && !svc.notes.contains(cur)) {
      _hiding = true;
      _timer.stop();
      setState(() => _visible = false);
      Timer(const Duration(milliseconds: 800), () {
        if (!mounted) return;
        setState(() {
          _current = null;
          _hiding = false;
        });
        _sync();
      });
      return;
    }
    if (cur == null && svc.notes.isNotEmpty) {
      setState(() {
        _current = svc.notes.first;
        _visible = true;
      });
      _timer.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final note = _current;
    if (note == null) return const SizedBox.shrink();

    return ListenableBuilder(
      listenable: Listenable.merge([PlayerHub.instance, svc.panelOpen]),
      builder: (context, _) {
        final hub = PlayerHub.instance;
        final screenW = MediaQuery.of(context).size.width;
        final isPhone = screenW < 780;
        final top = (hub.isPlayerOpen && hub.hasMedia) ||
            svc.panelOpen.value ||
            isPhone;
        final bubbleW = isPhone ? (screenW - 24).clamp(280.0, 470.0) : 470.0;
        final content = _NoteContent(note: note, timer: _timer);

        return Stack(children: [
          // already watching, panel open, or phone web: drops in from the glass on top
          Positioned.fill(
            child: DropBubble(
              visible: _visible && top,
              width: bubbleW,
              height: 152,
              ball: 64,
              radius: 28,
              gap: 18,
              child: Material(type: MaterialType.transparency, child: content),
            ),
          ),
          // browsing: swipes in from the right
          AnimatedPositioned(
            duration: const Duration(milliseconds: 520),
            curve: Curves.easeOutCubic,
            top: 76,
            right: (_visible && !top) ? 16 : -440,
            width: 400,
            height: 152,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(26),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  decoration: BoxDecoration(
                    color: _panelBase.withAlpha(170),
                    gradient: _glass,
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(
                        color: Colors.white.withAlpha(90), width: 1.3),
                  ),
                  child:
                      Material(type: MaterialType.transparency, child: content),
                ),
              ),
            ),
          ),
        ]);
      },
    );
  }
}

// ============================================================= the overlay

class SocialOverlay extends StatefulWidget {
  const SocialOverlay({super.key});

  @override
  State<SocialOverlay> createState() => _SocialOverlayState();
}

class _SocialOverlayState extends State<SocialOverlay> {
  late final OverlayEntry _entry =
      OverlayEntry(builder: (_) => const _SocialLayer());

  @override
  void dispose() {
    _entry.remove();
    _entry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    return DropTarget(
      onDragEntered: (d) => svc.onProfileDragUpdate?.call(d.globalPosition),
      onDragUpdated: (d) => svc.onProfileDragUpdate?.call(d.globalPosition),
      onDragExited: (_) => svc.onProfileDragExit?.call(),
      onDragDone: (d) async {
        final fn = svc.onProfileFileDrop;
        if (fn != null) {
          await fn([for (final f in d.files) f.path], d.globalPosition);
        }
      },
      child: Overlay(initialEntries: [_entry]),
    );
  }
}

class _SocialLayer extends StatefulWidget {
  const _SocialLayer();

  @override
  State<_SocialLayer> createState() => _SocialLayerState();
}

class _SocialLayerState extends State<_SocialLayer>
    with TickerProviderStateMixin {
  final svc = SocialService.instance;
  late final Listenable _gate = Listenable.merge([
    Api.instance,
    SessionGate.signedOut,
    SessionGate.switching,
    PlayerHub.instance,
  ]);
  late final AnimationController _panelC = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
    reverseDuration: const Duration(milliseconds: 260),
  );
  late final Animation<double> _slide = CurvedAnimation(
    parent: _panelC,
    curve: Curves.easeOutBack,
    reverseCurve: Curves.easeInCubic,
  );

  Timer? _closeT;
  Timer? _hideT;
  bool _edge = false;
  bool _icon = false;
  bool _panel = false;
  bool _showIcon = false;
  bool _active = false;

  @override
  void initState() {
    super.initState();
    _gate.addListener(_syncAuth);
    svc.panelOpen.addListener(_onPanelOpen);
    svc.pinned.addListener(_maybeClose);
    svc.composerFocused.addListener(_maybeClose);
    svc.holdOpen.addListener(_maybeClose);
    svc.viewing.addListener(_rebuild);
    svc.viewingVideo.addListener(_rebuild);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncAuth());
  }

  @override
  void dispose() {
    _gate.removeListener(_syncAuth);
    svc.panelOpen.removeListener(_onPanelOpen);
    svc.pinned.removeListener(_maybeClose);
    svc.composerFocused.removeListener(_maybeClose);
    svc.holdOpen.removeListener(_maybeClose);
    svc.viewing.removeListener(_rebuild);
    svc.viewingVideo.removeListener(_rebuild);
    _closeT?.cancel();
    _hideT?.cancel();
    _panelC.dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  bool _reconnectingInPlayer = false;

  void _syncAuth() {
    final loggedIn = !SessionGate.signedOut.value &&
        !SessionGate.switching.value &&
        Api.instance.username.isNotEmpty;
    final online = Api.instance.connected && Api.instance.serverAvailable;
    final inPlayer =
        PlayerHub.instance.isPlayerOpen && PlayerHub.instance.hasMedia;
    final reconPlayer = loggedIn && !online && inPlayer;
    final on = (loggedIn && online) || reconPlayer;

    if (loggedIn && online) {
      svc.start();
    } else if (!reconPlayer) {
      svc.stop();
    }
    if (on != _active || reconPlayer != _reconnectingInPlayer) {
      if (mounted) {
        setState(() {
          _active = on;
          _reconnectingInPlayer = reconPlayer;
        });
      }
    }
  }

  void _onPanelOpen() {
    if (svc.panelOpen.value) {
      _panelC.forward();
    } else {
      _panelC.reverse();
    }
    if (mounted) setState(() {});
  }

  // ---- hover logic: edge reveals the icon, icon opens the panel -----------

  void _revealIcon() {
    _hideT?.cancel();
    if (!_showIcon) setState(() => _showIcon = true);
  }

  void _scheduleHide() {
    _hideT?.cancel();
    _hideT = Timer(const Duration(milliseconds: 700), () {
      if (mounted && !_edge && !_icon) setState(() => _showIcon = false);
    });
  }

  void _scheduleClose() {
    _closeT?.cancel();
    _closeT = Timer(const Duration(milliseconds: 500), _maybeClose);
  }

  void _maybeClose() {
    if (!mounted || !svc.panelOpen.value) return;
    if (_panel || _icon || svc.pinned.value) return;
    if (svc.holdOpen.value) return; // the file picker is open
    if (svc.composerFocused.value ||
        svc.viewing.value != null ||
        svc.viewingVideo.value != null ||
        clipViewerOpen.value) {
      return;
    }
    if (svc.mutePromptUser.value != null ||
        svc.deletePromptUser.value != null ||
        svc.forwardMsg.value != null) {
      return;
    }
    svc.panelOpen.value = false;
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return const SizedBox.shrink();
    return ValueListenableBuilder<bool>(
      valueListenable: sceneZoomOpen,
      builder: (context, zoomed, _) => ValueListenableBuilder<bool>(
          valueListenable: miniPlayerHovering,
          builder: (context, overMini, _) {
            final open = svc.panelOpen.value;
            final blocked = zoomed || overMini;
            final iconShown =
                (_showIcon || _reconnectingInPlayer) && !open && !blocked;
            final viewing = svc.viewing.value;

            return Material(
              type: MaterialType.transparency,
              child: Stack(children: [
                // invisible strip on the right edge (desktop / wide screens only)
                if (!blocked && MediaQuery.of(context).size.width >= 780)
                  Positioned(
                    right: 0,
                    top: 96,
                    bottom: 0,
                    width: 90,
                    child: MouseRegion(
                      opaque: false,
                      onEnter: (_) {
                        _edge = true;
                        _revealIcon();
                      },
                      onExit: (_) {
                        _edge = false;
                        _scheduleHide();
                      },
                    ),
                  ),

                // the round icon (shifts above/below miniplayer if docked on the right)
                Builder(builder: (context) {
                  final screen = MediaQuery.of(context).size;
                  double topPos = (screen.height - 58) / 2;
                  if (miniPlayerActive) {
                    final mini = miniPlayerCardRect(context);
                    if (mini.right > screen.width - 140) {
                      final miniCenterY = mini.top + mini.height / 2;
                      if (miniCenterY > screen.height / 2) {
                        topPos = math.max(96.0, mini.top - 74);
                      } else {
                        topPos = math.min(screen.height - 74, mini.bottom + 16);
                      }
                    }
                  }
                  return AnimatedPositioned(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    right: 14,
                    top: topPos,
                    child: Padding(
                      padding: EdgeInsets.zero,
                      child: IgnorePointer(
                        ignoring: !iconShown,
                        child: AnimatedSlide(
                          offset:
                              iconShown ? Offset.zero : const Offset(1.8, 0),
                          duration: const Duration(milliseconds: 280),
                          curve: Curves.easeOutBack,
                          child: AnimatedOpacity(
                            opacity: iconShown ? 1 : 0,
                            duration: const Duration(milliseconds: 180),
                            child: MouseRegion(
                              onEnter: (_) {
                                _icon = true;
                                _revealIcon();
                                _closeT?.cancel();
                                svc.panelOpen.value = true;
                              },
                              onExit: (_) {
                                _icon = false;
                                _scheduleHide();
                                _scheduleClose();
                              },
                              child: ListenableBuilder(
                                listenable: PlayerHub.instance,
                                builder: (context, _) {
                                  final hub = PlayerHub.instance;
                                  final inPlayer =
                                      hub.isPlayerOpen && hub.hasMedia;
                                  if (inPlayer) {
                                    return GlassCircle(
                                      size: 58,
                                      onTap: () => svc.panelOpen.value = true,
                                      child: _reconnectingInPlayer
                                          ? const SizedBox(
                                              width: 24,
                                              height: 24,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2.5,
                                                color: Colors.white,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.chevron_left_rounded,
                                              size: 36,
                                              color: Colors.white),
                                    );
                                  }
                                  return MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    child: GestureDetector(
                                      onTap: () => svc.panelOpen.value = true,
                                      child: ClipOval(
                                        child: BackdropFilter(
                                          filter: ui.ImageFilter.blur(
                                              sigmaX: _panelBlur,
                                              sigmaY: _panelBlur),
                                          child: Container(
                                            width: 58,
                                            height: 58,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: _panelBase.withAlpha(215),
                                              border: Border.all(
                                                color: _accent.withAlpha(80),
                                                width: 1.2,
                                              ),
                                            ),
                                            child: const Center(
                                              child: Icon(
                                                  Icons.chevron_left_rounded,
                                                  size: 36,
                                                  color: Colors.white),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }),

                // bottom-right floating chat bubble for mobile (portrait & landscape), always hidden in player
                if ((!PlatformEnv.isDesktop ||
                        MediaQuery.of(context).size.shortestSide < 600) &&
                    !open &&
                    !blocked &&
                    !PlayerHub.instance.isPlayerOpen)
                  Positioned(
                    right: 18,
                    bottom: MediaQuery.of(context).padding.bottom + 18,
                    child: ListenableBuilder(
                      listenable: svc,
                      builder: (context, _) {
                        final unread = svc.conversations
                                .fold<int>(0, (s, c) => s + c.unread) +
                            svc.incoming.length;
                        return MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            onTap: () {
                              svc.pinned.value = true;
                              svc.panelOpen.value = true;
                            },
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                ClipOval(
                                  child: BackdropFilter(
                                    filter: ui.ImageFilter.blur(
                                        sigmaX: _panelBlur, sigmaY: _panelBlur),
                                    child: Container(
                                      width: 56,
                                      height: 56,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: _panelBase.withAlpha(220),
                                        gradient: _glass,
                                        border: Border.all(
                                          color: unread > 0
                                              ? _accent
                                              : _accent.withAlpha(110),
                                          width: 1.4,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withAlpha(130),
                                            blurRadius: 16,
                                            offset: const Offset(0, 6),
                                          ),
                                          BoxShadow(
                                            color: _accent.withAlpha(55),
                                            blurRadius: 18,
                                          ),
                                        ],
                                      ),
                                      child: const Center(
                                        child: Icon(
                                          Icons.forum_rounded,
                                          size: 25,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (unread > 0)
                                  Positioned(
                                    right: -2,
                                    top: -2,
                                    child: Container(
                                      constraints:
                                          const BoxConstraints(minWidth: 20),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: _accent,
                                        borderRadius:
                                            BorderRadius.circular(999),
                                        border: Border.all(
                                            color: _panelBase, width: 1.5),
                                      ),
                                      child: Text(
                                        '$unread',
                                        textAlign: TextAlign.center,
                                        style: bodyStyle(10.5,
                                            weight: FontWeight.w800,
                                            color: Colors.white),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),

                // the panel
                Positioned(
                  top: MediaQuery.of(context).padding.top + (_tight(context) ? 6 : 12),
                  right: math.max(
                    MediaQuery.of(context).padding.right + 8,
                    MediaQuery.of(context).size.width < 460 ? 8.0 : 12.0,
                  ),
                  bottom: MediaQuery.of(context).padding.bottom + (_tight(context) ? 6 : 12),
                  width: math.min(
                    SocialPanel.width,
                    MediaQuery.of(context).size.width -
                        MediaQuery.of(context).padding.horizontal -
                        16,
                  ),
                  child: AnimatedBuilder(
                    animation: _panelC,
                    builder: (context, child) {
                      final v = _panelC.value;
                      if (v <= 0.001) return const SizedBox.shrink();
                      final s = _slide.value;
                      return Transform.translate(
                        offset: Offset((1 - s) * (SocialPanel.width + 40), 0),
                        child: Opacity(
                            opacity: v.clamp(0.0, 1.0).toDouble(),
                            child: child),
                      );
                    },
                    child: MouseRegion(
                      onEnter: (_) {
                        _panel = true;
                        _closeT?.cancel();
                      },
                      onExit: (_) {
                        _panel = false;
                        _scheduleClose();
                      },
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(30),
                        child: BackdropFilter(
                          filter: ui.ImageFilter.blur(
                              sigmaX: _panelBlur, sigmaY: _panelBlur),
                          // Home: the dark purple panel. Full player open: the same
                          // frosted glass as the pause / seek buttons and the episode
                          // drawer, so it blends with the rest of the player UI.
                          child: ListenableBuilder(
                            listenable: PlayerHub.instance,
                            builder: (context, child) {
                              final hub = PlayerHub.instance;
                              final inPlayer = hub.isPlayerOpen && hub.hasMedia;
                              return AnimatedContainer(
                                duration: const Duration(milliseconds: 320),
                                curve: Curves.easeOutCubic,
                                decoration: BoxDecoration(
                                  color: inPlayer
                                      ? Colors.transparent
                                      : _panelBase.withAlpha(215),
                                  gradient: inPlayer ? _glass : null,
                                  borderRadius: BorderRadius.circular(30),
                                  border: Border.all(
                                    color: inPlayer
                                        ? Colors.white.withAlpha(90)
                                        : _accent.withAlpha(80),
                                    width: inPlayer ? 1.4 : 1.2,
                                  ),
                                ),
                                child: child,
                              );
                            },
                            child: _reconnectingInPlayer
                                ? Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const SizedBox(
                                          width: 28,
                                          height: 28,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.5,
                                            color: Colors.white,
                                          ),
                                        ),
                                        const SizedBox(height: 12),
                                        Text(
                                          'Reconnecting...',
                                          style: bodyStyle(14,
                                              weight: FontWeight.w700,
                                              color: Colors.white70),
                                        ),
                                      ],
                                    ),
                                  )
                                : const _PanelBody(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                // floating multi-size emoji reactions across the player
                const Positioned.fill(child: _EmojiBurstLayer()),

                // timestamp comment bubbles: drawn above the right panel so it never hides them
                CommentBubbleLayer(hub: PlayerHub.instance),

                // notification cards
                const Positioned.fill(child: _NoteLayer()),

                // glass status toast pill (replaces bottom SnackBar)
                const Positioned.fill(child: _SocialToastLayer()),

                // mute duration modal & delete confirmation modal
                const Positioned.fill(child: _ChatActionModals()),

                // forward message modal
                const Positioned.fill(child: _ForwardMessageModal()),

                // full size video viewer
                if (svc.viewingVideo.value != null)
                  Positioned.fill(
                    child: _ChatVideoLightbox(
                      url: _mediaUrl(svc.viewingVideo.value!),
                      onClose: () => svc.viewingVideo.value = null,
                    ),
                  ),

                // full size picture viewer
                if (viewing != null)
                  Positioned.fill(
                    child: GestureDetector(
                      onTap: () => svc.viewing.value = null,
                      child: ColoredBox(
                        color: Colors.black.withAlpha(225),
                        child: Stack(children: [
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.all(40),
                              child: InteractiveViewer(
                                child: Image.network(
                                  _mediaUrl(viewing),
                                  headers: Api.instance.headers,
                                  fit: BoxFit.contain,
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            top: 20,
                            right: 20,
                            child: _Icon(Icons.close_rounded,
                                () => svc.viewing.value = null,
                                size: 26),
                          ),
                        ]),
                      ),
                    ),
                  ),
              ]),
            );
          }),
    );
  }
}

class _DateSeparator extends StatelessWidget {
  const _DateSeparator({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: _tight(context) ? 6 : 12),
      child: Row(
        children: [
          Expanded(
              child: Container(height: 1, color: Colors.white.withAlpha(24))),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 10),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
            decoration: BoxDecoration(
              color: Colors.white.withAlpha(18),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: Colors.white.withAlpha(32)),
            ),
            child: Text(
              label,
              style:
                  bodyStyle(11, weight: FontWeight.w700, color: Colors.white60),
            ),
          ),
          Expanded(
              child: Container(height: 1, color: Colors.white.withAlpha(24))),
        ],
      ),
    );
  }
}

class _EmojiBurstLayer extends StatefulWidget {
  const _EmojiBurstLayer();

  @override
  State<_EmojiBurstLayer> createState() => _EmojiBurstLayerState();
}

class _EmojiBurstLayerState extends State<_EmojiBurstLayer> {
  final svc = SocialService.instance;
  final List<_EmojiBurstRun> _runs = [];

  @override
  void initState() {
    super.initState();
    svc.emojiBurst.addListener(_onBurst);
  }

  @override
  void dispose() {
    svc.emojiBurst.removeListener(_onBurst);
    super.dispose();
  }

  void _onBurst() {
    final b = svc.emojiBurst.value;
    if (b == null) return;
    final hub = PlayerHub.instance;
    if (!(hub.isPlayerOpen && hub.hasMedia)) return;
    final rnd = math.Random();
    final particles = List.generate(10, (i) {
      return _EmojiParticle(
        xFrac: 0.14 + (i / 9.0) * 0.72 + (rnd.nextDouble() - 0.5) * 0.08,
        size: 26.0 + rnd.nextDouble() * 34.0,
        driftX: (rnd.nextDouble() - 0.5) * 95.0,
        swayAmp: 12.0 + rnd.nextDouble() * 18.0,
        swayFreq: 1.4 + rnd.nextDouble() * 1.4,
        rotAmp: (rnd.nextDouble() - 0.5) * 0.55,
        delay: i * 0.045 + rnd.nextDouble() * 0.04,
      );
    });
    setState(() {
      _runs.add(_EmojiBurstRun(id: b.serial, emoji: b.emoji, items: particles));
    });
  }

  void _removeRun(int id) {
    if (!mounted) return;
    setState(() => _runs.removeWhere((r) => r.id == id));
  }

  @override
  Widget build(BuildContext context) {
    if (_runs.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: Stack(
        children: [
          for (final run in _runs)
            _EmojiBurstWidget(
              key: ValueKey('eburst_${run.id}'),
              run: run,
              onDone: () => _removeRun(run.id),
            ),
        ],
      ),
    );
  }
}

class _EmojiParticle {
  const _EmojiParticle({
    required this.xFrac,
    required this.size,
    required this.driftX,
    required this.swayAmp,
    required this.swayFreq,
    required this.rotAmp,
    required this.delay,
  });

  final double xFrac;
  final double size;
  final double driftX;
  final double swayAmp;
  final double swayFreq;
  final double rotAmp;
  final double delay;
}

class _EmojiBurstRun {
  const _EmojiBurstRun({
    required this.id,
    required this.emoji,
    required this.items,
  });

  final int id;
  final String emoji;
  final List<_EmojiParticle> items;
}

class _EmojiBurstWidget extends StatefulWidget {
  const _EmojiBurstWidget({
    super.key,
    required this.run,
    required this.onDone,
  });

  final _EmojiBurstRun run;
  final VoidCallback onDone;

  @override
  State<_EmojiBurstWidget> createState() => _EmojiBurstWidgetState();
}

class _EmojiBurstWidgetState extends State<_EmojiBurstWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2800),
  )..forward().whenComplete(widget.onDone);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final w = box.maxWidth;
        final h = box.maxHeight;
        return AnimatedBuilder(
          animation: _ctrl,
          builder: (_, __) {
            final rawT = _ctrl.value;
            return Stack(
              children: [
                for (final p in widget.run.items)
                  Builder(builder: (_) {
                    final span = (1.0 - p.delay).clamp(0.2, 1.0);
                    final t = ((rawT - p.delay) / span).clamp(0.0, 1.0);
                    if (t <= 0.0 || t >= 1.0) return const SizedBox.shrink();
                    final rise = Curves.easeOutCubic.transform(t);
                    final pop =
                        t < 0.16 ? Curves.easeOutBack.transform(t / 0.16) : 1.0;
                    final fade = t > 0.72
                        ? (1.0 - (t - 0.72) / 0.28).clamp(0.0, 1.0)
                        : 1.0;
                    final sway =
                        math.sin(t * math.pi * 2 * p.swayFreq) * p.swayAmp * t;
                    final x = p.xFrac * w + p.driftX * t + sway;
                    final y = h * (0.94 - 0.78 * rise);
                    return Positioned(
                      left: x - p.size / 2,
                      top: y - p.size / 2,
                      child: Opacity(
                        opacity: fade,
                        child: Transform.rotate(
                          angle: math.sin(t * math.pi * 3) * p.rotAmp,
                          child: Transform.scale(
                            scale: pop,
                            child: Text(
                              widget.run.emoji,
                              style: TextStyle(
                                fontSize: p.size,
                                height: 1.0,
                                shadows: const [
                                  Shadow(
                                    color: Colors.black54,
                                    blurRadius: 10,
                                    offset: Offset(0, 4),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
              ],
            );
          },
        );
      },
    );
  }
}

class _SocialToastLayer extends StatefulWidget {
  const _SocialToastLayer();

  @override
  State<_SocialToastLayer> createState() => _SocialToastLayerState();
}

class _SocialToastLayerState extends State<_SocialToastLayer> {
  final svc = SocialService.instance;
  String _text = '';
  bool _isError = false;
  bool _visible = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    svc.statusToast.addListener(_onToast);
  }

  @override
  void dispose() {
    svc.statusToast.removeListener(_onToast);
    _timer?.cancel();
    super.dispose();
  }

  void _onToast() {
    final t = svc.statusToast.value;
    if (t == null) return;
    _timer?.cancel();
    setState(() {
      _text = t.text;
      _isError = t.error;
      _visible = true;
    });
    _timer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_text.isEmpty) return const SizedBox.shrink();
    final tp = TextPainter(
      text:
          TextSpan(text: _text, style: bodyStyle(15, weight: FontWeight.w800)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final full = 22 + 22 + 10 + tp.width + 22;
    return DropBubble(
      visible: _visible,
      width: full,
      height: 44,
      ball: 44,
      radius: 22,
      gap: 66,
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _isError
                  ? Icons.error_outline_rounded
                  : Icons.check_circle_rounded,
              size: 22,
              color: _isError ? Colors.redAccent : Colors.white,
            ),
            const SizedBox(width: 10),
            Text(
              _text,
              style: bodyStyle(15, weight: FontWeight.w800),
              maxLines: 1,
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatActionModals extends StatelessWidget {
  const _ChatActionModals();

  static const List<(String, Duration?)> _muteOptions = [
    ('1 hour', Duration(hours: 1)),
    ('2 hours', Duration(hours: 2)),
    ('4 hours', Duration(hours: 4)),
    ('8 hours', Duration(hours: 8)),
    ('12 hours', Duration(hours: 12)),
    ('24 hours', Duration(hours: 24)),
    ('Until I turn back on', null),
  ];

  Widget _glassCard({required Widget child}) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 340),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
          child: Container(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
            decoration: BoxDecoration(
              color: _panelBase.withAlpha(235),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: _accent.withAlpha(90), width: 1.2),
            ),
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = SocialService.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([svc.mutePromptUser, svc.deletePromptUser]),
      builder: (context, _) {
        final muteUser = svc.mutePromptUser.value;
        final delUser = svc.deletePromptUser.value;
        if (muteUser == null && delUser == null) return const SizedBox.shrink();

        void closeAll() {
          svc.mutePromptUser.value = null;
          svc.deletePromptUser.value = null;
        }

        return GestureDetector(
          onTap: closeAll,
          child: ColoredBox(
            color: Colors.black.withAlpha(165),
            child: Center(
              child: GestureDetector(
                onTap: () {},
                child: muteUser != null
                    ? _glassCard(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text('Mute $muteUser', style: displayStyle(19)),
                            const SizedBox(height: 6),
                            Text(
                              'Silence message notifications for:',
                              style: bodyStyle(13, color: Colors.white60),
                            ),
                            const SizedBox(height: 14),
                            for (final (label, dur) in _muteOptions)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    onTap: () {
                                      svc.muteChat(muteUser, dur);
                                      closeAll();
                                    },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 14, vertical: 10),
                                      decoration: BoxDecoration(
                                        color: Colors.white.withAlpha(16),
                                        borderRadius: BorderRadius.circular(14),
                                        border: Border.all(
                                            color: Colors.white.withAlpha(32)),
                                      ),
                                      child: Row(
                                        children: [
                                          Icon(
                                            dur == null
                                                ? Icons
                                                    .notifications_off_rounded
                                                : Icons.schedule_rounded,
                                            size: 17,
                                            color: _accent,
                                          ),
                                          const SizedBox(width: 10),
                                          Text(label,
                                              style: bodyStyle(13.5,
                                                  weight: FontWeight.w700)),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            const SizedBox(height: 6),
                            Align(
                              alignment: Alignment.centerRight,
                              child: _SBtn('Cancel', closeAll),
                            ),
                          ],
                        ),
                      )
                    : _glassCard(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('Delete chat?', style: displayStyle(20)),
                            const SizedBox(height: 10),
                            Text(
                              'Are you sure you want to delete your conversation with $delUser?',
                              style: bodyStyle(13.5,
                                  color: Colors.white.withAlpha(205),
                                  height: 1.4),
                            ),
                            const SizedBox(height: 20),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                _SBtn('Cancel', closeAll),
                                const SizedBox(width: 10),
                                _SBtn(
                                  'Delete',
                                  () {
                                    svc.deleteChat(delUser!);
                                    closeAll();
                                  },
                                  filled: true,
                                  danger: true,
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
      },
    );
  }
}

class _UserShareCard extends StatefulWidget {
  const _UserShareCard({required this.username, required this.fromMe});
  final String username;
  final bool fromMe;

  @override
  State<_UserShareCard> createState() => _UserShareCardState();
}

class _UserShareCardState extends State<_UserShareCard> {
  final svc = SocialService.instance;
  String?
      _relation; // null = loading, 'blocked_or_missing', 'none', 'friend', 'outgoing', 'incoming'
  String _resolvedName = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  Future<void> _resolve() async {
    final target = widget.username.trim();
    final low = target.toLowerCase();
    if (low == svc.me.toLowerCase()) {
      if (mounted) {
        setState(() {
          _relation = 'self';
          _resolvedName = svc.me;
        });
      }
      return;
    }
    if (svc.isBlockedByMe(target)) {
      if (mounted) setState(() => _relation = 'blocked_or_missing');
      return;
    }
    if (svc.friends.any((f) => f.username.toLowerCase() == low)) {
      if (mounted) {
        setState(() {
          _relation = 'friend';
          _resolvedName = target;
        });
      }
      return;
    }
    if (svc.outgoing.any((u) => u.toLowerCase() == low)) {
      if (mounted) {
        setState(() {
          _relation = 'outgoing';
          _resolvedName = target;
        });
      }
      return;
    }
    if (svc.incoming.any((u) => u.toLowerCase() == low)) {
      if (mounted) {
        setState(() {
          _relation = 'incoming';
          _resolvedName = target;
        });
      }
      return;
    }
    final hits = await svc.search(target);
    final exact = hits.cast<SocialHit?>().firstWhere(
          (h) => h!.username.toLowerCase() == low,
          orElse: () => null,
        );
    if (!mounted) return;
    if (exact == null) {
      setState(() => _relation = 'blocked_or_missing');
    } else {
      setState(() {
        _resolvedName = exact.username;
        _relation = exact.relation;
      });
    }
  }

  Future<void> _handleAdd() async {
    if (_busy || _resolvedName.isEmpty) return;
    setState(() => _busy = true);
    final err = _relation == 'incoming'
        ? await svc.acceptFriend(_resolvedName)
        : await svc.addFriend(_resolvedName);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (err == null) {
        _relation = _relation == 'incoming' ? 'friend' : 'outgoing';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final hidden = _relation == 'blocked_or_missing';
    final name = hidden
        ? 'Unknown User'
        : (_resolvedName.isNotEmpty ? _resolvedName : widget.username);

    final compact = _compactChat(context);
    return Container(
      width: compact ? 225 : 268,
      padding: EdgeInsets.all(compact ? 9 : 12),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(95),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withAlpha(38)),
      ),
      child: Row(
        children: [
          SocialAvatar(
            username: hidden ? '' : name,
            unknown: hidden,
            size: 46,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  hidden ? 'Unavailable profile' : '@$name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(14, weight: FontWeight.w800),
                ),
                const SizedBox(height: 2),
                Text(
                  hidden
                      ? 'Profile hidden'
                      : (widget.fromMe ? 'Shared profile' : 'Tap to connect'),
                  style: bodyStyle(11.5, color: Colors.white54),
                ),
              ],
            ),
          ),
          if (!hidden && _relation != null && _relation != 'self') ...[
            const SizedBox(width: 8),
            if (_relation == 'friend')
              const _SBtn('Friends', null)
            else if (_relation == 'outgoing')
              const _SBtn('Requested', null)
            else
              _SBtn(
                _busy ? '...' : (_relation == 'incoming' ? 'Accept' : 'Add'),
                _busy ? null : _handleAdd,
                filled: true,
              ),
          ],
        ],
      ),
    );
  }
}

class _MediaShareCard extends StatefulWidget {
  const _MediaShareCard({
    required this.category,
    required this.path,
    required this.type,
    required this.title,
  });

  final String category;
  final String path;
  final MediaType type;
  final String title;

  @override
  State<_MediaShareCard> createState() => _MediaShareCardState();
}

class _MediaShareCardState extends State<_MediaShareCard> {
  late final MediaItem _item = MediaItem.make(
    category: widget.category,
    path: widget.path,
    type: widget.type,
  );

  @override
  void initState() {
    super.initState();
    _item.loadDetails();
  }

  @override
  Widget build(BuildContext context) {
    final isTv = widget.type == MediaType.tv;
    return ListenableBuilder(
      listenable: _item,
      builder: (context, _) {
        final title = _item.title.isNotEmpty ? _item.title : widget.title;
        final compact = _compactChat(context);
        return Container(
          width: compact ? 236 : 288,
          padding: EdgeInsets.all(compact ? 9 : 12),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(95),
            borderRadius: BorderRadius.circular(16),
            border: const Border(left: BorderSide(color: _accent, width: 4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 74,
                    height: 111,
                    child: PosterArt(item: _item, radius: 10),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SizedBox(
                      height: 111,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: bodyStyle(14,
                                weight: FontWeight.w800, height: 1.2),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            isTv ? 'TV Show' : 'Movie',
                            style: bodyStyle(11.5,
                                weight: FontWeight.w700, color: _accent),
                          ),
                          const SizedBox(height: 5),
                          Expanded(
                            child: Text(
                              _item.description.isEmpty
                                  ? 'Loading details...'
                                  : _item.description,
                              maxLines: 4,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(11.5,
                                  color: Colors.white60, height: 1.3),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _SBtn('View details', () {
                    final navCtx = appNavigatorKey.currentContext;
                    if (navCtx != null) showDetailDialog(navCtx, _item);
                  }),
                  _SBtn(
                    'Watch together',
                    () => SocialService.instance.watchOwn(
                      category: widget.category,
                      path: widget.path,
                      type: widget.type,
                      restart: true,
                    ),
                    filled: true,
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _EpisodeShareCard extends StatelessWidget {
  const _EpisodeShareCard({
    required this.category,
    required this.showPath,
    required this.episodePath,
    required this.season,
    required this.episode,
    required this.showName,
    required this.episodeName,
  });

  final String category;
  final String showPath;
  final String episodePath;
  final int season;
  final int episode;
  final String showName;
  final String episodeName;

  @override
  Widget build(BuildContext context) {
    final showItem =
        MediaItem.make(category: category, path: showPath, type: MediaType.tv);

    final compact = _compactChat(context);
    return Container(
      width: compact ? 236 : 288,
      padding: EdgeInsets.all(compact ? 9 : 12),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(95),
        borderRadius: BorderRadius.circular(16),
        border: const Border(left: BorderSide(color: _accent, width: 4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: double.infinity,
              height: 132,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: AppColors.line),
                  Image.network(
                    Api.instance
                        .sceneUrl(category, episodePath, 90, width: 540),
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        PosterArt(item: showItem, radius: 10),
                  ),
                  Positioned(
                    left: 8,
                    top: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withAlpha(185),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: _accent.withAlpha(140)),
                      ),
                      child: Text(
                        'S$season E$episode',
                        style: bodyStyle(11,
                            weight: FontWeight.w800,
                            color: AppColors.primaryLight),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            showName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: bodyStyle(12, weight: FontWeight.w700, color: _accent),
          ),
          const SizedBox(height: 2),
          EpisodeTitle(
            episodeName,
            style: bodyStyle(14.5, weight: FontWeight.w800),
            maxLines: 2,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _SBtn('View show', () {
                final navCtx = appNavigatorKey.currentContext;
                if (navCtx != null) showDetailDialog(navCtx, showItem);
              }),
              _SBtn(
                'Watch together',
                () => SocialService.instance.watchOwn(
                  category: category,
                  path: showPath,
                  type: MediaType.tv,
                  episodePath: episodePath,
                  restart: true,
                ),
                filled: true,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ScrollBottomBubble extends StatefulWidget {
  const _ScrollBottomBubble({
    required this.visible,
    required this.bursting,
    required this.burstId,
    required this.onTap,
    required this.onBurstDone,
  });

  final bool visible;
  final bool bursting;
  final int burstId;
  final VoidCallback onTap;
  final VoidCallback onBurstDone;

  @override
  State<_ScrollBottomBubble> createState() => _ScrollBottomBubbleState();
}

class _ScrollBottomBubbleState extends State<_ScrollBottomBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _bob = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _bob.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 84,
      height: 84,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (widget.bursting)
            IgnorePointer(
              child: _ChatBubbleBurst(
                key: ValueKey('sburst_${widget.burstId}'),
                color: _accent,
                onDone: widget.onBurstDone,
              ),
            ),
          IgnorePointer(
            ignoring: !widget.visible,
            child: AnimatedSlide(
              offset: widget.visible ? Offset.zero : const Offset(0, -0.55),
              duration: Duration(milliseconds: widget.visible ? 240 : 110),
              curve: widget.visible ? Curves.easeOutBack : Curves.easeOutCubic,
              child: AnimatedBuilder(
                animation: _bob,
                builder: (_, child) => Transform.translate(
                  offset:
                      Offset(0, -5 * Curves.easeInOut.transform(_bob.value)),
                  child: child,
                ),
                child: AnimatedScale(
                  scale: widget.visible ? 1.0 : 0.0,
                  duration: Duration(milliseconds: widget.visible ? 260 : 90),
                  curve: widget.visible ? Curves.easeOutBack : Curves.easeIn,
                  child: AnimatedOpacity(
                    opacity: widget.visible ? 1.0 : 0.0,
                    duration: Duration(milliseconds: widget.visible ? 180 : 70),
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        onTap: widget.onTap,
                        child: ClipOval(
                          child: BackdropFilter(
                            filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                            child: Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _panelBase.withAlpha(150),
                                gradient: _glass,
                                border: Border.all(
                                    color: Colors.white.withAlpha(95),
                                    width: 1.3),
                                boxShadow: const [
                                  BoxShadow(
                                    color: Colors.black54,
                                    blurRadius: 12,
                                    offset: Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 22,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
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

class _ChatBubbleBurst extends StatefulWidget {
  const _ChatBubbleBurst(
      {super.key, required this.color, required this.onDone});
  final Color color;
  final VoidCallback onDone;

  @override
  State<_ChatBubbleBurst> createState() => _ChatBubbleBurstState();
}

class _ChatBubbleBurstState extends State<_ChatBubbleBurst>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
  )..forward().whenComplete(widget.onDone);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (_, __) {
        final lift = -22.0 * Curves.easeOutCubic.transform(_c.value);
        return Transform.translate(
          offset: Offset(0, lift),
          child: CustomPaint(
            size: const Size.square(84),
            painter: _ChatBurstPainter(t: _c.value, color: widget.color),
          ),
        );
      },
    );
  }
}

class _ChatBurstPainter extends CustomPainter {
  const _ChatBurstPainter({required this.t, required this.color});
  final double t;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final fade = (1 - t).clamp(0.0, 1.0);
    if (t < 0.18) {
      final k = t / 0.18;
      final r = 10 + 8 * Curves.easeOut.transform(k);
      canvas.drawCircle(c, r,
          Paint()..color = color.withAlpha(((1 - k * 0.4) * 255).round()));
    }
    final rt = Curves.easeOutCubic.transform(t);
    canvas.drawCircle(
      c,
      12 + 24 * rt,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.6 + 2.6 * fade
        ..color = Color.lerp(color, Colors.white, 0.35)!
            .withAlpha((0.85 * fade * 255).round()),
    );
    if (t > 0.08) {
      final dt = ((t - 0.08) / 0.92).clamp(0.0, 1.0);
      final dist = 12 + 26 * Curves.easeOutQuart.transform(dt);
      final dropR = 3.0 * (1 - dt) + 0.4;
      for (var i = 0; i < 10; i++) {
        final angle = i * 2 * math.pi / 10 + 0.25 + (i.isEven ? 0.0 : 0.12);
        final reach = dist * (i.isEven ? 1.0 : 0.82);
        final p = c + Offset(math.cos(angle), math.sin(angle)) * reach;
        canvas.drawCircle(
          p,
          dropR * (i.isEven ? 1.0 : 0.75),
          Paint()
            ..color = Color.lerp(color, Colors.white, 0.25 + 0.5 * dt)!
                .withAlpha(((1 - dt) * 255).round()),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _ChatBurstPainter old) =>
      old.t != t || old.color != color;
}

class _HoverScaleBadge extends StatefulWidget {
  const _HoverScaleBadge({
    required this.icon,
    required this.iconSize,
    required this.size,
    required this.onTap,
  });

  final IconData icon;
  final double iconSize;
  final double size;
  final VoidCallback onTap;

  @override
  State<_HoverScaleBadge> createState() => _HoverScaleBadgeState();
}

class _HoverScaleBadgeState extends State<_HoverScaleBadge> {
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
        child: AnimatedScale(
          scale: _hover ? 1.24 : 1.0,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutBack,
          child: ClipOval(
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 10, sigmaY: 10),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: widget.size,
                height: widget.size,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.white.withAlpha(_hover ? 64 : 36),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withAlpha(_hover ? 175 : 105),
                    width: 1.1,
                  ),
                ),
                child: Icon(
                  widget.icon,
                  size: widget.iconSize,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UserTitleBadge extends StatelessWidget {
  const _UserTitleBadge({required this.username, this.fontSize = 9.5});
  final String username;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ProfileCustomCache.instance,
      builder: (context, _) {
        final c = ProfileCustomCache.instance.get(username);
        if (c == null) return const SizedBox.shrink();
        final label = c.badge.trim();
        if (label.isEmpty || label.toLowerCase() == 'member') {
          return const SizedBox.shrink();
        }
        final pack = ProfilePackRegistry.byId(c.packId);
        final primary = pack?.primaryColor ?? _accent;
        final accent = pack?.accentColor ?? const Color(0xFF7C4DFF);
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            gradient: LinearGradient(
              colors: [primary.withAlpha(70), accent.withAlpha(55)],
            ),
            border: Border.all(color: primary.withAlpha(170), width: 1),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: bodyStyle(fontSize,
                weight: FontWeight.w800, color: Colors.white),
          ),
        );
      },
    );
  }
}


class _ChatVideoPlayer extends StatelessWidget {
  const _ChatVideoPlayer({required this.url});
  final String url;

  @override
  Widget build(BuildContext context) {
    final thumbUrl = '$url/thumb';
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => SocialService.instance.viewingVideo.value = url,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SizedBox(
            width: _compactChat(context) ? 196 : 248,
            height: _compactChat(context) ? 122 : 152,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: Colors.black.withAlpha(155)),
                Image.network(
                  thumbUrl,
                  headers: Api.instance.headers,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
                Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.black.withAlpha(45),
                        Colors.black.withAlpha(110),
                      ],
                    ),
                  ),
                ),
                Center(
                  child: ClipOval(
                    child: BackdropFilter(
                      filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                      child: Container(
                        width: 50,
                        height: 50,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _accent.withAlpha(205),
                          border: Border.all(
                            color: Colors.white.withAlpha(140),
                            width: 1.4,
                          ),
                        ),
                        child: const Icon(
                          Icons.play_arrow_rounded,
                          size: 32,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 8,
                  bottom: 8,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.black.withAlpha(165),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: Colors.white.withAlpha(38)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.videocam_rounded,
                            size: 13, color: Colors.white70),
                        const SizedBox(width: 4),
                        Text('Video',
                            style: bodyStyle(10.5, weight: FontWeight.w700)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ChatVideoLightbox extends StatefulWidget {
  const _ChatVideoLightbox({required this.url, required this.onClose});
  final String url;
  final VoidCallback onClose;

  @override
  State<_ChatVideoLightbox> createState() => _ChatVideoLightboxState();
}

class _ChatVideoLightboxState extends State<_ChatVideoLightbox> {
  late final Player _player = Player();
  late final VideoController _ctrl = VideoController(_player);

  @override
  void initState() {
    super.initState();
    _player.open(
      Media(
        widget.url,
        httpHeaders: PlatformEnv.isWeb ? null : Api.instance.headers,
      ),
      play: true,
    );
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (_, e) {
        if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
          widget.onClose();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: GestureDetector(
        onTap: widget.onClose,
        child: ColoredBox(
          color: Colors.black.withAlpha(232),
          child: Stack(
            children: [
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(44),
                  child: GestureDetector(
                    onTap: () {},
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          maxWidth: 1100,
                          maxHeight: 760,
                        ),
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: Video(
                            controller: _ctrl,
                            controls: AdaptiveVideoControls,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 20,
                right: 20,
                child: _Icon(Icons.close_rounded, widget.onClose, size: 26),
              ),
            ],
          ),
        ),
      ),
    );
  }
}


class _ForwardMessageModal extends StatefulWidget {
  const _ForwardMessageModal();

  @override
  State<_ForwardMessageModal> createState() => _ForwardMessageModalState();
}

class _ForwardMessageModalState extends State<_ForwardMessageModal> {
  final svc = SocialService.instance;
  final TextEditingController _search = TextEditingController();
  final Set<String> _selected = <String>{};
  bool _sending = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    svc.forwardMsg.addListener(_onTargetChanged);
  }

  @override
  void dispose() {
    svc.forwardMsg.removeListener(_onTargetChanged);
    _search.dispose();
    super.dispose();
  }

  void _onTargetChanged() {
    if (!mounted) return;
    setState(() {
      _search.clear();
      _selected.clear();
      _sending = false;
      _error = null;
    });
  }

  void _close() {
    if (_sending) return;
    svc.forwardMsg.value = null;
  }

  Future<void> _submit(ChatMsg msg) async {
    if (_sending || _selected.isEmpty) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final err = await svc.forwardMessage(msg, _selected.toList());
    if (!mounted) return;
    if (err == null) {
      svc.forwardMsg.value = null;
    } else {
      setState(() {
        _sending = false;
        _error = err;
      });
    }
  }

  Widget _buildVisualPreview(ChatMsg msg) {
    if (msg.stickerUrl.isNotEmpty) {
      return Center(
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(80),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withAlpha(24)),
          ),
          child: Image.network(
            _mediaUrl(msg.stickerUrl),
            headers: Api.instance.headers,
            height: 88,
            width: 88,
            fit: BoxFit.contain,
          ),
        ),
      );
    }

    if (msg.imageUrl.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 128),
                child: Image.network(
                  _mediaUrl(msg.imageUrl),
                  headers: Api.instance.headers,
                  fit: BoxFit.contain,
                ),
              ),
            ),
          ),
          if (msg.text.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              msg.text.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: bodyStyle(12, color: Colors.white70),
            ),
          ],
        ],
      );
    }

    if (msg.videoUrl.isNotEmpty) {
      final thumbUrl = '${_mediaUrl(msg.videoUrl)}/thumb';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              height: 112,
              width: double.infinity,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(color: Colors.black.withAlpha(155)),
                  Image.network(
                    thumbUrl,
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                  Center(
                    child: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _accent.withAlpha(210),
                      ),
                      child: const Icon(Icons.play_arrow_rounded,
                          size: 24, color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (msg.text.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              msg.text.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: bodyStyle(12, color: Colors.white70),
            ),
          ],
        ],
      );
    }

    if (msg.clip != null) {
      final c = msg.clip!;
      final cat = '${c['category'] ?? ''}';
      final p = '${c['path'] ?? ''}';
      final title = '${c['title'] ?? ''}';
      final start = (c['start'] as num?)?.round() ?? 0;
      final thumb = Api.instance.sceneUrl(cat, p, start, width: 420);
      final segs = p.split('/').where((e) => e.isNotEmpty).toList();
      final tvAt = segs.indexOf('TV Shows');
      final showName = (tvAt >= 0 && segs.length > tvAt + 1)
          ? segs[tvAt + 1]
          : (segs.length > 1 ? segs[segs.length - 2] : title);

      return Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(9),
            child: SizedBox(
              width: 96,
              height: 56,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  const ColoredBox(color: Colors.black54),
                  Image.network(
                    thumb,
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                  const Center(
                    child: CircleAvatar(
                      radius: 13,
                      backgroundColor: Colors.black54,
child: Icon(Icons.play_arrow_rounded,
size: 18, color: Colors.white),
),
),
],
),
),
),
const SizedBox(width: 10),
Expanded(
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(
showName.isNotEmpty ? showName : 'Clip',
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(12.5, weight: FontWeight.w800),
),
if (title.isNotEmpty && title != showName)
Text(
title,
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(11, color: _accent, weight: FontWeight.w700),
),
if (msg.text.trim().isNotEmpty)
Text(
msg.text.trim(),
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(11, color: Colors.white60),
),
],
),
),
],
);
}
final su = msg.sharedUsername;
if (su != null) {
return Row(
children: [
SocialAvatar(username: su, size: 36),
const SizedBox(width: 10),
Text('@$su', style: bodyStyle(13.5, weight: FontWeight.w800)),
],
);
}
final sm = msg.sharedMedia;
if (sm != null) {
final item =
MediaItem.make(category: sm.category, path: sm.path, type: sm.type);
return Row(
children: [
SizedBox(
width: 34, height: 50, child: PosterArt(item: item, radius: 6)),
const SizedBox(width: 10),
Expanded(
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(sm.title,
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(13, weight: FontWeight.w800)),
Text(sm.type == MediaType.tv ? 'TV Show' : 'Movie',
style:
bodyStyle(11, color: _accent, weight: FontWeight.w700)),
],
),
),
],
);
}
final se = msg.sharedEpisode;
if (se != null) {
return Row(
children: [
ClipRRect(
borderRadius: BorderRadius.circular(7),
child: SizedBox(
width: 72,
height: 44,
child: Image.network(
Api.instance
.sceneUrl(se.category, se.episodePath, 90, width: 320),
headers: Api.instance.headers,
fit: BoxFit.cover,
),
),
),
const SizedBox(width: 10),
Expanded(
child: Column(
crossAxisAlignment: CrossAxisAlignment.start,
children: [
Text(se.showName,
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(12.5, weight: FontWeight.w800)),
Text('S${se.season} E${se.episode} • ${se.episodeName}',
maxLines: 1,
overflow: TextOverflow.ellipsis,
style: bodyStyle(11, color: Colors.white70)),
],
),
),
],
);
}
return Text(
msg.text.trim(),
maxLines: 3,
overflow: TextOverflow.ellipsis,
style: msg.isBigEmoji
? const TextStyle(fontSize: 32, height: 1.1)
: bodyStyle(12.5, color: Colors.white.withAlpha(220)),
);
}
@override
Widget build(BuildContext context) {
return ListenableBuilder(
listenable: Listenable.merge([svc.forwardMsg, svc]),
builder: (context, _) {
final msg = svc.forwardMsg.value;
if (msg == null) return const SizedBox.shrink();
final q = _search.text.trim().toLowerCase();
final friends = [
for (final f in svc.sortedFriendsByRecent())
if (!svc.isBlockedByMe(f.username) &&
(q.isEmpty || f.username.toLowerCase().contains(q)))
f,
];
final canSend = _selected.isNotEmpty && !_sending;
final multi = _selected.length > 1;
return GestureDetector(
onTap: _close,
child: ColoredBox(
color: Colors.black.withAlpha(175),
child: Center(
child: GestureDetector(
onTap: () {},
child: ConstrainedBox(
constraints: const BoxConstraints(maxWidth: 360),
child: ClipRRect(
borderRadius: BorderRadius.circular(26),
child: BackdropFilter(
filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
child: Container(
padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
decoration: BoxDecoration(
color: _panelBase.withAlpha(238),
borderRadius: BorderRadius.circular(26),
border: Border.all(
color: _accent.withAlpha(95),
width: 1.3,
),
),
child: Column(
mainAxisSize: MainAxisSize.min,
crossAxisAlignment: CrossAxisAlignment.stretch,
children: [
Row(
children: [
const Icon(Icons.shortcut_rounded,
size: 20, color: _accent),
const SizedBox(width: 8),
Expanded(
child: Text('Forward to...',
style: displayStyle(18)),
),
_Icon(Icons.close_rounded, _close, size: 20),
],
),
const SizedBox(height: 8),
Container(
padding: const EdgeInsets.all(10),
decoration: BoxDecoration(
color: Colors.white.withAlpha(14),
borderRadius: BorderRadius.circular(14),
border: Border.all(
color: Colors.white.withAlpha(28)),
),
child: _buildVisualPreview(msg),
),
const SizedBox(height: 10),
TextField(
controller: _search,
onChanged: (_) => setState(() {}),
style: bodyStyle(13),
decoration: InputDecoration(
isDense: true,
filled: true,
fillColor: Colors.black.withAlpha(75),
hintText: 'Search friends...',
hintStyle:
bodyStyle(13, color: Colors.white38),
prefixIcon:
const Icon(Icons.search_rounded, size: 18),
border: OutlineInputBorder(
borderRadius: BorderRadius.circular(14),
borderSide: BorderSide.none,
),
),
),
const SizedBox(height: 10),
if (friends.isEmpty)
Padding(
padding:
const EdgeInsets.symmetric(vertical: 18),
child: Text(
'No matching friends.',
textAlign: TextAlign.center,
style: bodyStyle(13, color: Colors.white54),
),
)
else
ConstrainedBox(
constraints:
const BoxConstraints(maxHeight: 220),
child: ListView.separated(
shrinkWrap: true,
itemCount: friends.length,
separatorBuilder: (_, __) =>
const SizedBox(height: 6),
itemBuilder: (_, i) {
final f = friends[i];
final checked =
_selected.contains(f.username);
void toggle() => setState(() {
if (checked) {
_selected.remove(f.username);
} else {
_selected.add(f.username);
}
});
return MouseRegion(
cursor: SystemMouseCursors.click,
child: GestureDetector(
onTap: toggle,
child: AnimatedContainer(
duration:
const Duration(milliseconds: 140),
padding: const EdgeInsets.symmetric(
horizontal: 12, vertical: 8),
decoration: BoxDecoration(
color: checked
? _accent.withAlpha(42)
: Colors.white.withAlpha(14),
borderRadius:
BorderRadius.circular(14),
border: Border.all(
color: checked
? _accent
: Colors.white.withAlpha(30),
width: checked ? 1.4 : 1,
),
),
child: Row(
children: [
SocialAvatar(
username: f.username,
size: 34,
online: f.online,
),
const SizedBox(width: 10),
Expanded(
child: Text(
f.username,
maxLines: 1,
overflow:
TextOverflow.ellipsis,
style: bodyStyle(13.5,
weight: FontWeight.w800),
),
),
Icon(
checked
? Icons.check_circle_rounded
: Icons
.radio_button_unchecked_rounded,
size: 20,
color: checked
? _accent
: Colors.white38,
),
],
),
),
),
);
},
),
),
if (_error != null)
Padding(
padding: const EdgeInsets.only(top: 8),
child: Text(_error!,
style: bodyStyle(12,
color: Colors.redAccent)),
),
const SizedBox(height: 12),
Row(
mainAxisAlignment: MainAxisAlignment.end,
children: [
_SBtn('Cancel', _sending ? null : _close),
const SizedBox(width: 8),
_SBtn(
_sending
? 'Forwarding...'
: (multi
? 'Forward (${_selected.length})'
: 'Forward'),
canSend ? () => _submit(msg) : null,
filled: true,
),
],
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
);
},
);
}
}
