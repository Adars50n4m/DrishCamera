#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import Photos
import AVKit
import AudioToolbox
import ImageIO
import SwiftUI
import UIKit
import os

// ─────────────────────────────────────────────────────────────────────────────
// The camera engine and its screen (`DrishCameraScreen`).
//
// Where a capture goes is the host's choice: with `.send` the host gets the
// files; with `.library` they are saved to Photos and fly into the round
// thumbnail.
//
// - Full-screen live preview; X top-left (when the host can close it), flash
//   auto/on/off (front camera: screen flash; VIDEO: torch on/off), timer.
// - VIDEO · PHOTO switcher (+ SLO-MO / CINEMATIC in pro): tap a label or
//   swipe sideways on the preview. The preview is a plain
//   AVCaptureVideoPreviewLayer: no frame is processed for display.
// - Shutter: tap = photo (video mode: tap starts, tap again stops). Hold = video
//   in photo mode; while holding, drag up to zoom, drag left onto the lock to
//   keep recording hands-free (the shutter becomes Stop). Red timer pill and a
//   ring that fills over the 60 s cap per clip. Flip works while recording.
// - Zoom pills .5 / 1× / 2 (.5 only with an ultra-wide lens) + pinch; tap to
//   focus / expose, touch and hold for AE/AF lock.
// - Chat: recent-photos strip above the shutter (CameraRecents.swift).
//
// Low Power Mode: the session runs only while this screen is up and in the
// foreground (start on appear, stop on dismiss / background / a picker). Every
// AVCaptureSession call runs on the worker's own serial queue, never on main
// and never under a lock. The microphone
// joins the session only while a clip records (no orange dot for photos) and
// is asked for the first time a video starts. Audio uses .playAndRecord +
// .mixWithOthers so music keeps playing; a record session the host already
// runs (a call, a voice note) is left alone.
//
// Director Mode (Director.swift, `features.director`): the top
// bar's DIRECTOR (rear lenses together) and VLOG (front + back) toggles appear
// on devices whose multi-cam sets allow it. Photo and video save one file per
// camera, grouped.
// ─────────────────────────────────────────────────────────────────────────────

private let cameraLog = Logger(subsystem: DrishCameraEnvironment.logSubsystem, category: "DrishCamera")

enum DrishCameraMode: Equatable { case video, photo }

/// What a capture does (like iOS Camera, never a result screen).
/// `.library`: saved to Photos, the thumbnail catches it, keep shooting.
/// `.send`: kept on the thumbnail with a Send pill.
public enum DrishCameraFlow: Equatable, Sendable { case send, library }

/// The bottom carousel = capture types only:
/// SLO-MO · VIDEO · PHOTO (CINEMATIC behind `drish.camera.labModes`).
/// Director and Vlog are top-bar toggles that work with PHOTO and VIDEO.
enum DrishCameraCarousel: CaseIterable, Equatable {
    case slomo, cinematic, video, photo
    var accessibility: String {
        switch self {
        case .slomo: return "Slo-mo"
        case .cinematic: return "Cinematic"
        case .photo: return "Photo"
        case .video: return "Video"
        }
    }
    /// Label inside the pill track (the accessibility name stays long).
    var short: String {
        switch self {
        case .slomo: return "SLO-MO"
        case .cinematic: return "CINEMATIC"
        case .photo: return "PHOTO"
        case .video: return "VIDEO"
        }
    }
    /// Fixed slot width in the track (label + its capsule padding).
    var width: CGFloat {
        switch self {
        case .slomo: return 78
        case .cinematic: return 100
        case .video, .photo: return 70
        }
    }
    var isVideo: Bool { self == .slomo || self == .cinematic || self == .video }
}

enum DrishCameraFlash: Equatable {
    case auto, on, off
    var next: DrishCameraFlash { self == .auto ? .on : self == .on ? .off : .auto }
    var symbol: String { self == .auto ? "bolt.badge.automatic.fill" : self == .on ? "bolt.fill" : "bolt.slash.fill" }
    var label: String { self == .auto ? "Flash auto" : self == .on ? "Flash on" : "Flash off" }
    var avMode: AVCaptureDevice.FlashMode { self == .auto ? .auto : self == .on ? .on : .off }
}

enum DrishCameraTimer: Int, Equatable {
    case off = 0, three = 3, ten = 10
    var next: DrishCameraTimer { self == .off ? .three : self == .three ? .ten : .off }
    var label: String { self == .off ? "Timer off" : "Timer \(rawValue) seconds" }
}

/// What the camera device can do (built on the session queue, read on main).
struct DrishCameraConfig: Equatable, Sendable {
    var uniqueID: String
    var front: Bool
    /// Device zoom factor that reads as "1×" (2 on a virtual device that
    /// starts on its ultra-wide lens, else 1).
    var wideFactor: CGFloat
    var minFactor: CGFloat
    var maxFactor: CGFloat
    var hasUltraWide: Bool
    var photoFlash: Bool
    var torch: Bool
    /// Telephoto stop as shown (5 on a 16 Pro), nil = no telephoto lens.
    var teleStop: CGFloat? = nil
    /// The running stream's long ÷ short side (4:3 = 1.333, 16:9 = 1.778).
    var streamAspect: CGFloat = 4.0 / 3.0
}

/// VIDEO / slo-mo: the format a (re)configure goes straight to, so a flip or
/// a return from Director lands on it with no second format switch.
struct DrishVideoRequest: Equatable, Sendable {
    var quality: DrishVideoQuality
    var hdr: Bool
}

// MARK: - Session worker (session queue only)

/// Owns the AVCaptureSession. Every method runs on `queue`.
final class DrishCameraWorker: NSObject, @unchecked Sendable {
    let queue = DispatchQueue(label: "drish.camera.session", qos: .userInitiated)
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()
    var videoInput: AVCaptureDeviceInput?
    /// Pro: focus peaking / histogram frames (CameraPro.swift), only while on.
    var analyzerOutput: AVCaptureVideoDataOutput?
    /// Pro: the microphone a clip should use (AVAudioSession port uid), nil = automatic.
    var preferredMicUID: String?
    /// VIDEO takes that survive a camera flip (CameraModes.swift): data
    /// outputs feeding one AVAssetWriter, so the file never stops.
    var writer: DrishCameraWriter?
    var videoDataOutput: AVCaptureVideoDataOutput?
    var audioDataOutput: AVCaptureAudioDataOutput?
    /// The recorder connection's stabilisation. PHOTO (and the chat's VIDEO):
    /// low latency, so the frames the app reads (the shutter's flying still,
    /// "first frame" after a flip) are not ~1 s old.
    var writerStabilization: AVCaptureVideoStabilizationMode = DrishCameraWorker.lowLatencyStabilization
    /// What VIDEO will ask for (decides whether the PHOTO stream can serve it).
    var writerStabilizationForVideo: AVCaptureVideoStabilizationMode = DrishCameraWorker.lowLatencyStabilization
    /// The chat camera: VIDEO keeps the PHOTO stream when it serves 1080p30.
    var sharesPhotoFormatForVideo = false
    /// The last format call changed the format (log only).
    var lastFormatChanged = false
    var writerFinished: (@Sendable (URL?) -> Void)?
    /// VIDEO mode: data outputs + mic stay attached so a tap only hands frames
    /// to a writer (attaching them on the tap took 1.37 s to the first frame on a device).
    var videoPrepared = false
    /// One delegate for the attached recorder outputs: frames go to the
    /// analyzer (histogram / peaking) always and to the writer while recording.
    let router = DrishCameraFrameRouter()
    /// Inputs kept per camera so a flip doesn't rebuild them.
    var cachedInputs: [Bool: AVCaptureDeviceInput] = [:]
    var pressureObservation: NSKeyValueObservation?
    /// Cinematic currently switched on for this session (lab mode).
    var cinematicOn = false
    private var audioInput: AVCaptureDeviceInput?
    /// The current mode records sound (VIDEO / a take); PHOTO: false.
    var micWanted = false
    /// The mic is in the session (flowing or not): a VIDEO switch / PHOTO hold is warm.
    var micAttached: Bool { audioDataOutput != nil }
    private var outputsAdded = false
    private var processors: [Int64: DrishCameraPhotoProcessor] = [:]
    /// The torch is on for the take in progress (writer path).
    var torchOn = false
    /// nil = PHOTO (the largest-stills format); set by the model.
    var videoRequest: DrishVideoRequest?
    /// The stills this host promises (12 MP chat, 48 MP pro): PHOTO runs the
    /// smallest 4:3 stream that still gives them (DrishPhotoFormatPick).
    var photoTargetMP = 12
    private var savedAudio: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    override init() {
        super.init()
        // The app's audio session is configured here per clip (mix with music),
        // not by the capture session (which would interrupt co-listen).
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    static func device(front: Bool) -> AVCaptureDevice? {
        // Front: the plain front camera (the same sensor as the TrueDepth
        // device, without its depth formats: nothing here uses depth).
        if front {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        }
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back).devices.first
    }

