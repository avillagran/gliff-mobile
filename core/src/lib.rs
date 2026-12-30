//! The part of a Gliff client that iPhone, iPad and Android share: the SSH
//! login, the protocol, input and the text clipboard. Each app brings its own
//! interface and video decoder.

mod h264;
mod keymap;
mod keys;
mod session;
mod ssh;

use std::sync::Arc;

use gliff_proto::{Axis, ClientMsg};
use tokio::sync::mpsc::{unbounded_channel, UnboundedSender};

pub use h264::ParameterSets;
pub use keys::{generate_client_key, ClientKey, KeyError};
use session::Command;
pub use ssh::KnownHostKey;

uniffi::setup_scaffolding!();

/// The side of the computer's screens an extra screen goes on.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Side {
    Left,
    Right,
    Above,
    Below,
}

impl Side {
    fn word(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Right => "right",
            Self::Above => "above",
            Self::Below => "below",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SessionMode {
    /// See and drive a screen the computer has: the one in use, or `output`.
    Control { output: Option<String> },
    /// Become one more screen of the computer. Needs Hyprland there.
    ExtraScreen { side: Side },
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ConnectOptions {
    pub host: String,
    /// `None` tries 22, then gliff-osx's and gliff-win's 2222.
    pub port: Option<u16>,
    pub user: String,
    pub private_key: String,
    /// Used only if the key is refused.
    pub password: Option<String>,
    /// After a login by password, add this line to the machine's
    /// `authorized_keys`.
    pub install_public_key: Option<String>,
    pub known_host_keys: Vec<KnownHostKey>,
    pub mode: SessionMode,
    /// Take the second stream with the full colour resolution.
    pub full_color: bool,
    /// Deliver NAL units behind their length and the parameter sets apart, as
    /// VideoToolbox takes them, instead of an Annex B stream.
    pub length_prefixed: bool,
    /// The server to run there instead of `gliff-server`.
    pub server_command: Option<String>,
}

impl ConnectOptions {
    fn login(&self) -> ssh::Login {
        // An IPv6 address may come in brackets.
        let host = self.host.trim();
        let host = host
            .strip_prefix('[')
            .and_then(|h| h.strip_suffix(']'))
            .unwrap_or(host);
        ssh::Login {
            host: host.to_owned(),
            user: self.user.trim().to_owned(),
            private_key: self.private_key.clone(),
            password: self.password.clone(),
            known_host_keys: self.known_host_keys.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct StreamInfo {
    /// The video's size.
    pub width: u32,
    pub height: u32,
    /// Pointer positions are video pixels divided by this.
    pub scale: f64,
    /// The size to show it at: larger than the video while the link is slow.
    pub view_width: u32,
    pub view_height: u32,
    /// Frames come with the second stream.
    pub full_color: bool,
    pub fps_cap: u32,
    pub extra_screen: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct VideoPacket {
    /// To hand back to [`GliffSession::frame_decoded`].
    pub frame_id: u64,
    pub pts_us: u64,
    pub keyframe: bool,
    pub main: Vec<u8>,
    pub main_sets: Option<ParameterSets>,
    pub aux: Option<Vec<u8>>,
    pub aux_sets: Option<ParameterSets>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CursorImage {
    pub width: u32,
    pub height: u32,
    pub hot_x: i32,
    pub hot_y: i32,
    /// Premultiplied, four bytes per pixel.
    pub bgra: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct StreamStats {
    pub fps: f64,
    pub mbit: f64,
}

/// Why a session ended.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum EndReason {
    /// The app closed it.
    Closed,
    /// Someone at the computer ended it.
    EndedByHost,
    Unreachable {
        message: String,
    },
    /// Nobody on this device has confirmed this key yet. Connecting again
    /// with it among the known keys trusts it.
    HostKeyUnknown {
        port: u16,
        key: String,
        fingerprint: String,
    },
    /// The key is not the one this device trusted.
    HostKeyChanged {
        port: u16,
        key: String,
        fingerprint: String,
    },
    LoginRefused {
        password_allowed: bool,
    },
    /// The machine has no `gliff-server`.
    ServerMissing,
    /// It can show its screens, not add one.
    ExtraScreenUnsupported,
    Incompatible {
        message: String,
    },
    Failed {
        message: String,
    },
}

/// What a session tells the app. Every call comes from the session's own
/// thread, in order; one that takes long holds the video up.
#[uniffi::export(with_foreign)]
pub trait SessionListener: Send + Sync {
    /// The machine at this port let us in.
    fn on_logged_in(&self, port: u16);
    /// The video that follows has this shape. Comes again when it changes.
    fn on_stream(&self, info: StreamInfo);
    fn on_video(&self, packet: VideoPacket);
    /// The pointer's shape changed. `None` is one that has no picture, to be
    /// shown as an ordinary arrow.
    fn on_cursor(&self, image: Option<CursorImage>);
    /// Something at the computer moved the pointer on an extra screen.
    fn on_cursor_moved(&self, x: f64, y: f64, visible: bool);
    /// Text was copied on the computer.
    fn on_clipboard_text(&self, text: String);
    fn on_stats(&self, stats: StreamStats);
    /// The last call.
    fn on_ended(&self, reason: EndReason);
}

/// A running session. Dropping it closes it.
#[derive(uniffi::Object)]
pub struct GliffSession {
    commands: UnboundedSender<Command>,
}

impl GliffSession {
    fn send(&self, msg: ClientMsg) {
        let _ = self.commands.send(Command::Send(msg));
    }
}

#[uniffi::export]
impl GliffSession {
    /// Start connecting. Everything after this reaches `listener`.
    #[uniffi::constructor]
    pub fn connect(options: ConnectOptions, listener: Arc<dyn SessionListener>) -> Arc<Self> {
        let (commands, queue) = unbounded_channel();
        std::thread::Builder::new()
            .name("gliff-session".into())
            .spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build();
                let end = match runtime {
                    Ok(rt) => rt.block_on(session::run(options, listener.clone(), queue)),
                    Err(e) => EndReason::Failed {
                        message: e.to_string(),
                    },
                };
                listener.on_ended(end);
            })
            .expect("spawn the session thread");
        Arc::new(Self { commands })
    }

    pub fn disconnect(&self) {
        let _ = self.commands.send(Command::Close);
    }

    /// The app is done with this frame. The server paces itself by these.
    pub fn frame_decoded(&self, frame_id: u64) {
        self.send(session::frame_ack(frame_id));
    }

    /// The decoder lost its place.
    pub fn request_keyframe(&self) {
        self.send(ClientMsg::RequestKeyframe);
    }

    /// The size to draw at, in pixels, and pixels per point.
    pub fn resize(&self, width: u32, height: u32, scale: f32) {
        self.send(ClientMsg::Resize {
            width: width & !1,
            height: height & !1,
            scale,
        });
    }

    /// In the computer's coordinates: see [`StreamInfo::scale`].
    pub fn pointer_moved(&self, x: f64, y: f64) {
        self.send(ClientMsg::PointerMotion { x, y });
    }

    /// `button` is a Linux code: 272 left, 273 right, 274 middle.
    pub fn pointer_button(&self, button: u32, pressed: bool) {
        self.send(ClientMsg::PointerButton { button, pressed });
    }

    /// Scroll by this many points.
    pub fn scroll(&self, dx: f64, dy: f64) {
        if dx != 0.0 {
            self.send(session::scroll(Axis::Horizontal, dx, false));
        }
        if dy != 0.0 {
            self.send(session::scroll(Axis::Vertical, dy, false));
        }
    }

    pub fn scroll_ended(&self) {
        self.send(session::scroll(Axis::Horizontal, 0.0, true));
        self.send(session::scroll(Axis::Vertical, 0.0, true));
    }

    /// `keycode` is a Linux key code; see [`hid_key_code`].
    pub fn key(&self, keycode: u32, pressed: bool) {
        self.send(ClientMsg::Key { keycode, pressed });
    }

    /// Type text, whatever its alphabet.
    pub fn type_text(&self, text: String) {
        let _ = self.commands.send(Command::Text(text));
    }

    /// Put text on the computer's clipboard.
    pub fn set_clipboard_text(&self, text: String) {
        let _ = self.commands.send(Command::Offer(text));
    }
}

/// The Linux key code for a USB HID usage, as `UIKey` reports it.
#[uniffi::export]
pub fn hid_key_code(usage: u32) -> Option<u32> {
    keymap::hid_to_evdev(usage)
}

/// A key of a US keyboard, and whether Shift is held with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct UsKey {
    pub keycode: u32,
    pub shift: bool,
}

/// The key a US keyboard types `text` with, if that is a single key. The
/// computer reads key codes as a US keyboard's, so a hardware key that means
/// something else has to be sent as text.
#[uniffi::export]
pub fn us_key(text: String) -> Option<UsKey> {
    let mut chars = text.chars();
    let (Some(c), None) = (chars.next(), chars.next()) else {
        return None;
    };
    keymap::us_stroke(c).map(|s| UsKey {
        keycode: s.keycode,
        shift: s.shift,
    })
}
