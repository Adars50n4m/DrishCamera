#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import AVKit
import CoreMotion
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// Pro controls: everything advanced sits behind the top bar's
// Pro button, so the main screen stays clean. One floating
// dark-glass panel of chips + a slider, solid theme colour for "on".
//
// - Aids: grid, level (CoreMotion, 15 Hz, only while shown), live histogram.
// - Focus / exposure: tap to focus and expose, touch and hold for AE/AF lock,
//   exposure compensation, manual ISO, shutter (long exposures for night),
//   white balance (kelvin) and manual focus with focus peaking.
// - Video: 1080p30 / 4K30 / 4K60 / slo-mo 120 or 240 (retimed to 30 fps after
//   the take), HDR (HLG, Dolby Vision on iPhone) where the format offers it,
//   stabilisation modes, live audio meter, microphone choice (iPhone, wired,
//   USB, Bluetooth).
// - Photo: HEIF or JPEG, burst (touch and hold the shutter, up to 10 shots).
// - Volume buttons / Camera Control take the shot (iOS 18+).
// Every control hides when the device can't do it (`DrishCameraProCaps`).
// Histogram and peaking read every 4th frame of a video data output that is
// only in the session while one of them is on.
// ─────────────────────────────────────────────────────────────────────────────

public enum DrishVideoQuality: String, CaseIterable, Sendable {
    case hd30, hd60, uhd30, uhd60, slow120, slow240

    var title: String {
        switch self {
        case .hd30: return "1080p · 30 fps"
        case .hd60: return "1080p · 60 fps"
        case .uhd30: return "4K · 30 fps"
        case .uhd60: return "4K · 60 fps"
        case .slow120: return "Slo-mo · 120 fps"
        case .slow240: return "Slo-mo · 240 fps"
        }
    }

    var short: String {
        switch self {
        case .hd30: return "HD"
        case .hd60: return "HD 60"
        case .uhd30: return "4K"
        case .uhd60: return "4K 60"
        case .slow120: return "Slo-mo 120"
        case .slow240: return "Slo-mo 240"
        }
    }

    var width: Int32 { self == .uhd30 || self == .uhd60 ? 3840 : 1920 }
    var height: Int32 { self == .uhd30 || self == .uhd60 ? 2160 : 1080 }
    var fps: Int32 {
        switch self {
        case .hd30, .uhd30: return 30
        case .hd60, .uhd60: return 60
        case .slow120: return 120
        case .slow240: return 240
        }
    }
    var isSlowMo: Bool { self == .slow120 || self == .slow240 }
}

enum DrishStabilization: String, CaseIterable, Sendable {
    case auto, standard, cinematic, cinematicExtended, off

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .standard: return "Standard"
        case .cinematic: return "Cinematic"
        case .cinematicExtended: return "Cinematic Extended"
        case .off: return "Off"
        }
    }

    var av: AVCaptureVideoStabilizationMode {
        switch self {
        case .auto: return .auto
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .cinematicExtended: return .cinematicExtended
        case .off: return .off
        }
    }
}

enum DrishProDial: String, Sendable { case exposure, iso, shutter, white, focus }

/// What the current camera can do (built on the session queue).
struct DrishCameraProCaps: Sendable, Equatable {
    var minISO: Float = 0
    var maxISO: Float = 0
    var minShutter: Double = 0
    var maxShutter: Double = 0
    var minBias: Float = 0
    var maxBias: Float = 0
    var customExposure = false
    var lockedWhite = false
    var lockedFocus = false
    var focusPoint = false
    var exposurePoint = false
    var qualities: [DrishVideoQuality] = [.hd30]
    var hdrQualities: [DrishVideoQuality] = []
    var stabilization: [DrishStabilization] = [.auto, .off]
    var heif = false
    /// Still sizes the photo format offers, in megapixels (12 / 24 / 48 …).
    var photoSizes: [Int] = []
}

/// Pro settings + panel state. Persistent choices live in UserDefaults.
@MainActor
@Observable
final class DrishCameraPro {
    private static let defaults = UserDefaults.standard
    private static func key(_ name: String) -> String { "drish.camera.pro.\(name)" }

    var open = false
    /// The host's feature set: chat pins 1080p30, 12 MP, no HDR, Auto stabilisation.
    @ObservationIgnored var features: CameraFeatures = .pro
    var dial: DrishProDial?
    var grid = defaults.bool(forKey: key("grid")) { didSet { Self.defaults.set(grid, forKey: Self.key("grid")) } }
    var level = defaults.bool(forKey: key("level")) { didSet { Self.defaults.set(level, forKey: Self.key("level")) } }
    var histogram = defaults.bool(forKey: key("histogram")) { didSet { Self.defaults.set(histogram, forKey: Self.key("histogram")) } }
    var peaking = true
    /// HEIF by default (like iPhone Camera); JPEG in Pro.
    var heif = defaults.object(forKey: key("heif")) as? Bool ?? true {
        didSet { Self.defaults.set(heif, forKey: Self.key("heif")) }
    }
    var burst = false
    /// Default 4K 30. A new key so every phone starts there
    /// once; the old "quality" key (HD 30 era) is no longer read.
    var quality = DrishVideoQuality(rawValue: defaults.string(forKey: key("quality2")) ?? "") ?? .uhd30 {
        didSet { Self.defaults.set(quality.rawValue, forKey: Self.key("quality2")) }
    }
    /// Photo size in megapixels (iPhone Camera's default is 24 MP where offered).
    var photoSize = defaults.object(forKey: key("photoMP")) as? Int ?? 24 {
        didSet { Self.defaults.set(photoSize, forKey: Self.key("photoMP")) }
    }
    var hdr = defaults.bool(forKey: key("hdr")) { didSet { Self.defaults.set(hdr, forKey: Self.key("hdr")) } }
    var stabilization = DrishStabilization(rawValue: defaults.string(forKey: key("stabilization")) ?? "") ?? .auto {
        didSet { Self.defaults.set(stabilization.rawValue, forKey: Self.key("stabilization")) }
    }
    /// Shutter / record tones (iOS system camera sounds).
    var sounds = defaults.object(forKey: key("sounds")) as? Bool ?? true {
        didSet { Self.defaults.set(sounds, forKey: Self.key("sounds")) }
    }
    var micUID: String?
    var micName = "Automatic"
    var mics: [Mic] = []

    var bias: Float = 0
    var iso: Float?
    var shutter: Double?
    var kelvin: Float?
    var lens: Float?
    var locked = false
    var focusMark: CGPoint?
    var focusMarkID = 0
    var caps = DrishCameraProCaps()
    /// Live audio level while recording, 0…1.
    var audioLevel: Float = 0

    struct Mic: Identifiable, Equatable {
        let id: String
        let name: String
    }

