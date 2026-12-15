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

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    player.volume = 0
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
          print("[PiP] could not load video: \(String(describing: observed.error))")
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
      if player.rate != rate { player.rate = rate }
    } else if player.rate != 0 {
      player.pause()
    }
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

  private func activeWindowRootView() -> UIView? {
    for scene in UIApplication.shared.connectedScenes {
      if let ws = scene as? UIWindowScene {
        if let key = ws.windows.first(where: { $0.isKeyWindow }) ?? ws.windows.first {
          return key.rootViewController?.view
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
    guard let root = activeWindowRootView() else { return }
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    try? AVAudioSession.sharedInstance().setActive(true)
    hostView?.removeFromSuperview()

    // Has to be in the window for PiP to start, but should not be seen.
    let container = PlayerLayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    container.isUserInteractionEnabled = false
    container.alpha = 0.01
    container.playerLayer.player = player
    container.playerLayer.videoGravity = .resizeAspect
    root.insertSubview(container, at: 0)
    hostView = container

    let controller = AVPictureInPictureController(playerLayer: container.playerLayer)
    controller?.delegate = self
    if #available(iOS 14.2, *) {
      controller?.canStartPictureInPictureAutomaticallyFromInline = true
    }
    pipController = controller
  }

  @objc private func onDidEnterBackground() {
    // Fallback in case iOS did not start PiP by itself.
    guard hasMedia && isPlaying else { return }
    startPip()
  }

  @objc private func onDidBecomeActive() {
    if pipController?.isPictureInPictureActive == true {
      restoring = true
      pipController?.stopPictureInPicture()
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
    print("[PiP] failed to start: \(error)")
    handBack(playing: isPlaying)
  }
}