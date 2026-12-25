import CoreGraphics
import XCTest
@testable import DrishCamera

final class DrishCameraCropTests: XCTestCase {
    func testCenteredTrimsSidesOfAWiderSource() {
        // 3:4 sensor frame (upright 3024×4032) cropped to 9:16.
        let rect = DrishCameraCrop.centered(in: CGSize(width: 3024, height: 4032), aspect: 9.0 / 16.0)
        XCTAssertEqual(rect.height, 4032, accuracy: 0.01)
        XCTAssertEqual(rect.width, 2268, accuracy: 0.01)
        XCTAssertEqual(rect.minX, 378, accuracy: 0.01)
        XCTAssertEqual(rect.minY, 0, accuracy: 0.01)
    }

    func testCenteredTrimsTopAndBottomOfATallerSource() {
        let rect = DrishCameraCrop.centered(in: CGSize(width: 1080, height: 1920), aspect: 1)
        XCTAssertEqual(rect, CGRect(x: 0, y: 420, width: 1080, height: 1080))
        let wide = DrishCameraCrop.centered(in: CGSize(width: 1080, height: 1920), aspect: 16.0 / 9.0)
        XCTAssertEqual(wide.width, 1080, accuracy: 0.01)
        XCTAssertEqual(wide.height, 607.5, accuracy: 0.01)
        XCTAssertEqual(wide.midY, 960, accuracy: 0.01)
    }

    func testSameAspectIsUntouched() {
        let size = CGSize(width: 3024, height: 4032)
        XCTAssertEqual(DrishCameraCrop.centered(in: size, aspect: 3.0 / 4.0), CGRect(origin: .zero, size: size))
    }

    func testPixelCropIsEvenAndCentred() {
        let crop = DrishCameraCrop.pixelCrop(width: 1080, height: 1920, aspect: 16.0 / 9.0)
        XCTAssertEqual(Int(crop.width) % 2, 0)
        XCTAssertEqual(Int(crop.height) % 2, 0)
        XCTAssertEqual(crop.width, 1080)
        XCTAssertEqual(crop.height, 606)
        XCTAssertEqual(crop.minY, 657)
    }

    func testOutputSizeCapsTheLongSide() {
        // PHOTO-format hold (4:3, 3024×4032 frames) to 9:16, long side 1920.
        let size = DrishCameraCrop.outputSize(sourceWidth: 3024, sourceHeight: 4032, aspect: 9.0 / 16.0, maxLong: 1920)
        XCTAssertEqual(size.height, 1920)
        XCTAssertEqual(size.width, 1080)
        // 1080p VIDEO to 1:1 stays at full resolution.
        let square = DrishCameraCrop.outputSize(sourceWidth: 1080, sourceHeight: 1920, aspect: 1, maxLong: 1920)
        XCTAssertEqual(square.width, 1080)
        XCTAssertEqual(square.height, 1080)
        // Landscape take (phone sideways) with the 9:16 choice → 16:9 file.
        let land = DrishCameraCrop.outputSize(sourceWidth: 1920, sourceHeight: 1080,
                                             aspect: DrishCameraRatio.nineSixteen.aspect(landscape: true), maxLong: 1920)
        XCTAssertEqual(land.width, 1920)
        XCTAssertEqual(land.height, 1080)
    }

    func testPreviewFrames() {
        let screen = CGSize(width: 402, height: 874)
        XCTAssertEqual(DrishCameraCrop.previewFrame(screen: screen, ratio: .nineSixteen), CGRect(origin: .zero, size: screen))
        let photo = DrishCameraCrop.previewFrame(screen: screen, ratio: .threeFour)
        XCTAssertEqual(photo.width, 402, accuracy: 0.01)
        XCTAssertEqual(photo.height, 536, accuracy: 0.01)
        XCTAssertEqual(photo.midY, 437, accuracy: 0.01)
        let square = DrishCameraCrop.previewFrame(screen: screen, ratio: .square)
        XCTAssertEqual(square.size, CGSize(width: 402, height: 402))
        let wide = DrishCameraCrop.previewFrame(screen: screen, ratio: .sixteenNine)
        XCTAssertEqual(wide.height, 402 * 9 / 16, accuracy: 0.01)
    }

