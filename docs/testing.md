# Testing

```sh
cargo clippy --all-targets --all-features -- -D warnings && cargo test
xcodebuild -project ios/mGliff.xcodeproj -scheme mGliff \
  -destination 'platform=iOS Simulator,name=iPad (A16)' test
```

For Android, run the `testDebugUnitTest` and `lintDebug` tasks in `android/`.
Always do it in a container that sees nothing but the project and the SDK.
These tests only touch memory, and have to stay that way: none may delete a
tree of files or follow links.

## Against a computer

`core/examples/probe.rs` is a client for the terminal.

The tests in `ios/mGliffUITests/SessionTests.swift` tap, drag, scroll, zoom and
type. They run when `TEST_RUNNER_MGLIFF_ADDRESS=user@host` is set and that
computer accepts the simulator's key, which a debug build leaves in
`Documents/key.pub`. A full-screen terminal that logs mouse and key input shows
what arrived.

A debug build also starts a session on its own. See `TestDrive.swift`:

```sh
xcrun devicectl device process launch --console --device ID -- \
  cl.villagranquiroz.mgliff -connect user@host -use extraScreen -trust YES -snapshot 5
```

It prints the frame rate, the decoding time and the longest gap once a second.

## Video performance

A computer may be slower than the device. `core/examples/replay.rs` takes the
server's place and plays recorded video at a steady rate, which measures the
device and the network alone. Pass a script that runs it with `-server`.

iPad (A16, iPadOS 27.3.1), both streams at 2360x1640 and 60 fps, 46 Mbit/s over
Wi-Fi, ten minutes on 2026-12-30:

| | |
| --- | --- |
| Frames drawn | 36,348, with 8 skipped |
| Average rate | 59.2 fps; the last minute 59.9 |
| Decoding | 13.6 ms |
| From sending a frame to its acknowledgement | 27 ms, median |
| Longest gap | 0.4 s |
