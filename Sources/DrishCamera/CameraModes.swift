#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import VideoToolbox
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// Capture modes beyond PHOTO / VIDEO (`features.specialModes`):
//   SLO-MO     120 / 240 fps, retimed to 30 fps after the take (DrishSlowMo)
//   CINEMATIC  iOS 26 Cinematic Video capture (AVCaptureDeviceInput), ƒ readout,
//              tap to rack focus; hidden where the format can't do it
// Plus the continuous-flip VIDEO recorder: data outputs → one AVAssetWriter,
// so flipping front/back mid-take keeps one file with continuous sound.
// ─────────────────────────────────────────────────────────────────────────────

enum DrishSpecialMode: Equatable, Sendable { case slomo, cinematic }

/// What the current camera can do beyond photo / video (session queue → main).
struct DrishSpecialCaps: Equatable, Sendable {
    var slomo: [DrishVideoQuality] = []
    var cinematic = false
    /// The lens's real ƒ-number (status line).
    var aperture: Float = 0
}

// MARK: - Frame router

/// Delegate of the always-attached recorder outputs. Starting a take only
/// sets `writer` (no session change, no preview flicker). Per frame it does
/// nothing but hand the sample on: to the writer while a take records, to the
/// Pro histogram / peaking analyzer when that is on, and to one-shot hooks
/// (the shutter's flying still, "first new frame" after a flip). The live
/// preview is the plain AVCaptureVideoPreviewLayer, never drawn from here.
final class DrishCameraFrameRouter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                                   AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "drish.camera.frames", qos: .userInitiated)
    private let lock = NSLock()
    private var currentWriter: DrishCameraWriter?
    private var currentAnalyzer: DrishCameraAnalyzer?
    /// One-shot callers waiting for a frame (first frame after open / flip /
    /// mode change, the shutter's flying still). Frame queue; keep them short.
    private var hooks: [(skip: Int, run: @Sendable (CVPixelBuffer) -> Void)] = []
    #if DEBUG && targetEnvironment(simulator)
    private var newest: CVPixelBuffer?
    /// The newest synthetic frame (Simulator stills).
    var newestRaw: CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return newest }
    #endif

    /// `run` gets the next camera frame after `skip` frames.
    func nextFrame(skip: Int = 0, _ run: @escaping @Sendable (CVPixelBuffer) -> Void) {
        lock.lock(); hooks.append((skip, run)); lock.unlock()
    }

    /// Drops every waiting caller (the session stopped).
    func cancelHooks() { lock.lock(); hooks.removeAll(); lock.unlock() }

    private func runHooks(_ frame: CVPixelBuffer) {
        lock.lock()
        guard !hooks.isEmpty else { lock.unlock(); return }
        var due: [@Sendable (CVPixelBuffer) -> Void] = []
        hooks = hooks.compactMap { hook in
            if hook.skip <= 0 { due.append(hook.run); return nil }
            return (hook.skip - 1, hook.run)
        }
        lock.unlock()
        for run in due { run(frame) }
    }

    var writer: DrishCameraWriter? {
        get { lock.lock(); defer { lock.unlock() }; return currentWriter }
        set { lock.lock(); currentWriter = newValue; lock.unlock() }
    }
    var analyzer: DrishCameraAnalyzer? {
        get { lock.lock(); defer { lock.unlock() }; return currentAnalyzer }
        set { lock.lock(); currentAnalyzer = newValue; lock.unlock() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput {
            analyzer?.captureOutput(output, didOutput: sampleBuffer, from: connection)
            handleVideo(sampleBuffer)
        } else if let writer {
            writer.queue.sync { writer.appendAudio(sampleBuffer) }
        }
    }

    /// Frame queue: one camera (or synthetic) frame. No image work here.
    func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        if let writer { writer.queue.sync { writer.appendVideo(sampleBuffer) } }
        guard let source = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        #if DEBUG && targetEnvironment(simulator)
        lock.lock(); newest = source; lock.unlock()
        #endif
        runHooks(source)
    }
}

// MARK: - Continuous-flip writer

