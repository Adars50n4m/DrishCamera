#if canImport(UIKit) && canImport(AVFoundation) && !os(Android)
import SwiftUI
import UIKit

// ─────────────────────────────────────────────────────────────────────────────
// The camera's busy controls as their own views. Each
// reads only the model values it draws, so a pinch (zoom every touch event),
// a held shutter (drag every event), the mode pill's drag, the audio meter or
// a capture landing re-renders that control alone, never the whole camera
// screen (DrishCameraScreen's body is big: re-running it per touch event cost
// whole frames in Low Power Mode).
// ─────────────────────────────────────────────────────────────────────────────

/// iOS-style zoom row: plain numerals; the active stop sits in a small dark
/// circle with the live value in the accent; swipe for smooth zoom.
struct DrishCameraZoomRow: View {
    let model: DrishCameraModel
    let accent: Color
    @Namespace private var zoomNS

    var body: some View {
        let stops = model.zoomStops
        let display = model.displayZoom
        let active = stops.last { $0 <= display + 0.02 } ?? stops.first ?? 1
        return HStack(spacing: 6) {
            ForEach(stops, id: \.self) { stop in
                let on = stop == active
                Button { model.setDisplayZoom(stop) } label: {
                    ZStack {
                        if on {
                            Circle().fill(Color.black.opacity(0.72))
                                .matchedGeometryEffect(id: "drish-zoom-active", in: zoomNS)
                        }
                        Text(on ? DrishCameraScreen.zoomText(abs(display - stop) < 0.05 ? stop : display) + "×" : DrishCameraScreen.zoomText(stop))
                            .font(.system(size: on ? 13 : 12, weight: .bold).monospacedDigit())
                            .foregroundStyle(on ? accent : .white)
                            .shadow(color: .black.opacity(on ? 0 : 0.5), radius: 2, y: 1)
                            .rotationEffect(.degrees(model.glyphTurn))
                    }
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom \(DrishCameraScreen.zoomText(stop)) times")
                .accessibilityIdentifier("drish-camera-zoom-\(DrishCameraScreen.zoomText(stop))")
            }
        }
        .padding(.horizontal, 4)
        .contentShape(Capsule())
        .simultaneousGesture(DragGesture(minimumDistance: 6)
            .onChanged { value in model.zoomSwipe(value.translation.width) }
            .onEnded { _ in model.zoomSwipeEnded() })
        .animation(.spring(response: 0.32, dampingFraction: 0.72), value: active)
    }
}

/// The big zoom readout while pinching / sliding up on a held shutter.
struct DrishCameraZoomHint: View {
    let model: DrishCameraModel
    let accent: Color