    var manualFocus: Bool { lens != nil }
    /// The quality a VIDEO take uses on this camera (the saved choice, else the best offered).
    var effectiveQuality: DrishVideoQuality {
        if let fixed = features.fixedVideoQuality {
            return caps.qualities.contains(fixed) ? fixed : (caps.qualities.first { !$0.isSlowMo } ?? .hd30)
        }
        if caps.qualities.contains(quality) { return quality }
        return [.uhd30, .hd30].first { caps.qualities.contains($0) } ?? .hd30
    }
    /// HDR (HLG BT.2020, 10-bit HEVC Main10) where the chosen quality has an HLG format.
    var hdrAvailable: Bool { caps.hdrQualities.contains(effectiveQuality) }
    var hdrActive: Bool { features.hdr && hdr && hdrAvailable }
    /// Stabilisation a take uses (chat: always Auto).
    var stabilizationNow: DrishStabilization { features.proPanel ? stabilization : .auto }
    /// The still size a photo is taken at: the saved choice, else the nearest offered.
    var effectivePhotoSize: Int {
        let wanted = min(photoSize, features.maxPhotoMegapixels)
        let sizes = caps.photoSizes
        guard !sizes.isEmpty else { return wanted }
        return sizes.filter { $0 <= wanted }.max() ?? sizes.min() ?? wanted
    }

    func resetManual() {
        bias = 0; iso = nil; shutter = nil; kelvin = nil; lens = nil; locked = false
        if dial != .exposure { dial = nil }
    }

    /// Microphones the audio session offers right now.
    func loadMics() {
        let inputs = AVAudioSession.sharedInstance().availableInputs ?? []
        mics = inputs.map { Mic(id: $0.uid, name: $0.portName) }
        if let uid = micUID, !mics.contains(where: { $0.id == uid }) {
            micUID = nil
            micName = "Automatic"
        }
    }
}

/// Histogram bins + focus-peaking overlay (only the scope views read this).
@MainActor
@Observable
final class DrishCameraScope {
    var bins: [Float] = []
    var peaks: CGImage?
}

/// Carries an analysis frame result to the main actor.
final class DrishScopeFrame: @unchecked Sendable {
    let bins: [Float]?
    let peaks: CGImage?
    init(bins: [Float]?, peaks: CGImage?) { self.bins = bins; self.peaks = peaks }
}

// MARK: - Frame analyzer (its own queue)

/// Luma samples as 8-bit, from an 8-bit or a 10-bit (16-bit word) plane.
struct DrishLuma {
    let base: UnsafeMutableRawPointer
    let wide: Bool
    subscript(index: Int) -> UInt8 {
        wide ? UInt8(base.load(fromByteOffset: index * 2, as: UInt16.self) >> 8)
             : base.load(fromByteOffset: index, as: UInt8.self)
    }
}

final class DrishCameraAnalyzer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "drish.camera.analyzer", qos: .utility)
    private let lock = NSLock()
    private var histogram = false
    private var peaking = false
    private var color: (UInt8, UInt8, UInt8) = (255, 59, 48)
    private var frame = 0
    private let publish: @Sendable (DrishScopeFrame) -> Void

    init(publish: @escaping @Sendable (DrishScopeFrame) -> Void) {
        self.publish = publish
    }

    func configure(histogram: Bool, peaking: Bool, color: UIColor) {
        var r: CGFloat = 1, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        lock.lock()
        self.histogram = histogram
        self.peaking = peaking
        self.color = (UInt8(r * 255), UInt8(g * 255), UInt8(b * 255))
        lock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        frame += 1
        guard frame % 4 == 0, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        let wantHistogram = histogram, wantPeaking = peaking, tint = color
        lock.unlock()
        guard wantHistogram || wantPeaking else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) >= 1,
              let raw = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        // HDR takes (10-bit, two bytes per sample): read the high byte only.
        let pixel = CVPixelBufferGetPixelFormatType(buffer)
        let wide = pixel == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || pixel == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let rawStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let stride = wide ? rawStride / 2 : rawStride
        let luma = DrishLuma(base: raw, wide: wide)

        var bins: [Float]?
        if wantHistogram {
            var counts = [Int](repeating: 0, count: 64)
            var y = 0
            while y < height {
                var x = 0
                while x < width {
                    counts[Int(luma[y * stride + x]) >> 2] += 1
                    x += 8
                }
                y += 8
            }
            let top = Float(max(1, counts.max() ?? 1))
            bins = counts.map { Float($0) / top }
        }

        var peaks: CGImage?
        if wantPeaking {
            let step = 4
            let outW = width / step, outH = height / step
            if outW > 2 && outH > 2 {
                var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
                for oy in 1..<(outH - 1) {
                    let py = oy * step
                    for ox in 1..<(outW - 1) {
                        let px = ox * step
                        let gx = Int(luma[py * stride + px + step]) - Int(luma[py * stride + px - step])
                        let gy = Int(luma[(py + step) * stride + px]) - Int(luma[(py - step) * stride + px])
                        if gx * gx + gy * gy > 2200 {
                            let o = (oy * outW + ox) * 4
                            rgba[o] = tint.0; rgba[o + 1] = tint.1; rgba[o + 2] = tint.2; rgba[o + 3] = 255
                        }
                    }
                }
                let data = Data(rgba) as CFData
                if let provider = CGDataProvider(data: data) {
                    peaks = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: outW * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                }
            }
        }
        publish(DrishScopeFrame(bins: bins, peaks: peaks))
    }
}

// MARK: - Worker: pro controls (session queue only)

