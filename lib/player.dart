import 'web_audio_boost.dart';
import 'platform_env.dart';
// The shared player session (PlayerHub) and the full-screen player.
// PlayerHub lives for the whole app so the mini player / notch can keep
// playing after you leave this screen.
import 'dart:async';
import 'dart:convert';
import 'io_compat.dart';
import 'lan_ips.dart';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, lerpDouble;
import 'clips.dart';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import 'accessibility.dart';
import 'api.dart';
import 'downloads.dart';
import 'miniplayer.dart';
import 'profile_packs/profile_pack.dart';
import 'social.dart';
import 'widgets.dart';

const Color _accent = Color(0xFFE040FB);

// One glass look for everything: pause / seek buttons, volume ball, up-next
// capsule, episode drawer, skip bubble. Change these and all of them follow.
const Color _glassA = Color(0x3EFFFFFF); // white, alpha 62
const Color _glassB = Color(0x34E040FB); // accent, alpha 52
const Color _glassBorder = Color(0x5AFFFFFF); // white, alpha 90
const LinearGradient _glassGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [_glassA, _glassB],
);

class SubOption {
  SubOption(this.label, this.url);
  final String label; // the file name without its extension
  final String url;
}

class NextEp {
  NextEp(this.season, this.episode);
  final Season season;
  final Episode episode;
}

class HudMsg {
  HudMsg(this.text, this.icon, this.serial);
  final String text;
  final IconData icon;
  final int serial;
}

class SeekNote {
  SeekNote(this.text, this.forward);
  final String text;
  final bool forward;
}

class SubCue {
  SubCue(this.start, this.end, this.text);
  final Duration start;
  final Duration end;
  final String text;
}

const int kMaxTimeComments = 20;

/// Swipe-up drawer sizes. Change these two numbers to resize the drawer.
/// (it used to be 330 + 156 = 486 tall)
const double kEpisodesH = 330; // the Episodes part (title row + cards)

/// Phones and narrow windows. A phone held sideways is wider than 780, so the
/// shorter side is checked too.
bool _compactUi(BuildContext context) {
  final s = MediaQuery.of(context).size;
  return s.width < 780 || (!PlatformEnv.isDesktop && s.shortestSide < 600);
}

/// A real phone: a touch device with a small screen. Narrow desktop windows and
/// tablets are not included.
bool _phoneOnly(BuildContext context) =>
    !PlatformEnv.isDesktop && MediaQuery.of(context).size.shortestSide < 600;

/// A comment pinned to a moment of a video.
class TimeComment {
  TimeComment(
      this.id, this.user, this.time, this.text, this.friendsOnly, this.mine);
  final String id;
  final String user;
  final double time; // seconds into the video
  final String text;
  final bool friendsOnly;
  final bool mine;

  factory TimeComment.fromJson(Map j) => TimeComment(
        '${j['id']}',
        '${j['user'] ?? ''}',
        (j['time'] as num?)?.toDouble() ?? 0,
        '${j['text'] ?? ''}',
        j['scope'] == 'friends',
        j['mine'] == true,
      );
}

class TcError implements Exception {
  TcError(this.message);
  final String message;
}

/// The subtitle that just finished, the one playing now and the one coming up.
class SubTriple {
  const SubTriple(this.prev, this.current, this.next);
  final String prev;
  final String current;
  final String next;
  static const SubTriple empty = SubTriple('', '', '');

  @override
  bool operator ==(Object other) =>
      other is SubTriple &&
      other.prev == prev &&
      other.current == current &&
      other.next == next;

  @override
  int get hashCode => Object.hash(prev, current, next);
}

// ============================================================== cast service

class CastService extends ChangeNotifier {
  CastService._();
  static final CastService instance = CastService._();

  Timer? _pollTimer;
  String _deviceName = '';
  String _lanIps = ''; // this device's own local addresses, comma separated
  DateTime _lanCheckedAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastCommandId = 0;
  bool _polling = false;

