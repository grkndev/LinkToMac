//! Encoded video frames toward the Mac (plan stage 3.4): the bytes that go in front of a frame, and the rule for when frames are left out.
//! Pure: no stream, no clock (the caller passes the time in milliseconds). The header is the `video` section of
//! `protocol-vectors/quic-control.json`, which the Mac's `VideoStream.swift` reads with the same cases.

use std::collections::BTreeMap;

use crate::channel::QuicChannel;

/// The most picture data one frame may have.
pub const MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;
/// The line with which the Mac asks for a key frame.
pub const KEY_REQUEST: &str = "KEY";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    H264,
    Hevc,
}

impl VideoCodec {
    pub fn number(self) -> u8 {
        match self {
            Self::H264 => 1,
            Self::Hevc => 2,
        }
    }

    pub fn from_number(number: u8) -> Option<Self> {
        match number {
            1 => Some(Self::H264),
            2 => Some(Self::Hevc),
            _ => None,
        }
    }
}

/// What a key frame says about the picture that begins with it. Every key frame carries it, so a new size needs no message of its own that
/// could arrive before or after the frames it is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Picture {
    pub codec: VideoCodec,
    pub width: u16,
    pub height: u16,
}

/// One frame as the encoder delivered it. `picture` is there for a key frame and only then.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameHeader {
    pub channel: QuicChannel,
    pub frame_no: u32,
    pub pts_us: u64,
    pub length: u32,
    pub picture: Option<Picture>,
}

pub fn encode_header(header: &FrameHeader) -> Vec<u8> {
    let mut out = header.channel.header();
    out.push(u8::from(header.picture.is_some()));
    out.extend_from_slice(&header.frame_no.to_be_bytes());
    out.extend_from_slice(&header.pts_us.to_be_bytes());
    out.extend_from_slice(&header.length.to_be_bytes());
    if let Some(picture) = header.picture {
        out.push(picture.codec.number());
        out.extend_from_slice(&picture.width.to_be_bytes());
        out.extend_from_slice(&picture.height.to_be_bytes());
    }
    out
}

/// A frame the Mac does not have yet after this long means the network does not keep up. Measured with 150, 200 and 250 (stage 3.5, `tests/rate.rs`):
/// with 250 a link that only pauses loses nothing, and a narrow one settles sooner, because fewer key frames are asked of it.
pub const LATE_AFTER_MS: u64 = 250;
/// A key frame is ten times as large as the others and may take this long. Meanwhile, and until the frames behind it had their 250 ms after it, nothing
/// is late: taking a slow key frame for trouble asked for the next one, which was just as slow, and so on (stage 3.5).
pub const KEY_LATE_AFTER_MS: u64 = 800;
/// How long an asked-for key frame may take before it is asked for again.
pub const ASK_AGAIN_MS: u64 = 500;

/// What to do with a frame the encoder just delivered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    /// The frame's number, spent even when it is left out: that is how the Mac sees the gap.
    pub frame_no: u32,
    pub send: bool,
    /// Frames on their way that nobody needs any more: take their streams back.
    pub abandon: Vec<u32>,
    /// From this frame on they are left out.
    pub fell_behind: bool,
}

/// Keeps the picture from falling further and further behind (plan stage 3.4, decision 1). Frames go out as they come until the oldest one the
/// Mac has not acknowledged is [`LATE_AFTER_MS`] old. Then everything up to the next key frame is left out, and a key frame is asked for.
///
/// A key frame is never left out, and while one is on its way no other is asked for: on a slow link each new one would only push the last
/// one back, and none would ever arrive.
#[derive(Debug, Default)]
pub struct DropPolicy {
    next: u32,
    /// Sent and not acknowledged: number → (when, key frame).
    in_flight: BTreeMap<u32, (u64, bool)>,
    /// When the newest key frame that arrived did so.
    key_arrived: u64,
    dropping: bool,
    /// A key frame is wanted and was not delivered by the encoder yet.
    wanted: bool,
    asked_at: Option<u64>,
    left_out: u64,
}

