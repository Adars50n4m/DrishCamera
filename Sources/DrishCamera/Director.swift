#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI
import UIKit
import os

// ─────────────────────────────────────────────────────────────────────────────
// Director Mode: several cameras at once.
//
// - DIRECTOR MODE: Ultra Wide + Wide + Telephoto together when the device
//   lists that trio in `supportedMultiCamDeviceSets`, else its best rear pair.
// - VLOG MODE: front + back, picture-in-picture or split.
// - Tap a small tile to make it the main view (UIKit spring, no SwiftUI
//   re-render per frame).
// - PHOTO and VIDEO alike save ONE FILE PER CAMERA, all sharing one capture
//   group id: EXIF UserComment / QuickTime comment `<app> Director <id> <lens>`,
//   saved together into the `DrishCameraEnvironment.directorAlbum` album and recorded in a local
//   index so the gallery shows them as one stacked item.
//
// Engine: AVCaptureMultiCamSession on its own serial queue (never main, never
// under an app lock). Formats must report `isMultiCamSupported`; the session
// takes the HIGHEST tier whose `hardwareCost` is ≤ 1.0 (1080p30 everywhere,
// then a 720p30 helper camera, then all 720p30 / 24 / 20). Hardware cost is the
// real cap: multi-cam formats top out at 1080p30 on iPhone. System pressure
// cost over 1.0 only means the set warms up over minutes: `.serious` drops to
// 24 fps; `.critical` or a critical thermal state leaves Director Mode.
// Files: HEVC at ~18 Mbps per 1080p camera, stereo AAC where the mic can. The Simulator has no
// multi-cam: Director Mode is hidden there (DEBUG can fake it for screenshots
// with DRISH_DEBUG_CAMERA=director).
//
// Mirroring: the front tile's PREVIEW is mirrored; saved front photos and
// videos are not. Back cameras are never mirrored.
// ─────────────────────────────────────────────────────────────────────────────

private let directorLog = Logger(subsystem: DrishCameraEnvironment.logSubsystem, category: "DrishDirector")

// MARK: - Diagnostic log

/// Everything goes to the unified log (Console.app). With
/// `DrishCameraEnvironment.logsToFile` it is also kept in
/// Documents/drish-camera.log, for pulling timings off a phone.
enum DrishCameraLog {
    private static let queue = DispatchQueue(label: "drish.camera.log", qos: .utility)

    /// `sync`: written before returning (lines that must survive a crash right after).
    static func note(_ message: String, sync: Bool = false) {
        directorLog.info("\(message, privacy: .public)")
        let date = Date()
        guard DrishCameraEnvironment.logsToFile else { return }
        if sync { queue.sync { write(message, date) } } else { queue.async { write(message, date) } }
    }

