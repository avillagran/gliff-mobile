//! One session with a gliff server: the handshake, video, input and the text
//! clipboard. The app decodes and draws; everything else happens here.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use gliff_proto::clipboard::{is_text_mime, CHUNK, TEXT_MIMES, WINDOW};
use gliff_proto::{
    features, is_incompatible, version_mismatch, Axis, ChromaMode, ClientCaps, ClientMsg,
    ClipboardItem, ClipboardMsg, Codec, ServerMsg, ERROR_ENDED_BY_HOST, PROTOCOL_VERSION,
};
use gliff_transport::{Error as WireError, Framed};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver, UnboundedSender};

use crate::h264::length_prefixed;
use crate::keymap::{TextKeys, KEY_LEFTSHIFT, KEY_RIGHTSHIFT};
use crate::ssh::{gliff_answers, Machine, Remote, GLIFF_PORT, SSH_PORT};
use crate::{
    ConnectOptions, CursorImage, EndReason, SessionListener, SessionMode, StreamInfo, StreamStats,
    VideoPacket,
};

/// The largest text taken from or given to the other clipboard.
const MAX_TEXT: usize = 4 * 1024 * 1024;
/// The largest side the picture may have, a limit of the gliff servers too.
const MAX_SIDE: u32 = 4096;
const MAX_CURSOR_SIDE: u32 = 1024;
/// The exit status of a shell that cannot find the command.
const COMMAND_NOT_FOUND: u32 = 127;
/// The exit status of a server that does not know an option.
const BAD_USAGE: u32 = 2;

/// What the app asks of a running session.
#[derive(Debug, Clone, PartialEq)]
pub enum Command {
    Send(ClientMsg),
    Text(String),
    /// Put this on the other machine's clipboard.
    Offer(String),
    Close,
}

type Out = UnboundedSender<(ClientMsg, Bytes)>;

/// Connect and run until the session ends, for whatever reason.
pub async fn run(
    options: ConnectOptions,
    listener: Arc<dyn SessionListener>,
    mut commands: UnboundedReceiver<Command>,
) -> EndReason {
    let port = options.port.unwrap_or(SSH_PORT);
    let first = on_port(&options, port, &listener, &mut commands).await;
    if options.port.is_some() || !worth_the_gliff_port(&first) {
        return first;
    }
    if !gliff_answers(&options.login().host, GLIFF_PORT).await {
        return first;
    }
    on_port(&options, GLIFF_PORT, &listener, &mut commands).await
}

/// Whether a Mac or Windows machine that runs gliff's own SSH server would
/// have ended the attempt on port 22 like this. A key that is not trusted is
/// not such a case: that question comes first.
fn worth_the_gliff_port(end: &EndReason) -> bool {
    matches!(
        end,
        EndReason::Unreachable { .. } | EndReason::LoginRefused { .. } | EndReason::ServerMissing
    )
}

async fn on_port(
    options: &ConnectOptions,
    port: u16,
    listener: &Arc<dyn SessionListener>,
    commands: &mut UnboundedReceiver<Command>,
) -> EndReason {
    let work = async {
        let login = options.login();
        let machine = Machine::log_in(&login, port).await?;
        if let (Some(_), Some(key), false) = (
            &login.password,
            &options.install_public_key,
            machine.gliff_app,
        ) {
            if let Err(e) = machine.install_key(key).await {
                // The password works; it is only asked for again next time.
                tracing::warn!(?e, "could not install the key");
            }
        }
        listener.on_logged_in(port);
        Ok::<_, EndReason>(machine)
    };
    let machine = tokio::select! {
        machine = work => match machine {
            Ok(machine) => machine,
            Err(end) => return end,
        },
        () = closed(commands) => return EndReason::Closed,
    };
    let mut end = EndReason::Closed;
    for command in server_commands(options) {
        let remote = match machine.exec(&command).await {
            Ok(remote) => remote,
            Err(e) => {
                end = e;
                break;
            }
        };
        let (reason, unknown_option) =
            converse(options, &machine, remote, listener, commands).await;
        end = reason;
        if !unknown_option {
            break;
        }
    }
    machine.disconnect().await;
    end
}

/// Resolves when the app closes the session. Input for a session that is not
/// up yet has nowhere to go.
async fn closed(commands: &mut UnboundedReceiver<Command>) {
    while !matches!(commands.recv().await, None | Some(Command::Close)) {}
}

