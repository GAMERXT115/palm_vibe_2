import 'dart:async';

enum PlaybackStatus { stopped, playing, paused }
enum PressedButton { play, pause, next, previous, fastForward, rewind, stop, unknown }

class MusicMetadata {
  final String? title, artist, album, albumArtist, thumbnail;
  const MusicMetadata({this.title, this.artist, this.album, this.albumArtist, this.thumbnail});
}

class SMTCConfig {
  final bool fastForwardEnabled, nextEnabled, pauseEnabled, playEnabled, rewindEnabled, prevEnabled, stopEnabled;
  const SMTCConfig({
    this.fastForwardEnabled = false,
    this.nextEnabled = false,
    this.pauseEnabled = false,
    this.playEnabled = false,
    this.rewindEnabled = false,
    this.prevEnabled = false,
    this.stopEnabled = false,
  });
}

class SMTCWindows {
  SMTCWindows({MusicMetadata? metadata, SMTCConfig? config});
  static Future<void> initialize() async {}
  void setPlaybackStatus(PlaybackStatus status) {}
  void updateMetadata(MusicMetadata metadata) {}
  void enableSmtc() {}
  void disableSmtc() {}
  void dispose() {}
  Stream<PressedButton> get buttonPressStream => const Stream.empty();
}
