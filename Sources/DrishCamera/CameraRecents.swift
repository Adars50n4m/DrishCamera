#if canImport(UIKit) && canImport(Photos) && !os(Android)
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// ─────────────────────────────────────────────────────────────────────────────
// Chat camera library access (`CameraFeatures.chat`):
// - DrishCameraRecentStrip: a row of recent photos above the shutter.
//   Tap = send that one (the host's send preview); touch and hold = select
//   several (numbered, up to 10) with a Send pill; the first tile opens the
//   full picker. Shown only when Photos access was already given (the camera
//   never asks for the library by itself).
// - DrishCameraSystemPicker: the system photo picker, multi-select, ordered,
//   for hosts without a picker of their own (no Photos permission needed).
// ─────────────────────────────────────────────────────────────────────────────

struct DrishCameraRecentStrip: View {
    let accent: Color
    let allowsVideo: Bool
    /// Bumped by the camera (back from background): fetch again.
    let reload: Int
    let onSend: ([CameraItem]) -> Void
    let onAll: () -> Void

    @State private var assets: [PHAsset] = []
    @State private var selected: [String] = []
    @State private var selecting = false
    @State private var staging: String?

    private static let tile: CGFloat = 56
    private static let limit = 30

    var body: some View {
        Group {
            if !assets.isEmpty {
                ZStack(alignment: .trailing) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            allTile
                            ForEach(assets, id: \.localIdentifier) { asset in
                                tile(asset)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.trailing, selecting && !selected.isEmpty ? 96 : 0)
                    }
                    if selecting && !selected.isEmpty {
                        sendPill
                            .padding(.trailing, 12)
                            .transition(.scale(scale: 0.7, anchor: .trailing).combined(with: .opacity))
                    }
                }
                .frame(height: Self.tile)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selected)
        .animation(.easeOut(duration: 0.2), value: assets.isEmpty)
        .task(id: reload) { await load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera-recents")
    }

    /// First tile: the full picker (chevron).
    private var allTile: some View {
        Button(action: onAll) {
            VStack(spacing: 2) {
                Image(systemName: "photo.on.rectangle.angled").font(.system(size: 17, weight: .semibold))
                Text("All").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.white)
            .frame(width: Self.tile, height: Self.tile)
            .background { RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.2)).drishGlass(tint: .dark, edge: false, cornerRadius: 10) }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("All photos")
        .accessibilityIdentifier("drish-camera-recents-all")
    }

    private func tile(_ asset: PHAsset) -> some View {
        let id = asset.localIdentifier
        let number = selected.firstIndex(of: id).map { $0 + 1 }
        return DrishCameraRecentTile(asset: asset, size: Self.tile, busy: staging == id)
            .overlay(alignment: .topTrailing) {
                if selecting {
                    ZStack {
                        Circle().fill(number != nil ? accent : Color.black.opacity(0.25))
                        Circle().stroke(Color.white, lineWidth: 1.5)
                        if let number {
                            Text("\(number)").font(.system(size: 11, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                    .padding(4)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .scaleEffect(number != nil ? 0.92 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .onTapGesture {
                if selecting { toggle(id) } else { send([asset]) }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    selecting = true
                    if !selected.contains(id) { toggle(id) }
                }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(asset.mediaType == .video ? "Recent video" : "Recent photo")
            .accessibilityValue(number.map { "Selected, \($0)" } ?? "")
            .accessibilityHint(selecting ? "Selects it" : "Sends it. Touch and hold to select several")
            .accessibilityAction { if selecting { toggle(id) } else { send([asset]) } }
    }

    private var sendPill: some View {
        Button {
            let picks = selected.compactMap { id in assets.first { $0.localIdentifier == id } }
            send(picks)
        } label: {
            HStack(spacing: 5) {
                Text("Send").font(.system(size: 14, weight: .bold))
                Text("\(selected.count)").font(.system(size: 13, weight: .heavy).monospacedDigit())
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .heavy))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(accent, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Send \(selected.count) selected")
        .accessibilityIdentifier("drish-camera-recents-send")
    }

    private func toggle(_ id: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        if let index = selected.firstIndex(of: id) {
            selected.remove(at: index)
            if selected.isEmpty { selecting = false }
        } else if selected.count < 10 {
            selected.append(id)
        }
    }

    private func send(_ picks: [PHAsset]) {
        guard staging == nil, !picks.isEmpty else { return }
        staging = picks.count == 1 ? picks[0].localIdentifier : "many"
        Task { @MainActor in
            let items = await DrishGalleryExport.stage(picks)
            staging = nil
            selected = []
            selecting = false
            if !items.isEmpty { onSend(items) }
        }
    }

    private func load() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            if !assets.isEmpty { assets = [] }
            return
        }
        let video = allowsVideo, limit = Self.limit
        let found: [PHAsset] = await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = limit
            if !video { options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue) }
            else {
                options.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d",
                                                PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            }
            let result = PHAsset.fetchAssets(with: options)
            var out: [PHAsset] = []
            result.enumerateObjects { asset, _, _ in out.append(asset) }
            return out
        }.value
        assets = found
        selected = selected.filter { id in found.contains { $0.localIdentifier == id } }
        if selected.isEmpty { selecting = false }
    }
}

/// One square thumbnail (decoded off main by Photos; small target size).
private struct DrishCameraRecentTile: View {
    let asset: PHAsset
    let size: CGFloat
    let busy: Bool
    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.white.opacity(0.08)
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            }
            if asset.mediaType == .video {
                Text(Self.duration(asset.duration))
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .padding(4)
            }
            if busy {
                Color.black.opacity(0.35)
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: asset.localIdentifier) {
            let scale = UIScreen.main.scale
            let id = DrishGalleryImages.request(asset, size: CGSize(width: size * scale, height: size * scale)) { still in
                image = still
            }
            _ = id
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return "\(s / 60):" + (s % 60 < 10 ? "0" : "") + "\(s % 60)"
    }
}

// MARK: - System picker

/// PHPicker, multi-select (ordered, up to 10), files staged to temp.
struct DrishCameraSystemPicker: UIViewControllerRepresentable {
    let allowsVideo: Bool
    let done: ([CameraItem]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 10
        config.selection = .ordered
        config.filter = allowsVideo ? .any(of: [.images, .videos]) : .images
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let done: ([CameraItem]) -> Void
        init(_ done: @escaping ([CameraItem]) -> Void) { self.done = done }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.map { DrishMainBox($0.itemProvider) }
            let done = DrishMainBox(self.done)
            Task.detached(priority: .userInitiated) {
                var items: [CameraItem] = []
                for box in providers {
                    if let item = await Self.stage(box.value) { items.append(item) }
                }
                let picked = items
                await MainActor.run { done.value(picked) }
            }
        }

        private static func stage(_ provider: NSItemProvider) async -> CameraItem? {
            let video = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
            let type: UTType = video ? .movie : .image
            guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
            return await withCheckedContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    guard let url else { continuation.resume(returning: nil); return }
                    let ext = url.pathExtension.isEmpty ? (video ? "mov" : "jpg") : url.pathExtension
                    let file = FileManager.default.temporaryDirectory
                        .appendingPathComponent("drish-picked-\(UUID().uuidString).\(ext)")
                    guard (try? FileManager.default.copyItem(at: url, to: file)) != nil else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? (video ? "video/quicktime" : "image/jpeg")
                    continuation.resume(returning: CameraItem(path: file.path, mime: mime,
                                                              name: video ? "Video.\(ext)" : "Photo.\(ext)",
                                                              type: video ? "video" : "image"))
                }
            }
        }
    }
}
#endif
