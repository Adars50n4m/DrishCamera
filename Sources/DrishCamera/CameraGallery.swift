#if canImport(UIKit) && canImport(Photos) && !os(Android)
import AVFoundation
import AVKit
import ImageIO
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// ─────────────────────────────────────────────────────────────────────────────
// The camera's own gallery, in the spirit of iOS Camera → Photos.
// - FULL screen, edge to edge. iOS 18+: zooms out of the round thumbnail and a
//   swipe down zooms back into it; iOS 17: cover + drag the header down.
// - Photos | Albums in a Liquid Glass segmented pill; Director Mode captures
//   are one stacked tile (tap the stack to open it in place).
// - Tap a tile: full-screen viewer, swipe through. Select: numbered checks,
//   drag sideways across tiles to select many, bottom bar "N selected · Send".
// - Touch and hold: system preview (video plays muted) with Send, Select, Share.
// - Thumbnails come from a PHCachingImageManager (decoded off main).
// ─────────────────────────────────────────────────────────────────────────────

/// Shared thumbnail cache for the gallery and the viewer.
@MainActor
enum DrishGalleryImages {
    static let manager = PHCachingImageManager()

    static func request(_ asset: PHAsset, size: CGSize, done: @escaping @MainActor (UIImage) -> Void) -> PHImageRequestID {
        DrishPhotosBridge.image(asset, size: size, manager: manager, done: done)
    }
}

/// Every Photos callback lives here, outside the main actor (otherwise: a main-actor `performChanges` block ran on Photos' change queue and
/// tripped Swift's isolation check). Results hop to main explicitly.
enum DrishPhotosBridge {
    static func image(_ asset: PHAsset, size: CGSize, manager: PHImageManager,
                      done: @escaping @MainActor (UIImage) -> Void) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let deliver = DrishMainBox(done)
        return manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { image, _ in
            guard let image else { return }
            let still = DrishMainBox(image)
            DispatchQueue.main.async { MainActor.assumeIsolated { deliver.value(still.value) } }
        }
    }

    static func delete(_ ids: [String]) async -> Bool {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil))
            }
            return true
        } catch {
            return false   // the person tapped Don't Allow in the system sheet
        }
    }

    static func playerItem(_ asset: PHAsset) async -> DrishMainBox<AVPlayerItem>? {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                continuation.resume(returning: item.map { DrishMainBox($0) })
            }
        }
    }
}

/// Carries a non-Sendable value across a hop the code orders itself.
final class DrishMainBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

struct DrishCameraGallery: View {
    let theme: CameraTheme
    let allowsVideo: Bool
    let onPick: ([CameraItem]) -> Void
    let onClose: () -> Void

    @State private var assets: [PHAsset] = []
    @State private var albums: [PHAssetCollection] = []
    @State private var album: PHAssetCollection?
    @State private var showingAlbums = false
    @State private var groupOf: [String: String] = [:]
    @State private var members: [String: [String]] = [:]
    @State private var expanded: Set<String> = []
    @State private var selecting = false
    @State private var selected: [String] = []
    @State private var authorized: Bool?
    @State private var busy = false
    @State private var notice: String?
    @State private var dragY: CGFloat = 0
    @State private var viewerIndex: Int?
    @State private var dragSelect: (adding: Bool, last: Int)?
    /// Delete asked about a closed Director stack: everything, or the picked tiles only.
    @State private var deleteAsk: (all: [PHAsset], picked: [PHAsset])?

    private static let spacing: CGFloat = 2

