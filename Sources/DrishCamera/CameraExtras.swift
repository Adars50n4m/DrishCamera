#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// The chat camera's extras:
//   • Frame ratio 3:4 · 9:16 · 1:1 · 16:9 (preview + saved photo / video)
//   • Recording: pause / resume, a timer that counts recorded time, zoom and
//     lens stops, flip, torch, tap to focus / AE-AF lock, a still while
//     recording, hold-to-record with slide-to-lock, the 60 s limit with a
//     last-10-seconds warning, calls and other interruptions save the clip.
//   • Basics drawer: timer, grid, front mirror, HDR / night (where the camera
//     has them), exposure.
// ─────────────────────────────────────────────────────────────────────────────

/// Drawer switches the camera supports (session queue → main).
struct DrishBasicsCaps: Equatable, Sendable {
    /// Extended dynamic range video on this format.
    var videoHDR = false
    /// Low-light boost / low-light noise reduction.
    var night = false
}

// MARK: - Worker (session queue)

extension DrishCameraWorker {
    func setTorch(_ on: Bool) {
        guard let device = videoInput?.device, device.hasTorch, device.isTorchModeSupported(on ? .on : .off),
              (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
        torchOn = on
    }

    /// HDR video and the night boost on the active format; returns what exists.
    /// `apply` = false (`.pro`: its Pro panel owns HDR) only reports.
    func applyBasics(hdr: Bool, night: Bool, apply: Bool = true) -> DrishBasicsCaps {
        var caps = DrishBasicsCaps()
        guard let device = videoInput?.device else { return caps }
        let video = videoRequest != nil
        caps.videoHDR = video && device.activeFormat.isVideoHDRSupported
        caps.night = device.isLowLightBoostSupported
        #if compiler(>=6.4)   // the iOS 27 SDK (Xcode 27); older Xcodes build without it
        if #available(iOS 27.0, *), let connection = videoDataOutput?.connection(with: .video),
           connection.isLowLightVideoNoiseReductionSupported {
            caps.night = true
            if apply, connection.automaticallyEnablesLowLightVideoNoiseReduction != night {
                connection.automaticallyEnablesLowLightVideoNoiseReduction = night
            }
        }
        #endif
        guard apply, (try? device.lockForConfiguration()) != nil else { return caps }
        // Only what really changes is written: each of these restarts the stream
        // (PHOTO ⇄ VIDEO used to flip the HDR switch every time).
        if device.activeFormat.isVideoHDRSupported {
            if video || sharesPhotoFormatForVideo {
                // VIDEO (and PHOTO on the chat's shared stream, so a switch changes
                // nothing): the drawer's HDR switch decides.
                if device.automaticallyAdjustsVideoHDREnabled { device.automaticallyAdjustsVideoHDREnabled = false }
                if device.isVideoHDREnabled != hdr { device.isVideoHDREnabled = hdr }
            } else if !device.automaticallyAdjustsVideoHDREnabled {
                device.automaticallyAdjustsVideoHDREnabled = true   // PHOTO: the system's own choice
            }
        }
        if device.isLowLightBoostSupported, device.automaticallyEnablesLowLightBoostWhenAvailable != night {
            device.automaticallyEnablesLowLightBoostWhenAvailable = night
        }
        device.unlockForConfiguration()
        return caps
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Simulator feed: the real writer on synthetic frames (no device, no mic).
    func startSyntheticRecording(to url: URL, width: Int, height: Int,
                                 started: @escaping @Sendable () -> Void, failed: @escaping @Sendable () -> Void,
                                 finished: @escaping @Sendable (URL?) -> Void) -> Bool {
        guard writer == nil, let made = DrishCameraWriter(url: url, width: width, height: height, audio: false, hevc: true,
                                                         fps: 30, started: started, failed: failed) else { return false }
        writerFinished = finished
        writer = made
        router.writer = made
        return true
    }
    #endif
}

// MARK: - Model

extension DrishCameraModel {
    static var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    // MARK: Ratio

    /// The choices for the current mode (VIDEO has no 3:4).
    var ratioChoices: [DrishCameraRatio] {
        mode == .video && special == nil ? DrishCameraRatio.videoChoices : DrishCameraRatio.photoChoices
    }

    /// Ratio applies to PHOTO / VIDEO on one camera (not Director, Slo-mo, Cinematic).
    var ratioApplies: Bool {
        features.ratios && director == nil && special == nil
    }

    /// The ratio the capture uses (9:16 where the ratio doesn't apply).
    var effectiveRatio: DrishCameraRatio {
        guard ratioApplies else { return mode == .video ? .nineSixteen : .threeFour }
        // Always one of this mode's choices (VIDEO has no 3:4).
        return ratioChoices.contains(ratio) ? ratio : (ratioChoices.first ?? ratio)
    }

    /// Where the live preview sits (screen points).
    var previewRect: CGRect {
        guard features.ratios, director == nil else { return CGRect(origin: .zero, size: screen) }
        if special == .slomo || special == .cinematic { return CGRect(origin: .zero, size: screen) }
        return DrishCameraCrop.previewFrame(screen: screen, ratio: effectiveRatio)
    }

    /// The live preview's fixed size: the whole stream (portrait), screen-wide.
    var previewBase: CGSize { DrishCameraCrop.previewBase(screenWidth: screen.width, streamAspect: streamAspect) }

    /// Scale that fills `previewRect` with `previewBase` (= aspect fill, centred).
    var previewScale: CGFloat { DrishCameraCrop.fillScale(base: previewBase, frame: previewRect.size) }

    /// A point in the preview frame (the clip) → the preview layer's own point.
    func previewLayerPoint(_ point: CGPoint) -> CGPoint {
        DrishCameraCrop.layerPoint(point, frame: previewRect.size, base: previewBase)
    }

    /// A new stream shape (flip, a pro format change): no animation.
    func setStreamAspect(_ aspect: CGFloat) {
        guard aspect > 0, abs(aspect - streamAspect) > 0.001 else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { streamAspect = aspect }
    }

    private var ratioKey: String { mode == .video && special == nil ? "drish.camera.ratio.video" : "drish.camera.ratio.photo" }

    /// The current mode's remembered ratio (on a mode change).
    func loadRatio() {
        let saved = DrishCameraRatio(rawValue: UserDefaults.standard.string(forKey: ratioKey) ?? "")
        let fallback: DrishCameraRatio = mode == .video && special == nil ? .nineSixteen : .threeFour
        let next = saved.flatMap { ratioChoices.contains($0) ? $0 : nil } ?? fallback
        if next != ratio { ratio = next }
    }

    /// The ratio chip: next shape, a still over the preview while it reframes.
    func cycleRatio() {
        guard ratioApplies, !recordingNow, countdown == nil else { return }
        tick()
        let next = effectiveRatio.next(in: ratioChoices)
        UserDefaults.standard.set(next.rawValue, forKey: ratioKey)
        perfStart("ratio → \(next.rawValue)")
        // The preview layer only changes its frame (same session, same stream):
        // no still is held over it, the live picture reframes under the spring.
        withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { ratio = next }
        perfEnd()
    }

    /// The still settings at the moment of the shutter.
    func stillJob(name: String) -> DrishStillJob {
        var job = DrishStillJob(ratio: effectiveRatio)
        job.mirror = front && mirrorFront
        job.heif = pro.heif
        job.name = name
        return job
    }

    /// Writer frame size for the take: the source cropped to the ratio.
    func writerAspect(angle: CGFloat) -> CGFloat? {
        guard ratioApplies else { return nil }
        let landscape = abs(angle) < 1 || abs(angle - 180) < 1
        return effectiveRatio.aspect(landscape: landscape)
    }

    // MARK: Basics drawer

    func cycleTimerSetting() { cycleTimer() }

    func toggleGrid() { tick(); grid.toggle() }

    func toggleMirror() { tick(); mirrorFront.toggle() }

    func toggleHDR() {
        tick()
        hdrOn.toggle()
        applyBasicsNow()
    }

    func toggleNight() {
        tick()
        nightOn.toggle()
        applyBasicsNow()
    }

    func applyBasicsNow() {
        guard !simulated, director == nil else {
            if simulated { basics = DrishBasicsCaps(videoHDR: true, night: false) }
            return
        }
        let worker = self.worker, hdr = hdrOn, night = nightOn, apply = features.basicsDrawer
        worker.queue.async {
            let caps = worker.applyBasics(hdr: hdr, night: night, apply: apply)
            Task { @MainActor [weak self] in
                guard let self, self.basics != caps else { return }
                self.basics = caps
            }
        }
    }

    /// Exposure compensation (the drawer slider), in EV.
    func setExposure(_ value: Float) {
        let stepped = (value * 3).rounded() / 3   // ⅓ EV steps
        guard stepped != pro.bias else { return }
        if (stepped * 3).rounded() != (pro.bias * 3).rounded() { tick() }
        setBias(stepped)
    }

    // MARK: Recording extras

    /// The recorded-time clock is running (or paused) for this take.
    var recordPaused: Bool { clock.state == .paused }

    /// Pause / resume works on single-camera takes (the writer).
    var canPause: Bool { recording && director == nil && (writerRecording || simulated) }

    func togglePause() {
        guard canPause else { return }
        let now = Self.now
        if clock.state == .recording {
            guard clock.pause(at: now) else { return }
            haptic(.medium)
            crumb("record pause")
            let worker = self.worker
            worker.queue.async { worker.writer?.setPaused(true) }
            stopAudioMeter()
        } else if clock.state == .paused {
            guard clock.resume(at: now) else {
                showToast("This video has reached its maximum length.")
                return
            }
            haptic(.medium)
            crumb("record resume")
            let worker = self.worker
            worker.queue.async { worker.writer?.setPaused(false) }
            startAudioMeter()
        }
    }

    /// Torch on / off while recording (back camera with a torch).
    var torchAvailableNow: Bool { config?.torch == true && director == nil }

    func toggleTorchWhileRecording() {
        guard recordingNow, torchAvailableNow else { return }
        tick()
        torchLive.toggle()
        guard !simulated else { return }
        let worker = self.worker, on = torchLive
        worker.queue.async { worker.setTorch(on) }
    }

    /// A still in the middle of a take: saved with the clip.
    func snapshotWhileRecording() {
        guard recording, director == nil else { return }
        haptic(.light)
        cameraSound(1108)
        shutterBlink()
        let job = stillJob(name: "Photo")
        let landed: @Sendable (URL?) -> Void = { url in
            Task { @MainActor [weak self] in
                guard let self, let url else { return }
                let out = await DrishStillProcessor.process(url, job: job) ?? url
                self.snapshots.append(CameraItem(path: out.path, mime: out.pathExtension == "heic" ? "image/heic" : "image/jpeg",
                                                 name: "Photo.\(out.pathExtension)", type: "image"))
                withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { self.snapshotCount = self.snapshots.count }
            }
        }
        if simulated {
            #if DEBUG && targetEnvironment(simulator)
            if let frame = worker.router.newestRaw, let url = DrishStillProcessor.file(from: frame) { landed(url); return }
            #endif
            landed(DrishCameraSimFeed.renderPhoto(front: front))
            return
        }
        let worker = self.worker, angle = captureAngleNow, heif = pro.heif
        worker.queue.async {
            worker.capturePhoto(flash: .off, angle: angle, mirrored: false, heif: heif, speed: true, megapixels: 12, done: landed)
        }
    }

    /// Clip + the stills taken during it, in that order.
    func takeSnapshots() -> [CameraItem] {
        let shots = snapshots
        snapshots = []
        snapshotCount = 0
        return shots
    }

    /// Recorded time every ¼ s: the last-10-seconds warning and the limit.
    func startClockWatch() {
        clockTask?.cancel()
        warnedLimit = false
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled, self.recording else { return }
                let now = Self.now
                if self.clock.warning(at: now) && !self.warnedLimit {
                    self.warnedLimit = true
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
                if self.clock.reachedLimit(at: now) {
                    DrishCameraLog.note("[Camera] clip limit \(Int(self.clock.limit)) s reached")
                    self.showToast("Videos can be up to \(Self.limitText(self.clock.limit)). Your video was saved.")
                    self.stopRecording()
                    return
                }
            }
        }
    }

    static func limitText(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s % 60 == 0 { return s == 60 ? "1 minute" : "\(s / 60) minutes" }
        return "\(s) seconds"
    }

    /// A call (or Siri, an alarm) took the audio: the take ends and is kept.
    func observeAudioInterruptions() {
        observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                                object: nil, queue: .main) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            MainActor.assumeIsolated {
                guard let self, raw == AVAudioSession.InterruptionType.began.rawValue, self.recordingNow else { return }
                DrishCameraLog.note("[Camera] audio interruption: take saved")
                self.stopRecording()
                self.showToast("Recording stopped by a call. Your video was saved.")
            }
        })
    }

    // MARK: Simulator feed

    func startSyntheticFeedIfAsked() {
        #if DEBUG && targetEnvironment(simulator)
        if synthetic == nil { synthetic = DrishSyntheticFeed(router: worker.router) }
        guard let synthetic else { return }
        simFeedShown = true
        setStreamAspect(CGFloat(synthetic.height) / CGFloat(synthetic.width))
        synthetic.start()
        #endif
    }

    func stopSyntheticFeed() {
        #if DEBUG && targetEnvironment(simulator)
        synthetic?.stop()
        #endif
    }

    #if DEBUG
    /// Simulator screenshots: DRISH_DEBUG_CAMERA_MODE=video,
    /// DRISH_DEBUG_CAMERA_RATIO=1:1, DRISH_DEBUG_CAMERA_PANEL=more
    func applyDebugEnvironment() {
        let env = ProcessInfo.processInfo.environment
        if env["DRISH_DEBUG_CAMERA_MODE"] == "video" {
            mode = .video
            special = nil
            loadRatio()
        }
        if let raw = env["DRISH_DEBUG_CAMERA_RATIO"], let wanted = DrishCameraRatio(rawValue: raw) { ratio = wanted }
        // DRISH_DEBUG_CAMERA_SHOTS=N (+ _FLIP=1, _CLIP=seconds): a scripted session
        // for the Simulator: N photos 0.9 s apart (each flies into the thumbnail),
        // two flips, one clip. [Perf] lines land in Documents/drish-camera.log.
        if let raw = env["DRISH_DEBUG_CAMERA_SHOTS"], let shots = Int(raw) {
            let flips = env["DRISH_DEBUG_CAMERA_FLIP"] != nil
            let clip = Double(env["DRISH_DEBUG_CAMERA_CLIP"] ?? "")
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                for _ in 0..<shots {
                    self?.takePhoto()
                    try? await Task.sleep(nanoseconds: 900_000_000)
                }
                if flips {
                    self?.flip()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    self?.flip()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
                if let clip {
                    self?.beginRecording(locked: true)
                    try? await Task.sleep(nanoseconds: UInt64(clip * 1_000_000_000))
                    self?.stopRecording()
                }
                print("[CameraScript] done pending=\(self?.pendingSend.count ?? -1)")
            }
        }
        // DRISH_DEBUG_CAMERA_MODES=N (+ _RATIOS=1): N rounds of VIDEO → PHOTO (and a
        // ratio step after each), 1.2 s apart, each switch's main-thread time in
        // the log (mode-switch smoothness).
        if let raw = env["DRISH_DEBUG_CAMERA_MODES"], let rounds = Int(raw) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                let ratios = env["DRISH_DEBUG_CAMERA_RATIOS"] != nil
                for _ in 0..<rounds {
                    for next in [DrishCameraCarousel.video, .photo] {
                        guard let self, self.carouselModes.contains(next) else { continue }
                        let started = CFAbsoluteTimeGetCurrent()
                        self.selectCarousel(next)
                        let call = CFAbsoluteTimeGetCurrent() - started
                        await Task.yield()
                        DrishCameraLog.note("[Perf] sim mode → \(next.short) main \(Int(call * 1000)) ms (+turn \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms)")
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        if ratios {
                            let began = CFAbsoluteTimeGetCurrent()
                            self.cycleRatio()
                            DrishCameraLog.note("[Perf] sim ratio → \(self.ratio.rawValue) main \(Int((CFAbsoluteTimeGetCurrent() - began) * 1000)) ms")
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                        }
                    }
                }
                print("[CameraScript] modes done")
            }
        }
        if env["DRISH_DEBUG_CAMERA_PANEL"] == "more" { moreOpen = true }
    }
    #endif

    var syntheticFeedOn: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return synthetic != nil
        #else
        return false
        #endif
    }
}

