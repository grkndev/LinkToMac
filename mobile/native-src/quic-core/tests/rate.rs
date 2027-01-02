//! The picture follows the link (plan stage 3.5): the client that ships, its quality controller and its rule for late frames, over a real QUIC
//! connection through a link that is narrowed or stands still. Real time, so these run side by side and take about a minute.

mod common;

use std::sync::atomic::Ordering;
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

use bytes::Bytes;
use common::link::{link, Link};
use common::screen::{connect, mac, shown, Got, KEY};
use quic_core::channel::QuicChannel;
use quic_core::client::{Client, Event};
use quic_core::rate::{EncodeAs, Limits};
use quic_core::video::KEY_LATE_AFTER_MS;

const FULL: Limits = Limits { max_res: 1080, fps: 60, max_kbps: 12_000, adapt: true };

/// How much larger a key frame is than the others. Measured on the phone; with 4 the tests passed while the phone went wrong.
const KEY_TIMES: usize = 12;

/// What an encoder that obeys made, and what it was told.
struct Made {
    frames: Vec<u64>,
    told: Vec<(u64, EncodeAs)>,
    asked: usize,
}

/// Encodes until `each` (called with the time and how it encodes now, before every frame) says stop.
fn encode(client: &Client, rx: &Receiver<Event>, begin: Instant, mut each: impl FnMut(u64, EncodeAs) -> bool) -> Made {
    let mut made = Made { frames: Vec::new(), told: Vec::new(), asked: 0 };
    let (mut now, mut key, mut due, mut dice) = (EncodeAs { kbps: 12_000, fps: 60, max_res: 1080 }, true, begin, 7u32);
    loop {
        std::thread::sleep(due.saturating_duration_since(Instant::now()));
        let ms = begin.elapsed().as_millis() as u64;
        for event in rx.try_iter() {
            match event {
                Event::KeyFrameWanted { .. } => {
                    made.asked += 1;
                    key = true;
                }
                Event::EncodeAs(next) => {
                    key |= (next.fps, next.max_res) != (now.fps, now.max_res); // a new encoder begins with one
                    now = next;
                    made.told.push((ms, next));
                }
                Event::Closed(code) => panic!("closed: {code:?}"),
                _ => {}
            }
        }
        if !each(ms, now) {
            return made;
        }
        // No two frames are alike: a third more or less.
        dice = dice.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        let typical = now.kbps as usize * 1000 / 8 / now.fps as usize;
        let size = typical * (70 + (dice >> 16) as usize % 60) / 100 * if key { KEY_TIMES } else { 1 };
        assert!(client.send_frame(QuicChannel::Screen, begin.elapsed().as_micros() as u64, key.then_some(KEY), Bytes::from(vec![9u8; size])));
        made.frames.push(ms);
        key = false;
        due += Duration::from_micros(1_000_000 / u64::from(now.fps));
    }
}

/// What a viewer saw between two times: the share of frames missing (%), the longest stop, and the typical and the worst delay (ms).
#[derive(Debug)]
struct Seen {
    missing: f64,
    stop: u64,
    delay: u64,
    worst: u64,
}

fn seen(made: &Made, got: &[Got], from: u64, to: u64) -> Seen {
    let within = |ms: u64| (from..to).contains(&ms);
    let frames = made.frames.iter().filter(|ms| within(**ms)).count();
    let shown: Vec<_> = shown(got).into_iter().filter(|g| within(g.sent_ms)).collect();
    let mut arrivals: Vec<_> = shown.iter().map(|g| g.arrived_ms).collect();
    arrivals.sort_unstable();
    let mut delays: Vec<_> = shown.iter().map(|g| g.arrived_ms - g.sent_ms).collect();
    delays.sort_unstable();
    Seen {
        missing: 100.0 * (frames - shown.len()) as f64 / frames as f64,
        stop: arrivals.windows(2).map(|w| w[1] - w[0]).max().unwrap_or(u64::MAX),
        delay: delays[delays.len() / 2],
        worst: *delays.last().unwrap(),
    }
}

/// One connection through a link; `each` turns its knobs. Returns what was made and what arrived, on the encoder's clock.
fn run(limits: Limits, mut each: impl FnMut(u64, EncodeAs, &Link) -> bool) -> (Made, Vec<Got>) {
    let start = Instant::now();
    let mac = mac(start, 1000, usize::MAX);
    let link = link("127.0.0.1:0", mac.addr);
    let (client, rx) = connect(link.addr, &mac.fp);
    assert!(client.limit_video(limits));
    let begin = Instant::now();
    let offset = (begin - start).as_millis() as u64;
    let made = encode(&client, &rx, begin, |ms, now| each(ms, now, &link));
    std::thread::sleep(Duration::from_millis(700));
    let got = mac.got.lock().unwrap().iter().map(|g| Got { arrived_ms: g.arrived_ms - offset, ..*g }).collect();
    (made, got)
}

fn history(made: &Made) -> String {
    made.told.iter().map(|(ms, e)| format!("{:.1}s {}k/{}/{}", *ms as f64 / 1000.0, e.kbps, e.fps, e.max_res)).collect::<Vec<_>>().join(", ")
}

fn at(made: &Made, ms: u64) -> EncodeAs {
    made.told.iter().rev().find(|(t, _)| *t <= ms).expect("told at the beginning").1
}

