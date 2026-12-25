#if canImport(UIKit) && !os(Android)
import AVFoundation
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// What the host sees: a feature set in, `CameraItem` files out.
//   `CameraFeatures.chat`: photo, hold-to-record video, flip, flash / torch /
//       screen flash, zoom, focus, timer, ratio, recent-photos strip, send.
//   `CameraFeatures.pro`: Director / Vlog, SLO-MO, Cinematic (lab), the Pro
//       panel, 12 / 24 / 48 MP, 4K, HDR and the full gallery.
// One engine and one screen; the feature set decides what shows.
// ─────────────────────────────────────────────────────────────────────────────

/// One captured or picked file, staged in the app's temporary folder.
/// `type` is "image" or "video".
public struct CameraItem: Codable, Identifiable, Equatable, Sendable {
    public let path: String
    public let mime: String
    public let name: String
    public let type: String
    public var id: String { path }

    public init(path: String, mime: String, name: String, type: String) {
        self.path = path
        self.mime = mime
        self.name = name
        self.type = type
    }
}

/// What a camera screen offers. Start from a preset and change what you need:
/// `var f = CameraFeatures.pro; f.director = false`.
public struct CameraFeatures: Equatable, Sendable {
    /// Director (rear lenses together) and Vlog (front + back) toggles.
    public var director: Bool
    /// SLO-MO in the carousel (CINEMATIC too, behind the lab switch).
    public var specialModes: Bool
    /// The Pro panel button, the format pill and the EV / ƒ readout.
    public var proPanel: Bool
    /// HDR (HLG) video when the Pro chip is on.
    public var hdr: Bool
    /// Largest still size offered (12 for chat, 48 for pro).
    public var maxPhotoMegapixels: Int
    /// nil = the Pro choice (1080p / 4K, 30 / 60); set = always this quality.
    public var fixedVideoQuality: DrishVideoQuality?
    /// Burst on a held shutter (Pro panel switch).
    public var burst: Bool
    /// A strip of recent photos above the shutter.
    public var recentStrip: Bool
    /// Front camera "flash": a white screen at full brightness.
    public var screenFlash: Bool
    /// A capture goes straight to the host (its next step) instead of waiting
    /// on the thumbnail. Only single-capture hosts (a profile photo) set
    /// it; otherwise captures collect on the thumbnail like iPhone Camera.
    public var sendImmediately: Bool
    /// The gallery's send button label ("Send", "Share" …).
    public var sendLabel: String
    /// The top bar's frame ratio (3:4 · 9:16 · 1:1 · 16:9).
    public var ratios: Bool = true
    /// The ⋯ drawer: timer, grid, mirror, HDR / night, exposure (the chat
    /// preset; `.pro` has these in its Pro panel).
    public var basicsDrawer: Bool = false
    /// Longest clip, seconds (the shutter ring and the last-10-seconds warning).
    public var maxClipSeconds: Double = 60

    public static let chat = CameraFeatures(
        director: false, specialModes: false, proPanel: false, hdr: false,
        maxPhotoMegapixels: 12, fixedVideoQuality: .hd30, burst: false,
        recentStrip: true, screenFlash: true, sendImmediately: false,
        sendLabel: "Send", ratios: true, basicsDrawer: true)

    public static let pro = CameraFeatures(
        director: true, specialModes: true, proPanel: true, hdr: true,
        maxPhotoMegapixels: 48, fixedVideoQuality: nil, burst: true,
        recentStrip: false, screenFlash: true, sendImmediately: false,
        sendLabel: "Share", ratios: true, basicsDrawer: false)
}

/// Process-wide settings the host may change once at launch (before any
/// camera opens; read-only afterwards).
public enum DrishCameraEnvironment {
    /// The app's name in permission hints ("Allow camera access for <app> …").
    nonisolated(unsafe) public static var appName: String = {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "this app"
    }()
    /// Photos album for Director / Vlog captures.
    nonisolated(unsafe) public static var directorAlbum: String = "\(appName) Director"
    /// Also write the diagnostic log to Documents/drish-camera.log. Default off.
    nonisolated(unsafe) public static var logsToFile = false
    /// Simulator only: a clip that stands in for a recorded video. Also read
    /// from the DRISH_DEBUG_SAMPLE_CLIP environment variable (a file path).
    nonisolated(unsafe) public static var simulatorClip: URL? =
        ProcessInfo.processInfo.environment["DRISH_DEBUG_SAMPLE_CLIP"].map { URL(fileURLWithPath: $0) }

