import CoreGraphics
import Foundation

// ─────────────────────────────────────────────────────────────────────────────
// Pure camera logic (no UIKit / AVFoundation): the aspect-ratio crop math and
// the recording clock (pause / resume / max length). Unit-tested on the Mac
// with `swift test`.
// ─────────────────────────────────────────────────────────────────────────────

/// The frame shape the user picks in the top bar, as seen with the phone held
/// upright. Held sideways, the same choice gives the rotated shape (9:16 → 16:9),
/// like iPhone Camera.
public enum DrishCameraRatio: String, CaseIterable, Codable, Sendable {
    case threeFour = "3:4"
    case nineSixteen = "9:16"
    case square = "1:1"
    case sixteenNine = "16:9"

    /// width ÷ height, phone upright.
    public var portraitAspect: CGFloat {
        switch self {
        case .threeFour: return 3.0 / 4.0
        case .nineSixteen: return 9.0 / 16.0
        case .square: return 1
        case .sixteenNine: return 16.0 / 9.0
        }
    }

    /// width ÷ height of the saved file for the capture orientation.
    public func aspect(landscape: Bool) -> CGFloat {
        landscape ? 1 / portraitAspect : portraitAspect
    }

    /// The top-bar label ("3:4", "9:16", "1:1", "16:9").
    public var title: String { rawValue }

    /// VoiceOver.
    public var spoken: String {
        switch self {
        case .threeFour: return "3 by 4"
        case .nineSixteen: return "9 by 16, full screen"
        case .square: return "Square"
        case .sixteenNine: return "16 by 9, wide"
        }
    }

    /// 9:16 fills the screen; the others sit in a frame.
    public var isFull: Bool { self == .nineSixteen }

    /// What each capture mode offers, in tap order.
    public static let photoChoices: [DrishCameraRatio] = [.threeFour, .nineSixteen, .square, .sixteenNine]
    public static let videoChoices: [DrishCameraRatio] = [.nineSixteen, .square, .sixteenNine]

    /// The next choice in `choices` (wraps).
    public func next(in choices: [DrishCameraRatio]) -> DrishCameraRatio {
        guard let index = choices.firstIndex(of: self) else { return choices.first ?? self }
        return choices[(index + 1) % choices.count]
    }
}

public enum DrishCameraCrop {
    /// The largest rect of `aspect` (width ÷ height) centred in `size`.
    public static func centered(in size: CGSize, aspect: CGFloat) -> CGRect {
        guard size.width > 0, size.height > 0, aspect > 0 else { return .zero }
        let sourceAspect = size.width / size.height
        if abs(sourceAspect - aspect) < 0.0005 { return CGRect(origin: .zero, size: size) }
        if sourceAspect > aspect {
            // Wider than wanted: trim the sides.
            let width = size.height * aspect
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        }
        let height = size.width / aspect
        return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
    }

