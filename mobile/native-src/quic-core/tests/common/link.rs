//! A link that is not perfect, as a small UDP relay: it can be narrowed, stand still for a moment, and lose packets on the way to the server.
//! Used by the tests and, in front of the real Mac, by `examples/narrow_link.rs`.
#![allow(dead_code)]

use std::net::SocketAddr;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

/// Packets that wait inside the link. What is in there can be taken back by nobody, so that much delay is not the sender's.
pub const ROUTER_QUEUE: usize = 120;

#[derive(Debug, Default)]
pub struct Knobs {
    /// Bytes a second toward the server; 0 = as fast as it goes.
    pub rate: AtomicU64,
    /// Packets in a hundred that never arrive.
    pub loss: AtomicU32,
    /// Nothing moves, in either direction, for this many milliseconds; taken back to 0 when it begins.
    pub pause_ms: AtomicU64,
    /// A busy Wi-Fi: between two turns to send, up to this many milliseconds pass (most are short), and what waited goes together.
    pub moods_ms: AtomicU32,
    /// How long every packet is on its way, in each direction.
    pub way_ms: AtomicU32,
    /// More packets than [`ROUTER_QUEUE`] may wait (an access point holds more than a slow line's router).
    pub more_queue: AtomicU32,
    waiting: AtomicU32,
}

#[derive(Clone)]
pub struct Link {
    pub addr: SocketAddr,
    pub knobs: Arc<Knobs>,
}

impl Link {
    pub fn kbps(&self, kbps: u64) {
        self.knobs.rate.store(kbps * 1000 / 8, Ordering::Relaxed);
    }
}

/// In a thread of its own, for ever.
pub fn link(listen: &str, to: SocketAddr) -> Link {
    let knobs = Arc::new(Knobs::default());
    let (addr_tx, addr_rx) = mpsc::channel();
    let (listen, inner) = (listen.to_owned(), Arc::clone(&knobs));
    std::thread::spawn(move || {
        tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(async move {
            let outside = Arc::new(tokio::net::UdpSocket::bind(listen).await.unwrap());
            let inside = Arc::new(tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap());
            addr_tx.send(outside.local_addr().unwrap()).unwrap();
            relay(outside, inside, to, inner).await;
        });
    });
    Link { addr: addr_rx.recv().unwrap(), knobs }
}

async fn relay(outside: Arc<tokio::net::UdpSocket>, inside: Arc<tokio::net::UdpSocket>, to: SocketAddr, knobs: Arc<Knobs>) {
    let client = Arc::new(Mutex::new(None::<SocketAddr>));
    let still_until = Arc::new(Mutex::new(Instant::now()));
    // What a router does: some packets wait, the ones beyond are lost.
    let (queue, mut waiting) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    let (back, mut going_back) = tokio::sync::mpsc::channel::<(Instant, Vec<u8>)>(5000);
    let (on_the_way, mut arriving) = tokio::sync::mpsc::unbounded_channel::<(Instant, Vec<u8>)>();
    let way = |knobs: &Knobs| Duration::from_millis(knobs.way_ms.load(Ordering::Relaxed).into());
    let sender = Arc::clone(&inside);
    tokio::spawn(async move {
        while let Some((at, packet)) = arriving.recv().await {
            tokio::time::sleep_until(at.into()).await;
            let _ = sender.send_to(&packet, to).await;
        }
    });
    {
        let (knobs, still_until) = (Arc::clone(&knobs), Arc::clone(&still_until));
        tokio::spawn(async move {
            // When the link has sent what it was given: kept as a time and not slept packet by packet, which would be far too slow.
            let mut free_at = Instant::now();
            let (mut turn_ends, mut dice) = (Instant::now(), 99u32);
            while let Some(packet) = waiting.recv().await {
                knobs.waiting.fetch_sub(1, Ordering::Relaxed);
                let pause = knobs.pause_ms.swap(0, Ordering::Relaxed);
                if pause > 0 {
                    *still_until.lock().unwrap() = Instant::now() + Duration::from_millis(pause);
                }
                let still = *still_until.lock().unwrap();
                free_at = free_at.max(Instant::now()).max(still);
                let moods = knobs.moods_ms.load(Ordering::Relaxed);
                if moods > 0 && free_at >= turn_ends {
                    dice = dice.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                    let part = f64::from(dice >> 16) / 65_536.0;
                    free_at += Duration::from_secs_f64(f64::from(moods) * part.powi(4) / 1000.0);
                    turn_ends = free_at + Duration::from_millis(4);
                }
                let rate = knobs.rate.load(Ordering::Relaxed);
                if rate > 0 {
                    free_at += Duration::from_secs_f64(packet.len() as f64 / rate as f64);
                }
                if free_at > Instant::now() + Duration::from_millis(1) {
                    tokio::time::sleep_until(free_at.into()).await;
                }
                let _ = on_the_way.send((free_at + way(&knobs), packet));
            }
        });
    }
    {
        let (inside, outside, client, knobs) = (Arc::clone(&inside), Arc::clone(&outside), Arc::clone(&client), Arc::clone(&knobs));
        tokio::spawn(async move {
            while let Some((at, packet)) = going_back.recv().await {
                let still = *still_until.lock().unwrap();
                tokio::time::sleep_until(still.max(at).into()).await;
                let client = *client.lock().unwrap();
                if let Some(client) = client {
                    let _ = outside.send_to(&packet, client).await;
                }
            }
        });
        tokio::spawn(async move {
            let mut buf = vec![0; 2048];
            loop {
                if let Ok(n) = inside.recv(&mut buf).await {
                    let _ = back.send((Instant::now() + way(&knobs), buf[..n].to_vec())).await;
                }
            }
        });
    }
    let (mut buf, mut dice) = (vec![0; 2048], 12345u32);
    loop {
        let Ok((n, from)) = outside.recv_from(&mut buf).await else { continue };
        *client.lock().unwrap() = Some(from);
        dice = dice.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        let lost = (dice >> 16) % 100 < knobs.loss.load(Ordering::Relaxed);
        let room = knobs.waiting.load(Ordering::Relaxed) < ROUTER_QUEUE as u32 + knobs.more_queue.load(Ordering::Relaxed);
        if !lost && room {
            knobs.waiting.fetch_add(1, Ordering::Relaxed);
            let _ = queue.send(buf[..n].to_vec());
        }
    }
}
