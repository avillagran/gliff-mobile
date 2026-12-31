# mGliff

Use your computer from an iPad, an iPhone or an Android device, or use the
device as one more screen of the computer. mGliff is a mobile client for
[Gliff](https://github.com/omacom/gliff): it logs in over SSH and shows the
computer's screen as hardware-decoded video. It is a separate project from Gliff
itself.

| | Control a computer | Be an extra screen |
| --- | --- | --- |
| Omarchy | yes | yes |
| macOS ([gliff-osx](https://github.com/avillagran/gliff-osx)) | yes | no |
| Windows ([gliff-win](https://github.com/avillagran/gliff-win)) | yes | no |

The iPad app has been used on a real iPad, with a computer that runs Omarchy.
The Android app builds and passes its unit tests, and has yet to run on a
device.

## Using it

Add a computer as `user@address`, the same as in Gliff, and pick **Control** or
**Extra screen**. The first time, the app shows the computer's key to confirm
and asks for the password once, to add a key of its own. The password is not
saved. Port 22 is tried first, then 2222, where the Mac and Windows servers
listen.

| Gesture | Does |
| --- | --- |
| Tap | Click |
| Hold, then drag | Drag with the button down |
| Tap with two fingers, or three | Right click, or middle click |
| Drag with one finger | Scroll |
| Pinch, then drag with two fingers | Zoom, and move around |
| Trackpad, mouse, Pencil or stylus | What they do on a computer |

The tab at the top opens the keyboard, the clipboard and the statistics. With a
hardware keyboard, the left Option or Alt key is the computer's Alt and the
right one types the characters it types on the device.

## Known limits

- Characters a US keyboard lacks, such as ñ, only reach Omarchy. The Mac and
  Windows servers read keys as a US keyboard's.
- Android shows video with reduced colour detail (4:2:0). The iPad app has
  full detail.
- Only text goes through the clipboard, and there is no sound.
- iOS stops the app in the background. The session comes back with it.

## Building

`core/` is Rust and shared by both apps: SSH, the protocol, input and the
clipboard. Each app has its interface and video decoder. See
[docs/architecture.md](docs/architecture.md).

```sh
cargo test                       # the core
scripts/build-ios-core.sh        # on a Mac, then open ios/mGliff.xcodeproj
scripts/build-android-core.sh    # with ANDROID_NDK_HOME, then build android/
```

Both scripts need the Rust targets they name (`rustup target add …`). Run them
again after a change under `core/`.

To run the app on your own iPad or iPhone, put your Apple team in
`ios/Local.xcconfig`, which git ignores, and change the bundle identifier in
Xcode, since each one belongs to a single team.

```
DEVELOPMENT_TEAM = ABCDE12345
```

[docs/testing.md](docs/testing.md) covers testing on devices.

## License

MIT