    private static func write(_ message: String, _ date: Date) {
        do {
            let stamp = ISO8601DateFormatter().string(from: date)
            guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let data = "\(stamp) \(message)\n".data(using: .utf8) else { return }
            let url = docs.appendingPathComponent("drish-camera.log")
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > 256_000 {
                try? FileManager.default.removeItem(at: url)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}

// MARK: - Kinds

enum DrishDirectorLayout: String, Equatable, Sendable {
    case triple, dual
    var title: String { self == .triple ? "Director Mode" : "Vlog Mode" }
    var symbol: String { self == .triple ? "camera.aperture" : "person.2.crop.square.stack" }
}

enum DrishDirectorDualStyle: String, Equatable, Sendable {
    case pip, split
    var next: DrishDirectorDualStyle { self == .pip ? .split : .pip }
    var title: String { self == .pip ? "Picture in Picture" : "Split" }
    var symbol: String { self == .pip ? "pip" : "rectangle.split.1x2" }
}

enum DrishDirectorRole: String, Equatable, Hashable, Sendable {
    case wide, ultraWide, tele, front
    var tag: String { self == .ultraWide ? "ultrawide" : rawValue }
    var isFront: Bool { self == .front }
}

// MARK: - What this device can do

struct DrishDirectorSupport: Sendable {
    var triple = false
    var dual = false
    /// Director Mode's rear cameras, main first: the trio, else the best pair.
    var backRoles: [DrishDirectorRole] = []
    /// Telephoto zoom shown on its tile (5 on a 16 Pro, 3 on older Pros).
    var teleFactor: CGFloat = 3
    var sets: [String] = []
    var any: Bool { triple || dual }

    nonisolated(unsafe) private static var cached: DrishDirectorSupport?
    private static let lock = NSLock()

    /// AVFoundation discovery: call off the main thread the first time.
    static func current() -> DrishDirectorSupport {
        lock.lock()
        if let cached { lock.unlock(); return cached }
        lock.unlock()
        let built = detect()
        lock.lock()
        cached = built
        lock.unlock()
        return built
    }

    /// One log line: every supported device set.
    static func logOnLaunch() {
        DispatchQueue.global(qos: .utility).async {
            let s = current()
            DrishCameraLog.note("[Director] multicam=\(AVCaptureMultiCamSession.isMultiCamSupported) triple=\(s.triple) dual=\(s.dual) tele=\(s.teleFactor) sets=[\(s.sets.joined(separator: ", "))] thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
        }
    }

    private static func detect() -> DrishDirectorSupport {
        var support = DrishDirectorSupport()
        #if targetEnvironment(simulator)
        return support
        #else
        guard AVCaptureMultiCamSession.isMultiCamSupported else { return support }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        let trio: Set<AVCaptureDevice.DeviceType> = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        var pairs = Set<String>()
        for set in discovery.supportedMultiCamDeviceSets {
            support.sets.append(set.map(name).sorted().joined(separator: "+"))
            let back = Set(set.filter { $0.position == .back }.map(\.deviceType))
            if back.isSuperset(of: trio) { support.triple = true }
            if back.isSuperset(of: [.builtInWideAngleCamera, .builtInUltraWideCamera]) { pairs.insert("uw") }
            if back.isSuperset(of: [.builtInWideAngleCamera, .builtInTelephotoCamera]) { pairs.insert("tele") }
            if back.contains(.builtInWideAngleCamera),
               set.contains(where: { $0.position == .front && $0.deviceType == .builtInWideAngleCamera }) {
                support.dual = true
            }
        }
        support.backRoles = support.triple ? [.wide, .ultraWide, .tele]
            : pairs.contains("uw") ? [.wide, .ultraWide] : pairs.contains("tele") ? [.wide, .tele] : []
        if !support.backRoles.isEmpty { support.triple = true }   // Director Mode is offered
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back),
           let first = triple.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue,
           let last = triple.virtualDeviceSwitchOverVideoZoomFactors.last?.doubleValue, first > 0 {
            support.teleFactor = CGFloat((last / first).rounded())
        }
        return support
        #endif
    }

    private static func name(_ device: AVCaptureDevice) -> String {
        let side = device.position == .front ? "F" : "B"
        switch device.deviceType {
        case .builtInUltraWideCamera: return side + "-ultrawide"
        case .builtInTelephotoCamera: return side + "-tele"
        case .builtInWideAngleCamera: return side + "-wide"
        default: return side + "-" + device.deviceType.rawValue
        }
    }
}

// MARK: - Session worker (session queue only)

/// Why a Director layout couldn't start (plain-English reasons for the toast
/// and the greyed-out menu item).
enum DrishDirectorFailure: String, Sendable {
    case lens, hardware, outputs

    func reason(_ layout: DrishDirectorLayout) -> String {
        switch (self, layout) {
        case (.lens, .triple):
            return "Director Mode needs the rear cameras together, and one of them isn’t available right now."
        case (.lens, .dual):
            return "Vlog Mode needs the front and back cameras, and one of them isn’t available right now."
        case (.hardware, .triple):
            return "Director Mode needs the rear cameras together, which this iPhone can’t run at the same time."
        case (.hardware, .dual):
            return "Vlog Mode needs the front and back cameras together, which this iPhone can’t run at the same time."
        case (.outputs, _):
            return "This iPhone can’t save from all of these cameras at once."
        }
    }
}

/// Owns the AVCaptureMultiCamSession. Every method runs on `queue`.
final class DrishDirectorWorker: NSObject, @unchecked Sendable {
    let queue = DispatchQueue(label: "drish.director.session", qos: .userInitiated)
    let session = AVCaptureMultiCamSession()

    final class Cam {
        let role: DrishDirectorRole
        let device: AVCaptureDevice
        let input: AVCaptureDeviceInput
        let port: AVCaptureInput.Port
        /// Frames for this camera's own writer (measured: 3 movie
        /// file outputs gave "Cannot Record" on 2 of 3; data outputs + writers
        /// are the multi-cam path Apple's samples use).
        let video = AVCaptureVideoDataOutput()
        let photo = AVCapturePhotoOutput()
        var hasMovie = false
        var hasPhoto = false
        init(role: DrishDirectorRole, device: AVCaptureDevice, input: AVCaptureDeviceInput, port: AVCaptureInput.Port) {
            self.role = role; self.device = device; self.input = input; self.port = port
        }
    }

    struct Built: Sendable {
        let roles: [DrishDirectorRole]
        let quality: String
        let deviceIDs: [DrishDirectorRole: String]
    }

    private(set) var cams: [Cam] = []
    private var audioInput: AVCaptureDeviceInput?
    private var audioConnections: [AVCaptureConnection] = []
    private var savedAudio: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var pressureObservations: [NSKeyValueObservation] = []
    private var reducedForPressure = false
    /// Called on the session queue when system pressure changes.
    var onPressure: (@Sendable (AVCaptureDevice.SystemPressureState.Level) -> Void)?

    private var writers: [DrishDirectorRole: DrishCameraWriter] = [:]
    private var audioOutput: AVCaptureAudioDataOutput?
    private var recordStarted: (@Sendable () -> Void)?
    private var recordFinished: (@Sendable ([DrishDirectorRole: URL], [DrishDirectorRole: Double]) -> Void)?
    private var processors: [Int64: DrishDirectorPhotoProcessor] = [:]

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    static func device(for role: DrishDirectorRole) -> AVCaptureDevice? {
        switch role {
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .tele: return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    /// Builds the session for these cameras (main first) and their preview
    /// layers; `.failure` says why the device can't run this set right now.
    func configure(roles: [DrishDirectorRole], layers: [DrishDirectorRole: AVCaptureVideoPreviewLayer]) -> Result<Built, DrishDirectorError> {
        teardown()
        session.beginConfiguration()
        var built: [Cam] = []
        for role in roles {
            guard let device = Self.device(for: role),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                DrishCameraLog.note("[Director] no input for \(role.tag)")
                break
            }
            session.addInputWithNoConnections(input)
            guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType,
                                         sourceDevicePosition: device.position).first else { break }
            let cam = Cam(role: role, device: device, input: input, port: port)
            cam.video.alwaysDiscardsLateVideoFrames = true
            cam.video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            if session.canAddOutput(cam.video) {
                session.addOutputWithNoConnections(cam.video)
                let connection = AVCaptureConnection(inputPorts: [port], output: cam.video)
                if session.canAddConnection(connection) {
                    session.addConnection(connection)
                    Self.mirror(connection, false)
                    cam.hasMovie = true
                } else {
                    session.removeOutput(cam.video)
                }
            }
            if session.canAddOutput(cam.photo) {
                session.addOutputWithNoConnections(cam.photo)
                let connection = AVCaptureConnection(inputPorts: [port], output: cam.photo)
                if session.canAddConnection(connection) {
                    session.addConnection(connection)
                    Self.mirror(connection, false)
                    cam.hasPhoto = true
                    // The zero-shutter-lag ring buffer per camera is a big
                    // share of the multi-cam pressure cost: off here.
                    if cam.photo.isZeroShutterLagSupported { cam.photo.isZeroShutterLagEnabled = false }
                } else {
                    session.removeOutput(cam.photo)
                }
            }
            if let layer = layers[role] {
                let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
                if session.canAddConnection(connection) {
                    session.addConnection(connection)
                    // Only the front PREVIEW reads like a mirror.
                    Self.mirror(connection, role.isFront)
                }
            }
            if !cam.hasMovie || !cam.hasPhoto {
                DrishCameraLog.note("[Director] \(role.tag) movie=\(cam.hasMovie) photo=\(cam.hasPhoto)")
            }
            built.append(cam)
        }
        session.commitConfiguration()
        guard built.count == roles.count else {
            teardown()
            return .failure(DrishDirectorError(.lens))
        }
        guard built.allSatisfy({ $0.hasMovie || $0.hasPhoto }) else {
            teardown()
            return .failure(DrishDirectorError(.outputs))
        }
        cams = built
        guard let quality = pickFormats() else {
            DrishCameraLog.note("[Director] no format tier fits roles=\(roles.map(\.tag)) hw=\(session.hardwareCost)")
            teardown()
            return .failure(DrishDirectorError(.hardware))
        }
        for cam in cams {
            if cam.hasPhoto {
                if let dims = cam.device.activeFormat.supportedMaxPhotoDimensions
                    .max(by: { Self.area($0) < Self.area($1) }) {
                    cam.photo.maxPhotoDimensions = dims
                }
                // Two cameras (Vlog / a rear pair): full Photonic Engine quality;
                // the trio stays .balanced (memory + pressure).
                cam.photo.maxPhotoQualityPrioritization = cams.count <= 2 ? .quality : .balanced
            }
            if (try? cam.device.lockForConfiguration()) != nil {
                if cam.device.isFocusModeSupported(.continuousAutoFocus) { cam.device.focusMode = .continuousAutoFocus }
                if cam.device.isExposureModeSupported(.continuousAutoExposure) { cam.device.exposureMode = .continuousAutoExposure }
                cam.device.unlockForConfiguration()
            }
            pressureObservations.append(cam.device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
                let level = device.systemPressureState.level
                guard let self else { return }
                self.queue.async { self.pressureChanged(level) }
            })
        }
        // Orientation and stabilisation are set now too: changed at record start
        // they rebuilt the running pipeline (a dark moment and seconds of delay).
        session.beginConfiguration()
        for cam in cams { prepareVideo(cam, angle: 90, stabilization: .auto) }
        session.commitConfiguration()
        // The mic is attached now (not at record start): no session change then.
        if AVAudioApplication.shared.recordPermission == .granted, let main = cams.first {
            attachAudio(front: main.role.isFront)
        }
        DrishCameraLog.note("[Director] live roles=\(roles.map(\.tag)) quality=\(quality) hw=\(String(format: "%.2f", session.hardwareCost)) pressure=\(String(format: "%.2f", session.systemPressureCost))")
        var ids: [DrishDirectorRole: String] = [:]
        for cam in cams { ids[cam.role] = cam.device.uniqueID }
        return .success(Built(roles: roles, quality: quality, deviceIDs: ids))
    }

    /// The recorder connection's orientation and stabilisation; only real
    /// changes are written (each one costs a pipeline rebuild).
    private func prepareVideo(_ cam: Cam, angle: CGFloat, stabilization: AVCaptureVideoStabilizationMode) {
        guard let connection = cam.video.connection(with: .video) else { return }
        if connection.videoRotationAngle != angle { orient(connection, angle: angle) }
        if connection.isVideoStabilizationSupported, connection.preferredVideoStabilizationMode != stabilization {
            connection.preferredVideoStabilizationMode = stabilization
        }
    }

    private static func mirror(_ connection: AVCaptureConnection, _ on: Bool) {
        guard connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = on
    }

    private static func area(_ d: CMVideoDimensions) -> Int { Int(d.width) * Int(d.height) }

    /// Tries quality tiers, best first, and keeps the FIRST whose hardware
    /// cost fits (≤ 1.0; over it the set can't run at all). System pressure
    /// cost over 1.0 only means it warms up over minutes (quality
    /// comes first), so
    /// the pressure observer slows it to 24 fps / leaves when it gets warm.
    private func pickFormats() -> String? {
        let tiers: [(main: Int32, other: Int32, fps: Int32)] = [(1080, 1080, 30), (1080, 720, 30), (720, 720, 30),
                                                                (720, 720, 24), (720, 720, 20)]
        func apply(_ tier: (main: Int32, other: Int32, fps: Int32)) -> Bool {
            var fits = true
            session.beginConfiguration()
            for (index, cam) in cams.enumerated() {
                let height = index == 0 ? tier.main : tier.other
                guard let format = Self.format(cam.device, height: height, fps: tier.fps),
                      (try? cam.device.lockForConfiguration()) != nil else { fits = false; break }
                cam.device.activeFormat = format
                cam.device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: tier.fps)
                cam.device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: tier.fps)
                cam.device.unlockForConfiguration()
            }
            session.commitConfiguration()
            return fits
        }
        func label(_ tier: (main: Int32, other: Int32, fps: Int32)) -> String {
            tier.main == tier.other ? "\(tier.main)p\(tier.fps)" : "\(tier.main)p+\(tier.other)p \(tier.fps)"
        }
        for (index, tier) in tiers.enumerated() {
            let fits = apply(tier)
            let hardware = session.hardwareCost, pressure = session.systemPressureCost
            DrishCameraLog.note("[Director] tier \(tier.main)/\(tier.other)p\(tier.fps) fits=\(fits) hw=\(String(format: "%.2f", hardware)) pressure=\(String(format: "%.2f", pressure))")
            guard fits && hardware <= 1.0 else { continue }
            if pressure > 1.0 {
                DrishCameraLog.note("[Director] running over pressure budget at \(label(tier)) pressure=\(String(format: "%.2f", pressure)) (tier \(index))")
            }
            return label(tier)
        }
        return nil
    }