    var body: some View {
        VStack(spacing: 6) {
            Text(DrishCameraScreen.zoomText(model.displayZoom) + "×")
                .font(.system(size: 17, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 14).frame(height: 38)
                .background { Capsule().fill(accent) }
            if model.holding {
                Text("Slide up\nto zoom")
                    .font(.system(size: 13, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Mode pill (iOS 26 Camera): hugs the selected mode plus its nearest
/// neighbours, a drag widens it and slides the labels; the release snaps
/// (selection tick) and the pill springs back compact around the new mode.
struct DrishCameraModeSwitcher: View {
    let model: DrishCameraModel
    /// Live finger offset while the pill is dragged (this view's own state:
    /// the drag never re-renders the camera screen).
    @State private var carouselDrag: CGFloat = 0
    /// Labels already passed during this drag (a tick per label, like a detent).
    @State private var dragSteps = 0

    var body: some View {
        let modes = model.carouselModes
        let current = model.carousel
        let index = modes.firstIndex(of: current) ?? 0
        let prev = index > 0 ? modes[index - 1] : nil
        let next = index + 1 < modes.count ? modes[index + 1] : nil
        let leftPart = prev.map { $0.width * (next == nil ? 1 : 0.62) } ?? 0
        let rightPart = next.map { $0.width * (prev == nil ? 1 : 0.62) } ?? 0
        let reveal = min(80, abs(carouselDrag) * 0.6)
        let width = min(262, leftPart + current.width + rightPart + 8 + reveal * 2)
        let before = modes.prefix(index).reduce(0) { $0 + $1.width }
        let anchor = leftPart + 4 + reveal
        let pull = max(-120, min(120, carouselDrag))
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.17))
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                .frame(width: current.width - 6, height: 32)
                .offset(x: anchor + 3)
            HStack(spacing: 0) {
                ForEach(modes, id: \.self) { entry in label(entry, on: entry == current).frame(width: entry.width) }
            }
            .fixedSize()
            .offset(x: anchor - before + pull)
            .allowsHitTesting(false)
        }
        .frame(width: width, height: 40, alignment: .leading)
        .background { Capsule().fill(Color.black.opacity(0.35)).drishGlassCapsule(tint: .dark, edge: false) }
        .clipShape(Capsule())
        .mask {
            HStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 18)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 18)
            }
        }
        .contentShape(Capsule())
        .onTapGesture(coordinateSpace: .local) { point in
            var x = anchor - before
            for entry in modes {
                if point.x >= x && point.x < x + entry.width {
                    if entry != current { withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { model.selectCarousel(entry) } }
                    return
                }
                x += entry.width
            }
        }
        .gesture(DragGesture(minimumDistance: 10)
            .onChanged { value in
                withAnimation(.interactiveSpring(response: 0.25, dampingFraction: 0.86)) { carouselDrag = value.translation.width }
                // A light detent tick as each neighbouring label passes the middle.
                let steps = Int((abs(value.translation.width) / 70).rounded(.down))
                if steps != dragSteps {
                    dragSteps = steps
                    let target = index + (value.translation.width < 0 ? steps : -steps)
                    if modes.indices.contains(target) { model.tick() }
                }
            }
            .onEnded { value in
                dragSteps = 0
                let moved = value.translation.width + (value.predictedEndTranslation.width - value.translation.width) * 0.3
                let steps = abs(moved) < 28 ? 0 : max(1, min(3, Int((abs(moved) / 70).rounded())))
                let target = min(modes.count - 1, max(0, index + (moved < 0 ? steps : -steps)))
                withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) {
                    carouselDrag = 0
                    if target != index { model.selectCarousel(modes[target]) }
                }
            })
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: current)
        .accessibilityIdentifier("drish-camera-modes")
    }

    private func label(_ entry: DrishCameraCarousel, on: Bool) -> some View {
        Button { model.selectCarousel(entry) } label: {   // VoiceOver path; touches go through the pill
            Text(entry.short)
                .font(.system(size: 12, weight: .bold))
                .kerning(0.6)
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(.white.opacity(on ? 1 : 0.55))   // white on the dark track (accent read poorly)
                .animation(.easeOut(duration: 0.2), value: on)
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.accessibility)
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityIdentifier("drish-camera-mode-\(entry.accessibility.lowercased().replacingOccurrences(of: " ", with: "-"))")
    }
}

/// The shutter: white disc for photos (presses in), red disc for video, the
/// red disc morphs into a rounded square while a hands-free take records.
struct DrishCameraShutter: View {
    let model: DrishCameraModel