    var body: some View {
        GeometryReader { geo in
            let tile = (geo.size.width - Self.spacing * 2) / 3
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                if showingAlbums { albumGrid(tile: tile) } else { photoGrid(tile: tile) }
                if selecting { selectionBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
                if let notice {
                    Text(notice)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background { Capsule().fill(Color.black.opacity(0.35)).drishGlassCapsule(tint: .dark, edge: false) }
                        .padding(.bottom, 110).padding(.horizontal, 24)
                        .transition(.opacity)
                }
            }
        }
        .offset(y: max(0, dragY))
        .statusBarHidden(true)
        .task { await load() }
        .fullScreenCover(isPresented: Binding(get: { viewerIndex != nil }, set: { if !$0 { viewerIndex = nil } })) {
            DrishGalleryViewer(theme: theme, assets: visible, start: viewerIndex ?? 0,
                              onSend: { asset in send([asset]) },
                              onShare: { asset in share([asset]) },
                              onDelete: { asset in delete([asset]) },
                              onClose: { viewerIndex = nil })
        }
        .confirmationDialog("This is a Director group", isPresented: Binding(get: { deleteAsk != nil },
                                                                             set: { if !$0 { deleteAsk = nil } }),
                            titleVisibility: .visible) {
            if let ask = deleteAsk {
                Button("Delete All \(ask.all.count)", role: .destructive) { remove(ask.all) }
                Button(ask.picked.count == 1 ? "Delete Just This One" : "Delete Only Selected", role: .destructive) { remove(ask.picked) }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            Text("Delete every camera's file in the group, or only what you picked?")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drish-camera-library")
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 6) {
            Capsule().fill(Color.white.opacity(0.35)).frame(width: 40, height: 5).padding(.top, 6)
            HStack(spacing: 10) {
                glassIcon(album != nil && !showingAlbums ? "chevron.left" : "chevron.down",
                          label: album != nil && !showingAlbums ? "Albums" : "Back to camera") {
                    if album != nil && !showingAlbums {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { album = nil; showingAlbums = true }
                        Task { await loadAssets() }
                    } else {
                        onClose()
                    }
                }
                Spacer(minLength: 0)
                segmented
                Spacer(minLength: 0)
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        selecting.toggle()
                        if !selecting { selected = [] }
                    }
                } label: {
                    Text(selecting ? "Cancel" : "Select")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).frame(height: 36)
                        .background { Capsule().fill(selecting ? theme.primary : Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .opacity(showingAlbums ? 0 : 1)
                .disabled(showingAlbums)
                .accessibilityIdentifier("drish-camera-gallery-select")
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            if let album, !showingAlbums {
                Text(album.localizedTitle ?? "Album")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.bottom, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.9))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 8)
            .onChanged { dragY = $0.translation.height }
            .onEnded { value in
                if value.translation.height > 120 || value.predictedEndTranslation.height > 260 {
                    onClose()
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { dragY = 0 }
                }
            })
    }