/// One VIDEO take written from data outputs: survives an input swap (flip).
final class DrishCameraWriter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "drish.camera.writer", qos: .userInitiated)
    let url: URL
    private let writer: AVAssetWriter
    private let videoIn: AVAssetWriterInput
    private let audioIn: AVAssetWriterInput?
    private var started = false
    private var finishing = false
    private var flipMark: CFAbsoluteTime?
    private var failed = false
    /// Pause / resume inside one file (writer queue).
    private var timeline: DrishPauseTimeline
    private var pausedNow = false
    /// Set in init: frames can arrive the moment the outputs are wired
    /// (assigned afterwards, the first frame started the
    /// file with no callback, the timer sat at 0:00 and Stop was swallowed).
    private let onStarted: @Sendable () -> Void
    private let onFailed: @Sendable () -> Void
    /// The first frame's capture time (writer queue; read after `finish`):
    /// Vlog's merge lines the two cameras' files up with it.
    private(set) var firstTime: CMTime = .invalid
    /// What this file is encoded as, for the log / self-test.
    let summary: String
    /// Director / Vlog: shared by the files of one take, so they start together.
    private let gate: DrishStartGate?

    /// `fps` sets the bitrate and key-frame interval; `hdr` = 10-bit HLG
    /// BT.2020 frames (HEVC Main10); `audioSettings` = the audio output's
    /// recommended settings (its real channel count), nil = mono.
    init?(url: URL, width: Int, height: Int, audio: Bool, hevc: Bool, fps: Int = 30, hdr: Bool = false,
          audioSettings: [String: Any]? = nil, metadata: [AVMetadataItem] = [],
          gate: DrishStartGate? = nil,
          started: @escaping @Sendable () -> Void, failed: @escaping @Sendable () -> Void) {
        onStarted = started
        onFailed = failed
        self.gate = gate
        timeline = DrishPauseTimeline(fps: Double(fps))
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        writer.metadata = metadata
        self.url = url
        self.writer = writer
        // Both cameras land in one size: anything else is scaled to fill.
        var useHEVC = hevc
        var settings = Self.videoSettings(width: width, height: height, fps: fps, hevc: hevc, hdr: hdr)
        if hevc && !writer.canApply(outputSettings: settings, forMediaType: .video) {
            useHEVC = false
            settings = Self.videoSettings(width: width, height: height, fps: fps, hevc: false, hdr: false)
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        guard writer.canAdd(video) else { return nil }
        writer.add(video)
        videoIn = video
        var audioText = "none"
        if audio {
            var sound = Self.audioSettings(audioSettings)
            if !writer.canApply(outputSettings: sound, forMediaType: .audio) { sound = Self.audioSettings(nil) }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: sound)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioIn = input
                audioText = "\(sound[AVNumberOfChannelsKey] ?? "?")ch \(sound[AVSampleRateKey] ?? "?")Hz \(((sound[AVEncoderBitRateKey] as? Int) ?? 0) / 1000)kbps"
            } else {
                audioIn = nil
            }
        } else {
            audioIn = nil
        }
        let bitrate = Self.bitrate(width: width, height: height, fps: fps)
        summary = "\(width)x\(height)@\(fps) \(useHEVC ? (hdr ? "hevc-main10" : "hevc-main") : "h264-high") \(String(format: "%.1f", Double(bitrate) / 1_000_000))Mbps hdr=\(hdr && useHEVC) audio=\(audioText)"
        super.init()
        DrishCameraLog.note("[Quality] writer \(summary)")
    }

    /// Target average bitrate (iPhone Camera-like): 4K30 48 Mbps, 1080p30
    /// 18 Mbps, 720p30 10 Mbps; ×1.5 at 60 fps, ×2.2 at 120, ×3 at 240.
    static func bitrate(width: Int, height: Int, fps: Int) -> Int {
        let pixels = width * height
        let base: Double = pixels >= 8_000_000 ? 48_000_000 : pixels >= 2_700_000 ? 24_000_000
            : pixels >= 2_000_000 ? 18_000_000 : pixels >= 900_000 ? 10_000_000 : 6_000_000
        let factor: Double = fps <= 30 ? 1 : fps <= 60 ? 1.5 : fps <= 120 ? 2.2 : 3
        return Int(base * factor)
    }

    static func videoSettings(width: Int, height: Int, fps: Int, hevc: Bool, hdr: Bool) -> [String: Any] {
        let profile: String = hevc ? (hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String
            : AVVideoProfileLevelH264HighAutoLevel
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate(width: width, height: height, fps: fps),
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: max(fps, 1),
            AVVideoProfileLevelKey: profile,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if hdr && hevc {
            settings[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                                   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                                                   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        }
        return settings
    }

    /// AAC from the capture's own layout (stereo where the mic records
    /// stereo): 192 kbps stereo / 128 kbps mono, 48 kHz.
    static func audioSettings(_ recommended: [String: Any]?) -> [String: Any] {
        guard var settings = recommended, !settings.isEmpty else {
            return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 48_000, AVEncoderBitRateKey: 128_000]
        }
        settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
        settings.removeValue(forKey: AVEncoderBitRatePerChannelKey)
        settings.removeValue(forKey: AVEncoderBitRateStrategyKey)
        let channels = (settings[AVNumberOfChannelsKey] as? Int) ?? 1
        settings[AVEncoderBitRateKey] = channels >= 3 ? 256_000 : channels == 2 ? 192_000 : 128_000
        let rate = (settings[AVSampleRateKey] as? Double) ?? 0
        if rate < 44_100 { settings[AVSampleRateKey] = 48_000 }
        return settings
    }

    func markFlip() { queue.async { self.flipMark = CFAbsoluteTimeGetCurrent() } }

    /// Pause: nothing is written until `setPaused(false)`; the file plays straight through.
    func setPaused(_ on: Bool) {
        queue.async {
            guard self.pausedNow != on else { return }
            self.pausedNow = on
            if on { self.timeline.pause() } else { self.timeline.resume() }
            DrishCameraLog.note("[Camera] writer \(on ? "paused" : "resumed") offset=\(String(format: "%.2f", self.timeline.offset))s")
        }
    }

    /// The pause offset as a CMTime in `time`'s timescale.
    private static func shift(_ offset: Double, like time: CMTime) -> CMTime {
        CMTime(seconds: offset, preferredTimescale: max(time.timescale, 600))
    }

    /// Same sample, `offset` seconds earlier (pause); 0 = untouched.
    private static func retimed(_ sample: CMSampleBuffer, offset: Double, original: CMTime) -> CMSampleBuffer? {
        guard offset > 0 else { return sample }
        let shift = Self.shift(offset, like: original)
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(count, 1))
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
        for index in timings.indices {
            timings[index].presentationTimeStamp = CMTimeSubtract(timings[index].presentationTimeStamp, shift)
            if timings[index].decodeTimeStamp.isValid {
                timings[index].decodeTimeStamp = CMTimeSubtract(timings[index].decodeTimeStamp, shift)
            }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timings, sampleBufferOut: &out)
        return out
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { appendVideo(sampleBuffer) } else { appendAudio(sampleBuffer) }
    }

    /// Opens the file and its encoder now, before the first frame: it can take
    /// a second, and the frames of that second would be lost.
    func prepare() { queue.async { if !self.finishing { _ = self.open() } } }

    /// Writer queue: the file is open (or was already). False = it can't be.
    private func open() -> Bool {
        guard !failed else { return false }
        if writer.status == .unknown, !writer.startWriting() {
            failed = true
            DrishCameraLog.note("[Camera] writer failed to start: \(writer.error?.localizedDescription ?? "unknown")")
            onFailed()
            return false
        }
        return true
    }

    /// Writer queue only (the capture delegate, or the Simulator self-test).
    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        guard !finishing, !failed else { return }
        let sourceTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !started, let gate {
            guard open(), gate.admits(url.lastPathComponent, at: sourceTime.seconds) else { return }
        }
        guard let outSeconds = timeline.video(sourceTime.seconds) else { return }
        do {
            if !started {
                guard open() else { return }
                firstTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                writer.startSession(atSourceTime: firstTime)
                started = true
                DrishCameraLog.note("[Camera] writer started")
                onStarted()
            }
            if writer.status == .failed {
                failed = true
                DrishCameraLog.note("[Camera] writer failed: \(writer.error?.localizedDescription ?? "unknown")")
                onFailed()
                return
            }
            if let mark = flipMark {
                flipMark = nil
                DrishCameraLog.note("[Camera] live flip: first new-camera frame after \(Int((CFAbsoluteTimeGetCurrent() - mark) * 1000)) ms")
            }
            guard videoIn.isReadyForMoreMediaData else { return }
            _ = outSeconds
            if let sample = Self.retimed(sampleBuffer, offset: timeline.offset, original: sourceTime) {
                videoIn.append(sample)
            }
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard !finishing, !failed, started, let audioIn, audioIn.isReadyForMoreMediaData else { return }
        let sourceTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard timeline.audio(sourceTime.seconds) != nil,
              let sample = Self.retimed(sampleBuffer, offset: timeline.offset, original: sourceTime) else { return }
        audioIn.append(sample)
    }

    func finish(_ done: @escaping @Sendable (URL?) -> Void) {
        queue.async {
            self.finishing = true
            guard self.started else {
                self.writer.cancelWriting()
                done(nil)
                return
            }
            self.videoIn.markAsFinished()
            self.audioIn?.markAsFinished()
            self.writer.finishWriting {
                let ok = self.writer.status == .completed
                DrishCameraLog.note("[Camera] writer finished ok=\(ok) \(self.writer.error?.localizedDescription ?? "")")
                done(ok ? self.url : nil)
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// DRISH_DEBUG_WRITER_TEST=1: the Simulator has no camera, so the flip-safe
/// writer is fed synthetic frames: 2 s portrait 1080×1920, a 0.3 s gap and a
/// size change (as a front/back flip), 2 s more; then the file's duration is
/// checked and printed ("[WriterTest] …").
enum DrishCameraWriterSelfTest {
    private static func sample(_ w: Int, _ h: Int, _ shade: UInt8, at t: Double) -> CMSampleBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) { memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(buffer) * h) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }

    /// Two files of one take whose second camera wakes 1 s late: both must
    /// start on the same moment and end up the same length ("[GateTest] …").
    static func runTogether() {
        let gate = DrishStartGate(count: 2)
        let dir = FileManager.default.temporaryDirectory
        let writers = [0, 1].compactMap { index in
            DrishCameraWriter(url: dir.appendingPathComponent("drish-gate-test-\(index)-\(UUID().uuidString).mov"),
                              width: 1080, height: 1920, audio: false, hevc: false, gate: gate,
                              started: {}, failed: { print("[GateTest] FAILED to start") })
        }
        guard writers.count == 2 else { print("[GateTest] could not create writers"); return }
        for writer in writers { writer.prepare() }
        DispatchQueue.global().async {
            for i in 0..<90 {
                for (index, writer) in writers.enumerated() where index == 0 || i >= 30 {
                    guard let frame = sample(1080, 1920, UInt8(40 + i), at: Double(i) / 30 + Double(index) * 0.01) else { continue }
                    writer.queue.sync { writer.appendVideo(frame) }
                }
                Thread.sleep(forTimeInterval: 1.0 / 30)
            }
            let results = DrishDirectorResults(), group = DispatchGroup()
            for (role, writer) in zip([DrishDirectorRole.wide, .front], writers) {
                group.enter()
                writer.finish { url in results.set(role, url, start: writer.firstTime); group.leave() }
            }
            group.notify(queue: .global()) {
                Task {
                    var seconds: [Double] = []
                    for url in results.all.values { seconds.append((try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0) }
                    let starts = Array(results.starts.values)
                    let ok = seconds.count == 2 && abs(seconds[0] - seconds[1]) < 0.05 && seconds[0] > 1.8
                        && starts.count == 2 && abs(starts[0] - starts[1]) < 0.04
                    print("[GateTest] \(ok ? "OK" : "FAIL") lengths=\(seconds) starts=\(starts)")
                }
            }
        }
    }

    static func run() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("drish-writer-test-\(UUID().uuidString).mov")
        let started = DrishDirectorResults()
        guard let writer = DrishCameraWriter(url: url, width: 1080, height: 1920, audio: false, hevc: false,
                                            started: { print("[WriterTest] started") },
                                            failed: { print("[WriterTest] FAILED to start") }) else {
            print("[WriterTest] could not create writer"); return
        }
        _ = started
        writer.queue.async {
            var t = 0.0
            func frame(_ w: Int, _ h: Int, _ shade: UInt8) {
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer)
                guard let buffer else { return }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(buffer) * h)
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                                presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600),
                                                decodeTimeStamp: .invalid)
                var sample: CMSampleBuffer?
                if let format {
                    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                             sampleTiming: &timing, sampleBufferOut: &sample)
                }
                if let sample { writer.appendVideo(sample) }
                t += 1.0 / 30
                Thread.sleep(forTimeInterval: 1.0 / 60)
            }
            for i in 0..<60 { frame(1080, 1920, UInt8(40 + i)) }
            writer.markFlip()
            t += 0.3                                   // the swap gap
            for i in 0..<60 { frame(1080, 1440, UInt8(160 - i)) }   // other camera, other size
            writer.finish { result in
                guard let result else { print("[WriterTest] FAILED: no file"); return }
                Task {
                    let duration = (try? await AVURLAsset(url: result).load(.duration).seconds) ?? 0
                    let size = (try? result.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    print("[WriterTest] OK file=\(result.lastPathComponent) duration=\(String(format: "%.2f", duration))s bytes=\(size)")
                }
            }
        }
    }
}
#endif