    /// A multi-cam 16:9 8-bit format at this height that runs at `fps`;
    /// binned formats first (far cheaper), then stills up to ~12 MP.
    private static func format(_ device: AVCaptureDevice, height: Int32, fps: Int32) -> AVCaptureDevice.Format? {
        let eightBit: Set<FourCharCode> = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                           kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let candidates = device.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format.isMultiCamSupported
                && dims.height == height && dims.width == height * 16 / 9
                && eightBit.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
        }
        func score(_ format: AVCaptureDevice.Format) -> (Int, Int) {
            let photo = format.supportedMaxPhotoDimensions.map(area).max() ?? 0
            return (format.isVideoBinned ? 1 : 0, photo <= 12_500_000 ? photo : -photo)
        }
        return candidates.max { score($0) < score($1) }
    }

    private func pressureChanged(_ level: AVCaptureDevice.SystemPressureState.Level) {
        DrishCameraLog.note("[Director] system pressure \(level.rawValue)")
        if (level == .serious || level == .critical) && !reducedForPressure {
            reducedForPressure = true
            for cam in cams where (try? cam.device.lockForConfiguration()) != nil {
                let fps: Int32 = 24
                if cam.device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 24 }) {
                    cam.device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
                    cam.device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: fps)
                }
                cam.device.unlockForConfiguration()
            }
        }
        onPressure?(level)
    }

    func startRunning() { if !session.isRunning { session.startRunning() } }

    func stopRunning() {
        stopRecording()
        detachAudio()
        if session.isRunning { session.stopRunning() }
        teardown()
    }

    private func teardown() {
        pressureObservations.removeAll()
        reducedForPressure = false
        guard !session.inputs.isEmpty || !session.outputs.isEmpty else { cams = []; return }
        session.beginConfiguration()
        for connection in session.connections { session.removeConnection(connection) }
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        cams = []
        audioInput = nil
        audioOutput = nil
        audioConnections = []
    }

    private func orient(_ connection: AVCaptureConnection?, angle: CGFloat) {
        guard let connection else { return }
        if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        Self.mirror(connection, false)   // saved files are never mirrored
    }

    // MARK: Photos

    func capturePhotos(groupID: String, angles: [DrishDirectorRole: CGFloat], heif: Bool,
                       done: @escaping @Sendable ([DrishDirectorRole: URL]) -> Void) {
        // Only outputs whose connection is live (a pressure-throttled camera
        // can be inactive; capturing on it throws inside AVFoundation).
        let shooting = cams.filter { cam in
            guard cam.hasPhoto, let connection = cam.photo.connection(with: .video) else { return false }
            return connection.isActive && connection.isEnabled
        }
        guard session.isRunning, !shooting.isEmpty else { done([:]); return }
        let group = DispatchGroup()
        let results = DrishDirectorResults()
        for cam in shooting {
            orient(cam.photo.connection(with: .video), angle: angles[cam.role] ?? 90)
            let useHEIF = heif && cam.photo.availablePhotoCodecTypes.contains(.hevc)
            let jpeg = !useHEIF && cam.photo.availablePhotoCodecTypes.contains(.jpeg)
            let settings = useHEIF ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : jpeg ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]) : AVCapturePhotoSettings()
            // Every value must be one this output accepts right now (or
            // capturePhotoWithSettings throws in Director Mode).
            let dims = cam.photo.maxPhotoDimensions
            if dims.width > 0, cam.device.activeFormat.supportedMaxPhotoDimensions.contains(where: {
                $0.width == dims.width && $0.height == dims.height }) {
                settings.maxPhotoDimensions = dims
            }
            if cam.photo.supportedFlashModes.contains(.off) { settings.flashMode = .off }
            settings.photoQualityPrioritization = cam.photo.maxPhotoQualityPrioritization
            DrishCameraLog.note("[Director] photo \(cam.role.tag) dims=\(dims.width)x\(dims.height) maxQ=\(cam.photo.maxPhotoQualityPrioritization.rawValue) flash=\(cam.photo.supportedFlashModes.map(\.rawValue)) codec=\(useHEIF ? "hevc" : jpeg ? "jpeg" : "default")", sync: true)
            let id = settings.uniqueID, role = cam.role
            group.enter()
            let processor = DrishDirectorPhotoProcessor(
                fileName: "drish-director-\(groupID)-\(role.tag).\(useHEIF ? "heic" : "jpg")",
                comment: "\(DrishCameraEnvironment.directorTag) \(groupID) \(role.tag)") { [weak self] url in
                    results.set(role, url)
                    if let self { self.queue.async { self.processors[id] = nil } }
                    group.leave()
                }
            processors[id] = processor
            cam.photo.capturePhoto(with: settings, delegate: processor)
        }
        group.notify(queue: queue) { done(results.all) }
    }

    // MARK: Video

    /// `finished` gets each camera's file and its first frame's capture time
    /// (seconds, one clock for every camera: Vlog's merge lines them up).
    func startRecording(groupID: String, angles: [DrishDirectorRole: CGFloat], audio: Bool,
                        stabilization: AVCaptureVideoStabilizationMode,
                        started: @escaping @Sendable () -> Void,
                        finished: @escaping @Sendable ([DrishDirectorRole: URL], [DrishDirectorRole: Double]) -> Void) {
        let recording = cams.filter { $0.hasMovie && $0.video.connection(with: .video) != nil }
        guard session.isRunning, !recording.isEmpty, writers.isEmpty else { finished([:], [:]); return }
        recordStarted = started
        recordFinished = finished
        let began = CFAbsoluteTimeGetCurrent()
        let tmp = FileManager.default.temporaryDirectory
        var made: [DrishDirectorRole: DrishCameraWriter] = [:]
        if audio, audioOutput == nil, let main = recording.first { attachAudio(front: main.role.isFront) }
        let audioSettings = audio ? audioOutput?.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] : nil
        // Usually nothing changes here (set in `configure`); one commit if it does.
        session.beginConfiguration()
        for cam in recording { prepareVideo(cam, angle: angles[cam.role] ?? 90, stabilization: stabilization) }
        session.commitConfiguration()
        let gate = DrishStartGate(count: recording.count)
        for (index, cam) in recording.enumerated() {
            let dims = CMVideoFormatDescriptionGetDimensions(cam.device.activeFormat.formatDescription)
            // Phone held sideways: a landscape file, not a portrait crop of it.
            let turned = Int(cam.video.connection(with: .video)?.videoRotationAngle ?? 90) % 180 == 0
            let short = Int(min(dims.width, dims.height)), long = Int(max(dims.width, dims.height))
            let minFrame = cam.device.activeVideoMinFrameDuration.seconds
            let fps = minFrame > 0 ? Int((1 / minFrame).rounded()) : 30
            let url = tmp.appendingPathComponent("drish-director-\(groupID)-\(cam.role.tag).mov")
            try? FileManager.default.removeItem(at: url)
            let comment = AVMutableMetadataItem()
            comment.keySpace = .quickTimeMetadata
            comment.key = AVMetadataKey.quickTimeMetadataKeyComment as NSString
            comment.value = "\(DrishCameraEnvironment.directorTag) \(groupID) \(cam.role.tag)" as NSString
            // Sound goes into the main camera's file.
            guard let writer = DrishCameraWriter(
                url: url, width: turned ? long : short, height: turned ? short : long,
                audio: audio && index == 0 && audioOutput != nil, hevc: true, fps: fps, audioSettings: audioSettings,
                metadata: [comment], gate: gate,
                started: { [weak self] in self?.queue.async { self?.writerStarted(after: began) } },
                failed: { [weak self] in self?.queue.async { self?.stopRecording() } }) else { continue }
            writer.prepare()   // all encoders open at the same time
            made[cam.role] = writer
        }
        guard !made.isEmpty else {
            recordStarted = nil
            recordFinished = nil
            finished([:], [:])
            return
        }
        writers = made
        if audio, let main = recording.first, let writer = made[main.role] {
            if audioOutput == nil { attachAudio(front: main.role.isFront) }   // cold only if not pre-attached
            audioOutput?.setSampleBufferDelegate(writer, queue: writer.queue)
        }
        for cam in recording {
            if let writer = made[cam.role] { cam.video.setSampleBufferDelegate(writer, queue: writer.queue) }
        }
        DrishCameraLog.note("[Director] recording \(made.count) writers audio=\(audioOutput != nil)")
    }

    /// VLOG: zoom on one camera (digital on the wide lens).
    func setZoom(_ role: DrishDirectorRole, factor: CGFloat, ramp: Bool) {
        guard let device = cams.first(where: { $0.role == role })?.device,
              (try? device.lockForConfiguration()) != nil else { return }
        let target = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if ramp { device.ramp(toVideoZoomFactor: target, withRate: 10) } else { device.videoZoomFactor = target }
        device.unlockForConfiguration()
    }

    /// The gate opens every file together, so the first one to start counts.
    private func writerStarted(after began: CFAbsoluteTime) {
        guard let started = recordStarted else { return }
        recordStarted = nil
        DrishCameraLog.note("[Perf] director record → first frame \(Int((CFAbsoluteTimeGetCurrent() - began) * 1000)) ms")
        started()
    }

    /// Ends every camera's file; reports once all are written.
    func stopRecording() {
        guard !writers.isEmpty else { return }
        let ending = writers
        writers = [:]
        for cam in cams { cam.video.setSampleBufferDelegate(nil, queue: nil) }
        let group = DispatchGroup()
        let results = DrishDirectorResults()
        for (role, writer) in ending {
            group.enter()
            writer.finish { url in
                results.set(role, url, start: writer.firstTime)
                if url == nil { DrishCameraLog.note("[Director] \(role.tag) file failed") }
                group.leave()
            }
        }
        group.notify(queue: queue) { [weak self] in
            guard let self else { return }
            self.audioOutput?.setSampleBufferDelegate(nil, queue: nil)   // mic stays attached for the next take
            let finished = self.recordFinished
            self.recordFinished = nil
            self.recordStarted = nil
            finished?(results.all, results.starts)
        }
    }

    /// The microphone + an audio output (its positional port when the device has one).
    private func attachAudio(front: Bool) {
        guard audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic) else { return }
        let shared = AVAudioSession.sharedInstance()
        if shared.category != .playAndRecord && shared.category != .record {
            savedAudio = (shared.category, shared.mode, shared.categoryOptions)
            do {
                try shared.setCategory(.playAndRecord, mode: .videoRecording,
                                       options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
                try shared.setActive(true)
            } catch {
                DrishCameraLog.note("[Director] audio session: \(error.localizedDescription)")
            }
        }
        let output = AVCaptureAudioDataOutput()
        DrishCameraWorker.stereo(input)   // one audio port is connected below (multi-cam's stereo rule)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else { session.commitConfiguration(); return }
        session.addInputWithNoConnections(input)
        session.addOutputWithNoConnections(output)
        audioInput = input
        audioOutput = output
        let ports = input.ports.filter { $0.mediaType == .audio }
        let wanted: AVCaptureDevice.Position = front ? .front : .back
        let ordered = ports.filter { $0.sourceDevicePosition == wanted }
            + ports.filter { $0.sourceDevicePosition == .unspecified } + ports
        for port in ordered {
            let connection = AVCaptureConnection(inputPorts: [port], output: output)
            if session.canAddConnection(connection) {
                session.addConnection(connection)
                audioConnections.append(connection)
                break
            }
        }
        session.commitConfiguration()
    }

    private func detachAudio() {
        audioOutput?.setSampleBufferDelegate(nil, queue: nil)
        if let input = audioInput {
            session.beginConfiguration()
            for connection in audioConnections where session.connections.contains(connection) {
                session.removeConnection(connection)
            }
            if let output = audioOutput { session.removeOutput(output) }
            session.removeInput(input)
            session.commitConfiguration()
        }
        audioInput = nil
        audioOutput = nil
        audioConnections = []
        if let saved = savedAudio {
            savedAudio = nil
            try? AVAudioSession.sharedInstance().setCategory(saved.0, mode: saved.1, options: saved.2)
        }
    }
}