    /// Photos | Albums, Liquid Glass pill with a solid theme thumb.
    private var segmented: some View {
        HStack(spacing: 0) {
            segment("Photos", on: !showingAlbums) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) { showingAlbums = false }
            }
            segment("Albums", on: showingAlbums) {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                    showingAlbums = true
                    selecting = false
                    selected = []
                }
            }
        }
        .padding(3)
        .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
    }

    private func segment(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(on ? 1 : 0.65))
                .padding(.horizontal, 16).frame(height: 30)
                .background { if on { Capsule().fill(Color.white.opacity(0.18)) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private func glassIcon(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("drish-camera-gallery-close")
    }

    // MARK: Grids

    private func photoGrid(tile: CGFloat) -> some View {
        let list = visible
        return ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: 3), spacing: Self.spacing) {
                ForEach(Array(list.enumerated()), id: \.element.localIdentifier) { index, asset in
                    tileView(asset, index: index, size: tile)
                }
            }
            .coordinateSpace(name: "drish-gallery-grid")
            .simultaneousGesture(selecting ? dragToSelect(list, tile: tile) : nil)
            .padding(.bottom, 120)
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .overlay { emptyState }
        .transition(.opacity)
    }

    private func tileView(_ asset: PHAsset, index: Int, size: CGFloat) -> some View {
        let id = asset.localIdentifier
        let group = groupOf[id]
        let stack = group.flatMap { members[$0] }
        let open = group.map { expanded.contains($0) } ?? false
        let lead = stack?.first == id
        return DrishGalleryTile(asset: asset, size: size, accent: theme.primary,
                               number: selecting ? selected.firstIndex(of: id).map { $0 + 1 } ?? 0 : nil,
                               stack: lead ? (stack?.count ?? 0) : 0, stackOpen: open,
                               member: open ? stack.flatMap { list in list.firstIndex(of: id).map { ($0 + 1, list.count) } } : nil,
                               onStack: { if let group { toggle(group) } })
            .onTapGesture {
                if selecting {
                    toggleSelect(id)
                } else if lead && !open, let group {
                    toggle(group)
                } else {
                    viewerIndex = index
                }
            }
            .contextMenu {
                Button { send([asset]) } label: { Label(theme.sendLabel, systemImage: "paperplane") }
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        selecting = true
                        if !selected.contains(id) { selected.append(id) }
                    }
                } label: { Label("Select", systemImage: "checkmark.circle") }
                Button { share([asset]) } label: { Label("Share", systemImage: "square.and.arrow.up") }
            } preview: {
                DrishGalleryPreview(asset: asset)
            }
    }

    /// Select mode: drag sideways across tiles to select (or clear) a run.
    private func dragToSelect(_ list: [PHAsset], tile: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .named("drish-gallery-grid"))
            .onChanged { value in
                if dragSelect == nil {
                    // Only a mostly horizontal start selects; vertical stays a scroll.
                    guard abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                    guard let start = index(at: value.startLocation, tile: tile, count: list.count) else { return }
                    let adding = !selected.contains(list[start].localIdentifier)
                    dragSelect = (adding, start)
                    apply(start...start, adding: adding, list)
                }
                guard let state = dragSelect, let now = index(at: value.location, tile: tile, count: list.count),
                      now != state.last else { return }
                apply(min(state.last, now)...max(state.last, now), adding: state.adding, list)
                dragSelect = (state.adding, now)
            }
            .onEnded { _ in dragSelect = nil }
    }

    private func index(at point: CGPoint, tile: CGFloat, count: Int) -> Int? {
        let step = tile + Self.spacing
        let column = min(2, max(0, Int(point.x / step)))
        let row = Int(point.y / step)
        let index = row * 3 + column
        return point.y >= 0 && index < count ? index : nil
    }

    private func apply(_ range: ClosedRange<Int>, adding: Bool, _ list: [PHAsset]) {
        var changed = false
        for i in range where list.indices.contains(i) {
            let id = list[i].localIdentifier
            if adding, !selected.contains(id), selected.count < 10 { selected.append(id); changed = true }
            if !adding, let at = selected.firstIndex(of: id) { selected.remove(at: at); changed = true }
        }
        if changed { UISelectionFeedbackGenerator().selectionChanged() }
    }

    private func albumGrid(tile: CGFloat) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 2), spacing: 18) {
                ForEach(albums, id: \.localIdentifier) { collection in
                    DrishGalleryAlbumTile(album: collection, size: (tile * 3 - 14 - 28) / 2)
                        .onTapGesture {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                album = collection
                                showingAlbums = false
                            }
                            Task { await loadAssets() }
                        }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .transition(.opacity)
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Button { share(pickedAssets) } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background { Circle().fill(Color.white.opacity(0.12)) }
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty)
            .accessibilityLabel("Share")
            Spacer(minLength: 0)
            Text(selected.isEmpty ? "Select Items" : "\(selected.count) Selected")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(.numericText())
            Spacer(minLength: 0)
            Button { delete(pickedAssets) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background { Circle().fill(Color.white.opacity(0.12)) }
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty || busy)
            .opacity(selected.isEmpty ? 0.45 : 1)
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("drish-camera-gallery-delete")
            Button { send(pickedAssets) } label: {
                HStack(spacing: 6) {
                    if busy { ProgressView().tint(.white) }
                    Text(theme.sendLabel).font(.system(size: 15, weight: .bold))
                    Image(systemName: "arrow.up").font(.system(size: 12, weight: .heavy))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16).frame(height: 44)
                .background(theme.primary, in: Capsule())
                .opacity(selected.isEmpty ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            .disabled(selected.isEmpty || busy)
            .accessibilityIdentifier("drish-camera-gallery-send")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background { Capsule().fill(Color.black.opacity(0.25)).drishGlassCapsule(tint: .dark, edge: false) }
        .padding(.horizontal, 16)
        .padding(.bottom, 18)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: selected.count)
    }

    @ViewBuilder
    private var emptyState: some View {
        if authorized == false {
            VStack(spacing: 14) {
                Image(systemName: "photo.on.rectangle").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                Text("Photos Access Needed").font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                Text("Allow \(DrishCameraEnvironment.appName) to access your photos in Settings to pick from your library.")
                    .font(.system(size: 15)).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
                Button { DrishCameraEnvironment.openSettings() } label: {
                    Text("Open Settings").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).frame(height: 46).background(theme.primary, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 36)
        } else if authorized == true && assets.isEmpty {
            Text("No photos or videos yet.").font(.system(size: 15)).foregroundStyle(.white.opacity(0.6))
        }
    }

    // MARK: Data

    private var pickedAssets: [PHAsset] {
        selected.compactMap { id in assets.first { $0.localIdentifier == id } }
    }

    /// Grid order, closed Director groups folded into their main-camera tile.
    private var visible: [PHAsset] {
        guard !members.isEmpty else { return assets }
        var byID: [String: PHAsset] = [:]
        for asset in assets { byID[asset.localIdentifier] = asset }
        var out: [PHAsset] = []
        var placed = Set<String>()
        for asset in assets {
            guard let group = groupOf[asset.localIdentifier], let list = members[group] else { out.append(asset); continue }
            guard placed.insert(group).inserted else { continue }
            if expanded.contains(group) {
                out += list.compactMap { byID[$0] }
            } else if let lead = list.first.flatMap({ byID[$0] }) {
                out.append(lead)
            }
        }
        return out
    }

    private func load() async {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard status == .authorized || status == .limited else { authorized = false; return }
        authorized = true
        await loadAssets()
        var found: [PHAssetCollection] = []
        for kind in [PHAssetCollectionType.smartAlbum, .album] {
            PHAssetCollection.fetchAssetCollections(with: kind, subtype: .any, options: nil).enumerateObjects { collection, _, _ in
                if PHAsset.fetchAssets(in: collection, options: nil).count > 0 { found.append(collection) }
            }
        }
        albums = found
    }

    private func loadAssets() async {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 900
        options.predicate = allowsVideo
            ? NSPredicate(format: "mediaType = %d OR mediaType = %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            : NSPredicate(format: "mediaType = %d", PHAssetMediaType.image.rawValue)
        let result = album.map { PHAsset.fetchAssets(in: $0, options: options) } ?? PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in list.append(asset) }
        var groups: [String: String] = [:]
        var stacks: [String: [(Int, String)]] = [:]
        for asset in list {
            guard let entry = DrishDirectorLibrary.group(of: asset.localIdentifier) else { continue }
            groups[asset.localIdentifier] = entry.id
            stacks[entry.id, default: []].append((entry.index, asset.localIdentifier))
        }
        let sorted = stacks.mapValues { $0.sorted { $0.0 < $1.0 }.map(\.1) }.filter { $0.value.count > 1 }
        withAnimation(.easeOut(duration: 0.2)) {
            assets = list
            groupOf = groups.filter { sorted[$0.value] != nil }
            members = sorted
        }
    }

    private func toggle(_ group: String) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
            if expanded.contains(group) { expanded.remove(group) } else { expanded.insert(group) }
        }
    }

    private func toggleSelect(_ id: String) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
            if let at = selected.firstIndex(of: id) {
                selected.remove(at: at)
            } else if selected.count < 10 {
                selected.append(id)
            } else {
                show("Choose up to 10 at a time.")
            }
        }
    }

    private func show(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { notice = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            withAnimation(.easeIn(duration: 0.25)) { notice = nil }
        }
    }

    private func send(_ picked: [PHAsset]) {
        guard !picked.isEmpty, !busy else { return }
        busy = true
        Task { @MainActor in
            let items = await DrishGalleryExport.stage(picked)
            busy = false
            guard items.count == picked.count else {
                for item in items { try? FileManager.default.removeItem(atPath: item.path) }
                show("Couldn’t load some items. Videos must be under 100 MB.")
                return
            }
            viewerIndex = nil
            onPick(items)
        }
    }

    /// Delete: a closed Director stack asks "all / just this"; Photos shows
    /// its own confirmation; the grid springs the tiles away.
    private func delete(_ picked: [PHAsset]) {
        guard !picked.isEmpty, !busy else { return }
        var all = picked
        for asset in picked {
            guard let group = groupOf[asset.localIdentifier], !expanded.contains(group),
                  members[group]?.first == asset.localIdentifier else { continue }
            for id in members[group] ?? [] where !all.contains(where: { $0.localIdentifier == id }) {
                if let member = assets.first(where: { $0.localIdentifier == id }) { all.append(member) }
            }
        }
        if all.count > picked.count {
            deleteAsk = (all, picked)
        } else {
            remove(picked)
        }
    }

    private func remove(_ doomed: [PHAsset]) {
        let ids = doomed.map(\.localIdentifier)
        busy = true
        // The viewer lets go of its player before the file goes away.
        NotificationCenter.default.post(name: DrishGalleryViewer.releaseNotice, object: nil)
        Task { @MainActor in
            if await DrishPhotosBridge.delete(ids) {
                // One diffed update on main; the viewer clamps / closes itself.
                withAnimation(.spring(response: 0.38, dampingFraction: 0.82)) {
                    assets.removeAll { ids.contains($0.localIdentifier) }
                    selected.removeAll { ids.contains($0) }
                    regroup()
                    if selected.isEmpty { selecting = false }
                }
                if visible.isEmpty { viewerIndex = nil }
            }
            busy = false
        }
    }

    private func regroup() {
        var stacks: [String: [String]] = [:]
        for asset in assets {
            if let group = groupOf[asset.localIdentifier], let list = members[group], list.contains(asset.localIdentifier) {
                stacks[group, default: []].append(asset.localIdentifier)
            }
        }
        var ordered: [String: [String]] = [:]
        for (group, present) in stacks {
            let order = members[group] ?? []
            let kept = order.filter { present.contains($0) }
            if kept.count > 1 { ordered[group] = kept }
        }
        members = ordered
        groupOf = groupOf.filter { ordered[$0.value]?.contains($0.key) == true }
    }

    private func share(_ picked: [PHAsset]) {
        guard !picked.isEmpty, !busy else { return }
        busy = true
        Task { @MainActor in
            let items = await DrishGalleryExport.stage(picked)
            busy = false
            guard !items.isEmpty else { return }
            DrishCameraEnvironment.share(files: items.map { URL(fileURLWithPath: $0.path) })
        }
    }
}

