import DrishCamera
import SwiftUI

@main
struct DemoApp: App {
    init() {
        DrishCameraEnvironment.appName = "Drish Demo"
        DrishCameraEnvironment.directorAlbum = "Drish Demo"
    }

    var body: some Scene {
        WindowGroup { DemoHome().preferredColorScheme(.dark) }
    }
}

/// Two ways to use the camera: as a full camera app, or to pick up a photo or
/// video for something else (a chat, a post, a profile).
struct DemoHome: View {
    private enum Sheet: String, Identifiable {
        case pro, chat
        var id: String { rawValue }
    }

    @State private var sheet: Sheet?
    @State private var received: [CameraItem] = []

    var body: some View {
        NavigationStack {
            List {
                Section("Cameras") {
                    row("Pro camera", "Director, Vlog, slow motion, manual controls. Saves to Photos.", "camera.aperture") { sheet = .pro }
                    row("Chat camera", "Photo and hold-to-record video. Hands the files to your app.", "bubble.left.and.bubble.right") { sheet = .chat }
                }
                Section("Last files your app received") {
                    if received.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(received) { item in
                        Label(item.name, systemImage: item.type == "video" ? "video" : "photo")
                            .lineLimit(1)
                    }
                }
            }
            .navigationTitle("DrishCamera")
        }
        .fullScreenCover(item: $sheet) { kind in
            switch kind {
            case .pro:
                DrishCameraScreen(accent: .red, features: .pro, flow: .library, builtInGallery: true,
                                  debug: DrishCameraDiagnostics.requestedState,
                                  onCapture: { received = $0 },
                                  onCancel: { sheet = nil })
            case .chat:
                DrishCameraScreen(accent: .blue, features: .chat,
                                  debug: DrishCameraDiagnostics.requestedState,
                                  onCapture: { received = $0; sheet = nil },
                                  onCancel: { sheet = nil })
            }
        }
        .onAppear {
            // Debug builds on the Simulator only: recorder and Vlog-merge checks
            // (DRISH_DEBUG_WRITER_TEST, DRISH_DEBUG_VLOG_TEST).
            DrishCameraDiagnostics.runSelfTestsIfAsked()
            // Simulator screenshots: DEMO_CAMERA=pro|chat opens one directly.
            if let ask = ProcessInfo.processInfo.environment["DEMO_CAMERA"] { sheet = Sheet(rawValue: ask) }
        }
    }

    private func row(_ title: String, _ detail: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: symbol) }
        }
        .foregroundStyle(.primary)
    }
}