/// A Director start failure (Sendable carrier for the reason).
struct DrishDirectorError: Error, Sendable {
    let kind: DrishDirectorFailure
    init(_ kind: DrishDirectorFailure) { self.kind = kind }
}

/// Thread-safe role → file collector.
final class DrishDirectorResults: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [DrishDirectorRole: URL] = [:]
    private var times: [DrishDirectorRole: Double] = [:]
    func set(_ role: DrishDirectorRole, _ url: URL?, start: CMTime = .invalid) {
        guard let url else { return }
        lock.lock()
        urls[role] = url
        if start.isValid { times[role] = start.seconds }
        lock.unlock()
    }
    var all: [DrishDirectorRole: URL] { lock.lock(); defer { lock.unlock() }; return urls }
    var starts: [DrishDirectorRole: Double] { lock.lock(); defer { lock.unlock() }; return times }
}

/// One still in flight: writes the file with the group id in its EXIF.
final class DrishDirectorPhotoProcessor: NSObject, AVCapturePhotoCaptureDelegate,
                                        AVCapturePhotoFileDataRepresentationCustomizer, @unchecked Sendable {
    private let fileName: String
    private let comment: String
    private let done: @Sendable (URL?) -> Void
    private var url: URL?

    init(fileName: String, comment: String, done: @escaping @Sendable (URL?) -> Void) {
        self.fileName = fileName
        self.comment = comment
        self.done = done
    }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = DrishPhotoOrientation.unmirrored(photo.metadata)
        var exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifUserComment as String] = comment
        metadata[kCGImagePropertyExifDictionary as String] = exif
        return metadata
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(with: self) ?? photo.fileDataRepresentation() else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        if (try? data.write(to: file, options: .atomic)) != nil {
            url = file
            DrishPhotoOrientation.check(file, source: "director")
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        done(url)
    }
}