// MARK: - Tiles

/// One grid cell: cached thumbnail, video length, Director stack badge, and
/// the numbered check of select mode.
struct DrishGalleryTile: View {
    let asset: PHAsset
    let size: CGFloat
    let accent: Color
    /// nil = not selecting; 0 = selecting, not picked; n = pick order.
    let number: Int?
    let stack: Int
    let stackOpen: Bool
    /// An opened Director group's member: (position, count) for its "2/3" tag.
    let member: (Int, Int)?
    let onStack: () -> Void

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.11)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .overlay { if let number, number > 0 { Color.white.opacity(0.18) } }
        .overlay(alignment: .bottomTrailing) {
            if asset.mediaType == .video {
                Text(Self.duration(asset.duration))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2)
                    .padding(6)
            }
        }
        .overlay(alignment: .bottomLeading) {
            // Opened Director group: a small "2/3" tag with an accent dot.
            if let member, !(stack > 1) {
                HStack(spacing: 4) {
                    Circle().fill(accent).frame(width: 6, height: 6)
                    Text("\(member.0)/\(member.1)").font(.system(size: 10, weight: .bold).monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).frame(height: 18)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(5)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let number {
                ZStack {
                    Circle().fill(number > 0 ? accent : Color.black.opacity(0.25))
                    Circle().stroke(Color.white, lineWidth: 1.5)
                    if number > 0 {
                        Text("\(number)").font(.system(size: 12, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                    }
                }
                .frame(width: 24, height: 24)
                .padding(6)
                .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .overlay(alignment: .topLeading) {
            if stack > 1 {
                Button(action: onStack) {
                    HStack(spacing: 4) {
                        Image(systemName: stackOpen ? "chevron.up" : "square.stack.fill").font(.system(size: 10, weight: .bold))
                        Text("\(stack)").font(.system(size: 11, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).frame(height: 22)
                    .background(stackOpen ? accent : Color.black.opacity(0.6), in: Capsule())
                    .padding(5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(stackOpen ? "Close group of \(stack)" : "Director group of \(stack), show all")
                .accessibilityIdentifier("drish-picker-stack")
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(asset.mediaType == .video ? "Video" : "Photo")
        .accessibilityAddTraits(.isButton)
        .task(id: asset.localIdentifier) {
            let scale = UIScreen.main.scale
            let id = DrishGalleryImages.request(asset, size: CGSize(width: size * scale, height: size * scale)) { image = $0 }
            await withTaskCancellationHandler {
                try? await Task.sleep(nanoseconds: .max)
            } onCancel: {
                Task { @MainActor in DrishGalleryImages.manager.cancelImageRequest(id) }
            }
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}

struct DrishGalleryAlbumTile: View {
    let album: PHAssetCollection
    let size: CGFloat
    @State private var cover: UIImage?
    @State private var count = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color(white: 0.11)
                if let cover { Image(uiImage: cover).resizable().scaledToFill() }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            Text(album.localizedTitle ?? "Album")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
            Text("\(count)").font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
        }
        .contentShape(Rectangle())
        .task(id: album.localIdentifier) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let assets = PHAsset.fetchAssets(in: album, options: options)
            count = assets.count
            guard let first = assets.firstObject else { return }
            let scale = UIScreen.main.scale
            _ = DrishGalleryImages.request(first, size: CGSize(width: size * scale, height: size * scale)) { cover = $0 }
        }
    }
}

/// The touch-and-hold preview: big still, videos play muted.
struct DrishGalleryPreview: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var player: AVPlayer?

    var body: some View {
        let ratio = asset.pixelHeight > 0 ? CGFloat(asset.pixelWidth) / CGFloat(asset.pixelHeight) : 1
        let width: CGFloat = ratio >= 1 ? 360 : 300
        ZStack {
            Color.black
            if let player {
                DrishGalleryPlayerView(player: player)
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            }
        }
        .frame(width: width, height: width / max(ratio, 0.4))
        .task {
            _ = DrishGalleryImages.request(asset, size: CGSize(width: 900, height: 900)) { image = $0 }
            guard asset.mediaType == .video else { return }
            guard let item = await DrishPhotosBridge.playerItem(asset)?.value else { return }
            let made = AVPlayer(playerItem: item)
            made.isMuted = true
            made.play()
            player = made
        }
        .onDisappear { player?.pause() }
    }
}

struct DrishGalleryPlayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

// MARK: - Viewer

/// Full-screen pager over the grid's items: swipe sideways, Share / Send.
struct DrishGalleryViewer: View {
    /// Posted right before assets are deleted: pages release their players.
    static let releaseNotice = Notification.Name("drish.gallery.release-players")

    let theme: CameraTheme
    let assets: [PHAsset]
    let start: Int
    let onSend: (PHAsset) -> Void
    let onShare: (PHAsset) -> Void
    let onDelete: (PHAsset) -> Void
    let onClose: () -> Void
    @State private var page = 0
    @State private var chrome = true
    @State private var dragY: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { index, asset in
                    DrishGalleryPage(asset: asset, active: index == page)
                        .tag(index)
                        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() } }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            if chrome, assets.indices.contains(page) {
                VStack {
                    HStack {
                        Button(action: onClose) {
                            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                        Spacer()
                        Text("\(page + 1) of \(assets.count)")
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).frame(height: 32)
                            .background { Capsule().fill(Color.black.opacity(0.2)).drishGlassCapsule(tint: .dark, edge: false) }
                        Spacer()
                        Color.clear.frame(width: 44, height: 44)
                    }
                    .padding(.horizontal, 16).padding(.top, 8)
                    Spacer()
                    HStack(spacing: 14) {
                        Button { onShare(assets[page]) } label: {
                            Image(systemName: "square.and.arrow.up").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                                .frame(width: 52, height: 52)
                                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Share")
                        Button { onDelete(assets[page]) } label: {
                            Image(systemName: "trash").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                                .frame(width: 52, height: 52)
                                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete")
                        .accessibilityIdentifier("drish-camera-viewer-delete")
                        Spacer()
                        Button { onSend(assets[page]) } label: {
                            HStack(spacing: 6) {
                                Text(theme.sendLabel).font(.system(size: 16, weight: .bold))
                                Image(systemName: "arrow.up").font(.system(size: 13, weight: .heavy))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 22).frame(height: 52)
                            .background(theme.primary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("drish-camera-viewer-send")
                    }
                    .padding(.horizontal, 20).padding(.bottom, 16)
                }
                .transition(.opacity)
            }
        }
        .offset(y: max(0, dragY))
        .simultaneousGesture(DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                dragY = value.translation.height
            }
            .onEnded { value in
                if dragY > 140 || value.predictedEndTranslation.height > 320 { onClose() }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { dragY = 0 }
            })
        .statusBarHidden(true)
        .onAppear { page = start }
        .onChange(of: assets.count) { _, count in
            if count == 0 { onClose() } else if page >= count { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { page = count - 1 } }
        }
    }
}

struct DrishGalleryPage: View {
    let asset: PHAsset
    let active: Bool
    @State private var image: UIImage?
    @State private var player: AVPlayer?

    /// Stop and drop the player (before a delete, on disappear).
    private func release() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    var body: some View {
        ZStack {
            if let player, active {
                DrishGalleryPlayerView(player: player)
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: asset.localIdentifier) {
            let screen = UIScreen.main.bounds.size, scale = UIScreen.main.scale
            _ = DrishGalleryImages.request(asset, size: CGSize(width: screen.width * scale, height: screen.height * scale)) { image = $0 }
        }
        .task(id: active) {
            guard active, asset.mediaType == .video else { player?.pause(); return }
            if player == nil, let item = await DrishPhotosBridge.playerItem(asset)?.value {
                player = AVPlayer(playerItem: item)
            }
            player?.play()
        }
        .onDisappear { release() }
        .onReceive(NotificationCenter.default.publisher(for: DrishGalleryViewer.releaseNotice)) { _ in release() }
    }
}

// MARK: - Export / save / stills

enum DrishGalleryExport {
    /// Originals to temp files (photo data as stored, video resource), in order.
    @MainActor
    static func stage(_ assets: [PHAsset]) async -> [CameraItem] {
        var items: [CameraItem] = []
        for asset in assets {
            if let item = await stage(asset) { items.append(item) }
        }
        return items
    }

    private static func stage(_ asset: PHAsset) async -> CameraItem? {
        let tmp = FileManager.default.temporaryDirectory
        if asset.mediaType == .video {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .fullSizeVideo }) ?? resources.first(where: { $0.type == .video }) else { return nil }
            let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
            let file = tmp.appendingPathComponent("drish-gallery-\(UUID().uuidString).\(ext.isEmpty ? "mov" : ext)")
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let ok: Bool = await withCheckedContinuation { continuation in
                PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options) { error in
                    continuation.resume(returning: error == nil)
                }
            }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            // 500 MB = the chat send cap (ChatMediaPrep); a 60 s 4K30 camera take is ~360 MB.
            guard ok, size > 0, size <= 500 * 1024 * 1024 else { try? FileManager.default.removeItem(at: file); return nil }
            return CameraItem(path: file.path, mime: UTType(resource.uniformTypeIdentifier)?.preferredMIMEType ?? "video/quicktime",
                                    name: resource.originalFilename, type: "video")
        }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let result: (Data, String)? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
                continuation.resume(returning: data.map { ($0, uti ?? UTType.jpeg.identifier) })
            }
        }
        guard let (data, uti) = result else { return nil }
        let type = UTType(uti) ?? .jpeg
        let ext = type.preferredFilenameExtension ?? "jpg"
        let file = tmp.appendingPathComponent("drish-gallery-\(UUID().uuidString).\(ext)")
        guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        return CameraItem(path: file.path, mime: type.preferredMIMEType ?? "image/jpeg", name: "Photo.\(ext)", type: "image")
    }
}

/// Home camera: every capture goes straight to Photos (add-only access).
enum DrishCameraLibrary {
    enum Result: Sendable { case saved, denied, failed }

    static func save(_ items: [CameraItem]) async -> Result {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard status == .authorized || status == .limited else { return .denied }
        let files = items.map { (URL(fileURLWithPath: $0.path), $0.type == "video") }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for (url, video) in files {
                    PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: url, options: nil)
                }
            }
            return .saved
        } catch {
            DrishCameraLog.note("[Camera] save failed: \(error.localizedDescription)")
            return .failed
        }
    }
}

/// Small stills for the thumbnail fly-in, decoded off the main thread.
enum DrishCameraThumbs {
    static func still(_ url: URL, video: Bool) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            if video {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 600, height: 600)
                guard let cg = try? await generator.image(at: .zero).image else { return nil }
                return UIImage(cgImage: cg)
            }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 600]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }
}

