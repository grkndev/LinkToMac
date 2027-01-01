//! Frames over a real connection that is not perfect (plan stage 3.4): the client that ships, a quinn server that reads like the Mac, and
//! between them a small UDP relay that narrows the link and loses packets. What is proven: the picture never falls far behind, it goes on
//! within a second once the link is back, and a Mac that takes no more streams ends the session instead of freezing it.

mod common;

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use quic_core::channel::QuicChannel;
use quic_core::client::{Client, Event, EventSink, Timeouts};
use quic_core::error::ErrorCode;
use quic_core::params::{encode_token, ConnectParams};
use quic_core::pin::fingerprint_hex;
use quic_core::video::{Picture, VideoCodec, LATE_AFTER_MS, MAX_FRAME_BYTES};

const TOKEN: [u8; 32] = [7; 32];
const KEY: Picture = Picture { codec: VideoCodec::H264, width: 1080, height: 2340 };

/// A whole frame as the server got it.
#[derive(Debug, Clone, Copy)]
struct Got {
    frame_no: u32,
    key: bool,
    sent_ms: u64,
    arrived_ms: u64,
}

struct Mac {
    addr: SocketAddr,
    fp: String,
    got: Arc<Mutex<Vec<Got>>>,
    /// Lines to write on the session stream.
    say: tokio::sync::mpsc::UnboundedSender<&'static str>,
}

/// Reads every frame to its end. `serve` = how many streams it reads (and so renews the credit of); the rest stay open unread.
fn mac(start: Instant, max_uni: u32, serve: usize) -> Mac {
    let (config, cert) = common::server_config(max_uni);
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

/// A link that can be narrowed (bytes a second, 0 = as fast as it goes) and that loses packets (in a hundred) on the way to the Mac.
#[derive(Clone)]
struct Link {
    addr: SocketAddr,
    rate: Arc<AtomicU64>,
    loss: Arc<AtomicU32>,
}

fn link(to: SocketAddr) -> Link {
    let (rate, loss) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU32::new(0)));
    let (addr_tx, addr_rx) = mpsc::channel();
    let (narrow, lossy) = (Arc::clone(&rate), Arc::clone(&loss));
    std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(async move {
            let phone_side = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
            let mac_side = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
            addr_tx.send(phone_side.local_addr().unwrap()).unwrap();
            let phone = Arc::new(Mutex::new(None));
            // What a router does: some packets wait, the ones beyond are lost.
            let (queue, mut waiting) = tokio::sync::mpsc::channel::<Vec<u8>>(ROUTER_QUEUE);
            let (back_from, back_to, back_phone) = (Arc::clone(&mac_side), Arc::clone(&phone_side), Arc::clone(&phone));
            tokio::spawn(async move {
                let mut buf = vec![0; 2048];
                loop {
                    let Ok(n) = back_from.recv(&mut buf).await else { continue };
                    let phone: Option<SocketAddr> = *back_phone.lock().unwrap();
                    if let Some(phone) = phone {
                        let _ = back_to.send_to(&buf[..n], phone).await;
                    }
                }
            });
            tokio::spawn(async move {
                while let Some(packet) = waiting.recv().await {
                    let rate = narrow.load(Ordering::Relaxed);
                    if rate > 0 {
                        tokio::time::sleep(Duration::from_secs_f64(packet.len() as f64 / rate as f64)).await;
                    }
                    let _ = mac_side.send_to(&packet, to).await;
                }
            });
            let (mut buf, mut dice) = (vec![0; 2048], 12345u32);
            loop {
                let Ok((n, from)) = phone_side.recv_from(&mut buf).await else { continue };
                *phone.lock().unwrap() = Some(from);
                dice = dice.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                if (dice >> 16) % 100 >= lossy.load(Ordering::Relaxed) {
                    let _ = queue.try_send(buf[..n].to_vec());
                }
            }
        });
    });
    Link { addr: addr_rx.recv().unwrap(), rate, loss }
}

/// Packets that wait inside the link. What is in there can be taken back by nobody, so that much delay is not the sender's.
const ROUTER_QUEUE: usize = 120;

struct Collector(Mutex<mpsc::Sender<Event>>);