    var body: some View {
        let red = DrishCameraModel.red
        let rec = model.recordingNow
        let big = rec && !model.locked
        let ring: CGFloat = big ? 96 : 80
        let pull = model.holding ? max(-DrishCameraModel.lockDistance, min(0, model.holdDrag.width)) : 0
        let square = rec && model.locked
        let video = rec || model.mode == .video
        let disc: CGFloat = square ? 30 : video ? (big ? 74 : 62) : 64
        return ZStack {
            Circle()
                .stroke(Color.white.opacity(rec ? 0.5 : 1), lineWidth: rec ? 5 : 4)
                .frame(width: ring - 4, height: ring - 4)
            if rec, model.recordStart != nil {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: model.recordPaused)) { context in
                    Circle()
                        .trim(from: 0, to: min(1, model.clock.progress(at: context.date.timeIntervalSinceReferenceDate)))
                        .stroke(red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: ring - 4, height: ring - 4)
                }
            }
            // ONE shape that morphs (circle ⇄ rounded square, white ⇄ red): no cross-fade pop.
            RoundedRectangle(cornerRadius: square ? 8 : disc / 2, style: .continuous)
                .fill(video ? red : Color.white)
                .frame(width: disc, height: disc)
                .offset(x: pull * 0.35)
                .scaleEffect(model.pressing && !rec ? 0.86 : 1)
        }
        .frame(width: 100, height: 100)
        .opacity(model.busy ? 0.6 : 1)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { model.shutterChanged($0.translation) }
            .onEnded { _ in model.shutterEnded() })
        .animation(.spring(response: 0.3, dampingFraction: 0.66), value: rec)
        .animation(.spring(response: 0.32, dampingFraction: 0.7), value: model.locked)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: model.mode)
        .animation(.spring(response: 0.18, dampingFraction: 0.6), value: model.pressing)
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(rec ? "Stop recording" : model.mode == .photo ? "Take photo" : "Record video")
        .accessibilityHint(model.mode == .photo && !rec ? "Touch and hold to record a video" : "")
        .accessibilityAction { model.accessibleShutter() }
        .accessibilityIdentifier("drish-camera-shutter")
    }
}

/// Recorded time (pauses don't count), "Paused", the seconds left in the last
/// 10 seconds, and the live sound level.
struct DrishCameraRecordingPill: View {
    let model: DrishCameraModel

    var body: some View {
        let paused = model.recordPaused
        return HStack(spacing: 8) {
            Circle().fill(.white).frame(width: 9, height: 9).opacity(paused ? 0.45 : 1)
            if model.recordStart != nil {
                TimelineView(.periodic(from: .now, by: 0.5)) { context in
                    let now = context.date.timeIntervalSinceReferenceDate
                    let warn = model.clock.warning(at: now)
                    HStack(spacing: 6) {
                        Text(DrishRecordingClock.clock(model.clock.elapsed(at: now)))
                            .font(.system(size: 17, weight: .semibold).monospacedDigit())
                        if warn {
                            Text("\(Int(model.clock.remaining(at: now).rounded(.up)))s left")
                                .font(.system(size: 13, weight: .bold).monospacedDigit())
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.7), value: warn)
                }
            } else {
                Text("0:00").font(.system(size: 17, weight: .semibold).monospacedDigit())
            }
            if paused {
                Text("Paused").font(.system(size: 13, weight: .bold)).transition(.scale.combined(with: .opacity))
            } else {
                DrishCameraAudioMeter(model: model)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background {
            if paused {
                Capsule().fill(Color.black.opacity(0.35)).drishGlassCapsule(tint: .dark, edge: false)
            } else {
                Capsule().fill(DrishCameraModel.red)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.72), value: paused)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(paused ? "Recording paused" : "Recording")
        .accessibilityIdentifier("drish-camera-recording")
    }
}

/// Live sound level: five bars (only this view follows the meter).
struct DrishCameraAudioMeter: View {
    let model: DrishCameraModel

    var body: some View {
        let level = model.pro.audioLevel
        if level > 0 {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<5, id: \.self) { bar in
                    Capsule()
                        .fill(Color.white.opacity(level * 5 > Float(bar) ? 1 : 0.35))
                        .frame(width: 3, height: 6 + CGFloat(bar) * 3)
                }
            }
            .frame(height: 18)
            .animation(.easeOut(duration: 0.1), value: level)
            .accessibilityHidden(true)
        }
    }
}

/// Bottom left: the round thumbnail (the last capture or the newest library
/// photo) with a count badge, the solid "Send N" pill above it while captures
/// wait, and the slide-to-lock target while a held take records.
struct DrishCameraLeftSlot: View {
    let model: DrishCameraModel
    let accent: Color
    let sendLabel: String
    let showsThumbnail: Bool
    let galleryNS: Namespace.ID
    /// No captures waiting: the gallery / picker.
    let openGallery: () -> Void