    func testRatioCycling() {
        XCTAssertEqual(DrishCameraRatio.threeFour.next(in: DrishCameraRatio.photoChoices), .nineSixteen)
        XCTAssertEqual(DrishCameraRatio.sixteenNine.next(in: DrishCameraRatio.photoChoices), .threeFour)
        XCTAssertEqual(DrishCameraRatio.sixteenNine.next(in: DrishCameraRatio.videoChoices), .nineSixteen)
        // A photo-only ratio in VIDEO falls back to the first video choice.
        XCTAssertEqual(DrishCameraRatio.threeFour.next(in: DrishCameraRatio.videoChoices), .nineSixteen)
        XCTAssertEqual(DrishCameraRatio.sixteenNine.aspect(landscape: true), 9.0 / 16.0, accuracy: 0.0001)
    }
}

final class DrishRecordingClockTests: XCTestCase {
    func testStartPauseResumeStop() {
        var clock = DrishRecordingClock(limit: 60, warnBefore: 10)
        XCTAssertEqual(clock.state, .idle)
        XCTAssertTrue(clock.start(at: 100))
        XCTAssertFalse(clock.start(at: 101), "a running take can't start again")
        XCTAssertEqual(clock.elapsed(at: 105), 5, accuracy: 0.001)
        XCTAssertTrue(clock.pause(at: 110))
        XCTAssertFalse(clock.pause(at: 111), "already paused")
        // Paused time doesn't count.
        XCTAssertEqual(clock.elapsed(at: 140), 10, accuracy: 0.001)
        XCTAssertTrue(clock.resume(at: 140))
        XCTAssertFalse(clock.resume(at: 141), "already recording")
        XCTAssertEqual(clock.elapsed(at: 145), 15, accuracy: 0.001)
        XCTAssertEqual(clock.stop(at: 150), 20, accuracy: 0.001)
        XCTAssertEqual(clock.state, .stopped)
        XCTAssertEqual(clock.pauses, 1)
        XCTAssertFalse(clock.pause(at: 151), "a stopped take can't pause")
    }

    func testWarningAndLimitCountRecordedTimeOnly() {
        var clock = DrishRecordingClock(limit: 60, warnBefore: 10)
        clock.start(at: 0)
        XCTAssertFalse(clock.warning(at: 49))
        XCTAssertTrue(clock.warning(at: 51))
        clock.pause(at: 55)
        XCTAssertFalse(clock.warning(at: 80), "no warning while paused")
        XCTAssertFalse(clock.reachedLimit(at: 500), "paused time never reaches the limit")
        clock.resume(at: 500)
        XCTAssertFalse(clock.reachedLimit(at: 504))
        XCTAssertTrue(clock.reachedLimit(at: 505))
        XCTAssertEqual(clock.elapsed(at: 900), 60, accuracy: 0.001, "never above the limit")
        XCTAssertEqual(clock.progress(at: 900), 1, accuracy: 0.001)
    }

    func testResumeRefusedAtTheLimit() {
        var clock = DrishRecordingClock(limit: 10, warnBefore: 3)
        clock.start(at: 0)
        clock.pause(at: 10)
        XCTAssertFalse(clock.resume(at: 20), "nothing left to record")
        XCTAssertTrue(clock.reachedLimit(at: 20))
    }

    func testRestartAfterStopAndReset() {
        var clock = DrishRecordingClock(limit: 60)
        clock.start(at: 0)
        clock.stop(at: 4)
        XCTAssertTrue(clock.start(at: 10))
        XCTAssertEqual(clock.elapsed(at: 12), 2, accuracy: 0.001)
        clock.reset()
        XCTAssertEqual(clock.state, .idle)
        XCTAssertEqual(clock.elapsed(at: 50), 0)
    }

    func testClockText() {
        XCTAssertEqual(DrishRecordingClock.clock(0), "0:00")
        XCTAssertEqual(DrishRecordingClock.clock(7.9), "0:07")
        XCTAssertEqual(DrishRecordingClock.clock(60), "1:00")
        XCTAssertEqual(DrishRecordingClock.clock(125), "2:05")
    }
}