/// Carries CALayers into the session queue (they are only wired there,
/// never drawn off main).
private final class DrishDirectorLayerBox: @unchecked Sendable {
    let layers: [DrishDirectorRole: AVCaptureVideoPreviewLayer]
    init(_ layers: [DrishDirectorRole: AVCaptureVideoPreviewLayer]) { self.layers = layers }
}

// MARK: - Controller (main actor)

@MainActor
@Observable
final class DrishDirectorController {
    var layout: DrishDirectorLayout = .triple
    var dualStyle: DrishDirectorDualStyle = .pip
    var roles: [DrishDirectorRole] = []
    var main: DrishDirectorRole = .wide
    var quality = ""
    var live = false

    @ObservationIgnored let worker = DrishDirectorWorker()
    @ObservationIgnored let stage = DrishDirectorStageView()
    @ObservationIgnored private var rotations: [DrishDirectorRole: AVCaptureDevice.RotationCoordinator] = [:]
    @ObservationIgnored private var rotationObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var simulated = false

    init() {
        stage.onSelect = { [weak self] role in self?.select(role) }
        // Layers wired once, while the session is idle (never during a switch).
        stage.prepare(session: worker.session)
    }

    /// Main camera first: the order files are listed and grouped in.
    var ordered: [DrishDirectorRole] { [main] + roles.filter { $0 != main } }

    /// nil = live; else why it couldn't start.
    func start(_ layout: DrishDirectorLayout, simulated: Bool, tele: CGFloat,
               onPressure: @escaping @Sendable (AVCaptureDevice.SystemPressureState.Level) -> Void) async -> DrishDirectorFailure? {
        self.layout = layout
        self.simulated = simulated
        let back = DrishDirectorSupport.current().backRoles
        let wanted: [DrishDirectorRole] = layout == .triple ? (back.isEmpty ? [.wide, .ultraWide, .tele] : back) : [.wide, .front]
        if !wanted.contains(main) { main = .wide }
        roles = wanted
        let layers = stage.setRoles(wanted, labels: Self.labels(tele: tele), simulated: simulated)
        stage.apply(main: main, style: layout == .dual ? dualStyle : .pip, animated: false)
        if simulated {
            quality = "Simulator"
            live = true
            return nil
        }
        let worker = self.worker, box = DrishDirectorLayerBox(layers)
        worker.onPressure = onPressure
        let result: Result<DrishDirectorWorker.Built, DrishDirectorError> = await withCheckedContinuation { continuation in
            worker.queue.async {
                let result = worker.configure(roles: wanted, layers: box.layers)
                if case .success = result { worker.startRunning() }
                continuation.resume(returning: result)
            }
        }
        let built: DrishDirectorWorker.Built
        switch result {
        case .success(let value): built = value
        case .failure(let error):
            stage.clear()
            return error.kind
        }
        quality = built.quality
        rotations = [:]
        rotationObservations = []
        for role in wanted {
            guard let id = built.deviceIDs[role], let device = AVCaptureDevice(uniqueID: id), let layer = layers[role] else { continue }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
            rotations[role] = coordinator
            Self.applyPreview(layer, coordinator)
            rotationObservations.append(coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                Task { @MainActor in
                    guard let connection = self?.stage.tiles[role]?.previewLayer.connection,
                          connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            })
        }
        live = true
        return nil
    }

    private static func applyPreview(_ layer: AVCaptureVideoPreviewLayer, _ coordinator: AVCaptureDevice.RotationCoordinator) {
        let angle = coordinator.videoRotationAngleForHorizonLevelPreview
        if let connection = layer.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    static func labels(tele: CGFloat) -> [DrishDirectorRole: String] {
        [.ultraWide: "0.5×", .wide: "1×", .tele: DrishCameraScreen.zoomText(tele) + "×", .front: "Front"]
    }

    /// `release: false`: the caller stops the worker itself (and waits for it).
    func stop(release: Bool = true) {
        guard live || !roles.isEmpty else { return }
        live = false
        rotationObservations = []
        rotations = [:]
        guard !simulated, release else { return }
        let worker = self.worker
        worker.queue.async { worker.stopRunning() }
    }

    func select(_ role: DrishDirectorRole) {
        guard role != main, roles.contains(role) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        main = role
        stage.apply(main: role, style: layout == .dual ? dualStyle : .pip, animated: true)
    }

    /// The flip button in Director Mode: the next camera becomes the main one.
    func cycleMain() {
        guard let index = roles.firstIndex(of: main), roles.count > 1 else { return }
        select(roles[(index + 1) % roles.count])
    }

    func toggleDualStyle() {
        guard layout == .dual else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        dualStyle = dualStyle.next
        stage.apply(main: main, style: dualStyle, animated: true)
    }

    func captureAngles() -> [DrishDirectorRole: CGFloat] {
        var angles: [DrishDirectorRole: CGFloat] = [:]
        for role in roles { angles[role] = rotations[role]?.videoRotationAngleForHorizonLevelCapture ?? 90 }
        return angles
    }
}

// MARK: - Stage (UIKit: tiles + spring swap)

final class DrishDirectorStageView: UIView {
    final class Tile: UIView {
        final class Preview: UIView {
            override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        }

        /// The picture keeps one size and is only scaled to cover the tile: a
        /// preview layer that is resized jumps to its new size at once, which
        /// showed black strips while the tile was still moving.
        let preview = Preview()
        var previewLayer: AVCaptureVideoPreviewLayer { preview.layer as! AVCaptureVideoPreviewLayer }
        /// The picture's own size (the stage's cover size).
        var pictureSize: CGSize = .zero { didSet { if pictureSize != oldValue { setNeedsLayout() } } }
        let role: DrishDirectorRole
        let badge = UILabel()
        let badgeBack = UIView()
        /// Split view's lower half: the label sits at the top (the controls cover the bottom).
        var badgeTop = false

        init(role: DrishDirectorRole, label: String, simulated: Bool) {
            self.role = role
            super.init(frame: .zero)
            clipsToBounds = true
            backgroundColor = .black
            previewLayer.videoGravity = .resizeAspectFill
            preview.isUserInteractionEnabled = false
            addSubview(preview)
            if simulated { backgroundColor = Self.simColor(role) }
            badgeBack.backgroundColor = UIColor.black.withAlphaComponent(0.4)
            badgeBack.layer.cornerRadius = 11
            badgeBack.isUserInteractionEnabled = false
            badge.text = label
            badge.font = .systemFont(ofSize: 12, weight: .bold)
            badge.textColor = .white
            badge.textAlignment = .center
            addSubview(badgeBack)
            badgeBack.addSubview(badge)
            isAccessibilityElement = true
            accessibilityTraits = .button
            accessibilityLabel = label == "Front" ? "Front camera" : "\(label) camera"
            accessibilityIdentifier = "drish-director-tile-\(role.tag)"
        }

        required init?(coder: NSCoder) { fatalError() }