impl DropPolicy {
    pub fn offer(&mut self, now_ms: u64, key: bool) -> Offer {
        let frame_no = self.next;
        self.next = self.next.wrapping_add(1);
        let (mut abandon, mut fell_behind) = (Vec::new(), false);
        if key {
            self.dropping = false;
            self.wanted = false;
            self.asked_at = None;
        } else if !self.dropping && self.is_late(now_ms) {
            self.dropping = true;
            self.wanted = true;
            fell_behind = true;
            abandon = self.in_flight.iter().filter(|(_, (_, key))| !key).map(|(number, _)| *number).collect();
            self.in_flight.retain(|_, (_, key)| *key);
            self.left_out += abandon.len() as u64;
        }
        let send = !self.dropping;
        if send {
            self.in_flight.insert(frame_no, (now_ms, key));
        } else {
            self.left_out += 1;
        }
        Offer { frame_no, send, abandon, fell_behind }
    }

    /// The Mac has all of this frame (or its stream is over for another reason).
    pub fn done(&mut self, frame_no: u32, now_ms: u64) {
        if let Some((_, true)) = self.in_flight.remove(&frame_no) {
            self.key_arrived = now_ms;
        }
    }

    fn is_late(&self, now_ms: u64) -> bool {
        let limit = if self.key_under_way() { KEY_LATE_AFTER_MS } else { LATE_AFTER_MS };
        self.in_flight.values().any(|(sent, _)| now_ms.saturating_sub((*sent).max(self.key_arrived)) > limit)
    }

    /// The Mac asked: it has just begun to look, or something it needs is missing. A key frame that is under way is the answer already; if it
    /// is not enough the Mac asks again.
    pub fn peer_asked(&mut self) {
        self.wanted |= !self.key_under_way();
    }

    fn key_under_way(&self) -> bool {
        self.in_flight.values().any(|(_, key)| *key)
    }

    /// True when the encoder is to be asked for a key frame now. Call it after every change and every [`Self::waits`] milliseconds.
    pub fn ask_now(&mut self, now_ms: u64) -> bool {
        let asked_lately = self.asked_at.is_some_and(|at| now_ms.saturating_sub(at) < ASK_AGAIN_MS);
        if !self.wanted || self.key_under_way() || asked_lately {
            return false;
        }
        self.asked_at = Some(now_ms);
        true
    }

    /// While a key frame is wanted `ask_now` must be looked at again, even if nothing happens (a still screen delivers no frame).
    pub fn is_waiting(&self) -> bool {
        self.wanted
    }

    /// How many frames were left out since the start, the abandoned ones included.
    pub fn left_out(&self) -> u64 {
        self.left_out
    }
}

/// Older frames first, and all of them before a file (priority 0) that is sent at the same time. Wraps after two billion frames, a year.
pub fn priority(frame_no: u32) -> i32 {
    i32::MAX - 1 - (frame_no & 0x3fff_ffff) as i32
}

/// Above every frame: a request or an ending must not wait behind a picture.
pub const SESSION_PRIORITY: i32 = i32::MAX;

#[cfg(test)]
mod tests {
    use super::*;

    fn sent(policy: &mut DropPolicy, now: u64, key: bool) -> u32 {
        let offer = policy.offer(now, key);
        assert!(offer.send && offer.abandon.is_empty(), "{offer:?}");
        offer.frame_no
    }

    #[test]
    fn everything_goes_while_the_mac_keeps_up() {
        let mut p = DropPolicy::default();
        for i in 0..600u32 {
            let now = u64::from(i) * 16;
            assert_eq!(sent(&mut p, now, i == 0), i);
            if i >= 5 {
                p.done(i - 5, now); // 80 ms behind, all the time
            }
            assert!(!p.ask_now(now));
        }
        assert_eq!(p.left_out(), 0);
    }