final class DrishPauseTimelineTests: XCTestCase {
    func testFramesAreShiftedBackOverAPause() {
        var line = DrishPauseTimeline(fps: 30)
        let f = 1.0 / 30
        XCTAssertEqual(line.video(10), 10)
        XCTAssertEqual(line.video(10 + f)!, 10 + f, accuracy: 1e-9)
        line.pause()
        XCTAssertNil(line.video(10 + 2 * f), "paused frames are dropped")
        XCTAssertNil(line.audio(10 + 2 * f), "paused audio is dropped")
        line.resume()
        XCTAssertNil(line.audio(15), "audio waits for the first video frame after a resume")
        let out = line.video(15)!
        XCTAssertEqual(out, 10 + 2 * f, accuracy: 1e-9, "continues one frame after the last written")
        XCTAssertEqual(line.offset, 15 - (10 + 2 * f), accuracy: 1e-9)
        XCTAssertEqual(line.audio(15.01)!, 15.01 - line.offset, accuracy: 1e-9)
        XCTAssertEqual(line.video(15 + f)!, out + f, accuracy: 1e-9)
    }

    func testTwoPausesAccumulate() {
        var line = DrishPauseTimeline(fps: 30)
        let f = 1.0 / 30
        _ = line.video(0)
        line.pause(); line.resume()
        _ = line.video(5)                      // gap ≈ 5 s
        line.pause(); line.resume()
        let out = line.video(9)!              // second gap ≈ 4 s
        XCTAssertEqual(out, 2 * f, accuracy: 1e-9)
    }

    func testNeverBackwards() {
        var line = DrishPauseTimeline(fps: 30)
        _ = line.video(1)
        XCTAssertNil(line.video(0.9), "a late frame older than the last is dropped")
    }
}

final class DrishPhotoFormatPickTests: XCTestCase {
    // iPhone 16 Pro triple camera, roughly: 1440×1080, 1920×1440 (12 MP), 4032×3024 (24 MP), plus a 16:9.
    let formats = [
        DrishPhotoFormatCandidate(width: 1920, height: 1080, maxPhotoArea: 12_192_768, highQuality: true),
        DrishPhotoFormatCandidate(width: 1440, height: 1080, maxPhotoArea: 12_192_768, highQuality: true),
        DrishPhotoFormatCandidate(width: 1920, height: 1440, maxPhotoArea: 12_192_768, highQuality: true),
        DrishPhotoFormatCandidate(width: 4032, height: 3024, maxPhotoArea: 24_470_208, highQuality: true),
    ]

    func testChatTakesTheSmallSharpStreamFor12MP() {
        XCTAssertEqual(DrishPhotoFormatPick.best(formats, targetMegapixels: 12), 2, "1920×1440, not the 12 MP video stream")
    }

    func testProStillGetsItsBiggestStills() {
        XCTAssertEqual(DrishPhotoFormatPick.best(formats, targetMegapixels: 48), 3)
        XCTAssertEqual(DrishPhotoFormatPick.best(formats, targetMegapixels: 24), 3)
    }

    func testDeepFusionBeatsASmallerStream() {
        var list = formats
        list[2].highQuality = false
        XCTAssertEqual(DrishPhotoFormatPick.best(list, targetMegapixels: 12), 3)
    }

    func testOnly1080HighFormatsStillWork() {
        let old = [DrishPhotoFormatCandidate(width: 1440, height: 1080, maxPhotoArea: 12_000_000, highQuality: false)]
        XCTAssertEqual(DrishPhotoFormatPick.best(old, targetMegapixels: 12), 0)
        XCTAssertNil(DrishPhotoFormatPick.best([formats[0]], targetMegapixels: 12), "no 4:3 format: the caller falls back")
    }

    func testTheSmallestStreamWinsAmongEqualStills() {
        var list = formats
        list.append(DrishPhotoFormatCandidate(width: 2016, height: 1512, maxPhotoArea: 12_192_768, highQuality: true))
        XCTAssertEqual(DrishPhotoFormatPick.best(list, targetMegapixels: 12), 2, "1920×1440 over 2016×1512")
    }
}