impl EventSink for Collector {
    fn event(&self, event: Event) {
        let _ = self.0.lock().unwrap().send(event);
    }
}

fn connect(addr: SocketAddr, fp: &str) -> (Client, Receiver<Event>) {
    let params = ConnectParams::parse(&addr.ip().to_string(), addr.port(), fp, &encode_token(&TOKEN)).unwrap();
    let (tx, rx) = mpsc::channel();
    let client = Client::connect(params, Arc::new(Collector(Mutex::new(tx))), Timeouts::default());
    assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(Event::Connected));
    (client, rx)
}

/// An encoder of 60 frames a second and 12 Mbit/s that answers a wish for a key frame with its next frame. `each` runs before every frame.
/// Returns how often it was asked.
fn encode(client: &Client, rx: &Receiver<Event>, start: Instant, seconds: u64, mut each: impl FnMut(u64)) -> usize {
    let (mut key, mut asked) = (true, 0);
    for i in 0..seconds * 60 {
        let due = Duration::from_micros(i * 16_667);
        std::thread::sleep(due.saturating_sub(start.elapsed()));
        for event in rx.try_iter() {
            match event {
                Event::KeyFrameWanted { .. } => {
                    asked += 1;
                    key = true;
                }
                Event::Closed(code) => panic!("closed: {code:?}"),
                _ => {}
            }
        }
        each(start.elapsed().as_millis() as u64);
        let data = Bytes::from(vec![9u8; if key { 100_000 } else { 25_000 }]);
        assert!(client.send_frame(QuicChannel::Screen, start.elapsed().as_micros() as u64, key.then_some(KEY), data));
        key = false;
    }
    asked
}

