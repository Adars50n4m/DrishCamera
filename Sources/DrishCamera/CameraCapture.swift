#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import AVFoundation
import CoreImage
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// The capture flow. Like iPhone Camera, a capture never
// opens full screen: a short blink, the frame shrinks into the round thumbnail
// at the bottom left, and the thumbnail pops. The user keeps shooting; the
// chat camera collects the captures (count badge + a solid "Send N" pill) and
// the thumbnail opens the host's send preview with all of them. `.library` saves to
// Photos and its thumbnail opens the gallery.
//
// The flying picture is the camera frame at the shutter (the recorder's frame
// output), so the animation starts ~1–2 frames after the
// tap instead of after the photo is processed and decoded (waiting for the
// file felt slow). The processed photo replaces it in the thumbnail quietly.
//
// [Perf] lines in Documents/drish-camera.log time open → first frame, flips,
// mode / ratio switches and shutter → thumbnail on the phone.
// ─────────────────────────────────────────────────────────────────────────────

/// One capture flying from the preview into the thumbnail.
struct DrishCameraFlight: Identifiable, Equatable {
    let id: Int
    let image: UIImage
    /// Flight-layer coordinates.
    let from: CGRect
    let to: CGRect
    var landed = false

    static func == (a: DrishCameraFlight, b: DrishCameraFlight) -> Bool { a.id == b.id && a.landed == b.landed }
}

/// A shutter press waiting for its live frame.
enum DrishFlightTicket { case waiting, flown, expired }

enum DrishCameraFlightStill {
    /// A small upright picture of a camera frame (frame queue, ~2–5 ms on the GPU).
    /// `mirrored`: the front preview reads like a mirror, so the flight does too.
    static func image(_ buffer: CVPixelBuffer, mirrored: Bool, maxLong: CGFloat = 720) -> UIImage? {
        var image = CIImage(cvPixelBuffer: buffer)
        let long = max(image.extent.width, image.extent.height)
        if long > maxLong {
            let scale = maxLong / long
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        guard let cg = DrishCameraCI.context.createCGImage(image, from: image.extent.integral) else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: mirrored ? .upMirrored : .up)
    }
}

extension DrishCameraModel {
    /// Chat / Home camera: shoot many, send once (status and profile hand one over).
    var usesTray: Bool { flow == .send && !features.sendImmediately }

    /// Single-capture hosts (status, profile photo) still go straight on.
    var handsOverAtOnce: Bool { features.sendImmediately && flow == .send }

    // MARK: Shutter → thumbnail

    /// A new shutter ticket; its live frame flies at once when it comes.
    func newTicket() -> Int {
        ticketSerial += 1
        return ticketSerial
    }

