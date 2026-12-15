import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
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

final class PalmVibePipManager: NSObject,
  AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  private let channel: FlutterMethodChannel
  private var pipController: AVPictureInPictureController?
  private var displayLayer: AVSampleBufferDisplayLayer?
  private weak var hostView: UIView?
  private var renderTimer: Timer?

  private var hasMedia = false
  private var isPlaying = false
  private var titleText = "Palm Vibe"
  private var subtitleText = ""
  private var durationSec: Double = 0
  private var positionSec: Double = 0
  private var playbackRate: Double = 1.0
  private var posterImage: UIImage?
  private var lastPosterUrl = ""

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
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
    stopLoop()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any] else {
      if call.method == "startPip" {
        startPip()
      } else if call.method == "stopPip" {
        stopPip()
      }
      result(nil)
      return
    }
    switch call.method {
    case "sync":
      hasMedia = args["hasMedia"] as? Bool ?? false
      isPlaying = args["playing"] as? Bool ?? false
      titleText = args["title"] as? String ?? "Palm Vibe"
      subtitleText = args["subtitle"] as? String ?? ""
      durationSec = args["duration"] as? Double ?? 0
      positionSec = args["position"] as? Double ?? 0
      playbackRate = args["rate"] as? Double ?? 1.0
      if let pUrl = args["posterUrl"] as? String, !pUrl.isEmpty, pUrl != lastPosterUrl {
        lastPosterUrl = pUrl
        let headers = args["headers"] as? [String: String] ?? [:]
        fetchPoster(urlStr: pUrl, headers: headers)
      }
      if !hasMedia {
        stopPip()
      } else {
        ensureSetup()
        pipController?.invalidatePlaybackState()
        if pipController?.isPictureInPictureActive == true {
          pushCurrentFrame()
        }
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

  private func fetchPoster(urlStr: String, headers: [String: String]) {
    guard let url = URL(string: urlStr) else { return }
    var req = URLRequest(url: url)
    for (k, v) in headers {
      req.setValue(v, forHTTPHeaderField: k)
    }
    URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
      guard let data = data, let img = UIImage(data: data) else { return }
      DispatchQueue.main.async {
        self?.posterImage = img
      }
    }.resume()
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
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)

    if pipController != nil, hostView?.window != nil {
      return
    }
    guard let root = activeWindowRootView() else { return }
    hostView?.removeFromSuperview()

    let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    container.isUserInteractionEnabled = false
    container.alpha = 0.01
    root.insertSubview(container, at: 0)
    self.hostView = container

    let layer = AVSampleBufferDisplayLayer()
    layer.frame = container.bounds
    layer.videoGravity = .resizeAspect
    container.layer.addSublayer(layer)
    self.displayLayer = layer

    let source = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: layer,
      playbackDelegate: self
    )
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    if #available(iOS 14.2, *) {
      controller.canStartPictureInPictureAutomaticallyFromInline = true
    }
    self.pipController = controller
    pushCurrentFrame()
  }

  @objc private func onDidEnterBackground() {
    guard hasMedia && isPlaying else { return }
    ensureSetup()
    pushCurrentFrame()
    if let pip = pipController, !pip.isPictureInPictureActive {
      pip.startPictureInPicture()
    }
  }

  @objc private func onDidBecomeActive() {
    stopLoop()
    channel.invokeMethod("pipState", arguments: false)
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
  }

  private func startPip() {
    guard hasMedia else { return }
    ensureSetup()
    pushCurrentFrame()
    if let pip = pipController, !pip.isPictureInPictureActive {
      pip.startPictureInPicture()
    }
  }

  private func stopPip() {
    stopLoop()
    if pipController?.isPictureInPictureActive == true {
      pipController?.stopPictureInPicture()
    }
  }

  private func startLoop() {
    stopLoop()
    pushCurrentFrame()
    renderTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
      guard let self = self else { return }
      if self.isPlaying {
        self.positionSec += (1.0 / 12.0) * self.playbackRate
      }
      self.pushCurrentFrame()
    }
  }

  private func stopLoop() {
    renderTimer?.invalidate()
    renderTimer = nil
  }

  // MARK: - AVPictureInPictureControllerDelegate

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    startLoop()
    channel.invokeMethod("pipState", arguments: true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    stopLoop()
    channel.invokeMethod("pipState", arguments: false)
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    stopLoop()
    channel.invokeMethod("pipState", arguments: false)
  }

  // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    isPlaying = playing
    channel.invokeMethod("pipCommand", arguments: playing ? "play" : "pause")
    controller.invalidatePlaybackState()
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ controller: AVPictureInPictureController
  ) -> CMTimeRange {
    let dur = max(durationSec, 1.0)
    return CMTimeRange(
      start: .zero,
      duration: CMTime(seconds: dur, preferredTimescale: 600)
    )
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ controller: AVPictureInPictureController
  ) -> Bool {
    return !isPlaying
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {
    pushCurrentFrame()
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    let delta = CMTimeGetSeconds(skipInterval)
    positionSec = max(0, positionSec + delta)
    channel.invokeMethod("pipSeekBy", arguments: delta)
    controller.invalidatePlaybackState()
    completionHandler()
  }

  // MARK: - Frame + Subtitle Renderer

  private func pushCurrentFrame() {
    guard let layer = displayLayer else { return }
    let w = 640
    let h = 360
    let size = CGSize(width: w, height: h)
    let renderer = UIGraphicsImageRenderer(size: size)
let image = renderer.image { ctx in
let cg = ctx.cgContext
cg.setFillColor(UIColor(red: 0.05, green: 0.03, blue: 0.09, alpha: 1).cgColor)
cg.fill(CGRect(origin: .zero, size: size))
if let poster = posterImage {
poster.draw(in: CGRect(origin: .zero, size: size), blendMode: .normal, alpha: 0.35)
}
// Top title pill
let titlePara = NSMutableParagraphStyle()
titlePara.alignment = .center
titlePara.lineBreakMode = .byTruncatingTail
let titleAttrs: [NSAttributedString.Key: Any] = [
.font: UIFont.systemFont(ofSize: 16, weight: .bold),
.foregroundColor: UIColor.white.withAlphaComponent(0.9),
.paragraphStyle: titlePara,
]
(titleText as NSString).draw(
in: CGRect(x: 24, y: 14, width: CGFloat(w - 48), height: 24),
withAttributes: titleAttrs
)
// Live subtitle bubble at the bottom of the PiP frame
let sub = subtitleText.trimmingCharacters(in: .whitespacesAndNewlines)
if !sub.isEmpty {
let subPara = NSMutableParagraphStyle()
subPara.alignment = .center
subPara.lineBreakMode = .byWordWrapping
let subAttrs: [NSAttributedString.Key: Any] = [
.font: UIFont.systemFont(ofSize: 22, weight: .heavy),
.foregroundColor: UIColor.white,
.paragraphStyle: subPara,
]
let maxTextW = CGFloat(w - 56)
let bounds = (sub as NSString).boundingRect(
with: CGSize(width: maxTextW, height: 120),
options: [.usesLineFragmentOrigin, .usesFontLeading],
attributes: subAttrs,
context: nil
)
let boxW = ceil(bounds.width) + 28
let boxH = ceil(bounds.height) + 14
let boxRect = CGRect(
x: (CGFloat(w) - boxW) / 2,
y: CGFloat(h) - boxH - 18,
width: boxW,
height: boxH
)
let pillPath = UIBezierPath(roundedRect: boxRect, cornerRadius: 12)
UIColor.black.withAlphaComponent(0.76).setFill()
pillPath.fill()
UIColor(red: 0.88, green: 0.25, blue: 0.98, alpha: 0.65).setStroke()
pillPath.lineWidth = 1.5
pillPath.stroke()
(sub as NSString).draw(
in: boxRect.insetBy(dx: 14, dy: 7),
withAttributes: subAttrs
)
}
}
guard let sample = makeSampleBuffer(from: image, width: w, height: h) else { return }
if layer.status == .failed {
layer.flush()
}
layer.enqueue(sample)
}
private func makeSampleBuffer(from image: UIImage, width: Int, height: Int) -> CMSampleBuffer? {
var pixelBuffer: CVPixelBuffer?
let attrs: [CFString: Any] = [
kCVPixelBufferCGImageCompatibilityKey: true,
kCVPixelBufferCGBitmapContextCompatibilityKey: true,
]
let status = CVPixelBufferCreate(
kCFAllocatorDefault,
width,
height,
kCVPixelFormatType_32BGRA,
attrs as CFDictionary,
&pixelBuffer
)
guard status == kCVReturnSuccess, let pb = pixelBuffer, let cgImg = image.cgImage else {
return nil
}
CVPixelBufferLockBaseAddress(pb, [])
if let base = CVPixelBufferGetBaseAddress(pb) {
let cs = CGColorSpaceCreateDeviceRGB()
if let ctx = CGContext(
data: base,
width: width,
height: height,
bitsPerComponent: 8,
bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
space: cs,
bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
) {
ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: width, height: height))
}
}
CVPixelBufferUnlockBaseAddress(pb, [])
var formatDesc: CMFormatDescription?
CMVideoFormatDescriptionCreateForImageBuffer(
allocator: kCFAllocatorDefault,
imageBuffer: pb,
formatDescriptionOut: &formatDesc
)
guard let desc = formatDesc else { return nil }
let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
var timing = CMSampleTimingInfo(
duration: CMTime(value: 1, timescale: 15),
presentationTimeStamp: now,
decodeTimeStamp: .invalid
)
var sampleBuffer: CMSampleBuffer?
CMSampleBufferCreateReadyWithImageBuffer(
allocator: kCFAllocatorDefault,
imageBuffer: pb,
formatDescription: desc,
sampleTiming: &timing,
sampleBufferOut: &sampleBuffer
)
return sampleBuffer
}
}