/// What a viewer could show: in order, and after a gap only from the next key frame on.
fn shown(got: &[Got]) -> Vec<Got> {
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

#[test]
fn on_a_good_link_every_frame_arrives_and_nobody_is_asked_for_anything() {
    let start = Instant::now();
    let mac = mac(start, 100, usize::MAX);
    let (client, rx) = connect(mac.addr, &mac.fp);
    let start = Instant::now();
    assert_eq!(encode(&client, &rx, start, 3, |_| {}), 0);
    std::thread::sleep(Duration::from_millis(300));
    let got = mac.got.lock().unwrap().clone();
    assert_eq!(got.len(), 180);
    assert_eq!(shown(&got).len(), 180);
}

const NARROW: u64 = 125_000;

#[test]
fn a_link_that_narrows_makes_the_picture_jump_not_lag_and_it_goes_on_within_a_second() {
    let start = Instant::now();
    let mac = mac(start, 1000, usize::MAX);
    let link = link(mac.addr);
    let (client, rx) = connect(link.addr, &mac.fp);
    let offset = start.elapsed().as_millis() as u64;
    let begin = Instant::now();
    let asked = encode(&client, &rx, begin, 7, |ms| {
        // 1 Mbit/s instead of the 12 the picture needs, from second 2 to second 4.
        link.rate.store(if (2000..4000).contains(&ms) { NARROW } else { 0 }, Ordering::Relaxed);
    });
    std::thread::sleep(Duration::from_millis(500));
    let mut got = mac.got.lock().unwrap().clone();
    got.iter_mut().for_each(|g| g.arrived_ms -= offset);
    let shown = shown(&got);
    let worst = shown.iter().filter(|g| !g.key).map(|g| g.arrived_ms - g.sent_ms).max().unwrap();
    let worst_key = shown.iter().filter(|g| g.key).map(|g| g.arrived_ms - g.sent_ms).max().unwrap();
    let late = shown.iter().filter(|g| !g.key && g.arrived_ms - g.sent_ms > 250).count();
    let back = shown.iter().find(|g| g.sent_ms >= 4000).unwrap().arrived_ms - 4000;
    let after = shown.iter().filter(|g| g.sent_ms >= 5000).count();
    println!("asked {asked}, arrived {} of 420, shown {}, {late} late, oldest delta {worst} ms, oldest key {worst_key} ms, back after {back} ms, {after} of 120 in the last two seconds", got.len(), shown.len());
    assert!(asked >= 1, "frames were left out, so a key frame must have been asked for");
    // The frames that were inside the link when it narrowed still come, late; nothing is added to them.
    assert!(late <= 5, "{late} frames came late: the sender kept filling the link");
    let in_the_link = ROUTER_QUEUE as u64 * 1_300 * 1000 / NARROW;
    assert!(worst <= LATE_AFTER_MS + in_the_link, "a frame was shown {worst} ms late");
    assert!(back <= 1000, "the picture was back only after {back} ms");
    assert!(after >= 118, "only {after} of the last 120 frames were shown");
}

#[test]
fn two_packets_in_a_hundred_lost_do_not_stop_the_picture_for_a_second() {
    let start = Instant::now();
    let mac = mac(start, 1000, usize::MAX);
    let link = link(mac.addr);
    let (client, rx) = connect(link.addr, &mac.fp);
    link.loss.store(2, Ordering::Relaxed);
    let begin = Instant::now();
    let asked = encode(&client, &rx, begin, 6, |_| {});
    std::thread::sleep(Duration::from_millis(500));
    let shown = shown(&mac.got.lock().unwrap());
    let longest = shown.windows(2).map(|w| w[1].arrived_ms.saturating_sub(w[0].arrived_ms)).max().unwrap();
    println!("asked {asked}, shown {} of 360, longest stop {longest} ms", shown.len());
    assert!(longest <= 1000, "the picture stood still for {longest} ms");
    assert!(shown.len() >= 300, "only {} of 360 frames were shown", shown.len());
}

#[test]
fn the_mac_asks_and_the_encoder_hears_it_once() {
    let start = Instant::now();
    let mac = mac(start, 100, usize::MAX);
    let (client, rx) = connect(mac.addr, &mac.fp);
    client.send_frame(QuicChannel::Screen, 0, Some(KEY), Bytes::from_static(b"key"));
    std::thread::sleep(Duration::from_millis(200));
    mac.say.send("SOMETHING NEW").unwrap(); // a later Mac may say more: that is no request and no error
    mac.say.send("KEY").unwrap();
    mac.say.send("KEY").unwrap();
    std::thread::sleep(Duration::from_millis(300));
    let asked = |rx: &Receiver<Event>| rx.try_iter().filter(|e| *e == Event::KeyFrameWanted { left_out: 0 }).count();
    assert_eq!(asked(&rx), 1);
    std::thread::sleep(Duration::from_millis(600));
    assert!(asked(&rx) >= 1, "no key frame came, and no other frame either: it must be asked for again");
    client.send_frame(QuicChannel::Screen, 1, Some(KEY), Bytes::from_static(b"key"));
    std::thread::sleep(Duration::from_millis(100));
    asked(&rx);
    std::thread::sleep(Duration::from_millis(700));
    assert_eq!(asked(&rx), 0, "answered");
}

#[test]
fn a_mac_that_takes_no_more_streams_ends_the_session() {
    let start = Instant::now();
    let mac = mac(start, 5, 0);
    let (client, rx) = connect(mac.addr, &mac.fp);
    for i in 0..8 {
        client.send_frame(QuicChannel::Screen, i, Some(KEY), Bytes::from_static(b"key"));
    }
    let asked = Instant::now();
    loop {
        match rx.recv_timeout(Duration::from_secs(6)).expect("the session must end") {
            Event::Closed(code) => {
                assert_eq!(code, Some(ErrorCode::NoCredit));
                break;
            }
            _ => continue,
        }
    }
    assert!((1900..3500).contains(&asked.elapsed().as_millis()), "{:?}", asked.elapsed());
}

#[test]
fn what_cannot_be_a_frame_is_refused() {
    let start = Instant::now();
    let mac = mac(start, 5, usize::MAX);
    let (client, _rx) = connect(mac.addr, &mac.fp);
    assert!(!client.send_frame(QuicChannel::Screen, 0, None, Bytes::new()));
    assert!(!client.send_frame(QuicChannel::Screen, 0, None, Bytes::from(vec![0; MAX_FRAME_BYTES + 1])));
    assert!(client.send_frame(QuicChannel::Screen, 0, Some(KEY), Bytes::from(vec![0; MAX_FRAME_BYTES])));
    std::thread::sleep(Duration::from_millis(1500));
    assert_eq!(mac.got.lock().unwrap().len(), 1);
}