/// The preview: one fixed-size preview layer, scaled and
/// clipped per ratio. What shows must be exactly the saved crop.
final class DrishPreviewGeometryTests: XCTestCase {
    let screen = CGSize(width: 402, height: 874)

    func testBaseIsTheWholeStreamScreenWide() {
        let base = DrishCameraCrop.previewBase(screenWidth: 402, streamAspect: 4.0 / 3.0)
        XCTAssertEqual(base.width, 402, accuracy: 0.001)
        XCTAssertEqual(base.height, 536, accuracy: 0.001)
    }

    func testScaleFillsEveryRatioFrame() {
        let base = DrishCameraCrop.previewBase(screenWidth: screen.width, streamAspect: 4.0 / 3.0)
        for ratio in DrishCameraRatio.allCases {
            let frame = DrishCameraCrop.previewFrame(screen: screen, ratio: ratio).size
            let scale = DrishCameraCrop.fillScale(base: base, frame: frame)
            XCTAssertGreaterThanOrEqual(base.width * scale + 0.001, frame.width, "\(ratio)")
            XCTAssertGreaterThanOrEqual(base.height * scale + 0.001, frame.height, "\(ratio)")
            // 9:16 fills the whole (taller) screen as before; the others show
            // exactly the saved centre crop of the stream.
            guard !ratio.isFull else { continue }
            let shown = CGSize(width: frame.width / scale / base.width, height: frame.height / scale / base.height)
            let crop = DrishCameraCrop.centered(in: CGSize(width: 1, height: 4.0 / 3.0),
                                               aspect: ratio.aspect(landscape: false))
            XCTAssertEqual(shown.width, crop.width, accuracy: 0.002, "\(ratio)")
            XCTAssertEqual(shown.height * 4.0 / 3.0, crop.height, accuracy: 0.002, "\(ratio)")
        }
        let threeFour = DrishCameraCrop.previewFrame(screen: screen, ratio: .threeFour).size
        XCTAssertEqual(DrishCameraCrop.fillScale(base: base, frame: threeFour), 1, accuracy: 0.001)
    }

    func testLayerPointUndoesTheScale() {
        let base = CGSize(width: 402, height: 536)
        let frame = screen   // 9:16: the base is scaled up to fill
        let scale = DrishCameraCrop.fillScale(base: base, frame: frame)
        let centre = DrishCameraCrop.layerPoint(CGPoint(x: 201, y: 437), frame: frame, base: base)
        XCTAssertEqual(centre.x, 201, accuracy: 0.001)
        XCTAssertEqual(centre.y, 268, accuracy: 0.001)
        let corner = DrishCameraCrop.layerPoint(.zero, frame: frame, base: base)
        XCTAssertEqual(corner.x, 201 - 201 / scale, accuracy: 0.001)
        XCTAssertEqual(corner.y, 268 - 437 / scale, accuracy: 0.001)
    }
}

final class DrishVideoFormatShareTests: XCTestCase {
    func testChat1440StreamServes1080p30() {
        XCTAssertTrue(DrishVideoFormatShare.photoStreamServes(photoWidth: 1920, photoHeight: 1440, photoMaxFPS: 30,
                                                             clipWidth: 1920, clipHeight: 1080, clipFPS: 30,
                                                             hdr: false, stabilized: true))
    }

    func testNoShareFor4KHDR60OrUnstabilised() {
        func serves(_ w: Int, _ h: Int, fps: Int = 30, hdr: Bool = false, stab: Bool = true, max: Double = 30) -> Bool {
            DrishVideoFormatShare.photoStreamServes(photoWidth: 1920, photoHeight: 1440, photoMaxFPS: max,
                                                   clipWidth: w, clipHeight: h, clipFPS: fps, hdr: hdr, stabilized: stab)
        }
        XCTAssertFalse(serves(3840, 2160), "4K needs its own stream")
        XCTAssertFalse(serves(1920, 1080, fps: 60, max: 60), "60 fps keeps the video format")
        XCTAssertFalse(serves(1920, 1080, hdr: true))
        XCTAssertFalse(serves(1920, 1080, stab: false), "a stream without stabilisation would shake the clip")
    }
}

