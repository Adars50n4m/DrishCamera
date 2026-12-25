# DrishCamera

A complete camera screen for SwiftUI apps. Add one view and get photo, video, several lenses recording at once, manual controls and a gallery.

- iOS 17 or later, Swift 6, Xcode 26 or later
- No third-party dependencies
- MIT license

![Director Mode, Vlog Mode, the Pro panel and the chat camera](docs/screens.jpg)

*Simulator screenshots. The Simulator has no camera, so the kit draws a stand-in picture.*

## Install

In Xcode, choose **File › Add Package Dependencies** and paste the address of this repository. Or in `Package.swift`:

```swift
.package(url: "https://github.com/Adars50n4m/DrishCamera.git", from: "1.0.0")
```

Then add these keys to your app's Info.plist:

| Key | Needed for |
|---|---|
| `NSCameraUsageDescription` | Everything |
| `NSMicrophoneUsageDescription` | Video with sound |
| `NSPhotoLibraryAddUsageDescription` | Saving to Photos (`flow: .library`) |
| `NSPhotoLibraryUsageDescription` | The built-in gallery and the recent-photos strip |

## Use

**Pick up a photo or video for your app.** The user shoots, taps Send, and you get the files:

```swift
import DrishCamera

.fullScreenCover(isPresented: $showCamera) {
    DrishCameraScreen(accent: .blue, features: .chat,
                      onCapture: { items in
                          // items[0].path, .mime, .type ("image" or "video")
                          showCamera = false
                      },
                      onCancel: { showCamera = false })
}
```

The files are in your app's temporary folder. Move the ones you want to keep.

**A full camera app.** Captures are saved to Photos, and the thumbnail opens the gallery:

```swift
DrishCameraScreen(accent: .red, features: .pro, flow: .library, builtInGallery: true,
                  onCapture: { _ in }, onCancel: nil)
```

**Choose your own features.** Start from a preset and change it:

```swift
var features = CameraFeatures.pro
features.director = false
features.maxClipSeconds = 30
```

`Example/DrishCameraDemo.xcodeproj` shows both cameras.

## What it does

| | `.chat` | `.pro` |
|---|:-:|:-:|
| Photo, and hold the shutter for video | ✓ | ✓ |
| Flip the camera while recording, in one file | ✓ | ✓ |
| Pause and resume a recording | ✓ | ✓ |
| Frame ratios 3:4, 9:16, 1:1 and 16:9 | ✓ | ✓ |
| Tap to focus, hold to lock focus and exposure | ✓ | ✓ |
| Strip of recent photos | ✓ | |
| **Director Mode**: the rear lenses together, one file per lens | | ✓ |
| **Vlog Mode**: front and back together, as separate files, one merged file or both | | ✓ |
| Slow motion at 120 or 240 fps | | ✓ |
| Manual ISO, shutter, white balance and focus, with focus peaking | | ✓ |
| Histogram, level and grid | | ✓ |
| Up to 48 MP photos, 4K at 60 fps, HDR video | | ✓ |

A control appears only when the phone supports it. Director Mode and Vlog Mode need a phone that can run several cameras at once.

## Where it is going: an AI camera

DrishCamera is a working camera today. The next goal is a camera that helps you take a better picture. **None of this is built yet:**

- **Live pose suggestions.** The camera looks at the person and the scene, suggests a pose, and shows an outline to match.
- **Live framing tips.** Short hints while you aim, such as "step back", "lower the phone" or "turn towards the light".
- **Automatic edit after the shot.** Light, colour, crop and straightening are fixed for you. The original is always kept.

The plan is to run all of this on the phone, so pictures do not leave it. Each feature will be optional, and the plain camera will stay as fast as it is now. Ideas and help are welcome in the issues.

## How it works

- The preview is a plain `AVCaptureVideoPreviewLayer`. No frame is processed for display.
- Session work runs on its own serial queue, never on the main thread.
- One `AVAssetWriter` records every clip. That is why a take survives a camera flip and stays one file.
- Director Mode tries quality levels from best to lowest and keeps the first one the phone can run. If the phone gets hot it slows to 24 fps, then leaves the mode.
- Director and Vlog files start together: every encoder is opened first, and recording begins once the slowest lens has delivered a frame.
- The microphone joins the session when you enter a video or multi-camera mode, or hold the shutter for video. It leaves when the camera closes.

The comments in the source explain why each of these was done, with timings measured on a phone where we have them.

## Test

```sh
swift test
```

This runs the logic tests on a Mac: crop maths, the recording clock and the choice of camera format. The demo project also has UI tests that take a photo and open the gallery in the Simulator.

Lenses, HDR, slow motion and multi-camera modes can only be tested on a real iPhone.

## Known limits

- Portrait orientation and iPhone only.
- The interface text is in English and not localised yet.
- Cinematic video (iOS 26) is hidden by default. To try it, set `drish.camera.labModes` to `true` in `UserDefaults`.

## Contribute

Bug reports and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) has the details and some good places to start.

## License

[MIT](LICENSE) © 2026 Adarsh Kumar
