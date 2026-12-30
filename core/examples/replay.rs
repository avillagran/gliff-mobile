//! Stands in for `gliff-server` and plays recorded video at a steady rate, to
//! measure a device without a computer that could keep up with it.
//!
//! `replay WIDTH HEIGHT FPS main.h264 [aux.h264]` speaks the protocol on its
//! standard streams, so run it from a script given as the server command. The
//! files are Annex B with an access unit delimiter before every frame and no
//! B-frames:
//! `ffmpeg … -c:v libx264 -bf 0 -bsf:v h264_metadata=aud=insert main.h264`.
//! What it measures goes to standard error once a second.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use gliff_proto::{
    ChromaMode, ClientMsg, Codec, OutputInfo, ServerMsg, SessionInfo, VideoPipeline,
    PROTOCOL_VERSION,
};
use gliff_transport::Framed;

/// Frames on their way before the server holds new ones back.
const WINDOW: usize = 4;

/// The frames of a file, each from its delimiter to the next.
fn frames(path: &str) -> Vec<Vec<u8>> {
    let data = std::fs::read(path).expect("read the video");
    let starts: Vec<usize> = (0..data.len().saturating_sub(5))
        .filter(|&i| data[i..i + 4] == [0, 0, 0, 1] && data[i + 4] & 0x1f == 9)
        .collect();
    let ends = starts.iter().skip(1).copied().chain([data.len()]);
    // The delimiter itself takes six bytes; gliff sends none.
    starts
        .iter()
        .zip(ends)
        .map(|(&start, end)| data[start + 6..end].to_vec())
        .collect()
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [width, height, fps, main, rest @ ..] = args.as_slice() else {
        eprintln!("usage: replay WIDTH HEIGHT FPS main.h264 [aux.h264]");
        std::process::exit(2);
    };
    let number = |s: &String| s.parse::<u32>().expect("a number");
    let (width, height, fps) = (number(width), number(height), number(fps));
    let main = frames(main);
    let aux = rest.first().map(|path| frames(path));

    let mut reader = Framed::new(tokio::io::stdin());
    let mut writer = Framed::new(tokio::io::stdout());
    let hello: ClientMsg = reader.read_msg().await.expect("a greeting");
    assert!(matches!(hello, ClientMsg::Hello { .. }));
    let output = "REPLAY-1".to_owned();
    let greeting = [
        ServerMsg::HelloAck {
            version: PROTOCOL_VERSION,
            session: SessionInfo {
                headless: true,
                output: output.clone(),
            },
            outputs: vec![OutputInfo {
                name: output,
                width,
                height,
                scale_milli: 2000,
            }],
            features: Vec::new(),
        },
        ServerMsg::StreamConfig {
            codec: Codec::H264,
            chroma: match aux {
                Some(_) => ChromaMode::Dual420,
                None => ChromaMode::Single420,
            },
            pipeline: Some(VideoPipeline::Gpu),
            width,
            height,
            scale_milli: 2000,
            extradata: Vec::new(),
            aux_extradata: None,
            view_width: width,
            view_height: height,
            fps_cap: fps,
        },
    ];
    for msg in &greeting {
        writer.write_msg(msg).await.expect("write");
    }

    let (acks, mut acked) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok(msg) = reader.read_msg::<ClientMsg>().await {
            if let ClientMsg::FrameAck { frame_id, .. } = msg {
                let _ = acks.send((frame_id, Instant::now()));
            }
            if msg == ClientMsg::Bye {
                break;
            }
        }
        std::process::exit(0);
    });

    let start = Instant::now();
    let mut tick = tokio::time::interval(Duration::from_secs(1) / fps);
    let mut flying: VecDeque<(u64, Instant)> = VecDeque::new();
    let mut waits: Vec<f64> = Vec::new();
    let (mut next, mut held, mut report) = (0u64, 0, Instant::now());
    loop {
        tick.tick().await;
        while let Ok((id, at)) = acked.try_recv() {
            while let Some(&(sent, when)) = flying.front().filter(|f| f.0 <= id) {
                flying.pop_front();
                if sent == id {
                    waits.push((at - when).as_secs_f64() * 1000.0);
                }
            }
        }
        if report.elapsed() >= Duration::from_secs(1) {
            report = Instant::now();
            waits.sort_by(f64::total_cmp);
            let at = |q: f64| waits.get((waits.len() as f64 * q) as usize).unwrap_or(&0.0);
            eprintln!(
                "{:.0} s: {} acked, {held} held back, ack after {:.1} ms, 99 % within {:.1} ms",
                start.elapsed().as_secs_f64(),
                waits.len(),
                at(0.5),
                at(0.99),
            );
            waits.clear();
            held = 0;
        }
        if flying.len() >= WINDOW {
            held += 1;
            continue;
        }
        let i = next as usize % main.len();
        let (main, aux) = (&main[i], aux.as_ref().map_or(&[][..], |aux| &aux[i]));
        let msg = ServerMsg::VideoFrame {
            frame_id: next,
            pts_us: start.elapsed().as_micros() as u64,
            keyframe: i == 0,
            damage: Vec::new(),
            data_len: main.len() as u32,
            aux_len: aux.len() as u32,
        };
        flying.push_back((next, Instant::now()));
        next += 1;
        let sent = writer.write_msg_with_payloads(&msg, &[main, aux]).await;
        if sent.is_err() {
            return;
        }
    }
}