    /// (Re)builds the session for the front or back camera; nil = no camera.
    func configure(front: Bool, recorderAngle: CGFloat = 90) -> DrishCameraConfig? {
        guard let device = Self.device(front: front) ?? Self.device(front: !front),
              let input = cachedInputs[device.position == .front] ?? (try? AVCaptureDeviceInput(device: device)) else { return nil }
        cachedInputs[device.position == .front] = input
        let started = CFAbsoluteTimeGetCurrent()
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old); videoInput = nil }
        // Preset only on the first build: later flips keep the input-priority
        // format (a preset round trip doubled the flip time, 1.1–2.5 s on device).
        if !outputsAdded, session.sessionPreset != .high, session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return nil
        }
        session.addInput(input)
        videoInput = input
        if !outputsAdded {
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
            // No movie file output: every clip (tap in VIDEO, hold in PHOTO,
            // slo-mo) goes through ONE recorder, the writer (DrishCameraModes).
            // A movie output next to a video data output sat idle on device
            // (hold-to-record stuck at 0:00, nothing logged).
            outputsAdded = true
        }
        // Straight to the mode's format: VIDEO's quality, else the photo format.
        if let request = videoRequest, sharedVideoFormat(device, request.quality, hdr: request.hdr) != nil {
            // The chat's VIDEO records from the PHOTO stream: a flip lands on the same format.
            session.automaticallyConfiguresCaptureDeviceForWideColor = true
            Self.pickFormat(device, targetMP: photoTargetMP)
        } else if let request = videoRequest {
            session.automaticallyConfiguresCaptureDeviceForWideColor = !request.hdr
            if !Self.setVideoFormat(device, request.quality, hdr: request.hdr),
               !(request.hdr && Self.setVideoFormat(device, request.quality, hdr: false)) {
                Self.pickFormat(device, targetMP: photoTargetMP)
            }
        } else {
            session.automaticallyConfiguresCaptureDeviceForWideColor = true
            Self.pickFormat(device, targetMP: photoTargetMP)
        }
        tunePhotoOutput(device)
        // The recorder's frame output joins in the SAME commit, before the session
        // runs (measured: adding it to the running session afterwards
        // cost 1.0–2.3 s on the session queue at every open, a preview hitch, and
        // a flip tapped meanwhile waited behind it).
        let freshRecorder = !videoPrepared && writer == nil
        if freshRecorder { addRecorderVideoOutput(device) }
        // The recorder connection is set up INSIDE this commit (it exists as soon
        // as the input is added). Setting its stabilisation after the commit was a
        // second pipeline rebuild on every flip (measured: flip
        // reconfigure 1.07 s, first new frame 2.37 s).
        if videoPrepared && writer == nil { matchRecorderPixelFormat() }
        if videoPrepared || freshRecorder { orientWriter(angle: recorderAngle) }   // unmirrored file frames
        session.commitConfiguration()
        watchPressure(device)
        if freshRecorder { recorderOutputAttached() }
        // Same settings again on the committed connection: a no-op unless the
        // uncommitted one reported a stabilisation as unsupported.
        else if videoPrepared { orientWriter(angle: recorderAngle) }
        DrishCameraLog.note("[Camera] configure front=\(device.position == .front) \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
        logQuality("configure")
        let ultraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
        let wide = ultraWide ? (switchOvers.first ?? 2) : 1
        // The real telephoto lens: the last switch-over, as a multiple of 1×.
        let hasTele = device.constituentDevices.contains { $0.deviceType == .builtInTelephotoCamera }
        let teleStop: CGFloat? = hasTele ? switchOvers.last.map { ($0 / wide).rounded() } : nil
        let minF = device.minAvailableVideoZoomFactor
        let maxF = max(wide, min(device.maxAvailableVideoZoomFactor, wide * max(10, (teleStop ?? 1) * 3)))
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = min(max(wide, minF), maxF)
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            device.unlockForConfiguration()
        } catch {
            cameraLog.error("lock failed: \(error.localizedDescription, privacy: .public)")
        }
        let built = DrishCameraConfig(uniqueID: device.uniqueID,
                                     front: device.position == .front,
                                     wideFactor: wide, minFactor: minF, maxFactor: maxF,
                                     hasUltraWide: ultraWide,
                                     photoFlash: photoOutput.supportedFlashModes.contains(.on),
                                     torch: device.hasTorch && device.isTorchModeSupported(.on),
                                     teleStop: teleStop,
                                     streamAspect: streamAspectNow())
        lastConfig = built
        return built
    }

    /// The active stream's long ÷ short side (the live preview's base shape).
    func streamAspectNow() -> CGFloat {
        guard let device = videoInput?.device else { return 4.0 / 3.0 }
        let d = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let long = CGFloat(max(d.width, d.height)), short = CGFloat(min(d.width, d.height))
        return short > 0 ? long / short : 4.0 / 3.0
    }

    /// The configuration the running session already has (a prewarmed
    /// session is reused as is: no second configure, first frame at once).
    var lastConfig: DrishCameraConfig?

    private static func area(_ d: CMVideoDimensions) -> Int { Int(d.width) * Int(d.height) }

    /// Logs system pressure on the single session (does it throttle?).
    private func watchPressure(_ device: AVCaptureDevice) {
        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { device, _ in
            DrishCameraLog.note("[Camera] system pressure \(device.systemPressureState.level.rawValue) factors=\(device.systemPressureState.factors.rawValue)")
        }
    }

    /// PHOTO: the 4:3, 8-bit,
    /// 30 fps format with the LARGEST stills this camera has (48 MP on a 16 Pro
    /// main camera, 12 MP elsewhere), the smallest video stream among equals
    /// (hold-to-record and the preview stay cheap). 4:3 like iPhone Camera's
    /// photo mode; no 4:3 format: the old 1080p choice.
    ///
    /// In practice: the SMALLEST 4:3 stream that
    /// still gives `targetMP` stills (DrishPhotoFormatPick, unit-tested): 1920×1440
    /// for the chat camera's 12 MP instead of a 4032×3024 video stream.
    static func photoFormat(_ device: AVCaptureDevice, targetMP: Int) -> AVCaptureDevice.Format? {
        let eightBit: Set<FourCharCode> = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let usable = device.formats.filter { format in
            eightBit.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        func best(_ f: AVCaptureDevice.Format) -> Int { f.supportedMaxPhotoDimensions.map(area).max() ?? 0 }
        let candidates = usable.map {
            DrishPhotoFormatCandidate(width: Int(dims($0).width), height: Int(dims($0).height),
                                     maxPhotoArea: best($0), highQuality: $0.isHighPhotoQualitySupported)
        }
        if let index = DrishPhotoFormatPick.best(candidates, targetMegapixels: targetMP) { return usable[index] }
        let hd = usable.filter { dims($0).width == 1920 && dims($0).height == 1080 }
        return hd.max { best($0) < best($1) }
    }

    static func pickFormat(_ device: AVCaptureDevice, targetMP: Int) {
        guard let format = photoFormat(device, targetMP: targetMP) else { return }
        // Already on it (a flip back, a warm session): no lock, no format change.
        if device.activeFormat == format && device.activeVideoMinFrameDuration == CMTime(value: 1, timescale: 30) { return }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
        } catch {
            cameraLog.error("format lock failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func startRunning() { if !session.isRunning { session.startRunning() } }

    func stopRunning() {
        // The frame output stays attached (the next open runs at once); the mic goes.
        if writer != nil { stopWriterRecording() } else { dropPreparedAudio() }
        if session.isRunning { session.stopRunning() }
        lastConfig = nil
    }

    /// Pinch / swipe zoom from main: ONE block waits on the session queue and
    /// applies the newest value. Each pinch event used to queue its own device
    /// lock, so a zoom during a reconfigure replayed dozens of stale steps after it.
    private let zoomLock = NSLock()
    private var pendingZoom: (factor: CGFloat, ramp: Bool)?

    func requestZoom(_ factor: CGFloat, ramp: Bool) {
        zoomLock.lock()
        let scheduled = pendingZoom != nil
        pendingZoom = (factor, ramp)
        zoomLock.unlock()
        guard !scheduled else { return }
        queue.async { [self] in
            zoomLock.lock()
            let latest = pendingZoom
            pendingZoom = nil
            zoomLock.unlock()
            if let latest { setZoom(latest.factor, ramp: latest.ramp) }
        }
    }

    func setZoom(_ factor: CGFloat, ramp: Bool) {
        guard let device = videoInput?.device else { return }
        let target = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            if ramp { device.ramp(toVideoZoomFactor: target, withRate: 12) } else { device.videoZoomFactor = target }
            device.unlockForConfiguration()
        } catch {}
    }

    func orient(_ connection: AVCaptureConnection?, angle: CGFloat, mirrored: Bool) {
        guard let connection else { return }
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    /// `megapixels`: the still size wanted (nil = the largest); `captured`:
    /// the sensor has the shot (the shutter may take the next one).
    func capturePhoto(flash: AVCaptureDevice.FlashMode, angle: CGFloat, mirrored: Bool, heif: Bool = false,
                      speed: Bool = false, balanced: Bool = false, megapixels: Int? = nil,
                      captured: (@Sendable () -> Void)? = nil, done: @escaping @Sendable (URL?) -> Void) {
        guard session.isRunning, photoOutput.connection(with: .video) != nil else { done(nil); return }
        orient(photoOutput.connection(with: .video), angle: angle, mirrored: mirrored)
        let useHEIF = heif && photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let jpeg = !useHEIF && photoOutput.availablePhotoCodecTypes.contains(.jpeg)
        let settings = useHEIF ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            : jpeg ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]) : AVCapturePhotoSettings()
        let dims = photoDimensions(megapixels: megapixels)
        settings.maxPhotoDimensions = dims
        if photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
        // Photonic Engine / Deep Fusion / Smart HDR (iPhone Camera's default);
        // burst asks for speed. Never above what the output allows.
        // HDR Off in the chat drawer = balanced (Smart HDR / Deep Fusion are the .quality path).
        let wanted: AVCapturePhotoOutput.QualityPrioritization = speed ? .speed : balanced ? .balanced : .quality
        settings.photoQualityPrioritization = wanted.rawValue <= photoOutput.maxPhotoQualityPrioritization.rawValue
            ? wanted : photoOutput.maxPhotoQualityPrioritization
        DrishCameraLog.note("[Quality] photo \(dims.width)x\(dims.height) (\(Self.megapixels(dims)) MP) prio=\(settings.photoQualityPrioritization.rawValue) codec=\(useHEIF ? "hevc" : jpeg ? "jpeg" : "default") responsive=\(photoOutput.isResponsiveCaptureEnabled)")
        let id = settings.uniqueID
        let processor = DrishCameraPhotoProcessor(fileExtension: jpeg ? "jpg" : "heic", captured: captured) { [weak self] url in
            if let worker = self { worker.queue.async { worker.processors[id] = nil } }
            done(url)
        }
        processors[id] = processor
        photoOutput.capturePhoto(with: settings, delegate: processor)
    }

    func attachAudio() {
        guard audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic) else { return }
        let shared = AVAudioSession.sharedInstance()
        // A call or voice note already records: leave its session alone.
        if shared.category != .playAndRecord && shared.category != .record {
            savedAudio = (shared.category, shared.mode, shared.categoryOptions)
            do {
                var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
                // A Bluetooth headset mic needs HFP (the user picked it in Pro).
                if preferredMicUID != nil { options.insert(.allowBluetoothHFP) }
                try shared.setCategory(.playAndRecord, mode: .videoRecording, options: options)
                try shared.setActive(true)
            } catch {
                cameraLog.error("audio session: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let uid = preferredMicUID, let port = shared.availableInputs?.first(where: { $0.uid == uid }) {
            try? shared.setPreferredInput(port)
        }
        Self.stereo(input)
        session.beginConfiguration()
        if session.canAddInput(input) { session.addInput(input); audioInput = input }
        session.commitConfiguration()
    }

    /// Built-in mics record stereo (+ wind noise removal) where the iPhone can
    /// (iOS 18+); an external mic keeps its own layout.
    static func stereo(_ input: AVCaptureDeviceInput) {
        guard #available(iOS 18.0, *), input.isMultichannelAudioModeSupported(.stereo) else { return }
        input.multichannelAudioMode = .stereo
        if input.isWindNoiseRemovalSupported { input.isWindNoiseRemovalEnabled = true }
    }

    func detachAudio() {
        if let input = audioInput {
            session.beginConfiguration()
            session.removeInput(input)
            session.commitConfiguration()
            audioInput = nil
        }
        if let saved = savedAudio {
            savedAudio = nil
            if preferredMicUID != nil { try? AVAudioSession.sharedInstance().setPreferredInput(nil) }
            try? AVAudioSession.sharedInstance().setCategory(saved.0, mode: saved.1, options: saved.2)
        }
    }

}

/// The front PREVIEW reads like a mirror, every
/// SAVED / SENT photo does not (iOS Camera's default). Connections already
/// capture unmirrored; this also rewrites any mirrored EXIF/TIFF orientation
/// (2/4/5/7) to its unmirrored twin (1/3/6/8) and checks the written file.
enum DrishPhotoOrientation {
    static let unmirroredTwin: [Int: Int] = [2: 1, 4: 3, 5: 6, 7: 8]

    static func unmirrored(_ metadata: [String: Any]) -> [String: Any] {
        var out = metadata
        let key = kCGImagePropertyOrientation as String
        if let value = (out[key] as? NSNumber)?.intValue, let twin = unmirroredTwin[value] {
            out[key] = twin
            DrishCameraLog.note("[Camera] mirrored orientation \(value) → \(twin) fixed")
        }
        if var tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           let value = (tiff[kCGImagePropertyTIFFOrientation as String] as? NSNumber)?.intValue,
           let twin = unmirroredTwin[value] {
            tiff[kCGImagePropertyTIFFOrientation as String] = twin
            out[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        return out
    }

    /// Debug check on the written file: a mirrored orientation must never ship.
    static func check(_ file: URL, source: String) {
        guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any] else { return }
        let value = (props[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
        if unmirroredTwin[value] != nil {
            DrishCameraLog.note("[Camera] MIRRORED file orientation=\(value) source=\(source)", sync: true)
            assertionFailure("DrishCamera wrote a mirrored photo (orientation \(value))")
        }
    }
}

/// One still in flight: writes the photo to a temp file, then reports.
final class DrishCameraPhotoProcessor: NSObject, AVCapturePhotoCaptureDelegate,
                                      AVCapturePhotoFileDataRepresentationCustomizer, @unchecked Sendable {
    private let fileExtension: String
    private let captured: (@Sendable () -> Void)?
    private let done: @Sendable (URL?) -> Void
    private var url: URL?

    init(fileExtension: String, captured: (@Sendable () -> Void)? = nil, done: @escaping @Sendable (URL?) -> Void) {
        self.fileExtension = fileExtension
        self.captured = captured
        self.done = done
    }

    /// The exposure is done: the next shot may start while this one processes.
    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        captured?()
    }

    /// Saved photos are never mirrored (DrishPhotoOrientation).
    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        DrishPhotoOrientation.unmirrored(photo.metadata)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(with: self) ?? photo.fileDataRepresentation() else { return }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("drish-camera-\(UUID().uuidString).\(fileExtension)")
        if (try? data.write(to: file, options: .atomic)) != nil {
            url = file
            DrishPhotoOrientation.check(file, source: "single")
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        done(url)
    }
}

// MARK: - Model (main actor)

@MainActor
@Observable
final class DrishCameraModel {
    enum Phase: Equatable { case idle, starting, live, unavailable, denied }

    var phase: Phase = .idle
    var mode: DrishCameraMode = .photo
    var flash: DrishCameraFlash = .auto
    var timer: DrishCameraTimer = .off
    var config: DrishCameraConfig?
    /// The device zoom factor (see `displayZoom`).
    var zoom: CGFloat = 1
    var front = false
    /// A clip is being written / was asked to start.
    var recording = false
    var recordPending = false
    var recordStart: Date?
    /// Finger down on a hold-to-record clip (not locked yet).
    var holding = false
    var locked = false
    var pressing = false
    var holdDrag: CGSize = .zero
    var zoomHint = false
    var countdown: Int?
    var blink = false
    var busy = false
    var flipping = false
    var thumb: UIImage?
    var toast: String?
    /// Simulator only (no camera): a drawn stand-in feed.
    var simulated = false
    /// Director Mode layout (nil = one camera).
    var director: DrishDirectorLayout?
    /// Layouts that failed to start this session, with the plain-English reason.
    var directorBlocked: [DrishDirectorLayout: String] = [:]
    /// The last frame is held (blurred) while a session switches.
    var frozen = false
    /// Each freeze has a number: a late dissolve never ends a newer freeze.
    @ObservationIgnored var freezeGeneration = 0
    /// The mic is already in the session (a VIDEO visit): a PHOTO hold needs no still.
    @ObservationIgnored var micWarm = false
    /// The microphone permission, read off main (an XPC call) on open / resume.
    @ObservationIgnored var micPermission: AVAudioApplication.recordPermission = .undetermined

    func refreshMicPermission() {
        DispatchQueue.global(qos: .userInitiated).async {
            let now = AVAudioApplication.shared.recordPermission
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.micPermission = now }
            }
        }
    }
    /// SLO-MO / CINEMATIC (`features.specialModes`, CameraModes.swift); nil = plain photo / video.
    var special: DrishSpecialMode?
    var specialCaps = DrishSpecialCaps()
    /// Cinematic's simulated ƒ while on.
    var cineAperture: Float?
    var slomoQuality: DrishVideoQuality = .slow240
    /// "More light required" hint under the top row.
    var lowLight = false
    /// A VIDEO take through the writer: the flip button keeps working.
    var writerRecording = false
    @ObservationIgnored var lightTask: Task<Void, Never>?
    @ObservationIgnored var takeCapTask: Task<Void, Never>?
    /// Send flow: captures waiting on the thumbnail's Send pill (up to 10).
    var pendingSend: [CameraItem] = []
    /// The capture flying into the thumbnail (CameraCapture.swift).
    var flight: DrishCameraFlight?
    /// Bumped when a capture lands in the thumbnail: its springy pop.
    var thumbPop = 0
    /// Glyphs turn upright when the phone is held sideways (no relayout).
    var glyphTurn: Double = 0
    /// The preview's 3D turn while the cameras switch (degrees, vertical axis).
    var flipTurn: Double = 0
    /// Chat / Home camera: captures waiting + in flight (limit 10, never dropped).
    @ObservationIgnored var tray = DrishCaptureTray()
    /// Global frames for the flight (measured on layout changes only).
    @ObservationIgnored var thumbFrame: CGRect = .zero
    @ObservationIgnored var stageOrigin: CGPoint = .zero
    /// Live-frame flights per shutter ticket (CameraCapture.swift).
    @ObservationIgnored var tickets: [Int: DrishFlightTicket] = [:]
    @ObservationIgnored var ticketSerial = 0
    @ObservationIgnored var flightSerial = 0
    /// The ticket of the clip being recorded (its poster flies on stop).
    @ObservationIgnored var clipTicket: Int?
    @ObservationIgnored var posters: [Int: (image: UIImage, at: CFAbsoluteTime)] = [:]
    @ObservationIgnored var posterWanted: Set<Int> = []
    /// Stills are finished one at a time (ratio crop / mirror): keeps order and
    /// memory flat while the shutter stays free.
    @ObservationIgnored var stillChain: Task<Void, Never>?
    /// [Perf] log: what is being timed (flip, mode, ratio) and since when.
    @ObservationIgnored var perfMark: (label: String, at: CFAbsoluteTime)?
    @ObservationIgnored var openedAt: CFAbsoluteTime = 0
    @ObservationIgnored var orientationToken: NSObjectProtocol?
    @ObservationIgnored var flow: DrishCameraFlow = .send
    /// The host's feature set (chat / pro); the Pro settings follow it.
    @ObservationIgnored var features: CameraFeatures = .pro {
        didSet { pro.features = features }
    }
    /// Front camera screen flash is lit (white screen at full brightness).
    var screenFlashOn = false
    @ObservationIgnored private var savedBrightness: CGFloat?
    /// Bumped when the recent strip should reload (back from background / a picker).
    var recentReload = 0
    @ObservationIgnored var freezeView: UIView?
    var directorSupport = DrishDirectorSupport()

    // MARK: Full chat camera (CameraExtras.swift)
    /// The frame ratio of the current capture mode (PHOTO and VIDEO remember their own).
    var ratio: DrishCameraRatio = DrishCameraRatio(rawValue: UserDefaults.standard.string(forKey: "drish.camera.ratio.photo") ?? "") ?? .threeFour
    var moreOpen = false
    /// The ⋯ drawer's switches (remembered).
    var grid = UserDefaults.standard.bool(forKey: "drish.camera.grid") {
        didSet { UserDefaults.standard.set(grid, forKey: "drish.camera.grid") }
    }
    var mirrorFront = UserDefaults.standard.bool(forKey: "drish.camera.mirrorFront") {
        didSet { UserDefaults.standard.set(mirrorFront, forKey: "drish.camera.mirrorFront") }
    }
    var hdrOn = UserDefaults.standard.object(forKey: "drish.camera.hdr") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hdrOn, forKey: "drish.camera.hdr") }
    }
    var nightOn = UserDefaults.standard.object(forKey: "drish.camera.night") as? Bool ?? true {
        didSet { UserDefaults.standard.set(nightOn, forKey: "drish.camera.night") }
    }
    /// What this camera supports for the drawer (video HDR, low-light boost).
    var basics = DrishBasicsCaps()
    /// Recorded time, pause / resume and the length limit.
    var clock = DrishRecordingClock(limit: 60)
    /// The torch is lit during the take (tap the torch button while recording).
    var torchLive = false
    /// Stills taken during the take; delivered with the clip.
    @ObservationIgnored var snapshots: [CameraItem] = []
    var snapshotCount = 0
    @ObservationIgnored var clockTask: Task<Void, Never>?
    @ObservationIgnored var warnedLimit = false
    /// Screen size in points (read on appear, never in a body).
    var screen: CGSize = CGSize(width: 402, height: 874)
    /// The running stream's long ÷ short side: the preview's base shape.
    var streamAspect: CGFloat = 4.0 / 3.0
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored var synthetic: DrishSyntheticFeed?
    /// The Simulator feed is showing (DRISH_DEBUG_CAMERA_FEED).
    var simFeedShown = false
    #endif

    /// A session prewarmed by Home's edge swipe when there is one (DrishCameraPrewarm).
    @ObservationIgnored let worker: DrishCameraWorker
    /// The ONE preview view for this camera, wired to the session once while
    /// it is idle. Re-mounting it never re-attaches the session (measured
    /// hangs: makeUIView / layer teardown waited 1.1–1.4 s on the
    /// session lock while the session queue reconfigured).
    @ObservationIgnored let previewView: DrishCameraPreview.PreviewView

    init() {
        if let warm = DrishCameraPrewarm.shared.take() {
            worker = warm.worker
            previewView = warm.view
        } else {
            let made = DrishCameraWorker()
            worker = made
            previewView = DrishCameraPreview.makeView(session: made.session)
        }
        previewLayer = previewView.previewLayer
    }
    @ObservationIgnored var onCapture: (([CameraItem]) -> Void)?
    /// False: photos only (no mode switch, no hold to record).
    @ObservationIgnored var allowsVideo = true
    /// The host takes several files from one capture (chat, Home camera).
    @ObservationIgnored var allowsDirector = false
    @ObservationIgnored let directorCtl = DrishDirectorController()
    /// Pro controls (CameraPro.swift).
    @ObservationIgnored let pro = DrishCameraPro()
    @ObservationIgnored let scope = DrishCameraScope()
    @ObservationIgnored var analyzer: DrishCameraAnalyzer?
    @ObservationIgnored var bursting = false
    @ObservationIgnored var burstShots: [URL] = []
    @ObservationIgnored var burstPending = 0
    @ObservationIgnored var burstTask: Task<Void, Never>?
    @ObservationIgnored var meterTask: Task<Void, Never>?
    @ObservationIgnored var themePrimary: Color = .red
    /// > 1 while a slo-mo take records (its frame rate / 30).
    @ObservationIgnored private var slowMoFactor: Double = 1
    @ObservationIgnored weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored var visible = false
    @ObservationIgnored private var paused = false
    @ObservationIgnored var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var rotationObservation: NSKeyValueObservation?
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    @ObservationIgnored var simCapTask: Task<Void, Never>?
    @ObservationIgnored private var pressStarted = false
    @ObservationIgnored private var holdBegan = false
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var holdStartZoom: CGFloat = 1
    @ObservationIgnored private var pinchStartZoom: CGFloat?
    #if DEBUG
    @ObservationIgnored var debug: DrishCameraDebug?
    #endif

    static let lockDistance: CGFloat = 72
    static let red = Color(red: 1, green: 59 / 255, blue: 48 / 255)

    var displayZoom: CGFloat { director == .dual ? vlogZoom : zoom / (config?.wideFactor ?? 1) }
    /// VLOG: the back tile's own zoom (DIRECTOR has every lens live: no zoom).
    var vlogZoom: CGFloat = 1

    /// Display stops (.5 only with an ultra-wide lens, 2 when reachable).
    var zoomStops: [CGFloat] {
        if director == .dual { return [1, 2, 3] }
        guard director == nil, let config, !config.front || simulated else { return [] }
        var stops: [CGFloat] = []
        if config.hasUltraWide { stops.append(0.5) }
        stops.append(1)
        if config.maxFactor >= config.wideFactor * 2 { stops.append(2) }
        if let tele = config.teleStop, tele > 2, config.maxFactor >= config.wideFactor * tele - 0.01 { stops.append(tele) }
        return stops.count > 1 ? stops : []
    }

    var recordingNow: Bool { recording || recordPending }

    // MARK: Lifecycle

    func appear() {
        guard !visible else { return }
        visible = true
        openedAt = CFAbsoluteTimeGetCurrent()
        startGlyphTurns()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.background() }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume() }
        })
        // A call, Siri, Split View or another app takes the camera: say so;
        // AVFoundation resumes the session by itself when it ends.
        for session in [worker.session as AVCaptureSession, directorCtl.worker.session] {
            observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session,
                                                queue: .main) { [weak self] note in
                let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
                MainActor.assumeIsolated { self?.interrupted(reason: reason) }
            })
            observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session,
                                                queue: .main) { [weak self] note in
                let code = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.code ?? 0
                MainActor.assumeIsolated { self?.runtimeError(code: code) }
            })
        }
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalChanged() }
        })
        observeAudioInterruptions()
        refreshMicPermission()
        clock = DrishRecordingClock(limit: features.maxClipSeconds)
        #if DEBUG && targetEnvironment(simulator)
        // DRISH_DEBUG_CAMERA_LIMIT=<seconds>: a short limit to test the warning + auto-stop.
        if let raw = ProcessInfo.processInfo.environment["DRISH_DEBUG_CAMERA_LIMIT"], let limit = Double(raw) {
            clock = DrishRecordingClock(limit: limit, warnBefore: min(10, limit / 2))
        }
        #endif
        screen = DrishCameraEnvironment.keyWindow?.bounds.size ?? screen
        loadRatio()
        DrishMainWatchdog.shared.start()
        crumb("camera open")
        loadThumbnail()
        if allowsDirector && !directorSupport.any {
            Task { @MainActor [weak self] in
                let support = await Self.loadDirectorSupport()
                guard let self, !self.directorSupport.any else { return }
                self.directorSupport = support
            }
        }
        Task { await start() }
    }

    nonisolated static func loadDirectorSupport() async -> DrishDirectorSupport {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: DrishDirectorSupport.current())
            }
        }
    }

    func disappear() {
        endScreenFlash()
        stopGlyphTurns()
        DrishMainWatchdog.shared.stop()
        visible = false
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        stopSession()
    }

    /// A picker or the gallery covers the camera: it lets go of the device.
    func setPaused(_ on: Bool) {
        paused = on
        if on {
            stopSession()
        } else {
            // [Perf] open→firstFrame counts from here (back from the gallery / a
            // picker): the old lines read 31–89 s, the time the gallery was open.
            openedAt = CFAbsoluteTimeGetCurrent()
            loadThumbnail()
            Task { await start() }
        }
    }

    private func background() {
        if recordingNow { stopRecording() }
        endScreenFlash()
        stopSession()
        // A suspended app is not a stuck main thread ("blocked 43 s"
        // is an app in the background).
        DrishMainWatchdog.shared.stop()
    }

    private func resume() {
        guard visible, !paused else { return }
        DrishMainWatchdog.shared.start()
        openedAt = CFAbsoluteTimeGetCurrent()
        refreshMicPermission()   // may have changed in Settings meanwhile
        recentReload += 1
        loadThumbnail()
        Task { await start() }
    }

    func stopSession() {
        holdTask?.cancel(); holdTask = nil
        countdownTask?.cancel(); countdownTask = nil
        countdown = nil
        simCapTask?.cancel(); simCapTask = nil
        if bursting { bursting = false; burstTask?.cancel(); burstTask = nil }
        stopAudioMeter()
        lightTask?.cancel(); lightTask = nil
        clockTask?.cancel(); clockTask = nil
        stopSyntheticFeed()
        lowLight = false
        frozen = false
        freezeView = nil
        micWarm = false   // the mic leaves the session with stopRunning
        if director != nil { directorCtl.stop() }
        if simulated {
            if phase == .live { phase = .idle }
            return
        }
        let worker = self.worker
        worker.router.cancelHooks()
        worker.queue.async { worker.stopRunning() }
        if phase == .live || phase == .starting { phase = .idle }
    }

    func start() async {
        guard visible, !paused, phase != .live, phase != .starting else { return }
        #if DEBUG
        if debug == .denied { phase = .denied; return }
        #if targetEnvironment(simulator)
        if (debug == .director || debug == .dual) && !directorSupport.any {
            // Simulator screenshots: fake support, start in Director Mode.
            directorSupport = DrishDirectorSupport(triple: true, dual: true, teleFactor: 5, sets: [])
            allowsDirector = true
            director = debug == .dual ? .dual : .triple
        }
        #endif
        #endif
        #if targetEnvironment(simulator)
        if AVCaptureDevice.default(for: .video) == nil {
            simulated = true
            apply(DrishCameraConfig(uniqueID: "sim", front: front, wideFactor: 2, minFactor: 1, maxFactor: 30,
                                   hasUltraWide: true, photoFlash: true, torch: true, teleStop: 5))
            if let layout = director {
                _ = await directorCtl.start(layout, simulated: true, tele: directorSupport.teleFactor, onPressure: { _ in })
            }
            phase = .live
            thaw()
            startSyntheticFeedIfAsked()
            basics = DrishBasicsCaps(videoHDR: true, night: false)
            #if DEBUG
            applyDebug()
            #endif
            return
        }
        #endif
        phase = .starting
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { phase = .denied; return }
        default:
            phase = .denied
            return
        }
        guard visible, !paused else { phase = .idle; return }
        if let layout = director {
            let failure = await directorCtl.start(layout, simulated: false, tele: directorSupport.teleFactor, onPressure: { [weak self] level in
                Task { @MainActor in self?.pressureChanged(level) }
            })
            guard visible, !paused else {
                directorCtl.stop()
                phase = .idle
                return
            }
            guard let failure else {
                phase = .live
                thaw()
                return
            }
            // Say why, and grey the layout out in the menu for this session.
            let reason = failure.reason(layout)
            directorBlocked[layout] = reason
            director = nil
            showToast(reason)
        }
        let worker = self.worker, wantFront = front, request = videoRequestNow
        let targetMP = features.maxPhotoMegapixels, opened = openedAt
        let shares = !features.proPanel && features.fixedVideoQuality != nil
        let videoStabilization = recorderStabilization(video: true)
        let modeStabilization = recorderStabilization(video: mode == .video)
        applyGravity()
        let config: DrishCameraConfig? = await withCheckedContinuation { continuation in
            worker.queue.async {
                let queued = CFAbsoluteTimeGetCurrent()
                worker.videoRequest = request
                worker.sharesPhotoFormatForVideo = shares
                worker.writerStabilizationForVideo = videoStabilization
                if worker.writer == nil { worker.writerStabilization = modeStabilization }
                if worker.photoTargetMP != targetMP { worker.photoTargetMP = targetMP; worker.lastConfig = nil }
                // A prewarmed / prepared session (running or not) is reused as is.
                let warm = request == nil ? worker.lastConfig : nil
                let reused = warm?.front == wantFront
                let built = reused ? warm : worker.configure(front: wantFront)
                let configured = CFAbsoluteTimeGetCurrent()
                if built != nil {
                    // [Perf] open → the first frame out of the camera.
                    worker.router.nextFrame { _ in
                        let now = CFAbsoluteTimeGetCurrent()
                        DrishCameraLog.note("[Perf] open→firstFrame \(Int((now - opened) * 1000)) ms (queue wait \(Int((queued - opened) * 1000)), configure \(reused ? "reused" : "\(Int((configured - queued) * 1000))"), start→frame \(Int((now - configured) * 1000)))")
                    }
                    worker.startRunning()
                }
                continuation.resume(returning: built)
            }
        }
        guard visible, !paused else {
            worker.queue.async { worker.stopRunning() }
            phase = .idle
            return
        }
        guard let config else { phase = .unavailable; thaw(); return }
        apply(config)
        phase = .live
        thaw()
        startLightWatch()
        runSelfTestIfAsked()
        // The other camera's input and format, made while nobody waits: the
        // first flip is one input swap (it was 1.7 s without this).
        let front = config.front
        worker.queue.asyncAfter(deadline: .now() + 0.7) {
            guard worker.session.isRunning, worker.writer == nil else { return }
            worker.prewarmOtherCamera(front: front)
        }
    }

    // MARK: Freeze frame (no black between sessions)

    private var previewsLive: Bool {
        if simulated { return true }
        if director != nil {
            let tiles = directorCtl.roles.compactMap { directorCtl.stage.tiles[$0] }
            return !tiles.isEmpty && tiles.allSatisfy { $0.previewLayer.isPreviewing }
        }
        return previewLayer?.isPreviewing ?? true
    }

    /// The last preview frame, blurred, held over the switch.
    func freezeFrame() {
        var source: UIView? = director != nil ? directorCtl.stage : previewLayer?.delegate as? UIView
        #if DEBUG && targetEnvironment(simulator)
        if director == nil, let synthetic { source = synthetic.display.view }
        #endif
        guard phase == .live, let snapshot = source?.snapshotView(afterScreenUpdates: false) else { return }
        freezeGeneration += 1
        freezeView = snapshot
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { frozen = true }
    }

    /// The new session is live: let its first frames land, then dissolve.
    /// `maxWait`: the longest the still waits for the recorder's first new frame.
    /// Under a cinematic stabilisation that frame trails the preview layer by its
    /// ~1 s look-ahead (pro VIDEO): the preview is live long before, so the
    /// still goes after 0.5 s.
    func thaw(maxWait: Double = 1.2) {
        guard frozen else { perfEnd(); return }
        if director == nil && (!simulated || syntheticFeedOn) {
            // One camera: dissolve on the first NEW frame out of the camera (after
            // a flip the preview layer kept "previewing" while the new input had
            // nothing yet, so the old 60 ms poll showed a stale / black frame).
            let generation = freezeGeneration
            worker.router.nextFrame(skip: 1) { _ in
                Task { @MainActor [weak self] in self?.dissolveFreeze(generation) }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(maxWait * 1_000_000_000))   // no frames (interrupted): don't hang on the still
                self?.dissolveFreeze(generation)
            }
            return
        }
        Task { @MainActor [weak self] in
            // Hold the still until every new preview shows frames (max 1.5 s),
            // then one crossfade: no tile pop-in, no black.
            for _ in 0..<30 {
                guard let self, self.frozen else { return }
                if self.previewsLive { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard let self, self.frozen else { return }
            self.dissolveFreeze(self.freezeGeneration)
        }
    }

    /// The held still dissolves into the live preview (once per freeze).
    func dissolveFreeze(_ generation: Int) {
        guard frozen, generation == freezeGeneration else { return }
        perfEnd()
        withAnimation(.easeOut(duration: 0.28)) { frozen = false }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !self.frozen, generation == self.freezeGeneration else { return }
            self.freezeView = nil
        }
    }

    /// `keepManual`: a flip mid-take (no format / output changes while writing).
    private func apply(_ config: DrishCameraConfig, keepManual: Bool = false) {
        self.config = config
        setStreamAspect(config.streamAspect)
        front = config.front
        zoom = config.wideFactor
        if !keepManual { proConfigured() }
        guard !simulated, let device = AVCaptureDevice(uniqueID: config.uniqueID) else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        applyPreviewAngle()
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, _ in
            guard let model = self else { return }
            Task { @MainActor in model.applyPreviewAngle() }
        }
    }

    func applyPreviewAngle() {
        guard let layer = previewLayer, let connection = layer.connection else { return }
        let angle = rotation?.videoRotationAngleForHorizonLevelPreview ?? 90
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
    }

    /// The format a (re)configure should land on (nil = PHOTO's largest stills).
    var videoRequestNow: DrishVideoRequest? {
        switch special {
        case .slomo:
            let slow = specialCaps.slomo.contains(slomoQuality) ? slomoQuality : specialCaps.slomo.last
            return slow.map { DrishVideoRequest(quality: $0, hdr: false) }
        case .cinematic:
            return nil
        case nil:
            return mode == .video ? DrishVideoRequest(quality: pro.effectiveQuality, hdr: pro.hdrActive) : nil
        }
    }

    /// PHOTO shows the whole 4:3 frame that is saved (iPhone Camera's
    /// photo framing); VIDEO fills the screen. Switched without animation
    /// (callers hold a still over it).
    func applyGravity() {
        guard let layer = previewLayer else { return }
        // With the ratio frame the preview view IS the saved shape: fill it.
        let gravity: AVLayerVideoGravity = director == nil && mode == .photo && !features.ratios ? .resizeAspect : .resizeAspectFill
        guard layer.videoGravity != gravity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.videoGravity = gravity
        CATransaction.commit()
    }

    private var captureAngle: CGFloat { rotation?.videoRotationAngleForHorizonLevelCapture ?? 90 }
    var captureAngleNow: CGFloat { captureAngle }

    // MARK: Controls

    func flip() {
        guard phase == .live, !flipping, countdown == nil else { return }
        if recordingNow {
            // VIDEO takes keep recording through a flip (one file).
            if writerRecording { flipWhileRecording() }
            return
        }
        if director != nil {
            directorCtl.cycleMain()
            return
        }
        haptic(.soft)
        if simulated {
            turnPreview()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { front.toggle() }
            return
        }
        let target = !front, worker = self.worker
        perfStart("flip → \(target ? "front" : "back") (tap → first new frame)")
        // iPhone Camera: the last frame holds under a blur and turns over while
        // the session swaps inputs on its own queue; the first frame of the
        // other camera dissolves it (thaw waits for that frame).
        freezeFrame()
        turnPreview()
        flipping = true
        worker.queue.async {
            let started = CFAbsoluteTimeGetCurrent()
            let built = worker.configure(front: target)
            let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            let stab = DrishCameraWorker.resolvedStabilization(worker.writerStabilization, device: worker.videoInput?.device)
            Task { @MainActor [weak self] in
                guard let self else { return }
                DrishCameraLog.note("[Perf] flip reconfigure \(ms) ms front=\(target) stab=\(stab.rawValue)")
                if let built { self.apply(built) } else { self.showToast("Couldn’t switch cameras.") }
                self.flipping = false
                self.thaw(maxWait: DrishCameraWorker.isLatent(stab) ? 0.5 : 1.2)
            }
        }
    }

    /// The preview card turns over its vertical axis: out to edge-on, then in
    /// from the other side (the swap happens edge-on, where nothing shows).
    func turnPreview() {
        withAnimation(.easeIn(duration: 0.15)) {
            flipTurn = 90
        } completion: { [weak self] in
            guard let self else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { self.flipTurn = -90 }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { self.flipTurn = 0 }
        }
    }

    func setMode(_ next: DrishCameraMode) {
        guard next != mode, !recordingNow, countdown == nil else { return }
        haptic(.light)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            mode = next
            loadRatio()
        }
        proModeChanged()
    }

    // MARK: Director Mode

    /// Director layouts this device offers (empty: the menu is hidden).
    var directorLayouts: [DrishDirectorLayout] {
        guard allowsDirector else { return [] }
        var layouts: [DrishDirectorLayout] = []
        if directorSupport.triple { layouts.append(.triple) }
        if directorSupport.dual { layouts.append(.dual) }
        return layouts
    }

    /// nil = back to one camera.
    func setDirector(_ layout: DrishDirectorLayout?) {
        guard layout != director, phase == .live, !recordingNow, countdown == nil, !busy else { return }
        haptic(.light)
        // The old session lets go of the cameras BEFORE the new one starts.
        if let layout, let reason = directorBlocked[layout] {
            showToast(reason)
            return
        }
        let wasDirector = director != nil, sim = simulated
        let worker = self.worker, directorWorker = directorCtl.worker
        freezeFrame()
        if wasDirector { directorCtl.stop(release: false) }
        director = layout
        vlogZoom = 1
        phase = .idle
        DrishCameraLog.note("[Director] mode \(layout?.rawValue ?? "single")")
        crumb("director \(layout?.rawValue ?? "single")")
        // [Perf] open→firstFrame after Director counts from here (it read 41–81 s
        // from the camera's first open: the Director time, not a queue wait).
        openedAt = CFAbsoluteTimeGetCurrent()
        Task { @MainActor [weak self] in
            if !sim {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if wasDirector {
                        directorWorker.queue.async { directorWorker.stopRunning(); continuation.resume() }
                    } else {
                        worker.queue.async { worker.stopRunning(); continuation.resume() }
                    }
                }
            }
            guard let self else { return }
            await self.start()
        }
    }

    private func pressureChanged(_ level: AVCaptureDevice.SystemPressureState.Level) {
        guard director != nil else { return }
        if level == .critical || level == .shutdown {
            leaveDirectorForHeat()
        } else if level == .serious {
            showToast("iPhone is warm. Director Mode now records at 24 fps.")
        }
    }

    private func interrupted(reason: Int) {
        DrishCameraLog.note("[Camera] interrupted reason=\(reason) director=\(director != nil)")
        if bursting { stopBurst() }
        countdownTask?.cancel(); countdownTask = nil
        countdown = nil
        // Our own app is (still) in the background: nobody took the camera.
        // Also sent while an app launches straight into the camera.
        let background = reason == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue
        // A take in progress ends; its file is delivered by the finish callback.
        let wasRecording = recordingNow
        if recordingNow { stopRecording() }
        if wasRecording && reason == AVCaptureSession.InterruptionReason.audioDeviceInUseByAnotherClient.rawValue {
            showToast("Recording stopped by a call. Your video was saved.")
        } else if wasRecording {
            showToast("Recording stopped. Your video was saved.")
        } else if reason == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableDueToSystemPressure.rawValue {
            showToast("iPhone is too warm for the camera right now.")
        } else if visible && !background {
            showToast("Camera paused while another app uses it.")
        }
    }

    private func runtimeError(code: Int) {
        DrishCameraLog.note("[Camera] runtime error \(code) director=\(director != nil)")
        guard visible, !paused else { return }
        if director != nil {
            // The multi-cam set failed under load: back to one camera.
            if recordingNow { stopRecording() }
            setDirector(nil)
            showToast("Director Mode stopped. Back to one camera.")
        } else if code == AVError.mediaServicesWereReset.rawValue {
            phase = .idle
            Task { @MainActor [weak self] in await self?.start() }
        }
    }

    /// Free space for one more capture (Director: one file per camera).
    private func hasRoom(video: Bool) -> Bool {
        let url = FileManager.default.temporaryDirectory
        let free = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
        let files = Int64(director == nil ? 1 : max(directorCtl.roles.count, 1) + 1)
        // A 60 s take at the chosen bitrate (4K60 ≈ 540 MB), stills up to 48 MP.
        let quality = pro.effectiveQuality
        let clip = Int64(DrishCameraWriter.bitrate(width: Int(quality.width), height: Int(quality.height),
                                                  fps: Int(quality.fps)) / 8 * 62)
        let need: Int64 = (video ? (director == nil ? max(clip, 250_000_000) : 250_000_000) : 60_000_000) * files
        guard free < need else { return true }
        DrishCameraLog.note("[Camera] low storage free=\(free) need=\(need)")
        showToast("Not enough storage. Free up space on your iPhone, then try again.")
        return false
    }

    private func thermalChanged() {
        guard director != nil, ProcessInfo.processInfo.thermalState == .critical else { return }
        leaveDirectorForHeat()
    }

    private func leaveDirectorForHeat() {
        guard director != nil else { return }
        DrishCameraLog.note("[Director] leaving: too warm")
        if recordingNow { stopRecording() }
        Task { @MainActor [weak self] in
            // Let a stopped take finish writing first.
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self else { return }
            self.setDirector(nil)
            self.showToast("iPhone is too warm for Director Mode. Back to one camera.")
        }
    }

    private static func newGroupID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    /// Vlog's layout at the moment of capture (what the merged file looks like).
    private var vlogPlanNow: DrishVlogPlan? {
        guard director == .dual else { return nil }
        return DrishVlogPlan(main: directorCtl.main, style: directorCtl.dualStyle, output: vlogOutput)
    }
    @ObservationIgnored private var recordingPlan: DrishVlogPlan?

    private func directorPhoto() {
        let group = Self.newGroupID(), plan = vlogPlanNow
        if simulated {
            var urls: [DrishDirectorRole: URL] = [:]
            for role in directorCtl.ordered { urls[role] = DrishCameraSimFeed.renderPhoto(front: role.isFront) }
            directorDone(urls, group: group, video: false, plan: plan)
            return
        }
        let worker = directorCtl.worker, angles = directorCtl.captureAngles(), heif = pro.heif
        worker.queue.async {
            worker.capturePhotos(groupID: group, angles: angles, heif: heif) { urls in
                Task { @MainActor [weak self] in self?.directorDone(urls, group: group, video: false, plan: plan) }
            }
        }
    }

    private func directorRecord(audio: Bool) {
        let group = Self.newGroupID()
        recordingPlan = vlogPlanNow
        let worker = directorCtl.worker, angles = directorCtl.captureAngles()
        worker.queue.async {
            worker.startRecording(groupID: group, angles: angles, audio: audio, stabilization: .auto,
                                  started: { Task { @MainActor [weak self] in self?.recordingStarted() } },
                                  finished: { urls, starts in
                                      Task { @MainActor [weak self] in
                                          self?.directorRecordingFinished(urls, group: group, starts: starts)
                                      }
                                  })
        }
    }

    private func directorRecordingFinished(_ urls: [DrishDirectorRole: URL], group: String,
                                           starts: [DrishDirectorRole: Double] = [:]) {
        let plan = recordingPlan
        recordingPlan = nil
        let seconds = resetRecording()
        guard !urls.isEmpty else {
            if visible { showToast("Couldn’t record the video. Please try again.") }
            return
        }
        guard seconds >= 0.5 || simulated else {
            for url in urls.values { try? FileManager.default.removeItem(at: url) }
            showToast("Hold the button to record a video.")
            return
        }
        directorDone(urls, group: group, video: true, plan: plan, starts: starts)
    }

    /// One file per camera (main first) → saved together as a group, then the host.
    /// Vlog (`plan`): the composed file too / instead (Separate · Merged · Both).
    private func directorDone(_ urls: [DrishDirectorRole: URL], group: String, video: Bool,
                              plan: DrishVlogPlan? = nil, starts: [DrishDirectorRole: Double] = [:]) {
        let files = directorCtl.ordered.compactMap { role in urls[role].map { (role, $0) } }
        guard !files.isEmpty else {
            busy = false
            showToast(video ? "Couldn’t record the video. Please try again." : "Couldn’t take the photos. Please try again.")
            return
        }
        if files.count < directorCtl.roles.count {
            DrishCameraLog.note("[Director] only \(files.count)/\(directorCtl.roles.count) files")
        }
        guard let plan, plan.output != .separate,
              let mainURL = urls[plan.main], let insetURL = urls.first(where: { $0.key != plan.main })?.value else {
            busy = false
            finishDirector(files, merged: nil, group: group, video: video, keepSeparate: true)
            return
        }
        // Merge off the main thread. Photos are quick (the shutter waits);
        // a video merge is an HEVC export of the whole take, so it runs in the
        // background and the camera stays free (it saves even if closed).
        busy = !video
        let insetRole = urls.first(where: { $0.key != plan.main })?.key ?? .front
        let offset = (starts[insetRole] ?? 0) - (starts[plan.main] ?? 0)
        let sim = simulated
        // Strong self on purpose: a merge finishing after the camera closed still saves.
        Task { @MainActor in
            let merged: URL? = video
                ? await DrishVlogMerge.video(main: mainURL, inset: insetURL, insetOffset: sim ? 0 : offset,
                                            style: plan.style, group: group)
                : await DrishVlogMerge.photo(main: mainURL, inset: insetURL, style: plan.style, group: group)
            if !video { self.busy = false }
            if merged == nil { self.showToast("Couldn’t merge the two cameras. Saved them separately.") }
            self.finishDirector(files, merged: merged, group: group, video: video,
                                keepSeparate: plan.output == .both || merged == nil)
        }
    }

    private func finishDirector(_ files: [(DrishDirectorRole, URL)], merged: URL?, group: String, video: Bool,
                                keepSeparate: Bool) {
        if !keepSeparate { for (_, url) in files { try? FileManager.default.removeItem(at: url) } }
        let separate = keepSeparate ? files : []
        let labels = DrishDirectorController.labels(tele: directorSupport.teleFactor)
        func mime(_ url: URL) -> String {
            video ? "video/quicktime" : url.pathExtension == "heic" ? "image/heic" : "image/jpeg"
        }
        var items: [CameraItem] = []
        var library: [DrishDirectorFile] = []
        if let merged {
            // The composed file leads the group (the gallery stack's cover).
            items.append(CameraItem(path: merged.path, mime: mime(merged), name: "Director Vlog.\(merged.pathExtension)",
                                          type: video ? "video" : "image"))
            library.append(DrishDirectorFile(url: merged, isVideo: video,
                                            fileName: "\(DrishCameraEnvironment.directorTag) \(group) vlog.\(merged.pathExtension)"))
        }
        for (role, url) in separate {
            items.append(CameraItem(path: url.path, mime: mime(url),
                                          name: "Director \(labels[role] ?? role.tag).\(url.pathExtension)",
                                          type: video ? "video" : "image"))
            library.append(DrishDirectorFile(url: url, isVideo: video,
                                            fileName: "\(DrishCameraEnvironment.directorTag) \(group) \(role.tag).\(url.pathExtension)"))
        }
        guard !items.isEmpty else { return }
        let staged = DrishDirectorLibrary.stage(library)
        Task { @MainActor in
            switch await DrishDirectorLibrary.save(staged, groupID: group) {
            case .saved:
                break   // the thumbnail catching the shot says it all
            case .denied:
                self.showToast("Not saved to Photos. Allow \(DrishCameraEnvironment.appName) to add photos in Settings.")
            case .failed:
                self.showToast("Couldn’t save to Photos. Check your storage, then try again.")
            }
        }
        deliver(items, savedToPhotos: true)
    }

    /// CINEMATIC is built but not yet checked on a device: UserDefaults
    /// `drish.camera.labModes` (default off) shows it.
    static var labModes: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["DRISH_DEBUG_CAMERA_LAB"] != nil { return true }
        #endif
        return UserDefaults.standard.bool(forKey: "drish.camera.labModes")
    }

    /// Carousel entries this host and device offer: SLO-MO · (CINEMATIC) ·
    /// VIDEO · PHOTO. Director / Vlog live in the top bar.
    var carouselModes: [DrishCameraCarousel] {
        // Chat camera: VIDEO · PHOTO.
        guard features.specialModes else { return allowsVideo ? [.video, .photo] : [.photo] }
        guard allowsVideo else { return [.photo] }
        var modes: [DrishCameraCarousel] = []
        if !specialCaps.slomo.isEmpty { modes.append(.slomo) }
        if specialCaps.cinematic && Self.labModes { modes.append(.cinematic) }
        modes += [.video, .photo]
        return modes
    }

    var carousel: DrishCameraCarousel {
        switch special {
        case .slomo: return .slomo
        case .cinematic: return .cinematic
        case nil: return mode == .video ? .video : .photo
        }
    }

    func selectCarousel(_ next: DrishCameraCarousel) {
        guard next != carousel, !recordingNow, countdown == nil, !busy else { return }
        UISelectionFeedbackGenerator().selectionChanged()   // the snap tick
        let target: DrishCameraMode = next.isVideo ? .video : .photo
        let nextSpecial: DrishSpecialMode? = next == .slomo ? .slomo : next == .cinematic ? .cinematic : nil
        if director != nil {
            guard nextSpecial != nil else {
                // Director / Vlog keep running: only what the shutter does changes
                // (PHOTO: tap = photos, hold = videos; VIDEO: tap starts / stops).
                withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { mode = target }
                return
            }
            // Slo-mo / Cinematic need the single camera: Director steps aside.
            mode = target
            special = nextSpecial
            setDirector(nil)
            return
        }
        perfStart("mode → \(next.short) (tap → first frame)")
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            mode = target
            special = nextSpecial
            loadRatio()
        }
        applySpecial()
    }

    /// The top bar's Director / Vlog icons: on, off, or switch between the two
    /// (never both). Works with PHOTO and VIDEO; a special mode steps aside.
    func toggleDirector(_ layout: DrishDirectorLayout) {
        guard phase == .live, !recordingNow, countdown == nil, !busy else { return }
        if director == layout {
            setDirector(nil)
            return
        }
        if let reason = directorBlocked[layout] {
            haptic(.light)
            showToast(reason)
            return
        }
        if special != nil {
            mode = .video   // Slo-mo and Cinematic are video modes
            special = nil
        }
        setDirector(layout)
    }

    /// Vlog's output: front and back as two files, one composed file, or both.
    var vlogOutput: DrishVlogOutput = DrishVlogOutput.saved {
        didSet { DrishVlogOutput.saved = vlogOutput }
    }

    /// Sideways swipe on the preview or the carousel: the next / previous mode.
    func swipe(_ dx: CGFloat) {
        guard allowsVideo, abs(dx) > 50 else { return }
        let modes = carouselModes
        guard let index = modes.firstIndex(of: carousel) else { return }
        let next = dx < 0 ? index + 1 : index - 1
        guard modes.indices.contains(next) else { return }
        selectCarousel(modes[next])
    }

    func cycleFlash() {
        haptic(.light)
        // VIDEO: the torch is on or off (no "auto" for a torch).
        if mode == .video { flash = flash == .on ? .off : .on } else { flash = flash.next }
    }

    /// The top format pill: HD 30 → 4K 30 → 4K 60 (what the camera offers);
    /// in SLO-MO it flips 120 ⇄ 240.
    func cycleFormat() {
        guard !recordingNow, director == nil else { return }
        if special == .slomo { toggleSlomoRate(); return }
        guard special == nil, mode == .video else { return }
        let options = pro.caps.qualities.filter { !$0.isSlowMo }
        guard options.count > 1 else { return }
        haptic(.light)
        let index = options.firstIndex(of: pro.quality) ?? -1
        pro.quality = options[(index + 1) % options.count]
        applySpecial()
    }

    func toggleSlomoRate() {
        let options = specialCaps.slomo
        guard options.count > 1, !recordingNow else { return }
        haptic(.light)
        slomoQuality = slomoQuality == .slow240 && options.contains(.slow120) ? .slow120
            : options.contains(.slow240) ? .slow240 : options[0]
        applySpecial()
    }
    func cycleTimer() { haptic(.light); timer = timer.next }

    func setZoom(_ factor: CGFloat, ramp: Bool) {
        if director == .triple { return }
        if director == .dual {
            let target = min(max(factor, 1), 6)
            vlogZoom = target
            guard !simulated else { return }
            let worker = directorCtl.worker
            worker.queue.async { worker.setZoom(.wide, factor: target, ramp: ramp) }
            return
        }
        guard let config else { return }
        let target = min(max(factor, config.minFactor), config.maxFactor)
        zoom = target
        guard !simulated else { return }
        worker.requestZoom(target, ramp: ramp)
    }

    func setDisplayZoom(_ display: CGFloat) {
        tick()
        if director == .dual {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { setZoom(display, ramp: true) }
            return
        }
        guard let config else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { setZoom(display * config.wideFactor, ramp: true) }
    }

    /// The selection tick (mode snaps, zoom stops, slider steps).
    func tick() { UISelectionFeedbackGenerator().selectionChanged() }

    /// Camera sounds (Pro drawer toggle): iOS's own shutter / record tones.
    func cameraSound(_ id: SystemSoundID) {
        guard pro.sounds else { return }
        AudioServicesPlaySystemSound(id)
    }

    func pinch(_ scale: CGFloat) {
        guard director == nil else { return }   // Director: every lens is already live
        if pinchStartZoom == nil { pinchStartZoom = zoom }
        setZoom((pinchStartZoom ?? zoom) * scale, ramp: false)
        showZoomHint()
    }

    /// Swipe along the zoom row: smooth zoom (about 2× per 120 pt).
    func zoomSwipe(_ dx: CGFloat) {
        if pinchStartZoom == nil { pinchStartZoom = zoom }
        setZoom((pinchStartZoom ?? zoom) * pow(2, dx / 120), ramp: false)
        showZoomHint()
    }

    func zoomSwipeEnded() { pinchEnded() }

    func pinchEnded() {
        pinchStartZoom = nil
        hideZoomHintSoon()
    }

    private func showZoomHint() {
        hintTask?.cancel()
        if !zoomHint { withAnimation(.easeOut(duration: 0.15)) { zoomHint = true } }
    }

    private func hideZoomHintSoon() {
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self, !Task.isCancelled, !self.holding else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.zoomHint = false }
        }
    }

    // MARK: Shutter

    func shutterChanged(_ translation: CGSize) {
        if !pressStarted {
            pressStarted = true
            holdBegan = false
            withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) { pressing = true }
            if countdown == nil, mode == .photo, allowsVideo, !recordingNow, phase == .live {
                holdTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 280_000_000)
                    guard let self, !Task.isCancelled, self.pressStarted else { return }
                    self.holdBegan = true
                    if self.pro.burst && self.features.burst && self.director == nil {
                        self.startBurst()
                    } else {
                        self.beginRecording(locked: false)
                    }
                }
            }
        }
        guard holdBegan, recordingNow, !locked else { return }
        holdDrag = translation
        if translation.width < -Self.lockDistance {
            haptic(.medium)
            withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) {
                locked = true
                holding = false
                holdDrag = .zero
            }
            return
        }
        // Drag up = zoom: the first ~280 pt sweep from where the hold began to the far end.
        let up = max(0, -translation.height - 12)
        if up > 0, director == nil, let config {   // hold only records in Director / Vlog
            let span = max(config.maxFactor / max(holdStartZoom, 0.01), 1)
            setZoom(holdStartZoom * pow(span, min(1, up / 280)), ramp: false)
            showZoomHint()
        }
    }

    func shutterEnded() {
        let wasHold = holdBegan
        holdTask?.cancel(); holdTask = nil
        pressStarted = false
        holdBegan = false
        withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) {
            pressing = false
            holdDrag = .zero
        }
        if bursting {
            stopBurst()
            return
        }
        if countdown != nil {
            countdownTask?.cancel(); countdownTask = nil
            withAnimation(.easeOut(duration: 0.2)) { countdown = nil }
            return
        }
        if recordingNow {
            if wasHold && locked { return }   // hands-free: keeps recording
            stopRecording()
            return
        }
        if wasHold {
            withAnimation(.easeOut(duration: 0.2)) { holding = false }
            return
        }
        guard phase == .live else { return }
        switch mode {
        case .photo:
            if timer == .off { takePhoto() } else { startCountdown { $0.takePhoto() } }
        case .video:
            if timer == .off { beginRecording(locked: true) } else { startCountdown { $0.beginRecording(locked: true) } }
        }
    }

    /// VoiceOver: one action, no hold.
    func accessibleShutter() {
        if recordingNow { stopRecording(); return }
        if mode == .photo { takePhoto() } else { beginRecording(locked: true) }
    }

    private func startCountdown(_ action: @escaping @MainActor (DrishCameraModel) -> Void) {
        let seconds = timer.rawValue
        withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { countdown = seconds }
        countdownTask = Task { @MainActor [weak self] in
            for left in stride(from: seconds - 1, through: 0, by: -1) {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if left == 0 { break }
                self.haptic(.light)
                withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { self.countdown = left }
            }
            guard let self, !Task.isCancelled else { return }
            self.countdown = nil
            self.countdownTask = nil
            action(self)
        }
    }

    /// Front camera + flash on (or auto in low light): a white screen lights
    /// the face first, then the shot.
    var wantsScreenFlash: Bool {
        guard features.screenFlash, front, director == nil, config?.photoFlash != true else { return false }
        return flash == .on || (flash == .auto && lowLight)
    }

    func takePhoto() {
        guard phase == .live, !busy else { return }
        guard simulated || hasRoom(video: false) else { return }
        guard !usesTray || tray.canCapture else { trayFull(); return }
        if wantsScreenFlash && !screenFlashOn {
            busy = true
            haptic(.light)
            let screen = UIScreen.main
            savedBrightness = screen.brightness
            withAnimation(.easeOut(duration: 0.12)) { screenFlashOn = true }
            screen.brightness = 1
            Task { @MainActor [weak self] in
                // The face's exposure settles under the light (~0.35 s).
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard let self else { return }
                self.busy = false
                self.takePhotoNow()
                try? await Task.sleep(nanoseconds: 250_000_000)
                self.endScreenFlash()
            }
            return
        }
        takePhotoNow()
    }

    func endScreenFlash() {
        guard screenFlashOn else { return }
        if let saved = savedBrightness { UIScreen.main.brightness = saved }
        savedBrightness = nil
        withAnimation(.easeIn(duration: 0.2)) { screenFlashOn = false }
    }

    private func takePhotoNow() {
        guard phase == .live, !busy else { return }
        if usesTray && !tray.shutter() { trayFull(); return }
        busy = true
        haptic(.light)
        cameraSound(1108)   // photo shutter
        shutterBlink()
        if director != nil {
            directorPhoto()
            return
        }
        let job = stillJob(name: "Camera")
        // The frame at the shutter flies into the thumbnail now; the file follows.
        let ticket = newTicket(), shutterAt = CFAbsoluteTimeGetCurrent(), before = thumb
        flyLiveFrame(ticket: ticket, label: "photo")
        let done: @MainActor (URL?) -> Void = { [weak self] url in
            self?.photoDone(url, job: job, ticket: ticket, shutterAt: shutterAt, previousThumb: before)
        }
        if simulated {
            #if DEBUG && targetEnvironment(simulator)
            if let frame = worker.router.newestRaw, let url = DrishStillProcessor.file(from: frame) {
                done(url)
                return
            }
            #endif
            let url = DrishCameraSimFeed.renderPhoto(front: front)
            done(url)
            return
        }
        // Never mirrored, front camera included (iOS Camera's default): only the
        // live preview reads like a mirror (AVCaptureVideoPreviewLayer mirrors the
        // front camera itself); the photo sent / saved shows text the right way
        // round and a one-hand heart as the receiver should see it.
        let flashMode: AVCaptureDevice.FlashMode = screenFlashOn ? .off : flash.avMode
        let worker = self.worker, angle = captureAngle, mirrored = false, heif = pro.heif
        let size = pro.effectivePhotoSize, balanced = !hdrOn && !features.proPanel
        worker.queue.async {
            worker.capturePhoto(flash: flashMode, angle: angle, mirrored: mirrored, heif: heif, balanced: balanced,
                                megapixels: size,
                                captured: {
                                    // Shot taken: the shutter is free again while it processes
                                    // (responsive capture); crops queue up behind each other
                                    // (stillChain) instead of holding the shutter.
                                    // Status / profile hand ONE capture over: busy until it is.
                                    Task { @MainActor [weak self] in
                                        guard let self, !self.handsOverAtOnce else { return }
                                        self.busy = false
                                    }
                                }) { url in
                Task { @MainActor in done(url) }
            }
        }
    }

    private func photoDone(_ url: URL?, job: DrishStillJob, ticket: Int, shutterAt: CFAbsoluteTime, previousThumb: UIImage?) {
        guard let url else {
            busy = false
            if usesTray { tray.failed() }
            ticketFailed(ticket, previous: previousThumb)
            showToast("Couldn’t take the photo. Please try again.")
            return
        }
        // Mirror and ratio crop; untouched when neither applies. One at a
        // time, in shutter order.
        let holdBusy = handsOverAtOnce
        if !holdBusy { busy = false }
        let previous = stillChain
        stillChain = Task { @MainActor [weak self] in
            await previous?.value
            let out = await DrishStillProcessor.process(url, job: job) ?? url
            guard let self else { return }
            if holdBusy { self.busy = false }
            DrishCameraLog.note("[Perf] shutter→file \(Int((CFAbsoluteTimeGetCurrent() - shutterAt) * 1000)) ms (\(job.name))")
            self.deliver([CameraItem(path: out.path, mime: out.pathExtension == "heic" ? "image/heic" : "image/jpeg",
                                     name: "\(job.name).\(out.pathExtension)", type: "image")], ticket: ticket)
        }
    }

    /// Ten captures wait already: send them first (nothing is dropped).
    func trayFull() {
        haptic(.rigid)
        showToast("You can send up to \(DrishCaptureTray.limit) at a time. Tap Send to share these first.")
    }

    func beginRecording(locked lockNow: Bool) {
        guard phase == .live, !recordingNow else { return }
        guard simulated || hasRoom(video: true) else {
            withAnimation(.easeOut(duration: 0.2)) { holding = false }
            return
        }
        guard !usesTray || tray.canCapture else {
            withAnimation(.easeOut(duration: 0.2)) { holding = false }
            trayFull()
            return
        }
        // Cached off main; only a not-yet-read value is asked here (rare).
        let mic = micPermission == .undetermined ? AVAudioApplication.shared.recordPermission : micPermission
        if mic == .undetermined, !simulated {
            // Asked once, the first time a clip starts; the next hold records.
            withAnimation(.easeOut(duration: 0.2)) { holding = false }
            Task { @MainActor [weak self] in
                _ = await AVAudioApplication.requestRecordPermission()
                self?.refreshMicPermission()
            }
            return
        }
        if mic == .denied, !simulated {
            showToast("Recording without sound. Allow the microphone for \(DrishCameraEnvironment.appName) in Settings.")
        }
        haptic(.medium)
        stopRequested = false
        holdStartZoom = zoom
        if usesTray { _ = tray.shutter() }
        clipTicket = nil
        withAnimation(.spring(response: 0.32, dampingFraction: 0.68)) {
            recordPending = true
            holding = !lockNow
            locked = lockNow
        }
        if director != nil && !simulated {
            directorRecord(audio: mic == .granted)
            return
        }
        #if DEBUG && targetEnvironment(simulator)
        if simulated, director == nil, let feed = synthetic {
            // The Simulator feed records through the real writer (pause, ratio).
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-\(UUID().uuidString).mov")
            let size = DrishCameraCrop.outputSize(sourceWidth: feed.width, sourceHeight: feed.height,
                                                 aspect: writerAspect(angle: 90) ?? CGFloat(feed.width) / CGFloat(feed.height),
                                                 maxLong: 1920)
            writerRecording = true
            let worker = self.worker
            worker.queue.async {
                let ok = worker.startSyntheticRecording(
                    to: url, width: size.width, height: size.height,
                    started: { Task { @MainActor [weak self] in self?.recordingStarted() } },
                    failed: { Task { @MainActor [weak self] in self?.writerBroke() } },
                    finished: { done in Task { @MainActor [weak self] in self?.writerFinished(done) } })
                if !ok { Task { @MainActor [weak self] in self?.writerFailed() } }
            }
            return
        }
        #endif
        if simulated {
            // Stand-in take; plain VIDEO behaves like the writer path (flip works).
            writerRecording = director == nil
            recordingStarted()
            simCapTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.stopRecording()
            }
            return
        }
        // ONE recorder for every clip (tap in VIDEO, hold in PHOTO, slo-mo):
        // the writer, so a flip keeps the take and nothing can sit at 0:00.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-\(UUID().uuidString).mov")
        let worker = self.worker, angle = captureAngle   // files are never mirrored
        let slowQuality: DrishVideoQuality? = special == .slomo ? slomoQuality
            : (mode == .video && features.fixedVideoQuality == nil && pro.quality.isSlowMo
               && pro.caps.qualities.contains(pro.quality)) ? pro.quality : nil
        slowMoFactor = slowQuality.map { Double($0.fps) / 30 } ?? 1
        let audio = mic == .granted && slowQuality == nil   // slo-mo is silent
        let torch = flash == .on && config?.torch == true
        let stabilization = recorderStabilization(video: mode == .video)
        let aspect = writerAspect(angle: angle)
        torchLive = torch
        writerRecording = true
        crumb("record start hold=\(!lockNow) slomo=\(slowQuality != nil)")
        // PHOTO hold attaches the mic now: a still covers that one reconfigure.
        if mode == .photo && audio && !micWarm { freezeFrame() }
        // The begin tone plays BEFORE frames are appended, so it isn't in the clip.
        cameraSound(1117)
        let toneGap: Double = pro.sounds ? 0.35 : 0
        worker.queue.asyncAfter(deadline: .now() + toneGap) {
            let ok = worker.startWriterRecording(
                to: url, angle: angle, audio: audio, torch: torch, aspect: aspect, stabilization: stabilization,
                started: { Task { @MainActor [weak self] in self?.recordingStarted() } },
                failed: { Task { @MainActor [weak self] in self?.writerBroke() } },
                finished: { done in Task { @MainActor [weak self] in self?.writerFinished(done) } })
            if !ok { Task { @MainActor [weak self] in self?.writerFailed() } }
        }
        // Watchdog: no first frame in 3 s = stop cleanly, never hang on 0:00.
        takeCapTask?.cancel()
        takeCapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.writerRecording, self.recordPending else { return }
            DrishCameraLog.note("[Camera] writer watchdog: no frames in 3 s")
            self.writerBroke()
        }
    }

    func recordingStarted() {
        thaw()   // no-op unless a PHOTO-hold still is up
        recordPending = false
        recording = true
        recordStart = Date()
        clock.reset()
        clock.start(at: Self.now)
        startAudioMeter()
        takeCapTask?.cancel(); takeCapTask = nil
        // Recorded time (pauses excluded) decides the limit and the warning.
        startClockWatch()
        if stopRequested { stopRecording() }
    }

    func stopRecording() {
        if recording && clipTicket == nil && director == nil {
            // The clip's last frame flies into the thumbnail as soon as the file is in.
            let ticket = newTicket()
            clipTicket = ticket
            flyLiveFrameOnDelivery(ticket: ticket)
        }
        if recordPending && writerRecording && !simulated {
            // Not started yet: cancel the take outright (no waiting on a frame).
            takeCapTask?.cancel(); takeCapTask = nil
            let worker = self.worker
            worker.queue.async { worker.stopWriterRecording() }
            return
        }
        if recordPending { stopRequested = true; return }
        guard recording else { return }
        #if DEBUG && targetEnvironment(simulator)
        if simulated, director == nil, synthetic != nil, writerRecording {
            let worker = self.worker
            worker.queue.async { worker.stopWriterRecording() }
            return
        }
        #endif
        if simulated {
            simCapTask?.cancel(); simCapTask = nil
            if director != nil {
                var urls: [DrishDirectorRole: URL] = [:]
                for role in directorCtl.ordered { urls[role] = DrishCameraSimFeed.sampleClip() }
                directorRecordingFinished(urls, group: Self.newGroupID())
                return
            }
            writerRecording = false
            recordingFinished(DrishCameraSimFeed.sampleClip())
            return
        }
        if director != nil {
            let worker = directorCtl.worker
            worker.queue.async { worker.stopRecording() }
            return
        }
        let worker = self.worker
        takeCapTask?.cancel(); takeCapTask = nil
        crumb("record stop")
        worker.queue.async { worker.stopWriterRecording() }
    }

    func writerFinished(_ url: URL?) {
        writerRecording = false
        haptic(.light)
        cameraSound(1118)   // the end tone, after the file is closed
        takeCapTask?.cancel(); takeCapTask = nil
        updateAnalyzer()
        recordingFinished(url)
    }

    func writerFailed() {
        writerRecording = false
        takeCapTask?.cancel(); takeCapTask = nil
        if usesTray { tray.failed() }
        _ = settleTicket(clipTicket); clipTicket = nil
        _ = resetRecording()
        updateAnalyzer()
        showToast("Couldn’t record the video. Please try again.")
    }

    /// The writer stopped working mid-way: finish what exists, say so.
    func writerBroke() {
        guard writerRecording else { return }
        takeCapTask?.cancel(); takeCapTask = nil
        let worker = self.worker
        worker.queue.async { worker.stopWriterRecording() }
    }

    /// Flip mid-take: blurred still over the swap, the file keeps going.
    private func flipWhileRecording() {
        guard !flipping, config != nil else { return }
        crumb("flip while recording")
        haptic(.soft)
        if simulated {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { front.toggle() }
            return
        }
        let target = !front, worker = self.worker, angle = captureAngle
        perfStart("flip while recording → \(target ? "front" : "back")")
        freezeFrame()
        turnPreview()
        flipping = true
        worker.queue.async {
            let built = worker.flipWhileRecording(front: target, angle: angle)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let built { self.apply(built, keepManual: true) } else { self.showToast("Couldn’t switch cameras.") }
                self.flipping = false
                self.thaw()
                let fresh = self.captureAngle
                worker.queue.async { worker.orientWriter(angle: fresh) }
            }
        }
    }

    /// Last camera step, for the main-thread watchdog's log line.
    func crumb(_ step: String) { DrishMainWatchdog.shared.crumb = step }

    /// Device self-test (env DRISH_CAMERA_SELFTEST=1 or UserDefaults
    /// `drish.camera.selfTest`): a 5 s take on the real camera with a flip at
    /// 2.5 s, through the same recorder; PASS/FAIL + duration → drish-camera.log.
    /// Runs once; the file is deleted, nothing is saved or sent.
    private func runSelfTestIfAsked() {
        let env = ProcessInfo.processInfo.environment["DRISH_CAMERA_SELFTEST"] != nil
        let asked = UserDefaults.standard.bool(forKey: "drish.camera.selfTest")
        guard env || asked else { return }
        // The env var runs it on every camera open of that launch (no once-guard);
        // the UserDefaults trigger stays one-shot.
        guard !selfTestDoneHere else { return }
        guard !simulated, director == nil else {
            DrishCameraLog.note("[SelfTest] skipped: simulated=\(simulated) director=\(director?.rawValue ?? "none")")
            return
        }
        selfTestDoneHere = true
        if !env { UserDefaults.standard.set(false, forKey: "drish.camera.selfTest") }
        let info = Bundle.main.infoDictionary
        let built = (try? Bundle.main.executableURL?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .flatMap { $0 }.map { ISO8601DateFormatter().string(from: $0) } ?? "?"
        DrishCameraLog.note("[SelfTest] build \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) binary=\(built) trigger=\(env ? "env" : "defaults")")
        let worker = self.worker, angle = captureAngle
        let audio = AVAudioApplication.shared.recordPermission == .granted
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("drish-selftest-\(UUID().uuidString).mov")
        // The VIDEO quality the user would get (default 4K 30), its stabilisation,
        // then back to PHOTO and one still at the chosen size.
        let request = DrishVideoRequest(quality: pro.effectiveQuality, hdr: pro.hdrActive)
        let stabilization = pro.stabilizationNow.av, photoSize = pro.effectivePhotoSize, heif = pro.heif
        DrishCameraLog.note("[SelfTest] start audio=\(audio) quality=\(request.quality.rawValue) hdr=\(request.hdr) photoMP=\(photoSize)")
        let began = Date()
        worker.queue.async {
            worker.videoRequest = request
            _ = worker.applyVideoFormat(request.quality, hdr: request.hdr)
            let ok = worker.startWriterRecording(
                to: url, angle: angle, audio: audio, stabilization: stabilization,
                started: { DrishCameraLog.note("[SelfTest] first frame after \(Int(Date().timeIntervalSince(began) * 1000)) ms") },
                failed: { DrishCameraLog.note("[SelfTest] FAIL writer failed") },
                finished: { done in
                    Task.detached {
                        guard let done else { DrishCameraLog.note("[SelfTest] FAIL no file"); return }
                        await Self.selfTestReport(done)
                        try? FileManager.default.removeItem(at: done)
                    }
                })
            guard ok else { DrishCameraLog.note("[SelfTest] FAIL could not start"); return }
            worker.queue.asyncAfter(deadline: .now() + 2.5) {
                let front = worker.videoInput?.device.position == .front
                _ = worker.flipWhileRecording(front: !front, angle: angle)
            }
            worker.queue.asyncAfter(deadline: .now() + 5.5) {
                worker.stopWriterRecording()
                worker.queue.asyncAfter(deadline: .now() + 1) {
                    // Back to the screen's state: rear camera, PHOTO format, no mic.
                    worker.videoRequest = nil
                    if worker.videoInput?.device.position == .front { _ = worker.configure(front: false) }
                    worker.restorePhotoFormat()
                    worker.dropPreparedAudio()
                    worker.capturePhoto(flash: .off, angle: angle, mirrored: false, heif: heif, megapixels: photoSize) { photo in
                        guard let photo else { DrishCameraLog.note("[SelfTest] photo FAIL no file"); return }
                        let source = CGImageSourceCreateWithURL(photo as CFURL, nil)
                        let props = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
                        let bytes = (try? photo.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        DrishCameraLog.note("[SelfTest] photo \(props[kCGImagePropertyPixelWidth as String] ?? "?")x\(props[kCGImagePropertyPixelHeight as String] ?? "?") \(photo.pathExtension) bytes=\(bytes) orientation=\(props[kCGImagePropertyOrientation as String] ?? 1)")
                        try? FileManager.default.removeItem(at: photo)
                    }
                }
            }
        }
    }

    /// What the self-test clip really is: size, codec, bitrate, frame rate,
    /// HDR transfer, audio layout. PASS = over 4 s with video.
    nonisolated private static func selfTestReport(_ file: URL) async {
        let asset = AVURLAsset(url: file)
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        let tracks = (try? await asset.load(.tracks).count) ?? 0
        var video = "none", audio = "none"
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let rate = (try? await track.load(.estimatedDataRate)) ?? 0
            let fps = (try? await track.load(.nominalFrameRate)) ?? 0
            let format = (try? await track.load(.formatDescriptions))?.first
            let codec = format.map { CMFormatDescriptionGetMediaSubType($0) }
            let name = codec == kCMVideoCodecType_HEVC ? "hevc" : codec == kCMVideoCodecType_H264 ? "h264" : "\(codec ?? 0)"
            let transfer = format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String } ?? "?"
            let bits = format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_Depth) as? Int } ?? 0
            video = "\(Int(size.width))x\(Int(size.height)) \(name) \(String(format: "%.1f", Double(rate) / 1_000_000))Mbps \(String(format: "%.0f", fps))fps transfer=\(transfer) depth=\(bits)"
        }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first,
           let format = (try? await track.load(.formatDescriptions))?.first,
           let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            let rate = (try? await track.load(.estimatedDataRate)) ?? 0
            audio = "\(basic.mChannelsPerFrame)ch \(Int(basic.mSampleRate))Hz \(Int(rate / 1000))kbps"
        }
        DrishCameraLog.note("[SelfTest] \(seconds > 4 && video != "none" ? "PASS" : "FAIL") duration=\(String(format: "%.2f", seconds))s tracks=\(tracks) video=\(video) audio=\(audio)")
    }
    @ObservationIgnored private var selfTestDoneHere = false

    /// The recorder connection's stabilisation for a mode: low latency for
    /// PHOTO and the chat's VIDEO (one value: a switch changes no
    /// stabilisation), the Pro choice for the pro VIDEO.
    func recorderStabilization(video: Bool) -> AVCaptureVideoStabilizationMode {
        video && features.proPanel ? pro.stabilizationNow.av : DrishCameraWorker.lowLatencyStabilization
    }

    /// Every mode switch (PHOTO ⇄ VIDEO ⇄ SLO-MO ⇄ CINEMATIC) on the single
    /// session. ONE commit (format, recorder, mic, HDR / low light) and, in the
    /// chat camera, no format change at all (PHOTO and VIDEO share one stream).
    func applySpecial() {
        guard !simulated, director == nil, phase == .live || frozen else { return }
        let worker = self.worker, special = self.special, video = mode == .video
        let quality = pro.effectiveQuality, hdr = pro.hdrActive
        let slow = specialCaps.slomo.contains(slomoQuality) ? slomoQuality : specialCaps.slomo.last
        let stabilization = recorderStabilization(video: video)
        let request = videoRequestNow
        let hdrOn = self.hdrOn, nightOn = self.nightOn, basicsApply = features.basicsDrawer
        let micGranted: Bool? = micPermission == .undetermined ? nil : micPermission == .granted
        freezeFrame()
        applyGravity()   // under the still: photo framing ⇄ video framing
        worker.queue.async {
            let started = CFAbsoluteTimeGetCurrent()
            worker.videoRequest = request
            worker.lastFormatChanged = false
            let micBefore = worker.micAttached
            // Cached on main; an unread value is an XPC round trip (never on main).
            let mic = micGranted ?? (AVAudioApplication.shared.recordPermission == .granted)
            // Cinematic reads its support from the committed format: it commits the format first.
            let oneCommit = special != .cinematic && !worker.cinematicOn
            if oneCommit { worker.session.beginConfiguration() }
            let aperture = worker.setCinematic(special == .cinematic)
            switch special {
            case .slomo:
                if let slow { _ = worker.applyVideoFormat(slow, hdr: false) }
            case .cinematic:
                break
            case nil:
                if video { _ = worker.applyVideoFormat(quality, hdr: hdr) } else { worker.restorePhotoFormat() }
            }
            // The recorder stays attached in every mode but Cinematic.
            if special != .cinematic {
                worker.prepareVideo(audio: mic && video, stabilization: stabilization)
            } else {
                worker.unprepareVideo()
            }
            let basics = worker.applyBasics(hdr: hdrOn, night: nightOn, apply: basicsApply)
            if oneCommit { worker.session.commitConfiguration() }
            worker.retunePhotoAfterCommit()
            worker.logQuality("mode")   // after the commit: real zsl / stabilisation values
            let micNow = worker.micAttached
            let aspect = worker.streamAspectNow()
            let latent = DrishCameraWorker.isLatent(DrishCameraWorker.resolvedStabilization(stabilization, device: worker.videoInput?.device))
            DrishCameraLog.note("[Perf] mode reconfigure \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms special=\(special.map { "\($0)" } ?? "none") video=\(video) oneCommit=\(oneCommit) format=\(worker.lastFormatChanged ? "changed" : "kept") mic=\(micNow ? (micBefore ? "warm" : "added") : "none") stab=\(DrishCameraWorker.resolvedStabilization(stabilization, device: worker.videoInput?.device).rawValue)")
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.micWarm = micNow
                self.basics = basics
                self.setStreamAspect(aspect)   // under the still: a pro format change
                self.cineAperture = aperture
                if let slow { self.slomoQuality = slow }
                if special == .cinematic && aperture == nil { self.showToast("Cinematic isn’t available on this camera right now.") }
                self.thaw(maxWait: latent ? 0.5 : 1.2)
            }
        }
    }

    /// Every 1.5 s while shooting photos: is it too dark?
    func startLightWatch() {
        lightTask?.cancel()
        guard !simulated else { return }
        let worker = self.worker
        lightTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled else { return }
                guard self.phase == .live, self.director == nil, self.mode == .photo, !self.recordingNow else {
                    if self.lowLight { withAnimation(.easeOut(duration: 0.2)) { self.lowLight = false } }
                    continue
                }
                let dark: Bool = await withCheckedContinuation { continuation in
                    worker.queue.async { continuation.resume(returning: worker.needsLight()) }
                }
                if dark != self.lowLight { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { self.lowLight = dark } }
            }
        }
    }

    /// Clears the recording UI; returns how long the take ran.
    func resetRecording() -> TimeInterval {
        let seconds = clock.isActive ? clock.stop(at: Self.now) : (recordStart.map { Date().timeIntervalSince($0) } ?? 0)
        clockTask?.cancel(); clockTask = nil
        withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) {
            recording = false
            recordPending = false
            recordStart = nil
            holding = false
            locked = false
            holdDrag = .zero
            torchLive = false
            clock.reset()
        }
        hideZoomHintSoon()
        stopAudioMeter()
        return seconds
    }

    private func recordingFinished(_ url: URL?) {
        let seconds = resetRecording()
        let shots = takeSnapshots()
        let ticket = clipTicket
        clipTicket = nil
        guard let url else {
            if !shots.isEmpty { deliver(shots, ticket: ticket); return }
            if usesTray { tray.failed() }
            _ = settleTicket(ticket)
            if visible { showToast("Couldn’t record the video. Please try again.") }
            return
        }
        guard seconds >= 0.5 || simulated else {
            try? FileManager.default.removeItem(at: url)
            if !shots.isEmpty { deliver(shots, ticket: ticket); return }
            if usesTray { tray.failed() }
            _ = settleTicket(ticket)
            showToast("Hold the button to record a video.")
            return
        }
        let factor = slowMoFactor
        slowMoFactor = 1
        if factor > 1 && !simulated {
            busy = true
            Task { @MainActor [weak self] in
                let slowed = await DrishSlowMo.retime(url, factor: factor)
                guard let self else { return }
                self.busy = false
                guard let slowed else {
                    if self.usesTray { self.tray.failed() }
                    _ = self.settleTicket(ticket)
                    self.showToast("Couldn’t make the slo-mo video. Please try again.")
                    return
                }
                self.deliver([CameraItem(path: slowed.path, mime: "video/quicktime", name: "Slo-mo.mov", type: "video")] + shots,
                             ticket: ticket)
            }
            return
        }
        deliver([CameraItem(path: url.path, mime: "video/quicktime", name: "Camera.mov", type: "video")] + shots, ticket: ticket)
    }

    func deliverPublic(_ items: [CameraItem]) { deliver(items) }

    /// One log line per delivered file: size and (videos) length, so a take's
    /// ratio / pause / limit can be checked from the log.
    @discardableResult
    nonisolated static func logDelivered(_ items: [CameraItem]) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for item in items {
                let url = URL(fileURLWithPath: item.path)
                if item.type == "video" {
                    let asset = AVURLAsset(url: url)
                    let seconds = (try? await asset.load(.duration).seconds) ?? 0
                    let track = try? await asset.loadTracks(withMediaType: .video).first
                    let size = (try? await track?.load(.naturalSize)) ?? .zero
                    let transform = (try? await track?.load(.preferredTransform)) ?? .identity
                    let shown = size.applying(transform)
                    DrishCameraLog.note("[Deliver] video \(Int(abs(shown.width)))x\(Int(abs(shown.height))) \(String(format: "%.2f", seconds))s \(item.name)")
                } else if let size = DrishStillProcessor.uprightSize(url) {
                    DrishCameraLog.note("[Deliver] photo \(Int(size.width))x\(Int(size.height)) \(item.name)")
                }
            }
        }
    }

    /// A capture landed: it flies into the thumbnail; Home saves it to Photos,
    /// send hosts keep it for the Send pill. The camera keeps running.
    func deliver(_ items: [CameraItem], savedToPhotos: Bool = false, ticket: Int? = nil) {
        guard visible, !items.isEmpty else {
            for item in items { try? FileManager.default.removeItem(atPath: item.path) }
            if usesTray { tray.failed() }
            _ = settleTicket(ticket)
            return
        }
        for item in items where item.type == "video" { DrishVideoOrientation.check(URL(fileURLWithPath: item.path)) }
        let logged = Self.logDelivered(items)
        var flown: Task<Void, Never>?
        if handsOverAtOnce {
            // Status / profile photo: one capture, straight to the host.
            haptic(.light)
            stopSession()
            onCapture?(items)
            return
        }
        // Its live frame already flew: only the thumbnail's picture is refreshed.
        // A clip's poster (grabbed at Stop) flies now; anything else flies from its file.
        if let ticket, let poster = posters[ticket] {
            _ = settleTicket(ticket)
            launchFlight(poster.image, started: poster.at, label: "video stop → file in")
        } else if settleTicket(ticket) {
            refreshThumb(items[0])
        } else {
            flown = fly(items[0])
        }
        switch flow {
        case .send:
            if usesTray { tray.landed(files: items.count) }
            withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) { pendingSend.append(contentsOf: items) }
        case .library:
            if savedToPhotos {
                // The thumbnail's picture is still being read from these files.
                Task {
                    await flown?.value
                    await logged.value
                    for item in items { try? FileManager.default.removeItem(atPath: item.path) }
                }
                return
            }
            Task { @MainActor [weak self] in
                let result = await DrishCameraLibrary.save(items)
                for item in items { try? FileManager.default.removeItem(atPath: item.path) }
                switch result {
                case .saved: break
                case .denied: self?.showToast("Not saved. Allow \(DrishCameraEnvironment.appName) to add photos in Settings.")
                case .failed: self?.showToast("Couldn’t save to Photos. Check your storage.")
                }
            }
        }
    }

    /// Recent strip / system picker: library picks go straight to the host.
    func sendPicked(_ items: [CameraItem]) {
        guard !items.isEmpty, !recordingNow else { return }
        haptic(.light)
        // Captures already waiting go along with the picks (one send preview).
        let all = pendingSend + items
        pendingSend = []
        tray.cleared()
        stopSession()
        onCapture?(all)
    }

    /// Send pill / thumbnail: hand every pending capture to the host (its send preview).
    func sendPending() {
        guard !pendingSend.isEmpty, !recordingNow else { return }
        haptic(.light)
        let items = pendingSend
        pendingSend = []
        tray.cleared()
        stopSession()
        onCapture?(items)
    }

    /// Closing the camera drops captures that were never sent.
    func discardPending() {
        for item in pendingSend { try? FileManager.default.removeItem(atPath: item.path) }
        pendingSend = []
        tray.cleared()
    }

    /// A capture without a live frame (Director, the plain Simulator): its
    /// file's picture flies from the preview into the thumbnail.
    private func fly(_ item: CameraItem) -> Task<Void, Never> {
        let url = URL(fileURLWithPath: item.path), video = item.type == "video"
        return Task { @MainActor [weak self] in
            guard let image = await DrishCameraThumbs.still(url, video: video), let self else { return }
            self.launchFlight(image, started: nil, label: video ? "video file" : "photo file")
        }
    }

    /// A clip's poster: grabbed at Stop (no decode of the file later), flown
    /// the moment the file is in; a clip that is thrown away never flies.
    private func flyLiveFrameOnDelivery(ticket: Int) {
        guard !handsOverAtOnce, simulated == false || syntheticFeedOn else { return }
        let mirrored = front, stoppedAt = CFAbsoluteTimeGetCurrent()
        worker.router.nextFrame { buffer in
            let image = DrishCameraFlightStill.image(buffer, mirrored: mirrored)
            Task { @MainActor [weak self] in
                guard let self, let image, self.clipTicket == ticket || self.posterWanted.contains(ticket) else { return }
                self.posters[ticket] = (image, stoppedAt)
            }
        }
        posterWanted.insert(ticket)
    }

    func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { toast = text }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard let self, !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.toast = nil }
        }
    }

    func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    /// The newest photo or video in the library, only when access was already given.
    /// Off main: the first PhotoKit fetch of a launch loads the library over XPC
    /// (measured: 108–269 ms on main at every camera open).
    private func loadThumbnail() {
        guard pendingSend.isEmpty, flight == nil else { return }   // the chat's own captures own the thumbnail
        DispatchQueue.global(qos: .userInitiated).async {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { return }
            let fetch = PHFetchOptions()
            fetch.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            fetch.fetchLimit = 1
            fetch.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                          PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            guard let asset = PHAsset.fetchAssets(with: fetch).firstObject else { return }
            // Requested here too (no PhotoKit on main); the picture comes back on main.
            _ = DrishPhotosBridge.image(asset, size: CGSize(width: 144, height: 144), manager: PHImageManager.default()) { [weak self] image in
                guard let self, self.pendingSend.isEmpty, self.flight == nil else { return }
                self.thumb = image
            }
        }
    }

    #if DEBUG
    /// DRISH_DEBUG_CAMERA states for Simulator screenshots (no real camera there).
    private func applyDebug() {
        applyDebugEnvironment()
        guard let debug else { return }
        switch debug {
        case .photo, .denied, .picker, .director, .dual, .gallery: break
        case .video:
            mode = .video
            loadRatio()
        case .timer:
            timer = .three
            countdown = 3
        case .hold:
            recording = true
            holding = true
            recordStart = Date().addingTimeInterval(-7)
            clock.start(at: Self.now - 7)
            zoom = 2.4 * (config?.wideFactor ?? 1)
            zoomHint = true
            holdDrag = CGSize(width: -18, height: -40)
        case .locked:
            recording = true
            locked = true
            recordStart = Date().addingTimeInterval(-23)
            clock.start(at: Self.now - 23)
        case .send:
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self?.takePhoto()
            }
        }
    }
    #endif
}