  // What the controller just asked for. Older reports from the receiver are
  // ignored for a few seconds so they cannot flip the button back.
  static const Duration _holdFor = Duration(seconds: 6);
  bool _wantPlaying = true;
  DateTime _playHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _seekHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);

  String? castTarget; // non-null when THIS device is casting to another device
  bool isReceiver =
      false; // true when THIS device is playing a cast from another device
  String? controllerName;

  bool get isCasting => castTarget != null && castTarget!.isNotEmpty;

  Future<void> start() async {
    if (_pollTimer != null) return;
    await _resolveDeviceIdentity();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _tick());
    unawaited(_tick());
  }

  void stop() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _resolveDeviceIdentity() async {
    if (_deviceName.isEmpty) {
      var osLabel = 'Device';
      if (PlatformEnv.isIOS) {
        osLabel = 'iPhone';
      } else if (PlatformEnv.isAndroid) {
        osLabel = 'Android';
      } else if (PlatformEnv.isWindows) {
        osLabel = 'Windows PC';
      } else if (PlatformEnv.isMacOS) {
        osLabel = 'Mac';
      } else if (PlatformEnv.isWeb) {
        osLabel = 'Web Browser';
      }
      final suffix =
          (DateTime.now().millisecondsSinceEpoch % 900 + 100).toString();
      try {
        final prefs = await SharedPreferences.getInstance();
        var saved = prefs.getString('palmvibe_cast_device_name') ?? '';
        if (saved.isEmpty) {
          saved = '$osLabel ($suffix)';
          await prefs.setString('palmvibe_cast_device_name', saved);
        }
        _deviceName = saved;
      } catch (_) {
        _deviceName = '$osLabel ($suffix)';
      }
    }
    // re-read now and then: joining another Wi-Fi or a hotspot changes these
    if (DateTime.now().difference(_lanCheckedAt).inSeconds >= 10) {
      _lanCheckedAt = DateTime.now();
      _lanIps = (await localIpv4Addresses()).join(',');
    }
  }

  String get deviceName => _deviceName;

  Future<List<String>> fetchSameWifiDevices() async {
    await _resolveDeviceIdentity();
    try {
      final j = await Api.instance.getJson('/api/cast/devices', {
        'deviceName': _deviceName,
        if (_lanIps.isNotEmpty) 'lanIps': _lanIps,
      });
      return [
        for (final d in (j['devices'] as List? ?? []))
          if ('$d'.trim().isNotEmpty && '$d' != _deviceName) '$d',
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> startCasting({
    required String targetDevice,
    required MediaItem item,
    required String relPath,
    required double positionSec,
    required String title,
  }) async {
    await _resolveDeviceIdentity();
    final hub = PlayerHub.instance;
    await Api.instance.postJson('/api/cast/command', {
      'action': 'START_CAST',
      'videoPath': '${item.category}/$relPath',
      'timestamp': positionSec,
      'title': title,
      'targetDevice': targetDevice,
      'controllerDevice': _deviceName,
    });
    castTarget = targetDevice;
    isReceiver = false;
    _playHoldUntil = _seekHoldUntil = DateTime.fromMillisecondsSinceEpoch(0);
    await hub.player.pause();
    notifyListeners();
  }

  Future<void> sendControl(String control, [dynamic value]) async {
    if (!isCasting) return;
    if (control == 'PLAY' || control == 'PAUSE') {
      _wantPlaying = control == 'PLAY';
      _playHoldUntil = DateTime.now().add(_holdFor);
    } else if (control == 'SEEK') {
      _seekHoldUntil = DateTime.now().add(_holdFor);
    }
    try {
      await Api.instance.postJson('/api/cast/command', {
        'action': 'CONTROL',
        'targetDevice': castTarget,
        'control': control,
        if (value != null) 'value': value,
      });
    } catch (_) {}
  }

  Future<void> stopCasting() async {
    final target = castTarget;
    castTarget = null;
    isReceiver = false;
    controllerName = null;
    notifyListeners();
    try {
      await Api.instance.postJson('/api/cast/command', {
        'action': 'STOP_CAST',
        if (target != null && target.isNotEmpty) 'targetDevice': target,
      });
    } catch (_) {}
  }

  void _sendHeartbeat() {
    final hub = PlayerHub.instance;
    final prefs = PlayerPrefs.instance;
    unawaited(Api.instance.postJson('/api/cast/heartbeat', {
      'timestamp': hub.position.value.inMilliseconds / 1000.0,
      'duration': hub.duration.inMilliseconds / 1000.0,
      'playing': hub.playing,
      'volume': prefs.volume,
      'subDelay': prefs.subDelay,
      'subIndex': hub.subIndex,
      'speed': prefs.speed,
      'zoom': prefs.zoom,
    }).catchError((_) => <String, dynamic>{}));
  }

  Future<void> _tick() async {
    if (_polling || !Api.instance.connected) return;
    _polling = true;
    try {
      await _resolveDeviceIdentity();
      final hub = PlayerHub.instance;

      // If this device is the receiver playing a cast, send live state heartbeats
      if (isReceiver && hub.hasMedia) _sendHeartbeat();

      final j = await Api.instance.getJson('/api/cast/status', {
        'deviceName': _deviceName,
        if (_lanIps.isNotEmpty) 'lanIps': _lanIps,
        'afterId': '$_lastCommandId',
      });

      final active = j['active'] == true;
      final cmdId = (j['commandId'] as num?)?.toInt() ?? 0;
      final action = '${j['action'] ?? 'NONE'}';

      // Sync controller UI with receiver's live progress & playback state
      if (isCasting) {
        if (!active) {
          castTarget = null;
          notifyListeners();
          hub.flash('Cast ended', icon: Icons.cast_rounded);
        } else {
          final remotePos = (j['timestamp'] as num?)?.toDouble() ?? 0;
          final remoteDur = (j['duration'] as num?)?.toDouble() ?? 0;
          final now = DateTime.now();
          final remotePlaying = now.isBefore(_playHoldUntil)
              ? _wantPlaying
              : j['playing'] == true;
          if (remoteDur > 0) {
            hub.duration = Duration(milliseconds: (remoteDur * 1000).round());
          }
          if (now.isAfter(_seekHoldUntil)) {
            hub.position.value =
                Duration(milliseconds: (remotePos * 1000).round());
          }
          if (hub.playing != remotePlaying) {
            hub.playing = remotePlaying;
            hub.refresh();
          }
        }
      }

      // Execute incoming command targeted at this device
      if (cmdId > _lastCommandId) {
        _lastCommandId = cmdId;
        if (action == 'START_CAST') {
          final fullVp = '${j['videoPath'] ?? ''}';
          final ts = (j['timestamp'] as num?)?.toDouble() ?? 0;
          final title = '${j['title'] ?? ''}';
          controllerName = '${j['controllerDevice'] ?? ''}';
          isReceiver = true;
          castTarget = null;
          notifyListeners();
          await _openCastReceiver(fullVp, ts, title);
        } else if (action == 'CONTROL' && isReceiver) {
          _applyRemoteControl('${j['control'] ?? ''}', j['value']);
          // report the new state right away instead of on the next tick
          Timer(const Duration(milliseconds: 400), _sendHeartbeat);
        } else if (action == 'STOP_CAST' && isReceiver) {
          isReceiver = false;
          controllerName = null;
          notifyListeners();
          await hub.stop();
          final nav = appNavigatorKey.currentState;
          if (nav != null && hub.isPlayerOpen && nav.canPop()) {
            nav.pop();
          }
        }
      }
    } catch (_) {
    } finally {
      _polling = false;
    }
  }

  Future<void> _openCastReceiver(
      String fullVideoPath, double startSec, String title) async {
    final norm = fullVideoPath.replaceAll('\\', '/');
    final slash = norm.indexOf('/');
    if (slash <= 0) return;
    final category = norm.substring(0, slash);
    final relPath = norm.substring(slash + 1);
    final isTv = relPath.split('/').contains('TV Shows');
    final showRel = isTv ? relPath.split('/').take(2).join('/') : relPath;
    final mediaItem = MediaItem.make(
      category: category,
      path: showRel,
      type: isTv ? MediaType.tv : MediaType.movie,
    );
    final hub = PlayerHub.instance;
    final nav = appNavigatorKey.currentState;
    if (hub.isPlayerOpen) {
      await hub.open(
        item: mediaItem,
        episodePath: isTv ? relPath : null,
        start: startSec,
      );
    } else if (nav != null) {
      unawaited(nav.push(playerRoute(
        item: mediaItem,
        episodePath: isTv ? relPath : null,
        startSeconds: startSec,
      )));
    }
  }

  void _applyRemoteControl(String control, dynamic value) {
    final hub = PlayerHub.instance;
    final prefs = PlayerPrefs.instance;
    switch (control) {
      case 'PLAY':
        if (!hub.playing) hub.player.play();
        break;
      case 'PAUSE':
        if (hub.playing) hub.player.pause();
        break;
      case 'SEEK':
        if (value is num) {
          hub.player.seek(Duration(milliseconds: (value * 1000).round()));
        }
        break;
      case 'SUBTITLE':
        if (value is num) {
          final idx = value.toInt();
          if (idx >= -1 && idx < hub.subtitles.length) {
            hub.selectSub(idx);
          }
        }
        break;
      case 'SUB_DELAY':
        if (value is num) {
          prefs.setDelay(value.toDouble());
        }
        break;
      case 'VOLUME':
        if (value is num) {
          prefs.setVolume(value.toInt());
        }
        break;
      case 'SPEED':
        if (value is num) {
          prefs.setSpeed(value.toDouble());
        }
        break;
      case 'ZOOM':
        if (value is num) {
          prefs.zoom = value.toInt().clamp(0, zoomNames.length - 1);
          prefs.changed();
        }
        break;
    }
  }
}

// ======================================================================= hub

class PlayerHub extends ChangeNotifier {
  PlayerHub._() {
    _wire();
    PlayerPrefs.instance.addListener(_onPrefsChanged);
  }
  static final PlayerHub instance = PlayerHub._();

  static const double nextWindow =
      20; // seconds before the end that "up next" appears

  final Player player = Player();
  late final VideoController video = VideoController(player);

  MediaItem? item;
  String? localFile;
  String? localTitle;
  List<Season> seasons = [];
  Season? season;
  Episode? episode;
  String currentPath = '';
  List<SubOption> subtitles =
      []; // the imported (custom) files first, then the server's
  List<SubOption> customSubs = [];
  List<SubOption> serverSubs = [];
  int subIndex = -1;
  bool playing = false;
  bool buffering = true;
  bool isPlayerOpen = false;
  bool clipEditorOpen = false;
  bool routeTransitioning = false;
  bool routePopping = false;
  bool miniOnBack = false; // Back: true = minimize to mini player, false = exit
  Duration duration = Duration.zero;

  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  final ValueNotifier<String> subtitleText = ValueNotifier('');
  final ValueNotifier<SubTriple> subTriple = ValueNotifier(SubTriple.empty);
  final ValueNotifier<double?> nextProgress = ValueNotifier(null);
  final ValueNotifier<HudMsg?> hud = ValueNotifier(null);
  final ValueNotifier<SeekNote?> seekNote = ValueNotifier(null);
  final ValueNotifier<bool> controlsVisible = ValueNotifier(true);
  final ValueNotifier<bool> iosPipActive = ValueNotifier(false);
  static const MethodChannel _pipChannel = MethodChannel('palmvibe/pip');
  bool _pipWired = false;

  void _initIosPip() {
    if (!PlatformEnv.isIOS || _pipWired) return;
    _pipWired = true;
    _pipChannel.setMethodCallHandler((call) async {
      final args = call.arguments is Map ? call.arguments as Map : const {};
      final sec = (args['position'] as num?)?.toDouble();
      final at =
          sec == null ? null : Duration(milliseconds: (sec * 1000).round());
      if (call.method == 'pipState') {
        final active = args['active'] == true;
        final wasActive = iosPipActive.value;
        iosPipActive.value = active;
        if (active) {
          // the native PiP player takes over picture and sound
          await player.pause();
        } else if (wasActive && hasMedia) {
          if (at != null) {
            position.value = at;
            await player.seek(at);
          }
          if (args['playing'] == true) {
            await player.play();
          } else {
            await player.pause();
          }
        }
        notifyListeners();
      } else if (call.method == 'pipTick') {
        if (iosPipActive.value && at != null) {
          position.value = at;
          _updateTriple(at);
        }
      }
    });
  }

  /// The address the native iOS player loads for Picture-in-Picture.
  String _pipUrl(String subLabel) {
    if (localFile != null) return localFile!;
    final it = item;
    if (it == null || currentPath.isEmpty) return '';
    // Always use HLS with query-token auth and seed start segment so AVPlayer starts at the right spot
    final startSec = (position.value.inMilliseconds / 1000.0).floor();
    return Api.instance.uri('/api/hls/index.m3u8', {
      'category': it.category,
      'path': currentPath,
      'auth': Api.instance.authToken,
      if (startSec > 0) 'start': '$startSec',
    }).toString();
  }

  DateTime _lastPipSync = DateTime.fromMillisecondsSinceEpoch(0);

  void syncIosPip() {
    if (!PlatformEnv.isIOS) return;
    _initIosPip();
    _lastPipSync = DateTime.now();
    final subLabel = subIndex >= 0 && subIndex < subtitles.length
        ? subtitles[subIndex].label
        : '';
    unawaited(_pipChannel.invokeMethod('sync', {
      'hasMedia': hasMedia && !CastService.instance.isCasting,
      'playing': playing,
      'position': position.value.inMilliseconds / 1000.0,
      'rate': PlayerPrefs.instance.speed,
      'volume': PlayerPrefs.instance.volume,
      'url': hasMedia
          ? _pipUrl(subLabel).replaceFirst(RegExp(r'&start=\d+'), '')
          : '',
      'subtitleLabel': subLabel,
      'headers': Api.instance.headers,
    }).catchError((_) {}));
  }

  List<SubCue> _cues = [];
  bool _nativeReady = false;
  bool _nextCancelled = false;
  bool _advancing = false;
  DateTime _blockForwardSeekUntil = DateTime.fromMillisecondsSinceEpoch(0);
  double _watchedSeconds = 0;
  double _lastWatchSample = -1;
  bool _reUnlockChecked = false;
  bool _spUnlockChecked = false;
  bool _gfUnlockChecked = false;
  bool _cpEpRecorded = false;
  double? _introStart;
  double? _introEnd;
  bool _introSkipped = false;
  Timer? _noteTimer;
  int _noteAccum = 0;
  int _hudSerial = 0;
  int _preMuteVolume = 100;

  bool get hasMedia => item != null;
  bool get isLocal => localFile != null;
  bool get isMuted => PlayerPrefs.instance.volume == 0;

  String get title {
    if (localTitle != null) return localTitle!;
    if (item != null && item!.isTv && episode != null) return episode!.name;
    return item?.title ?? '';
  }

  NextEp? get next {
    final s = season, e = episode;
    if (s == null || e == null || isLocal) return null;
    final i = s.episodes.indexOf(e);
    if (i >= 0 && i + 1 < s.episodes.length) {
      return NextEp(s, s.episodes[i + 1]);
    }
    final si = seasons.indexOf(s);
    if (si >= 0 &&
        si + 1 < seasons.length &&
        seasons[si + 1].episodes.isNotEmpty) {
      return NextEp(seasons[si + 1], seasons[si + 1].episodes.first);
    }
    return null;
  }

  NextEp? get previous {
    final s = season, e = episode;
    if (s == null || e == null || isLocal) return null;
    final i = s.episodes.indexOf(e);
    if (i > 0) {
      return NextEp(s, s.episodes[i - 1]);
    }
    final si = seasons.indexOf(s);
    if (si > 0 && seasons[si - 1].episodes.isNotEmpty) {
      return NextEp(seasons[si - 1], seasons[si - 1].episodes.last);
    }
    return null;
  }

  /// Natural order: 1, 2, 3 ... 10, 11 instead of 1, 10, 11, 2.
  static int _natural(String a, String b) {
    final re = RegExp(r'(\d+)|(\D+)');
    final x = re.allMatches(a.toLowerCase()).map((m) => m[0]!).toList();
    final y = re.allMatches(b.toLowerCase()).map((m) => m[0]!).toList();
    for (var i = 0; i < x.length && i < y.length; i++) {
      final p = int.tryParse(x[i]), q = int.tryParse(y[i]);
      final c =
          (p != null && q != null) ? p.compareTo(q) : x[i].compareTo(y[i]);
      if (c != 0) return c;
    }
    return x.length.compareTo(y.length);
  }

  void _wire() {
    player.stream.playing.listen((v) {
      playing = v;
      syncIosPip();
      notifyListeners();
    });
    player.stream.buffering.listen((v) {
      buffering = v;
      notifyListeners();
    });
    player.stream.duration.listen((v) {
      duration = v;
      notifyListeners();
    });
    player.stream.position.listen((v) {
      position.value = v;
      _tick(v);
      if (PlatformEnv.isIOS &&
          !iosPipActive.value &&
          DateTime.now().difference(_lastPipSync).inMilliseconds >= 350) {
        syncIosPip();
      }
    });
    player.stream.subtitle.listen((lines) {
      subtitleText.value = lines.where((l) => l.trim().isNotEmpty).join('\n');
      if (_cues.isEmpty) {
        _updateTriple(position.value);
      }
    });
    player.stream.completed.listen((c) {
      if (c) {
        _onCompleted();
      }
    });
    Timer.periodic(const Duration(seconds: 10), (_) => saveProgress());
    SocialService.instance.wsEvents.stream.listen(_onCommentWsEvent);
    Timer.periodic(const Duration(seconds: 12), (_) {
      if (hasMedia && currentPath.isNotEmpty) {
        unawaited(_refreshCommentsSilent());
      }
    });
  }

  Future<void> _ensureNative() async {
    if (_nativeReady) return;
    _nativeReady = true;
    final n = player.platform;
    if (n is NativePlayer) {
      try {
        await (n as dynamic).setProperty('volume-max', '1000');
        await (n as dynamic).setProperty('sub-visibility', 'no');
        await (n as dynamic).setProperty('sub-scale', '0');
      } catch (_) {}
    }
  }

  // Prefs changes (volume, speed, sub delay...) fire once per key repeat.
  // Applying them used to queue up one full set of native calls per repeat,
  // so the player kept lagging after the key was released. Now only one run
  // is ever in flight, repeats collapse into a single follow-up run, and only
  // values that really changed are sent to the player.
  bool _applyRunning = false;
  bool _applyDirty = false;
  bool _applyForce = false;
  Object? _lastVol;
  double? _lastRate;
  String? _lastDelay;

  void _onPrefsChanged() => unawaited(applyPrefs());

  Future<void> applyPrefs({bool force = false}) async {
    _applyDirty = true;
    if (force) _applyForce = true;
    if (_applyRunning) return;
    _applyRunning = true;
    try {
      while (_applyDirty) {
        _applyDirty = false;
        final f = _applyForce;
        _applyForce = false;
        await _applyPrefsOnce(f);
      }
    } finally {
      _applyRunning = false;
    }
  }

  Future<void> _applyPrefsOnce(bool force) async {
    final p = PlayerPrefs.instance;
    final cast = CastService.instance;
    if (cast.isCasting) {
      unawaited(cast.sendControl('VOLUME', p.volume));
      unawaited(cast.sendControl('SUB_DELAY', p.subDelay));
      unawaited(cast.sendControl('SPEED', p.speed));
      unawaited(cast.sendControl('ZOOM', p.zoom));
      return;
    }
    final vol = p.volume;
    final rate = p.speed;
    final delay = p.subDelay.toStringAsFixed(1);
    if (force || _lastVol != vol) {
      _lastVol = vol;
      await player
          .setVolume((PlatformEnv.isWeb ? vol.clamp(0, 100) : vol).toDouble());
      if (PlatformEnv.isWeb) applyWebAudioBoost(vol);
    }
    if (force || _lastRate != rate) {
      _lastRate = rate;
      await player.setRate(rate);
    }
    if (force || _lastDelay != delay) {
      _lastDelay = delay;
      final n = player.platform;
      if (n is NativePlayer) {
        try {
          await (n as dynamic).setProperty('sub-delay', delay);
        } catch (_) {}
      }
      _updateTriple(position.value);
    }
  }

  /// A short message for the notch that drops from the top of the player.
  void flash(String text, {IconData icon = Icons.info_outline_rounded}) {
    hud.value = HudMsg(text, icon, ++_hudSerial);
  }

  void setPlayerOpen(bool v) {
    isPlayerOpen = v;
    notifyListeners();
  }

  void refresh() => notifyListeners();

  @override
  void notifyListeners() {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        super.notifyListeners();
      });
      return;
    }
    super.notifyListeners();
  }

  // ---------------------------------------------------------------- opening

  Future<void> open({
    required MediaItem item,
    String? episodePath,
    double start = 0,
    String? localFile,
    String? localTitle,
    String? progressPath,
  }) async {
    final same = this.item?.id == item.id &&
        this.localFile == localFile &&
        start == 0 &&
        player.state.playlist.medias.isNotEmpty &&
        (episodePath == null || episodePath == currentPath);
    if (same) {
      return;
    }

    saveProgress();
    this.item = item;
    this.localFile = localFile;
    this.localTitle = localTitle;
    seasons = [];
    season = null;
    episode = null;
    currentPath = '';
    _resetSubs();
    _cues = [];
    subtitleText.value = '';
    subTriple.value = SubTriple.empty;
    nextProgress.value = null;
    _nextCancelled = false;
    _advancing = false;
    _watchedSeconds = 0;
    _lastWatchSample = -1;
    _reUnlockChecked = false;
    _spUnlockChecked = false;
    _gfUnlockChecked = false;
    if (_isResidentEvil2026Movie(item) ||
        _isSpiderMan2026Movie(item) ||
        _godfatherKeyFor(item) != null) {
      unawaited(_loadSavedWatched());
    }
    notifyListeners();
    await _ensureNative();

    if (localFile != null) {
      // a downloaded file still reads and writes its progress on the server
      currentPath = progressPath ?? '';
      var s = start;
      if (s <= 0 && progressPath != null) {
        s = await _savedPosition(progressPath);
      }
      await player.open(Media(localFile, start: Duration(seconds: s.round())));
      await applyPrefs(force: true);
      final dlTask =
          Downloads.instance.taskFor(item.category, progressPath ?? item.path);
      if (dlTask != null && dlTask.subtitles.isNotEmpty) {
        serverSubs = [
          for (final sub in dlTask.subtitles)
            if (File(sub['path'] ?? '').existsSync())
              SubOption(
                sub['label'] ?? 'Subtitles',
                Uri.file(sub['path']!).toString(),
              ),
        ];
        _rebuildSubs();
        notifyListeners();
        if (serverSubs.isNotEmpty) {
          final pick = _autoSubtitle(currentPath);
          selectSub(pick >= 0 ? pick : 0);
        }
      }
      _loadComments();
      return;
    }
    if (item.isTv) {
      final all = await item.loadSeasons();
      if (this.item?.id != item.id) {
        return;
      }
      // episodes in natural order (1, 2, ... 10), which also fixes "up next"
      for (final s in all) {
        try {
          s.episodes.sort((a, b) => _natural(a.name, b.name));
        } catch (_) {}
      }
      Season? se;
      Episode? ep;
      for (final s in all) {
        for (final e in s.episodes) {
          if (e.path == episodePath) {
            se = s;
            ep = e;
          }
        }
      }
      if (se == null && all.isNotEmpty) {
        se = all.first;
      }
      if (ep == null && se != null && se.episodes.isNotEmpty) {
        ep = se.episodes.first;
      }
      seasons = all;
      season = se;
      episode = ep;
      notifyListeners();
      if (ep != null) {
        await _playRel(ep.path, start: start);
      }
    } else {
      await _playRel(item.path, start: start);
    }
  }

  String _videoPath(String rel) => '${item!.category}/$rel';

  Future<double> _savedPosition(String rel) async {
    try {
      final j = await Api.instance
          .getJson('/api/get-progress', {'path': _videoPath(rel)});
      if (j['success'] == true) {
        final p = j['progress'] as Map;
        var pos = (p['position'] as num).toDouble();
        var dur = (p['duration'] as num?)?.toDouble() ?? 0;
        if (dur > 100000) {
          pos /= 1000;
          dur /= 1000;
        }
        if (pos > 10 && (dur <= 0 || pos / dur < 0.92)) {
          return pos;
        }
      }
    } catch (_) {}
    return 0;
  }

  Future<void> _playRel(String rel, {double start = 0}) async {
    final it = item;
    if (it == null) {
      return;
    }
    currentPath = rel;
    _resetSubs();
    _introStart = _introEnd = null;
    _introSkipped = false;
    _nextCancelled = false;
    _advancing = false;
    _blockForwardSeekUntil =
        DateTime.now().add(const Duration(milliseconds: 1500));
    _cues = [];
    _watchedSeconds = 0;
    _lastWatchSample = -1;
    _reUnlockChecked = false;
    _cpEpRecorded = false;
    if (_isCyberpunkEdgerunnersShow(it)) {
      unawaited(_loadSavedEpisodeWatched(rel));
    }
    subTriple.value = SubTriple.empty;
    nextProgress.value = null;
    final resume = start > 0 ? start : await _savedPosition(rel);
    if (item?.id != it.id || currentPath != rel) {
      return;
    }
    final baseStream = Api.instance.streamUrl(it.category, rel);
    final webStream = PlatformEnv.isWeb
        ? '$baseStream${baseStream.contains('?') ? '&' : '?'}web=1'
        : baseStream;
    await player.open(Media(webStream,
        httpHeaders: PlatformEnv.isWeb ? null : Api.instance.headers,
        start: Duration(seconds: resume.round())));
    await applyPrefs(force: true);
    _loadSubtitles(rel);
    _loadIntro();
    _loadComments();
  }

  Future<void> playEpisode(Season s, Episode e) async {
    saveProgress();
    season = s;
    episode = e;
    notifyListeners();
    await _playRel(e.path);
  }

  Future<void> playNext() async {
    final n = next;
    if (n == null) {
      return;
    }
    await playEpisode(n.season, n.episode);
  }

  Future<void> playPrevious() async {
    final p = previous;
    if (p == null) {
      return;
    }
    await playEpisode(p.season, p.episode);
  }

  void cancelNext() {
    _nextCancelled = true;
    nextProgress.value = null;
  }

  // -------------------------------------------------------------- playback

  void togglePlay() {
    final cast = CastService.instance;
    if (cast.isCasting) {
      final nextPlay = !playing;
      playing = nextPlay;
      notifyListeners();
      unawaited(cast.sendControl(nextPlay ? 'PLAY' : 'PAUSE'));
      return;
    }
    player.playOrPause();
  }

  void seekBy(int seconds) {
    if (_advancing) return;
    if (seconds > 0 && DateTime.now().isBefore(_blockForwardSeekUntil)) return;
    final target = position.value + Duration(seconds: seconds);
    final max = duration;
    final safeMax =
        (max > const Duration(seconds: 2) && item?.isTv == true && next != null)
            ? max - const Duration(seconds: 2)
            : max;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (safeMax > Duration.zero && target > safeMax ? safeMax : target);
    final cast = CastService.instance;
    if (cast.isCasting) {
      position.value = clamped;
      unawaited(cast.sendControl('SEEK', clamped.inMilliseconds / 1000.0));
    } else {
      player.seek(clamped);
    }
    position.value = clamped;
    syncIosPip();
    final sameWay =
        (_noteTimer?.isActive ?? false) && _noteAccum.sign == seconds.sign;
    _noteAccum = sameWay ? _noteAccum + seconds : seconds;
    seekNote.value = SeekNote(
        'Seeked ${_noteAccum > 0 ? '+' : ''}${_noteAccum}s', _noteAccum > 0);
    _noteTimer?.cancel();
    _noteTimer =
        Timer(const Duration(milliseconds: 1600), () => seekNote.value = null);
  }

  void toggleMute() {
    final p = PlayerPrefs.instance;
    if (p.volume == 0) {
      p.volume = _preMuteVolume == 0 ? 100 : _preMuteVolume;
    } else {
      _preMuteVolume = p.volume;
      p.volume = 0;
    }
    p.changed();
  }

  Future<void> stop() async {
    saveProgress();
    await player.stop();
    _clearComments();
    item = null;
    localFile = null;
    localTitle = null;
    seasons = [];
    season = null;
    episode = null;
    currentPath = '';
    _resetSubs();
    _cues = [];
    nextProgress.value = null;
    subtitleText.value = '';
    subTriple.value = SubTriple.empty;
    position.value = Duration.zero;
    syncIosPip(); // tears the PiP player down
    notifyListeners();
  }

  void saveProgress() {
    final it = item;
    if (it == null ||
        duration.inSeconds <= 0 ||
        currentPath.isEmpty ||
        it.category.isEmpty) {
      return;
    }
    Api.instance.saveProgress(
      videoPath: _videoPath(currentPath),
      title: title,
      position: position.value.inSeconds.toDouble(),
      duration: duration.inSeconds.toDouble(),
    );
    if ((_isResidentEvil2026Movie(it) ||
            _isSpiderMan2026Movie(it) ||
            _godfatherKeyFor(it) != null) &&
        _watchedSeconds > 0) {
      unawaited(_persistSavedWatched());
    }
    if (_isCyberpunkEdgerunnersShow(it) && _watchedSeconds > 0) {
      unawaited(_persistSavedEpisodeWatched(currentPath));
    }
  }

  String get _watchedPrefKey {
    final u = Api.instance.username.trim().toLowerCase();
    final gfSlug = item != null ? _godfatherKeyFor(item!) : null;
    final slug = gfSlug ??
        ((item != null && _isSpiderMan2026Movie(item!))
            ? 'spidey2026'
            : 're2026');
    return 'palmvibe_${slug}_watched_$u';
  }

  Future<void> _loadSavedWatched() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getDouble(_watchedPrefKey) ?? 0.0;
      if (saved > _watchedSeconds) _watchedSeconds = saved;
    } catch (_) {}
  }

  Future<void> _persistSavedWatched() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_watchedPrefKey, _watchedSeconds);
    } catch (_) {}
  }

  bool _isResidentEvil2026Movie(MediaItem it) {
    if (it.isTv) return false;
    final normPath = it.path.replaceAll('\\', '/').toLowerCase();
    final folder =
        normPath.split('/').where((s) => s.isNotEmpty).firstOrNull ?? '';
    return folder == 'resident evil 2026' ||
        it.title.trim().toLowerCase() == 'resident evil 2026';
  }

  void _checkResidentEvilUnlock({bool reachedEnd = false}) {
    final it = item;
    if (it == null || _reUnlockChecked || !_isResidentEvil2026Movie(it)) return;
    final total = duration.inSeconds.toDouble();
    if (total <= 60) return;
    final pos = position.value.inSeconds.toDouble();
    final nearEnd = reachedEnd || (pos / total) >= 0.94;
    if (!nearEnd) return;
    // Allow up to 3 minutes (180s) of scene skips, but require at least 85% watched
    final minRequired = math.max(total - 180.0, total * 0.85);
    if (_watchedSeconds < minRequired) return;
    _reUnlockChecked = true;
    final user = Api.instance.username.trim();
    if (user.isNotEmpty) {
      unawaited(
          PackUnlockStore.instance.unlock(user, 'resident_evil').then((newly) {
        if (newly) {
          flash('Unlocked: Resident Evil Theme Pack!',
              icon: Icons.workspace_premium_rounded);
        }
      }));
    }
  }

  String _epWatchedPrefKey(String rel) {
    final u = Api.instance.username.trim().toLowerCase();
    final ep = rel.replaceAll('\\', '/').trim().toLowerCase();
    return 'palmvibe_cp_ep_sec_${u}_$ep';
  }

  Future<void> _loadSavedEpisodeWatched(String rel) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getDouble(_epWatchedPrefKey(rel)) ?? 0.0;
      if (saved > _watchedSeconds) _watchedSeconds = saved;
    } catch (_) {}
  }

  Future<void> _persistSavedEpisodeWatched(String rel) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_epWatchedPrefKey(rel), _watchedSeconds);
    } catch (_) {}
  }

  bool _isCyberpunkEdgerunnersShow(MediaItem it) {
    if (!it.isTv) return false;
    final normPath = it.path.replaceAll('\\', '/').toLowerCase();
    final title = it.title.trim().toLowerCase();
    return normPath.contains('cyberpunk edgerunners') ||
        normPath.contains('cyberpunk: edgerunners') ||
        title == 'cyberpunk edgerunners' ||
        title == 'cyberpunk: edgerunners';
  }

  bool _isSpiderMan2026Movie(MediaItem it) {
    if (it.isTv) return false;
    final normPath = it.path.replaceAll('\\', '/').toLowerCase();
    final folder =
        normPath.split('/').where((s) => s.isNotEmpty).firstOrNull ?? '';
    final title = it.title.trim().toLowerCase();
    return folder == 'spider-man brand new day 2026' ||
        folder == 'spider-man: brand new day 2026' ||
        folder == 'spiderman brand new day 2026' ||
        title == 'spider-man brand new day 2026' ||
        title == 'spider-man: brand new day 2026' ||
        title == 'spiderman brand new day 2026';
  }

  String? _godfatherKeyFor(MediaItem it) {
    if (it.isTv) return null;
    return PackUnlockStore.canonicalGodfatherKey('${it.path} ${it.name}');
  }

  void _checkGodfatherUnlock({bool reachedEnd = false}) {
    final it = item;
    if (it == null || _gfUnlockChecked) return;
    final gfKey = _godfatherKeyFor(it);
    if (gfKey == null) return;
    final total = duration.inSeconds.toDouble();
    if (total <= 60) return;
    final pos = position.value.inSeconds.toDouble();
    final nearEnd = reachedEnd || (pos / total) >= 0.94;
    if (!nearEnd) return;
    final minRequired = math.max(total - 180.0, total * 0.85);
    if (_watchedSeconds < minRequired) return;
    _gfUnlockChecked = true;
    final user = Api.instance.username.trim();
    if (user.isNotEmpty) {
      unawaited(PackUnlockStore.instance
          .recordGodfatherMovie(user, gfKey)
          .then((newly) {
        final count = PackUnlockStore.instance.godfatherCompletedCount(user);
        if (newly) {
          flash('Unlocked: The Godfather Theme Pack!',
              icon: Icons.workspace_premium_rounded);
        } else {
          flash('Godfather Challenge: $count/3 completed',
              icon: Icons.local_movies_rounded);
        }
      }));
    }
  }

  void _checkSpiderManUnlock({bool reachedEnd = false}) {
    final it = item;
    if (it == null || _spUnlockChecked || !_isSpiderMan2026Movie(it)) return;
    final total = duration.inSeconds.toDouble();
    if (total <= 60) return;
    final pos = position.value.inSeconds.toDouble();
    final nearEnd = reachedEnd || (pos / total) >= 0.94;
    if (!nearEnd) return;
    final minRequired = math.max(total - 180.0, total * 0.85);
    if (_watchedSeconds < minRequired) return;
    _spUnlockChecked = true;
    final user = Api.instance.username.trim();
    if (user.isNotEmpty) {
      unawaited(
          PackUnlockStore.instance.unlock(user, 'spiderman').then((newly) {
        if (newly) {
          flash('Unlocked: Spider-Man Theme Pack!',
              icon: Icons.workspace_premium_rounded);
        }
      }));
    }
  }

  void _checkCyberpunkUnlock({bool reachedEnd = false}) {
    final it = item;
    if (it == null ||
        _cpEpRecorded ||
        currentPath.isEmpty ||
        !_isCyberpunkEdgerunnersShow(it)) {
      return;
    }
    final total = duration.inSeconds.toDouble();
    if (total <= 30) return;
    final pos = position.value.inSeconds.toDouble();
    final nearEnd = reachedEnd || (pos / total) >= 0.94;
    if (!nearEnd) return;
    final minRequired = math.max(total - 150.0, total * 0.85);
    if (_watchedSeconds < minRequired) return;

    _cpEpRecorded = true;
    final user = Api.instance.username.trim();
    if (user.isEmpty) return;

    int totalEps = 0;
    for (final s in seasons) {
      totalEps += s.episodes.length;
    }

    unawaited(PackUnlockStore.instance
        .recordCyberpunkEpisode(user, currentPath, totalEpisodes: totalEps)
        .then((unlockedPack) {
      final done = PackUnlockStore.instance.cyberpunkCompletedCount(user);
      final tot = PackUnlockStore.instance.cyberpunkTotalCount(user);
      if (unlockedPack) {
        flash('Unlocked: Cyberpunk Theme Pack!',
            icon: Icons.workspace_premium_rounded);
      } else if (tot > 0) {
        flash('Cyberpunk Challenge: $done/$tot episodes completed',
            icon: Icons.bolt_rounded);
      }
    }));
  }

  void _tick(Duration v) {
    _checkComments(v);
    final secNow = v.inMilliseconds / 1000.0;
    if (playing && !buffering) {
      if (_lastWatchSample >= 0) {
        final delta = secNow - _lastWatchSample;
        if (delta > 0 && delta <= 3.0) {
          _watchedSeconds += delta;
        }
      }
      _lastWatchSample = secNow;
    } else {
      _lastWatchSample = -1;
    }
    _checkResidentEvilUnlock();
    _checkSpiderManUnlock();
    _checkGodfatherUnlock();
    _checkCyberpunkUnlock();
    final it = item;
    _updateTriple(v);
    final p = PlayerPrefs.instance;
    if (p.autoSkip &&
        !_introSkipped &&
        _introStart != null &&
        _introEnd != null) {
      final s = v.inMilliseconds / 1000;
      if (_introEnd! > _introStart! &&
          s >= _introStart! &&
          s < _introEnd! - 1) {
        _introSkipped = true;
        player.seek(Duration(milliseconds: (_introEnd! * 1000).round()));
        flash('Skipped intro', icon: Icons.fast_forward_rounded);
      }
    }
    if (it != null &&
        it.isTv &&
        !isLocal &&
        duration > Duration.zero &&
        next != null &&
        !_nextCancelled) {
      final remaining = (duration - v).inMilliseconds / 1000.0;
      if (remaining <= nextWindow && remaining > 0) {
        nextProgress.value =
            (1 - remaining / nextWindow).clamp(0.0, 1.0).toDouble();
        if (remaining <= 0.7 && !_advancing) {
          _advancing = true;
          playNext();
        }
      } else if (nextProgress.value != null && remaining > nextWindow) {
        nextProgress.value = null;
      }
    }
  }

  void _onCompleted() {
    _checkResidentEvilUnlock(reachedEnd: true);
    _checkSpiderManUnlock(reachedEnd: true);
    _checkGodfatherUnlock(reachedEnd: true);
    _checkCyberpunkUnlock(reachedEnd: true);
    final it = item;
    if (it == null ||
        !it.isTv ||
        isLocal ||
        _nextCancelled ||
        _advancing ||
        next == null) {
      return;
    }
    _advancing = true;
    playNext();
  }

  // ------------------------------------------------------------- subtitles

  // ------------------------------------------------------ timestamp comments

  List<TimeComment> comments = [];
  final ValueNotifier<({TimeComment comment, int serial})?> commentPop =
      ValueNotifier(null);
  int _commentPopSerial = 0;

  void showCommentPop(TimeComment c) {
    commentPop.value = (comment: c, serial: ++_commentPopSerial);
  }

  /// true while a comment text field (drawer or seek-bar bubble) has the keyboard,
  /// so the player's single-key shortcuts stay quiet.
  final ValueNotifier<bool> commentTyping = ValueNotifier(false);
  final List<TimeComment> _cQueue = [];
  Timer? _cTimer;
  bool _cBusy = false;
  double _cLast = -1;

  Future<Map<String, dynamic>> _tc(String method, String path,
      {Map<String, dynamic>? body, Map<String, String>? query}) async {
    final uri = Api.instance.uri(path, query);
    final headers = {
      ...Api.instance.headers,
      if (method != 'GET') 'Content-Type': 'application/json',
    };
    final r = method == 'GET'
        ? await http
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 15))
        : await http
            .post(uri, headers: headers, body: jsonEncode(body ?? {}))
            .timeout(const Duration(seconds: 20));
    Map<String, dynamic> j = {};
    try {
      final d = jsonDecode(utf8.decode(r.bodyBytes));
      if (d is Map) j = Map<String, dynamic>.from(d);
    } catch (_) {}
    if (r.statusCode != 200 || j['success'] == false) {
      throw TcError('${j['error'] ?? 'The server answered ${r.statusCode}.'}');
    }
    return j;
  }

  void _clearComments() {
    comments = [];
    _cQueue.clear();
    _cTimer?.cancel();
    _cRecentIds.clear();
    _cBusy = false;
    _cLast = -1;
    commentPop.value = null;
  }

  String _normTcPath(String p) =>
      p.replaceAll('\\', '/').replaceAll(RegExp(r'^/+|/+$'), '');

  void _onCommentWsEvent(Map<String, dynamic> m) {
    final it = item;
    final rel = currentPath;
    if (it == null || rel.isEmpty || it.category.isEmpty) return;
    final type = '${m['type'] ?? ''}';
    if (type != 'timecomment_added' && type != 'timecomment_deleted') return;
    if (_normTcPath('${m['path'] ?? ''}') != _normTcPath(_videoPath(rel))) {
      return;
    }

    if (type == 'timecomment_deleted') {
      final deadId = '${m['id'] ?? ''}';
      if (deadId.isEmpty) return;
      final before = comments.length;
      comments = comments.where((c) => c.id != deadId).toList();
      _cQueue.removeWhere((c) => c.id == deadId);
      if (commentPop.value?.comment.id == deadId) commentPop.value = null;
      if (comments.length != before) notifyListeners();
      return;
    }

    final raw = m['comment'];
    if (raw is! Map) return;
    final me = Api.instance.username.trim().toLowerCase();
    final incoming = TimeComment.fromJson(
      Map<String, dynamic>.from(raw)
        ..['mine'] = '${raw['user'] ?? ''}'.trim().toLowerCase() == me,
    );
    if (incoming.id.isEmpty || comments.any((c) => c.id == incoming.id)) {
      return;
    }
    comments = [...comments, incoming]
      ..sort((a, b) => a.time.compareTo(b.time));
    notifyListeners();
  }

  Future<void> _refreshCommentsSilent() async {
    final it = item;
    final rel = currentPath;
    if (it == null || rel.isEmpty || it.category.isEmpty) return;
    try {
      final j = await _tc('GET', '/api/timecomments',
          query: {'path': _videoPath(rel)});
      if (item?.id != it.id || currentPath != rel) return;
      final list = [
        for (final c in (j['comments'] as List? ?? []))
          if (c is Map) TimeComment.fromJson(c)
      ]..sort((a, b) => a.time.compareTo(b.time));
      final oldIds = comments.map((c) => c.id).join('|');
      final newIds = list.map((c) => c.id).join('|');
      if (oldIds != newIds) {
        comments = list;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> _loadComments() async {
    _clearComments();
    final it = item;
    final rel = currentPath;
    if (it == null || rel.isEmpty || it.category.isEmpty) {
      notifyListeners();
      return;
    }
    try {
      final j = await _tc('GET', '/api/timecomments',
          query: {'path': _videoPath(rel)});
      if (item?.id != it.id || currentPath != rel) {
        return;
      }
      final list = [
        for (final c in (j['comments'] as List? ?? []))
          if (c is Map) TimeComment.fromJson(c)
      ];
      list.sort((a, b) => a.time.compareTo(b.time));
      comments = list;
      notifyListeners();
    } catch (_) {}
  }

  final Set<String> _cRecentIds = {};

  /// Called with every position update: queues the comments the video just passed.
  void _checkComments(Duration v) {
    final s = v.inMilliseconds / 1000.0;
    if (s <= 0.05 && _cLast > 1.0) return; // ignore transient 0s glitches
    final last = _cLast;
    _cLast = s;
    if (comments.isEmpty || !PlayerPrefs.instance.timeComments) return;
    if (last < 0) {
      for (final c in comments) {
        if ((c.time - s).abs() <= 0.6 && _cRecentIds.add(c.id)) {
          _cQueue.add(c);
          Timer(const Duration(seconds: 6), () => _cRecentIds.remove(c.id));
        }
      }
      _nextComment();
      return;
    }
    // a manual seek (forward or back) resets the recent guard
    if (s < last - 0.5 || s - last > 4.0) {
      _cRecentIds.clear();
      return;
    }
    for (final c in comments) {
      if (c.time >= last - 0.25 &&
          c.time <= s + 0.15 &&
          _cRecentIds.add(c.id)) {
        _cQueue.add(c);
        Timer(const Duration(seconds: 6), () => _cRecentIds.remove(c.id));
      }
    }
    _nextComment();
  }

  /// One bubble at a time: shown for a few seconds, then a 1 second pause.
  void _nextComment() {
    if (_cBusy || _cQueue.isEmpty) return;
    _cBusy = true;
    showCommentPop(_cQueue.removeAt(0));
    _cTimer?.cancel();
    _cTimer = Timer(const Duration(milliseconds: 4800), () {
      commentPop.value = null;
      _cTimer = Timer(const Duration(seconds: 1), () {
        _cBusy = false;
        _nextComment();
      });
    });
  }

  Future<String?> addComment(String text, bool friendsOnly, Duration at) async {
    if (item == null || currentPath.isEmpty) return 'Nothing is playing.';
    try {
      final j = await _tc('POST', '/api/timecomments', body: {
        'path': _videoPath(currentPath),
        'time': at.inMilliseconds / 1000.0,
        'text': text,
        'scope': friendsOnly ? 'friends' : 'public',
      });
      final c = j['comment'];
      if (c is Map) {
        final added = TimeComment.fromJson(c);
        // replace, not append: the live update may already have added it
        comments = [...comments.where((x) => x.id != added.id), added]
          ..sort((a, b) => a.time.compareTo(b.time));
        notifyListeners();
      }
      return null;
    } on TcError catch (e) {
      return e.message;
    } catch (_) {
      return 'Could not reach the server.';
    }
  }

  Future<String?> deleteComment(TimeComment c) async {
    if (item == null) return null;
    try {
      await _tc('POST', '/api/timecomments/delete',
          body: {'id': c.id, 'path': _videoPath(currentPath)});
      comments = comments.where((x) => x.id != c.id).toList();
      notifyListeners();
      return null;
    } on TcError catch (e) {
      return e.message;
    } catch (_) {
      return 'Could not reach the server.';
    }
  }

  static String _stem(String f) => f.replaceFirst(RegExp(r'\.[^.]+$'), '');

  Future<void> _loadSubtitles(String rel) async {
    final it = item;
    if (it == null) {
      return;
    }
    try {
      final j = await Api.instance.getJson(
          '/api/find-subtitles', {'category': it.category, 'path': rel});
      final list = (j['subtitles'] as List?) ?? [];
      final subs = [
        for (final s in list)
          SubOption(_stem('${s['name']}'),
              Api.instance.subtitleUrl(it.category, '${s['path']}'))
      ];
      subs.sort((a, b) => _natural(a.label, b.label));
      if (currentPath != rel) return;
      // a subtitle the user already imported or picked is never thrown away
      final keepUrl = (subIndex >= 0 && subIndex < subtitles.length)
          ? subtitles[subIndex].url
          : null;
      serverSubs = subs;
      _rebuildSubs();
      subIndex =
          keepUrl == null ? -1 : subtitles.indexWhere((s) => s.url == keepUrl);
      notifyListeners();
      if (keepUrl == null) {
        final pick = _autoSubtitle(rel);
        if (pick >= 0) selectSub(customSubs.length + pick);
      }
    } catch (_) {}
  }

  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

  /// Which server subtitle to turn on by itself: the one that belongs to what is playing
  /// (e.g. "Episode 3 - Bat Poop Crazy" -> "Episode 3 - Bat Poop Crazy_English.srt"),
  /// English first. If none carries the episode's name, the first English one. -1 = none.
  int _autoSubtitle(String rel) {
    bool english(SubOption s) {
      final l = s.label.toLowerCase();
      return l.contains('english') || l.contains('eng');
    }

    final stems = <String>{
      _norm(_stem(rel.split(RegExp(r'[\\/]')).last)),
      if (episode != null) _norm(episode!.name),
      if (episode != null) _norm(_stem(episode!.name)),
    }..remove('');

    bool belongs(SubOption s) {
      final ln = _norm(s.label);
      // short names too: "Episode 4_English" belongs to "Episode 4 - Some Title"
      final base = _norm(s.label.replaceAll(
          RegExp(r'english|\beng\b|\ben\b', caseSensitive: false), ''));
      if (base.length >= 3) {
        for (final st in stems) {
          if (!st.startsWith(base)) continue;
          // "episode4" must not match "episode40..."
          if (st.length == base.length ||
              int.tryParse(st[base.length]) == null ||
              int.tryParse(base[base.length - 1]) == null) {
            return true;
          }
        }
      }
      for (final st in stems) {
        final i = ln.indexOf(st);
        if (i < 0) continue;
        final end = i + st.length;
        // "episode3" must not match "episode30..."
        if (end >= ln.length ||
            int.tryParse(ln[end]) == null ||
            int.tryParse(st[st.length - 1]) == null) {
          return true;
        }
      }
      return false;
    }

    final mine = [
      for (var i = 0; i < serverSubs.length; i++)
        if (belongs(serverSubs[i])) i
    ];
    if (mine.isNotEmpty) {
      final en = mine.indexWhere((i) => english(serverSubs[i]));
      return en >= 0 ? mine[en] : mine.first;
    }
    return serverSubs.indexWhere(english);
  }

  void selectSub(int i) {
    subIndex = i;
    notifyListeners();
    final cast = CastService.instance;
    if (cast.isCasting) {
      unawaited(cast.sendControl('SUBTITLE', i));
      return;
    }
    if (i < 0) {
      player.setSubtitleTrack(SubtitleTrack.no());
      subtitleText.value = '';
      _cues = [];
      subTriple.value = SubTriple.empty;
    } else {
      final s = subtitles[i];
      player.setSubtitleTrack(SubtitleTrack.uri(s.url, title: s.label));
      _loadCues(s.url);
    }
  }

  void _rebuildSubs() => subtitles = [...customSubs, ...serverSubs];

  void _resetSubs() {
    customSubs = [];
    serverSubs = [];
    subtitles = [];
    subIndex = -1;
  }

  /// A subtitle file dropped on the player, or picked with "Select file".
  /// It joins the subtitle menu (at the top, under "Select file") and is used at once.
  void addLocalSubtitle(String path) {
    final name = path.split(RegExp(r'[\\/]')).last;
    final url = Uri.file(path).toString();
    var i = customSubs.indexWhere((s) => s.url == url);
    if (i < 0) {
      customSubs = [...customSubs, SubOption(_stem(name), url)];
      _rebuildSubs();
      i = customSubs.length -
          1; // custom files come first, so this is also its index in [subtitles]
    }
    notifyListeners();
    selectSub(i);
    flash('Subtitles loaded: ${customSubs[i].label}',
        icon: Icons.subtitles_rounded);
  }

  /// Opens a file window to choose a subtitle file.
  Future<void> pickSubtitleFile() async {
    try {
      // file_picker 13: pickFiles returns the list of picked files directly
      final List<PlatformFile> picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['srt', 'vtt', 'ass', 'ssa', 'sub'],
      );
      final path = picked.isEmpty ? null : picked.first.path;
      if (path != null) addLocalSubtitle(path);
    } catch (_) {
      flash('Could not open the file window',
          icon: Icons.error_outline_rounded);
    }
  }

  // The notch and mini player show the previous / current / next subtitle, so
  // the subtitle file is read and cut into cues here.
  Future<void> _loadCues(String url) async {
    _cues = [];
    subTriple.value = SubTriple.empty;
    try {
      final String raw;
      if (url.startsWith('file:')) {
        raw = await File.fromUri(Uri.parse(url)).readAsString();
      } else {
        final r = await http.get(Uri.parse(url), headers: Api.instance.headers);
        raw = utf8.decode(r.bodyBytes, allowMalformed: true);
      }
      final cues = _parseCues(raw);
      if (subIndex >= 0 &&
          subIndex < subtitles.length &&
          subtitles[subIndex].url == url) {
        _cues = cues;
        _updateTriple(position.value);
      }
    } catch (_) {}
  }

  static List<SubCue> _parseCues(String raw) {
    final text = raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceFirst('\uFEFF', '');
    final re = RegExp(
        r'(\d+):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d+):(\d{2}):(\d{2})[,.](\d{1,3})');
    final out = <SubCue>[];
    for (final block in text.split(RegExp(r'\n\s*\n'))) {
      final lines = block.split('\n');
      final idx = lines.indexWhere((l) => re.hasMatch(l));
      if (idx < 0) continue;
      final m = re.firstMatch(lines[idx])!;
      Duration d(int g) => Duration(
            hours: int.parse(m.group(g)!),
            minutes: int.parse(m.group(g + 1)!),
            seconds: int.parse(m.group(g + 2)!),
            milliseconds: int.parse(m.group(g + 3)!.padRight(3, '0')),
          );
      final body = lines
          .skip(idx + 1)
          .join(' ')
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .replaceAll(RegExp(r'\{[^}]*\}'), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (body.isNotEmpty) out.add(SubCue(d(1), d(5), body));
    }
    out.sort((a, b) => a.start.compareTo(b.start));
    return out;
  }

  void _updateTriple(Duration pos) {
    if (subIndex < 0) {
      if (subTriple.value != SubTriple.empty) subTriple.value = SubTriple.empty;
      return;
    }
    if (_cues.isEmpty) {
      subTriple.value =
          SubTriple('', subtitleText.value.replaceAll('\n', ' '), '');
      return;
    }
    final eff = pos -
        Duration(milliseconds: (PlayerPrefs.instance.subDelay * 1000).round());
    var lo = 0, hi = _cues.length - 1, idx = -1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      if (_cues[mid].start <= eff) {
        idx = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    var prev = '', cur = '', nxt = '';
    if (idx >= 0 && eff < _cues[idx].end) {
      cur = _cues[idx].text;
      if (idx > 0) prev = _cues[idx - 1].text;
      if (idx + 1 < _cues.length) nxt = _cues[idx + 1].text;
    } else {
      if (idx >= 0) prev = _cues[idx].text;
      if (idx + 1 < _cues.length) nxt = _cues[idx + 1].text;
    }
    final changed = subTriple.value.current != cur;
    subTriple.value = SubTriple(prev, cur, nxt);
    if (changed) syncIosPip();
  }

  /// Intro start/end saved in the show's metadata.json (episodes[].intro).
  Future<void> _loadIntro() async {
    final it = item;
    if (it == null || !it.isTv || episode == null) return;
    final name = episode!.name;
    try {
      final j = await Api.instance.getJson(
          '/api/movie-assets', {'category': it.category, 'path': it.path});
      final meta = j['metadata'];
      final eps = meta is Map ? meta['episodes'] : null;
      if (eps is! List) return;
      for (final e in eps) {
        if (e is Map && '${e['title']}' == name && e['intro'] is Map) {
          _introStart = ((e['intro'] as Map)['start'] as num?)?.toDouble();
          _introEnd = ((e['intro'] as Map)['end'] as num?)?.toDouble();
        }
      }
    } catch (_) {}
  }
}

// ============================================================ shared widgets

/// Remembers where on screen a video is drawn, so the notch can fly the live
/// video in from (and back out to) that spot.
class RectReporter extends StatefulWidget {
  const RectReporter({super.key, required this.child});
  final Widget child;

  @override
  State<RectReporter> createState() => _RectReporterState();
}

class _RectReporterState extends State<RectReporter> {
  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ro = context.findRenderObject();
      if (ro is RenderBox && ro.attached && ro.hasSize) {
        DesktopNotch.instance.sourceRect =
            ro.localToGlobal(Offset.zero) & ro.size;
      }
    });
    return widget.child;
  }
}