extension DrishCameraWorker {
    private static let eightBit: Set<FourCharCode> = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    private static let tenBit: Set<FourCharCode> = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]

    static func videoFormat(_ device: AVCaptureDevice, _ quality: DrishVideoQuality, hdr: Bool) -> AVCaptureDevice.Format? {
        let matches = device.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let pixel = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            guard dims.width == quality.width, dims.height == quality.height,
                  format.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= Double(quality.fps) }) else { return false }
            return hdr ? (tenBit.contains(pixel) && format.supportedColorSpaces.contains(.HLG_BT2020))
                       : eightBit.contains(pixel)
        }
        // Among equal sizes: the one with the strongest stabilisation, then not binned.
        func score(_ f: AVCaptureDevice.Format) -> (Int, Int) {
            (f.isVideoStabilizationModeSupported(.cinematicExtended) ? 2 : f.isVideoStabilizationModeSupported(.cinematic) ? 1 : 0,
             f.isVideoBinned ? 0 : 1)
        }
        return matches.max { score($0) < score($1) }
    }

    static func isTenBit(_ format: AVCaptureDevice.Format) -> Bool {
        tenBit.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
    }

    /// Sets a video format on a locked device (no session begin/commit here).
    @discardableResult
    static func setVideoFormat(_ device: AVCaptureDevice, _ quality: DrishVideoQuality, hdr: Bool) -> Bool {
        guard let format = videoFormat(device, quality, hdr: hdr) else { return false }
        let duration = CMTime(value: 1, timescale: quality.fps)
        if device.activeFormat == format, device.activeVideoMinFrameDuration == duration,
           !hdr || device.activeColorSpace == .HLG_BT2020 { return true }
        guard (try? device.lockForConfiguration()) != nil else { return false }
        device.activeFormat = format
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        if hdr, format.supportedColorSpaces.contains(.HLG_BT2020) { device.activeColorSpace = .HLG_BT2020 }
        device.unlockForConfiguration()
        return true
    }

    /// The stabilisation a take really uses: Auto on the back camera = the
    /// strongest the format has (Cinematic Extended → Cinematic → Standard).
    static func resolvedStabilization(_ requested: AVCaptureVideoStabilizationMode,
                                      device: AVCaptureDevice?) -> AVCaptureVideoStabilizationMode {
        guard let device else { return requested }
        let format = device.activeFormat
        if requested == lowLatencyStabilization {
            // The recorder output's steady mode (PHOTO, the chat's VIDEO):
            // no added latency where iOS 26 offers it, else Standard, else off. Never
            // .auto: on the front camera Auto picked a cinematic mode whose ~1.2 s
            // look-ahead delayed every frame the app reads (measured:
            // flip → front 2.3 s, open → first frame 1.3 s with the 1440 stream).
            return [requested, .standard].first { format.isVideoStabilizationModeSupported($0) } ?? .off
        }
        if requested != .auto { return format.isVideoStabilizationModeSupported(requested) ? requested : .auto }
        guard device.position == .back else { return .auto }
        return [.cinematicExtended, .cinematic, .standard].first { format.isVideoStabilizationModeSupported($0) } ?? .auto
    }

    /// A stabilisation whose look-ahead delays the recorder's frames (~1 s).
    static func isLatent(_ mode: AVCaptureVideoStabilizationMode) -> Bool {
        if #available(iOS 18.0, *), mode == .cinematicExtendedEnhanced { return true }
        return mode == .cinematic || mode == .cinematicExtended
    }

    /// The low-latency stabilisation for the recorder output (see resolvedStabilization).
    static var lowLatencyStabilization: AVCaptureVideoStabilizationMode {
        if #available(iOS 26.0, *) { return .lowLatency }
        return .standard
    }

    /// The chat camera's VIDEO can stay on the PHOTO stream (DrishVideoFormatShare):
    /// the format to use, nil = VIDEO needs its own format.
    func sharedVideoFormat(_ device: AVCaptureDevice, _ quality: DrishVideoQuality, hdr: Bool) -> AVCaptureDevice.Format? {
        guard sharesPhotoFormatForVideo, let photo = Self.photoFormat(device, targetMP: photoTargetMP) else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(photo.formatDescription)
        let stabilized = Self.resolvedStabilization(writerStabilizationForVideo, device: device, format: photo) != .off
        let fps = photo.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        let serves = DrishVideoFormatShare.photoStreamServes(photoWidth: Int(dims.width), photoHeight: Int(dims.height), photoMaxFPS: fps,
                                                            clipWidth: Int(quality.width), clipHeight: Int(quality.height),
                                                            clipFPS: Int(quality.fps), hdr: hdr, stabilized: stabilized)
        return serves ? photo : nil
    }

    /// resolvedStabilization for a format that is not active yet.
    static func resolvedStabilization(_ requested: AVCaptureVideoStabilizationMode, device: AVCaptureDevice,
                                      format: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode {
        if requested == .auto {
            return [.cinematicExtended, .cinematic, .standard].first { format.isVideoStabilizationModeSupported($0) } ?? .off
        }
        if requested == lowLatencyStabilization {
            return [requested, .standard].first { format.isVideoStabilizationModeSupported($0) } ?? .off
        }
        return format.isVideoStabilizationModeSupported(requested) ? requested : .off
    }

    static func megapixels(_ d: CMVideoDimensions) -> Int {
        // Floor, so 8064×6048 reads 48 and 5712×4284 reads 24 (iPhone Camera's labels).
        Int(Double(d.width) * Double(d.height) / 1_000_000)
    }

    func proCaps() -> DrishCameraProCaps {
        var caps = DrishCameraProCaps()
        guard let device = videoInput?.device else { return caps }
        let format = device.activeFormat
        caps.minISO = format.minISO
        caps.maxISO = format.maxISO
        caps.minShutter = max(format.minExposureDuration.seconds, 1.0 / 8000)
        caps.maxShutter = min(format.maxExposureDuration.seconds, 1.0)
        caps.minBias = max(device.minExposureTargetBias, -3)
        caps.maxBias = min(device.maxExposureTargetBias, 3)
        caps.customExposure = device.isExposureModeSupported(.custom) && caps.maxISO > caps.minISO
        caps.lockedWhite = device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        caps.lockedFocus = device.isLockingFocusWithCustomLensPositionSupported
        caps.focusPoint = device.isFocusPointOfInterestSupported
        caps.exposurePoint = device.isExposurePointOfInterestSupported
        caps.qualities = DrishVideoQuality.allCases.filter { Self.videoFormat(device, $0, hdr: false) != nil }
        if caps.qualities.isEmpty { caps.qualities = [.hd30] }
        caps.hdrQualities = DrishVideoQuality.allCases.filter { !$0.isSlowMo && Self.videoFormat(device, $0, hdr: true) != nil }
        caps.stabilization = DrishStabilization.allCases.filter { $0 == .off || format.isVideoStabilizationModeSupported($0.av) }
        caps.heif = photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let photoFormat = Self.photoFormat(device, targetMP: photoTargetMP) ?? format
        caps.photoSizes = Array(Set(photoFormat.supportedMaxPhotoDimensions.map(Self.megapixels).filter { $0 >= 8 })).sorted()
        return caps
    }

    private func withDevice(_ body: (AVCaptureDevice) -> Void) {
        guard let device = videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
        body(device)
        device.unlockForConfiguration()
    }

    /// Tap: focus + expose there (continuous after). Lock: once, then hold.
    func focus(at point: CGPoint, lock: Bool, manualFocus: Bool, manualExposure: Bool) {
        // Cinematic: focus mode is the system's; a tap racks focus instead.
        if cinematicFocus(at: point) { return }
        withDevice { device in
            if !manualFocus, device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
                let mode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
                if device.isFocusModeSupported(mode) { device.focusMode = mode }
            }
            if !manualExposure, device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
                let mode: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
                if device.isExposureModeSupported(mode) { device.exposureMode = mode }
            }
            device.isSubjectAreaChangeMonitoringEnabled = !lock
        }
    }

    func setBias(_ bias: Float) {
        withDevice { device in
            device.setExposureTargetBias(min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias))
        }
    }

    func setExposure(iso: Float?, shutter: Double?) {
        withDevice { device in
            guard iso != nil || shutter != nil else {
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                return
            }
            guard device.isExposureModeSupported(.custom) else { return }
            let format = device.activeFormat
            let duration: CMTime = shutter.map {
                let clamped = min(max($0, format.minExposureDuration.seconds), format.maxExposureDuration.seconds)
                return CMTime(seconds: clamped, preferredTimescale: 1_000_000)
            } ?? AVCaptureDevice.currentExposureDuration
            let value = iso.map { min(max($0, format.minISO), format.maxISO) } ?? AVCaptureDevice.currentISO
            device.setExposureModeCustom(duration: duration, iso: value)
        }
    }

    func setWhiteBalance(_ kelvin: Float?) {
        withDevice { device in
            guard let kelvin else {
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                return
            }
            guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
            var gains = device.deviceWhiteBalanceGains(
                for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0))
            let top = device.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), top)
            gains.greenGain = min(max(gains.greenGain, 1), top)
            gains.blueGain = min(max(gains.blueGain, 1), top)
            device.setWhiteBalanceModeLocked(with: gains)
        }
    }

    func setLens(_ position: Float?) {
        guard !cinematicOn else { return }
        withDevice { device in
            if let position, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: min(max(position, 0), 1))
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
        }
    }

    /// VIDEO (or slo-mo): the chosen quality's format. False = the camera has
    /// no such format (the photo format stays).
    func applyVideoFormat(_ quality: DrishVideoQuality, hdr: Bool) -> Bool {
        guard let device = videoInput?.device else { return false }
        if sharedVideoFormat(device, quality, hdr: hdr) != nil {
            // The chat camera: VIDEO records from the PHOTO stream (no format change).
            restorePhotoFormat(context: "video \(quality.rawValue) shared")
            return true
        }
        guard let format = Self.videoFormat(device, quality, hdr: hdr) else {
            if hdr { return applyVideoFormat(quality, hdr: false) }
            restorePhotoFormat()
            return false
        }
        if device.activeFormat == format,
           device.activeVideoMinFrameDuration == CMTime(value: 1, timescale: quality.fps),
           !hdr || device.activeColorSpace == .HLG_BT2020 { return true }
        lastFormatChanged = true
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = !hdr
        Self.setVideoFormat(device, quality, hdr: hdr)
        if !hdr, device.activeColorSpace == .HLG_BT2020 {
            withDevice { device in
                if device.activeFormat.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
            }
        }
        tunePhotoOutput(device)
        session.commitConfiguration()
        logQuality("video \(quality.rawValue)")
        return true
    }

    /// Back to the photo format (largest stills, also hold-to-record).
    func restorePhotoFormat(context: String = "photo") {
        guard let device = videoInput?.device else { return }
        if device.activeFormat == Self.photoFormat(device, targetMP: photoTargetMP)
            && device.activeColorSpace != .HLG_BT2020
            && device.activeVideoMinFrameDuration == CMTime(value: 1, timescale: 30) {
            return   // already the photo format: no reconfiguration, no preview hitch
        }
        lastFormatChanged = true
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = true
        Self.pickFormat(device, targetMP: photoTargetMP)
        withDevice { device in
            if device.activeFormat.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        }
        tunePhotoOutput(device)
        session.commitConfiguration()
        logQuality(context)
    }

    /// Stills at the largest size the active format has, Photonic Engine /
    /// Deep Fusion quality, and a short shutter lag (zero shutter lag +
    /// responsive capture + fast capture prioritization where offered).
    /// Call inside a begin/commit (responsive capture reconfigures the pipeline).
    /// After an outer commit: zero shutter lag / responsive capture that became
    /// supported again (after leaving Cinematic / Slo-mo on the same format)
    /// are switched back on. Inside the outer configuration the support
    /// flags still read the old state. Nothing to do = no session change.
    func retunePhotoAfterCommit() {
        guard let device = videoInput?.device else { return }
        let zsl = photoOutput.isZeroShutterLagSupported && !photoOutput.isZeroShutterLagEnabled
        let responsive = photoOutput.isResponsiveCaptureSupported && !photoOutput.isResponsiveCaptureEnabled
        guard zsl || responsive else { return }
        session.beginConfiguration()
        tunePhotoOutput(device)
        session.commitConfiguration()
        DrishCameraLog.note("[Camera] photo output retuned zsl=\(photoOutput.isZeroShutterLagEnabled) responsive=\(photoOutput.isResponsiveCaptureEnabled)")
    }

    func tunePhotoOutput(_ device: AVCaptureDevice) {
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
        if let largest = sizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }),
           photoOutput.maxPhotoDimensions.width != largest.width || photoOutput.maxPhotoDimensions.height != largest.height {
            photoOutput.maxPhotoDimensions = largest
        }
        if photoOutput.maxPhotoQualityPrioritization != .quality { photoOutput.maxPhotoQualityPrioritization = .quality }
        if photoOutput.isZeroShutterLagSupported && !photoOutput.isZeroShutterLagEnabled { photoOutput.isZeroShutterLagEnabled = true }
        if photoOutput.isResponsiveCaptureSupported && !photoOutput.isResponsiveCaptureEnabled {
            photoOutput.isResponsiveCaptureEnabled = true
        }
        if photoOutput.isResponsiveCaptureEnabled, photoOutput.isFastCapturePrioritizationSupported,
           !photoOutput.isFastCapturePrioritizationEnabled {
            photoOutput.isFastCapturePrioritizationEnabled = true
        }
    }

    /// The still size for a shot: the largest the format offers at or under
    /// `megapixels` (nil = the largest), never above the output's maximum.
    func photoDimensions(megapixels: Int?) -> CMVideoDimensions {
        let top = photoOutput.maxPhotoDimensions
        guard let device = videoInput?.device else { return top }
        let topArea = Int(top.width) * Int(top.height)
        let sizes = device.activeFormat.supportedMaxPhotoDimensions
            .filter { Int($0.width) * Int($0.height) <= topArea }
            .sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        guard let megapixels else { return sizes.last ?? top }
        return sizes.last { Self.megapixels($0) <= megapixels } ?? sizes.first ?? top
    }

    /// One log line with everything that decides quality (the device
    /// self-test log proves it): format, stills, codec path, HDR, stabilisation.
    func logQuality(_ context: String) {
        guard let device = videoInput?.device else { return }
        let format = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let fps = device.activeVideoMinFrameDuration.seconds > 0 ? Int((1 / device.activeVideoMinFrameDuration.seconds).rounded()) : 0
        let photo = photoOutput.maxPhotoDimensions
        let sizes = format.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
        let hdr = device.activeColorSpace == .HLG_BT2020
        let stab = Self.resolvedStabilization(writerStabilization, device: device)
        DrishCameraLog.note("[Quality] \(context) device=\(device.deviceType.rawValue) front=\(device.position == .front) format=\(dims.width)x\(dims.height)@\(fps) tenBit=\(Self.isTenBit(format)) binned=\(format.isVideoBinned) hdr=\(hdr) photoMax=\(photo.width)x\(photo.height) photoSizes=[\(sizes)] maxQ=\(photoOutput.maxPhotoQualityPrioritization.rawValue) zsl=\(photoOutput.isZeroShutterLagEnabled)/\(photoOutput.isZeroShutterLagSupported ? "ok" : "no") responsive=\(photoOutput.isResponsiveCaptureEnabled) fastPrio=\(photoOutput.isFastCapturePrioritizationEnabled) stab=\(stab.rawValue) heif=\(photoOutput.availablePhotoCodecTypes.contains(.hevc))")
    }

    /// Adds / removes the analysis output (histogram, peaking).
    func setAnalyzer(_ analyzer: DrishCameraAnalyzer?, front: Bool) {
        if videoPrepared {
            // The recorder's output feeds the analyzer through the router.
            router.analyzer = analyzer
            return
        }
        if let analyzer {
            guard analyzerOutput == nil, writer == nil else { return }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.setSampleBufferDelegate(analyzer, queue: analyzer.queue)
            session.beginConfiguration()
            if session.canAddOutput(output) {
                session.addOutput(output)
                analyzerOutput = output
                if let connection = output.connection(with: .video) {
                    // Portrait frames so the overlay lines up with the preview.
                    if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
                    if connection.isVideoMirroringSupported {
                        connection.automaticallyAdjustsVideoMirroring = false
                        connection.isVideoMirrored = front
                    }
                }
            }
            session.commitConfiguration()
        } else if let output = analyzerOutput {
            session.beginConfiguration()
            session.removeOutput(output)
            session.commitConfiguration()
            output.setSampleBufferDelegate(nil, queue: nil)
            analyzerOutput = nil
        }
    }

    /// Average power of the clip's audio, 0…1 (nil: no audio connection).
    func audioLevel() -> Float? {
        let connection = writer != nil ? audioDataOutput?.connection(with: .audio) : nil
        guard let channel = connection?.audioChannels.first else { return nil }
        let db = channel.averagePowerLevel   // -160…0
        return max(0, min(1, (db + 50) / 50))
    }
}