        static func simColor(_ role: DrishDirectorRole) -> UIColor {
            switch role {
            case .wide: return UIColor(red: 0.23, green: 0.25, blue: 0.28, alpha: 1)
            case .ultraWide: return UIColor(red: 0.2, green: 0.33, blue: 0.3, alpha: 1)
            case .tele: return UIColor(red: 0.36, green: 0.22, blue: 0.24, alpha: 1)
            case .front: return UIColor(red: 0.3, green: 0.27, blue: 0.4, alpha: 1)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if pictureSize.width > 0, pictureSize.height > 0 {
                if preview.bounds.size != pictureSize {
                    UIView.performWithoutAnimation { preview.bounds = CGRect(origin: .zero, size: pictureSize) }
                }
                let scale = max(bounds.width / pictureSize.width, bounds.height / pictureSize.height)
                preview.center = CGPoint(x: bounds.midX, y: bounds.midY)
                preview.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
            let size = badge.intrinsicContentSize
            let w = size.width + 16, h: CGFloat = 22
            badgeBack.frame = CGRect(x: badgeTop ? 12 : 8, y: badgeTop ? 12 : bounds.height - h - 8, width: w, height: h)
            badge.frame = badgeBack.bounds
        }
    }

    private(set) var tiles: [DrishDirectorRole: Tile] = [:]
    private var order: [DrishDirectorRole] = []
    private var main: DrishDirectorRole = .wide
    private var style: DrishDirectorDualStyle = .pip
    private var animating = false
    /// Top safe-area inset (the stage itself ignores the safe area).
    var topInset: CGFloat = 0 { didSet { if topInset != oldValue { setNeedsLayout() } } }
    var onSelect: ((DrishDirectorRole) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        accessibilityIdentifier = "drish-director-stage"
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Every camera's tile, made once with its layer already on the session
    /// (no layer creation or session wiring on main during a switch).
    private var pool: [DrishDirectorRole: Tile] = [:]

    func prepare(session: AVCaptureSession) {
        guard pool.isEmpty else { return }
        for role in [DrishDirectorRole.wide, .ultraWide, .tele, .front] {
            let tile = Tile(role: role, label: "", simulated: false)
            tile.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
            tile.isHidden = true
            tile.previewLayer.setSessionWithNoConnection(session)
            addSubview(tile)
            pool[role] = tile
        }
    }

    func setRoles(_ roles: [DrishDirectorRole], labels: [DrishDirectorRole: String],
                  simulated: Bool) -> [DrishDirectorRole: AVCaptureVideoPreviewLayer] {
        clear()
        order = roles
        var layers: [DrishDirectorRole: AVCaptureVideoPreviewLayer] = [:]
        for role in roles {
            guard let tile = pool[role] else { continue }
            tile.badge.text = labels[role] ?? ""
            tile.accessibilityLabel = labels[role] == "Front" ? "Front camera" : "\(labels[role] ?? "") camera"
            tile.backgroundColor = simulated ? Tile.simColor(role) : .black
            tile.isHidden = false
            tiles[role] = tile
            layers[role] = tile.previewLayer
        }
        setNeedsLayout()
        return layers
    }

    func clear() {
        for tile in pool.values { tile.isHidden = true }
        tiles = [:]
        order = []
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        guard let tile = recognizer.view as? Tile else { return }
        if tile.role == main, style == .split, let other = order.first(where: { $0 != main }) {
            onSelect?(other)
        } else {
            onSelect?(tile.role)
        }
    }

    func apply(main: DrishDirectorRole, style: DrishDirectorDualStyle, animated: Bool) {
        self.main = main
        self.style = style
        guard animated, window != nil else { setNeedsLayout(); return }
        if let tile = tiles[main] { sendSubviewToBack(tile) }
        animating = true
        UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutTiles()
        } completion: { _ in
            self.animating = false
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !animating { layoutTiles() }
    }

    private func layoutTiles() {
        let b = bounds
        guard b.width > 0 else { return }
        let others = order.filter { $0 != main }
        let picture = DrishStageMath.pictureSize(covering: b.size)
        for tile in tiles.values { tile.pictureSize = picture }
        if let tile = tiles[main] { sendSubviewToBack(tile) }
        if style == .split && order.count == 2, let other = others.first {
            let half = (b.height - 2) / 2
            place(main, CGRect(x: 0, y: 0, width: b.width, height: half), small: false)
            place(other, CGRect(x: 0, y: half + 2, width: b.width, height: half), small: false, badge: true)
            tiles[main]?.badgeBack.alpha = 1
            return
        }
        place(main, b, small: false)
        let width = (b.width * (order.count == 2 ? 0.3 : 0.26)).rounded()
        let height = (width * 16 / 9).rounded()
        let x = b.width - width - 14
        var y = topInset + 64
        for role in others {
            place(role, CGRect(x: x, y: y, width: width, height: height), small: true)
            y += height + 10
        }
    }

    private func place(_ role: DrishDirectorRole, _ frame: CGRect, small: Bool, badge: Bool = false) {
        guard let tile = tiles[role] else { return }
        tile.frame = frame
        tile.layer.cornerRadius = small ? 16 : 0
        tile.layer.borderWidth = small ? 1.5 : 0
        tile.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
        tile.badgeBack.alpha = small || badge ? 1 : 0
        tile.badgeTop = badge
        tile.accessibilityHint = small || badge ? "Makes this the main camera" : nil
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
    }
}

/// SwiftUI host for the controller's stage view.
struct DrishDirectorStage: UIViewRepresentable {
    let controller: DrishDirectorController
    var topInset: CGFloat

    func makeUIView(context: Context) -> DrishDirectorStageView { controller.stage }

    func updateUIView(_ view: DrishDirectorStageView, context: Context) { view.topInset = topInset }
}

// MARK: - Photos library: Director album + capture-group index

struct DrishDirectorFile: Sendable {
    let url: URL
    let isVideo: Bool
    let fileName: String
}

public enum DrishDirectorLibrary {
    static var albumTitle: String { DrishCameraEnvironment.directorAlbum }
    private static let albumKey = "drish.director.albumID"

    enum Result: Sendable { case saved(Int), denied, failed }

    /// Asset local id → "groupID#index" (index 0 = main camera).
    @MainActor private static var cache: [String: String]?

    private static var indexURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("DrishCamera", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("director-groups.json")
    }

    @MainActor static func index() -> [String: String] {
        if let cache { return cache }
        var loaded: [String: String] = [:]
        if let url = indexURL, let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            loaded = decoded
        }
        cache = loaded
        return loaded
    }

    /// The group and position of a library asset, when the camera saved it from Director Mode.
    @MainActor public static func group(of assetID: String) -> (id: String, index: Int)? {
        guard let entry = index()[assetID], let hash = entry.lastIndex(of: "#"),
              let position = Int(entry[entry.index(after: hash)...]) else { return nil }
        return (String(entry[..<hash]), position)
    }

    @MainActor private static func record(_ ids: [String], group: String) {
        var current = index()
        for (position, id) in ids.enumerated() { current[id] = "\(group)#\(position)" }
        cache = current
        if let url = indexURL, let data = try? JSONEncoder().encode(current) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Hard links first (cheap, same volume) so the host may delete or move
    /// its copies while this saves; main camera first.
    static func stage(_ files: [DrishDirectorFile]) -> [DrishDirectorFile] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drish-director-save", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return files.compactMap { file in
            let link = dir.appendingPathComponent(UUID().uuidString + "-" + file.url.lastPathComponent)
            if (try? FileManager.default.linkItem(at: file.url, to: link)) != nil ||
                (try? FileManager.default.copyItem(at: file.url, to: link)) != nil {
                return DrishDirectorFile(url: link, isVideo: file.isVideo, fileName: file.fileName)
            }
            return nil
        }
    }