/// DRISH_DEBUG_CAMERA states for Simulator screenshots (no real camera there).
public enum DrishCameraDebug: String, Sendable { case photo, video, timer, hold, locked, denied, send, picker, director, dual, gallery }

// MARK: - Preview layer

struct DrishCameraPreview: UIViewRepresentable {
    let model: DrishCameraModel

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    @MainActor
    static func makeView(session: AVCaptureSession) -> PreviewView {
        let view = PreviewView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspect   // the camera opens in PHOTO (4:3, whole frame)
        view.previewLayer.session = session
        return view
    }

    func makeUIView(context: Context) -> PreviewView { model.previewView }

    func updateUIView(_ view: PreviewView, context: Context) {}
}

// MARK: - Screen

/// Cheap to make (SwiftUI may make several); only the kept one builds the model.
@MainActor
final class DrishCameraHolder {
    lazy var model = DrishCameraModel()
}

public struct DrishCameraScreen: View {
    let theme: CameraTheme
    /// What this camera offers (`.chat`, `.pro`, or your own set).
    let features: CameraFeatures
    /// False for photo-only callers (profile photo): no VIDEO mode, no hold to record.
    var allowsVideo = true
    /// A photo or video was taken; the host closes the camera and opens its send preview.
    let onCapture: ([CameraItem]) -> Void
    /// X: closed with nothing taken (nil: no close button, the camera IS the app).
    let onCancel: (() -> Void)?
    /// The thumbnail / recent strip's "all photos": the host's picker. nil with
    /// the recent strip = the system photo picker (multi-select).
    let onGallery: (() -> Void)?
    /// The host covers the camera: the session stops.
    var paused = false
    /// The thumbnail opens the built-in full-screen gallery (CameraGallery.swift)
    /// instead of calling `onGallery`; picks go to `onGalleryPick` (or `onCapture`).
    var builtInGallery = false
    var onGalleryPick: (([CameraItem]) -> Void)? = nil
    /// `.library`: captures save to Photos and stay on the thumbnail.
    var flow: DrishCameraFlow = .send
    var debug: DrishCameraDebug? = nil