/// A round button that looks like frosted glass.
class GlassCircle extends StatefulWidget {
  const GlassCircle(
      {super.key,
      required this.size,
      required this.child,
      required this.onTap});
  final double size;
  final Widget child;
  final VoidCallback onTap;

  @override
  State<GlassCircle> createState() => _GlassCircleState();
}

class _GlassCircleState extends State<GlassCircle> {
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
          scale: _hover ? 1.07 : 1,
          duration: const Duration(milliseconds: 140),
          child: ClipOval(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: Container(
                width: widget.size,
                height: widget.size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Colors.white.withAlpha(_hover ? 84 : 62),
                      _accent.withAlpha(_hover ? 74 : 52)
                    ],
                  ),
                  border:
                      Border.all(color: Colors.white.withAlpha(90), width: 1.4),
                ),
                child: Center(child: widget.child),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HoverGlassOval extends StatefulWidget {
  const _HoverGlassOval({required this.child});
  final Widget child;

  @override
  State<_HoverGlassOval> createState() => _HoverGlassOvalState();
}

class _HoverGlassOvalState extends State<_HoverGlassOval> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: AnimatedScale(
        scale: _hover ? 1.07 : 1,
        duration: const Duration(milliseconds: 140),
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    Colors.white.withAlpha(_hover ? 84 : 62),
                    _accent.withAlpha(_hover ? 74 : 52),
                  ],
                ),
                border:
                    Border.all(color: Colors.white.withAlpha(90), width: 1.4),
              ),
              child: Center(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: widget.child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GlassPill extends StatelessWidget {
  const _GlassPill({required this.text, this.icon});
  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
          decoration: BoxDecoration(
            color: Colors.black.withAlpha(110),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: Colors.white.withAlpha(40)),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (icon != null) ...[
              Icon(icon, size: 20, color: _accent),
              const SizedBox(width: 10)
            ],
            Text(text, style: bodyStyle(15, weight: FontWeight.w800)),
          ]),
        ),
      ),
    );
  }
}

/// Subtitle on the video. Glass: iOS-style tinted frosted box. Glass off: the
/// plain default look, a black rectangle behind white text.
class _SubtitleBubble extends StatelessWidget {
  const _SubtitleBubble(
      {required this.text,
      required this.fontSize,
      required this.color,
      required this.glass});
  final String text;
  final double fontSize;
  final Color color;
  final bool glass;

  @override
  Widget build(BuildContext context) {
    if (!glass) {
      return Container(
        padding: EdgeInsets.symmetric(
            horizontal: fontSize * 0.45, vertical: fontSize * 0.15),
        color: Colors.black.withAlpha(205),
        child: Text(text,
            textAlign: TextAlign.center,
            style: bodyStyle(fontSize, weight: FontWeight.w600, height: 1.2)),
      );
    }
    final radius = BorderRadius.circular(fontSize * 0.55);
    final box = Container(
      padding: EdgeInsets.symmetric(
          horizontal: fontSize * 0.75, vertical: fontSize * 0.38),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_glassA, color.withAlpha(52)],
        ),
        borderRadius: radius,
        border: Border.all(color: _glassBorder, width: 1.4),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: bodyStyle(fontSize, weight: FontWeight.w800, height: 1.2),
      ),
    );
    return ClipRRect(
      borderRadius: radius,
      child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18), child: box),
    );
  }
}

/// A glass ball drops from the top, overshoots and settles, then widens into a
/// capsule that reveals [child]. visible = false plays it all backwards: the
/// content fades, the capsule narrows to a ball, and the ball whooshes out
/// through the top.
class DropBubble extends StatefulWidget {
  const DropBubble({
    super.key,
    required this.visible,
    required this.width,
    required this.height,
    required this.child,
    this.ball = 56,
    this.radius = 24,
    this.gap = 18,
  });
  final bool visible;
  final double width, height, ball, radius, gap;
  final Widget child;

  @override
  State<DropBubble> createState() => _DropBubbleState();
}

