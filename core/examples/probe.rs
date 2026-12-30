//! Connect from a terminal and count frames, to check the core without an app.
//!
//! `cargo run --example probe -- KEYFILE user@host[:port] [seconds] [extra]`
//! Trusts whatever host key it is shown: for machines of your own only.

use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use mgliff_core::*;

struct Print {
    tx: mpsc::Sender<EndReason>,
    acks: Mutex<mpsc::Sender<u64>>,
}

impl SessionListener for Print {
    fn on_logged_in(&self, port: u16) {
        println!("logged in on port {port}");
    }
    fn on_stream(&self, info: StreamInfo) {
        println!("{info:?}");
    }
    fn on_video(&self, p: VideoPacket) {
        if p.keyframe {
            println!(
                "keyframe {}: {} + {:?} bytes, sets {}",
                p.frame_id,
                p.main.len(),
                p.aux.as_ref().map(Vec::len),
                p.main_sets.is_some()
            );
        }
        let _ = self.acks.lock().unwrap().send(p.frame_id);
    }
    fn on_cursor(&self, image: Option<CursorImage>) {
        println!("cursor {:?}", image.map(|i| (i.width, i.height)));
    }
    fn on_cursor_moved(&self, _: f64, _: f64, _: bool) {}
    fn on_clipboard_text(&self, text: String) {
        println!("clipboard: {text:?}");
    }
    fn on_stats(&self, s: StreamStats) {
        println!("{:.1} fps {:.2} Mbit/s", s.fps, s.mbit);
    }
    fn on_ended(&self, reason: EndReason) {
        let _ = self.tx.send(reason);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [keyfile, target, rest @ ..] = args.as_slice() else {
        eprintln!("usage: probe KEYFILE user@host[:port] [seconds] [extra|control] [text]");
        std::process::exit(2);
    };
    let (user, host) = target.split_once('@').expect("user@host");
    let (host, port) = match host.rsplit_once(':') {
        Some((host, port)) => (host, Some(port.parse().expect("port"))),
        None => (host, None),
    };
    let secs = rest.first().map_or(5, |s| s.parse().expect("seconds"));
    let mode = if rest.get(1).is_some_and(|m| m == "extra") {
        SessionMode::ExtraScreen { side: Side::Right }
    } else {
        SessionMode::Control { output: None }
    };
    let mut options = ConnectOptions {
        host: host.into(),
        port,
        user: user.into(),
        private_key: std::fs::read_to_string(keyfile).expect("read the key"),
        password: None,
        install_public_key: None,
        known_host_keys: Vec::new(),
        mode,
        full_color: std::env::var_os("MGLIFF_LOW").is_none(),
        length_prefixed: true,
        server_command: std::env::var("MGLIFF_SERVER").ok(),
    };
    loop {
        let (tx, ended) = mpsc::channel();
        let (acks, decoded) = mpsc::channel();
        let listener = Arc::new(Print {
            tx,
            acks: Mutex::new(acks),
        });
        let session = GliffSession::connect(options.clone(), listener);
        session.resize(1640, 2360, 2.0);
        let end = std::time::Instant::now() + Duration::from_secs(secs);
        let mut typed = false;
        while std::time::Instant::now() < end {
            if let Ok(id) = decoded.recv_timeout(Duration::from_millis(50)) {
                session.frame_decoded(id);
                if !std::mem::replace(&mut typed, true) {
                    session.resize(1640, 2360, 2.0);
                    if let Some(text) = rest.get(2) {
                        session.type_text(text.clone());
                    }
                }
            }
            if let Ok(EndReason::HostKeyUnknown {
                port,
                key,
                fingerprint,
            }) = ended.try_recv().inspect(|r| println!("{r:?}"))
            {
                println!("trusting {fingerprint} on port {port}");
                options.known_host_keys.push(KnownHostKey { port, key });
                break;
            }
        }
        if std::time::Instant::now() >= end {
            session.disconnect();
            println!("{:?}", ended.recv_timeout(Duration::from_secs(5)));
            return;
        }
    }
}