    /// `centered` on whole, even pixels (encoders and pixel buffers want even sizes).
    public static func pixelCrop(width: Int, height: Int, aspect: CGFloat) -> CGRect {
        let rect = centered(in: CGSize(width: width, height: height), aspect: aspect)
        let w = max(2, Int(rect.width.rounded(.down)) / 2 * 2)
        let h = max(2, Int(rect.height.rounded(.down)) / 2 * 2)
        let x = max(0, (width - w) / 2)
        let y = max(0, (height - h) / 2)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// The recorded file's size: the source cropped to `aspect`, then scaled so
    /// the long side is at most `maxLong`. Always even.
    public static func outputSize(sourceWidth: Int, sourceHeight: Int, aspect: CGFloat, maxLong: Int) -> (width: Int, height: Int) {
        let crop = pixelCrop(width: sourceWidth, height: sourceHeight, aspect: aspect)
        var w = Double(crop.width), h = Double(crop.height)
        let long = max(w, h)
        if long > Double(maxLong), maxLong > 0 {
            let scale = Double(maxLong) / long
            w *= scale
            h *= scale
        }
        return (max(2, Int(w.rounded()) / 2 * 2), max(2, Int(h.rounded()) / 2 * 2))
    }

    /// The live preview layer's one fixed size : the
    /// whole stream upright, as wide as the screen. `streamAspect` = long ÷ short.
    public static func previewBase(screenWidth: CGFloat, streamAspect: CGFloat) -> CGSize {
        CGSize(width: max(1, screenWidth), height: max(1, screenWidth * max(streamAspect, 0.01)))
    }

    /// The scale that makes `base` fill `frame` (aspect fill, centred): a ratio
    /// change animates this transform and the clip, never the layer's size.
    public static func fillScale(base: CGSize, frame: CGSize) -> CGFloat {
        guard base.width > 0, base.height > 0 else { return 1 }
        return max(frame.width / base.width, frame.height / base.height)
    }

    /// A point in the clip `frame` → the unscaled base layer's point.
    public static func layerPoint(_ point: CGPoint, frame: CGSize, base: CGSize) -> CGPoint {
        let scale = max(fillScale(base: base, frame: frame), 0.01)
        return CGPoint(x: base.width / 2 + (point.x - frame.width / 2) / scale,
                       y: base.height / 2 + (point.y - frame.height / 2) / scale)
    }

    /// Where the live preview sits on screen for a ratio (points): 9:16 fills the
    /// screen; the others are as wide as the screen, centred vertically.
    public static func previewFrame(screen: CGSize, ratio: DrishCameraRatio) -> CGRect {
        guard screen.width > 0, screen.height > 0 else { return .zero }
        if ratio.isFull { return CGRect(origin: .zero, size: screen) }
        var width = screen.width
        var height = width / ratio.portraitAspect
        if height > screen.height {
            height = screen.height
            width = height * ratio.portraitAspect
        }
        return CGRect(x: (screen.width - width) / 2, y: (screen.height - height) / 2, width: width, height: height)
    }
}

/// The recording state machine: start → (pause ⇄ resume)* → stop, with a
/// length limit counted on RECORDED time (paused time doesn't count).
/// Times are plain seconds from any monotonic clock (tests pass numbers).
public struct DrishRecordingClock: Equatable, Sendable {
    public enum State: Equatable, Sendable { case idle, recording, paused, stopped }

    public private(set) var state: State = .idle
    /// Recorded seconds before the running segment.
    public private(set) var banked: TimeInterval = 0
    /// Start of the running segment (nil while paused / idle).
    public private(set) var segmentStart: TimeInterval?
    /// Longest take, seconds.
    public let limit: TimeInterval
    /// Seconds before the limit when the warning shows.
    public let warnBefore: TimeInterval
    public private(set) var pauses = 0

    public init(limit: TimeInterval = 60, warnBefore: TimeInterval = 10) {
        self.limit = limit
        self.warnBefore = warnBefore
    }

    public var isActive: Bool { state == .recording || state == .paused }

    @discardableResult
    public mutating func start(at now: TimeInterval) -> Bool {
        guard state == .idle || state == .stopped else { return false }
        state = .recording
        banked = 0
        pauses = 0
        segmentStart = now
        return true
    }

    @discardableResult
    public mutating func pause(at now: TimeInterval) -> Bool {
        guard state == .recording, let start = segmentStart else { return false }
        banked += max(0, now - start)
        segmentStart = nil
        state = .paused
        pauses += 1
        return true
    }

    @discardableResult
    public mutating func resume(at now: TimeInterval) -> Bool {
        guard state == .paused, remaining(at: now) > 0 else { return false }
        segmentStart = now
        state = .recording
        return true
    }

    /// Ends the take; returns the recorded length.
    @discardableResult
    public mutating func stop(at now: TimeInterval) -> TimeInterval {
        let total = elapsed(at: now)
        state = .stopped
        banked = total
        segmentStart = nil
        return total
    }

    public mutating func reset() {
        state = .idle
        banked = 0
        segmentStart = nil
        pauses = 0
    }

    /// Recorded seconds (never above the limit).
    public func elapsed(at now: TimeInterval) -> TimeInterval {
        let running = segmentStart.map { max(0, now - $0) } ?? 0
        return min(limit, banked + running)
    }

    public func remaining(at now: TimeInterval) -> TimeInterval { max(0, limit - elapsed(at: now)) }

    /// The last `warnBefore` seconds of a running take.
    public func warning(at now: TimeInterval) -> Bool {
        state == .recording && remaining(at: now) <= warnBefore && remaining(at: now) > 0
    }

    public func reachedLimit(at now: TimeInterval) -> Bool { isActive && remaining(at: now) <= 0.001 }

    /// 0…1 of the limit (the shutter ring).
    public func progress(at now: TimeInterval) -> Double { limit > 0 ? elapsed(at: now) / limit : 0 }

