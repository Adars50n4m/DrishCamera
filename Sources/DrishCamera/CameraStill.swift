#if canImport(UIKit) && canImport(CoreImage) && !os(Android)
import AVFoundation
import CoreImage
import ImageIO
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// Photos after the shutter : only the frame
// ratio crop and the front-camera mirror setting, then one HEIF / JPEG. A photo
// that needs neither is handed on untouched (no decode, no re-encode). The
// camera does no other image work of its own.
// ─────────────────────────────────────────────────────────────────────────────

/// The one Core Image context of the camera (crop / mirror of a still, the
/// shutter's small flying picture). Made on first use, never on a frame path.
enum DrishCameraCI {
    nonisolated(unsafe) static let context = CIContext(options: [.cacheIntermediates: false])
}

struct DrishStillJob: Sendable {
    var ratio: DrishCameraRatio
    /// Front camera with "Mirror front camera" on: saved like the preview.
    var mirror = false
    var heif = true
    var name = "Camera"
}

enum DrishStillProcessor {
    /// The processed file (the input is removed when a new one is written);
    /// nil only when the input can't be read at all.
    static func process(_ url: URL, job: DrishStillJob) async -> URL? {
        await Task.detached(priority: .userInitiated) { () -> URL? in
            run(url, job: job)
        }.value
    }

    /// Upright pixel size of the file (orientation applied), without decoding it.
    static func uprightSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.doubleValue else { return nil }
        let orientation = (props[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
        return orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    private static func run(_ url: URL, job: DrishStillJob) -> URL? {
        let started = CFAbsoluteTimeGetCurrent()
        var cropNeeded = false
        if let size = uprightSize(url) {
            let wanted = job.ratio.aspect(landscape: size.width > size.height)
            cropNeeded = abs(size.width / size.height - wanted) > 0.01
        }
        guard job.mirror || cropNeeded else { return url }
        guard var still = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return url }
        still = still.transformed(by: CGAffineTransform(translationX: -still.extent.minX, y: -still.extent.minY))
        if job.mirror {
            still = still.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -still.extent.width, y: 0))
        }
        if cropNeeded {
            let size = still.extent.size
            let crop = DrishCameraCrop.pixelCrop(width: Int(size.width), height: Int(size.height),
                                                aspect: job.ratio.aspect(landscape: size.width > size.height))
            still = still.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        }
        let context = DrishCameraCI.context
        let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
        let heif = job.heif ? context.heifRepresentation(of: still, format: .RGBA8, colorSpace: space, options: options) : nil
        guard let encoded = heif ?? context.jpegRepresentation(of: still, colorSpace: space, options: options) else { return url }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("drish-camera-\(UUID().uuidString).\(heif != nil ? "heic" : "jpg")")
        guard (try? encoded.write(to: out, options: .atomic)) != nil else { return url }
        try? FileManager.default.removeItem(at: url)
        DrishCameraLog.note("[Still] \(Int(still.extent.width))x\(Int(still.extent.height)) ratio=\(job.ratio.rawValue) crop=\(cropNeeded) mirror=\(job.mirror) \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
        return out
    }

    #if DEBUG && targetEnvironment(simulator)
    /// A still from a frame buffer (Simulator feed, never a device photo).
    static func file(from buffer: CVPixelBuffer) -> URL? {
        let image = CIImage(cvPixelBuffer: buffer)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let data = DrishCameraCI.context.jpegRepresentation(of: image, colorSpace: space, options: [:]) else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-\(UUID().uuidString).jpg")
        return (try? data.write(to: out, options: .atomic)) != nil ? out : nil
    }
    #endif
}

#if DEBUG && targetEnvironment(simulator)
/// A sample buffer around `buffer` with the given time (Simulator feed only).
enum DrishSampleBuffers {
    static func make(_ buffer: CVPixelBuffer, time: CMTime, duration: CMTime = .invalid, displayNow: Bool = false) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        if displayNow, let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// The Simulator has no AVCaptureVideoPreviewLayer picture: the synthetic
/// feed's frames are shown here instead (Debug Simulator builds only).
final class DrishSimFeedDisplay: @unchecked Sendable {
    final class View: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }

    let view: View
    private let layer: AVSampleBufferDisplayLayer

    @MainActor
    init() {
        view = View()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        layer = view.displayLayer
        layer.videoGravity = .resizeAspectFill
    }

    /// Frame queue.
    func show(_ buffer: CVPixelBuffer, time: CMTime) {
        guard let sample = DrishSampleBuffers.make(buffer, time: time, displayNow: true) else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(sample)
    }
}

/// DRISH_DEBUG_CAMERA_FEED=<image path on the Mac>: the Simulator has no
/// camera, so this feeds that picture as live 1080×1920 frames at 30 fps
/// (slow drift so it reads as video) through the REAL frame path: the router
/// (shutter's flying still, thaw, writer). Debug Simulator builds only.
final class DrishSyntheticFeed: @unchecked Sendable {
    static var path: String? {
        let value = ProcessInfo.processInfo.environment["DRISH_DEBUG_CAMERA_FEED"]
        return value?.isEmpty == false ? value : nil
    }

    private let router: DrishCameraFrameRouter
    let display: DrishSimFeedDisplay
    private let base: CIImage
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var index = 0
    let width = 1080, height = 1920

    @MainActor
    init?(router: DrishCameraFrameRouter) {
        guard let path = Self.path, let image = CIImage(contentsOf: URL(fileURLWithPath: path),
                                                        options: [.applyOrientationProperty: true]) else { return nil }
        self.router = router
        display = DrishSimFeedDisplay()
        base = image
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                                         kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
    }

    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: router.queue)
        source.schedule(deadline: .now(), repeating: 1.0 / 30)
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
        timer = source
        print("[CameraFeed] synthetic feed started \(width)x\(height)")
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard let pool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        index += 1
        // Aspect-fill + a slow drift (±1.5 %).
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        let scale = max(target.width / base.extent.width, target.height / base.extent.height) * 1.03
        let drift = CGFloat(sin(Double(index) / 45)) * 0.015 * target.width
        let placed = base.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (placed.extent.width - target.width) / 2 - placed.extent.minX + drift
        let dy = (placed.extent.height - target.height) / 2 - placed.extent.minY
        let frame = placed.transformed(by: CGAffineTransform(translationX: -dx, y: -dy)).cropped(to: target)
        DrishCameraCI.context.render(frame, to: buffer, bounds: target,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        guard let sample = DrishSampleBuffers.make(buffer, time: now, duration: CMTime(value: 1, timescale: 30)) else { return }
        display.show(buffer, time: now)
        router.handleVideo(sample)
    }
}
#endif
#endif
