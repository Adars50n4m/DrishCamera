# Contributing

## Report a bug

Please include the iPhone model, the iOS version, and the steps. For camera problems, set `DrishCameraEnvironment.logsToFile = true` before the camera opens, repeat the problem, and attach `Documents/drish-camera.log`. Read it first: it holds timings, camera formats and file names, and no pictures.

## Send a change

1. Open an issue first if the change is large.
2. Run `swift test`, and run the demo's UI tests in Xcode.
3. If you touched capture, recording or a multi-camera mode, test on a real iPhone and say which one.
4. Keep camera session calls on the session queue, and keep per-frame work out of the preview.

`Example/DrishCameraDemo.xcodeproj` is generated from `Example/project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen). Edit the `.yml` file and run `xcodegen generate` in `Example`.

## Good places to start

- Pose suggestions and framing tips (see the README): ideas, pose sets and experiments
- Localise the interface text
- Landscape and iPad layouts
- Results from more iPhone models: which Director and Vlog sets work, and at what quality
- Split `Camera.swift`, which is large, into smaller files