class _DropBubbleState extends State<DropBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1250),
    reverseDuration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.visible) _c.forward();
  }

  @override
  void didUpdateWidget(DropBubble old) {
    super.didUpdateWidget(old);
    if (widget.visible != old.visible) {
      widget.visible ? _c.forward() : _c.reverse();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  double _seg(double t, double a, double b) =>
      ((t - a) / (b - a)).clamp(0.0, 1.0).toDouble();

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) {
        final t = _c.value;
        if (t <= 0) return const SizedBox.shrink();
        final drop = Curves.easeOutBack
            .transform(_seg(t, 0, 0.36)); // goes a bit too far, comes back
        final grow = Curves.easeInOutCubic.transform(_seg(t, 0.40, 0.74));
        final show = Curves.easeIn.transform(_seg(t, 0.70, 0.92));
        final w = lerpDouble(widget.ball, widget.width, grow)!;
        final h = lerpDouble(widget.ball, widget.height, grow)!;
        final r = lerpDouble(widget.ball / 2, widget.radius, grow)!;
        final y = lerpDouble(-(widget.ball + 10), widget.gap, drop)!;
        final radius = BorderRadius.circular(r);
        return IgnorePointer(
          ignoring: !widget.visible,
          child: Align(
            alignment: Alignment.topCenter,
            child: Transform.translate(
              offset: Offset(0, y),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: radius,
                ),
                child: ClipRRect(
                  borderRadius: radius,
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      width: w,
                      height: h,
                      decoration: BoxDecoration(
                        borderRadius: radius,
                        gradient: _glassGradient,
                        border: Border.all(color: _glassBorder, width: 1.4),
                      ),
                      child: Opacity(
                        opacity: show,
                        child: ClipRect(
                          child: OverflowBox(
                            alignment: Alignment.center,
                            minWidth: 0,
                            minHeight: 0,
                            maxWidth: widget.width,
                            maxHeight: widget.height,
                            child: SizedBox(
                                width: widget.width,
                                height: widget.height,
                                child: widget.child),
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
      },
    );
  }
}

/// Volume / delay / info message: a glass ball drops in, widens around the text,
/// then the text fades, it narrows back to a ball and whooshes out the top.
class _HudNotch extends StatefulWidget {
  const _HudNotch({required this.hub});
  final PlayerHub hub;

  @override
  State<_HudNotch> createState() => _HudNotchState();
}

class _HudNotchState extends State<_HudNotch> {
  HudMsg? _msg;
  bool _visible = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    widget.hub.hud.addListener(_onMsg);
  }

  @override
  void dispose() {
    widget.hub.hud.removeListener(_onMsg);
    _timer?.cancel();
    super.dispose();
  }

  void _onMsg() {
    final m = widget.hub.hud.value;
    if (m == null) return;
    _timer?.cancel();
    setState(() {
      _msg = m;
      _visible = true;
    });
    _timer = Timer(const Duration(milliseconds: 2300), () {
      if (mounted) setState(() => _visible = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final m = _msg;
    if (m == null) return const SizedBox.shrink();
    final tp = TextPainter(
      text:
          TextSpan(text: m.text, style: bodyStyle(15, weight: FontWeight.w800)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final full = 22 + 22 + 10 + tp.width + 22;
    return Positioned.fill(
      child: DropBubble(
        visible: _visible,
        width: full,
        height: 44,
        ball: 44,
        radius: 22,
        gap: 18,
        child: Center(
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(m.icon, size: 22, color: Colors.white),
            const SizedBox(width: 10),
            Text(m.text,
                style: bodyStyle(15, weight: FontWeight.w800), maxLines: 1),
          ]),
        ),
      ),
    );
  }
}

/// Purple glass (primary) or white glass (secondary) button.
class _GlassButton extends StatefulWidget {
  const _GlassButton(
      {required this.label, required this.onTap, required this.purple});
  final String label;
  final VoidCallback onTap;
  final bool purple;

  @override
  State<_GlassButton> createState() => _GlassButtonState();
}

class _GlassButtonState extends State<_GlassButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final colors = widget.purple
        ? [
            _accent.withAlpha(_hover ? 235 : 205),
            _accent.withAlpha(_hover ? 170 : 130)
          ]
        : [
            Colors.white.withAlpha(_hover ? 120 : 92),
            Colors.white.withAlpha(_hover ? 70 : 46)
          ];
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _hover ? 1.05 : 1,
          duration: const Duration(milliseconds: 140),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: colors),
                  border: Border.all(
                      color: Colors.white.withAlpha(widget.purple ? 110 : 150),
                      width: 1.2),
                ),
                child: Text(widget.label,
                    style: bodyStyle(14, weight: FontWeight.w800)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// What the "up next" capsule reveals inside itself.
class _NextContent extends StatelessWidget {
  const _NextContent({
    required this.progress,
    required this.title,
    required this.thumb,
    required this.onPlay,
    required this.onCancel,
  });

  final double progress;
  final String title;
  final String thumb;
  final VoidCallback onPlay;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final parts = splitEpisode(title);
    return Stack(children: [
      // the countdown fills in from the left
      Positioned.fill(
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: progress),
          duration: const Duration(milliseconds: 300),
          builder: (context, v, _) => Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(
              widthFactor: v.clamp(0.0, 1.0),
              child: SizedBox.expand(
                  child: ColoredBox(color: Colors.white.withAlpha(40))),
            ),
          ),
        ),
      ),
      Builder(builder: (context) {
        final isPhone = MediaQuery.of(context).size.width < 780;
        return Padding(
          padding:
              EdgeInsets.fromLTRB(isPhone ? 10 : 18, 10, isPhone ? 10 : 22, 10),
          child: Row(children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(isPhone ? 10 : 12),
              child: SizedBox(
                width: isPhone ? 84 : 128,
                height: isPhone ? 52 : 72,
                child: Image.network(thumb,
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        const ColoredBox(color: Colors.black38)),
              ),
            ),
            SizedBox(width: isPhone ? 10 : 16),
            Expanded(
              child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                        parts.label.isEmpty
                            ? 'Up next'
                            : 'Up next, ${parts.label}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(isPhone ? 11 : 12,
                            color: Colors.white70, weight: FontWeight.w700)),
                    const SizedBox(height: 2),
                    Text(parts.title,
                        maxLines: isPhone ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(isPhone ? 13 : 16,
                            weight: FontWeight.w800)),
                  ]),
            ),
            SizedBox(width: isPhone ? 8 : 12),
            _GlassButton(
                label: isPhone ? 'Play' : 'Play now',
                onTap: onPlay,
                purple: true),
            SizedBox(width: isPhone ? 6 : 10),
            _GlassButton(
                label: isPhone ? '✕' : 'Cancel',
                onTap: onCancel,
                purple: false),
          ]),
        );
      }),
    ]);
  }
}