// MARK: - Worker (session queue only)

extension DrishCameraWorker {
    func specialCaps(front: Bool) -> DrishSpecialCaps {
        var caps = DrishSpecialCaps()
        guard let device = videoInput?.device else { return caps }
        caps.aperture = device.lensAperture
        caps.slomo = [DrishVideoQuality.slow120, .slow240].filter { Self.videoFormat(device, $0, hdr: false) != nil }
        if #available(iOS 26.0, *) {
            caps.cinematic = !front && device.formats.contains { $0.isCinematicVideoCaptureSupported }
        }
        return caps
    }

    private func locked(_ body: (AVCaptureDevice) -> Void) {
        guard let device = videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
        body(device)
        device.unlockForConfiguration()
    }

    private static func area(_ format: AVCaptureDevice.Format) -> Int {
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return Int(d.width) * Int(d.height)
    }

    /// Cinematic on: a cinematic-capable format + the input switch. Returns ƒ.
    func setCinematic(_ on: Bool) -> Float? {
        guard #available(iOS 26.0, *), let input = videoInput else { return nil }
        guard on else {
            guard cinematicOn else { return nil }
            cinematicOn = false
            session.beginConfiguration()
            input.isCinematicVideoCaptureEnabled = false
            session.commitConfiguration()
            return nil
        }
        let device = input.device
        if !device.activeFormat.isCinematicVideoCaptureSupported,
           let format = device.formats.filter({ $0.isCinematicVideoCaptureSupported })
            .min(by: { abs(Self.area($0) - 1920 * 1080) < abs(Self.area($1) - 1920 * 1080) }) {
            session.beginConfiguration()
            locked { $0.activeFormat = format }
            session.commitConfiguration()
        }
        session.beginConfiguration()
        if input.isCinematicVideoCaptureSupported { input.isCinematicVideoCaptureEnabled = true }
        session.commitConfiguration()
        cinematicOn = input.isCinematicVideoCaptureEnabled
        DrishCameraLog.note("[Camera] cinematic=\(cinematicOn) aperture=\(cinematicOn ? input.simulatedAperture : 0)")
        return cinematicOn ? input.simulatedAperture : nil
    }

    /// Cinematic tap: rack focus to that point. False = not in Cinematic.
    func cinematicFocus(at point: CGPoint) -> Bool {
        guard cinematicOn, #available(iOS 26.0, *) else { return false }
        locked { $0.setCinematicVideoTrackingFocus(at: point, focusMode: .strong) }
        return true
    }

    /// Too dark for a clean photo (ISO near the top, slow shutter).
    func needsLight() -> Bool {
        guard let device = videoInput?.device, session.isRunning else { return false }
        let format = device.activeFormat
        return device.iso >= format.maxISO * 0.8 && device.exposureDuration.seconds >= 1.0 / 40
    }

    // MARK: Continuous-flip recording

    /// VIDEO selected: attach the data outputs (and mic) now, no writer yet.
    func prepareVideo(audio: Bool, stabilization: AVCaptureVideoStabilizationMode = DrishCameraWorker.lowLatencyStabilization) {
        micWanted = audio   // also mid-finish: the take's end stops the flow if PHOTO
        guard writer == nil, let device = videoInput?.device else { return }
        // VIDEO / SLO-MO attach the mic up front. Leaving VIDEO only stops its
        // flow (connection off): removing it was one more pipeline rebuild per
        // switch, and the next VIDEO / PHOTO hold had to add it cold again. The
        // mic leaves the session when the camera closes (stopRunning).
        if videoPrepared && audioDataOutput != nil { setMicFlow(audio) }
        if videoPrepared && audioDataOutput == nil && audio { addPreparedAudio() }
        if audio { prewarmOtherCamera(front: device.position == .front) }
        if videoPrepared {
            matchRecorderPixelFormat()
            // Mode or format change, not a record start: stabilisation follows the format.
            writerStabilization = stabilization
            orientWriter(angle: 90)
            return
        }
        let start = CFAbsoluteTimeGetCurrent()
        let analyzer = router.analyzer
        setAnalyzer(nil, front: device.position == .front)
        if audio { attachAudio() }
        writerStabilization = stabilization
        session.beginConfiguration()
        addRecorderVideoOutput(device)
        if audio {
            let sound = AVCaptureAudioDataOutput()
            if session.canAddOutput(sound) { session.addOutput(sound); audioDataOutput = sound }
        }
        session.commitConfiguration()
        recorderOutputAttached()
        audioDataOutput?.setSampleBufferDelegate(router, queue: router.queue)
        router.analyzer = analyzer
        DrishCameraLog.note("[Camera] recorder prepared late audio=\(audioDataOutput != nil) \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000)) ms")
    }

    /// The recorder's frame output (inside the caller's begin / commit).
    func addRecorderVideoOutput(_ device: AVCaptureDevice) {
        guard videoDataOutput == nil else { return }
        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = false
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Self.recorderPixelFormat(device)]
        if session.canAddOutput(video) { session.addOutput(video); videoDataOutput = video }
    }

    /// After the commit: frames to the router, upright and unmirrored, so a
    /// record start touches nothing.
    func recorderOutputAttached() {
        videoDataOutput?.setSampleBufferDelegate(router, queue: router.queue)
        videoPrepared = videoDataOutput != nil
        orientWriter(angle: 90)
    }

    /// 10-bit frames for an HDR (HLG) format, else 8-bit 4:2:0.
    static func recorderPixelFormat(_ device: AVCaptureDevice) -> OSType {
        isTenBit(device.activeFormat) && device.activeColorSpace == .HLG_BT2020
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// The prepared recorder output follows a format change (SDR ⇄ HDR).
    func matchRecorderPixelFormat() {
        guard let video = videoDataOutput, writer == nil, let device = videoInput?.device else { return }
        let wanted = Self.recorderPixelFormat(device)
        let current = (video.videoSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
        guard current != wanted, video.availableVideoPixelFormatTypes.contains(wanted) else { return }
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: wanted]
        DrishCameraLog.note("[Quality] recorder pixel format \(wanted == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? "8-bit" : "10-bit")")
    }

    /// VIDEO: the other camera's input made and its format set ahead, so a flip
    /// is one begin/commit with no input creation or format change in it.
    func prewarmOtherCamera(front: Bool) {
        let other = !front
        guard cachedInputs[other] == nil, let device = Self.device(front: other),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        cachedInputs[other] = input
        Self.pickFormat(device, targetMP: photoTargetMP)
        DrishCameraLog.note("[Camera] other camera prewarmed front=\(other)")
    }

    /// Mic + audio output onto the already-attached recorder (video output untouched).
    func addPreparedAudio() {
        guard audioDataOutput == nil else { return }
        attachAudio()
        session.beginConfiguration()
        let sound = AVCaptureAudioDataOutput()
        if session.canAddOutput(sound) { session.addOutput(sound); audioDataOutput = sound }
        session.commitConfiguration()
        audioDataOutput?.setSampleBufferDelegate(router, queue: router.queue)
        DrishCameraLog.note("[Camera] mic attached (\(audioDataOutput != nil))")
    }

    /// The attached mic's samples flow (VIDEO, a take) or not (PHOTO).
    /// A connection switch, not a session change.
    func setMicFlow(_ on: Bool) {
        guard let connection = audioDataOutput?.connection(with: .audio), connection.isEnabled != on else { return }
        connection.isEnabled = on
        DrishCameraLog.note("[Camera] mic flow \(on ? "on" : "off")")
    }

    func dropPreparedAudio() {
        guard let sound = audioDataOutput, writer == nil else { return }
        sound.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        session.removeOutput(sound)
        session.commitConfiguration()
        audioDataOutput = nil
        detachAudio()
        DrishCameraLog.note("[Camera] mic detached (PHOTO)")
    }

    /// Leaving VIDEO (or closing): outputs and mic go.
    func unprepareVideo() {
        guard videoPrepared, writer == nil else { return }
        router.analyzer = nil
        videoDataOutput?.setSampleBufferDelegate(nil, queue: nil)
        audioDataOutput?.setSampleBufferDelegate(nil, queue: nil)
        session.beginConfiguration()
        if let video = videoDataOutput { session.removeOutput(video) }
        if let sound = audioDataOutput { session.removeOutput(sound) }
        session.commitConfiguration()
        videoDataOutput = nil
        audioDataOutput = nil
        videoPrepared = false
        detachAudio()
    }

    /// `aspect`: the file's width ÷ height (the frame ratio; nil = the format's own).
    func startWriterRecording(to url: URL, angle: CGFloat, audio: Bool, torch: Bool = false, aspect: CGFloat? = nil,
                              stabilization: AVCaptureVideoStabilizationMode,
                              started: @escaping @Sendable () -> Void, failed: @escaping @Sendable () -> Void,
                              finished: @escaping @Sendable (URL?) -> Void) -> Bool {
        guard session.isRunning, writer == nil, let device = videoInput?.device else {
            DrishCameraLog.note("[Camera] writer not started: running=\(session.isRunning) busy=\(writer != nil)")
            return false
        }
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        // Frames are upright for the capture angle: portrait (90 / 270) or sideways (0 / 180).
        let landscape = abs(angle) < 1 || abs(angle - 180) < 1
        let long = Int(max(dims.width, dims.height)), short = Int(min(dims.width, dims.height))
        let sourceW = landscape ? long : short, sourceH = landscape ? short : long
        // A PHOTO-format hold (4:3, up to 4032×3024 frames): the clip is scaled
        // to a 1920 long side; real VIDEO formats keep their size. The ratio
        // crops the centre (the writer's aspect-fill scaling does the cut).
        let size = DrishCameraCrop.outputSize(sourceWidth: sourceW, sourceHeight: sourceH,
                                             aspect: aspect ?? CGFloat(sourceW) / CGFloat(sourceH),
                                             maxLong: videoRequest == nil ? 1920 : long)
        var width = size.width, height = size.height
        // VIDEO on the chat's shared 1920×1440 stream: keep the quality's promise
        // on the short side too (square 1080×1080, not 1440×1440).
        if let request = videoRequest {
            let capShort = Int(min(request.quality.width, request.quality.height))
            let short = min(width, height)
            if short > capShort {
                let scale = Double(capShort) / Double(short)
                width = Int((Double(width) * scale).rounded()) / 2 * 2
                height = Int((Double(height) * scale).rounded()) / 2 * 2
            }
        }
        let minFrame = device.activeVideoMinFrameDuration.seconds
        let fps = minFrame > 0 ? Int((1 / minFrame).rounded()) : 30
        // Every take goes through the prepared outputs (the router): a cold
        // start attaches them first, a PHOTO hold adds the mic first, so the
        // writer is made knowing the real audio layout (stereo / mono).
        if !videoPrepared {
            DrishCameraLog.note("[Camera] record start: cold (outputs attached now)")
            prepareVideo(audio: audio, stabilization: stabilization)
        } else if audio && audioDataOutput == nil {
            // PHOTO hold: the one cold step is adding the mic (the model covers it with a still).
            addPreparedAudio()
            DrishCameraLog.note("[Camera] record start: mic attached cold (PHOTO hold)")
        } else if audio {
            setMicFlow(true)   // attached earlier (a VIDEO visit): no session change
        }
        guard videoPrepared, let video = videoDataOutput else {
            DrishCameraLog.note("[Camera] writer not started: no recorder output")
            return false
        }
        matchRecorderPixelFormat()
        let tenBitFrames = (video.videoSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
            == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let hdr = device.activeColorSpace == .HLG_BT2020 && tenBitFrames
        // Audio as the mic really delivers it (stereo where offered).
        let audioSettings = audio ? audioDataOutput?.recommendedAudioSettingsForAssetWriter(writingTo: .mov) : nil
        if torch, device.hasTorch, device.isTorchModeSupported(.on), (try? device.lockForConfiguration()) != nil {
            device.torchMode = .on
            device.unlockForConfiguration()
            torchOn = true
        }
        guard let writer = DrishCameraWriter(url: url, width: width, height: height, audio: audio && audioDataOutput != nil,
                                            hevc: true, fps: fps, hdr: hdr, audioSettings: audioSettings,
                                            started: started, failed: failed) else { return false }
        writerFinished = finished
        if writerStabilization != stabilization {
            writerStabilization = stabilization
            orientWriter(angle: angle)
        }
        let stab = Self.resolvedStabilization(stabilization, device: device)
        DrishCameraLog.note("[Quality] record \(writer.summary) stab=\(stab.rawValue) front=\(device.position == .front)")
        self.writer = writer
        if let connection = video.connection(with: .video), connection.videoRotationAngle != angle,
           connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle   // data output only: the preview is untouched
        }
        router.writer = writer
        DrishCameraLog.note("[Camera] record start: session changes 0 (warm)")
        return true
    }

    /// Upright, unmirrored file frames (the front PREVIEW stays mirrored).
    func orientWriter(_ output: AVCaptureVideoDataOutput? = nil, angle: CGFloat) {
        guard let connection = (output ?? videoDataOutput)?.connection(with: .video) else { return }
        if connection.videoRotationAngle != angle, connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        if connection.isVideoMirroringSupported, connection.automaticallyAdjustsVideoMirroring || connection.isVideoMirrored {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported {
            let mode = Self.resolvedStabilization(writerStabilization, device: videoInput?.device)
            if connection.preferredVideoStabilizationMode != mode { connection.preferredVideoStabilizationMode = mode }
        }
    }

    /// Flip mid-take: swap the camera input; the writer and the mic keep going.
    func flipWhileRecording(front: Bool, angle: CGFloat) -> DrishCameraConfig? {
        let start = CFAbsoluteTimeGetCurrent()
        let built = configure(front: front, recorderAngle: angle)
        writer?.markFlip()   // measures reconfigure → first frame of the new camera
        DrishCameraLog.note("[Camera] live flip reconfigure \(Int((CFAbsoluteTimeGetCurrent() - start) * 1000)) ms front=\(front)")
        return built
    }

    func stopWriterRecording() {
        guard let writer else { return }
        router.writer = nil   // stop appending before the file is closed
        writer.finish { [weak self] url in
            guard let self else { return }
            self.queue.async {
                if self.torchOn, let device = self.videoInput?.device, (try? device.lockForConfiguration()) != nil {
                    device.torchMode = .off
                    device.unlockForConfiguration()
                }
                self.torchOn = false
                if self.videoPrepared {
                    // Stay warm for the next take; a PHOTO hold's mic stops flowing.
                    self.writer = nil
                    if !self.session.isRunning {
                        self.dropPreparedAudio()   // closed mid-take: the mic and the audio category go now
                    } else if !self.micWanted {
                        self.setMicFlow(false)
                    }
                } else {
                    self.session.beginConfiguration()
                    if let video = self.videoDataOutput { self.session.removeOutput(video) }
                    if let sound = self.audioDataOutput { self.session.removeOutput(sound) }
                    self.session.commitConfiguration()
                    self.videoDataOutput = nil
                    self.audioDataOutput = nil
                    self.writer = nil
                    self.detachAudio()
                }
                let finished = self.writerFinished
                self.writerFinished = nil
                finished?(url)
            }
        }
    }
}

// MARK: - Edge fades

/// Soft darkening toward the screen edge so controls read on any scene.
/// Deliberately no material: a backdrop blur over the live
/// video is re-sampled by the render server on every camera frame (two big
/// regions, ~1/2 of the screen), a constant GPU cost in Low Power Mode; a
/// static scrim costs nothing per frame.
struct DrishCameraEdgeFade: View {
    let top: Bool

    var body: some View {
        let start: UnitPoint = top ? .top : .bottom, end: UnitPoint = top ? .bottom : .top
        LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.2), .clear], startPoint: start, endPoint: end)
    }
}

#endif