// MARK: - Slo-mo retime

enum DrishSlowMo {
    /// Stretches a high-frame-rate take so it plays slowly at 30 fps (no sound).
    static func retime(_ url: URL, factor: Double) async -> URL? {
        let asset = AVURLAsset(url: url)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
            let duration = try await asset.load(.duration)
            let transform = try await track.load(.preferredTransform)
            let composition = AVMutableComposition()
            guard let video = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
            let range = CMTimeRange(start: .zero, duration: duration)
            try video.insertTimeRange(range, of: track, at: .zero)
            video.preferredTransform = transform
            composition.scaleTimeRange(range, toDuration: CMTimeMultiplyByFloat64(duration, multiplier: factor))
            guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { return nil }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-slomo-\(UUID().uuidString).mov")
            if #available(iOS 18.0, *) {
                try await export.export(to: out, as: .mov)
            } else {
                export.outputURL = out
                export.outputFileType = .mov
                await export.export()
                guard export.status == .completed else { return nil }
            }
            try? FileManager.default.removeItem(at: url)
            return out
        } catch {
            DrishCameraLog.note("[Camera] slo-mo retime failed: \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: - Model: pro behaviour

extension DrishCameraModel {
    /// After (re)configuring the single camera: fresh caps, manual reset.
    func proConfigured() {
        pro.resetManual()
        guard !simulated else {
            specialCaps = DrishSpecialCaps(slomo: [.slow120, .slow240], cinematic: true, aperture: 1.78)
            pro.caps = DrishCameraProCaps(minISO: 32, maxISO: 3200, minShutter: 1.0 / 8000, maxShutter: 1,
                                         minBias: -3, maxBias: 3, customExposure: true, lockedWhite: true,
                                         lockedFocus: true, focusPoint: true, exposurePoint: true,
                                         qualities: DrishVideoQuality.allCases, hdrQualities: [.hd30, .hd60, .uhd30, .uhd60],
                                         stabilization: DrishStabilization.allCases, heif: true, photoSizes: [12, 24, 48])
            return
        }
        let worker = self.worker
        let front = self.front
        let analyzer = wantsAnalyzer ? analyzerOrNew() : nil
        let color = UIColor(themePrimary)
        analyzer?.configure(histogram: pro.histogram, peaking: pro.peaking && pro.manualFocus, color: color)
        worker.queue.async {
            let caps = worker.proCaps()
            let special = worker.specialCaps(front: front)
            worker.setAnalyzer(nil, front: front)
            if let analyzer { worker.setAnalyzer(analyzer, front: front) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pro.caps = caps
                self.specialCaps = special
                // A mode this camera can't do (front in Cinematic …) falls back.
                switch self.special {
                case .slomo where special.slomo.isEmpty, .cinematic where !special.cinematic:
                    self.special = nil
                default: break
                }
                if self.special != nil { self.applySpecial() } else { self.proModeChanged() }
            }
        }
    }

    /// Mode or quality changed (and after every configure): video mode takes
    /// the chosen format. ONE commit; nothing changes when nothing differs.
    func proModeChanged() {
        applyGravity()
        guard !simulated, director == nil, special == nil, config != nil else { return }
        let worker = self.worker
        let quality = pro.effectiveQuality
        let hdr = pro.hdrActive
        let video = mode == .video
        // Frame outputs always attached: hold-to-record (photo-only hosts too).
        let stabilization = recorderStabilization(video: video)
        let hdrOn = self.hdrOn, nightOn = self.nightOn, basicsApply = features.basicsDrawer
        let micGranted: Bool? = micPermission == .undetermined ? nil : micPermission == .granted
        worker.queue.async {
            worker.videoRequest = video ? DrishVideoRequest(quality: quality, hdr: hdr) : nil
            let mic = micGranted ?? (AVAudioApplication.shared.recordPermission == .granted)   // XPC: never on main
            worker.session.beginConfiguration()
            _ = worker.setCinematic(false)
            if video { _ = worker.applyVideoFormat(quality, hdr: hdr) } else { worker.restorePhotoFormat() }
            // The recorder is attached in every mode (hold-to-record in PHOTO
            // too), so no take ever changes the session.
            worker.prepareVideo(audio: mic && video, stabilization: stabilization)
            let basics = worker.applyBasics(hdr: hdrOn, night: nightOn, apply: basicsApply)
            worker.session.commitConfiguration()
            worker.retunePhotoAfterCommit()
            let caps = worker.proCaps()
            let micNow = worker.micAttached
            let aspect = worker.streamAspectNow()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micWarm = micNow
                self.setStreamAspect(aspect)
                if self.basics != basics { self.basics = basics }
                var merged = caps
                // Format-wide lists come from the device, not the active format.
                merged.qualities = self.pro.caps.qualities
                merged.hdrQualities = self.pro.caps.hdrQualities
                if merged.qualities.isEmpty { merged.qualities = caps.qualities }
                if merged.hdrQualities.isEmpty { merged.hdrQualities = caps.hdrQualities }
                self.pro.caps = merged
            }
        }
    }

    var wantsAnalyzer: Bool { features.proPanel && (pro.histogram || (pro.peaking && pro.manualFocus)) }

    func analyzerOrNew() -> DrishCameraAnalyzer {
        if let analyzer { return analyzer }
        let scope = self.scope
        let made = DrishCameraAnalyzer { frame in
            Task { @MainActor in
                if let bins = frame.bins { scope.bins = bins }
                scope.peaks = frame.peaks
            }
        }
        analyzer = made
        return made
    }

    /// Histogram / peaking toggled.
    func updateAnalyzer() {
        guard !simulated, director == nil else { return }
        let wants = wantsAnalyzer
        let analyzer = wants ? analyzerOrNew() : nil
        analyzer?.configure(histogram: pro.histogram, peaking: pro.peaking && pro.manualFocus,
                            color: UIColor(themePrimary))
        if !(pro.peaking && pro.manualFocus) { scope.peaks = nil }
        if !pro.histogram { scope.bins = [] }
        let worker = self.worker, front = self.front
        worker.queue.async { worker.setAnalyzer(analyzer, front: front) }
    }

    // MARK: Focus

    /// Tap on the preview (view point). `lock`: touch and hold = AE/AF lock.
    func focusTap(at point: CGPoint, lock: Bool) {
        guard phase == .live, director == nil else { return }
        if lock { haptic(.rigid) }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            pro.focusMark = point
            pro.focusMarkID += 1
            pro.locked = lock
        }
        let id = pro.focusMarkID
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard let self, self.pro.focusMarkID == id, !self.pro.locked else { return }
            withAnimation(.easeOut(duration: 0.3)) { self.pro.focusMark = nil }
        }
        guard !simulated, let layer = previewLayer else { return }
        let devicePoint = layer.captureDevicePointConverted(fromLayerPoint: previewLayerPoint(point))
        let worker = self.worker, manualFocus = pro.manualFocus, manualExposure = pro.iso != nil || pro.shutter != nil
        worker.queue.async {
            worker.focus(at: devicePoint, lock: lock, manualFocus: manualFocus, manualExposure: manualExposure)
        }
    }

    func unlockFocus() {
        withAnimation(.easeOut(duration: 0.2)) {
            pro.locked = false
            pro.focusMark = nil
        }
        guard !simulated else { return }
        let worker = self.worker, manualFocus = pro.manualFocus, manualExposure = pro.iso != nil || pro.shutter != nil
        worker.queue.async {
            worker.focus(at: CGPoint(x: 0.5, y: 0.5), lock: false, manualFocus: manualFocus, manualExposure: manualExposure)
        }
    }

    // MARK: Dials

    func setBias(_ value: Float) {
        pro.bias = value
        guard !simulated else { return }
        let worker = self.worker
        worker.queue.async { worker.setBias(value) }
    }

    func setManualExposure(iso: Float?, shutter: Double?) {
        pro.iso = iso
        pro.shutter = shutter
        guard !simulated else { return }
        let worker = self.worker
        worker.queue.async { worker.setExposure(iso: iso, shutter: shutter) }
    }

    func setKelvin(_ kelvin: Float?) {
        pro.kelvin = kelvin
        guard !simulated else { return }
        let worker = self.worker
        worker.queue.async { worker.setWhiteBalance(kelvin) }
    }

    func setLens(_ position: Float?) {
        let wasManual = pro.manualFocus
        pro.lens = position
        if wasManual != pro.manualFocus { updateAnalyzer() }
        guard !simulated else { return }
        let worker = self.worker
        worker.queue.async { worker.setLens(position) }
    }

    func setMic(_ mic: DrishCameraPro.Mic?) {
        pro.micUID = mic?.id
        pro.micName = mic?.name ?? "Automatic"
        let worker = self.worker, uid = mic?.id
        worker.queue.async { worker.preferredMicUID = uid }
    }

    // MARK: Burst

    /// Touch and hold in photo mode with Burst on: up to 10 quick shots.
    func startBurst() {
        guard phase == .live, !busy, director == nil else { return }
        bursting = true
        burstShots = []
        haptic(.medium)
        burstTask = Task { @MainActor [weak self] in
            for _ in 0..<10 {
                guard let self, self.bursting, !Task.isCancelled else { return }
                self.burstOne()
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            self?.stopBurst()
        }
    }

    private func burstOne() {
        shutterBlink()
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.6)
        if simulated {
            if let url = DrishCameraSimFeed.renderPhoto(front: front) { burstShots.append(url) }
            return
        }
        burstPending += 1
        let worker = self.worker, angle = captureAngleNow, heif = pro.heif
        worker.queue.async {
            worker.capturePhoto(flash: .off, angle: angle, mirrored: false, heif: heif, speed: true, megapixels: 12) { url in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.burstPending -= 1
                    if let url { self.burstShots.append(url) }
                    if !self.bursting && self.burstPending == 0 { self.finishBurst() }
                }
            }
        }
    }

    func stopBurst() {
        guard bursting else { return }
        bursting = false
        burstTask?.cancel()
        burstTask = nil
        if burstPending == 0 { finishBurst() }
    }

    private func finishBurst() {
        let shots = burstShots
        burstShots = []
        guard !shots.isEmpty else { showToast("Couldn’t take the photos. Please try again."); return }
        deliverPublic(shots.enumerated().map { index, url in
            CameraItem(path: url.path, mime: url.pathExtension == "heic" ? "image/heic" : "image/jpeg",
                             name: "Burst \(index + 1).\(url.pathExtension)", type: "image")
        })
    }

    // MARK: Audio meter

    func startAudioMeter() {
        meterTask?.cancel()
        guard !simulated else { return }
        let worker = self.worker
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let level: Float? = await withCheckedContinuation { continuation in
                    worker.queue.async { continuation.resume(returning: worker.audioLevel()) }
                }
                guard let self, !Task.isCancelled else { return }
                self.pro.audioLevel = level ?? 0
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    func stopAudioMeter() {
        meterTask?.cancel()
        meterTask = nil
        pro.audioLevel = 0
    }

    /// Volume buttons / Camera Control (iOS 18+): the shutter, one press.
    func hardwareShutter() {
        guard phase == .live, countdown == nil else { return }
        if recordingNow { stopRecording(); return }
        if mode == .photo { takePhoto() } else { beginRecording(locked: true) }
    }
}