    /// "0:07", "1:00".
    public static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return "\(s / 60):" + (s % 60 < 10 ? "0" : "") + "\(s % 60)"
    }
}

/// Pause / resume inside ONE file: while paused nothing is written; on resume
/// the source clock jumps, so every later sample is shifted back by the paused
/// span (minus one frame), and the file plays straight through.
/// Video decides the shift (its first frame after a resume); audio that
/// arrives before that frame is dropped, so sound never runs ahead of picture.
public struct DrishPauseTimeline: Equatable, Sendable {
    /// Seconds subtracted from source times.
    public private(set) var offset: TimeInterval = 0
    public private(set) var paused = false
    private var lastVideo: TimeInterval?
    private var lastOut: TimeInterval?
    private var awaitingVideo = false
    private let frame: TimeInterval

    public init(fps: Double = 30) { frame = 1 / max(1, fps) }

    public mutating func pause() { paused = true }

    public mutating func resume() {
        guard paused else { return }
        paused = false
        awaitingVideo = true
    }

    /// The output time of a video frame at source time `t` (nil = drop it).
    public mutating func video(_ t: TimeInterval) -> TimeInterval? {
        guard !paused else { return nil }
        if awaitingVideo {
            awaitingVideo = false
            if let previous = lastOut {
                // The first frame after the pause lands one frame after the last one written.
                offset = max(offset, t - (previous + frame))
            }
        }
        let out = t - offset
        if let previous = lastOut, out <= previous { return nil }   // never backwards
        lastVideo = t
        lastOut = out
        return out
    }

    /// The output time of an audio buffer at source time `t` (nil = drop it).
    public func audio(_ t: TimeInterval) -> TimeInterval? {
        guard !paused, !awaitingVideo else { return nil }
        let out = t - offset
        return out >= 0 ? out : nil
    }
}

// MARK: - Photo stream choice

/// One 4:3 candidate for PHOTO mode, as AVFoundation reports it (landscape
/// stream size, the largest still it can deliver, Deep Fusion support).
public struct DrishPhotoFormatCandidate: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var maxPhotoArea: Int
    public var highQuality: Bool

    public init(width: Int, height: Int, maxPhotoArea: Int, highQuality: Bool) {
        self.width = width
        self.height = height
        self.maxPhotoArea = maxPhotoArea
        self.highQuality = highQuality
    }
}

/// PHOTO mode runs the SMALLEST 4:3 stream that still delivers the stills the
/// host promises (12 MP chat, 48 MP pro), like iPhone Camera (1920×1440
/// preview, full-size stills from the photo output). The old rule took the
/// format with the largest stills, which on a 16 Pro was a 4032×3024 video
/// stream: 12 MP frames at 30 fps through the preview and the recorder, a
/// 1–2 s reconfigure on every open and a 1.7 s flip.
public enum DrishPhotoFormatPick {
    /// Index into `candidates` (nil = no 4:3 format at least 1080 high).
    public static func best(_ candidates: [DrishPhotoFormatCandidate], targetMegapixels: Int) -> Int? {
        let fourThree = candidates.indices.filter {
            candidates[$0].width * 3 == candidates[$0].height * 4 && candidates[$0].height >= 1080
        }
        guard !fourThree.isEmpty else { return nil }
        // A 1440-high stream (or bigger) when there is one: sharp on a 1206 px wide screen.
        let tall = fourThree.filter { candidates[$0].height >= 1440 }
        let pool = tall.isEmpty ? fourThree : tall
        // 90 %: "12 MP" is 4032×3024 = 12.19 M, "48 MP" 8064×6048 = 48.8 M.
        let wanted = max(1, targetMegapixels) * 900_000
        func score(_ i: Int) -> (Int, Int, Int, Int) {
            let c = candidates[i]
            return (min(c.maxPhotoArea, wanted), c.highQuality ? 1 : 0, c.height <= 1536 ? 1 : 0, -(c.width * c.height))
        }
        return pool.max { score($0) < score($1) }
    }
}

// MARK: - One stream for PHOTO and VIDEO