    static let logSubsystem = Bundle.main.bundleIdentifier ?? "DrishCamera"
    /// Metadata marker of a Director capture (EXIF / QuickTime comment).
    static let directorTag: String = {
        let info = Bundle.main.infoDictionary
        let name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "Camera"
        return "\(name) Director"
    }()

    @MainActor static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    @MainActor static func share(files: [URL]) {
        guard !files.isEmpty else { return }
        let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
        var controller = keyWindow?.rootViewController
        while let next = controller?.presentedViewController { controller = next }
        sheet.popoverPresentationController?.sourceView = controller?.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: 20, y: 20, width: 1, height: 1)
        controller?.present(sheet, animated: true)
    }

    @MainActor static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    /// Window safe-area insets (read on appear, never in a body).
    @MainActor static func windowSafeInsets() -> EdgeInsets {
        let insets = keyWindow?.safeAreaInsets ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        return EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right)
    }

}

/// The accent the camera paints "on" states with (the host's theme colour).
struct CameraTheme: Equatable {
    let primary: Color
    /// The gallery's send action (`CameraFeatures.sendLabel`).
    var sendLabel: String = "Send"
    static let `default` = CameraTheme(primary: Color(red: 188 / 255, green: 0, blue: 42 / 255))

    /// The accent for text and icons on the camera's dark controls: a deep
    /// colour is lightened, keeping its hue, until it reads (contrast 4.5:1).
    var onDark: Color {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(primary).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
            .getRed(&r, green: &g, blue: &b, alpha: &a) else { return primary }
        let (red, green, blue) = DrishContrast.readable(Double(r), Double(g), Double(b))
        return Color(red: red, green: green, blue: blue)
    }
}

// MARK: - Glass (the camera's own copy: dark tint only, no app module)

enum DrishGlassTint { case dark }

@available(iOS 26.0, *)
private struct CameraLiveGlass: ViewModifier {
    let shape: AnyShape
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        // Live glass except in the background (the app-switcher snapshot turns
        // live glass grey); one structure for both phases (no identity flip).
        let live = scenePhase != .background
        content
            .background(Color(red: 20 / 255, green: 20 / 255, blue: 27 / 255).opacity(live ? 0 : 1), in: shape)
            .glassEffect(live ? .regular.tint(Color(red: 18 / 255, green: 18 / 255, blue: 26 / 255).opacity(0.55)) : .identity,
                         in: shape)
    }
}

extension View {
    @ViewBuilder
    func drishGlass(tint: DrishGlassTint = .dark, edge: Bool = true, cornerRadius: CGFloat = 0) -> some View {
        cameraGlass(AnyShape(RoundedRectangle(cornerRadius: cornerRadius)))
    }

    @ViewBuilder
    func drishGlassCapsule(tint: DrishGlassTint = .dark, edge: Bool = true) -> some View {
        cameraGlass(AnyShape(Capsule()))
    }

    @ViewBuilder
    func drishGlassCircle(tint: DrishGlassTint = .dark, edge: Bool = true) -> some View {
        cameraGlass(AnyShape(Circle()))
    }

    @ViewBuilder
    private func cameraGlass(_ shape: AnyShape) -> some View {
        if #available(iOS 26.0, *) {
            modifier(CameraLiveGlass(shape: shape))
        } else {
            background(.ultraThinMaterial, in: shape)
                .background(Color(red: 18 / 255, green: 18 / 255, blue: 26 / 255).opacity(0.55), in: shape)
        }
    }
}
#endif

#if canImport(UIKit) && !os(Android)
/// Diagnostics the hosts start (Simulator tests, the diagnostic log).
public enum DrishCameraDiagnostics {
    /// DRISH_DEBUG_WRITER_TEST / DRISH_DEBUG_VLOG_TEST (environment): the
    /// recorder and Vlog-merge self tests, results on stdout + the log.
    @MainActor public static func runSelfTestsIfAsked() {
        // The self tests are compiled only into Simulator Debug builds.
        #if DEBUG && targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if env["DRISH_DEBUG_WRITER_TEST"] != nil { DrishCameraWriterSelfTest.run(); DrishCameraWriterSelfTest.runTogether() }
        if env["DRISH_DEBUG_VLOG_TEST"] != nil { DrishVlogMergeSelfTest.run() }
        #endif
    }

    /// One log line naming the device's multi-cam sets (Director support).
    public static func logDirectorSupport() { DrishDirectorSupport.logOnLaunch() }

    /// The DRISH_DEBUG_CAMERA state, when set.
    public static var requestedState: DrishCameraDebug? {
        guard let raw = ProcessInfo.processInfo.environment["DRISH_DEBUG_CAMERA"] else { return nil }
        return DrishCameraDebug(rawValue: raw) ?? .photo
    }
}
#endif