/// The command lines to try, best first. A server too old for an option says
/// so and exits.
fn server_commands(options: &ConnectOptions) -> Vec<String> {
    let server = options
        .server_command
        .as_deref()
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .unwrap_or("gliff-server");
    let mut base = format!("{server} --stdio");
    if !options.full_color {
        base += " --low-bandwidth";
    }
    match &options.mode {
        SessionMode::Control { output: None } => vec![base],
        SessionMode::Control {
            output: Some(output),
        } => {
            let quoted = output.replace('\'', r"'\''");
            vec![format!("{base} --output '{quoted}'")]
        }
        SessionMode::ExtraScreen { side } => vec![
            format!("{base} --headless --position {}", side.word()),
            format!("{base} --headless"),
        ],
    }
}

/// Run the protocol over `remote`. The flag says the server refused the
/// command line, so another one may work.
async fn converse(
    options: &ConnectOptions,
    machine: &Machine,
    mut remote: Remote,
    listener: &Arc<dyn SessionListener>,
    commands: &mut UnboundedReceiver<Command>,
) -> (EndReason, bool) {
    let mut greeted = false;
    let result = {
        let reader = Framed::new(&mut remote.reader);
        let writer = std::mem::replace(&mut remote.writer, Box::new(tokio::io::sink()));
        let mut session = Session::new(options, listener.clone(), machine.gliff_app);
        let result = session.run(reader, writer, commands).await;
        greeted |= session.greeted;
        result
    };
    let end = match result {
        Ok(end) => return (end, false),
        Err(e) => e,
    };
    let (status, stderr) = remote.outcome().await;
    if greeted {
        return (EndReason::Failed { message: end }, false);
    }
    match status {
        Some(COMMAND_NOT_FOUND) => (EndReason::ServerMissing, false),
        Some(BAD_USAGE) => (EndReason::Failed { message: stderr }, true),
        _ if !stderr.is_empty() => (EndReason::Failed { message: stderr }, false),
        _ => (EndReason::Failed { message: end }, false),
    }
}

/// Hyprland sends some pointers fully transparent, or all one colour
/// (gliff's `hardware-quirks.md`).
fn has_visible_shape(bgra: &[u8]) -> bool {
    let (pixels, _) = bgra.as_chunks::<4>();
    pixels.iter().any(|p| p[3] != 0) && pixels.iter().any(|p| *p != pixels[0])
}

/// Text the other side asked for, on its way.
struct Outgoing {
    text: Bytes,
    sent: usize,
    acked: u64,
}

struct Incoming {
    id: u32,
    text: Vec<u8>,
}

struct Session {
    listener: Arc<dyn SessionListener>,
    caps: ClientCaps,
    extra_screen: bool,
    gliff_app: bool,
    length_prefixed: bool,
    greeted: bool,
    headless: bool,
    /// Pixels of the video per unit of the computer's coordinates.
    scale: f64,
    keys: TextKeys,
    /// The Shift keys the app holds down.
    shifts: Vec<u32>,
    /// What this side offers, and the serial it went out with.
    offered: Option<(u32, Bytes)>,
    next_serial: u32,
    seen_server: Option<u32>,
    outgoing: HashMap<u32, Outgoing>,
    incoming: Option<Incoming>,
    next_request: u32,
    frames: u32,
    bytes: u64,
    since: Instant,
}

impl Session {
    fn new(options: &ConnectOptions, listener: Arc<dyn SessionListener>, gliff_app: bool) -> Self {
        let chroma = if options.full_color {
            vec![ChromaMode::Dual420, ChromaMode::Single420]
        } else {
            vec![ChromaMode::Single420]
        };
        Self {
            listener,
            caps: ClientCaps {
                codecs: vec![Codec::H264],
                max_width: MAX_SIDE,
                max_height: MAX_SIDE,
                chroma,
                features: features(),
            },
            extra_screen: matches!(options.mode, SessionMode::ExtraScreen { .. }),
            gliff_app,
            length_prefixed: options.length_prefixed,
            greeted: false,
            headless: false,
            scale: 1.0,
            keys: TextKeys::default(),
            shifts: Vec::new(),
            offered: None,
            next_serial: 1,
            seen_server: None,
            outgoing: HashMap::new(),
            incoming: None,
            next_request: 1,
            frames: 0,
            bytes: 0,
            since: Instant::now(),
        }
    }

