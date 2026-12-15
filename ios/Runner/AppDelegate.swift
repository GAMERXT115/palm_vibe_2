import AVFoundation
import AVKit
import CoreMedia
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var pipManager: PalmVibePipManager?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PalmVibePip")
    if let messenger = registrar?.messenger() {
      let channel = FlutterMethodChannel(name: "palmvibe/pip", binaryMessenger: messenger)
      let mgr = PalmVibePipManager(channel: channel)
      self.pipManager = mgr
      channel.setMethodCallHandler { [weak mgr] call, result in
        mgr?.handle(call, result: result)
      }
    }
  }
}

private final class PlayerLayerView: UIView {
  override class var layerClass: AnyClass { AVPlayerLayer.self }
  var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

// media_kit draws into a Flutter texture, which iOS cannot put into Picture-in-Picture.
// So a silent AVPlayer follows it in the foreground, and takes over when PiP starts.
final class PalmVibePipManager: NSObject, AVPictureInPictureControllerDelegate {
  private let channel: FlutterMethodChannel
  private let player = AVPlayer()
  private var hostView: PlayerLayerView?
  private var pipController: AVPictureInPictureController?
  private var statusObservation: NSKeyValueObservation?
  private var tickObserver: Any?

  private var hasMedia = false
  private var isPlaying = false
  private var positionSec: Double = 0
  private var rate: Float = 1.0
  private var volume: Float = 1.0
  private var currentUrl = ""
  private var subtitleLabel = ""
  private var pipActive = false
  private var restoring = false
  private var seeking = false
  private var lastProblem: String?

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    player.volume = 0
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onWillResignActive),
      name: UIApplication.willResignActiveNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    stopTicking()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "sync":
      if let args = call.arguments as? [String: Any] {
        sync(args)
      }
      result(nil)
    case "startPip":
      startPip()
      result(nil)
    case "stopPip":
      stopPip()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func sync(_ args: [String: Any]) {
    hasMedia = args["hasMedia"] as? Bool ?? false
    let url = args["url"] as? String ?? ""
    let label = args["subtitleLabel"] as? String ?? ""
    rate = Float((args["rate"] as? NSNumber)?.doubleValue ?? 1.0)
    volume = Float(min(max((args["volume"] as? NSNumber)?.doubleValue ?? 100, 0), 100) / 100)

    if !hasMedia || url.isEmpty {
      unload()
      return
    }

    // While PiP is showing, this player is in charge: Flutter's copy is paused.
    if !pipActive {
      isPlaying = args["playing"] as? Bool ?? false
      positionSec = (args["position"] as? NSNumber)?.doubleValue ?? 0
    }

    ensureSetup()
    if url != currentUrl {
      subtitleLabel = label
      load(url, headers: args["headers"] as? [String: String] ?? [:])
    } else {
      if label != subtitleLabel {
        subtitleLabel = label
        applySubtitle()
      }
      if !pipActive {
        follow(tolerance: 2.0)
      }
    }
  }

  private func load(_ urlString: String, headers: [String: String]) {
    let url: URL?
    if urlString.hasPrefix("/") {
      url = URL(fileURLWithPath: urlString)
    } else {
      url = URL(string: urlString)
    }
    guard let target = url else { return }
    currentUrl = urlString
    seeking = false

    let asset = AVURLAsset(url: target, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
    let item = AVPlayerItem(asset: asset)
    statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
      DispatchQueue.main.async {
        guard let self = self, observed === self.player.currentItem else { return }
        if observed.status == .readyToPlay {
          self.applySubtitle()
          self.follow(tolerance: 0.5)
        } else if observed.status == .failed {
          if urlString.contains("/api/hls/index.m3u8") {
            // retry without the subtitle playlist
            let plain = urlString.replacingOccurrences(of: "/api/hls/index.m3u8", with: "/api/hls/video.m3u8")
            self.load(plain, headers: headers)
            self.currentUrl = urlString
          } else {
            self.lastProblem = "PiP could not load the video: \(observed.error?.localizedDescription ?? "unknown error")"
          }
        }
      }
    }
    player.replaceCurrentItem(with: item)
  }

  private func unload() {
    stopPip()
    statusObservation = nil
    player.pause()
    player.replaceCurrentItem(with: nil)
    currentUrl = ""
  }

  /// Move to Flutter's position and match its play/pause state.
  private func follow(tolerance: Double) {
    guard player.currentItem?.status == .readyToPlay else { return }
    let now = CMTimeGetSeconds(player.currentTime())
    if !seeking && (!now.isFinite || abs(now - positionSec) > tolerance) {
      seeking = true
      let slack = CMTime(seconds: 0.5, preferredTimescale: 600)
      player.seek(
        to: CMTime(seconds: positionSec, preferredTimescale: 600),
        toleranceBefore: slack,
        toleranceAfter: slack
      ) { [weak self] _ in
        self?.seeking = false
      }
    }
    if isPlaying {
      activateAudio()
      if player.rate != rate { player.rate = rate }
    } else if player.rate != 0 {
      player.pause()
    }
  }