    #[test]
    fn exactly_the_limit_still_goes_and_one_more_does_not() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        p.done(0, 0);
        sent(&mut p, 1000, false);
        sent(&mut p, 1000 + LATE_AFTER_MS, false);
        let late = p.offer(1000 + LATE_AFTER_MS + 1, false);
        assert_eq!(late, Offer { frame_no: 3, send: false, abandon: vec![1, 2], fell_behind: true });
        assert_eq!(p.left_out(), 3);
    }

    #[test]
    fn a_link_that_stalls_drops_until_the_key_frame_and_numbers_go_on() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        p.done(0, 0);
        for i in 1..=10 {
            sent(&mut p, i * 16, false);
        }
        assert!(!p.offer(300, false).send);
        assert!(p.ask_now(300), "nothing of a key frame is under way: ask at once");
        assert!(!p.ask_now(310), "once");
        for i in 0..5 {
            assert!(!p.offer(316 + i * 16, false).send);
        }
        let key = p.offer(400, true);
        assert_eq!(key, Offer { frame_no: 17, send: true, abandon: vec![], fell_behind: false });
        assert!(!p.is_waiting());
        assert!(p.offer(416, false).send, "after the key frame the picture goes on");
    }

    #[test]
    fn a_still_screen_does_not_make_the_next_frame_late() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        p.done(0, 0);
        assert!(p.offer(60_000, false).send);
    }

    #[test]
    fn a_key_frame_is_never_dropped_and_is_not_abandoned() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        sent(&mut p, 16, false);
        assert!(p.offer(KEY_LATE_AFTER_MS, false).send, "a key frame may take long");
        let late = p.offer(KEY_LATE_AFTER_MS + 1, false);
        assert_eq!(late.abandon, vec![1, 2], "the key frame stays on its way");
        assert!(!p.ask_now(KEY_LATE_AFTER_MS + 1), "one is under way: another would only push it back");
        assert!(p.is_waiting());
        p.done(0, 890);
        assert!(p.ask_now(900), "it arrived, but deltas were lost after it");
        assert!(p.offer(950, true).send);
    }

    #[test]
    fn what_waited_behind_a_slow_key_frame_gets_its_time_after_it() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        for i in 1..=12 {
            sent(&mut p, i * 33, false);
        }
        p.done(0, 420);
        assert!(p.offer(430, false).send && p.offer(420 + LATE_AFTER_MS, false).send);
        assert!(!p.offer(421 + LATE_AFTER_MS, false).send, "but no more than that");
    }

    #[test]
    fn an_unanswered_question_is_asked_again() {
        let mut p = DropPolicy::default();
        p.peer_asked();
        assert!(p.ask_now(0));
        assert!(!p.ask_now(ASK_AGAIN_MS - 1));
        assert!(p.ask_now(ASK_AGAIN_MS));
        p.offer(600, true);
        assert!(!p.ask_now(5000), "answered");
    }

    #[test]
    fn a_key_frame_under_way_answers_every_question_of_the_mac() {
        let mut p = DropPolicy::default();
        sent(&mut p, 0, true);
        for now in [10, 110, 210] {
            p.peer_asked();
            assert!(!p.ask_now(now));
        }
        p.done(0, 0);
        assert!(!p.ask_now(220), "it was the answer");
        p.peer_asked();
        assert!(p.ask_now(230), "not enough: the Mac asks again");
    }

    #[test]
    fn the_numbers_wrap() {
        let mut p = DropPolicy { next: u32::MAX, ..Default::default() };
        assert_eq!(p.offer(0, true).frame_no, u32::MAX);
        assert_eq!(p.offer(1, false).frame_no, 0);
    }

    #[test]
    fn older_frames_first_and_files_last() {
        assert!(SESSION_PRIORITY > priority(0));
        assert!(priority(0) > priority(1));
        assert!(priority(1_000_000) > 0);
        assert!(priority(u32::MAX) > 0);
    }
}
