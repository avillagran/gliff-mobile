# Architecture

```
core/                 Rust: one GliffSession per connection
  ssh.rs              login, host keys, port 22 then 2222, key install
  session.rs          Gliff protocol v1, text clipboard
  keymap.rs           text and hardware keys to Linux key codes
  h264.rs             Annex B to length-prefixed NAL units
ios/mGliff/           Swift: SwiftUI, VideoToolbox, Metal
android/app/          Kotlin: Compose, MediaCodec, SurfaceView
```

The core uses `gliff-proto` and `gliff-transport` from a tagged Gliff release.
UniFFI generates the Swift and Kotlin sides of `core/src/lib.rs`; generated
code and libraries are not committed.

A session runs on a thread of its own and calls the app's `SessionListener`
from there, in order. The app answers with `frame_decoded` for every frame,
shown or not: the server paces itself by those.

## Video

Gliff sends H.264 without B-frames, with the parameter sets before every
keyframe. For full colour it splits the picture in two 4:2:0 streams.

- **iPad and iPhone.** Two VideoToolbox sessions decode side by side. A Metal
  shader is the inverse of Gliff's `split.comp`, followed by BT.709 limited
  range. It is compiled when the app starts, so building needs no Metal
  toolchain. If pictures come faster than they can be drawn, the newest wins.
- **Android.** One stream, decoded onto the surface with no copy.

After a decoding error nothing is decoded until the keyframe the app asks for.

## Size

The app sends the size it draws at in pixels. An extra screen becomes that
size; for a screen the computer already has, the server scales the video down
to it. Zooming in asks for a larger picture, up to the screen's own.

## Pointer

The computer's pointer is not part of the video. The app draws it where the
user last put it, with no round trip. Positions from the computer are used only
for an extra screen, where its own mouse may be the one moving. Hyprland sends
no picture for some pointers, and those are shown as an arrow.

## Text

The protocol carries key codes and an XKB keymap, not text. A character on a US
keyboard is sent as that key. Any other is put on one of 30 spare keys of the
keymap right before it is pressed. The spare codes are ones Omarchy binds no
shortcut to. While Shift is held for a character that needs none, it is lifted
for that stroke.

## Keys and trust

The app creates an Ed25519 key for the device. On iOS it is in the Keychain and
stays on the device; on Android it is encrypted with a key from the system's key
store and left out of backups. A computer's key is trusted per port once the
user confirms it, and forgotten when the computer's address changes.
