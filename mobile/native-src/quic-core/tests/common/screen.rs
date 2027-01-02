//! The Mac's end of the phone's screen for tests: a server that reads frames the way the Mac does, and what a viewer could make of them.

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use quic_core::client::{Client, Event, EventSink, Timeouts};
use quic_core::params::{encode_token, ConnectParams};
use quic_core::pin::fingerprint_hex;
use quic_core::video::{Picture, VideoCodec, MAX_FRAME_BYTES};

pub const TOKEN: [u8; 32] = [7; 32];
pub const KEY: Picture = Picture { codec: VideoCodec::H264, width: 1080, height: 2340 };

/// A whole frame as the server got it.
#[derive(Debug, Clone, Copy)]
pub struct Got {
    pub frame_no: u32,
    pub key: bool,
    pub sent_ms: u64,
    pub arrived_ms: u64,
}

pub struct Mac {
    pub addr: SocketAddr,
    pub fp: String,
    pub got: Arc<Mutex<Vec<Got>>>,
    /// Lines to write on the session stream.
    pub say: tokio::sync::mpsc::UnboundedSender<&'static str>,
}

/// Reads every frame to its end. `serve` = how many streams it reads (and so renews the credit of); the rest stay open unread.
pub fn mac(start: Instant, max_uni: u32, serve: usize) -> Mac {
    let (config, cert) = super::server_config(max_uni);
    let fp = fingerprint_hex(&cert);
    let got = Arc::new(Mutex::new(Vec::new()));
    let (addr_tx, addr_rx) = mpsc::channel();
    let (say, mut lines) = tokio::sync::mpsc::unbounded_channel::<&'static str>();
    let store = Arc::clone(&got);
    std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(async move {
            let endpoint = quinn::Endpoint::server(config, "127.0.0.1:0".parse().unwrap()).unwrap();
            addr_tx.send(endpoint.local_addr().unwrap()).unwrap();
            let conn = endpoint.accept().await.unwrap().await.unwrap();
            let (mut send, mut recv) = conn.accept_bi().await.unwrap();
            let mut token = [0; 32];
            recv.read_exact(&mut token).await.unwrap();
            send.write_all(b"OK\n").await.unwrap();
            tokio::spawn(async move {
                while let Some(line) = lines.recv().await {
                    let _ = send.write_all(format!("{line}\n").as_bytes()).await;
                }
                std::future::pending::<()>().await; // dropping `send` would finish the session stream
            });
            let mut unread = Vec::new();
            while let Ok(mut stream) = conn.accept_uni().await {
                if store.lock().unwrap().len() >= serve {
                    unread.push(stream);
                    continue;
                }
                let store = Arc::clone(&store);
                tokio::spawn(async move {
                    let Ok(bytes) = stream.read_to_end(MAX_FRAME_BYTES + 64).await else { return }; // taken back
                    let key = bytes[1] & 1 == 1;
                    let number = |range: std::ops::Range<usize>| bytes[range].iter().fold(0u64, |n, b| n << 8 | u64::from(*b));
                    assert_eq!(number(14..18) as usize, bytes.len() - if key { 23 } else { 18 }, "a whole frame has the length it says");
                    store.lock().unwrap().push(Got {
                        frame_no: number(2..6) as u32,
                        key,
                        sent_ms: number(6..14) / 1000,
                        arrived_ms: start.elapsed().as_millis() as u64,
                    });
                });
            }
        });
    });
    Mac { addr: addr_rx.recv().unwrap(), fp, got, say }
}

pub struct Collector(Mutex<mpsc::Sender<Event>>);

impl EventSink for Collector {
    fn event(&self, event: Event) {
        let _ = self.0.lock().unwrap().send(event);
    }
}

pub fn connect(addr: SocketAddr, fp: &str) -> (Client, Receiver<Event>) {
    let params = ConnectParams::parse(&addr.ip().to_string(), addr.port(), fp, &encode_token(&TOKEN)).unwrap();
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(params, Arc::new(Collector(Mutex::new(tx))), Timeouts::default());
    assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(Event::Connected));
    (client, rx)
}

/// What a viewer could show: in order, and after a gap only from the next key frame on.
pub fn shown(got: &[Got]) -> Vec<Got> {
    let mut by_number: VecDeque<Got> = {
        let mut sorted = got.to_vec();
        sorted.sort_by_key(|g| g.frame_no);
        sorted.into()
    };
    let (mut out, mut next) = (Vec::new(), None);
    while let Some(frame) = by_number.pop_front() {
        if frame.key || next == Some(frame.frame_no) {
            next = Some(frame.frame_no + 1);
            out.push(frame);
        }
    }
    out
}
