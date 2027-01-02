//! Frames over a real connection that is not perfect (plan stage 3.4): the client that ships, a quinn server that reads like the Mac, and
//! between them a small UDP relay that narrows the link and loses packets. What is proven: the picture never falls far behind, it goes on
//! within a second once the link is back, and a Mac that takes no more streams ends the session instead of freezing it.

mod common;

use std::sync::atomic::Ordering;
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

use bytes::Bytes;
use common::link::{link, ROUTER_QUEUE};
use common::screen::{connect, mac, shown, KEY};
use quic_core::channel::QuicChannel;
use quic_core::client::{Client, Event};
use quic_core::error::ErrorCode;
use quic_core::video::{LATE_AFTER_MS, MAX_FRAME_BYTES};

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
        let data = Bytes::from(vec![9u8; if key { 4 * FRAME } else { FRAME }]);
        assert!(client.send_frame(QuicChannel::Screen, start.elapsed().as_micros() as u64, key.then_some(KEY), data));
        key = false;
    }
    asked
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

/// 12 Mbit/s at 60 frames a second.
const FRAME: usize = 25_000;
/// The largest packet the connection finds out it may send.
const PACKET: usize = 1_452;
const NARROW: u64 = 1_000;

#[test]
fn a_link_that_narrows_makes_the_picture_jump_not_lag_and_it_goes_on_within_a_second() {
    let start = Instant::now();
    let mac = mac(start, 1000, usize::MAX);
    let link = link("127.0.0.1:0", mac.addr);
    let (client, rx) = connect(link.addr, &mac.fp);
    let offset = start.elapsed().as_millis() as u64;
    let begin = Instant::now();
    let asked = encode(&client, &rx, begin, 7, |ms| {
        // 1 Mbit/s instead of the 12 the picture needs, from second 2 to second 4.
        link.kbps(if (2000..4000).contains(&ms) { NARROW } else { 0 });
    });
    std::thread::sleep(Duration::from_millis(500));
    let mut got = mac.got.lock().unwrap().clone();
    got.iter_mut().for_each(|g| g.arrived_ms -= offset);
    let shown = shown(&got);
    let worst = shown.iter().filter(|g| !g.key).map(|g| g.arrived_ms - g.sent_ms).max().unwrap();
    let worst_key = shown.iter().filter(|g| g.key).map(|g| g.arrived_ms - g.sent_ms).max().unwrap();
    let late = shown.iter().filter(|g| !g.key && g.arrived_ms - g.sent_ms > LATE_AFTER_MS).count();
    let back = shown.iter().find(|g| g.sent_ms >= 4000).unwrap().arrived_ms - 4000;
    let after = shown.iter().filter(|g| g.sent_ms >= 5000).count();
    println!("asked {asked}, arrived {} of 420, shown {}, {late} late, oldest delta {worst} ms, oldest key {worst_key} ms, back after {back} ms, {after} of 120 in the last two seconds", got.len(), shown.len());
    assert!(asked >= 1, "frames were left out, so a key frame must have been asked for");
    // The frames that were inside the link when it narrowed still come, late; nothing is added to them. So many fit into its queue, and one is cut in two.
    let fit = ROUTER_QUEUE * PACKET / FRAME + 1;
    assert!(late <= fit, "{late} frames came late and only {fit} fit into the link: the sender kept filling it");
    let in_the_link = (ROUTER_QUEUE * PACKET) as u64 * 8 / NARROW;
    let until_the_next_frame = 17; // that is when lateness is looked at
    assert!(worst <= LATE_AFTER_MS + until_the_next_frame + in_the_link, "a frame was shown {worst} ms late");
    assert!(back <= 1000, "the picture was back only after {back} ms");
    assert!(after >= 118, "only {after} of the last 120 frames were shown");
}

#[test]
fn two_packets_in_a_hundred_lost_do_not_stop_the_picture_for_a_second() {
    let start = Instant::now();
    let mac = mac(start, 1000, usize::MAX);
    let link = link("127.0.0.1:0", mac.addr);
    let (client, rx) = connect(link.addr, &mac.fp);
    link.knobs.loss.store(2, Ordering::Relaxed);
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