    public init(accent: Color,
                features: CameraFeatures,
                allowsVideo: Bool = true,
                flow: DrishCameraFlow = .send,
                paused: Bool = false,
                builtInGallery: Bool = false,
                debug: DrishCameraDebug? = nil,
                onCapture: @escaping ([CameraItem]) -> Void,
                onCancel: (() -> Void)?,
                onGallery: (() -> Void)? = nil,
                onGalleryPick: (([CameraItem]) -> Void)? = nil) {
        self.theme = CameraTheme(primary: accent, sendLabel: features.sendLabel)
        self.features = features
        self.allowsVideo = allowsVideo
        self.flow = flow
        self.paused = paused
        self.builtInGallery = builtInGallery
        self.debug = debug
        self.onCapture = onCapture
        self.onCancel = onCancel
        self.onGallery = onGallery
        self.onGalleryPick = onGalleryPick
    }

    private var allowsDirector: Bool { features.director }

    /// The model is made ONCE, on first use. `@State var model = DrishCameraModel()`
    /// ran DrishCameraModel.init on every re-init of this view (SwiftUI evaluates
    /// a @State default each time and throws the extra away): each one built a
    /// capture session + preview view on main and could steal the prewarmed one.
    @State private var holder = DrishCameraHolder()
    private var model: DrishCameraModel { holder.model }
    @State private var galleryOpen = false
    @Namespace private var galleryNS
    /// X with captures waiting: "Discard N photos?" first.
    @State private var confirmDiscard = false
    /// What the confirmed discard leads to: close, or the host's photo grid.
    @State private var discardToGallery = false
    /// Window top inset, read once on appear (never in body).
    @State private var topInset: CGFloat = 59
    /// The system photo picker (chat camera's "all photos" without a host picker).
    @State private var systemPickerOpen = false