    /// Saves one capture group together (same creation date, one album).
    static func save(_ files: [DrishDirectorFile], groupID: String) async -> Result {
        defer { for file in files { try? FileManager.default.removeItem(at: file.url) } }
        guard !files.isEmpty else { return .failed }
        var full = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if full == .notDetermined { full = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        let canAlbum = full == .authorized
        if full != .authorized && full != .limited {
            var add = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if add == .notDetermined { add = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
            guard add == .authorized || add == .limited else { return .denied }
        }
        let album: PHAssetCollection? = canAlbum ? findAlbum() : nil
        let ids = DrishDirectorIDs()
        let date = Date()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                var placeholders: [PHObjectPlaceholder] = []
                for file in files {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = file.fileName
                    request.addResource(with: file.isVideo ? .video : .photo, fileURL: file.url, options: options)
                    request.creationDate = date
                    if let placeholder = request.placeholderForCreatedAsset { placeholders.append(placeholder) }
                }
                ids.set(placeholders.map(\.localIdentifier))
                guard canAlbum else { return }
                if let album, let change = PHAssetCollectionChangeRequest(for: album) {
                    change.addAssets(placeholders as NSArray)
                } else {
                    let create = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
                    create.addAssets(placeholders as NSArray)
                    ids.album = create.placeholderForCreatedAssetCollection.localIdentifier
                }
            }
        } catch {
            DrishCameraLog.note("[Director] save failed: \(error.localizedDescription)")
            return .failed
        }
        if let created = ids.album { UserDefaults.standard.set(created, forKey: albumKey) }
        let saved = ids.values
        await MainActor.run { record(saved, group: groupID) }
        DrishCameraLog.note("[Director] saved group=\(groupID) count=\(saved.count) album=\(canAlbum)")
        return .saved(saved.count)
    }

    private static func findAlbum() -> PHAssetCollection? {
        if let id = UserDefaults.standard.string(forKey: albumKey),
           let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            return album
        }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", albumTitle)
        let album = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options).firstObject
        if let album { UserDefaults.standard.set(album.localIdentifier, forKey: albumKey) }
        return album
    }
}

private final class DrishDirectorIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    var album: String?
    func set(_ values: [String]) { lock.lock(); ids = values; lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return ids }
}
// MARK: - Vlog output: Separate · Merged · Both

/// What a Vlog capture saves: front and back as two files (grouped like a
/// Director capture), ONE composed file (the second camera in a rounded
/// window, or top / bottom split, as the preview shows it), or both.
enum DrishVlogOutput: String, CaseIterable, Sendable {
    case separate, merged, both

    var title: String {
        switch self {
        case .separate: return "Separate"
        case .merged: return "Merged"
        case .both: return "Both"
        }
    }

    var symbol: String {
        switch self {
        case .separate: return "square.on.square"
        case .merged: return "pip"
        case .both: return "square.stack"
        }
    }