    /// `Err` holds what went wrong on the wire.
    async fn run<R, W>(
        &mut self,
        mut reader: Framed<R>,
        writer: W,
        commands: &mut UnboundedReceiver<Command>,
    ) -> Result<EndReason, String>
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        // Writes have a task of their own, so reading video never waits for
        // one and the two ends cannot block each other.
        let (out, mut queue) = unbounded_channel::<(ClientMsg, Bytes)>();
        let mut writes = tokio::spawn(async move {
            let mut writer = Framed::new(writer);
            while let Some((msg, payload)) = queue.recv().await {
                let bye = msg == ClientMsg::Bye;
                writer.write_msg_with_payloads(&msg, &[&payload]).await?;
                if bye {
                    break;
                }
            }
            Ok::<_, WireError>(())
        });
        let send = |msg| {
            let _ = out.send((msg, Bytes::new()));
        };
        send(ClientMsg::Hello {
            version: PROTOCOL_VERSION,
            keymap: self.keys.xkb(),
            caps: self.caps.clone(),
        });
        let mut writing = true;
        loop {
            let msg = tokio::select! {
                msg = reader.read_msg::<ServerMsg>() => msg.map_err(|e| e.to_string())?,
                command = commands.recv() => {
                    match command {
                        None | Some(Command::Close) => {
                            send(ClientMsg::Bye);
                            // Give the goodbye a moment to leave, so the
                            // server takes an extra screen away at once.
                            let _ = tokio::time::timeout(Duration::from_millis(300), &mut writes).await;
                            return Ok(EndReason::Closed);
                        }
                        // Input before the server is ready would be lost.
                        Some(command) if self.greeted => self.command(command, &out),
                        Some(_) => {}
                    }
                    continue;
                }
                // What the server sent before it closed is still to be read,
                // and tells why.
                _ = &mut writes, if writing => {
                    writing = false;
                    continue;
                }
            };
            if let Some(end) = self.on_message(msg, &mut reader, &out).await? {
                return Ok(end);
            }
        }
    }

    fn command(&mut self, command: Command, out: &Out) {
        let send = |msg| {
            let _ = out.send((msg, Bytes::new()));
        };
        match command {
            Command::Send(msg) => {
                if let ClientMsg::Key {
                    keycode: keycode @ (KEY_LEFTSHIFT | KEY_RIGHTSHIFT),
                    pressed,
                } = msg
                {
                    self.shifts.retain(|&held| held != keycode);
                    if pressed {
                        self.shifts.push(keycode);
                    }
                }
                send(msg);
            }
            Command::Text(text) => {
                for c in text.chars() {
                    self.type_char(c, &send);
                }
            }
            Command::Offer(text) => {
                if text.len() > MAX_TEXT {
                    return;
                }
                let serial = self.next_serial;
                self.next_serial = self.next_serial.wrapping_add(1);
                self.offered = Some((serial, text.into()));
                self.outgoing.clear();
                send(ClientMsg::from(ClipboardMsg::Offer {
                    serial,
                    seen_server: self.seen_server,
                    mime_types: TEXT_MIMES.iter().map(|m| m.to_string()).collect(),
                    files: Vec::new(),
                }));
            }
            Command::Close => {}
        }
    }

    fn type_char(&mut self, c: char, send: &impl Fn(ClientMsg)) {
        let Some((stroke, new_keymap)) = self.keys.stroke(c) else {
            return;
        };
        if new_keymap {
            if self.gliff_app {
                // It reads the codes as a US keyboard, so there is no key
                // for this one.
                return;
            }
            send(ClientMsg::Keymap {
                keymap: self.keys.xkb(),
            });
        }
        let key = |keycode, pressed| send(ClientMsg::Key { keycode, pressed });
        // The app may hold Shift for a character that is typed without it
        // here: "/" is Shift and 7 on a Spanish keyboard.
        let (add, lift): (&[u32], &[u32]) = match (stroke.shift, self.shifts.is_empty()) {
            (true, true) => (&[KEY_LEFTSHIFT], &[]),
            (false, false) => (&[], &self.shifts),
            _ => (&[], &[]),
        };
        add.iter().for_each(|&k| key(k, true));
        lift.iter().for_each(|&k| key(k, false));
        key(stroke.keycode, true);
        key(stroke.keycode, false);
        add.iter().for_each(|&k| key(k, false));
        lift.iter().for_each(|&k| key(k, true));
    }

    async fn on_message<R: AsyncRead + Unpin>(
        &mut self,
        msg: ServerMsg,
        reader: &mut Framed<R>,
        out: &Out,
    ) -> Result<Option<EndReason>, String> {
        let wire = |e: WireError| e.to_string();
        let send = |msg| {
            let _ = out.send((msg, Bytes::new()));
        };
        match msg {
            ServerMsg::HelloAck {
                version, session, ..
            } => {
                if version != PROTOCOL_VERSION {
                    return Ok(Some(EndReason::Incompatible {
                        message: version_mismatch(PROTOCOL_VERSION, version).into(),
                    }));
                }
                if self.extra_screen && !session.headless {
                    send(ClientMsg::Bye);
                    return Ok(Some(EndReason::ExtraScreenUnsupported));
                }
                self.headless = session.headless;
                self.greeted = true;
            }
            ServerMsg::Ping { t } => send(ClientMsg::Pong { t }),
            ServerMsg::StreamConfig {
                codec,
                chroma,
                width,
                height,
                scale_milli,
                view_width,
                view_height,
                fps_cap,
                ..
            } => {
                let sides = [width, height, view_width, view_height];
                if codec != Codec::H264
                    || !self.caps.chroma.contains(&chroma)
                    || sides.iter().any(|&s| s == 0 || s > MAX_SIDE)
                {
                    return Err(format!(
                        "unexpected video: {codec:?} {chroma:?} {width}x{height}"
                    ));
                }
                self.scale = f64::from(scale_milli.max(1)) / 1000.0;
                self.listener.on_stream(StreamInfo {
                    width,
                    height,
                    scale: self.scale,
                    view_width,
                    view_height,
                    full_color: chroma == ChromaMode::Dual420,
                    fps_cap,
                    extra_screen: self.headless,
                });
            }
            ServerMsg::VideoFrame {
                frame_id,
                keyframe,
                data_len,
                aux_len,
                pts_us,
                ..
            } => {
                let main = reader.read_payload(data_len).await.map_err(wire)?;
                let aux = if aux_len > 0 {
                    Some(reader.read_payload(aux_len).await.map_err(wire)?)
                } else {
                    None
                };
                self.count(data_len as usize + aux_len as usize);
                self.listener.on_video(self.packet(
                    frame_id,
                    pts_us,
                    keyframe,
                    &main,
                    aux.as_deref(),
                ));
            }
            ServerMsg::CursorShape {
                width,
                height,
                hot_x,
                hot_y,
                argb_len,
                ..
            } => {
                let argb = reader.read_payload(argb_len).await.map_err(wire)?;
                let pixels = u64::from(width) * u64::from(height) * 4;
                if width <= MAX_CURSOR_SIDE
                    && height <= MAX_CURSOR_SIDE
                    && pixels == argb.len() as u64
                {
                    let image = CursorImage {
                        width,
                        height,
                        hot_x,
                        hot_y,
                        bgra: argb.to_vec(),
                    };
                    self.listener
                        .on_cursor(has_visible_shape(&image.bgra).then_some(image));
                }
            }
            // Positions are in pixels of the screen itself. The scale the video
            // came with converts those only while the video has the screen's
            // own size, which an extra screen's always has. For the rest the
            // app knows best: it is what moves the pointer.
            ServerMsg::CursorPos { x, y, visible, .. } if self.headless => {
                self.listener
                    .on_cursor_moved(x / self.scale, y / self.scale, visible);
            }
            ServerMsg::CursorPos { .. } => {}
            ServerMsg::Pong { .. } => {}
            ServerMsg::Error { code, message, .. } => {
                return Ok(Some(if is_incompatible(code) {
                    EndReason::Incompatible { message }
                } else if code == ERROR_ENDED_BY_HOST {
                    EndReason::EndedByHost
                } else {
                    EndReason::Failed { message }
                }));
            }
            other => {
                if let Ok(msg) = other.into_clipboard() {
                    let payload = match &msg {
                        ClipboardMsg::Data { data_len, .. } => {
                            reader.read_payload(*data_len).await.map_err(wire)?
                        }
                        _ => Bytes::new(),
                    };
                    self.on_clipboard(msg, payload, out);
                }
            }
        }
        Ok(None)
    }

    fn packet(
        &self,
        frame_id: u64,
        pts_us: u64,
        keyframe: bool,
        main: &[u8],
        aux: Option<&[u8]>,
    ) -> VideoPacket {
        let convert = |stream: &[u8]| {
            if self.length_prefixed {
                length_prefixed(stream)
            } else {
                (stream.to_vec(), None)
            }
        };
        let (main, main_sets) = convert(main);
        let (aux, aux_sets) = match aux.map(convert) {
            Some((data, sets)) => (Some(data), sets),
            None => (None, None),
        };
        VideoPacket {
            frame_id,
            pts_us,
            keyframe,
            main,
            main_sets,
            aux,
            aux_sets,
        }
    }

    fn count(&mut self, bytes: usize) {
        self.frames += 1;
        self.bytes += bytes as u64;
        let secs = self.since.elapsed().as_secs_f64();
        if secs >= 1.0 {
            self.listener.on_stats(StreamStats {
                fps: f64::from(self.frames) / secs,
                mbit: self.bytes as f64 * 8.0 / 1e6 / secs,
            });
            (self.frames, self.bytes, self.since) = (0, 0, Instant::now());
        }
    }

    fn on_clipboard(&mut self, msg: ClipboardMsg, payload: Bytes, out: &Out) {
        let reply = |msg: ClipboardMsg, payload| {
            let _ = out.send((ClientMsg::from(msg), payload));
        };
        match msg {
            ClipboardMsg::Offer {
                serial, mime_types, ..
            } => {
                self.seen_server = Some(serial);
                if let Some(old) = self.incoming.take() {
                    reply(ClipboardMsg::Abort { id: old.id }, Bytes::new());
                }
                let Some(mime) = mime_types.into_iter().find(|m| is_text_mime(m)) else {
                    return;
                };
                let id = self.next_request;
                self.next_request = self.next_request.wrapping_add(1);
                self.incoming = Some(Incoming {
                    id,
                    text: Vec::new(),
                });
                let item = ClipboardItem::Mime(mime);
                reply(ClipboardMsg::Request { id, serial, item }, Bytes::new());
            }
            ClipboardMsg::Data {
                id, offset, done, ..
            } => {
                let Some(mut incoming) = self.incoming.take_if(|i| i.id == id) else {
                    return;
                };
                if offset != incoming.text.len() as u64
                    || incoming.text.len() + payload.len() > MAX_TEXT
                {
                    return reply(ClipboardMsg::Abort { id }, Bytes::new());
                }
                incoming.text.extend_from_slice(&payload);
                let received = incoming.text.len() as u64;
                reply(ClipboardMsg::Ack { id, received }, Bytes::new());
                if done {
                    let text = String::from_utf8_lossy(&incoming.text).into_owned();
                    self.listener.on_clipboard_text(text);
                } else {
                    self.incoming = Some(incoming);
                }
            }
            ClipboardMsg::Request { id, serial, item } => {
                let text = match (&self.offered, &item) {
                    (Some((ours, text)), ClipboardItem::Mime(m))
                        if *ours == serial && is_text_mime(m) =>
                    {
                        text.clone()
                    }
                    _ => return reply(ClipboardMsg::Abort { id }, Bytes::new()),
                };
                let mut transfer = Outgoing {
                    text,
                    sent: 0,
                    acked: 0,
                };
                if !feed(id, &mut transfer, true, &reply) {
                    self.outgoing.insert(id, transfer);
                }
            }
            ClipboardMsg::Ack { id, received } => {
                if let Some(transfer) = self.outgoing.get_mut(&id) {
                    transfer.acked = transfer.acked.max(received);
                    if feed(id, transfer, false, &reply) {
                        self.outgoing.remove(&id);
                    }
                }
            }
            ClipboardMsg::Abort { id } => {
                self.outgoing.remove(&id);
                self.incoming.take_if(|i| i.id == id);
            }
        }
    }
}