final class DrishCaptureTrayTests: XCTestCase {
    func testShootManyThenSend() {
        var tray = DrishCaptureTray()
        XCTAssertTrue(tray.shutter())
        XCTAssertTrue(tray.shutter())
        XCTAssertEqual(tray.total, 2)
        tray.landed()
        tray.failed()
        XCTAssertEqual(tray.waiting, 1)
        XCTAssertEqual(tray.inFlight, 0)
        tray.cleared()
        XCTAssertEqual(tray.total, 0)
    }

    func testFullTrayRefusesInsteadOfDropping() {
        var tray = DrishCaptureTray()
        for _ in 0..<DrishCaptureTray.limit { XCTAssertTrue(tray.shutter()) }
        XCTAssertFalse(tray.shutter())
        XCTAssertEqual(tray.inFlight, DrishCaptureTray.limit)
    }

    func testClipWithStillsCountsEveryFile() {
        var tray = DrishCaptureTray()
        _ = tray.shutter()
        tray.landed(files: 3)
        XCTAssertEqual(tray.waiting, 3)
    }
}

final class DrishCameraGlyphTurnTests: XCTestCase {
    func testTurns() {
        XCTAssertEqual(DrishCameraGlyphTurn.degrees(rawOrientation: 1), 0)
        XCTAssertEqual(DrishCameraGlyphTurn.degrees(rawOrientation: 3), 90)
        XCTAssertEqual(DrishCameraGlyphTurn.degrees(rawOrientation: 4), -90)
        XCTAssertNil(DrishCameraGlyphTurn.degrees(rawOrientation: 5), "flat on a table keeps the last turn")
    }
}

final class DrishStartGateTests: XCTestCase {
    func testNobodyStartsBeforeTheSlowestCamera() {
        let gate = DrishStartGate(count: 3)
        XCTAssertFalse(gate.admits("wide", at: 10.00))
        XCTAssertFalse(gate.admits("ultrawide", at: 10.01))
        XCTAssertFalse(gate.admits("wide", at: 10.03))
        XCTAssertTrue(gate.admits("tele", at: 11.20), "the last camera opens the gate with its first frame")
        XCTAssertFalse(gate.admits("wide", at: 11.19), "a late frame from before the start is dropped")
        XCTAssertTrue(gate.admits("wide", at: 11.21))
        XCTAssertTrue(gate.admits("ultrawide", at: 11.22))
    }

    func testASilentCameraDoesNotBlockTheOthers() {
        let gate = DrishStartGate(count: 2, patience: 1.5)
        XCTAssertFalse(gate.admits("wide", at: 5.0))
        XCTAssertFalse(gate.admits("wide", at: 6.4))
        XCTAssertTrue(gate.admits("wide", at: 6.5))
        XCTAssertTrue(gate.admits("front", at: 6.6))
    }
}

final class DrishStageTests: XCTestCase {
    func testPictureCoversTheStage() {
        for size in [CGSize(width: 402, height: 874), CGSize(width: 375, height: 667), CGSize(width: 1024, height: 1366),
                     CGSize(width: 874, height: 402)] {
            let picture = DrishStageMath.pictureSize(covering: size)
            XCTAssertGreaterThanOrEqual(picture.width, size.width - 0.01)
            XCTAssertGreaterThanOrEqual(picture.height, size.height - 0.01)
        }
    }

    func testDeepAccentIsLightenedUntilItReads() {
        XCTAssertLessThan(DrishContrast.contrastOnBlack(188.0 / 255, 0, 42.0 / 255), 4.5)
        let c = DrishContrast.readable(188.0 / 255, 0, 42.0 / 255)
        XCTAssertGreaterThanOrEqual(DrishContrast.contrastOnBlack(c.0, c.1, c.2), 4.5)
        XCTAssertGreaterThan(c.0, c.1, "still red")
        let bright = DrishContrast.readable(1, 0.27, 0.23)
        XCTAssertEqual(bright.1, 0.27, accuracy: 0.001, "a bright accent is left alone")
    }
}