// ================================================================== screen

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.item,
    this.episodePath,
    this.startSeconds = 0,
    this.localFile,
    this.localTitle,
    this.progressPath,
  });

  final MediaItem item;
  final String? episodePath;
  final double startSeconds;
  final String? localFile;
  final String? localTitle;

  /// For downloaded files: the file's path on the server, so progress is saved there.
  final String? progressPath;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  bool get _hasEpisodes => item.isTv && !hub.isLocal && hub.seasons.isNotEmpty;
  bool get _typing {
    if (hub.commentTyping.value) return true;
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    bool found = false;
    ctx.visitAncestorElements((el) {
      if (el.widget is EditableText) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  double get _drawerH {
    if (!_compactUi(context)) return kEpisodesH;
    final mq = MediaQuery.of(context);
    return math.min(200.0 + mq.padding.bottom, mq.size.height * 0.75);
  }

  final PlayerHub hub = PlayerHub.instance;
  final PlayerPrefs prefs = PlayerPrefs.instance;
  final DesktopNotch notch = DesktopNotch.instance;
  final SeekUi _seekUi = SeekUi();
  late final AnimationController _drawer = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 320));
  late final AnimationController _bob = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1400))
    ..repeat(reverse: true);
  late final AnimationController _fanAnim = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 300));

  Timer? _hideTimer;
  Timer? _flashTimer;
  bool _controlsVisible = true;
  bool _fullscreen = false;
  bool _dropping = false;
  bool _seeking = false;
  bool _drawerDragging = false;
  final FocusNode _mainFocus = FocusNode();
  bool _fanOpen = false;
  double _tapDx = 0;
  DateTime? _lastTapAt;
  double _lastTapX = 0;
  Timer? _singleTapTimer;
  int _flashSide = 0; // -1 left, 1 right
  int _flashSeconds = 0;
  int _flashSerial = 0;
  final ValueNotifier<int> _flashTick = ValueNotifier<int>(0);
  DateTime _btnDown = DateTime.fromMillisecondsSinceEpoch(0);
  int _holdSide = 0; // -1 = 2x rewind, 1 = 2x speed, 0 = none
  double _preHoldRate = 1.0;
  Timer? _rewindHoldTimer;
  double _hDragStartX = 0;
  double _hDragAccum = 0;
  bool _hDragTouch = false;

  void _startHold(double dx, double width) {
    if (!hub.hasMedia) return;
    _singleTapTimer?.cancel();
    _stopHold();
    if (dx >= width * 0.5) {
      _preHoldRate = prefs.speed;
      setState(() => _holdSide = 1);
      if (!hub.playing) hub.player.play();
      hub.player.setRate(2.0);
    } else {
      setState(() => _holdSide = -1);
      _rewindHoldTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!mounted || _holdSide != -1) return;
        final target = hub.position.value - const Duration(milliseconds: 400);
        hub.player.seek(target < Duration.zero ? Duration.zero : target);
      });
    }
  }

  void _stopHold() {
    _rewindHoldTimer?.cancel();
    _rewindHoldTimer = null;
    if (_holdSide == 1) {
      hub.player.setRate(_preHoldRate);
    }
    if (_holdSide != 0 && mounted) {
      setState(() => _holdSide = 0);
    } else {
      _holdSide = 0;
    }
  }

  void _enterImmersive() {
    if (!PlatformEnv.isDesktop) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
  }

  void _exitImmersive() {
    if (!PlatformEnv.isDesktop) {
      SystemChrome.setPreferredOrientations(const []);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _enterImmersive();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _exitImmersive();
    }
  }

  MediaItem get item => widget.item;
  bool get _canDrawer => _hasEpisodes;

  void _onFocusChange() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _enterImmersive();
    HardwareKeyboard.instance.addHandler(_onPlayerKey);
    FocusManager.instance.addListener(_onFocusChange);
    hub.isPlayerOpen = true;
    _wasCasting = CastService.instance.isCasting;
    CastService.instance.addListener(_onCastChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      hub.refresh();
      hub.open(
        item: widget.item,
        episodePath: widget.episodePath,
        start: widget.startSeconds,
        localFile: widget.localFile,
        localTitle: widget.localTitle,
        progressPath: widget.progressPath,
      );
    });
    _poke();
  }

  @override
  void deactivate() {
    _exitImmersive();
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _exitImmersive();
    HardwareKeyboard.instance.removeHandler(_onPlayerKey);
    FocusManager.instance.removeListener(_onFocusChange);
    _hideTimer?.cancel();
    _flashTimer?.cancel();
    _singleTapTimer?.cancel();
    _rewindHoldTimer?.cancel();
    _flashTick.dispose();
    _drawer.dispose();
    CastService.instance.removeListener(_onCastChange);
    _bob.dispose();
    _mainFocus.dispose();
    _fanAnim.dispose();
    _seekUi.dispose();
    if (_fullscreen) {
      windowManager.setFullScreen(false);
    }
    hub.isPlayerOpen = false;
    hub.routeTransitioning = false;
    hub.routePopping = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => hub.refresh());
    super.dispose();
  }

  // ------------------------------------------------------------- controls UI

  /// The UI hides itself a few seconds after the last mouse move or key press.
  void _setControlsVisible(bool v) {
    if (_controlsVisible == v) return;
    setState(() => _controlsVisible = v);
    hub.controlsVisible.value = v;
  }

  void _poke() {
    _hideTimer?.cancel();
    _setControlsVisible(true);
    _hideTimer = Timer(const Duration(milliseconds: 3500), () {
      if (mounted &&
          !_seeking &&
          !_drawerDragging &&
          !_fanOpen &&
          !CastService.instance.isCasting &&
          _drawer.value < 0.05) {
        _setControlsVisible(false);
      }
    });
  }

  bool _wasCasting = false;

  /// Starting or ending a cast brings the controls back. While casting they
  /// only hide on a tap; afterwards they hide by themselves again.
  void _onCastChange() {
    final casting = CastService.instance.isCasting;
    if (!mounted || casting == _wasCasting) return;
    _wasCasting = casting;
    _poke();
  }

  void _toggleControls() {
    if (_fanOpen) {
      _setFan(false);
      return;
    }
    if (_controlsVisible) {
      _hideTimer?.cancel();
      _setControlsVisible(false);
    } else {
      _poke();
    }
  }

  Future<void> _toggleFullscreen() async {
    _fullscreen = !_fullscreen;
    await windowManager.setFullScreen(_fullscreen);
    if (mounted) setState(() {});
  }

  /// Back button / Esc: stop the video and leave.
  void _quit() {
    hub.stop();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  /// Back button / Esc: with the mini toggle on, keep playing in the mini
  /// player; otherwise stop the video and leave.
  void _back() {
    if (hub.miniOnBack) {
      _hideTimer?.cancel();
      if (_controlsVisible) setState(() => _controlsVisible = false);
      hub.routeTransitioning = true;
      hub.routePopping = true;
      hub.isPlayerOpen = false;
      hub.refresh();
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } else {
      _quit();
    }
  }

  void _setFan(bool v) {
    if (_fanOpen == v) return;
    setState(() => _fanOpen = v);
    if (v) {
      _hideTimer?.cancel();
      _fanAnim.forward();
    } else {
      _fanAnim.reverse();
      _poke();
    }
  }

  Widget _fanBtn(IconData i, String tip, VoidCallback onTap, {Color? color}) =>
      _topGlass(i, tip, onTap, color: color);

  /// One size, one glass look for every button in the top-right group.
  Widget _topGlass(IconData i, String tip, VoidCallback onTap,
          {Color? color}) =>
      Tooltip(
        message: tip,
        child: GlassCircle(
          size: 44,
          onTap: () {
            _btnDown = DateTime.now();
            onTap();
          },
          child: Icon(i, size: 22, color: color ?? Colors.white),
        ),
      );

  /// The "more" button.
  Widget _moreFan() {
    return _topGlass(_fanOpen ? Icons.close_rounded : Icons.more_horiz_rounded,
        _fanOpen ? 'Close' : 'More', () => _setFan(!_fanOpen));
  }

  /// The bubbles that fan out below / left of the "more" button.
  Widget _fanLayer() {
    final items = <Widget>[
      _HoverGlassOval(child: _subtitleMenu()),
      if (!hub.isLocal)
        _fanBtn(
            CastService.instance.isCasting
                ? Icons.close_rounded
                : Icons.cast_rounded,
            CastService.instance.isCasting ? 'Stop casting' : 'Cast', () {
          _setFan(false);
          if (CastService.instance.isCasting) {
            unawaited(CastService.instance.stopCasting());
          } else {
            _openCast();
          }
        }, color: CastService.instance.isCasting ? _accent : null),
      _fanBtn(
          Icons.picture_in_picture_alt_rounded,
          hub.miniOnBack
              ? 'Back minimizes to mini player (on)'
              : 'Back exits the player (off)', () {
        hub.miniOnBack = !hub.miniOnBack;
        notch.saveMiniOnBack(hub.miniOnBack);
        hub.refresh();
        hub.flash(
            hub.miniOnBack ? 'Back button: mini player' : 'Back button: exit',
            icon: Icons.picture_in_picture_alt_rounded);
      }, color: hub.miniOnBack ? _accent : null),
      _fanBtn(Icons.accessibility_new_rounded, 'Accessibility', () {
        _setFan(false);
        showAccessibilityPanel(context, onReport: _report);
      }),
    ];
    const r = 88.0;
    const boxW = 184.0;
    const boxH = 180.0;
    const bx = boxW - 22; // centre of the "more" button inside the box
    const by = 22.0;
    final n = items.length;
    final isPhone = MediaQuery.of(context).size.width < 780;
    final rightOffset = PlatformEnv.isDesktop
        ? (isPhone ? 174.0 : 186.0)
        : (isPhone ? 66.0 : 78.0);
    return Positioned(
      top: PlatformEnv.isDesktop ? 14 : MediaQuery.of(context).padding.top + 12,
      right: rightOffset,
      child: AnimatedBuilder(
        animation: _fanAnim,
        builder: (context, _) {
          final t = _fanAnim.value;
          if (t <= 0.001) return const SizedBox.shrink();
          return IgnorePointer(
            ignoring: !_fanOpen,
            child: SizedBox(
              width: boxW,
              height: boxH,
              child: Stack(children: [
                for (var i = 0; i < n; i++)
                  Builder(builder: (_) {
                    final ang =
                        (n == 1 ? 0.0 : 90.0 * i / (n - 1)) * math.pi / 180;
                    final local =
                        ((t - 0.1 * i) / 0.7).clamp(0.0, 1.0).toDouble();
                    final e =
                        math.max(0.0, Curves.easeOutBack.transform(local));
                    final tx = bx - r * math.sin(ang);
                    final ty = by + r * math.cos(ang);
                    final cx = bx + (tx - bx) * e;
                    final cy = by + (ty - by) * e;
                    return Positioned(
                      left: cx - 22,
                      top: cy - 22,
                      child: Opacity(
                        opacity: local,
                        child: Transform.scale(scale: e, child: items[i]),
                      ),
                    );
                  }),
              ]),
            ),
          );
        },
      ),
    );
  }

  void _skip(int seconds, {bool bubble = true}) {
    hub.seekBy(seconds);
    if (!bubble) return;
    final side = seconds < 0 ? -1 : 1;
    if (_flashSide == side && (_flashTimer?.isActive ?? false)) {
      _flashSeconds += seconds;
    } else {
      _flashSeconds = seconds;
    }
    _flashSide = side;
    _flashSerial++;
    _flashTick.value++;
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 800), () {
      if (!mounted) return;
      _flashSide = 0;
      _flashTick.value++;
    });
  }

  void _doubleTap(double width) {
    if (_tapDx < width * 0.4) {
      _skip(-10);
    } else if (_tapDx > width * 0.6) {
      _skip(10);
    } else {
      _toggleFullscreen();
    }
  }

  void _volume(int dir, {int step = 10}) {
    prefs.stepVolume(dir, step: step);
    hub.flash('Volume ${prefs.volume}%',
        icon: prefs.volume == 0
            ? Icons.volume_off_rounded
            : Icons.volume_up_rounded);
  }

  /// + / - : playback speed in steps of 0.1 (x1.0 -> x1.1 -> x1.2 ...).
  void _speed(int dir) {
    final next = ((((prefs.speed * 10).round()) + dir) / 10.0)
        .clamp(0.5, 4.0)
        .toDouble();
    prefs.speed = next;
    prefs.changed();
    hub.flash('Speed x${next.toStringAsFixed(1)}', icon: Icons.speed_rounded);
  }

  /// M : mute / unmute.
  void _muteKey() {
    hub.toggleMute();
    hub.flash(hub.isMuted ? 'Muted' : 'Volume ${prefs.volume}%',
        icon: hub.isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded);
  }

  /// P : pin / unpin (same as the pin button at the top).
  void _pinKey() {
    notch.togglePinned();
    hub.flash(notch.pinned ? 'Pinned' : 'Unpinned',
        icon: notch.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined);
  }

  void _delay(double step) {
    prefs.stepDelay(step < 0 ? -1 : 1, step: 0.1);
    final d = prefs.subDelay;
    hub.flash('Subtitle delay ${d >= 0 ? '+' : ''}${d.toStringAsFixed(1)}s',
        icon: Icons.subtitles_rounded);
  }

  /// W raises, S lowers the subtitles by 2 (shown in the same capsule as the volume).
  void _subHeight(int step) {
    var h = prefs.subHeight + step;
    if (h < 0) h = 0;
    if (h > 100) h = 100;
    prefs.subHeight = h;
    prefs.changed();
    hub.flash('Subtitle height ${prefs.subHeight.round()}',
        icon: Icons.height_rounded);
  }

  /// Mouse wheel controls the volume, like VLC.
  void _onSignal(PointerSignalEvent e) {
    if (e is PointerScrollEvent && _drawer.value < 0.5) {
      _volume(e.scrollDelta.dy < 0 ? 1 : -1, step: 10);
    }
  }

  void _closeDrawer() {
    _mainFocus.requestFocus();
    _drawer.animateTo(0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic);
  }

  Future<void> _report() async {
    final res = await showDialog<({String type, String details})>(
      context: context,
      barrierColor: Colors.black38,
      builder: (_) => const _ReportDialog(),
    );
    if (res == null || !mounted) return;
    final now = DateTime.now();
    try {
      await Api.instance.postJson('/api/report', {
        'issueType': res.type,
        if (res.details.isNotEmpty) 'details': res.details,
        'title': hub.title,
        'date': '${now.year}-${now.month}-${now.day}',
        'time': '${now.hour}:${now.minute.toString().padLeft(2, '0')}',
      });
      hub.flash('Thanks, the issue was reported',
          icon: Icons.check_circle_rounded);
    } catch (_) {
      hub.flash('Could not send the report', icon: Icons.error_outline_rounded);
    }
  }

  Future<void> _openCast() async {
    final cast = CastService.instance;
    unawaited(cast.start());
    var loading = true;
    var devices = <String>[];
    var startedFetch = false;

    final choice = await showDialog<String>(
      context: context,
      barrierColor: Colors.black38,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          if (!startedFetch) {
            startedFetch = true;
            cast.fetchSameWifiDevices().then((found) {
              if (ctx.mounted) {
                setD(() {
                  devices = found;
                  loading = false;
                });
              }
            });
          }
          return Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(26),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  width: 380,
                  padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(26),
                    gradient: _glassGradient,
                    border: Border.all(color: _glassBorder, width: 1.4),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(children: [
                        Expanded(
                            child: Text('Cast to a device',
                                style: displayStyle(19))),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ]),
                      const SizedBox(height: 12),
                      if (loading)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 18),
                          child: Column(
                            children: [
                              const SizedBox(
                                width: 26,
                                height: 26,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2.6, color: _accent),
                              ),
                              const SizedBox(height: 12),
                              Text('Looking for devices...',
                                  style: bodyStyle(14,
                                      weight: FontWeight.w700,
                                      color: Colors.white)),
                              const SizedBox(height: 4),
                              Text(
                                'Make sure your device is connected to the same Wi-Fi.',
                                textAlign: TextAlign.center,
                                style: bodyStyle(12.5, color: Colors.white70),
                              ),
                            ],
                          ),
                        )
                      else ...[
                        if (devices.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 14),
                            child: Column(
                              children: [
                                Text('No devices found nearby.',
                                    style: bodyStyle(14,
                                        weight: FontWeight.w700,
                                        color: Colors.white)),
                                const SizedBox(height: 4),
                                Text(
                                  'Make sure your device is connected to the same Wi-Fi.',
                                  textAlign: TextAlign.center,
                                  style: bodyStyle(12.5, color: Colors.white70),
                                ),
                              ],
                            ),
                          ),
                        for (final d in devices)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(14),
                              onTap: () => Navigator.pop(ctx, d),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 16, vertical: 13),
                                decoration: BoxDecoration(
                                  color: Colors.black.withAlpha(55),
                                  borderRadius: BorderRadius.circular(14),
                                  border: Border.all(color: Colors.white24),
                                ),
                                child: Row(children: [
                                  const Icon(Icons.cast_rounded, size: 20),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Text(d,
                                        style: bodyStyle(15,
                                            weight: FontWeight.w700)),
                                  ),
                                ]),
                              ),
                            ),
                          ),
                      ],
                      if (cast.isCasting)
                        InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: () => Navigator.pop(ctx, '_stop'),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 13),
                            decoration: BoxDecoration(
                              color: const Color(0x663A1010),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: Colors.redAccent),
                            ),
                            child: Text('Stop casting',
                                textAlign: TextAlign.center,
                                style: bodyStyle(15,
                                    weight: FontWeight.w800,
                                    color: Colors.redAccent)),
                          ),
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
    if (choice == null) return;
    try {
      if (choice == '_stop') {
        await cast.stopCasting();
      } else {
        await cast.startCasting(
          targetDevice: choice,
          item: item,
          relPath: hub.currentPath,
          positionSec: hub.position.value.inMilliseconds / 1000.0,
          title: hub.title,
        );
      }
    } catch (_) {
      hub.flash('Casting failed', icon: Icons.error_outline_rounded);
    }
  }

  // ------------------------------------------------------------------ build

  bool _onPlayerKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return false;

    final kb = HardwareKeyboard.instance;
    final key = event.logicalKey;
    final svc = SocialService.instance;

    if (kb.isControlPressed && svc.panelOpen.value && svc.currentChat != null) {
      if (key == LogicalKeyboardKey.keyF) {
        svc.chatSearchTrigger.value++;
        return true;
      }
      if (key == LogicalKeyboardKey.keyR) {
        svc.chatReplyTrigger.value++;
        return true;
      }
    }

    if (_typing || hub.clipEditorOpen) return false;

    if (event is KeyDownEvent) {
      if (key == LogicalKeyboardKey.space) {
        hub.togglePlay();
        return true;
      }
      if (key == LogicalKeyboardKey.keyC && !kb.isControlPressed) {
        openClipEditor(context);
        return true;
      }
      if (key == LogicalKeyboardKey.keyF && !kb.isControlPressed) {
        _toggleFullscreen();
        return true;
      }
      if (key == LogicalKeyboardKey.keyM) {
        _muteKey();
        return true;
      }
      if (key == LogicalKeyboardKey.keyP) {
        _pinKey();
        return true;
      }
      if (key == LogicalKeyboardKey.escape) {
        if (_fanOpen) {
          _setFan(false);
        } else if (_drawer.value > 0.05) {
          _closeDrawer();
        } else if (_fullscreen) {
          _toggleFullscreen();
        } else {
          _back();
        }
        return true;
      }
    }

    if (key == LogicalKeyboardKey.arrowLeft) {
      _skip(kb.isShiftPressed ? -120 : (kb.isControlPressed ? -60 : -10));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _skip(kb.isShiftPressed ? 120 : (kb.isControlPressed ? 60 : 10));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _volume(1);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _volume(-1);
      return true;
    }
    if (key == LogicalKeyboardKey.keyA) {
      _delay(-0.1);
      return true;
    }
    if (key == LogicalKeyboardKey.keyD) {
      _delay(0.1);
      return true;
    }
    if (key == LogicalKeyboardKey.keyW) {
      _subHeight(2);
      return true;
    }
    if (key == LogicalKeyboardKey.keyS) {
      _subHeight(-2);
      return true;
    }
    if (key == LogicalKeyboardKey.equal ||
        key == LogicalKeyboardKey.numpadAdd) {
      _speed(1);
      return true;
    }
    if (key == LogicalKeyboardKey.minus ||
        key == LogicalKeyboardKey.numpadSubtract) {
      _speed(-1);
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(
          [hub, notch, hub.commentTyping, CastService.instance]),
      builder: (context, _) {
        return Focus(
          focusNode: _mainFocus,
          autofocus: true,
          child: DropTarget(
            onDragEntered: (_) {
              if (!SocialService.instance.panelOpen.value) {
                setState(() => _dropping = true);
              }
            },
            onDragExited: (_) => setState(() => _dropping = false),
            onDragDone: (d) {
              setState(() => _dropping = false);
              if (SocialService.instance.panelOpen.value) return;
              for (final f in d.files) {
                final p = f.path.toLowerCase();
                if (p.endsWith('.srt') ||
                    p.endsWith('.vtt') ||
                    p.endsWith('.ass') ||
                    p.endsWith('.ssa') ||
                    p.endsWith('.sub')) {
                  hub.addLocalSubtitle(f.path);
                  return;
                }
              }
              hub.flash('That is not a subtitle file',
                  icon: Icons.error_outline_rounded);
            },
            child: PopScope(
              canPop: false,
              child: Scaffold(
                resizeToAvoidBottomInset: false,
                backgroundColor: Colors.black,
                body: Column(children: [
                  if (!_fullscreen) _titleStrip(),
                  Expanded(child: _stage()),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _titleStrip() {
    if (!PlatformEnv.isDesktop) return const SizedBox.shrink();
    return Container(
      height: 32,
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
        const WindowButtons(height: 32),
      ]),
    );
  }

  Widget _stage() {
    return LayoutBuilder(builder: (context, c) {
      final size = Size(c.maxWidth, c.maxHeight);
      return Listener(
        onPointerSignal: _onSignal,
        child: MouseRegion(
          cursor: _controlsVisible
              ? SystemMouseCursors.basic
              : SystemMouseCursors.none,
          onHover: (_) => _poke(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) {
              final prev = _lastTapAt;
              if (prev != null &&
                  DateTime.now().difference(prev).inMilliseconds < 340 &&
                  (d.localPosition.dx - _lastTapX).abs() < 90) {
                _singleTapTimer?.cancel();
              }
            },
            onTapUp: (d) {
              if (DateTime.now().difference(_btnDown).inMilliseconds < 250) {
                return;
              }
              final now = DateTime.now();
              final dx = d.localPosition.dx;
              final prev = _lastTapAt;
              final isDouble = prev != null &&
                  now.difference(prev).inMilliseconds < 340 &&
                  (dx - _lastTapX).abs() < 90;
              if (isDouble) {
                _singleTapTimer?.cancel();
                _lastTapAt = null;
                _tapDx = dx;
                _doubleTap(size.width);
              } else {
                _lastTapAt = now;
                _lastTapX = dx;
                _singleTapTimer?.cancel();
                _singleTapTimer = Timer(const Duration(milliseconds: 340), () {
                  if (mounted) _toggleControls();
                });
              }
            },
            onLongPressStart: (d) {
              if (_drawer.value > 0.05 ||
                  _fanOpen ||
                  _seeking ||
                  d.localPosition.dy > size.height - 115) {
                return;
              }
              _startHold(d.localPosition.dx, size.width);
            },
            onLongPressEnd: (_) => _stopHold(),
            onLongPressCancel: _stopHold,
            onHorizontalDragStart: (d) {
              if (_seeking || d.localPosition.dy > size.height - 110) {
                _hDragTouch = false;
                return;
              }
              _hDragStartX = d.localPosition.dx;
              _hDragAccum = 0;
              _hDragTouch = d.kind != PointerDeviceKind.mouse &&
                  _hDragStartX > size.width * 0.65;
            },
            onHorizontalDragUpdate: (d) {
              if (!_hDragTouch) return;
              _hDragAccum += d.delta.dx;
            },
            onHorizontalDragEnd: (d) {
              if (!_hDragTouch) return;
              _hDragTouch = false;
              final vx = d.velocity.pixelsPerSecond.dx;
              if (_hDragAccum < -45 || vx < -350) {
                _singleTapTimer?.cancel();
                SocialService.instance.pinned.value = true;
                SocialService.instance.panelOpen.value = true;
              }
            },
            // click and drag up anywhere above the seek bar: the episode panel follows your finger immediately
            onVerticalDragStart: (d) {
              if (!_canDrawer ||
                  _seeking ||
                  (_drawer.value < 0.05 &&
                      d.localPosition.dy > size.height - 105)) {
                return;
              }
              _singleTapTimer?.cancel();
              _drawerDragging = true;
              _drawer.stop();
            },
            onVerticalDragUpdate: (d) {
              if (!_drawerDragging) return;
              _drawer.value = (_drawer.value - d.delta.dy / _drawerH)
                  .clamp(0.0, 1.0)
                  .toDouble();
            },
            onVerticalDragEnd: (d) {
              if (!_drawerDragging) return;
              _drawerDragging = false;
              final v = d.velocity.pixelsPerSecond.dy;
              final open = v < -400 || (v.abs() <= 400 && _drawer.value > 0.3);
              _drawer.animateTo(open ? 1 : 0,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic);
              _poke();
            },
            child:
                Stack(fit: StackFit.expand, clipBehavior: Clip.none, children: [
              IgnorePointer(
                child: RectReporter(
                  child: ListenableBuilder(
                    listenable: prefs,
                    builder: (context, _) => Video(
                      pauseUponEnteringBackgroundMode: !PlatformEnv.isIOS,
                      controller: hub.video,
                      controls: NoVideoControls,
                      fit: zoomFits[prefs.zoom],
                      subtitleViewConfiguration:
                          const SubtitleViewConfiguration(visible: false),
                    ),
                  ),
                ),
              ),
              if (!hub.routeTransitioning) _subtitleLayer(size),
              if (hub.buffering && !hub.routeTransitioning)
                const Center(child: CircularProgressIndicator(color: _accent)),
              if (CastService.instance.isCasting) ...[
                Positioned.fill(
                    child: ColoredBox(color: Colors.black.withAlpha(230))),
                Positioned(
                  left: 0,
                  right: 0,
                  top: size.height / 2 - 100,
                  child: Center(
                    child: _GlassPill(
                      text: 'Casting to ${CastService.instance.castTarget}',
                      icon: Icons.cast_connected_rounded,
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: size.height / 2 + 68,
                  child: Center(
                    child: _GlassButton(
                      label: 'Stop Casting',
                      onTap: () => CastService.instance.stopCasting(),
                      purple: false,
                    ),
                  ),
                ),
              ],
              if (hub.iosPipActive.value && !CastService.instance.isCasting)
                Positioned.fill(
                  child: ColoredBox(
                    color: Colors.black.withAlpha(210),
                    child: const Center(
                      child: _GlassPill(
                        text: 'Playing in Picture-in-Picture',
                        icon: Icons.picture_in_picture_alt_rounded,
                      ),
                    ),
                  ),
                ),
              // Dark fade behind the seek bar. It reaches solid black well
              // before the bottom edge and hangs a few pixels past it, so no
              // video can show through at the very bottom.
              Positioned(
                left: -2,
                right: -2,
                bottom: -4,
                height: 165,
                child: IgnorePointer(
                  child: TweenAnimationBuilder<double>(
                    tween: Tween<double>(
                        end: (_controlsVisible && !hub.routeTransitioning)
                            ? 1.0
                            : 0.0),
                    duration: const Duration(milliseconds: 220),
                    builder: (_, op, child) => op <= 0.001
                        ? const SizedBox.shrink()
                        : Opacity(opacity: op, child: child),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0.0, 0.5, 0.85, 0.97],
                          colors: [
                            Colors.transparent,
                            Colors.black.withAlpha(90),
                            Colors.black.withAlpha(190),
                            Colors.black,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              AnimatedOpacity(
                opacity: (_controlsVisible && !hub.routeTransitioning) ? 1 : 0,
                duration: const Duration(milliseconds: 120),
                child: IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: Stack(
                      fit: StackFit.expand,
                      clipBehavior: Clip.none,
                      children: [
                        _topBar(),
                        _centerControls(),
                        _bottomBar(),
                        _fanLayer(),
                        if (_canDrawer) _drawerHint(),
                      ]),
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: _flashTick,
                builder: (_, __, ___) => _flashBubble(),
              ),
              _drawerLayer(),
              _nextNotch(),
              _HudNotch(hub: hub),
              if (_dropping)
                const Positioned.fill(
                  child: ColoredBox(
                    color: Colors.black54,
                    child: Center(
                        child: _GlassPill(
                            text: 'Drop a subtitle file to add it',
                            icon: Icons.subtitles_rounded)),
                  ),
                ),
            ]),
          ),
        ),
      );
    });
  }

  // ----------------------------------------------------- subtitles (own look)

  Widget _subtitleLayer(Size size) {
    return ListenableBuilder(
      listenable: Listenable.merge([hub.subtitleText, prefs]),
      builder: (context, _) {
        final text = hub.subtitleText.value;
        final scale = (size.height / 1080).clamp(0.55, 1.4).toDouble();
        // height 0 = the very bottom of the screen; the controls draw on top of this layer
        return Positioned(
          left: size.width * 0.1,
          right: size.width * 0.1,
          bottom: size.height * prefs.subHeight * 0.005,
          child: IgnorePointer(
            child: Center(
              child: text.isEmpty
                  ? const SizedBox.shrink()
                  : _SubtitleBubble(
                      text: text,
                      fontSize: prefs.subSize * scale,
                      color: prefs.subColor,
                      glass: prefs.glass,
                    ),
            ),
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------------ top bar

  Widget _topBar() {
    final parts = splitEpisode(hub.title);
    final tv = item.isTv && !hub.isLocal && hub.episode != null;
    final isPhone = MediaQuery.of(context).size.width < 780;
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Container(
        padding: EdgeInsets.fromLTRB(
            isPhone ? 12 : 24,
            PlatformEnv.isDesktop
                ? 14
                : MediaQuery.of(context).padding.top + 12,
            isPhone ? 12 : 24,
            isPhone ? 18 : 28),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xBE000000), Colors.transparent],
          ),
        ),
        child: Row(children: [
          _topGlass(Icons.arrow_back_rounded, 'Back', _back),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (tv && (parts.label.isNotEmpty || hub.season != null))
                    Text(
                      hub.season == null
                          ? parts.label
                          : parts.label.isEmpty
                              ? 'Season ${hub.season!.number}'
                              : 'Season ${hub.season!.number} - ${parts.label}',
                      style: bodyStyle(13,
                          weight: FontWeight.w800, color: AppColors.primary),
                    ),
                  Text(
                    tv
                        ? parts.title
                        : (hub.title.isEmpty ? item.title : hub.title),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.capriola(
                      fontSize: isPhone ? 15.5 : 21,
                      letterSpacing: 0.4,
                      color: Colors.white,
                    ),
                  ),
                ]),
          ),
          _moreFan(),
          const SizedBox(width: 10),
          _topGlass(Icons.content_cut_rounded, 'Clip (C)',
              () => openClipEditor(context)),
          if (PlatformEnv.isDesktop) ...[
            const SizedBox(width: 10),
            _topGlass(
                notch.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                notch.pinned ? 'Pinned (P)' : 'Pin (P)',
                notch.togglePinned,
                color: notch.pinned ? _accent : null),
            const SizedBox(width: 10),
            _topGlass(
                _fullscreen
                    ? Icons.fullscreen_exit_rounded
                    : Icons.fullscreen_rounded,
                _fullscreen ? 'Exit fullscreen' : 'Fullscreen',
                _toggleFullscreen),
          ],
        ]),
      ),
    );
  }

  Widget _subtitleMenu() {
    PopupMenuItem<int> sub(int i) => PopupMenuItem<int>(
          value: i,
          child: Row(children: [
            SizedBox(
                width: 22,
                child: i == hub.subIndex
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Text(hub.subtitles[i].label,
                  overflow: TextOverflow.ellipsis, style: bodyStyle(14)),
            ),
          ]),
        );
    final custom = hub.customSubs.length;
    return PopupMenuButton<int>(
      tooltip: 'Subtitles',
      color: AppColors.surfaceHigh,
      padding: EdgeInsets.zero,
      iconSize: 22,
      icon: Icon(
          hub.subtitles.isEmpty
              ? Icons.subtitles_off_outlined
              : Icons.subtitles_rounded,
          color: hub.subIndex >= 0 ? _accent : Colors.white),
      onSelected: (v) {
        if (v == -2) {
          hub.pickSubtitleFile();
        } else {
          hub.selectSub(v);
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem<int>(
          value: -1,
          child: Row(children: [
            SizedBox(
                width: 22,
                child: hub.subIndex < 0
                    ? const Icon(Icons.check_rounded, size: 18)
                    : null),
            Text('Off', style: bodyStyle(14)),
          ]),
        ),
        PopupMenuItem<int>(
          value: -2,
          child: Row(children: [
            const SizedBox(
                width: 22, child: Icon(Icons.folder_open_rounded, size: 18)),
            Text('Select file...', style: bodyStyle(14)),
          ]),
        ),
        // the files you imported, by name
        for (var i = 0; i < custom; i++) sub(i),
        const PopupMenuDivider(),
        // the server's subtitles
        for (var i = custom; i < hub.subtitles.length; i++) sub(i),
        if (hub.serverSubs.isEmpty)
          PopupMenuItem<int>(
              enabled: false,
              child: Text('No server subtitles',
                  style: bodyStyle(13, color: AppColors.textDim))),
      ],
    );
  }

  // ---------------------------------------------------------- centre + bottom

  Widget _centerControls() {
    Widget btn(double size, double iconSize, IconData icon, VoidCallback act) =>
        Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) {
            _btnDown = DateTime.now();
            act();
          },
          // the empty onTap still claims the click, so the stage never
          // hides / shows the controls because of a button press
          child: GlassCircle(
            size: size,
            onTap: () {},
            child: Icon(icon, size: iconSize, color: Colors.white),
          ),
        );

    if (_phoneOnly(context)) {
      return Center(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            btn(50, 26, Icons.replay_10_rounded,
                () => _skip(-10, bubble: false)),
            btn(
                68,
                38,
                hub.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                hub.togglePlay),
            btn(50, 26, Icons.forward_10_rounded,
                () => _skip(10, bubble: false)),
          ],
        ),
      );
    }

    // Desktop and everything else: three equal zones. Rewind in the middle of
    // the left third, play/pause in the exact centre, forward in the middle of
    // the right third.
    return Row(children: [
      Expanded(
        child: Center(
          child: btn(
              78, 38, Icons.replay_10_rounded, () => _skip(-10, bubble: false)),
        ),
      ),
      Expanded(
        child: Center(
          child: btn(
              118,
              66,
              hub.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
              hub.togglePlay),
        ),
      ),
      Expanded(
        child: Center(
          child: btn(
              78, 38, Icons.forward_10_rounded, () => _skip(10, bubble: false)),
        ),
      ),
    ]);
  }

  /// The little arrow at the very bottom, below the seek bar. Not a button: it
  /// just shows that a drag up opens the episodes.
  Widget _drawerHint() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 2,
      child: IgnorePointer(
        child: Center(
          child: AnimatedBuilder(
            animation: Listenable.merge([_bob, _drawer]),
            builder: (context, _) => Opacity(
              opacity: (1 - _drawer.value * 2).clamp(0.0, 1.0).toDouble(),
              child: Transform.translate(
                offset: Offset(0, -6 * Curves.easeInOut.transform(_bob.value)),
                child: const SizedBox(
                  width: 44,
                  height: 44,
                  child: Icon(Icons.keyboard_arrow_up_rounded,
                      color: Colors.white70, size: 30),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// What the seek preview plays: the same file as the video, in a second silent player.
  String? _previewUrl() {
    if (hub.isLocal) return hub.localFile;
    if (hub.currentPath.isEmpty) return null;
    return Api.instance.streamUrl(item.category, hub.currentPath);
  }

  Widget _bottomBar() {
    return Positioned.fill(
      child: Transform.translate(
        offset: const Offset(0, 1.5),
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            width: double.infinity,
            padding: MediaQuery.of(context).size.width < 780
                ? EdgeInsets.fromLTRB(
                    16, 20, 16, MediaQuery.of(context).padding.bottom + 22)
                : const EdgeInsets.fromLTRB(38, 32, 38, 34),
            child: ValueListenableBuilder<Duration>(
              valueListenable: hub.position,
              builder: (context, pos, _) => SeekBar(
                ui: _seekUi,
                previewUrl: _previewUrl(),
                height: MediaQuery.of(context).size.width < 780 ? 56 : 36,
                onCommentBlur: () => _mainFocus.requestFocus(),
                position: pos,
                duration: hub.duration,
                onSeek: (d) {
                  final cast = CastService.instance;
                  if (cast.isCasting) {
                    hub.position.value = d;
                    unawaited(
                        cast.sendControl('SEEK', d.inMilliseconds / 1000.0));
                  } else {
                    hub.position.value = d;
                    hub.player.seek(d);
                    hub.syncIosPip();
                  }
                  _poke();
                },
                onActive: (active) {
                  _seeking = active;
                  if (active) {
                    _hideTimer?.cancel();
                  } else {
                    _poke();
                  }
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------ overlays

  Widget _flashBubble() {
    final holding = _holdSide != 0;
    final side = holding ? _holdSide : _flashSide;
    if (side == 0) return const SizedBox.shrink();
    final right = side > 0;
    final secs = _flashSeconds;
    final label =
        holding ? (right ? '2x' : '-2x') : '${secs > 0 ? '+' : ''}${secs}s';
    final glassCircle = ClipRRect(
      borderRadius: BorderRadius.circular(70),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          width: 140,
          height: 140,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: _glassGradient,
            border: Border.all(color: _glassBorder, width: 1.4),
          ),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(right ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
                size: 44, color: Colors.white),
            Text(label, style: bodyStyle(20, weight: FontWeight.w900)),
          ]),
        ),
      ),
    );

    return Positioned(
      top: 0,
      bottom: 0,
      left: right ? null : 48,
      right: right ? 48 : null,
      child: IgnorePointer(
        child: Center(
          child: holding
              ? AnimatedBuilder(
                  animation: _bob,
                  builder: (_, child) {
                    final cyc = (_bob.value * 2.6) % 1.0;
                    final wave = 1.0 - (cyc - 0.5).abs() * 2.0;
                    return Opacity(
                      opacity: 0.35 + 0.65 * Curves.easeInOut.transform(wave),
                      child: child,
                    );
                  },
                  child: glassCircle,
                )
              : TweenAnimationBuilder<double>(
                  key: ValueKey(_flashSerial),
                  tween: Tween(begin: 0.8, end: 1),
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutBack,
                  builder: (context, v, child) =>
                      Transform.scale(scale: v, child: child),
                  child: glassCircle,
                ),
        ),
      ),
    );
  }

  /// "Up next": a glass ball drops in, widens into a capsule, and leaves the
  /// same way the volume indicator does.
  Widget _nextNotch() {
    return Positioned.fill(
      child: ValueListenableBuilder<double?>(
        valueListenable: hub.nextProgress,
        builder: (context, p, _) {
          final n = hub.next;
          if (n == null) return const SizedBox.shrink();
          final screenW = MediaQuery.of(context).size.width;
          final isPhone = screenW < 780;
          return DropBubble(
            visible: p != null,
            width: isPhone ? math.min(600.0, screenW - 24) : 600,
            height: isPhone ? 76 : 96,
            ball: 96,
            radius: 34,
            gap: 18,
            child: _NextContent(
              progress: p ?? 1,
              title: n.episode.name,
              thumb: Api.instance
                  .sceneUrl(item.category, n.episode.path, 90, width: 320),
              onPlay: hub.playNext,
              onCancel: hub.cancelNext,
            ),
          );
        },
      ),
    );
  }

  /// The panel that rides up from the bottom while you drag.
  Widget _drawerLayer() {
    return Positioned.fill(
      child: AnimatedBuilder(
        animation: _drawer,
        builder: (context, _) {
          final v = _drawer.value;
          if (v <= 0.001 || !_canDrawer) return const SizedBox.shrink();
          return Stack(children: [
            Positioned.fill(
              child: GestureDetector(
                onTap: _closeDrawer,
                child: ColoredBox(
                    color: Colors.black.withAlpha((130 * v).round())),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: -_drawerH * (1 - v),
              height: _drawerH,
              child: _EpisodeDrawer(
                hub: hub,
                item: item,
                onPick: (s, e) {
                  hub.playEpisode(s, e);
                  _closeDrawer();
                },
              ),
            ),
          ]);
        },
      ),
    );
  }
}

class _ReportDialog extends StatefulWidget {
  const _ReportDialog();
  @override
  State<_ReportDialog> createState() => _ReportDialogState();
}

class _ReportDialogState extends State<_ReportDialog>
    with SingleTickerProviderStateMixin {
  bool _otherOpen = false;
  final TextEditingController _ctl = TextEditingController();
  final FocusNode _focus = FocusNode();
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
    reverseDuration: const Duration(milliseconds: 240),
  );
  late final Animation<double> _bounce = CurvedAnimation(
    parent: _anim,
    curve: Curves.easeOutBack,
    reverseCurve: Curves.easeInCubic,
  );

  @override
  void initState() {
    super.initState();
    _ctl.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    _anim.dispose();
    super.dispose();
  }

  void _toggleOther() {
    setState(() => _otherOpen = !_otherOpen);
    if (_otherOpen) {
      _anim.forward();
      Future.delayed(const Duration(milliseconds: 120), () {
        if (mounted) _focus.requestFocus();
      });
    } else {
      _focus.unfocus();
      _anim.reverse();
    }
  }

  Future<void> _confirmAndSend(String type, String details) async {
    final ok = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black38,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: 360,
              padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                gradient: _glassGradient,
                border: Border.all(color: _glassBorder, width: 1.4),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Send this report?', style: displayStyle(19)),
                  const SizedBox(height: 8),
                  Text(
                    details.isEmpty
                        ? 'Issue: $type'
                        : 'Issue: $type — "$details"',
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
                        child: const Text('Confirm'),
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
    if (ok == true && mounted) {
      Navigator.pop(context, (type: type, details: details));
    }
  }

  @override
  Widget build(BuildContext context) {
    final trimmed = _ctl.text.trim();
    final canSend = trimmed.isNotEmpty;
    final count = _ctl.text.length;

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            width: 400,
            padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              gradient: _glassGradient,
              border: Border.all(color: _glassBorder, width: 1.4),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(children: [
                  Expanded(
                      child: Text('Report an issue', style: displayStyle(19))),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ]),
                const SizedBox(height: 12),
                for (final t in [
                  'Video not playing',
                  'Audio out of sync',
                  'Wrong or missing subtitles',
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => _confirmAndSend(t, ''),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 13),
                        decoration: BoxDecoration(
                          color: Colors.black.withAlpha(55),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: Colors.white24),
                        ),
                        child: Text(t,
                            style: bodyStyle(15, weight: FontWeight.w700)),
                      ),
                    ),
                  ),
                InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: _toggleOther,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 13),
                    decoration: BoxDecoration(
                      color: _otherOpen
                          ? _accent.withAlpha(70)
                          : Colors.black.withAlpha(55),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _otherOpen ? _accent : Colors.white24,
                        width: _otherOpen ? 1.5 : 1,
                      ),
                    ),
                    child: Row(children: [
                      Expanded(
                          child: Text('Other',
                              style: bodyStyle(15, weight: FontWeight.w700))),
                      AnimatedRotation(
                        turns: _otherOpen ? 0.5 : 0.0,
                        duration: const Duration(milliseconds: 260),
                        curve: Curves.easeOutBack,
                        child: const Icon(Icons.keyboard_arrow_down_rounded,
                            size: 22),
                      ),
                    ]),
                  ),
                ),
                AnimatedBuilder(
                  animation: _anim,
                  builder: (context, child) {
                    if (_anim.value <= 0.001) return const SizedBox.shrink();
                    final b = _bounce.value;
                    return ClipRect(
                      child: Align(
                        alignment: Alignment.topCenter,
                        heightFactor: _anim.value.clamp(0.0, 1.0),
                        child: Transform.translate(
                          offset: Offset(0, (1 - b) * -18),
                          child: Transform.scale(
                            scale: 0.92 + 0.08 * b,
                            alignment: Alignment.topCenter,
                            child: Opacity(
                                opacity: _anim.value.clamp(0.0, 1.0),
                                child: child),
                          ),
                        ),
                      ),
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.black.withAlpha(70),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: _accent.withAlpha(130)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: _ctl,
                            focusNode: _focus,
                            maxLines: 3,
                            minLines: 2,
                            maxLength: 120,
                            style: bodyStyle(14),
                            onSubmitted: (_) {
                              if (canSend) _confirmAndSend('Other', trimmed);
                            },
                            decoration: InputDecoration(
                              isDense: true,
                              counterText: '',
                              filled: true,
                              fillColor: Colors.white.withAlpha(16),
                              hintText: 'Describe the issue...',
                              hintStyle: bodyStyle(13.5, color: Colors.white54),
                              contentPadding: const EdgeInsets.all(12),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Row(children: [
                            Text(
                              '$count/120',
                              style: bodyStyle(12,
                                  weight: FontWeight.w700,
                                  color: count >= 120
                                      ? Colors.amberAccent
                                      : Colors.white60),
                            ),
                            const Spacer(),
                            IgnorePointer(
                              ignoring: !canSend,
                              child: AnimatedOpacity(
                                duration: const Duration(milliseconds: 160),
                                opacity: canSend ? 1.0 : 0.4,
                                child: _GlassButton(
                                  label: 'Send Report',
                                  onTap: () =>
                                      _confirmAndSend('Other', trimmed),
                                  purple: true,
                                ),
                              ),
                            ),
                          ]),
                        ],
                      ),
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

// ========================================================= timestamp comments

class _TimeChip extends StatelessWidget {
  const _TimeChip(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: _accent.withAlpha(60),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _accent.withAlpha(180)),
      ),
      child: Text(text, style: bodyStyle(12.5, weight: FontWeight.w800)),
    );
  }
}

/// The bubble that flies up from the bottom, wobbles clockwise and
/// counter-clockwise, then drops away. Change the numbers in build to tune it.
class CommentBubbleLayer extends StatefulWidget {
  const CommentBubbleLayer({super.key, required this.hub});
  final PlayerHub hub;

  @override
  State<CommentBubbleLayer> createState() => _CommentBubbleLayerState();
}

class _CommentBubbleLayerState extends State<CommentBubbleLayer>
    with TickerProviderStateMixin {
  late final AnimationController _in = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1500));
  late final AnimationController _out = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 380));
  TimeComment? _shown;

  void _onHub() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.hub.commentPop.addListener(_onPop);
    widget.hub.addListener(_onHub);
  }

  @override
  void dispose() {
    widget.hub.commentPop.removeListener(_onPop);
    widget.hub.removeListener(_onHub);
    _in.dispose();
    _out.dispose();
    super.dispose();
  }

  void _onPop() {
    final pop = widget.hub.commentPop.value;
    if (pop != null) {
      _out.value = 0;
      setState(() => _shown = pop.comment);
      _in.forward(from: 0);
    } else if (_shown != null) {
      _out.forward(from: 0);
    }
  }

  double _seg(double t, double a, double b) =>
      ((t - a) / (b - a)).clamp(0.0, 1.0).toDouble();

  Widget _bubble(TimeComment c) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 400, minWidth: 220),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 20, 14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              gradient: _glassGradient,
              border: Border.all(color: _glassBorder, width: 1.4),
            ),
            child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipOval(
                    child: SizedBox(
                      width: 46,
                      height: 46,
                      child: Image.network(
                        Api.instance
                            .uri(
                                '/api/social/avatar/${Uri.encodeComponent(c.user)}')
                            .toString(),
                        headers: Api.instance.headers,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, __, ___) => const ColoredBox(
                            color: Color(0xFF2A2140),
                            child: Icon(Icons.person_rounded,
                                color: Colors.white38)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            Flexible(
                              child: Text(c.user,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      bodyStyle(13.5, weight: FontWeight.w800)),
                            ),
                            if (c.friendsOnly) ...[
                              const SizedBox(width: 6),
                              const Icon(Icons.group_rounded,
                                  size: 14, color: Colors.white70),
                            ],
                          ]),
                          const SizedBox(height: 3),
                          Text(c.text,
                              maxLines: 4,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(15,
                                  weight: FontWeight.w700, height: 1.25)),
                        ]),
                  ),
                ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _shown;
    // drawn in the social overlay (above the right panel), only while the player is up
    if (c == null || !(widget.hub.isPlayerOpen && widget.hub.hasMedia)) {
      return const SizedBox.shrink();
    }
    return Positioned.fill(
      child: IgnorePointer(
        child: ValueListenableBuilder<bool>(
          valueListenable: widget.hub.controlsVisible,
          builder: (context, uiUp, _) => LayoutBuilder(
            builder: (context, box) {
              final isPhone = box.maxWidth < 780;
              final baseBottom = isPhone
                  ? (uiUp ? box.maxHeight * 0.30 + 52 : box.maxHeight * 0.14)
                  : (uiUp ? box.maxHeight * 0.26 + 56 : box.maxHeight * 0.12);
              return Align(
                alignment:
                    isPhone ? Alignment.bottomCenter : Alignment.bottomRight,
                // how high above the bottom the bubble settles
                child: AnimatedPadding(
                  duration: const Duration(milliseconds: 240),
                  curve: Curves.easeOutCubic,
                  padding: EdgeInsets.only(
                    left: isPhone ? 16 : 0,
                    right: isPhone ? 16 : 40,
                    bottom: baseBottom,
                  ),
                  child: AnimatedBuilder(
                    animation: Listenable.merge([_in, _out]),
                    builder: (context, _) {
                      final t = _in.value;
                      final o = _out.value;
                      if (o >= 1) return const SizedBox.shrink();
                      final drop =
                          Curves.easeOutBack.transform(_seg(t, 0, 0.38));
                      final pop =
                          Curves.easeOutCubic.transform(_seg(t, 0, 0.3));
                      // swings one way, then the other, settling down
                      final angle = math.sin(t * math.pi * 9) *
                          0.2 *
                          math.pow(1 - _seg(t, 0.1, 1), 1.6);
                      return Opacity(
                        opacity: (pop * (1 - o)).clamp(0.0, 1.0).toDouble(),
                        child: Transform.translate(
                          offset: Offset(0, (1 - drop) * 240 + o * 70),
                          child: Transform.rotate(
                            angle: angle.toDouble(),
                            child: Transform.scale(
                                scale: 0.6 + 0.4 * pop, child: _bubble(c)),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

// ============================================================ episode drawer

class _EpisodeDrawer extends StatefulWidget {
  const _EpisodeDrawer(
      {required this.hub, required this.item, required this.onPick});
  final PlayerHub hub;
  final MediaItem item;
  final void Function(Season season, Episode episode) onPick;

  @override
  State<_EpisodeDrawer> createState() => _EpisodeDrawerState();
}

class _EpisodeDrawerState extends State<_EpisodeDrawer> {
  static const double _card = 260;
  static const double _gap = 14;
  late Season _view = widget.hub.season ?? widget.hub.seasons.first;
  late final ScrollController _scroll;
  bool _phoneJumped = false;

  /// Card width on a phone: as big as the drawer allows (the picture plus two
  /// text lines), so the cards fill the drawer instead of floating in it.
  static double _phoneCardW(double listH) {
    final thumbH = (listH - 46.0).clamp(58.0, 125.0);
    return (thumbH * 16 / 9).clamp(112.0, 210.0).toDouble();
  }

  @override
  void initState() {
    super.initState();
    final i = widget.hub.episode == null
        ? 0
        : _view.episodes.indexOf(widget.hub.episode!);
    final step = PlatformEnv.isDesktop ? _card + _gap : 136.0 + 10;
    _scroll = ScrollController(initialScrollOffset: math.max(0, i) * step);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hub = widget.hub;
    final isPhone = _compactUi(context);
    final hPad = isPhone ? 16.0 : 32.0;
    return ClipRRect(
      borderRadius:
          BorderRadius.vertical(top: Radius.circular(isPhone ? 22 : 30)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          // the same glass as the pause / seek buttons, drawn BEHIND the cards
          decoration: BoxDecoration(
            borderRadius:
                BorderRadius.vertical(top: Radius.circular(isPhone ? 22 : 30)),
            gradient: _glassGradient,
            border: Border.all(color: _glassBorder, width: 1.4),
          ),
          child: SafeArea(
              top: false,
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(height: isPhone ? 7 : 10),
                    Center(
                      child: Container(
                          width: isPhone ? 38 : 46,
                          height: 4,
                          decoration: BoxDecoration(
                              color: Colors.white38,
                              borderRadius: BorderRadius.circular(3))),
                    ),
                    Padding(
                      padding:
                          EdgeInsets.fromLTRB(hPad, isPhone ? 4 : 8, hPad, 2),
                      child: Row(children: [
                        Text('Episodes',
                            style: displayStyle(isPhone ? 15.5 : 18)),
                        const SizedBox(width: 18),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                              color: Colors.white.withAlpha(24),
                              borderRadius: BorderRadius.circular(10)),
                          child: DropdownButton<int>(
                            value: hub.seasons.indexOf(_view),
                            isDense: true,
                            iconSize: 18,
                            style: bodyStyle(13.5, weight: FontWeight.w700),
                            underline: const SizedBox.shrink(),
                            dropdownColor: AppColors.surfaceHigh,
                            items: [
                              for (var i = 0; i < hub.seasons.length; i++)
                                DropdownMenuItem(
                                    value: i,
                                    child: Text(
                                        'Season ${hub.seasons[i].number}')),
                            ],
                            onChanged: (i) {
                              if (i == null) return;
                              setState(() => _view = hub.seasons[i]);
                              if (_scroll.hasClients) _scroll.jumpTo(0);
                            },
                          ),
                        ),
                      ]),
                    ),
                    Expanded(
                      child: LayoutBuilder(builder: (context, box) {
                        final phoneW = _phoneOnly(context)
                            ? _phoneCardW(box.maxHeight)
                            : null;
                        if (phoneW != null && !_phoneJumped) {
                          _phoneJumped = true;
                          final at = hub.episode == null
                              ? 0
                              : math.max(
                                  0, _view.episodes.indexOf(hub.episode!));
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (_scroll.hasClients) {
                              _scroll.jumpTo((at * (phoneW + 12))
                                  .clamp(0.0, _scroll.position.maxScrollExtent)
                                  .toDouble());
                            }
                          });
                        }
                        return ListenableBuilder(
                          listenable: hub,
                          builder: (context, _) => ListView.separated(
                            controller: _scroll,
                            scrollDirection: Axis.horizontal,
                            padding: EdgeInsets.fromLTRB(
                                hPad, isPhone ? 4 : 6, hPad, isPhone ? 6 : 8),
                            itemCount: _view.episodes.length,
                            separatorBuilder: (_, __) => SizedBox(
                                width: phoneW != null
                                    ? 12
                                    : (isPhone ? 10 : _gap)),
                            itemBuilder: (_, i) =>
                                _card_(_view.episodes[i], phoneW),
                          ),
                        );
                      }),
                    ),
                  ])),
        ),
      ),
    );
  }

  Widget _card_(Episode e, double? phoneW) {
    final hub = widget.hub;
    final item = widget.item;
    final isPhone = _compactUi(context);
    final big = phoneW != null; // a real phone: larger, roomier card
    final cardW = phoneW ?? (isPhone ? 136.0 : _card);
    e.loadRuntime(item);
    final current = e == hub.episode;
    final parts = splitEpisode(e.name);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: () => widget.onPick(_view, e),
        child: SizedBox(
          width: cardW,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              height: cardW * 9 / 16,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(isPhone ? 11 : 16),
                border: Border.all(
                    color: current
                        ? AppColors.primary
                        : Colors.white.withAlpha(30),
                    width: current ? (isPhone ? 2 : 3) : 1),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(
                    current ? (isPhone ? 9 : 13) : (isPhone ? 10 : 15)),
                child: Stack(fit: StackFit.expand, children: [
                  const ColoredBox(color: AppColors.line),
                  Image.network(
                    Api.instance
                        .sceneUrl(item.category, e.path, 90, width: 480),
                    headers: Api.instance.headers,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, __, ___) => const Center(
                        child: Icon(Icons.image_not_supported_outlined,
                            color: AppColors.textDim)),
                  ),
                  if (current)
                    Positioned(
                      left: isPhone ? 6 : 10,
                      top: isPhone ? 6 : 10,
                      child: Container(
                        padding: EdgeInsets.symmetric(
                            horizontal: isPhone ? 6 : 9,
                            vertical: isPhone ? 2 : 4),
                        decoration: BoxDecoration(
                            color: AppColors.primary,
                            borderRadius:
                                BorderRadius.circular(isPhone ? 6 : 8)),
                        child: Text('PLAYING',
                            style: bodyStyle(big ? 9.5 : (isPhone ? 8.5 : 11),
                                weight: FontWeight.w900)),
                      ),
                    ),
                  Positioned(
                    right: isPhone ? 6 : 10,
                    bottom: isPhone ? 6 : 10,
                    child: ValueListenableBuilder<int?>(
                      valueListenable: e.seconds,
                      builder: (_, s, __) => s == null
                          ? const SizedBox.shrink()
                          : Container(
                              padding: EdgeInsets.symmetric(
                                  horizontal: isPhone ? 6 : 9,
                                  vertical: isPhone ? 2 : 4),
                              decoration: BoxDecoration(
                                  color: Colors.black.withAlpha(185),
                                  borderRadius:
                                      BorderRadius.circular(isPhone ? 6 : 8)),
                              child: Text(formatRuntime(s),
                                  style: bodyStyle(
                                      big ? 10.5 : (isPhone ? 9.5 : 12.5),
                                      weight: FontWeight.w800)),
                            ),
                    ),
                  ),
                ]),
              ),
            ),
            SizedBox(height: big ? 4 : (isPhone ? 4 : 10)),
            if (parts.label.isNotEmpty)
              Text(parts.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(big ? 10 : (isPhone ? 9.5 : 12.5),
                      weight: FontWeight.w800,
                      height: 1.15,
                      color: AppColors.primary)),
            const SizedBox(height: 1),
            Flexible(
              child: Text(parts.title,
                  maxLines: isPhone ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: bodyStyle(big ? 12 : (isPhone ? 11 : 15),
                      weight: FontWeight.w700, height: 1.15)),
            ),
          ]),
        ),
      ),
    );
  }
}