// MARK: - UI pieces

/// Top-bar ratio chip ("3:4"): tap for the next shape.
struct DrishRatioChip: View {
    let ratio: DrishCameraRatio
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2.5)
                    .stroke(Color.white, lineWidth: 1.6)
                    .frame(width: ratio.portraitAspect >= 1 ? 14 : 14 * ratio.portraitAspect,
                           height: ratio.portraitAspect >= 1 ? 14 / ratio.portraitAspect : 14)
                    .frame(width: 15, height: 15)
                Text(ratio.title)
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 38)
            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.34, dampingFraction: 0.68), value: ratio)
        .accessibilityLabel("Frame \(ratio.spoken)")
        .accessibilityHint("Changes the photo and video shape")
        .accessibilityIdentifier("drish-camera-ratio")
    }
}

/// The ⋯ drawer under the top bar: timer, grid, mirror, HDR, night, exposure.
struct DrishCameraBasicsDrawer: View {
    let model: DrishCameraModel
    let accent: Color

    var body: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip(model.timer == .off ? "Timer Off" : "Timer \(model.timer.rawValue)s", "timer",
                         on: model.timer != .off, id: "drish-camera-drawer-timer") { model.cycleTimer() }
                    chip("Grid", "grid", on: model.grid, id: "drish-camera-drawer-grid") { model.toggleGrid() }
                    chip("Mirror Front", "arrow.left.and.right.righttriangle.left.righttriangle.right",
                         on: model.mirrorFront, id: "drish-camera-drawer-mirror") { model.toggleMirror() }
                    if model.mode == .photo || model.basics.videoHDR {
                        chip(model.hdrOn ? "HDR Auto" : "HDR Off", "circle.lefthalf.filled.righthalf.striped.horizontal",
                             on: model.hdrOn, id: "drish-camera-drawer-hdr") { model.toggleHDR() }
                    }
                    if model.basics.night {
                        chip(model.nightOn ? "Night Auto" : "Night Off", "moon.stars",
                             on: model.nightOn, id: "drish-camera-drawer-night") { model.toggleNight() }
                    }
                }
                .padding(.horizontal, 2)
            }
            HStack(spacing: 10) {
                Image(systemName: "plusminus.circle").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Slider(value: Binding(get: { Double(model.pro.bias) }, set: { model.setExposure(Float($0)) }),
                       in: -2...2)
                    .tint(accent)
                    .accessibilityLabel("Exposure")
                    .accessibilityValue(String(format: "%+.1f", model.pro.bias))
                    .accessibilityIdentifier("drish-camera-drawer-exposure")
                Text(String(format: "%+.1f", model.pro.bias))
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 34)
                    .onTapGesture(count: 2) { model.setExposure(0) }
            }
        }
        .padding(12)
        .background { RoundedRectangle(cornerRadius: 24).fill(Color.black.opacity(0.25)).drishGlass(tint: .dark, cornerRadius: 24) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera-drawer")
    }

    private func chip(_ title: String, _ symbol: String, on: Bool, id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold)).fixedSize()
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background { Capsule().fill(on ? accent : Color.white.opacity(0.12)) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(on ? "On" : "Off")
        .accessibilityIdentifier(id)
    }
}

#endif