#[test]
fn three_megabits_are_enough_after_five_seconds() {
    let (made, got) = run(FULL, |ms, _, link| {
        link.kbps(if ms < 3_000 { 0 } else { 3_000 });
        ms < 48_000
    });
    let after = seen(&made, &got, 8_000, 48_000);
    println!("3 Mbit/s: {after:?}, asked {}\n  {}", made.asked, history(&made));
    assert!(at(&made, 8_000).kbps <= 3_000);
    assert!(after.missing <= 2.0 && after.stop <= 500, "{after:?}");
    assert!(after.delay <= 100 && after.worst <= KEY_LATE_AFTER_MS + 500, "it fell behind: {after:?}");
}

#[test]
fn one_megabit_still_shows_a_picture() {
    let (made, got) = run(FULL, |ms, _, link| {
        link.kbps(if ms < 3_000 { 0 } else { 1_000 });
        ms < 28_000
    });
    let after = seen(&made, &got, 8_000, 28_000);
    println!("1 Mbit/s: {after:?}, asked {}\n  {}", made.asked, history(&made));
    assert_eq!((at(&made, 8_000).fps, at(&made, 8_000).max_res), (30, 720));
    assert!(after.stop <= 1_000, "{after:?}");
}

#[test]
fn the_full_picture_comes_back_within_a_minute_and_stays() {
    let mut back = None;
    let (made, got) = run(FULL, |ms, now, link| {
        link.kbps(if (2_000..10_000).contains(&ms) { 2_000 } else { 0 });
        if ms > 10_000 && back.is_none() && (now.fps, now.max_res) == (60, 1080) {
            back = Some(ms - 10_000);
        }
        ms < 72_000 && back.is_none_or(|b| ms < 10_000 + b + 8_000)
    });
    let end = *made.frames.last().unwrap();
    println!("open again: full picture after {back:?} ms, {:?}\n  {}", seen(&made, &got, 15_000, end), history(&made));
    assert!(back.is_some_and(|b| b <= 60_000));
    let steps: Vec<_> = made.told.iter().filter(|(ms, _)| *ms > 10_000).map(|(_, e)| (e.fps, e.max_res)).collect();
    assert!(steps.windows(2).all(|w| w[1] >= w[0]), "it went up and down: {steps:?}");
}

#[test]
fn a_link_that_pauses_keeps_eight_megabits() {
    let mut pauses = [100, 200, 150, 200, 120, 200, 180].into_iter().enumerate().map(|(i, long)| (3_000 + i as u64 * 6_000, long)).peekable();
    let (made, got) = run(FULL, |ms, _, link| {
        if let Some((_, long)) = pauses.next_if(|(when, _)| ms >= *when) {
            link.knobs.pause_ms.store(long, Ordering::Relaxed);
        }
        ms < 42_000
    });
    let all = seen(&made, &got, 0, 42_000);
    println!("pauses: {all:?}, asked {}\n  {}", made.asked, history(&made));
    assert!(made.told.iter().all(|(_, e)| e.kbps >= 8_000), "{}", history(&made));
    assert!(all.missing <= 1.0 && all.stop <= 500, "{all:?}");
}

/// Set so that a fixed 12 Mbit/s does here what it did on the phone's 2.4 GHz Wi-Fi (stage 3.4: 1 frame in 200 missing, typically 16 ms above the
/// fastest, 92 in the slowest twentieth, 232 at worst). That network carries the full picture, so there is no reason to go far down.
#[test]
fn a_busy_wifi_keeps_eight_megabits() {
    let mut pauses = [150, 120, 180, 100].into_iter().enumerate().map(|(i, long)| (5_000 + i as u64 * 9_000, long)).peekable();
    let (made, got) = run(FULL, |ms, _, link| {
        link.knobs.moods_ms.store(90, Ordering::Relaxed);
        link.knobs.way_ms.store(40, Ordering::Relaxed);
        link.knobs.more_queue.store(400, Ordering::Relaxed);
        if let Some((_, long)) = pauses.next_if(|(when, _)| ms >= *when) {
            link.knobs.pause_ms.store(long, Ordering::Relaxed);
        }
        ms < 42_000
    });
    let all = seen(&made, &got, 0, 42_000);
    let mut delays: Vec<_> = got.iter().map(|g| g.arrived_ms - g.sent_ms).collect();
    delays.sort_unstable();
    println!("busy Wi-Fi: {all:?}, p95 {}, asked {}\n  {}", delays[delays.len() * 95 / 100], made.asked, history(&made));
    assert!(made.told.iter().all(|(_, e)| e.kbps >= 8_000), "{}", history(&made));
    assert!(all.missing <= 1.0 && all.stop <= 500, "{all:?}");
}

#[test]
fn what_the_user_fixed_stays_fixed() {
    let fixed = Limits { adapt: false, ..FULL };
    let (made, got) = run(fixed, |ms, _, link| {
        link.kbps(if ms < 3_000 { 0 } else { 3_000 });
        ms < 15_000
    });
    println!("fixed at 12 on 3 Mbit/s: {:?}, asked {}", seen(&made, &got, 8_000, 15_000), made.asked);
    assert_eq!(made.told.len(), 1, "{}", history(&made));
}