/// Send what the window allows. True once the last chunk has gone out.
fn feed(
    id: u32,
    transfer: &mut Outgoing,
    first: bool,
    reply: &impl Fn(ClipboardMsg, Bytes),
) -> bool {
    let window = WINDOW as usize * CHUNK;
    let mut send_empty = first && transfer.text.is_empty();
    while send_empty
        || (transfer.sent < transfer.text.len()
            && transfer.sent.saturating_sub(transfer.acked as usize) < window)
    {
        send_empty = false;
        let end = (transfer.sent + CHUNK).min(transfer.text.len());
        let chunk = transfer.text.slice(transfer.sent..end);
        let msg = ClipboardMsg::Data {
            id,
            offset: transfer.sent as u64,
            data_len: chunk.len() as u32,
            done: end == transfer.text.len(),
        };
        transfer.sent = end;
        reply(msg, chunk);
    }
    transfer.sent == transfer.text.len()
}

pub fn frame_ack(frame_id: u64) -> ClientMsg {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    ClientMsg::FrameAck {
        frame_id,
        decoded_at_ms: now.as_millis() as u64,
    }
}

pub fn scroll(axis: Axis, value: f64, stop: bool) -> ClientMsg {
    ClientMsg::PointerAxis {
        axis,
        value,
        discrete: None,
        stop,
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use gliff_proto::{OutputInfo, SessionInfo, VideoPipeline};
    use tokio::io::DuplexStream;

    use super::*;
    use crate::Side;

    #[derive(Default)]
    struct Heard {
        streams: Mutex<Vec<StreamInfo>>,
        video: Mutex<Vec<VideoPacket>>,
        text: Mutex<Vec<String>>,
    }

    impl SessionListener for Heard {
        fn on_logged_in(&self, _: u16) {}
        fn on_stream(&self, info: StreamInfo) {
            self.streams.lock().unwrap().push(info);
        }
        fn on_video(&self, packet: VideoPacket) {
            self.video.lock().unwrap().push(packet);
        }
        fn on_cursor(&self, _: Option<CursorImage>) {}
        fn on_cursor_moved(&self, _: f64, _: f64, _: bool) {}
        fn on_clipboard_text(&self, text: String) {
            self.text.lock().unwrap().push(text);
        }
        fn on_stats(&self, _: StreamStats) {}
        fn on_ended(&self, _: EndReason) {}
    }

    fn options(mode: SessionMode) -> ConnectOptions {
        ConnectOptions {
            host: "box".into(),
            port: None,
            user: "me".into(),
            private_key: String::new(),
            password: None,
            install_public_key: None,
            known_host_keys: Vec::new(),
            mode,
            full_color: true,
            length_prefixed: true,
            server_command: None,
        }
    }

    const CONTROL: SessionMode = SessionMode::Control { output: None };

    struct Server {
        wire: Framed<DuplexStream>,
        commands: UnboundedSender<Command>,
        heard: Arc<Heard>,
        client: tokio::task::JoinHandle<Result<EndReason, String>>,
    }

    impl Server {
        fn start(mode: SessionMode, gliff_app: bool) -> Self {
            let (near, far) = tokio::io::duplex(8 * 1024 * 1024);
            let (commands, mut queue) = unbounded_channel();
            let heard = Arc::new(Heard::default());
            let listener = heard.clone();
            let client = tokio::spawn(async move {
                let mut session = Session::new(&options(mode), listener, gliff_app);
                let (reader, writer) = tokio::io::split(near);
                session.run(Framed::new(reader), writer, &mut queue).await
            });
            Self {
                wire: Framed::new(far),
                commands,
                heard,
                client,
            }
        }

        async fn next(&mut self) -> ClientMsg {
            tokio::time::timeout(Duration::from_secs(5), self.wire.read_msg())
                .await
                .expect("the client said nothing")
                .unwrap()
        }

        async fn greet(&mut self, headless: bool) {
            assert!(matches!(self.next().await, ClientMsg::Hello { .. }));
            let output = "DP-1".to_owned();
            self.wire
                .write_msg(&ServerMsg::HelloAck {
                    version: PROTOCOL_VERSION,
                    session: SessionInfo {
                        headless,
                        output: output.clone(),
                    },
                    outputs: vec![OutputInfo {
                        name: output,
                        width: 64,
                        height: 64,
                        scale_milli: 1000,
                    }],
                    features: Vec::new(),
                })
                .await
                .unwrap();
            // Its answer shows the greeting has been read.
            self.wire
                .write_msg(&ServerMsg::Ping { t: 7 })
                .await
                .unwrap();
            if !self.client.is_finished() {
                let next = self.next().await;
                assert!(matches!(next, ClientMsg::Pong { t: 7 } | ClientMsg::Bye));
            }
        }
    }

    fn stream(chroma: ChromaMode, width: u32) -> ServerMsg {
        ServerMsg::StreamConfig {
            codec: Codec::H264,
            chroma,
            pipeline: Some(VideoPipeline::Gpu),
            width,
            height: 64,
            scale_milli: 1500,
            extradata: Vec::new(),
            aux_extradata: None,
            view_width: 128,
            view_height: 128,
            fps_cap: 60,
        }
    }

    #[tokio::test]
    async fn video_reaches_the_app_and_a_goodbye_the_server() {
        let mut server = Server::start(CONTROL, false);
        server.greet(false).await;
        let config = stream(ChromaMode::Dual420, 64);
        server.wire.write_msg(&config).await.unwrap();
        let main = [0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 1, 0x65, 3];
        let aux = [0, 0, 1, 0x41, 4];
        let frame = ServerMsg::VideoFrame {
            frame_id: 9,
            pts_us: 1,
            keyframe: true,
            damage: Vec::new(),
            data_len: main.len() as u32,
            aux_len: aux.len() as u32,
        };
        server
            .wire
            .write_msg_with_payloads(&frame, &[&main, &aux])
            .await
            .unwrap();
        server
            .wire
            .write_msg(&ServerMsg::Ping { t: 1 })
            .await
            .unwrap();
        assert_eq!(server.next().await, ClientMsg::Pong { t: 1 });
        let info = server.heard.streams.lock().unwrap()[0].clone();
        assert!(info.full_color && !info.extra_screen);
        assert_eq!((info.scale, info.view_width), (1.5, 128));
        let packet = server.heard.video.lock().unwrap()[0].clone();
        assert_eq!(packet.main, [0, 0, 0, 2, 0x65, 3]);
        assert_eq!(packet.main_sets.unwrap().pps, [0x68, 2]);
        assert_eq!(packet.aux.unwrap(), [0, 0, 0, 2, 0x41, 4]);
        server.commands.send(Command::Close).unwrap();
        assert_eq!(server.next().await, ClientMsg::Bye);
        assert_eq!(server.client.await.unwrap(), Ok(EndReason::Closed));
    }

    #[tokio::test]
    async fn a_server_that_only_mirrors_is_no_extra_screen() {
        let mode = SessionMode::ExtraScreen { side: Side::Right };
        let mut server = Server::start(mode, false);
        server.greet(false).await;
        assert_eq!(
            server.client.await.unwrap(),
            Ok(EndReason::ExtraScreenUnsupported)
        );
    }

    #[tokio::test]
    async fn video_this_app_did_not_ask_for_is_refused() {
        let mut server = Server::start(CONTROL, false);
        server.greet(false).await;
        let config = stream(ChromaMode::Single420, MAX_SIDE + 2);
        server.wire.write_msg(&config).await.unwrap();
        assert!(server.client.await.unwrap().is_err());
    }

    #[tokio::test]
    async fn the_server_says_why_it_ended() {
        for (code, end) in [
            (ERROR_ENDED_BY_HOST, EndReason::EndedByHost),
            (
                2,
                EndReason::Incompatible {
                    message: "m".into(),
                },
            ),
            (
                300,
                EndReason::Failed {
                    message: "m".into(),
                },
            ),
        ] {
            let mut server = Server::start(CONTROL, false);
            server.greet(false).await;
            let error = ServerMsg::error(code, "m");
            server.wire.write_msg(&error).await.unwrap();
            assert_eq!(server.client.await.unwrap(), Ok(end));
        }
    }

    #[test]
    fn only_a_pointer_with_a_shape_is_shown() {
        let arrow = [[0, 0, 0, 0], [0, 0, 0, 255]].concat();
        assert!(has_visible_shape(&arrow));
        for blank in [&[][..], &[0; 8], &[0, 0, 0, 255, 0, 0, 0, 255]] {
            assert!(!has_visible_shape(blank));
        }
    }

    #[tokio::test]
    async fn a_held_shift_does_not_change_what_is_typed() {
        let mut server = Server::start(CONTROL, false);
        server.greet(false).await;
        let shift = |pressed| ClientMsg::Key {
            keycode: KEY_RIGHTSHIFT,
            pressed,
        };
        server.commands.send(Command::Send(shift(true))).unwrap();
        server.commands.send(Command::Text("/?".into())).unwrap();
        server.commands.send(Command::Send(shift(false))).unwrap();
        let mut keys = Vec::new();
        for _ in 0..8 {
            match server.next().await {
                ClientMsg::Key { keycode, pressed } => keys.push((keycode, pressed)),
                other => panic!("{other:?}"),
            }
        }
        assert_eq!(
            keys,
            [
                (KEY_RIGHTSHIFT, true),
                (KEY_RIGHTSHIFT, false),
                (53, true),
                (53, false),
                (KEY_RIGHTSHIFT, true),
                (53, true),
                (53, false),
                (KEY_RIGHTSHIFT, false),
            ]
        );
    }

    #[tokio::test]
    async fn a_new_character_sends_its_keymap_first() {
        let mut server = Server::start(CONTROL, false);
        server.greet(false).await;
        server.commands.send(Command::Text("Añ".into())).unwrap();
        let mut keys = Vec::new();
        for _ in 0..7 {
            match server.next().await {
                ClientMsg::Key { keycode, pressed } => keys.push((keycode, pressed)),
                ClientMsg::Keymap { keymap } => {
                    assert_eq!(keys.len(), 4);
                    assert!(keymap.contains("U00F1"));
                }
                other => panic!("{other:?}"),
            }
        }
        assert_eq!(
            keys[..4],
            [(42, true), (30, true), (30, false), (42, false)]
        );

        // gliff-osx and gliff-win take no keymap, so it must not turn into
        // some other key there.
        let mut server = Server::start(CONTROL, true);
        server.greet(false).await;
        server.commands.send(Command::Text("ña".into())).unwrap();
        let key = ClientMsg::Key {
            keycode: 30,
            pressed: true,
        };
        assert_eq!(server.next().await, key);
    }

    #[tokio::test]
    async fn copied_text_crosses_both_ways() {
        let mut server = Server::start(CONTROL, false);
        server.greet(false).await;
        let offer = ClipboardMsg::Offer {
            serial: 5,
            seen_server: None,
            mime_types: vec!["image/png".into(), "text/plain".into()],
            files: Vec::new(),
        };
        server
            .wire
            .write_msg(&ServerMsg::from(offer))
            .await
            .unwrap();
        let ClientMsg::ClipboardRequest { id, serial: 5, .. } = server.next().await else {
            panic!("no request");
        };
        let text = "ñandú".as_bytes();
        for (offset, chunk, done) in [(0, &text[..2], false), (2, &text[2..], true)] {
            let data = ServerMsg::ClipboardData {
                id,
                offset,
                data_len: chunk.len() as u32,
                done,
            };
            let wire = &mut server.wire;
            wire.write_msg_with_payloads(&data, &[chunk]).await.unwrap();
            assert!(matches!(
                server.next().await,
                ClientMsg::ClipboardAck { .. }
            ));
        }
        assert_eq!(*server.heard.text.lock().unwrap(), ["ñandú"]);

        // More than one window, so the rest waits for the ack.
        let long = "x".repeat(CHUNK * (WINDOW as usize + 1));
        server.commands.send(Command::Offer(long.clone())).unwrap();
        let ClientMsg::ClipboardOffer {
            serial,
            seen_server: Some(5),
            ..
        } = server.next().await
        else {
            panic!("no offer");
        };
        let request = ClipboardMsg::Request {
            id: 3,
            serial,
            item: ClipboardItem::Mime("text/plain".into()),
        };
        server
            .wire
            .write_msg(&ServerMsg::from(request))
            .await
            .unwrap();
        let mut got = 0;
        loop {
            let ClientMsg::ClipboardData { data_len, done, .. } = server.next().await else {
                panic!("no data");
            };
            got += server.wire.read_payload(data_len).await.unwrap().len();
            if done {
                break;
            }
            if got == CHUNK * WINDOW as usize {
                let received = got as u64;
                let ack = ServerMsg::ClipboardAck { id: 3, received };
                server.wire.write_msg(&ack).await.unwrap();
            }
        }
        assert_eq!(got, long.len());
    }
}