    var body: some View {
        if model.recordingNow {
            if model.holding && !model.locked {
                let pull = min(1, max(0, -model.holdDrag.width / DrishCameraModel.lockDistance))
                VStack(spacing: 6) {
                    Image(systemName: pull >= 1 ? "lock.fill" : "lock.open.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                        .scaleEffect(1 + pull * 0.18)
                    Text("‹ Lock")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .fixedSize()
                }
                .accessibilityLabel("Slide left to lock recording")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        } else if showsThumbnail {
            let count = model.pendingSend.count
            Button {
                // Captures waiting: review them all in the send preview.
                if count > 0 { model.sendPending() } else { openGallery() }
            } label: {
                ZStack {
                    if let thumb = model.thumb {
                        Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 52, height: 52)
                .background { Circle().fill(Color.black.opacity(0.2)).drishGlassCircle(tint: .dark, edge: false) }
                .clipShape(Circle())
                .overlay { Circle().stroke(Color.white.opacity(0.75), lineWidth: 1.5) }
                .rotationEffect(.degrees(model.glyphTurn))
                .keyframeAnimator(initialValue: 1.0, trigger: model.thumbPop) { content, scale in
                    content.scaleEffect(scale)
                } keyframes: { _ in
                    SpringKeyframe(1.16, duration: 0.12, spring: .snappy)
                    SpringKeyframe(1.0, duration: 0.42, spring: .bouncy(duration: 0.42, extraBounce: 0.12))
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.thumbFrame = $0 }
                .drishGallerySource(galleryNS)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(count > 0 ? "Review \(count) capture\(count == 1 ? "" : "s")" : "Gallery")
            .accessibilityIdentifier("drish-camera-gallery")
            .overlay(alignment: .topTrailing) {
                if count > 1 {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                        .frame(minWidth: 20, minHeight: 20)
                        .padding(.horizontal, count > 9 ? 3 : 0)
                        .background(accent, in: Capsule())
                        .overlay { Capsule().stroke(Color.black.opacity(0.35), lineWidth: 1) }
                        .offset(x: 6, y: -4)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .top) {
                if count > 0 { sendPill(count).offset(y: -42) }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.7), value: count)
            .transition(.scale(scale: 0.7).combined(with: .opacity))
        }
    }

    /// Solid accent pill: every waiting capture to the send preview.
    private func sendPill(_ count: Int) -> some View {
        Button { model.sendPending() } label: {
            HStack(spacing: 5) {
                Text(sendLabel).font(.system(size: 14, weight: .bold))
                if count > 1 {
                    Text("\(count)").font(.system(size: 13, weight: .heavy).monospacedDigit())
                        .contentTransition(.numericText())
                }
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .heavy))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(accent, in: Capsule())
            .fixedSize()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
        .accessibilityLabel(count > 1 ? "Send \(count) captures" : "Send capture")
        .accessibilityIdentifier("drish-camera-send")
    }
}

/// Simulator stand-in feed, reading the zoom itself (not the screen's body).
/// With DRISH_DEBUG_CAMERA_FEED the synthetic frames show instead.
struct DrishCameraSimFeedHost: View {
    let model: DrishCameraModel
    var body: some View {
        #if DEBUG && targetEnvironment(simulator)
        if model.simFeedShown, let feed = model.synthetic {
            DrishSimFeedView(display: feed.display)
                .scaleEffect(x: model.front ? -1 : 1, y: 1)   // a mirror, like the front preview
                .allowsHitTesting(false)
        } else {
            DrishCameraSimFeed(front: model.front, zoom: model.displayZoom)
        }
        #else
        DrishCameraSimFeed(front: model.front, zoom: model.displayZoom)
        #endif
    }
}

#if DEBUG && targetEnvironment(simulator)
/// The synthetic feed's display layer in SwiftUI (the feed owns the one view).
struct DrishSimFeedView: UIViewRepresentable {
    let display: DrishSimFeedDisplay
    func makeUIView(context: Context) -> DrishSimFeedDisplay.View { display.view }
    func updateUIView(_ view: DrishSimFeedDisplay.View, context: Context) {}
}
#endif
#endif