  /// iOS only starts PiP by itself for a playback session that does not mix.
  private func activateAudio() {
    let session = AVAudioSession.sharedInstance()
    if session.category == .playback && session.categoryOptions.isEmpty { return }
    try? session.setCategory(.playback, mode: .moviePlayback, options: [])
    try? session.setActive(true)
  }

  private func applySubtitle() {
    guard let item = player.currentItem,
      let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible)
    else { return }
    if subtitleLabel.isEmpty {
      item.select(nil, in: group)
      return
    }
    let wanted = subtitleLabel.lowercased()
    let match = group.options.first { wanted.hasSuffix($0.displayName.lowercased()) }
    item.select(match ?? group.options.first, in: group)
  }

  private func activeWindow() -> UIWindow? {
    for scene in UIApplication.shared.connectedScenes {
      if let ws = scene as? UIWindowScene {
        if let key = ws.windows.first(where: { $0.isKeyWindow }) ?? ws.windows.first {
          return key
        }
      }
    }
    return nil
  }

  private func ensureSetup() {
    guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
    if pipController != nil, hostView?.window != nil {
      return
    }
    guard let window = activeWindow() else { return }
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
    try? AVAudioSession.sharedInstance().setActive(true)
    hostView?.removeFromSuperview()

    // iOS starts PiP by itself only for a full-size, visible player. It sits
    // behind the opaque Flutter view, so it is never actually seen.
    let container = PlayerLayerView(frame: window.bounds)
    container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.isUserInteractionEnabled = false
    container.playerLayer.player = player
    container.playerLayer.videoGravity = .resizeAspect
    window.insertSubview(container, at: 0)
    hostView = container

    let controller = AVPictureInPictureController(playerLayer: container.playerLayer)
    controller?.delegate = self
    if #available(iOS 14.2, *) {
      controller?.canStartPictureInPictureAutomaticallyFromInline = true
    }
    pipController = controller
  }

  @objc private func onWillResignActive() {
    guard hasMedia && isPlaying else { return }
    activateAudio()
    if player.rate == 0 { player.rate = rate }
  }

  @objc private func onDidEnterBackground() {
    guard hasMedia && isPlaying else { return }
    // Note why PiP did not appear, to show when the app is opened again.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self = self, !self.pipActive,
        UIApplication.shared.applicationState == .background
      else { return }
      let ready = self.player.currentItem?.status == .readyToPlay
      let possible = self.pipController?.isPictureInPicturePossible == true
      self.lastProblem = self.lastProblem ?? "PiP did not start (video ready: \(ready), PiP possible: \(possible))"
    }
  }

  @objc private func onDidBecomeActive() {
    if pipController?.isPictureInPictureActive == true {
      restoring = true
      pipController?.stopPictureInPicture()
    }
    if let problem = lastProblem {
      lastProblem = nil
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        self?.channel.invokeMethod("pipError", arguments: problem)
      }
    }
  }

  private func startPip() {
    guard hasMedia else { return }
    ensureSetup()
    if let pip = pipController, !pip.isPictureInPictureActive {
      pip.startPictureInPicture()
    }
  }

  private func stopPip() {
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
  }

  private func startTicking() {
    stopTicking()
    tickObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
      queue: .main
    ) { [weak self] time in
      guard let self = self, self.pipActive, !self.seeking else { return }
      let seconds = CMTimeGetSeconds(time)
      guard seconds.isFinite, self.player.currentItem?.status == .readyToPlay else { return }
      self.positionSec = seconds
      self.channel.invokeMethod("pipTick", arguments: ["position": seconds])
    }
  }

  private func stopTicking() {
    if let observer = tickObserver {
      player.removeTimeObserver(observer)
      tickObserver = nil
    }
  }

  private func handBack(playing: Bool) {
    guard pipActive else { return }
    pipActive = false
    stopTicking()
    player.volume = 0
    let now = CMTimeGetSeconds(player.currentTime())
    if now.isFinite && player.currentItem?.status == .readyToPlay {
      positionSec = now
    }
    isPlaying = playing
    if !playing { player.pause() }
    channel.invokeMethod(
      "pipState",
      arguments: ["active": false, "playing": playing, "position": positionSec]
    )
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    pipActive = true
    restoring = false
    lastProblem = nil
    follow(tolerance: 1.0)
    player.volume = volume
    startTicking()
    channel.invokeMethod("pipState", arguments: ["active": true])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    restoring = true
    completionHandler(true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    // Returning to the app keeps it playing; closing the PiP window pauses it.
    handBack(playing: restoring && player.rate != 0)
    restoring = false
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    lastProblem = "PiP failed to start: \(error.localizedDescription)"
    handBack(playing: isPlaying)
  }
}