/// Saved / sent videos must not be mirrored: a negative-determinant track
/// transform is logged (and asserts in Debug).
enum DrishVideoOrientation {
    static func check(_ url: URL) {
        Task.detached(priority: .utility) {
            guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                  let transform = try? await track.load(.preferredTransform) else { return }
            let determinant = transform.a * transform.d - transform.b * transform.c
            if determinant < 0 {
                DrishCameraLog.note("[Camera] MIRRORED video transform \(transform)")
                assertionFailure("DrishCamera wrote a mirrored video")
            }
        }
    }
}

// MARK: - Presentation

/// Presents the gallery full screen: zoom from the thumbnail on iOS 18+.
struct DrishCameraGalleryCover: ViewModifier {
    @Binding var isPresented: Bool
    let namespace: Namespace.ID
    let theme: CameraTheme
    let allowsVideo: Bool
    let onPick: ([CameraItem]) -> Void

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: $isPresented) {
            let gallery = DrishCameraGallery(theme: theme, allowsVideo: allowsVideo,
                                            onPick: { items in
                                                isPresented = false
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onPick(items) }
                                            },
                                            onClose: { isPresented = false })
            if #available(iOS 18.0, *) {
                gallery.navigationTransition(.zoom(sourceID: "drish-camera-gallery", in: namespace))
            } else {
                gallery
            }
        }
    }
}

extension View {
    /// The thumbnail the gallery zooms out of (iOS 18+).
    @ViewBuilder
    func drishGallerySource(_ namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(id: "drish-camera-gallery", in: namespace) { $0.clipShape(RoundedRectangle(cornerRadius: 26)) }
        } else {
            self
        }
    }
}
#endif