    /// Asks the frame output for the frame at the shutter (nil = no live
    /// frames here, e.g. Director or the plain Simulator: the file flies later).
    func flyLiveFrame(ticket: Int, label: String) {
        guard !handsOverAtOnce, director == nil, simulated == false || syntheticFeedOn else { return }
        let started = CFAbsoluteTimeGetCurrent()
        let mirrored = front
        tickets[ticket] = .waiting
        worker.router.nextFrame { buffer in
            let image = DrishCameraFlightStill.image(buffer, mirrored: mirrored)
            Task { @MainActor [weak self] in
                guard let self, self.tickets[ticket] == .waiting else { return }
                guard let image else { self.tickets[ticket] = .expired; return }
                self.tickets[ticket] = .flown
                self.launchFlight(image, started: started, label: label)
            }
        }
        // No frame in 0.35 s (session stopping, Simulator): the file flies instead.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, self.tickets[ticket] == .waiting else { return }
            self.tickets[ticket] = .expired
        }
    }

    /// The capture's file is ready: true = its live frame already flew (only
    /// the thumbnail's picture is refreshed, no second flight).
    func settleTicket(_ ticket: Int?) -> Bool {
        guard let ticket else { return false }
        posters[ticket] = nil
        posterWanted.remove(ticket)
        guard let state = tickets.removeValue(forKey: ticket) else { return false }
        return state == .flown
    }

    /// The shutter's blink: dark at once, then a quick fade (set and animated in
    /// two updates; in one, SwiftUI only ever saw the end value and never blinked).
    func shutterBlink() {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { blink = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000)
            withAnimation(.easeOut(duration: 0.2)) { self?.blink = false }
        }
    }

    /// The capture failed: a thumbnail that already shows it goes back.
    func ticketFailed(_ ticket: Int?, previous: UIImage?) {
        guard settleTicket(ticket) else { return }
        if flight == nil, let previous { thumb = previous }
    }

    func launchFlight(_ image: UIImage, started: CFAbsoluteTime?, label: String) {
        // The preview's own rect (screen points, where DrishCameraCrop puts it); a
        // global-frame probe inside the safe-area-ignoring feed read ~62 pt high.
        let from = previewRect.offsetBy(dx: -stageOrigin.x, dy: -stageOrigin.y)
        let to = thumbFrame.offsetBy(dx: -stageOrigin.x, dy: -stageOrigin.y)
        if let started {
            DrishCameraLog.note("[Perf] shutter→thumb \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms (\(label), flight starts)")
        }
        guard from.width > 1, to.width > 1 else {
            // Nothing measured yet (first layout): just pop the thumbnail.
            thumb = image
            thumbPop += 1
            return
        }
        flightSerial += 1
        let id = flightSerial
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { flight = DrishCameraFlight(id: id, image: image, from: from, to: to) }
        Task { @MainActor [weak self] in
            // One frame at the preview's place first, so the shrink reads as the shot.
            try? await Task.sleep(nanoseconds: 33_000_000)
            guard let self, self.flight?.id == id else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.86), completionCriteria: .logicallyComplete) {
                self.flight?.landed = true
            } completion: { [weak self] in
                guard let self, self.flight?.id == id else { return }
                self.thumb = image
                self.thumbPop += 1
                var cut = Transaction()
                cut.disablesAnimations = true
                withTransaction(cut) { self.flight = nil }
            }
        }
    }

    /// The finished photo / clip's poster replaces the live frame in the thumbnail.
    func refreshThumb(_ item: CameraItem) {
        let url = URL(fileURLWithPath: item.path), video = item.type == "video"
        Task { @MainActor [weak self] in
            guard let image = await DrishCameraThumbs.still(url, video: video), let self else { return }
            guard self.flight == nil else { return }   // a newer capture is flying: it wins
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { self.thumb = image }
        }
    }

    // MARK: [Perf] log

    func perfStart(_ label: String) { perfMark = (label, CFAbsoluteTimeGetCurrent()) }

    /// The switch being timed shows its first new frame.
    func perfEnd() {
        guard let mark = perfMark else { return }
        perfMark = nil
        DrishCameraLog.note("[Perf] \(mark.label) \(Int((CFAbsoluteTimeGetCurrent() - mark.at) * 1000)) ms")
    }

    // MARK: Glyphs follow the phone

    func startGlyphTurns() {
        guard orientationToken == nil else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationToken = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let turn = DrishCameraGlyphTurn.degrees(rawOrientation: UIDevice.current.orientation.rawValue),
                      turn != self.glyphTurn else { return }
                withAnimation(.spring(response: 0.42, dampingFraction: 0.8)) { self.glyphTurn = turn }
            }
        }
    }

    func stopGlyphTurns() {
        guard let token = orientationToken else { return }
        NotificationCenter.default.removeObserver(token)
        orientationToken = nil
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }
}

// MARK: - Views

/// The flying capture, over everything (coordinates of this full-screen layer).
struct DrishCameraFlightLayer: View {
    let model: DrishCameraModel

    var body: some View {
        Color.clear
            .overlay(alignment: .topLeading) {
                if let flight = model.flight {
                    let rect = flight.landed ? flight.to : flight.from
                    Image(uiImage: flight.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: rect.width, height: rect.height)
                        .clipShape(RoundedRectangle(cornerRadius: flight.landed ? rect.width / 2 : 4, style: .continuous))
                        .shadow(color: .black.opacity(flight.landed ? 0 : 0.35), radius: 12, y: 4)
                        .offset(x: rect.minX, y: rect.minY)
                        .transition(.identity)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { model.stageOrigin = $0 }
    }
}

/// The shutter's blink: a quick dim of the preview (iPhone Camera's).
struct DrishCameraBlink: View {
    let model: DrishCameraModel

    var body: some View {
        Color.black.opacity(model.blink ? 0.7 : 0)
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}
#endif