/// The chat camera records 1080p30. Its PHOTO stream (1920×1440, 4:3) already
/// holds a 1920×1080 crop, and hold-to-record writes from it. So VIDEO keeps
/// that stream: a PHOTO ⇄ VIDEO switch changes no format (measured:
/// a 0.6–4.3 s reconfigure for each switch to 1920×1080).
public enum DrishVideoFormatShare {
    /// `photo` = the PHOTO stream (landscape), `quality` = the clip size + fps.
    /// `stabilized`: the stream offers the clip's stabilisation.
    public static func photoStreamServes(photoWidth: Int, photoHeight: Int, photoMaxFPS: Double,
                                         clipWidth: Int, clipHeight: Int, clipFPS: Int,
                                         hdr: Bool, stabilized: Bool) -> Bool {
        guard !hdr, stabilized, clipFPS <= 30, photoMaxFPS >= Double(clipFPS) else { return false }
        let long = max(photoWidth, photoHeight), short = min(photoWidth, photoHeight)
        return long >= max(clipWidth, clipHeight) && short >= min(clipWidth, clipHeight)
    }
}

// MARK: - Capture tray (chat camera: shoot many, send once)

/// Captures waiting on the thumbnail (chat / Home camera) plus the ones still
/// being processed after the shutter. The shutter stops at `limit` so nothing
/// is ever dropped silently (the old tray deleted the oldest past 10).
public struct DrishCaptureTray: Equatable, Sendable {
    public static let limit = 10
    public private(set) var waiting = 0
    public private(set) var inFlight = 0

    public init() {}

    public var total: Int { waiting + inFlight }
    public var canCapture: Bool { total < Self.limit }

    /// The shutter fired; false = the tray is full (nothing was taken).
    public mutating func shutter() -> Bool {
        guard canCapture else { return false }
        inFlight += 1
        return true
    }

    /// A capture's file is ready (`files` > 1: a clip with stills taken during it).
    public mutating func landed(files: Int = 1) {
        inFlight = max(0, inFlight - 1)
        waiting += max(0, files)
    }

    /// The capture failed: its slot frees up.
    public mutating func failed() { inFlight = max(0, inFlight - 1) }

    /// Sent or discarded.
    public mutating func cleared() { waiting = 0 }
}

// MARK: - Controls follow the phone (no relayout)

/// iPhone Camera keeps its layout portrait and turns the glyphs upright when the
/// phone is held sideways. `rawOrientation` = UIDeviceOrientation.rawValue
/// (1 portrait, 2 upside down, 3 landscape left, 4 landscape right, 5/6 flat).
/// nil = keep the current turn (flat, unknown).
public enum DrishCameraGlyphTurn {
    public static func degrees(rawOrientation: Int) -> Double? {
        switch rawOrientation {
        case 1, 2: return 0          // upside down: iPhone Camera stays upright too
        case 3: return 90            // top of the phone to the left: glyphs turn clockwise
        case 4: return -90
        default: return nil
        }
    }
}

// MARK: - Several files, one start

/// Files recorded together must start together: every writer reports its first
/// frame, and none writes before the slowest camera has one. After that the
/// files begin within a frame of each other.
final class DrishStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private let count: Int
    private let patience: Double
    private var first: [String: Double] = [:]
    private var opening: Double?

    /// `patience`: seconds of frames to wait for a camera that sends none.
    init(count: Int, patience: Double = 1.5) {
        self.count = count
        self.patience = patience
    }

    /// May the frame `member` captured at `time` be written?
    func admits(_ member: String, at time: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let opening { return time >= opening }
        if first[member] == nil { first[member] = time }
        let earliest = first.values.min() ?? time
        guard first.count >= count || time - earliest >= patience else { return false }
        let start = first.count >= count ? (first.values.max() ?? time) : time
        opening = start
        return time >= start
    }
}

// MARK: - Accent on dark

enum DrishContrast {
    static func contrastOnBlack(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? max(v, 0) / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return (0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b) + 0.05) / 0.05
    }

    static func readable(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        var mix = 0.0
        while mix < 1 {
            let c = (r + (1 - r) * mix, g + (1 - g) * mix, b + (1 - b) * mix)
            if contrastOnBlack(c.0, c.1, c.2) >= 4.5 { return c }
            mix += 0.05
        }
        return (1, 1, 1)
    }
}

// MARK: - Director stage

enum DrishStageMath {
    /// The cameras' 9:16 (16:9 sideways) picture, just big enough to fill `size`.
    static func pictureSize(covering size: CGSize) -> CGSize {
        let aspect: CGFloat = size.width > size.height ? 16.0 / 9 : 9.0 / 16
        let width = max(size.width, size.height * aspect)
        return CGSize(width: width, height: width / aspect)
    }
}