// ================================================================ seek bar

/// Kept so other files that mention it still compile. The player passes one to
/// [SeekBar] to say "this is the full player: show the preview".
class SeekUi extends ChangeNotifier {
  bool active = false;
  bool zoomed = false;
  double frac = 0;
  double thumbX = 0;
  Duration time = Duration.zero;
  int releaseSerial = 0;
  bool releasedZoomed = false;
  int commentToggleSerial = 0;

  void push() => notifyListeners();
  void toggleComment() {
    commentToggleSerial++;
    notifyListeners();
  }
}

String _fmtDur(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

Color _alpha(Color c, double o) =>
    c.withAlpha(((o < 0 ? 0.0 : (o > 1 ? 1.0 : o)) * 255).round());

/// Seek bar.
///  - drag DOWN onto the X and let go: the seek is cancelled and the X pops like a bubble.
///  - with [ui] and [previewUrl] set (the full player): a small live preview follows the
///    thumb. Drag it up into the preview and it grows to the middle of the screen with
///    fine scrubbing (higher = finer). Let go there and it expands to fill the screen
///    while playing, then fades into the real video.
/// The mini player and notch use it without [ui]: no preview, same cancel X.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.onSeek,
    required this.onActive,
    this.onCommentBlur,
    this.ui,
    this.previewUrl,
    this.showTimes = true,
    this.height = 36,
  });

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<bool> onActive;

  /// called after the hover-comment text field gives the keyboard back.
  final VoidCallback? onCommentBlur;
  final SeekUi? ui;
  final String? previewUrl;
  final bool showTimes;
  final double height;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  static const double _previewW = 176;
  static const double _previewH = 99;
  static const double _labelH = 28;
  static const double _previewGap = 6;
  static const double _cancelSize = 34;
  static const double _cancelOffset = 34;
  static const double _cancelHitRadius = 26;
  static const double _bigFraction = 0.72;
  static const double _bigMaxWidth = 1280;
  static const double _bigMaxHeightFraction = 0.72;
  static const double _screenMargin = 12;
  // Fine scrubbing while the preview is enlarged: horizontal movement only
  // moves the time by a fraction of what it does on the bar. The higher the
  // pointer is above the bar, the finer (slower) it gets.
  static const double _fineMax = 0.25;
  static const double _fineMin = 0.04;
  static const double _fineRange = 250;
  static const Duration _scrubAnim = Duration(milliseconds: 70);
  static const Duration _zoomAnim = Duration(milliseconds: 240);
  static const Duration _commitAnim = Duration(milliseconds: 320);
  static const Duration _fadeAnim = Duration(milliseconds: 160);

  final _trackKey = GlobalKey();
  final _portal = OverlayPortalController();

  double? _dragMs;
  double _lastDx = 0;
  int? _pointerId;
  Offset? _pointerDownPos;
  bool _pointerMoved = false;
  bool _pendingThumbTap = false;
  bool _overCancel = false;
  bool _hover = false;
  bool _enlarged = false;
  DateTime _zoomUntil = DateTime.fromMillisecondsSinceEpoch(0);
  int _commitPhase = 0;
  double? _commitMs;
  Timer? _commitTimer;
  double _lastMaxMs = 0;
  double? _burstFrac;
  int _burstId = 0;

  Offset? _trackOrigin;
  double _trackWidth = 0;
  Size? _screen;

  Player? _preview;
  VideoController? _previewCtrl;
  String? _previewFor;
  bool _previewReady = false;
  Timer? _seekTimer;
  int? _pendingSeekMs;
  DateTime _lastSeek = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _hasPreview => widget.ui != null && widget.previewUrl != null;
  double get _trackArea => widget.height;

  // ------------------------------------------- hover comment bubble (thumb)
  static const double _cardW = 340;
  final _hoverPortal = OverlayPortalController();
  final _cardKey = GlobalKey();
  final FocusNode _cFocus = FocusNode();
  final TextEditingController _cText = TextEditingController();
  bool _cOpen = false;
  bool _overThumb = false;
  bool _overCard = false;
  bool _cFriends = false;
  bool _cBusy = false;
  String? _cError;
  Timer? _cCloseT;
  Duration _cAt = Duration.zero;
  double _cFrac = 0;

  bool get _commentsOn =>
      _hasPreview &&
      PlayerPrefs.instance.timeComments &&
      PlayerHub.instance.currentPath.isNotEmpty;

  int _lastCommentToggle = 0;

  void _onSeekUiChanged() {
    final ui = widget.ui;
    if (ui == null || ui.commentToggleSerial == _lastCommentToggle) return;
    _lastCommentToggle = ui.commentToggleSerial;
    if (_cOpen) {
      _closeCard();
    } else if (_commentsOn && _dragMs == null) {
      final maxMs = widget.duration.inMilliseconds.toDouble();
      final posMs = widget.position.inMilliseconds.toDouble();
      final frac = maxMs > 0 ? (posMs / maxMs).clamp(0.0, 1.0) : 0.0;
      _openCard(frac);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _cFocus.requestFocus();
      });
    }
  }

  @override
  void initState() {
    super.initState();
    widget.ui?.addListener(_onSeekUiChanged);
    _cFocus.addListener(() {
      PlayerHub.instance.commentTyping.value = _cFocus.hasFocus;
      if (!_cFocus.hasFocus) _scheduleCloseCard();
    });
  }

  @override
  void dispose() {
    widget.ui?.removeListener(_onSeekUiChanged);
    _seekTimer?.cancel();
    _commitTimer?.cancel();
    _cCloseT?.cancel();
    _preview?.dispose();
    final hadFocus = _cFocus.hasFocus;
    _cFocus.dispose();
    _emojiScroll.dispose();
    _cText.dispose();
    if (hadFocus) {
      WidgetsBinding.instance.addPostFrameCallback(
          (_) => PlayerHub.instance.commentTyping.value = false);
    }
    super.dispose();
  }

  void _thumbHover(bool over, double frac) {
    _overThumb = over;
    if (over) {
      _cCloseT?.cancel();
      if (!_cOpen && _dragMs == null && _commentsOn) _openCard(frac);
    } else {
      _scheduleCloseCard();
    }
  }

  void _openCard(double frac) {
    _cAt = widget.position;
    _cFrac = frac;
    _cError = null;
    _hoverPortal.show();
    widget.onActive(true); // keeps the player controls on screen
    setState(() => _cOpen = true);
  }

  void _scheduleCloseCard() {
    _cCloseT?.cancel();
    _cCloseT = Timer(const Duration(milliseconds: 380), () {
      if (!mounted || !_cOpen) return;
      if (_overThumb || _overCard || _cFocus.hasFocus || _cBusy) return;
      _closeCard();
    });
  }

  void _closeCard() {
    _cCloseT?.cancel();
    if (!_cOpen) return;
    final hadFocus = _cFocus.hasFocus;
    if (hadFocus) _cFocus.unfocus();
    _hoverPortal.hide();
    setState(() {
      _cOpen = false;
      _overCard = false;
      _overThumb = false;
      _cError = null;
    });
    widget.onActive(false);
    if (hadFocus) widget.onCommentBlur?.call();
  }

  Future<void> _sendComment() async {
    final text = _cText.text.trim();
    if (_cBusy || text.isEmpty) return;
    setState(() {
      _cBusy = true;
      _cError = null;
    });
    final hub = PlayerHub.instance;
    final err = await hub.addComment(text, _cFriends, _cAt);
    if (!mounted) return;
    setState(() {
      _cBusy = false;
      _cError = err;
    });
    if (err == null) {
      _cText.clear();
      hub.flash('Comment added at ${_fmtDur(_cAt)}',
          icon: Icons.mode_comment_rounded);
      _cFocus.requestFocus();
    }
  }

  Future<void> _deleteComment(TimeComment c) async {
    final err = await PlayerHub.instance.deleteComment(c);
    if (!mounted) return;
    if (err != null) setState(() => _cError = err);
  }

  // the same emojis, in the same order, as the chat composer (social.dart)
  static const List<String> _emojis = [
    '😂', '🤣', '😭', '😍', '🔥', '💀', '🤯', '😱', //
    '👏', '❤️', '💯', '👍', '👎', '🥳', '😎', '🤩', //
    '😳', '🥺', '😤', '😡', '🤔', '🙄', '😏', '😬', //
    '👻', '🤡', '🙌', '🫶', '🙏', '🎉', '✨', '🍿', //
    '🎬', '⚡', '👀', '💔', '😅', '😴', '🤮', '🤝', //
  ];
  final ScrollController _emojiScroll = ScrollController();

  /// Puts an emoji where the cursor is (at the end if the box was never used).
  void _insertEmoji(String emoji) {
    final value = _cText.value;
    final sel = value.selection;
    final start = sel.isValid ? sel.start : value.text.length;
    final end = sel.isValid ? sel.end : value.text.length;
    final text = value.text.replaceRange(start, end, emoji);
    if (text.characters.length > 200) return;
    _cText.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: start + emoji.length),
    );
  }

  Widget _emojiStrip() {
    // counts as part of the text box, so the keyboard stays open
    return TextFieldTapRegion(
      child: SizedBox(
        height: 32,
        child: Listener(
          // lets a mouse wheel scroll the row sideways
          onPointerSignal: (e) {
            if (e is PointerScrollEvent && _emojiScroll.hasClients) {
              _emojiScroll.jumpTo(
                  (_emojiScroll.offset + e.scrollDelta.dy + e.scrollDelta.dx)
                      .clamp(0.0, _emojiScroll.position.maxScrollExtent)
                      .toDouble());
            }
          },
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
              controller: _emojiScroll,
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(right: 6),
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              itemCount: _emojis.length,
              separatorBuilder: (_, __) => const SizedBox(width: 5),
              itemBuilder: (_, i) => MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () => _insertEmoji(_emojis[i]),
                  child: Container(
                    width: 32,
                    height: 32,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(14),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white.withAlpha(24)),
                    ),
                    child: Text(_emojis[i],
                        style: const TextStyle(fontSize: 17, height: 1.1)),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _scopeIcon(IconData icon, String tip, bool on, VoidCallback onTap) {
    return Tooltip(
      message: tip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: on ? _accent.withAlpha(210) : Colors.white.withAlpha(24),
              border: Border.all(color: Colors.white.withAlpha(on ? 160 : 60)),
            ),
            child: Icon(icon, size: 18, color: Colors.white),
          ),
        ),
      ),
    );
  }

  Widget _cardRow(TimeComment c) {
    final at = Duration(milliseconds: (c.time * 1000).round());
    return SizedBox(
      height: 34,
      child: Row(children: [
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
              onTap: () => widget.onSeek(at), child: _TimeChip(_fmtDur(at))),
        ),
        const SizedBox(width: 8),
        Icon(c.friendsOnly ? Icons.group_rounded : Icons.public_rounded,
            size: 15, color: Colors.white70),
        const SizedBox(width: 8),
        Expanded(
          child: Text(c.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: bodyStyle(13.5, weight: FontWeight.w700)),
        ),
        IconButton(
          tooltip: 'Delete',
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 32, height: 32),
          onPressed: () => _deleteComment(c),
          icon: const Icon(Icons.delete_outline_rounded,
              size: 19, color: Colors.white),
        ),
      ]),
    );
  }

  Widget _cardBody() {
    final hub = PlayerHub.instance;
    return Padding(
      // transparent strip under the card: the pointer can travel from the
      // thumb up into the card without it closing
      padding: const EdgeInsets.only(bottom: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            key: _cardKey,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: _glassGradient,
              border: Border.all(color: _glassBorder, width: 1.4),
            ),
            child: ListenableBuilder(
              listenable: hub,
              builder: (context, _) {
                final mine = hub.comments.where((c) => c.mine).toList();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      _TimeChip(_fmtDur(_cAt)),
                      const SizedBox(width: 10),
                      Text('${mine.length}/$kMaxTimeComments Comments',
                          style: bodyStyle(12,
                              color: Colors.white70, weight: FontWeight.w700)),
                    ]),
                    const SizedBox(height: 8),
                    Row(children: [
                      Expanded(
                        child: Focus(
                          onKeyEvent: (n, e) {
                            if (e is KeyDownEvent &&
                                e.logicalKey == LogicalKeyboardKey.escape) {
                              _closeCard();
                              return KeyEventResult.handled;
                            }
                            return KeyEventResult.ignored;
                          },
                          child: TextField(
                            controller: _cText,
                            focusNode: _cFocus,
                            onTap: () =>
                                PlayerHub.instance.commentTyping.value = true,
                            maxLength: 200,
                            maxLines: 1,
                            style: bodyStyle(14),
                            onSubmitted: (_) {
                              _sendComment();
                              _cFocus.requestFocus();
                            },
                            onTapOutside: (e) {
                              // clicks inside the card (icons, delete) keep it open
                              final box = _cardKey.currentContext
                                  ?.findRenderObject() as RenderBox?;
                              if (box != null && box.hasSize) {
                                final local = box.globalToLocal(e.position);
                                if (box.size.contains(local)) return;
                              }
                              if (!PlatformEnv.isDesktop) {
                                _closeCard();
                              } else {
                                _cFocus.unfocus();
                                widget.onCommentBlur?.call();
                                _scheduleCloseCard();
                              }
                            },
                            decoration: InputDecoration(
                              isDense: true,
                              filled: true,
                              fillColor: Colors.black.withAlpha(60),
                              counterText: '',
                              hintText: 'Comment at ${_fmtDur(_cAt)}...',
                              hintStyle: bodyStyle(14, color: Colors.white54),
                              contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 10),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(16),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _scopeIcon(Icons.public_rounded, 'Public', !_cFriends,
                          () => setState(() => _cFriends = false)),
                      const SizedBox(width: 4),
                      _scopeIcon(Icons.group_rounded, 'Friends only', _cFriends,
                          () => setState(() => _cFriends = true)),
                      const SizedBox(width: 8),
                      GlassCircle(
                        size: 36,
                        onTap: _sendComment,
                        child: _cBusy
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white))
                            : const Icon(Icons.send_rounded,
                                size: 18, color: Colors.white),
                      ),
                    ]),
                    const SizedBox(height: 6),
                    _emojiStrip(),
                    if (_cError != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(_cError!,
                            style: bodyStyle(12.5,
                                color: Colors.redAccent,
                                weight: FontWeight.w700)),
                      ),
                    if (mine.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(height: 1, color: Colors.white24),
                      const SizedBox(height: 4),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                            maxHeight: PlatformEnv.isDesktop ? 150 : 88),
                        child: ListView(
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          children: [for (final c in mine) _cardRow(c)],
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCommentCard(BuildContext context) {
    final box = _trackKey.currentContext?.findRenderObject() as RenderBox?;
    final ob = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (!_cOpen || box == null || ob == null || !box.hasSize || !ob.hasSize) {
      return const SizedBox.shrink();
    }
    final origin = box.localToGlobal(Offset.zero, ancestor: ob);
    final screen = ob.size;
    final cardW = math.min(_cardW, screen.width - 24);
    final kbInset = MediaQuery.of(context).viewInsets.bottom;
    final gx = origin.dx + _cFrac * box.size.width;
    final left = (gx - cardW / 2)
        .clamp(12.0, math.max(12.0, screen.width - cardW - 12))
        .toDouble();
    // the card's bottom edge sits above the thumb and comment pins (and above keyboard)
    final baseBottom = screen.height - (origin.dy + 24 + _trackArea / 2 - 42);
    final bottom = math.max(baseBottom, kbInset + 10);
    final card = Positioned(
      left: left,
      bottom: bottom,
      width: cardW,
      child: MouseRegion(
        onEnter: (_) {
          _overCard = true;
          _cCloseT?.cancel();
        },
        onExit: (_) {
          _overCard = false;
          _scheduleCloseCard();
        },
        child: Material(type: MaterialType.transparency, child: _cardBody()),
      ),
    );

    if (PlatformEnv.isDesktop) return card;

    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) {
                final cardBox =
                    _cardKey.currentContext?.findRenderObject() as RenderBox?;
                if (cardBox != null && cardBox.hasSize) {
                  final local = cardBox.globalToLocal(e.position);
                  if (cardBox.size.contains(local)) return;
                }
                final trackLocal = box.globalToLocal(e.position);
                if (box.size.contains(trackLocal)) return;
                _closeCard();
              },
            ),
          ),
          card,
        ],
      ),
    );
  }

  TimeComment? _hitMarker(Offset local, double w, double maxMs) {
    if (!_commentsOn || maxMs <= 0) return null;
    const d = 24.0;
    const stemH = 14.0;
    final topY = _trackArea / 2 - (d + stemH) - 3;
    final botY = _trackArea / 2 - stemH + 2;
    if (local.dy < topY || local.dy > botY) return null;
    TimeComment? best;
    double bestDist = 15.0;
    for (final c in PlayerHub.instance.comments) {
      final mx = (c.time * 1000 / maxMs).clamp(0.0, 1.0) * w;
      final dist = (local.dx - mx).abs();
      if (dist <= bestDist) {
        bestDist = dist;
        best = c;
      }
    }
    return best;
  }

  /// a comment pin rising from the bar: profile picture on a line
  /// (purple border only if yours). Hovering the PFP pops a glass preview above it.
  Widget _marker(TimeComment c, double w, double maxMs) {
    const d = 24.0;
    const stemH = 14.0;
    final at = Duration(milliseconds: (c.time * 1000).round());
    final x = (c.time * 1000 / maxMs).clamp(0.0, 1.0) * w;
    final who = (c.mine && c.user.isEmpty) ? Api.instance.username : c.user;
    return Positioned(
      left: x - d / 2,
      top: 24 + _trackArea / 2 - (d + stemH),
      child: _CommentPinMarker(
        comment: c,
        who: who,
        at: at,
        size: d,
        stemH: stemH,
        onTap: () {
          widget.onSeek(at);
          if (PlayerPrefs.instance.timeComments) {
            PlayerHub.instance.showCommentPop(c);
          }
        },
      ),
    );
  }

  // ---------------------------------------------------------------- preview

  Future<void> _ensurePreview() async {
    final url = widget.previewUrl;
    if (!_hasPreview || url == null) return;
    if (_preview == null) {
      _preview = Player();
      _previewCtrl = VideoController(_preview!);
      await _preview!.setVolume(0);
      if (mounted) setState(() {});
    }
    if (_previewFor != url) {
      _previewFor = url;
      _previewReady = false;
      try {
        await _preview!.open(
          Media(url,
              httpHeaders: (!PlatformEnv.isWeb && url.startsWith('http'))
                  ? Api.instance.headers
                  : null),
          play: false,
        );
        await _preview!.setVolume(0);
        _previewReady = true;
      } catch (e) {
        debugPrint('Seek preview open failed -> $e');
        _previewFor = null;
      }
    } else {
      _previewReady = true;
    }
    _flushSeek();
  }

  void _queuePreviewSeek(int ms) {
    _pendingSeekMs = ms;
    if (!_previewReady) return;
    final since = DateTime.now().difference(_lastSeek).inMilliseconds;
    _seekTimer?.cancel();
    if (since >= 60) {
      _flushSeek();
    } else {
      _seekTimer = Timer(Duration(milliseconds: 60 - since), _flushSeek);
    }
  }

  void _flushSeek() {
    final ms = _pendingSeekMs;
    final p = _preview;
    if (ms == null || p == null || !_previewReady) return;
    _pendingSeekMs = null;
    _lastSeek = DateTime.now();
    p.seek(Duration(milliseconds: ms));
  }

  // --------------------------------------------------------------- geometry

  double _msAt(double dx, double w, double maxMs) =>
      w <= 0 ? 0 : (dx / w).clamp(0.0, 1.0) * maxMs;

  Rect _smallRect(double ms) {
    final origin = _trackOrigin!;
    final screen = _screen!;
    final frac = _lastMaxMs > 0 ? (ms / _lastMaxMs).clamp(0.0, 1.0) : 0.0;
    final gx = origin.dx + frac * _trackWidth;
    final left = (gx - _previewW / 2)
        .clamp(_screenMargin,
            math.max(_screenMargin, screen.width - _previewW - _screenMargin))
        .toDouble();
    final top = origin.dy - _previewGap - _labelH - _previewH;
    return Rect.fromLTWH(left, top, _previewW, _previewH + _labelH);
  }

  Rect _bigRect() {
    final screen = _screen!;
    var w = math.min(screen.width * _bigFraction, _bigMaxWidth);
    var h = w * 9 / 16;
    final maxH = screen.height * _bigMaxHeightFraction;
    if (h > maxH) {
      h = maxH;
      w = h * 16 / 9;
    }
    final total = h + _labelH;
    return Rect.fromLTWH(
        (screen.width - w) / 2, (screen.height - total) / 2, w, total);
  }

  void _setEnlarged(bool v) {
    if (_enlarged == v) return;
    _enlarged = v;
    _zoomUntil = DateTime.now().add(_zoomAnim);
  }

  // ------------------------------------------------------------------ drag

  void _resetCommit() {
    _commitTimer?.cancel();
    _commitTimer = null;
    if (_commitPhase != 0) _preview?.pause();
    _commitPhase = 0;
    _commitMs = null;
  }

  void _start(Offset local, double w, double maxMs) {
    if (maxMs <= 0) return;
    if (_cOpen) _closeCard();
    _resetCommit();
    _lastMaxMs = maxMs;
    _lastDx = local.dx;
    widget.onActive(true);
    final ms = _msAt(local.dx, w, maxMs);
    setState(() {
      _dragMs = ms;
      _overCancel = false;
      _enlarged = false;
    });
    if (_hasPreview) {
      _portal.show();
      _pendingSeekMs = ms.round();
      _ensurePreview();
    }
  }

  void _update(Offset local, double w, double maxMs) {
    final current = _dragMs;
    if (current == null || maxMs <= 0 || _commitPhase != 0) return;
    _lastMaxMs = maxMs;
    final dx = local.dx - _lastDx;
    _lastDx = local.dx;
    final x = current / maxMs * w;
    final center = Offset(x, _trackArea / 2 + _cancelOffset);
    if ((local - center).distance <= _cancelHitRadius ||
        ((local.dy - (_trackArea / 2 + _cancelOffset)).abs() <=
                _cancelHitRadius &&
            _overCancel)) {
      final ms = _msAt(local.dx, w, maxMs);
      setState(() {
        _setEnlarged(false);
        _overCancel = true;
        _dragMs = ms;
      });
      if (_hasPreview) _queuePreviewSeek(ms.round());
      return;
    }
    final origin = _trackOrigin;
    if (_hasPreview && origin != null && _screen != null) {
      final global = origin + local;
      // Entering: the pointer has to reach the small preview above the thumb.
      // Staying: the big preview is centred on the screen, so a pointer that
      // came up from a left/right corner is not inside it. Once enlarged it
      // therefore stays enlarged while the pointer is anywhere above the
      // track (or inside the big preview) and only shrinks when it comes
      // back down to the bar.
      final keep = _enlarged &&
          (local.dy < -(_previewGap + 6) || _bigRect().contains(global));
      final enter = !_enlarged &&
          local.dy < -(_previewGap + 18) &&
          _smallRect(current).contains(global);
      if (keep || enter) {
        var ms = current;
        if (_enlarged) {
          final up = (-local.dy - _previewGap).clamp(0.0, _fineRange);
          final factor = _fineMax - (_fineMax - _fineMin) * (up / _fineRange);
          ms = (current + dx / w * maxMs * factor).clamp(0.0, maxMs);
          _queuePreviewSeek(ms.round());
        }
        setState(() {
          _overCancel = false;
          _setEnlarged(true);
          _dragMs = ms;
        });
        return;
      }
    }
    final ms = _msAt(local.dx, w, maxMs);
    setState(() {
      _overCancel = false;
      _setEnlarged(false);
      _dragMs = ms;
    });
    if (_hasPreview) _queuePreviewSeek(ms.round());
  }

  void _end() {
    final ms = _dragMs;
    if (ms == null) return;
    final cancel = _overCancel;
    final commit = _hasPreview && _enlarged && !cancel;
    _seekTimer?.cancel();
    _pendingSeekMs = null;
    if (commit) {
      _commit(ms);
      widget.onActive(false);
      return;
    }
    if (_hasPreview) _portal.hide();
    setState(() {
      _dragMs = null;
      _overCancel = false;
      _enlarged = false;
      if (cancel && _lastMaxMs > 0) {
        _burstFrac = (ms / _lastMaxMs).clamp(0.0, 1.0);
        _burstId++;
      }
    });
    if (!cancel) widget.onSeek(Duration(milliseconds: ms.round()));
    widget.onActive(false);
  }

  /// Let go on the enlarged preview: the preview jumps to the exact release time
  /// (the last scrub position was never sent to it before) and plays at once, the
  /// real video seeks there too, and the preview only fades once the real video has
  /// caught up with it, so what you saw is what keeps playing.
  void _commit(double ms) {
    final at = Duration(milliseconds: ms.round());
    widget.onSeek(at);
    final hub = PlayerHub.instance;
    if (!hub.playing) hub.player.play();
    _preview?.seek(at);
    _preview?.play();
    setState(() {
      _commitMs = ms;
      _dragMs = null;
      _overCancel = false;
      _commitPhase = 1;
    });
    _commitTimer?.cancel();
    _commitTimer = Timer(_commitAnim, _finishCommit);
  }

  Future<void> _finishCommit() async {
    if (!mounted || _commitPhase != 1) return;
    final main = PlayerHub.instance.player;
    final target = Duration(milliseconds: (_commitMs ?? 0).round());
    final started = DateTime.now();
    // wait until the real video has landed on the target and is not buffering
    while (mounted &&
        _commitPhase == 1 &&
        DateTime.now().difference(started).inMilliseconds < 3500) {
      if (!main.state.buffering &&
          (main.state.position - target).abs() < const Duration(seconds: 3)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    if (!mounted || _commitPhase != 1) return;
    // the preview kept playing meanwhile: line the real video up with it (a short
    // hop inside data it has just loaded), so there is no jump back when it fades
    final pp = _preview?.state.position;
    if (pp != null &&
        (pp - main.state.position).abs() > const Duration(milliseconds: 400)) {
      await main.seek(pp);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      if (!mounted || _commitPhase != 1) return;
    }
    setState(() => _commitPhase = 2);
    _commitTimer = Timer(_fadeAnim, () {
      if (!mounted || _commitPhase != 2) return;
      _preview?.pause();
      _portal.hide();
      setState(() {
        _commitPhase = 0;
        _commitMs = null;
        _enlarged = false;
      });
    });
  }

  void _clearBurst(int id) {
    if (!mounted || id != _burstId) return;
    setState(() => _burstFrac = null);
  }

  // --------------------------------------------------------------- overlay

  Widget _buildDragOverlay(BuildContext context) {
    final ms = _dragMs ?? _commitMs;
    final box = _trackKey.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (ms == null ||
        box == null ||
        overlayBox == null ||
        !box.hasSize ||
        !overlayBox.hasSize ||
        _lastMaxMs <= 0) {
      return const SizedBox.shrink();
    }
    final origin = box.localToGlobal(const Offset(0, 24), ancestor: overlayBox);
    _trackOrigin = origin;
    _trackWidth = box.size.width;
    _screen = overlayBox.size;

    final committing = _commitPhase > 0;
    final Rect rect;
    if (committing) {
      rect = Offset.zero & overlayBox.size;
    } else if (_enlarged) {
      rect = _bigRect();
    } else {
      rect = _smallRect(ms);
    }
    final zooming = DateTime.now().isBefore(_zoomUntil);
    final Duration duration;
    if (committing) {
      duration = _commitAnim;
    } else if (_enlarged || zooming) {
      duration = _zoomAnim;
    } else {
      duration = _scrubAnim;
    }
    final frac = (ms / _lastMaxMs).clamp(0.0, 1.0);
    final gx = origin.dx + frac * _trackWidth;

    return Positioned.fill(
      child: IgnorePointer(
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: duration,
              curve: committing ? Curves.easeInOutCubic : Curves.easeOutCubic,
              left: rect.left,
              top: rect.top,
              width: rect.width,
              height: rect.height,
              child: AnimatedOpacity(
                duration: _fadeAnim,
                opacity: _commitPhase == 2 ? 0 : 1,
                child: _buildPreview(ms, committing),
              ),
            ),
            // drawn in the overlay, so it is above every control
            if (!committing)
              Positioned(
                left: gx - _cancelSize / 2,
                top: origin.dy +
                    _trackArea / 2 +
                    _cancelOffset -
                    _cancelSize / 2,
                child: _buildCancel(),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreview(double ms, bool committing) {
    final radius = committing ? 0.0 : (_enlarged ? 22.0 : 14.0);
    final framePad = committing ? 0.0 : (_enlarged ? 6.0 : 4.0);
    final innerR = math.max(0.0, radius - framePad);
    final time = _fmtDur(Duration(milliseconds: ms.round()));

    final videoView = ClipRRect(
      borderRadius: BorderRadius.circular(innerR),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_previewCtrl != null)
            Video(
              pauseUponEnteringBackgroundMode: !PlatformEnv.isIOS,
              controller: _previewCtrl!,
              controls: NoVideoControls,
              fill: Colors.black,
              subtitleViewConfiguration:
                  const SubtitleViewConfiguration(visible: false),
            ),
          if (!committing)
            AnimatedOpacity(
              duration: const Duration(milliseconds: 120),
              opacity: _overCancel ? 1 : 0,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  decoration: const BoxDecoration(gradient: _glassGradient),
                  alignment: Alignment.center,
                  child: const Text(
                    'Release to cancel',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    if (committing) return videoView;

    final box = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: EdgeInsets.all(framePad),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(radius),
            gradient: _glassGradient,
            border: Border.all(color: _glassBorder, width: 1.4),
            boxShadow: [
              BoxShadow(
                  color: _alpha(Colors.black, 0.5),
                  blurRadius: _enlarged ? 40 : 16),
            ],
          ),
          child: videoView,
        ),
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: box),
        SizedBox(
          height: _labelH,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 3.5),
                  decoration: BoxDecoration(
                    gradient: _glassGradient,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: _glassBorder, width: 1.2),
                  ),
                  child: Text(
                    _enlarged ? 'Release to jump to $time' : time,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCancel() {
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 140),
      opacity: _enlarged ? 0.3 : 1,
      child: AnimatedScale(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutBack,
        scale: _overCancel ? 1.3 : 1.0,
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Container(
              width: _cancelSize,
              height: _cancelSize,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: _overCancel
                    ? LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          _accent.withAlpha(235),
                          _accent.withAlpha(160)
                        ],
                      )
                    : _glassGradient,
                border: Border.all(
                    color: _overCancel ? Colors.white : _glassBorder,
                    width: 1.3),
              ),
              child: const Icon(Icons.close_rounded,
                  color: Colors.white, size: 18),
            ),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ build

  Widget _timePill(String label, {required bool bold}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
          decoration: BoxDecoration(
            gradient: _glassGradient,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _glassBorder, width: 1.1),
          ),
          child: Text(
            label,
            style: bodyStyle(bold ? 13.5 : 13,
                weight: bold ? FontWeight.w800 : FontWeight.w700,
                color: bold ? Colors.white : Colors.white.withAlpha(210)),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final maxMs = widget.duration.inMilliseconds.toDouble();
    final posMs = widget.position.inMilliseconds.toDouble();
    final value =
        maxMs > 0 ? (_dragMs ?? posMs).clamp(0.0, maxMs).toDouble() : 0.0;
    final current = _dragMs != null
        ? Duration(milliseconds: value.round())
        : widget.position;

    final track = LayoutBuilder(builder: (context, c) {
      final w = c.maxWidth;
      final frac = maxMs > 0 ? value / maxMs : 0.0;
      final x = frac * w;
      final dragging = _dragMs != null;
      final big = dragging || _hover;
      final isTouch = !PlatformEnv.isDesktop;
      final barH = isTouch ? 12.0 : 10.0;
      final thumbR = isTouch ? 13.0 : 8.5;
      const activeColor = _accent;
      final burstId = _burstId;

      return MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onHover: (e) {
          if (!_commentsOn || _dragMs != null || maxMs <= 0) return;
          final trackLocal = e.localPosition - const Offset(0, 24);
          final onMarker = _hitMarker(trackLocal, w, maxMs) != null;
          final near = !onMarker &&
              (trackLocal.dx - x).abs() <= thumbR + 8 &&
              (trackLocal.dy - _trackArea / 2).abs() <= 12;
          if (near != _overThumb) _thumbHover(near, frac);
        },
        onExit: (_) {
          setState(() => _hover = false);
          if (_overThumb) _thumbHover(false, frac);
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (_pointerId != null || maxMs <= 0) return;
            _pointerId = e.pointer;
            _pointerDownPos = e.localPosition;
            _pointerMoved = false;
            final trackLocal = e.localPosition - const Offset(0, 24);
            final hit = _hitMarker(trackLocal, w, maxMs);
            if (hit != null) {
              _pointerId = null;
              widget.onSeek(Duration(milliseconds: (hit.time * 1000).round()));
              if (PlayerPrefs.instance.timeComments) {
                PlayerHub.instance.showCommentPop(hit);
              }
              return;
            }
            if (!PlatformEnv.isDesktop &&
                _commentsOn &&
                (trackLocal.dx - x).abs() <= thumbR + 14) {
              _pendingThumbTap = true;
              return;
            }
            _pendingThumbTap = false;
            _start(trackLocal, w, maxMs);
          },
          onPointerMove: (e) {
            if (e.pointer != _pointerId) return;
            final slop = _pendingThumbTap ? 12.0 : 5.0;
            if (_pointerDownPos != null &&
                (e.localPosition - _pointerDownPos!).distance > slop) {
              _pointerMoved = true;
              if (_pendingThumbTap) {
                _pendingThumbTap = false;
                _start(_pointerDownPos! - const Offset(0, 24), w, maxMs);
              }
            }
            if (!_pendingThumbTap) {
              _update(e.localPosition - const Offset(0, 24), w, maxMs);
            }
          },
          onPointerUp: (e) {
            if (e.pointer != _pointerId) return;
            final down = _pointerDownPos;
            final moved = _pointerMoved;
            final wasThumbTap = _pendingThumbTap;
            _pointerId = null;
            _pointerDownPos = null;
            _pendingThumbTap = false;
            if (wasThumbTap && !moved) {
              if (_cOpen) {
                _closeCard();
              } else {
                _openCard(frac);
              }
              return;
            }
            _end();
            if (!moved &&
                down != null &&
                !PlatformEnv.isDesktop &&
                _commentsOn) {
              final trackLocal = down - const Offset(0, 24);
              if ((trackLocal.dx - x).abs() <= thumbR + 12) {
                if (_cOpen) {
                  _closeCard();
                } else {
                  _openCard(frac);
                }
              }
            }
          },
          onPointerCancel: (e) {
            if (e.pointer != _pointerId) return;
            _pointerId = null;
            _pointerDownPos = null;
            _pendingThumbTap = false;
            _end();
          },
          child: SizedBox(
            key: _trackKey,
            height: _trackArea + 24,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (_commentsOn && maxMs > 0)
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: dragging,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 160),
                        opacity: _enlarged ? 0.0 : (dragging ? 0.24 : 1.0),
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            for (final c in PlayerHub.instance.comments)
                              _marker(c, w, maxMs),
                          ],
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  key: const ValueKey('seek_bg_track'),
                  left: 0,
                  right: 0,
                  top: 24 + (_trackArea - barH) / 2,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                      child: Container(
                        height: barH,
                        decoration: BoxDecoration(
                          gradient: _glassGradient,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                              color: Colors.white.withAlpha(90), width: 1.1),
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  key: const ValueKey('seek_fg_track'),
                  left: 0,
                  top: 24 + (_trackArea - barH) / 2,
                  child: Container(
                    width: x,
                    height: barH,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          _accent.withAlpha(240),
                          const Color(0xFFF06292).withAlpha(220),
                        ],
                      ),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                          color: Colors.white.withAlpha(120), width: 0.9),
                      boxShadow: [
                        BoxShadow(
                          color: _accent.withAlpha(big ? 130 : 75),
                          blurRadius: big ? 12 : 6,
                        ),
                      ],
                    ),
                  ),
                ),
                if (!_hasPreview && dragging)
                  Positioned(
                    left: x - _cancelSize / 2,
                    top: 24 + _trackArea / 2 + _cancelOffset - _cancelSize / 2,
                    child: IgnorePointer(child: _buildCancel()),
                  ),
                Positioned(
                  key: const ValueKey('seek_thumb'),
                  left: x - thumbR,
                  top: 24 + _trackArea / 2 - thumbR,
                  child: AnimatedScale(
                    scale: dragging ? 1.22 : (big ? 1.1 : 1.0),
                    duration: const Duration(milliseconds: 140),
                    curve: Curves.easeOutCubic,
                    child: Container(
                      width: thumbR * 2,
                      height: thumbR * 2,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: RadialGradient(
                          colors: [Colors.white, _accent.withAlpha(235)],
                          stops: const [0.35, 1.0],
                        ),
                        border: Border.all(color: Colors.white, width: 1.5),
                        boxShadow: [
                          BoxShadow(
                            color: _alpha(activeColor, big ? 0.75 : 0.45),
                            blurRadius: big ? 14 : 8,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (_burstFrac != null)
                  Positioned(
                    left: _burstFrac! * w - _BubbleBurst.extent / 2,
                    top: 24 + _trackArea / 2 - _BubbleBurst.extent / 2,
                    child: IgnorePointer(
                      child: _BubbleBurst(
                        key: ValueKey(burstId),
                        color: _accent,
                        onDone: () => _clearBurst(burstId),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    });

    final body = Column(mainAxisSize: MainAxisSize.min, children: [
      track,
      if (widget.showTimes) ...[
        const SizedBox(height: 6),
        Row(children: [
          _timePill(_fmtDur(current), bold: true),
          const Spacer(),
          _timePill(_fmtDur(widget.duration), bold: false),
        ]),
      ],
    ]);

    if (!_hasPreview) return body;
    return OverlayPortal(
        controller: _portal,
        overlayChildBuilder: _buildDragOverlay,
        child: OverlayPortal(
            controller: _hoverPortal,
            overlayChildBuilder: _buildCommentCard,
            child: body));
  }
}

class _CommentPinMarker extends StatefulWidget {
  const _CommentPinMarker({
    required this.comment,
    required this.who,
    required this.at,
    required this.size,
    required this.stemH,
    required this.onTap,
  });

  final TimeComment comment;
  final String who;
  final Duration at;
  final double size;
  final double stemH;
  final VoidCallback onTap;

  @override
  State<_CommentPinMarker> createState() => _CommentPinMarkerState();
}

class _CommentPinMarkerState extends State<_CommentPinMarker> {
  final _portal = OverlayPortalController();
  final _pfpKey = GlobalKey();
  bool _hovered = false;

  void _setHover(bool v) {
    if (_hovered == v) return;
    _hovered = v;
    if (v) {
      _portal.show();
    } else {
      _portal.hide();
    }
    if (mounted) setState(() {});
  }

  Widget _buildGlassTooltip(BuildContext context) {
    final box = _pfpKey.currentContext?.findRenderObject() as RenderBox?;
    final ob = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (!_hovered || box == null || ob == null || !box.hasSize || !ob.hasSize) {
      return const SizedBox.shrink();
    }
    final origin = box.localToGlobal(Offset.zero, ancestor: ob);
    final screen = ob.size;
    const maxW = 260.0;
    final centerX = origin.dx + box.size.width / 2;
    final left = (centerX - maxW / 2)
        .clamp(12.0, math.max(12.0, screen.width - maxW - 12))
        .toDouble();
    final bottom = screen.height - origin.dy + 8;
    final c = widget.comment;

    return Positioned(
      left: left,
      bottom: bottom,
      width: maxW,
      child: IgnorePointer(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.92, end: 1.0),
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutBack,
            builder: (context, scale, child) => Transform.scale(
              scale: scale,
              alignment: Alignment.bottomCenter,
              child: child,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(11, 8, 12, 9),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    gradient: _glassGradient,
                    border: Border.all(color: _glassBorder, width: 1.2),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black54,
                        blurRadius: 14,
                        offset: Offset(0, 4),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              c.mine ? 'You' : widget.who,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: bodyStyle(12,
                                  weight: FontWeight.w800,
                                  color: c.mine ? _accent : Colors.white),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            c.friendsOnly
                                ? Icons.group_rounded
                                : Icons.public_rounded,
                            size: 12,
                            color: Colors.white60,
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1.5),
                            decoration: BoxDecoration(
                              color: _accent.withAlpha(55),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: _accent.withAlpha(140)),
                            ),
                            child: Text(
                              _fmtDur(widget.at),
                              style: bodyStyle(10.5, weight: FontWeight.w800),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        c.text,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: bodyStyle(12.5,
                            weight: FontWeight.w600,
                            color: Colors.white.withAlpha(235),
                            height: 1.25),
                      ),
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

  @override
  Widget build(BuildContext context) {
    final c = widget.comment;
    final lineColor = c.mine ? _accent : Colors.white70;
    return OverlayPortal(
      controller: _portal,
      overlayChildBuilder: _buildGlassTooltip,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => _setHover(true),
            onExit: (_) => _setHover(false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => widget.onTap(),
              onTap: widget.onTap,
              child: AnimatedScale(
                scale: _hovered ? 1.15 : 1.0,
                duration: const Duration(milliseconds: 140),
                child: SizedBox(
                  key: _pfpKey,
                  child: _Pfp(
                    user: widget.who,
                    size: widget.size,
                    ring: c.mine ? _accent : (_hovered ? Colors.white : null),
                    ringWidth: 2.2,
                  ),
                ),
              ),
            ),
          ),
          Container(
            width: 2,
            height: widget.stemH,
            decoration: BoxDecoration(
              color: lineColor,
              borderRadius: BorderRadius.circular(1),
            ),
          ),
        ],
      ),
    );
  }
}

/// Round profile picture (used for the comment bubbles on the seek bar).
class _Pfp extends StatelessWidget {
  const _Pfp({
    required this.user,
    required this.size,
    this.ring,
    this.ringWidth = 2,
  });
  final String user;
  final double size;
  final Color? ring;
  final double ringWidth;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0xFF2A2140),
        border:
            ring == null ? null : Border.all(color: ring!, width: ringWidth),
        boxShadow: [
          BoxShadow(color: Colors.black.withAlpha(120), blurRadius: 5),
        ],
      ),
      child: ClipOval(
        child: Image.network(
          Api.instance
              .uri('/api/social/avatar/${Uri.encodeComponent(user)}')
              .toString(),
          headers: Api.instance.headers,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Icon(Icons.person_rounded,
              size: size * 0.62, color: Colors.white38),
        ),
      ),
    );
  }
}