    private static let key = "drish.camera.vlogOutput"
    static var saved: DrishVlogOutput {
        get { DrishVlogOutput(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .both }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// Vlog's layout at the moment of capture.
struct DrishVlogPlan: Sendable, Equatable {
    let main: DrishDirectorRole
    let style: DrishDirectorDualStyle
    let output: DrishVlogOutput
}

/// Composes Vlog's two cameras into one photo / one video, after the take
/// (the separate files are already written, so the live capture never pays
/// for it). Photos: Core Image, HEIF, Display P3, the main photo's size.
/// Videos: AVMutableComposition + a Core Image compositor, HEVC export, the
/// main file's sound, both files lined up on their first-frame clock.
enum DrishVlogMerge {
    /// Main fills the canvas; PiP: the other camera in a rounded window top
    /// right (where the preview tile sits); Split: main on top, other below.
    /// Core Image coordinates (origin bottom-left).
    static func compose(main: CIImage, inset: CIImage, canvas: CGSize, style: DrishDirectorDualStyle) -> CIImage {
        let full = CGRect(origin: .zero, size: canvas)
        let black = CIImage(color: CIColor.black).cropped(to: full)
        switch style {
        case .split:
            let gap = max(2, (canvas.height * 0.003).rounded())
            let half = ((canvas.height - gap) / 2).rounded(.down)
            let top = CGRect(x: 0, y: canvas.height - half, width: canvas.width, height: half)
            let bottom = CGRect(x: 0, y: 0, width: canvas.width, height: half)
            return fill(main, into: top).composited(over: fill(inset, into: bottom).composited(over: black))
        case .pip:
            let base = fill(main, into: full).composited(over: black)
            let aspect = inset.extent.height / max(inset.extent.width, 1)
            let width = (canvas.width * 0.3).rounded()
            let height = (width * aspect).rounded()
            let margin = (canvas.width * 0.036).rounded()
            let rect = CGRect(x: canvas.width - width - margin, y: (canvas.height - height - canvas.height * 0.09).rounded(),
                              width: width, height: height)
            let radius = Float(width * 0.12)
            let shape = CIFilter.roundedRectangleGenerator()
            shape.extent = rect
            shape.radius = radius
            shape.color = CIColor.white
            let blend = CIFilter.blendWithMask()
            blend.inputImage = fill(inset, into: rect)
            blend.backgroundImage = base
            blend.maskImage = shape.outputImage
            var out = blend.outputImage ?? base
            // The preview tile's thin light edge.
            let edge = CIFilter.roundedRectangleStrokeGenerator()
            edge.extent = rect
            edge.radius = radius
            edge.width = Float(max(2, width * 0.012))
            edge.color = CIColor(red: 1, green: 1, blue: 1, alpha: 0.85)
            if let line = edge.outputImage { out = line.composited(over: out) }
            return out.cropped(to: full)
        }
    }

    /// Aspect-fill `image` into `rect` (centre crop), Lanczos scaled.
    static func fill(_ image: CIImage, into rect: CGRect) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0, rect.width > 0, rect.height > 0 else { return CIImage.empty() }
        let scale = max(rect.width / e.width, rect.height / e.height)
        let origin = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let lanczos = CIFilter.lanczosScaleTransform()
        lanczos.inputImage = origin
        lanczos.scale = Float(scale)
        lanczos.aspectRatio = 1
        let scaled = lanczos.outputImage ?? origin.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = e.width * scale, h = e.height * scale
        return scaled.transformed(by: CGAffineTransform(translationX: rect.minX - (w - rect.width) / 2,
                                                        y: rect.minY - (h - rect.height) / 2))
            .cropped(to: rect)
    }

    // MARK: Photo

    static func photo(main: URL, inset: URL, style: DrishDirectorDualStyle, group: String) async -> URL? {
        await Task.detached(priority: .userInitiated) { () -> URL? in
            let options: [CIImageOption: Any] = [.applyOrientationProperty: true]
            guard let a = CIImage(contentsOf: main, options: options),
                  let b = CIImage(contentsOf: inset, options: options) else { return nil }
            let mainImage = a.transformed(by: CGAffineTransform(translationX: -a.extent.minX, y: -a.extent.minY))
            let canvas = mainImage.extent.size
            var properties = a.properties
            properties[kCGImagePropertyOrientation as String] = 1
            if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                tiff[kCGImagePropertyTIFFOrientation as String] = 1
                properties[kCGImagePropertyTIFFDictionary as String] = tiff
            }
            var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
            exif[kCGImagePropertyExifUserComment as String] = "\(DrishCameraEnvironment.directorTag) \(group) vlog"
            exif[kCGImagePropertyExifPixelXDimension as String] = Int(canvas.width)
            exif[kCGImagePropertyExifPixelYDimension as String] = Int(canvas.height)
            properties[kCGImagePropertyExifDictionary as String] = exif
            let composed = compose(main: mainImage, inset: b, canvas: canvas, style: style).settingProperties(properties)
            let context = CIContext()
            let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            let quality = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
            let heif = context.heifRepresentation(of: composed, format: .RGBA8, colorSpace: space, options: quality)
            guard let data = heif ?? context.jpegRepresentation(of: composed, colorSpace: space, options: quality) else { return nil }
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("drish-director-\(group)-vlog.\(heif != nil ? "heic" : "jpg")")
            try? FileManager.default.removeItem(at: out)
            guard (try? data.write(to: out, options: .atomic)) != nil else { return nil }
            DrishPhotoOrientation.check(out, source: "vlog")
            DrishCameraLog.note("[Vlog] merged photo \(Int(canvas.width))x\(Int(canvas.height)) style=\(style.rawValue) \(heif != nil ? "heic" : "jpeg") bytes=\(data.count)")
            return out
        }.value
    }

    // MARK: Video

    /// `insetOffset`: seconds the inset file's first frame came after the main
    /// file's (negative: before).
    static func video(main: URL, inset: URL, insetOffset: Double, style: DrishDirectorDualStyle, group: String) async -> URL? {
        let started = CFAbsoluteTimeGetCurrent()
        do {
            let mainAsset = AVURLAsset(url: main), insetAsset = AVURLAsset(url: inset)
            guard let mainTrack = try await mainAsset.loadTracks(withMediaType: .video).first,
                  let insetTrack = try await insetAsset.loadTracks(withMediaType: .video).first else { return nil }
            let mainRange = try await mainTrack.load(.timeRange)
            let insetRange = try await insetTrack.load(.timeRange)
            let size = try await mainTrack.load(.naturalSize)
            let fps = try await mainTrack.load(.nominalFrameRate)
            let composition = AVMutableComposition()
            guard let first = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let second = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return nil }
            let total = mainRange.duration
            try first.insertTimeRange(mainRange, of: mainTrack, at: .zero)
            let offset = CMTime(seconds: insetOffset, preferredTimescale: 600)
            if let (source, at) = place(insetRange, offset: offset, total: total) {
                try second.insertTimeRange(source, of: insetTrack, at: at)
            }
            // The sound (the rear camera's file has it), on its own file's clock.
            for (asset, shift) in [(mainAsset, CMTime.zero), (insetAsset, offset)] {
                guard let audio = try await asset.loadTracks(withMediaType: .audio).first else { continue }
                let range = try await audio.load(.timeRange)
                if let (source, at) = place(range, offset: shift, total: total),
                   let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    try track.insertTimeRange(source, of: audio, at: at)
                }
                break
            }
            let instruction = DrishVlogInstruction(timeRange: CMTimeRange(start: .zero, duration: total),
                                                  main: first.trackID, inset: second.trackID, style: style)
            let video = AVMutableVideoComposition()
            video.customVideoCompositorClass = DrishVlogCompositor.self
            video.renderSize = size
            video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(24, min(60, fps.rounded()))))
            video.instructions = [instruction]
            let preset = AVAssetExportSession.allExportPresets().contains(AVAssetExportPresetHEVCHighestQuality)
                ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let export = AVAssetExportSession(asset: composition, presetName: preset) else { return nil }
            export.videoComposition = video
            let comment = AVMutableMetadataItem()
            comment.keySpace = .quickTimeMetadata
            comment.key = AVMetadataKey.quickTimeMetadataKeyComment as NSString
            comment.value = "\(DrishCameraEnvironment.directorTag) \(group) vlog" as NSString
            export.metadata = [comment]
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("drish-director-\(group)-vlog.mov")
            try? FileManager.default.removeItem(at: out)
            if #available(iOS 18.0, *) {
                try await export.export(to: out, as: .mov)
            } else {
                export.outputURL = out
                export.outputFileType = .mov
                await export.export()
                guard export.status == .completed else {
                    DrishCameraLog.note("[Vlog] merge export failed: \(export.error?.localizedDescription ?? "unknown")")
                    return nil
                }
            }
            let bytes = (try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            DrishCameraLog.note("[Vlog] merged video \(Int(size.width))x\(Int(size.height)) \(String(format: "%.1f", total.seconds))s offset=\(String(format: "%.3f", insetOffset))s style=\(style.rawValue) preset=\(preset) bytes=\(bytes) took \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
            return out
        } catch {
            DrishCameraLog.note("[Vlog] merge failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// A file's range placed on the main timeline `offset` later, trimmed to it.
    private static func place(_ range: CMTimeRange, offset: CMTime, total: CMTime) -> (CMTimeRange, CMTime)? {
        var source = range
        var at = CMTime.zero
        if offset > .zero {
            at = offset
        } else if offset < .zero {
            source.start = source.start - offset
            source.duration = source.duration + offset
        }
        let room = total - at
        if source.duration > room { source.duration = room }
        return source.duration > .zero ? (source, at) : nil
    }
}

/// One instruction for the whole Vlog merge: which tracks, which layout.
final class DrishVlogInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let mainID: CMPersistentTrackID
    let insetID: CMPersistentTrackID
    let style: DrishDirectorDualStyle

    init(timeRange: CMTimeRange, main: CMPersistentTrackID, inset: CMPersistentTrackID, style: DrishDirectorDualStyle) {
        self.timeRange = timeRange
        self.mainID = main
        self.insetID = inset
        self.style = style
        requiredSourceTrackIDs = [NSNumber(value: main), NSNumber(value: inset)]
    }
}

/// Draws each merged frame with Core Image (rounded PiP window / split).
final class DrishVlogCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? DrishVlogInstruction,
              let out = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "DrishVlog", code: 1))
            return
        }
        let canvas = request.renderContext.size
        let full = CGRect(origin: .zero, size: canvas)
        let main = request.sourceFrame(byTrackID: instruction.mainID).map { CIImage(cvPixelBuffer: $0) }
        let inset = request.sourceFrame(byTrackID: instruction.insetID).map { CIImage(cvPixelBuffer: $0) }
        let image: CIImage
        switch (main, inset) {
        case let (main?, inset?): image = DrishVlogMerge.compose(main: main, inset: inset, canvas: canvas, style: instruction.style)
        case let (main?, nil): image = DrishVlogMerge.fill(main, into: full)
        case let (nil, inset?): image = DrishVlogMerge.fill(inset, into: full)
        default: image = CIImage(color: CIColor.black).cropped(to: full)
        }
        CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        context.render(image, to: out, bounds: full, colorSpace: space)
        request.finish(withComposedVideoFrame: out)
    }
}

#if DEBUG && targetEnvironment(simulator)
/// DRISH_DEBUG_VLOG_TEST=1 (Simulator, DRISH_DEBUG_CAMERA set): merges two
/// stand-in photos and two copies of the sample clip, prints "[VlogTest] …".
enum DrishVlogMergeSelfTest {
    @MainActor static func run() {
        Task { @MainActor in
            for style in [DrishDirectorDualStyle.pip, .split] {
                if let a = DrishCameraSimFeed.renderPhoto(front: false), let b = DrishCameraSimFeed.renderPhoto(front: true),
                   let out = await DrishVlogMerge.photo(main: a, inset: b, style: style, group: "test\(style.rawValue)") {
                    let source = CGImageSourceCreateWithURL(out as CFURL, nil)
                    let props = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] } ?? [:]
                    print("[VlogTest] photo \(style.rawValue) OK \(out.lastPathComponent) \(props[kCGImagePropertyPixelWidth as String] ?? "?")x\(props[kCGImagePropertyPixelHeight as String] ?? "?")")
                } else {
                    print("[VlogTest] photo \(style.rawValue) FAILED")
                }
                if let a = DrishCameraSimFeed.sampleClip(), let b = DrishCameraSimFeed.sampleClip(),
                   let out = await DrishVlogMerge.video(main: a, inset: b, insetOffset: 0.05, style: style, group: "test\(style.rawValue)") {
                    let asset = AVURLAsset(url: out)
                    let duration = (try? await asset.load(.duration).seconds) ?? 0
                    let track = try? await asset.loadTracks(withMediaType: .video).first
                    let size = (try? await track?.load(.naturalSize)) ?? .zero
                    let rate = (try? await track?.load(.estimatedDataRate)) ?? 0
                    print("[VlogTest] video \(style.rawValue) OK \(Int(size.width))x\(Int(size.height)) \(String(format: "%.2f", duration))s \(String(format: "%.1f", Double(rate) / 1_000_000))Mbps")
                } else {
                    print("[VlogTest] video \(style.rawValue) FAILED")
                }
            }
        }
    }
}
#endif
#endif