    private var red: Color { DrishCameraModel.red }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            feed
                .ignoresSafeArea()
            if model.director != nil, model.frozen, let still = model.freezeView {
                // Director's tiles fill the screen (one camera: the still sits in the preview frame).
                DrishCameraFreeze(still: still)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            aids
            // Soft darkening at both edges so controls read on any scene (a plain
            // scrim: no backdrop blur re-sampled from the live video every frame).
            VStack(spacing: 0) {
                DrishCameraEdgeFade(top: true).frame(height: topInset + 96)
                Spacer(minLength: 0)
                DrishCameraEdgeFade(top: false).frame(height: 300)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            DrishCameraBlink(model: model)
            if model.screenFlashOn {
                // Front camera "flash": the whole screen lights the face.
                Color(red: 1, green: 0.97, blue: 0.9)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .zIndex(4)
            }
            if let n = model.countdown {
                Text("\(n)")
                    .font(.system(size: 132, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(countsDown: true))
                    .accessibilityLabel("Taking the photo in \(n) seconds")
                    .allowsHitTesting(false)
            }
            switch model.phase {
            case .denied: deniedCard
            case .unavailable: messageCard("Camera isn’t available on this device.")
            default: EmptyView()
            }
            VStack(spacing: 0) {
                topBar
                if model.moreOpen && !model.recordingNow && features.basicsDrawer && model.phase == .live {
                    DrishCameraBasicsDrawer(model: model, accent: theme.primary)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.96, anchor: .top)))
                }
                if model.lowLight && model.toast == nil && !model.recordingNow {
                    hint(model.config?.photoFlash == true && model.flash != .on
                         ? "More light required. Flash may help." : "More light required.")
                }
                scopeRow
                if let toast = model.toast {
                    Text(toast)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background { Capsule().fill(Color.black.opacity(0.35)).drishGlassCapsule(tint: .dark, edge: false) }
                        .padding(.top, 10)
                        .padding(.horizontal, 24)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .accessibilityIdentifier("drish-camera-toast")
                }
                Spacer(minLength: 0)
                if model.phase != .denied && model.phase != .unavailable { bottomControls }
            }
            statusLine
            // The capture shrinking into the thumbnail flies over the controls.
            DrishCameraFlightLayer(model: model)
        }
        .statusBarHidden(true)
        .confirmationDialog(discardTitle, isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if discardToGallery {
                    model.discardPending()
                    onGallery?()
                } else {
                    closeCamera()
                }
            }
            Button("Keep Shooting", role: .cancel) {}
        } message: {
            Text("They haven’t been sent.")
        }
        .modifier(DrishCameraHardwareShutter(enabled: model.phase == .live) { model.hardwareShutter() })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera")
        .onAppear {
            model.onCapture = { items in onCapture(items) }
            model.features = features
            model.allowsVideo = allowsVideo
            model.allowsDirector = allowsDirector && allowsVideo
            model.themePrimary = theme.primary
            model.flow = flow
            topInset = DrishCameraEnvironment.windowSafeInsets().top
            #if DEBUG
            model.debug = debug
            #endif
            model.appear()
        }
        .onDisappear { model.disappear() }
        .onChange(of: paused) { _, on in model.setPaused(on || galleryOpen || systemPickerOpen) }
        .onChange(of: galleryOpen) { _, open in model.setPaused(open || paused || systemPickerOpen) }
        .onChange(of: systemPickerOpen) { _, open in model.setPaused(open || paused || galleryOpen) }
        .sheet(isPresented: $systemPickerOpen) {
            DrishCameraSystemPicker(allowsVideo: allowsVideo) { items in
                systemPickerOpen = false
                guard !items.isEmpty else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { (onGalleryPick ?? onCapture)(items) }
            }
            .ignoresSafeArea()
        }
        .modifier(DrishCameraGalleryCover(isPresented: $galleryOpen, namespace: galleryNS, theme: theme,
                                         allowsVideo: allowsVideo,
                                         onPick: { items in (onGalleryPick ?? onCapture)(items) }))
    }

    private var discardTitle: String {
        let count = model.pendingSend.count
        let videos = model.pendingSend.filter { $0.type == "video" }.count
        let noun = videos == count ? (count == 1 ? "video" : "videos") : videos == 0 ? (count == 1 ? "photo" : "photos") : "captures"
        return "Discard \(count == 1 ? "this" : "\(count)") \(noun)?"
    }

    private func closeCamera() {
        model.discardPending()
        onCancel?()
    }

    // MARK: Feed

    @ViewBuilder
    private var feed: some View {
        if model.director != nil {
            // Director tiles handle their own taps (swap); no pinch / swipe here.
            DrishDirectorStage(controller: model.directorCtl, topInset: topInset)
                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                    model.swipe(value.translation.width)
                })
        } else {
            singleFeed
        }
    }

    private var singleFeed: some View {
        // The preview view is the saved shape (ratio): aspect-fill crops exactly
        // what the photo / video keeps (DrishCameraCrop.previewFrame).
        let rect = model.previewRect
        // Full screen (9:16, Slo-mo, Cinematic) stays flexible like before; only
        // the smaller frames get a fixed size (a fixed full-screen size pushed the
        // top bar under the Dynamic Island).
        let full = rect.size == model.screen
        let base = model.previewBase
        return ZStack {
            // The plain preview layer, always (no frame is drawn by the app), at
            // ONE fixed size: the whole stream, as wide as the screen. A ratio
            // change only scales it (a layer transform) and moves the clip around
            // it, so the live picture reframes under the spring with no re-layout
            // of the video layer, no still and no black.
            Group {
                if model.simulated {
                    DrishCameraSimFeedHost(model: model)
                } else {
                    DrishCameraPreview(model: model)
                }
            }
            .frame(width: base.width, height: base.height)
            .scaleEffect(model.previewScale)
            if model.frozen, let still = model.freezeView {
                // The last frame under a blur, in the preview's own frame (it used to
                // stretch to the whole screen over a 3:4 / 1:1 preview).
                DrishCameraFreeze(still: still)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .frame(width: full ? nil : max(1, rect.width), height: full ? nil : max(1, rect.height))
        .frame(maxWidth: full ? .infinity : nil, maxHeight: full ? .infinity : nil)
        .clipped()
        // Flip: the card turns over its vertical axis (the swap happens edge-on).
        .rotation3DEffect(.degrees(model.flipTurn), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
        .opacity(model.phase == .live || model.simulated || model.frozen ? 1 : 0.0001)
        .animation(.easeOut(duration: 0.25), value: model.phase == .live)
        .contentShape(Rectangle())
        // Double tap flips; one tap focuses + exposes there (Pro).
        .gesture(SpatialTapGesture(count: 2).onEnded { _ in model.flip() }
            .exclusively(before: SpatialTapGesture(count: 1).onEnded { value in
                model.focusTap(at: value.location, lock: false)
            }))
        // Touch and hold: AE/AF lock at that spot.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.5)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { value in
                if case .second(true, let drag?) = value, drag.translation.width.magnitude < 12,
                   drag.translation.height.magnitude < 12 {
                    model.focusTap(at: drag.location, lock: true)
                }
            })
        .gesture(MagnifyGesture()
            .onChanged { value in model.pinch(value.magnification) }
            .onEnded { _ in model.pinchEnded() })
        .simultaneousGesture(DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                model.swipe(value.translation.width)
            })
        .accessibilityLabel("Camera preview")
        .accessibilityHint("Double-tap to switch cameras")
        // Flexible outside, fixed inside: a full-screen (9:16) frame taller than
        // the safe area must never stretch the screen's ZStack (the top bar
        // slid under the Dynamic Island).
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Top bar

    /// Top row (iOS 26 Camera pattern): close + format pill on the left,
    /// flash + the ⋯ drawer (Pro controls) on the right. Recording: the timer.
    private var topBar: some View {
        let steady = model.phase == .live || model.frozen
        return ZStack {
            HStack(spacing: 8) {
                if onCancel != nil {
                    glassButton("xmark", label: "Close camera", id: "drish-camera-close", size: 38) {
                        if model.recordingNow { model.stopRecording() }
                        if model.pendingSend.isEmpty { closeCamera() } else { discardToGallery = false; confirmDiscard = true }
                    }
                }
                if steady, model.ratioApplies {
                    DrishRatioChip(ratio: model.effectiveRatio) { model.cycleRatio() }
                        .transition(.scale(scale: 0.7, anchor: .leading).combined(with: .opacity))
                }
                if steady, features.proPanel, let format = formatText {
                    Button { model.cycleFormat() } label: {
                        Text(format)
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11).frame(height: 30)
                            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Video format \(format). Tap to change")
                    .accessibilityIdentifier("drish-camera-format")
                }
                Spacer()
                if steady {
                    if features.basicsDrawer ? model.timer != .off : (!features.proPanel && model.mode == .photo) {
                        timerChip.transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                    if flashAvailable {
                        glassButton(model.flash.symbol, label: model.flash.label, id: "drish-camera-flash", size: 38,
                                    tint: model.flash == .on ? theme.onDark : .white) { model.cycleFlash() }
                    }
                    if model.director == .dual {
                        vlogOutputMenu.transition(.scale(scale: 0.7, anchor: .trailing).combined(with: .opacity))
                    }
                    if model.director == nil && features.basicsDrawer {
                        glassButton(model.moreOpen ? "chevron.up" : "ellipsis", label: model.moreOpen ? "Hide camera settings" : "Camera settings",
                                    id: "drish-camera-more", size: 38, tint: model.moreOpen ? theme.onDark : .white) {
                            model.tick()
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.74)) {
                                model.moreOpen.toggle()
                            }
                        }
                    }
                    if model.director == nil && features.proPanel {
                        glassButton("circle.grid.3x3.fill", label: model.pro.open ? "Hide camera controls" : "Camera controls",
                                    id: "drish-camera-pro", size: 38, tint: model.pro.open ? theme.onDark : .white) {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { model.pro.open.toggle() }
                        }
                    }
                }
            }
            .opacity(model.recordingNow ? 0 : 1)
            .allowsHitTesting(!model.recordingNow)
            // Director / Vlog: fixed in the middle, so nothing around them
            // moves when they switch on (no jitter).
            if steady && !model.directorLayouts.isEmpty {
                directorToggles
                    .opacity(model.recordingNow ? 0 : 1)
                    .allowsHitTesting(!model.recordingNow)
            }
            if model.recordingNow { recordingPill.transition(.scale(scale: 0.8).combined(with: .opacity)) }
            if model.recordingNow && model.torchAvailableNow {
                // Torch on / off without stopping the take.
                HStack {
                    Spacer()
                    glassButton(model.torchLive ? "flashlight.on.fill" : "flashlight.off.fill",
                                label: model.torchLive ? "Turn torch off" : "Turn torch on",
                                id: "drish-camera-torch", size: 38, tint: model.torchLive ? theme.onDark : .white) {
                        model.toggleTorchWhileRecording()
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: model.recordingNow)
        .animation(.spring(response: 0.36, dampingFraction: 0.72), value: model.ratioApplies)
        .animation(.spring(response: 0.3, dampingFraction: 0.72), value: model.timer)
    }

    /// Top-centre glass pill:
    /// DIRECTOR (rear lenses together) and VLOG (front + back) toggles, never
    /// both. Vlog's output menu sits on the right (where flash / Pro were), so
    /// this pill never changes size.
    private var directorToggles: some View {
        let layouts = model.directorLayouts
        return HStack(spacing: 2) {
            if layouts.contains(.triple) { directorToggle(.triple) }
            if layouts.contains(.dual) { directorToggle(.dual) }
        }
        .padding(3)
        .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: model.director)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera-director-toggles")
    }

    private func directorToggle(_ layout: DrishDirectorLayout) -> some View {
        let on = model.director == layout
        let blocked = model.directorBlocked[layout] != nil
        return Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) { model.toggleDirector(layout) }
        } label: {
            Image(systemName: layout.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(on ? Color.white : .white.opacity(blocked ? 0.35 : 1))
                .frame(width: 36, height: 32)
                .background { Capsule().fill(on ? theme.primary : Color.clear) }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(layout.title)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityHint(layout == .triple ? "Records the rear cameras together" : "Records the front and back cameras together")
        .accessibilityIdentifier(layout == .triple ? "drish-camera-director" : "drish-camera-vlog")
    }

    private var vlogOutputMenu: some View {
        Menu {
            Picker("Vlog output", selection: Binding(get: { model.vlogOutput },
                                                     set: { value in model.tick(); model.vlogOutput = value })) {
                ForEach(DrishVlogOutput.allCases, id: \.self) { output in
                    Label(output.title, systemImage: output.symbol).tag(output)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: model.vlogOutput.symbol).font(.system(size: 12, weight: .semibold))
                Text(model.vlogOutput.title).font(.system(size: 12, weight: .bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
            .contentShape(Capsule())
        }
        .accessibilityLabel("Vlog output, \(model.vlogOutput.title)")
        .accessibilityHint("Separate files, one merged file, or both")
        .accessibilityIdentifier("drish-camera-vlog-output")
    }

    /// "HD · 30" / "4K · 60" / "HD · 240": video modes only.
    private var formatText: String? {
        guard model.director == nil, model.mode == .video else { return nil }
        let quality: DrishVideoQuality = model.special == .slomo ? model.slomoQuality : model.pro.effectiveQuality
        let res = quality.height >= 2160 ? "4K" : "HD"
        let hdr = model.special == nil && model.pro.hdrActive ? " HDR" : ""
        return "\(res) · \(quality.fps)\(hdr)"
    }

    /// Tiny live readout in the status-bar row: ƒ (where it applies) and EV.
    private var statusLine: some View {
        let ev = model.pro.bias
        let fNumber: Float? = model.special == .cinematic ? model.cineAperture : nil
        return VStack {
            HStack(spacing: 10) {
                if let fNumber { Text("ƒ\(String(format: "%.1f", fNumber))") }
                Text("EV \(String(format: "%+.1f", ev))")
            }
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
            .padding(.leading, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: max(topInset - 8, 20))
            Spacer()
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
        .opacity(features.proPanel && model.phase == .live && model.director == nil && !model.recordingNow ? 1 : 0)
        .accessibilityHidden(true)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background { Capsule().fill(Color.black.opacity(0.35)).drishGlassCapsule(tint: .dark, edge: false) }
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityIdentifier("drish-camera-hint")
    }

    private var flashAvailable: Bool {
        guard model.director == nil, let config = model.config else { return false }
        if model.mode == .photo { return config.photoFlash || (features.screenFlash && config.front) }
        return config.torch
    }

    /// Grid, level, peaking and the focus mark, over the preview.
    @ViewBuilder
    private var aids: some View {
        let pro = model.pro
        let rect = model.previewRect
        if model.phase == .live {
            if features.proPanel && model.director == nil && pro.peaking && pro.manualFocus {
                DrishCameraPeaking(scope: model.scope).ignoresSafeArea()
            }
            if (features.proPanel && pro.grid) || (features.basicsDrawer && model.grid) {
                let full = rect.size == model.screen
                DrishCameraGrid()
                    .frame(width: full ? nil : rect.width, height: full ? nil : rect.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if features.proPanel && pro.level { DrishCameraLevel(accent: theme.primary) }
            if model.director == nil, let mark = pro.focusMark {
                // The mark is in preview coordinates; the preview sits in its ratio frame.
                DrishCameraFocusMark(point: CGPoint(x: mark.x + rect.minX, y: mark.y + rect.minY),
                                    locked: pro.locked, accent: theme.primary)
                    .id(pro.focusMarkID)
                    .ignoresSafeArea()
            }
        }
    }

    /// Histogram (left) and the AE/AF lock pill (centre) under the top bar.
    private var scopeRow: some View {
        let pro = model.pro
        return ZStack(alignment: .top) {
            HStack {
                if features.proPanel && pro.histogram && model.director == nil && model.phase == .live {
                    DrishCameraHistogram(scope: model.scope)
                }
                Spacer()
            }
            if pro.locked && model.director == nil {
                Button { model.unlockFocus() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 11, weight: .bold))
                        Text("AE/AF Lock").font(.system(size: 13, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(theme.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Unlocks focus and exposure")
                .accessibilityIdentifier("drish-camera-aeaf-lock")
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: pro.locked)
    }

    /// "PRO" glass pill: labelled so it is easy to find; theme fill when open.
    private var proButton: some View {
        Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                model.pro.open.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .semibold))
                Text("PRO").font(.system(size: 13, weight: .heavy)).kerning(0.6)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background {
                Capsule().fill(model.pro.open ? theme.primary : Color.black.opacity(0.2))
                    .drishGlassCapsule(tint: .dark, edge: false)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.pro.open ? "Hide pro controls" : "Pro controls")
        .accessibilityIdentifier("drish-camera-pro")
    }

    /// Floating pill in Director Mode: layout, quality, files per shot.
    private var directorBar: some View {
        let ctl = model.directorCtl
        return HStack(spacing: 10) {
            Image(systemName: (model.director ?? .triple).symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.onDark)
            VStack(alignment: .leading, spacing: 1) {
                Text((model.director ?? .triple).title)
                    .font(.system(size: 13, weight: .bold))
                Text(!ctl.live ? "Starting cameras…" : "\(ctl.roles.count) cameras · \(ctl.quality) · " + (model.mode == .video
                    ? "Tap to record" : "Tap for photo, hold for video"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
            if model.director == .dual {
                Button { ctl.toggleDualStyle() } label: {
                    Image(systemName: ctl.dualStyle.next.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background { Circle().fill(Color.white.opacity(0.12)) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Switch to \(ctl.dualStyle.next.title)")
                .accessibilityIdentifier("drish-director-style")
            }
        }
        .padding(.leading, 14).padding(.trailing, model.director == .dual ? 6 : 16).padding(.vertical, 6)
        .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
        .accessibilityIdentifier("drish-director-bar")
    }

    private var timerButton: some View {
        Button { model.cycleTimer() } label: {
            HStack(spacing: 4) {
                Image(systemName: "timer").font(.system(size: 18, weight: .semibold))
                if model.timer != .off {
                    Text("\(model.timer.rawValue)s").font(.system(size: 14, weight: .bold))
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .foregroundStyle(model.timer == .off ? Color.white : theme.onDark)
            .frame(minWidth: 44, minHeight: 44)
            .padding(.horizontal, model.timer == .off ? 0 : 8)
            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.timer)
        .accessibilityLabel(model.timer.label)
        .accessibilityIdentifier("drish-camera-timer")
    }

    /// Recorded time, "Paused", the last-10-seconds warning, the sound level
    /// (its own view: the meter never re-renders the screen).
    private var recordingPill: some View { DrishCameraRecordingPill(model: model) }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return "\(s / 60):" + (s % 60 < 10 ? "0" : "") + "\(s % 60)"
    }

    // MARK: Bottom

    /// Bottom stack over the viewfinder (iOS 26 Camera pattern): mode
    /// controls, zoom row, shutter, then thumbnail · mode carousel · flip.
    private var bottomControls: some View {
        let steady = model.phase == .live || model.frozen
        return VStack(spacing: 14) {
            if features.proPanel && model.pro.open && model.director == nil && !model.recordingNow && model.phase == .live {
                DrishCameraProPanel(model: model, accent: theme.primary)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if steady && !model.recordingNow {
                modeControls
            }
            ZStack {
                // Zoom and lens stops stay while recording (not under a held finger).
                if !model.zoomStops.isEmpty && steady && model.director != .triple
                    && !(model.recordingNow && model.holding && !model.locked) {
                    zoomPills.transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .frame(height: 40)
            if features.recentStrip {
                DrishCameraRecentStrip(accent: theme.primary, allowsVideo: allowsVideo,
                                      reload: model.recentReload,
                                      onSend: { items in model.sendPicked(items) },
                                      onAll: { openAllPhotos() })
                    .opacity(steady && !model.recordingNow && model.countdown == nil ? 1 : 0)
                    .allowsHitTesting(steady && !model.recordingNow && model.countdown == nil)
            }
            HStack(spacing: 0) {
                // Fixed slots (an empty one keeps its width): the shutter stays centred.
                ZStack { leftAccessory }.frame(width: 64, height: 64)
                Spacer(minLength: 0)
                shutter
                Spacer(minLength: 0)
                ZStack { rightAccessory }.frame(width: 64, height: 64)
            }
            .padding(.horizontal, 30)
            // Exactly three items (iOS 26 Camera): round thumbnail · compact
            // mode pill · round flip. Recording hides the pill and thumbnail.
            HStack(spacing: 0) {
                leftSlot.frame(width: 64, height: 64)
                Spacer(minLength: 8)
                modeSwitcher
                    .opacity(model.recordingNow ? 0 : 1)
                    .allowsHitTesting(!model.recordingNow)
                Spacer(minLength: 8)
                flipButton.frame(width: 64, height: 64)
            }
            .padding(.horizontal, 18)
        }
        .padding(.bottom, 4)
        .overlay(alignment: .topTrailing) {
            if model.zoomHint {
                zoomHint
                    .offset(y: -96)
                    .padding(.trailing, 20)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.78), value: model.recordingNow)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: model.zoomHint)
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: model.carousel)
        .onChange(of: model.recordingNow) { _, on in
            guard on else { return }
            model.moreOpen = false
        }
    }

    /// Left of the shutter: Pause / Resume once the take runs hands-free.
    @ViewBuilder
    private var leftAccessory: some View {
        if model.canPause && (model.locked || model.mode == .video) {
            glassButton(model.recordPaused ? "record.circle" : "pause.fill",
                        label: model.recordPaused ? "Resume recording" : "Pause recording",
                        id: "drish-camera-pause", size: 52, tint: model.recordPaused ? red : .white) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.65)) { model.togglePause() }
            }
            .transition(.scale(scale: 0.5).combined(with: .opacity))
        }
    }

    /// Right of the shutter: a still while recording.
    @ViewBuilder
    private var rightAccessory: some View {
        if model.recording && model.director == nil && (model.locked || model.mode == .video) {
            glassButton("camera.fill", label: "Take a photo while recording", id: "drish-camera-snapshot", size: 52) {
                model.snapshotWhileRecording()
            }
            .overlay(alignment: .topTrailing) {
                if model.snapshotCount > 0 {
                    Text("\(model.snapshotCount)")
                        .font(.system(size: 11, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(theme.primary, in: Capsule())
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .transition(.scale(scale: 0.5).combined(with: .opacity))
        }
    }

    /// Per-mode controls just above the zoom row (Director, Cinematic, Slo-mo).
    @ViewBuilder
    private var modeControls: some View {
        if model.director != nil {
            directorBar.transition(.opacity.combined(with: .scale(scale: 0.9)))
        } else if model.special == .cinematic, let f = model.cineAperture {
            modeChip("ƒ\(String(format: "%.1f", f)) · Tap to focus", symbol: "camera.aperture")
        } else if model.special == .slomo, model.specialCaps.slomo.count > 1 {
            Button { model.toggleSlomoRate() } label: {
                modeChip("\(model.slomoQuality.fps) fps", symbol: "tortoise")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Slo-mo \(model.slomoQuality.fps) frames per second. Tap to change")
        }
    }

    private func modeChip(_ text: String, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12).frame(height: 30)
        .background { Capsule().fill(Color.black.opacity(0.25)).drishGlassCapsule(tint: .dark, edge: false) }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }

    /// Zoom stops (its own view: a pinch never re-renders the screen).
    private var zoomPills: some View { DrishCameraZoomRow(model: model, accent: theme.onDark) }

    static func zoomText(_ value: CGFloat) -> String {
        let tenths = Int((value * 10).rounded())
        if tenths % 10 == 0 { return "\(tenths / 10)" }
        return tenths < 10 ? ".\(tenths)" : "\(tenths / 10).\(tenths % 10)"
    }

    private var zoomHint: some View { DrishCameraZoomHint(model: model, accent: theme.primary) }

    /// Mode pill (its own view with its own drag state).
    private var modeSwitcher: some View { DrishCameraModeSwitcher(model: model) }

    /// Thumbnail + count badge + Send pill, or the lock target while holding.
    private var leftSlot: some View {
        DrishCameraLeftSlot(model: model, accent: theme.primary,
                           sendLabel: allowsVideo ? features.sendLabel : "Use",
                           showsThumbnail: builtInGallery || onGallery != nil || features.recentStrip,
                           galleryNS: galleryNS) {
            if builtInGallery { galleryOpen = true } else { openAllPhotos() }
        }
    }

    /// The full picker: the host's (`onGallery`) or the system one.
    private func openAllPhotos() {
        guard let onGallery else { systemPickerOpen = true; return }
        // The host's grid replaces the camera: captures not sent yet would be lost.
        if model.pendingSend.isEmpty { onGallery() } else { discardToGallery = true; confirmDiscard = true }
    }

    /// Timer off / 3 s / 10 s in the top row (chat camera; `.pro` has it in the Pro panel).
    private var timerChip: some View {
        Button { model.cycleTimer() } label: {
            HStack(spacing: 3) {
                Image(systemName: "timer").font(.system(size: 15, weight: .semibold))
                if model.timer != .off {
                    Text("\(model.timer.rawValue)s").font(.system(size: 13, weight: .bold).monospacedDigit())
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .foregroundStyle(model.timer == .off ? Color.white : theme.onDark)
            .frame(minWidth: 38, minHeight: 38)
            .padding(.horizontal, model.timer == .off ? 0 : 8)
            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: model.timer)
        .accessibilityLabel(model.timer.label)
        .accessibilityIdentifier("drish-camera-timer")
    }

    private var flipButton: some View {
        // Only the glyph spins (a spinning glass disc smeared a big dark halo).
        glassButton("arrow.triangle.2.circlepath", label: "Switch camera", id: "drish-camera-flip", size: 52,
                    spin: model.front ? 180 : 0) { model.flip() }
            .opacity(model.recordingNow && !model.writerRecording ? 0.35 : 1)
            .disabled((model.recordingNow && !model.writerRecording) || model.phase != .live)
    }

    // MARK: Shutter

    private var shutter: some View { DrishCameraShutter(model: model) }

    // MARK: Pieces

    /// Dark Liquid Glass circle: glass in the BACKGROUND, never on the label
    /// (iOS 26's glass swallows the tap otherwise).
    private func glassButton(_ symbol: String, label: String, id: String, size: CGFloat = 44,
                             tint: Color = .white, spin: Double = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size > 44 ? 20 : size < 42 ? 15 : 18, weight: .semibold))
                .foregroundStyle(tint)
                .rotationEffect(.degrees(model.glyphTurn + spin))
                .animation(.spring(response: 0.42, dampingFraction: 0.72), value: spin)
                .frame(width: size, height: size)
                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private var deniedCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
            Text("Camera Access Needed").font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
            Text("Allow camera access for \(DrishCameraEnvironment.appName) in Settings to take photos and videos.")
                .font(.system(size: 15))
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
            Button { DrishCameraEnvironment.openSettings() } label: {
                Text("Open Settings")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22).frame(height: 46)
                    .background(theme.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("drish-camera-open-settings")
        }
        .padding(.horizontal, 36)
    }

    private func messageCard(_ text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill").font(.system(size: 30, weight: .semibold)).foregroundStyle(.white.opacity(0.8))
            Text(text).font(.system(size: 16, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 36)
    }
}

/// Logs when the main thread stops answering for 2 s while the camera is up,
/// with the last camera step (so a device freeze names its place).
final class DrishMainWatchdog: @unchecked Sendable {
    static let shared = DrishMainWatchdog()
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var lastPing = CFAbsoluteTimeGetCurrent()
    private var reported = false
    private var step = "idle"
    var crumb: String {
        get { lock.lock(); defer { lock.unlock() }; return step }
        set { lock.lock(); step = newValue; lock.unlock() }
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        lastPing = CFAbsoluteTimeGetCurrent()
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        source.schedule(deadline: .now() + 0.5, repeating: 0.5)
        source.setEventHandler { [weak self] in self?.tick() }
        source.resume()
        timer = source
    }

    func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        lock.unlock()
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let gap = now - lastPing
        let shouldReport = gap >= 2 && !reported
        if shouldReport { reported = true }
        let where_ = step
        lock.unlock()
        if shouldReport {
            DrishCameraLog.note("[Watchdog] main thread blocked ≥ \(String(format: "%.1f", gap)) s, last step: \(where_)", sync: true)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.reported && CFAbsoluteTimeGetCurrent() - self.lastPing >= 2 {
                DrishCameraLog.note("[Watchdog] main thread back after \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - self.lastPing)) s")
            }
            self.lastPing = CFAbsoluteTimeGetCurrent()
            self.reported = false
            self.lock.unlock()
        }
    }
}

/// Home's edge swipe warms the back camera while the finger is still moving,
/// so the page opens on a live preview. The next DrishCameraModel takes the
/// worker (even mid-configure: its serial queue orders the hand-off); an
/// untaken one stops after 5 s or when the swipe springs back.
public final class DrishCameraPrewarm: @unchecked Sendable {
    public static let shared = DrishCameraPrewarm()
    private let lock = NSLock()
    private var worker: DrishCameraWorker?
    /// Main thread only: the preview view wired to `worker`'s idle session.
    private var view: DrishCameraPreview.PreviewView?
    private var generation = 0

    @MainActor
    public func warm() { make(running: true, keep: 5) }

    /// A screen that can open the camera is up (the chat's attach sheet): the
    /// session object, preview view, inputs, format and outputs are built off
    /// main, but the camera does NOT run (no green dot) until a camera opens;
    /// it then only calls startRunning.
    @MainActor
    public func prepare() { make(running: false, keep: 20) }

    @MainActor
    private func make(running: Bool, keep: Double) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        lock.lock()
        guard worker == nil else { lock.unlock(); return }
        generation += 1
        let ticket = generation
        lock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            let made = DrishCameraWorker()   // the session's XPC setup stays off main
            DispatchQueue.main.async {
                // Attach the preview while the session is still idle, THEN configure.
                // A camera that opened meanwhile bumped the ticket: this one is dropped
                // before it touches the device (never two sessions setting formats).
                let view = MainActor.assumeIsolated { DrishCameraPreview.makeView(session: made.session) }
                guard self.claim(made, ticket: ticket) else { return }
                MainActor.assumeIsolated { self.view = view }
                made.queue.async {
                    let started = CFAbsoluteTimeGetCurrent()
                    guard made.configure(front: false) != nil else { return }
                    if running { made.startRunning() }
                    DrishCameraLog.note("[Perf] prewarm \(running ? "running" : "prepared") \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + keep) { self.expire(ticket) }
            }
        }
    }

    private func claim(_ made: DrishCameraWorker, ticket: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == ticket, worker == nil else { return false }
        worker = made
        return true
    }

    @MainActor
    func take() -> (worker: DrishCameraWorker, view: DrishCameraPreview.PreviewView)? {
        lock.lock()
        let taken = worker
        worker = nil
        generation += 1
        lock.unlock()
        let shown = view
        view = nil
        guard let taken, let shown else { return nil }
        return (taken, shown)
    }

    @MainActor
    public func cool() {
        guard let idle = take() else { return }
        let worker = idle.worker
        worker.queue.async { worker.stopRunning() }
    }

    private func expire(_ ticket: Int) {
        lock.lock()
        guard generation == ticket, let idle = worker else { lock.unlock(); return }
        worker = nil
        lock.unlock()
        idle.queue.async { idle.stopRunning() }
    }
}

/// The last preview frame under a dark blur, held while sessions switch.
struct DrishCameraFreeze: UIViewRepresentable {
    let still: UIView

    func makeUIView(context: Context) -> UIView {
        let host = DrishCameraFreezeHost(still: still)
        host.backgroundColor = .black
        host.clipsToBounds = true
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        blur.frame = host.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(blur)
        return host
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// Holds the still at its own aspect, scaled to FILL the frame (centre crop).
/// It used to stretch with the frame: PHOTO 3:4 → VIDEO 9:16 animated the
/// preview frame and the blurred still went tall and thin under it.
final class DrishCameraFreezeHost: UIView {
    private let still: UIView
    private let size: CGSize

    init(still: UIView) {
        self.still = still
        size = still.bounds.size
        super.init(frame: .zero)
        still.autoresizingMask = []
        addSubview(still)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            still.transform = .identity
            still.frame = bounds
            return
        }
        let scale = max(bounds.width / size.width, bounds.height / size.height)
        still.transform = .identity
        still.bounds = CGRect(origin: .zero, size: size)
        still.center = CGPoint(x: bounds.midX, y: bounds.midY)
        still.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
}

/// Volume buttons and Camera Control press the shutter (iOS 18+).
struct DrishCameraHardwareShutter: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onCameraCaptureEvent(isEnabled: enabled) { event in
                if event.phase == .ended { action() }
            }
        } else {
            content
        }
    }
}

// MARK: - Simulator stand-in feed

/// The Simulator has no camera: a drawn scene stands in (solid shapes, no
/// gradients) so the screen and the capture → send preview flow can be
/// checked there. Never used on a device.
struct DrishCameraSimFeed: View {
    var front: Bool
    var zoom: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Color(red: 0.23, green: 0.25, blue: 0.28)
                Rectangle().fill(Color(red: 0.2, green: 0.21, blue: 0.24))
                    .frame(width: w * 0.36).position(x: w * 0.18, y: h / 2)
                RoundedRectangle(cornerRadius: 6).fill(Color(red: 0.36, green: 0.39, blue: 0.44))
                    .frame(width: w * 0.26, height: h * 0.2).position(x: w * 0.76, y: h * 0.3)
                Ellipse().fill(front ? Color(red: 0.24, green: 0.42, blue: 0.4) : Color(red: 0.37, green: 0.17, blue: 0.22))
                    .frame(width: w * 0.95, height: h * 0.5).position(x: w / 2, y: h * 1.02)
                Circle().fill(Color(red: 0.12, green: 0.1, blue: 0.1))
                    .frame(width: w * 0.44).position(x: w / 2, y: h * 0.535)
                Circle().fill(Color(red: 0.78, green: 0.58, blue: 0.43))
                    .frame(width: w * 0.4).position(x: w / 2, y: h * 0.565)
            }
            .scaleEffect(max(1, zoom))
            .frame(width: w, height: h)
            .clipped()
        }
    }

    @MainActor
    static func renderPhoto(front: Bool) -> URL? {
        let renderer = ImageRenderer(content: DrishCameraSimFeed(front: front).frame(width: 1080, height: 1920))
        renderer.scale = 1
        guard let image = renderer.uiImage, let data = image.jpegData(compressionQuality: 0.92) else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-\(UUID().uuidString).jpg")
        return (try? data.write(to: file, options: .atomic)) != nil ? file : nil
    }

    /// The bundled splash clip stands in for a recorded video.
    static func sampleClip() -> URL? {
        guard let clip = DrishCameraEnvironment.simulatorClip else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("drish-camera-\(UUID().uuidString).mp4")
        return (try? FileManager.default.copyItem(at: clip, to: file)) != nil ? file : nil
    }
}

#endif