/// The cancelled thumb pops like a bubble: it swells, bursts into a ring and droplets.
class _BubbleBurst extends StatefulWidget {
  static const double extent = 84;

  final Color color;
  final VoidCallback onDone;

  const _BubbleBurst({super.key, required this.color, required this.onDone});

  @override
  State<_BubbleBurst> createState() => _BubbleBurstState();
}

class _BubbleBurstState extends State<_BubbleBurst>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 420));

  @override
  void initState() {
    super.initState();
    _c.forward().whenComplete(() => widget.onDone());
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) => CustomPaint(
        size: const Size.square(_BubbleBurst.extent),
        painter: _BurstPainter(t: _c.value, color: widget.color),
      ),
    );
  }
}

class _BurstPainter extends CustomPainter {
  static const int _drops = 10;
  static const double _popEnd = 0.18;

  final double t;
  final Color color;

  _BurstPainter({required this.t, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final fade = (1 - t).clamp(0.0, 1.0).toDouble();

    if (t < _popEnd) {
      final k = t / _popEnd;
      final r = 8 + 6 * Curves.easeOut.transform(k);
      canvas.drawCircle(c, r, Paint()..color = _alpha(color, 1 - k * 0.4));
      canvas.drawCircle(
        c.translate(-r * 0.3, -r * 0.3),
        r * 0.28,
        Paint()..color = _alpha(Colors.white, 0.7 * (1 - k)),
      );
    }

    final rt = Curves.easeOutCubic.transform(t);
    final ringR = 10 + 24 * rt;
    canvas.drawCircle(
      c,
      ringR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.6 + 2.6 * fade
        ..color = _alpha(Color.lerp(color, Colors.white, 0.35)!, 0.85 * fade),
    );

    if (t > 0.08) {
      final dt = ((t - 0.08) / 0.92).clamp(0.0, 1.0).toDouble();
      final dist = 12 + 26 * Curves.easeOutQuart.transform(dt);
      final dropR = 3.0 * (1 - dt) + 0.4;
      for (var i = 0; i < _drops; i++) {
        final angle = i * 2 * math.pi / _drops + 0.25 + (i.isEven ? 0.0 : 0.12);
        final reach = dist * (i.isEven ? 1.0 : 0.82);
        final p = c + Offset(math.cos(angle), math.sin(angle)) * reach;
        canvas.drawCircle(
          p,
          dropR * (i.isEven ? 1.0 : 0.75),
          Paint()
            ..color = _alpha(
                Color.lerp(color, Colors.white, 0.25 + 0.5 * dt)!, 1 - dt),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _BurstPainter old) =>
      old.t != t || old.color != color;
}