// MARK: - Overlays

/// Rule-of-thirds grid.
struct DrishCameraGrid: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width, h = geo.size.height
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3, y = h * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: h))
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.6)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Horizon level: a line that turns the theme colour when level.
@MainActor
@Observable
final class DrishCameraLevelModel {
    var tilt: Double = 0
    var flat = false
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var wasLevel = false

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 15
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let g = data?.gravity else { return }
            let x = g.x, y = g.y, z = g.z
            MainActor.assumeIsolated { self?.update(x: x, y: y, z: z) }
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }

    private func update(x: Double, y: Double, z: Double) {
        let angle = atan2(x, -y) * 180 / .pi
        let tiltNow = angle - (angle / 90).rounded() * 90
        let flatNow = abs(z) > 0.92
        if abs(tiltNow - tilt) > 0.2 { tilt = tiltNow }
        if flatNow != flat { flat = flatNow }
        let level = abs(tiltNow) < 1 && !flatNow
        if level && !wasLevel { UISelectionFeedbackGenerator().selectionChanged() }
        wasLevel = level
    }
}

struct DrishCameraLevel: View {
    let accent: Color
    @State private var model = DrishCameraLevelModel()

    var body: some View {
        let level = abs(model.tilt) < 1
        ZStack {
            if !model.flat {
                Capsule().fill(level ? accent : Color.white.opacity(0.85))
                    .frame(width: 120, height: 2)
                    .rotationEffect(.degrees(-model.tilt))
                HStack(spacing: 128) {
                    Capsule().fill(Color.white.opacity(0.6)).frame(width: 14, height: 2)
                    Capsule().fill(Color.white.opacity(0.6)).frame(width: 14, height: 2)
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: model.tilt)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}

/// Live luminance histogram in a small dark-glass card.
struct DrishCameraHistogram: View {
    let scope: DrishCameraScope

    var body: some View {
        let bins = scope.bins
        if bins.count > 1 { card(bins) }
    }

    private func card(_ bins: [Float]) -> some View {
        Path { path in
            guard bins.count > 1 else { return }
            let w: CGFloat = 112, h: CGFloat = 44
            let step = w / CGFloat(bins.count - 1)
            path.move(to: CGPoint(x: 0, y: h))
            for (i, value) in bins.enumerated() {
                path.addLine(to: CGPoint(x: CGFloat(i) * step, y: h - CGFloat(value) * h))
            }
            path.addLine(to: CGPoint(x: w, y: h))
            path.closeSubpath()
        }
        .fill(Color.white.opacity(0.75))
        .frame(width: 112, height: 44)
        .padding(8)
        .background { RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.25)).drishGlass(tint: .dark, edge: false, cornerRadius: 12) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Focus peaking: in-focus edges in the theme colour.
struct DrishCameraPeaking: View {
    let scope: DrishCameraScope

    var body: some View {
        if let peaks = scope.peaks {
            Image(decorative: peaks, scale: 1)
                .resizable()
                .interpolation(.none)
                .scaledToFill()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Where the camera focused; AE/AF lock shows a solid frame.
struct DrishCameraFocusMark: View {
    let point: CGPoint
    let locked: Bool
    let accent: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .stroke(accent, lineWidth: locked ? 2 : 1.5)
            .frame(width: 72, height: 72)
            .position(point)
            .allowsHitTesting(false)
            .transition(.scale(scale: 1.4).combined(with: .opacity))
            .accessibilityHidden(true)
    }
}

// MARK: - Pro panel

/// Chip rows scroll sideways; their ends fade out instead of clipping a chip.
struct DrishEdgeFade: ViewModifier {
    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, 6, for: .scrollContent)
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                }
            }
    }
}

struct DrishCameraProPanel: View {
    let model: DrishCameraModel
    let accent: Color

    private var pro: DrishCameraPro { model.pro }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("Grid", "grid", on: pro.grid, id: "grid") { pro.grid.toggle() }
                    chip("Level", "level", on: pro.level, id: "level") { pro.level.toggle() }
                    chip("Histogram", "chart.bar.xaxis", on: pro.histogram, id: "histogram") {
                        pro.histogram.toggle()
                        model.updateAnalyzer()
                    }
                    dialChip(.exposure, "plusminus.circle", value: pro.bias == 0 ? "EV" : String(format: "%+.1f", pro.bias))
                    chip(model.timer == .off ? "Timer" : "\(model.timer.rawValue)s", "timer",
                         on: model.timer != .off, id: "timer") { model.cycleTimer() }
                    chip("Sounds", pro.sounds ? "speaker.wave.2" : "speaker.slash",
                         on: pro.sounds, id: "sounds") { pro.sounds.toggle() }
                    if model.mode == .photo {
                        if pro.caps.heif {
                            chip(pro.heif ? "HEIF" : "JPEG", "photo", on: false, id: "format") { pro.heif.toggle() }
                        }
                        if pro.caps.photoSizes.count > 1 { photoSizeMenu }
                        if model.allowsDirector {
                            // Several files per shot: only hosts that take them (chat, Home).
                            chip("Burst", "square.stack.3d.down.right", on: pro.burst, id: "burst") { pro.burst.toggle() }
                        }
                    } else {
                        qualityMenu
                        if pro.hdrAvailable {
                            chip("HDR", "sun.max", on: pro.hdr, id: "hdr") {
                                pro.hdr.toggle()
                                model.applySpecial()   // the format switch under a still (no hitch)
                            }
                        }
                        if pro.caps.stabilization.count > 1 { stabilizationMenu }
                        micMenu
                    }
                }
                .padding(.horizontal, 2)
            }
            .modifier(DrishEdgeFade())
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if pro.caps.customExposure {
                        dialChip(.iso, "camera.aperture", value: pro.iso.map { "ISO \(Int($0))" } ?? "ISO")
                        dialChip(.shutter, "timer", value: pro.shutter.map(Self.shutterText) ?? "Shutter")
                    }
                    if pro.caps.lockedWhite {
                        dialChip(.white, "thermometer.sun", value: pro.kelvin.map { "\(Int($0)) K" } ?? "WB")
                    }
                    if pro.caps.lockedFocus {
                        dialChip(.focus, "scope", value: pro.lens.map { String(format: "MF %.2f", $0) } ?? "Focus")
                    }
                    if pro.locked {
                        chip("AE/AF Lock", "lock.fill", on: true, id: "unlock") { model.unlockFocus() }
                    }
                }
                .padding(.horizontal, 2)
            }
            .modifier(DrishEdgeFade())
            if let dial = pro.dial { slider(dial).transition(.opacity.combined(with: .move(edge: .bottom))) }
        }
        .padding(12)
        .background { RoundedRectangle(cornerRadius: 24).fill(Color.black.opacity(0.25)).drishGlass(tint: .dark, edge: false, cornerRadius: 24) }
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: pro.dial)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera-pro-panel")
    }

    /// A selection tick each time a slider crosses a step (like iOS dials).
    private func step(_ dial: DrishProDial, _ bucket: Int) {
        if DrishCameraProPanel.lastStep[dial] != bucket {
            DrishCameraProPanel.lastStep[dial] = bucket
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }
    @MainActor static var lastStep: [DrishProDial: Int] = [:]

    static func shutterText(_ seconds: Double) -> String {
        seconds >= 0.5 ? String(format: "%.1f s", seconds) : "1/\(Int((1 / seconds).rounded()))"
    }

    private func chip(_ title: String, _ symbol: String, on: Bool, id: String, _ action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background { Capsule().fill(on ? accent : Color.white.opacity(0.12)) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityIdentifier("drish-camera-pro-\(id)")
    }

    private func menuLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
            Text(title).font(.system(size: 13, weight: .semibold))
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold)).opacity(0.7)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background { Capsule().fill(Color.white.opacity(0.12)) }
        .contentShape(Capsule())
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(pro.caps.qualities, id: \.self) { quality in
                Button {
                    pro.quality = quality
                    model.applySpecial()   // the format switch under a still (no hitch)
                } label: {
                    Label(quality.title, systemImage: pro.effectiveQuality == quality ? "checkmark" : (quality.isSlowMo ? "tortoise" : "film"))
                }
            }
        } label: { menuLabel(pro.effectiveQuality.short + (pro.hdrActive ? " HDR" : ""), "film") }
        .accessibilityLabel("Video quality")
        .accessibilityIdentifier("drish-camera-pro-quality")
    }

    /// Still size: 12 / 24 / 48 MP (what this camera offers).
    private var photoSizeMenu: some View {
        Menu {
            ForEach(pro.caps.photoSizes, id: \.self) { size in
                Button { pro.photoSize = size } label: {
                    Label("\(size) MP", systemImage: pro.effectivePhotoSize == size ? "checkmark" : "photo")
                }
            }
        } label: { menuLabel("\(pro.effectivePhotoSize) MP", "photo.badge.plus") }
        .accessibilityLabel("Photo size")
        .accessibilityIdentifier("drish-camera-pro-photo-size")
    }

    private var stabilizationMenu: some View {
        Menu {
            ForEach(pro.caps.stabilization, id: \.self) { mode in
                Button { pro.stabilization = mode } label: {
                    Label(mode.title, systemImage: pro.stabilization == mode ? "checkmark" : "hand.raised")
                }
            }
        } label: { menuLabel(pro.stabilization.title, "hand.raised") }
        .accessibilityLabel("Stabilization")
        .accessibilityIdentifier("drish-camera-pro-stabilization")
    }

    private var micMenu: some View {
        Menu {
            Button { model.setMic(nil) } label: {
                Label("Automatic", systemImage: pro.micUID == nil ? "checkmark" : "mic")
            }
            ForEach(pro.mics) { mic in
                Button { model.setMic(mic) } label: {
                    Label(mic.name, systemImage: pro.micUID == mic.id ? "checkmark" : "mic")
                }
            }
        } label: { menuLabel(pro.micName, "mic") }
        .onAppear { pro.loadMics() }
        .accessibilityLabel("Microphone")
        .accessibilityIdentifier("drish-camera-pro-mic")
    }

    private func dialChip(_ dial: DrishProDial, _ symbol: String, value: String) -> some View {
        let manual: Bool = {
            switch dial {
            case .exposure: return pro.bias != 0
            case .iso: return pro.iso != nil
            case .shutter: return pro.shutter != nil
            case .white: return pro.kelvin != nil
            case .focus: return pro.lens != nil
            }
        }()
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            pro.dial = pro.dial == dial ? nil : dial
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                Text(value).font(.system(size: 13, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background { Capsule().fill(manual ? accent : Color.white.opacity(0.12)) }
            .overlay { Capsule().stroke(Color.white.opacity(pro.dial == dial ? 0.9 : 0), lineWidth: 1.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("drish-camera-pro-dial-\(dial.rawValue)")
    }

    @ViewBuilder
    private func slider(_ dial: DrishProDial) -> some View {
        let caps = pro.caps
        HStack(spacing: 10) {
            switch dial {
            case .exposure:
                Slider(value: Binding(get: { Double(pro.bias) }, set: { step(.exposure, Int(($0 * 3).rounded())); model.setBias(Float(($0 * 3).rounded() / 3)) }),
                       in: Double(caps.minBias)...Double(max(caps.maxBias, caps.minBias + 0.1)))
                autoButton(on: pro.bias != 0) { model.setBias(0) }
            case .iso:
                Slider(value: Binding(get: { Double(pro.iso ?? caps.minISO) },
                                      set: { step(.iso, Int($0 / 50)); model.setManualExposure(iso: Float($0), shutter: pro.shutter) }),
                       in: Double(caps.minISO)...Double(max(caps.maxISO, caps.minISO + 1)))
                autoButton(on: pro.iso != nil) { model.setManualExposure(iso: nil, shutter: pro.shutter) }
            case .shutter:
                // Log scale: 1/8000 s … the format's longest (up to 1 s for night shots).
                let low = max(caps.minShutter, 1.0 / 8000), high = max(caps.maxShutter, low * 2)
                Slider(value: Binding(get: { log((pro.shutter ?? 1.0 / 60) / low) / log(high / low) },
                                      set: { step(.shutter, Int($0 * 12)); model.setManualExposure(iso: pro.iso, shutter: low * pow(high / low, $0)) }),
                       in: 0...1)
                autoButton(on: pro.shutter != nil) { model.setManualExposure(iso: pro.iso, shutter: nil) }
            case .white:
                Slider(value: Binding(get: { Double(pro.kelvin ?? 5500) }, set: { step(.white, Int($0 / 250)); model.setKelvin(Float($0)) }),
                       in: 2500...8000, step: 100)
                autoButton(on: pro.kelvin != nil) { model.setKelvin(nil) }
            case .focus:
                Slider(value: Binding(get: { Double(pro.lens ?? 0.5) }, set: { step(.focus, Int($0 * 20)); model.setLens(Float($0)) }), in: 0...1)
                if pro.lens != nil {
                    Button { pro.peaking.toggle(); model.updateAnalyzer() } label: {
                        Image(systemName: "scope")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background { Circle().fill(pro.peaking ? accent : Color.white.opacity(0.12)) }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(pro.peaking ? "Hide focus peaking" : "Show focus peaking")
                }
                autoButton(on: pro.lens != nil) { model.setLens(nil) }
            }
        }
        .tint(accent)
        .frame(height: 36)
    }

    private func autoButton(on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Auto")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background { Capsule().fill(on ? Color.white.opacity(0.12) : accent) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Automatic")
    }
}
#endif
