//! How much picture the link can carry (plan stage 3.5). Pure: twice a second the caller says what happened to the frames, and gets back how
//! the encoder should work. What is proven against a real, narrowed connection is in `tests/rate.rs`.
//!
//! **Two kinds of slow, and only one of them calls for a smaller picture.** A link that is too NARROW delivers less than the encoder makes, all the
//! time. A link that PAUSES (a busy 2.4 GHz Wi-Fi stands still for 100 to 200 ms now and then) delivers everything, a little later. Making the
//! picture smaller does not shorten a pause; it would only end at the bottom for nothing. So a cut needs two things: trouble (bytes that did not
//! arrive, or a typical frame, not the worst one, that takes longer than in calm times) AND a link that was measured to carry less than is asked
//! of it ([`Carried`]). What arrived in a second is no such measure: while frames are left out the link has nothing to carry.

use std::collections::VecDeque;

/// What the user allows. With `adapt` the other three are the most; without it they are what is used.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    /// The picture's short side.
    pub max_res: u32,
    pub fps: u32,
    pub max_kbps: u32,
    pub adapt: bool,
}

/// How the encoder should work.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncodeAs {
    pub kbps: u32,
    pub fps: u32,
    pub max_res: u32,
}

/// What happened since the last tick.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Window {
    /// How long each frame took that arrived (ms), from the encoder to the Mac's acknowledgement.
    pub delays_ms: Vec<f64>,
    /// Bytes the encoder delivered, the frames that were left out included, and bytes the Mac has.
    pub made: u64,
    pub arrived: u64,
    /// How fast each frame came over (kbit/s), see [`Carried`].
    pub rates: Vec<f64>,
}

/// Measures what the link carries: a frame that had to wait for the one before it arrives as fast as the link can bring it. A frame that did not wait
/// says nothing, unless it took very long: on a busy Wi-Fi it may need 30 ms more whatever its size, and small frames would then make every link look
/// narrow (on the phone that held the picture at 720 on a network that had carried 12 Mbit/s). Some frames are slowed
/// by what nobody counts (the rest of frames that were taken back, a pause), so the faster half of them tells the truth ([`CARRIES`]).
#[derive(Debug)]
pub struct Carried {
    last_arrival: f64,
    /// The shortest way a frame had (ms); creeps up, so an old good moment is forgotten.
    least: f64,
    /// Frames that come in together are one: since when the link was at work on them (ms), and how many bytes they are.
    together: (f64, u64),
    /// They are the newest entry of the window.
    counted: bool,
}

impl Default for Carried {
    fn default() -> Self {
        Self { last_arrival: 0.0, least: f64::MAX, together: (0.0, 0), counted: false }
    }
}

impl Carried {
    /// Smaller frames from now on: they have a shorter way, and the old one would count the wait for an acknowledgement as work.
    pub fn smaller_frames(&mut self) {
        self.least = f64::MAX;
    }

    /// A frame that was sent at `sent` has arrived at `now` (ms on any clock).
    pub fn arrived(&mut self, sent: f64, now: f64, size: u64, window: &mut Window) {
        let delay = now - sent;
        self.least = delay.min(self.least + 0.01);
        window.arrived += size;
        window.delays_ms.push(delay);
        let waited = self.last_arrival > sent + self.least;
        // One acknowledgement may stand for several frames; each for itself would look infinitely fast.
        if waited && now - self.last_arrival < TOGETHER_MS {
            self.together.1 += size;
            if self.counted {
                window.rates.pop();
            }
        } else {
            self.together = (self.last_arrival.max(sent + self.least), size);
        }
        let (since, bytes) = self.together;
        self.counted = waited || now - since > LONG_MS;
        if self.counted {
            window.rates.push(bytes as f64 * 8.0 / (now - since).max(0.01));
        }
        self.last_arrival = now;
    }
}

pub const TICK_MS: u64 = 500;
/// Blurred when much moves, but on a link of 1 Mbit/s every frame arrives; with 1000 half of them did not.
const LOWEST_KBPS: f64 = 600.0;
const LOW_FPS: u32 = 30;
const LOW_RES: u32 = 720;

/// Made and arrived are compared over this many ticks: a pause of 200 ms is then a small part of it.
const SPAN: usize = 3;
/// Less than this part arrived: the link is too narrow.
const ENOUGH: f64 = 0.8;
const TOGETHER_MS: f64 = 3.0;
/// Longer than a Wi-Fi's moods: the size of the frame was the reason.
const LONG_MS: f64 = 80.0;
/// Which of the frames' rates is the link's.
const CARRIES: f64 = 0.6;
/// To this part when nothing arrived for the whole span.
const NOTHING: f64 = 0.15;
/// And this part of what it was measured to carry is asked of it, with room for what is still queued and for key frames.
const SAFE: f64 = 0.8;
/// The quick frames (a quarter of them) take this much longer than in calm times: none gets through without waiting.
const QUICK: f64 = 0.25;
const WAITS_MS: f64 = ACK_MAY_WAIT_MS + 30.0;
/// A QUIC receiver may keep an acknowledgement back for so long (it waits for a second packet). A small frame then seems to take 30 ms instead of 4,
/// depending on whether its packets are even in number, and that is no queue (the rate stopped rising for that reason).
const ACK_MAY_WAIT_MS: f64 = 25.0;
/// A typical frame takes this much longer than in calm times: a queue stands. Less than the second one: it does not.
const QUEUE_MS: f64 = ACK_MAY_WAIT_MS + 40.0;
const CALM_MS: f64 = ACK_MAY_WAIT_MS + 10.0;
const CALM_SPAN: usize = 60;
/// After a cut, calm may be this much slower than before: smaller frames on a narrower link take that long. More is a queue that stands.
const CALM_MAY_GROW_MS: f64 = 35.0;
/// Trouble for so many ticks calls for a cut, whatever the link was measured to carry.
const TOO_LONG: u32 = 2 * SPAN as u32;
/// Up by this much a tick: from the bottom to 1080p60 in about 30 s.
const CLIMB: f64 = 1.04;
/// Close to where it last failed, for so long.
const PROBE: f64 = 1.005;
const KNEE_MS: u64 = 10_000;
/// Back to this part when a climb ends in frames left out.
const TOO_FAR: f64 = 0.7;
/// How long nothing may have gone wrong before the rate rises again; doubled each time a climb fails.
const HOLD_MS: u64 = 2_000;
const LONGEST_HOLD_MS: u64 = 16_000;
/// A change smaller than this is not worth telling the encoder.
const WORTH_IT: f64 = 0.04;

pub struct RateController {
    limits: Limits,
    kbps: f64,
    step: usize,
    told: EncodeAs,
    windows: VecDeque<Window>,
    medians: VecDeque<f64>,
    /// What counted as calm before the last cut.
    calm_before: Option<f64>,
    trouble: u32,
    now_ms: u64,
    bad_at: Option<u64>,
    settling: bool,
    last_typical: Option<f64>,
    hold_ms: u64,
    /// The rate has risen since the last cut.
    climbed: bool,
    /// The rate at which the link last failed.
    knee: Option<f64>,
    /// What the link was found to carry so far, whatever the user allows. None: it never failed.
    found: Option<f64>,
}

impl RateController {
    pub fn new(limits: Limits) -> Self {
        let mut it = Self {
            limits,
            kbps: f64::from(limits.max_kbps),
            step: 0,
            told: EncodeAs { kbps: 0, fps: 0, max_res: 0 },
            windows: VecDeque::new(),
            medians: VecDeque::new(),
            calm_before: None,
            trouble: 0,
            now_ms: 0,
            bad_at: None,
            settling: false,
            last_typical: None,
            hold_ms: HOLD_MS,
            climbed: false,
            knee: None,
            found: None,
        };
        it.told = it.wanted();
        it
    }

    pub fn current(&self) -> EncodeAs {
        self.told
    }

    /// The user chose something else. What the link was found to carry stays known.
    pub fn allow(&mut self, limits: Limits) -> EncodeAs {
        self.limits = limits;
        let top = f64::from(limits.max_kbps);
        self.kbps = match self.found {
            Some(found) if limits.adapt => found.clamp(self.floor(), top),
            _ => top,
        };
        self.step = self.step_for(self.kbps);
        self.told = self.wanted();
        self.told
    }

    /// Every [`TICK_MS`]. `Some` when the encoder is to work differently from now on.
    pub fn tick(&mut self, window: &Window) -> Option<EncodeAs> {
        self.now_ms += TICK_MS;
        if !self.limits.adapt {
            return None;
        }
        // After a cut the queue empties slowly. Cutting again meanwhile would only go too far.
        let typical = (window.delays_ms.len() >= 5).then(|| quantile(&window.delays_ms, 0.5));
        let draining = matches!((self.last_typical, typical), (Some(before), Some(now)) if now < before * 0.85);
        self.last_typical = typical;
        if std::mem::take(&mut self.settling) {
            return None;
        }
        // At the rate where it last failed a frame of this size would take `at_the_knee`. Far less: this is another link now.
        if let (Some(knee), Some(now)) = (self.knee, typical) {
            let at_the_knee = window.arrived as f64 / window.delays_ms.len() as f64 * 8.0 / knee;
            if now < at_the_knee * 0.5 {
                self.knee = None;
                self.hold_ms = HOLD_MS;
            }
        }
        self.windows.push_back(window.clone());
        if self.windows.len() > SPAN {
            self.windows.pop_front();
        }
        let queue = self.queue(&window.delays_ms);
        let sum = |part: fn(&Window) -> f64| self.windows.iter().map(part).sum::<f64>();
        let (made, arrived) = (sum(|w| w.made as f64), sum(|w| w.arrived as f64));
        let rates: Vec<f64> = self.windows.iter().flat_map(|w| w.rates.iter().copied()).collect();
        let carries = (!rates.is_empty()).then(|| quantile(&rates, CARRIES));
        // On a link that is too narrow even the quick frames wait. On a busy Wi-Fi there is always a moment when nothing does.
        let delays: Vec<f64> = self.windows.iter().flat_map(|w| w.delays_ms.iter().copied()).collect();
        let too_narrow = delays.is_empty() || (!self.medians.is_empty() && quantile(&delays, QUICK) > self.calm() + WAITS_MS);
        let asked_for = self.windows.len() as f64 * TICK_MS as f64 * self.kbps / 8.0;

        // Small pictures of a quiet screen say nothing about what the link could carry.
        let missing = self.windows.len() == SPAN && made > asked_for * 0.25 && arrived < made * ENOUGH;
        let queued = queue.is_some_and(|q| q > QUEUE_MS);
        self.trouble = if missing || queued { self.trouble + 1 } else { 0 };
        if self.trouble > 0 && !draining && (too_narrow || self.trouble >= TOO_LONG) {
            // Hardly anything arrives: the measure rests on a few frames, so go down by what is missing as well.
            let at_most = match carries {
                _ if delays.is_empty() => NOTHING,
                Some(_) if self.trouble < TOO_LONG => 0.9,
                _ => (arrived / made.max(1.0) + 0.2).clamp(0.3, 0.7),
            };
            self.cut(carries.map_or(f64::MAX, |kbps| kbps * SAFE).min(self.kbps * at_most));
        } else if self.trouble == 0 && (made == 0.0 || arrived > made * 0.5) && queue.is_none_or(|q| q < CALM_MS) && self.bad_at.is_none_or(|at| self.now_ms - at >= self.hold_ms) {
            self.climb();
        }
        self.tell()
    }

    /// Frames are being left out from now on. When the rate was on its way up that was the reason: back at once, before the encoder makes the key
    /// frame that is needed now, or it is as large as what the link just could not carry. At the top it is a pause like any other (see `tick`).
    pub fn fell_behind(&mut self) -> Option<EncodeAs> {
        if !self.limits.adapt || !self.climbed || self.kbps >= f64::from(self.limits.max_kbps) {
            return None;
        }
        self.cut(self.kbps * TOO_FAR);
        self.tell()
    }

    /// How much longer a typical frame takes than in calm times. None: too few frames to say.
    fn queue(&mut self, delays: &[f64]) -> Option<f64> {
        if delays.len() < 5 {
            return None;
        }
        let median = quantile(delays, 0.5);
        self.medians.push_back(median);
        if self.medians.len() > CALM_SPAN {
            self.medians.pop_front();
        }
        Some(median - self.calm())
    }

    fn calm(&mut self) -> f64 {
        let now = quantile(self.medians.make_contiguous(), 0.1);
        self.calm_before.map_or(now, |before| now.min(before + CALM_MAY_GROW_MS))
    }

    fn cut(&mut self, to: f64) {
        if !self.medians.is_empty() {
            self.calm_before = Some(self.calm());
        }
        self.trouble = 0;
        self.bad_at = Some(self.now_ms);
        if self.kbps > self.floor() {
            // A climb failed again where the last one did: wait longer before the next. Several cuts on the way down are one failure, not many (on the
            // phone they added 20 s to the way back). At the bottom there is nothing to learn.
            let again = self.climbed && self.knee.is_some_and(|knee| (knee * 0.8..knee * 1.25).contains(&self.kbps));
            self.hold_ms = if again { (self.hold_ms * 2).min(LONGEST_HOLD_MS) } else { HOLD_MS };
            self.knee = Some(self.kbps);
        }
        self.climbed = false;
        self.kbps = to.max(self.floor());
        self.found = Some(self.kbps);
        self.step = self.step.max(self.step_for(self.kbps));
        // What was before the cut says nothing about the time after it, and on a narrower link every frame takes longer, queue or not.
        self.windows.clear();
        self.medians.clear();
        self.settling = true;
    }

    fn climb(&mut self) {
        let near_the_knee = self.knee.is_some_and(|knee| (knee * 0.8..knee * 1.1).contains(&self.kbps))
            && self.bad_at.is_some_and(|at| self.now_ms - at < self.hold_ms + KNEE_MS);
        self.kbps = (self.kbps * if near_the_knee { PROBE } else { CLIMB }).min(f64::from(self.limits.max_kbps));
        self.found = self.found.map(|found| found.max(self.kbps));
        self.climbed = true;
        // Up a step only with a fifth to spare, or a rate near the border would turn the encoder over and over.
        if self.step > 0 && self.step_for(self.kbps / 1.2) < self.step {
            self.step -= 1;
        }
    }

    fn tell(&mut self) -> Option<EncodeAs> {
        let wanted = self.wanted();
        let small = (f64::from(wanted.kbps) / f64::from(self.told.kbps) - 1.0).abs() < WORTH_IT && wanted.kbps != self.limits.max_kbps;
        let same_picture = (wanted.fps, wanted.max_res) == (self.told.fps, self.told.max_res);
        if wanted == self.told || (same_picture && small) {
            return None;
        }
        self.told = wanted;
        Some(wanted)
    }

    fn wanted(&self) -> EncodeAs {
        let (max_res, fps) = self.ladder()[self.step];
        EncodeAs { kbps: self.kbps.round() as u32, fps, max_res }
    }

    /// From what the user allows down: first fewer frames, then a smaller picture. Steps that change nothing are left out.
    fn ladder(&self) -> Vec<(u32, u32)> {
        let Limits { max_res, fps, .. } = self.limits;
        let mut steps = vec![(max_res, fps), (max_res, fps.min(LOW_FPS)), (max_res.min(LOW_RES), fps.min(LOW_FPS))];
        steps.dedup();
        steps
    }

    /// The step a rate belongs to: with 12 Mbit/s allowed, 60 frames a second down to 5 and the large picture down to 3.
    fn step_for(&self, kbps: f64) -> usize {
        let top = f64::from(self.limits.max_kbps);
        let ladder = self.ladder();
        let last = ladder.len() - 1;
        // The borders belong to the changes, so a ladder without one of them has one border less.
        let mut borders = Vec::new();
        if self.limits.fps > LOW_FPS {
            borders.push(top * 5.0 / 12.0);
        }
        if self.limits.max_res > LOW_RES {
            borders.push(top * 3.0 / 12.0);
        }
        borders.iter().filter(|border| kbps < **border).count().min(last)
    }

    fn floor(&self) -> f64 {
        (f64::from(self.limits.max_kbps) / 8.0).min(LOWEST_KBPS)
    }
}

fn quantile(values: &[f64], q: f64) -> f64 {
    let mut sorted = values.to_vec();
    sorted.sort_by(f64::total_cmp);
    sorted[((sorted.len() - 1) as f64 * q).round() as usize]
}

#[cfg(test)]
mod tests {
    use super::*;

    const FULL: Limits = Limits { max_res: 1080, fps: 60, max_kbps: 12_000, adapt: true };

    /// A tick in which the encoder made what it was told to and the link carried at most `capacity` kbit/s, each frame taking `delay`.
    fn begun(limits: Limits) -> RateController {
        let mut c = RateController::new(limits);
        for _ in 0..10 {
            tick(&mut c, 50_000, 5.0);
        }
        c
    }

    fn tick(c: &mut RateController, capacity: u32, delay: f64) -> Option<EncodeAs> {
        let made = u64::from(c.current().kbps) * TICK_MS / 8;
        let arrived = made.min(u64::from(capacity) * TICK_MS / 8);
        c.tick(&Window { delays_ms: vec![delay; 15], made, arrived, rates: vec![f64::from(capacity); 15] })
    }

    #[test]
    fn a_link_that_is_wide_enough_changes_nothing() {
        let mut c = RateController::new(FULL);
        assert_eq!(c.current(), EncodeAs { kbps: 12_000, fps: 60, max_res: 1080 });
        for _ in 0..200 {
            assert_eq!(tick(&mut c, 50_000, 12.0), None);
        }
    }

    #[test]
    fn a_narrow_link_is_found_within_two_seconds_and_the_steps_follow_the_rate() {
        for (capacity, fps, max_res) in [(9_000, 60, 1080), (5_000, 30, 1080), (3_000, 30, 720), (1_300, 30, 720)] {
            let mut c = begun(FULL);
            for _ in 0..4 {
                tick(&mut c, capacity, 90.0);
            }
            let now = c.current();
            assert!(now.kbps <= capacity, "{capacity}: {now:?}");
            assert!(now.kbps >= capacity * 7 / 10, "{capacity}: {now:?}");
            assert_eq!((now.fps, now.max_res), (fps, max_res), "{capacity}: {now:?}");
        }
    }

    #[test]
    fn below_the_floor_it_stays_at_the_floor() {
        let mut c = begun(FULL);
        for _ in 0..40 {
            tick(&mut c, 200, 400.0);
        }
        assert_eq!(c.current(), EncodeAs { kbps: 600, fps: 30, max_res: 720 });
    }

    #[test]
    fn a_link_that_pauses_keeps_its_picture() {
        let mut c = RateController::new(FULL);
        for i in 0..240 {
            // Every sixth second 200 ms stand still: a third of the frames come late, and some bytes only in the next tick.
            let pause = i % 12 == 0;
            let made = u64::from(c.current().kbps) * TICK_MS / 8;
            let mut delays = vec![12.0; 20];
            if pause {
                delays.extend([190.0, 170.0, 150.0, 130.0, 110.0, 90.0, 70.0, 50.0, 30.0]);
            }
            let arrived = if pause { made * 7 / 10 } else { made };
            let mut rates = vec![80_000.0; 20];
            rates.extend(pause.then_some(1_000.0));
            c.tick(&Window { delays_ms: delays, made, arrived, rates });
        }
        assert_eq!(c.current().kbps, 12_000);
    }

    #[test]
    fn an_acknowledgement_that_is_kept_back_does_not_stop_the_climb() {
        let mut c = begun(FULL);
        for _ in 0..4 {
            tick(&mut c, 1_000, 300.0);
        }
        let low = c.current().kbps;
        for i in 0..60 {
            tick(&mut c, 50_000, if i % 4 == 0 { 4.0 } else { 30.0 });
        }
        assert!(c.current().kbps > low * 4, "{low} -> {:?}", c.current());
    }

    #[test]
    fn several_cuts_on_the_way_down_do_not_delay_the_way_up() {
        let mut c = begun(FULL);
        // The link gets narrower in small steps, so the rate is cut again and again, each time near the last one.
        for capacity in [2_000, 1_700, 1_450, 1_200, 1_000, 850] {
            for _ in 0..6 {
                tick(&mut c, capacity, 400.0);
            }
        }
        let low = c.current().kbps;
        let waited = (1..60).find(|_| tick(&mut c, 50_000, 5.0).is_some_and(|now| now.kbps > low));
        assert!(waited.is_some_and(|ticks| ticks <= 12), "it rose only after {waited:?} ticks");
    }

    #[test]
    fn a_climb_that_ends_in_frames_left_out_is_taken_back_at_once_and_a_pause_at_the_top_is_not() {
        let mut c = begun(FULL);
        assert_eq!(c.fell_behind(), None);
        for _ in 0..6 {
            tick(&mut c, 2_000, 300.0);
        }
        for _ in 0..20 {
            tick(&mut c, 50_000, 5.0);
        }
        let high = c.current().kbps;
        assert!(c.fell_behind().is_some_and(|now| now.kbps < high * 3 / 4));
        assert_eq!(c.fell_behind(), None, "once per climb");
    }

    #[test]
    fn a_standing_queue_is_worked_off_but_a_delay_on_a_roomy_link_is_not_ours() {
        let mut c = RateController::new(FULL);
        for _ in 0..10 {
            tick(&mut c, 50_000, 10.0);
        }
        for _ in 0..4 {
            // Most frames take long, but some always get through at once: a busy Wi-Fi.
            let made = 12_000 * TICK_MS / 8;
            c.tick(&Window { delays_ms: [vec![10.0; 12], vec![110.0; 18]].concat(), made, arrived: made, rates: vec![9_000.0; 18] });
        }
        assert_eq!(c.current().kbps, 12_000);
        for _ in 0..3 {
            tick(&mut c, 12_500, 100.0);
        }
        assert!((8_000..11_000).contains(&c.current().kbps), "{:?}", c.current());
    }

    #[test]
    fn a_queue_that_stands_since_the_last_cut_is_not_taken_for_calm() {
        let mut c = RateController::new(FULL);
        for _ in 0..10 {
            tick(&mut c, 50_000, 5.0);
        }
        for _ in 0..4 {
            tick(&mut c, 3_000, 100.0);
        }
        let before = c.current().kbps;
        // Everything arrives and the link looks roomy, but each frame takes 200 ms.
        for _ in 0..8 {
            tick(&mut c, 9_000, 200.0);
        }
        assert!(c.current().kbps < before * 8 / 10, "{before} -> {:?}", c.current());
    }

    #[test]
    fn once_the_link_is_wide_again_everything_comes_back_within_a_minute() {
        let mut c = begun(FULL);
        for _ in 0..10 {
            tick(&mut c, 1_500, 300.0);
        }
        assert_eq!(c.current().max_res, 720);
        let (mut full_picture, mut steps) = (None, 0);
        for i in 0..240 {
            if let Some(now) = tick(&mut c, 50_000, 10.0) {
                if (now.max_res, now.fps) == (1080, 60) && full_picture.is_none() {
                    full_picture = Some(i * TICK_MS / 1000);
                }
                steps += 1;
            }
        }
        assert!(full_picture.is_some_and(|s| s <= 60), "{full_picture:?}");
        assert_eq!(c.current().kbps, 12_000);
        assert!(steps < 80, "told the encoder {steps} times");
    }

    #[test]
    fn a_link_that_stays_narrow_is_not_tried_over_and_over() {
        let mut c = begun(FULL);
        let (mut cuts, mut turns, mut before) = (0, 0, c.current());
        for i in 0..600 {
            let delay = if c.current().kbps > 4_000 { 90.0 } else { 20.0 };
            tick(&mut c, 4_000, delay);
            let now = c.current();
            if i > 20 {
                cuts += usize::from(now.kbps < before.kbps);
                turns += usize::from((now.fps, now.max_res) != (before.fps, before.max_res));
            }
            before = now;
        }
        assert!(cuts <= 20, "{cuts} cuts in five minutes");
        assert!(turns <= 10, "the encoder was replaced {turns} times in five minutes");
    }

    #[test]
    fn a_quiet_screen_is_no_reason_to_cut_and_lets_the_rate_recover() {
        let mut c = begun(FULL);
        for _ in 0..6 {
            tick(&mut c, 2_000, 200.0);
        }
        for _ in 0..120 {
            c.tick(&Window::default());
        }
        assert_eq!(c.current(), EncodeAs { kbps: 12_000, fps: 60, max_res: 1080 });
        c.tick(&Window { delays_ms: vec![10.0; 2], made: 3_000, ..Window::default() });
        assert_eq!(c.current().kbps, 12_000);
    }

    #[test]
    fn what_the_link_carries_is_measured_also_while_frames_are_left_out() {
        // 25 KB frames over 3 Mbit/s take 67 ms each. Three are sent together, then nothing for a second.
        let (mut carried, mut window) = (Carried::default(), Window::default());
        carried.arrived(0.0, 5.0, 100, &mut window); // the way itself: 5 ms
        window = Window::default();
        for round in 0..4 {
            let sent = 1_000.0 * f64::from(round + 1);
            for i in 1..=3 {
                carried.arrived(sent, sent + 5.0 + 66.7 * f64::from(i), 25_000, &mut window);
            }
        }
        let kbps = quantile(&window.rates, CARRIES);
        assert!((2_900.0..3_200.0).contains(&kbps), "{kbps}");
        // A Wi-Fi with moods: small frames, none waits for another, each takes up to 30 ms longer than its way.
        window = Window::default();
        for i in 0..30 {
            let sent = 6_000.0 + f64::from(i) * 33.3;
            carried.arrived(sent, sent + 5.0 + f64::from(i * 7 % 30), 5_000, &mut window);
        }
        assert!(window.rates.is_empty(), "{:?}", window.rates);
    }

    #[test]
    fn what_the_user_chose_is_the_most_and_without_adapting_it_is_exact() {
        let mut c = RateController::new(Limits { max_res: 720, fps: 30, max_kbps: 2_500, adapt: true });
        for _ in 0..50 {
            tick(&mut c, 50_000, 10.0);
        }
        assert_eq!(c.current(), EncodeAs { kbps: 2_500, fps: 30, max_res: 720 });
        let fixed = Limits { max_res: 1080, fps: 30, max_kbps: 6_000, adapt: false };
        assert_eq!(c.allow(fixed), EncodeAs { kbps: 6_000, fps: 30, max_res: 1080 });
        for _ in 0..20 {
            assert_eq!(tick(&mut c, 500, 900.0), None);
        }
    }

    #[test]
    fn a_choice_during_a_narrow_link_keeps_what_was_learnt() {
        let mut c = begun(FULL);
        for _ in 0..6 {
            let delay = if c.current().kbps > 4_000 { 90.0 } else { 20.0 };
            tick(&mut c, 4_000, delay);
        }
        let found = c.current().kbps;
        let now = c.allow(Limits { max_kbps: 8_000, ..FULL });
        assert_eq!(now.kbps, found);
        assert_eq!(c.allow(Limits { max_kbps: 2_000, ..FULL }).kbps, 2_000);
        assert_eq!(c.allow(FULL).kbps, found, "not the whole 12 Mbit/s: the link could not carry them");
    }

    #[test]
    fn ladders_without_a_step_have_one_border_less() {
        for (limits, low) in [
            (Limits { max_res: 720, fps: 60, max_kbps: 5_333, adapt: true }, (30, 720)),
            (Limits { max_res: 1080, fps: 30, max_kbps: 6_000, adapt: true }, (30, 720)),
            (Limits { max_res: 480, fps: 24, max_kbps: 1_000, adapt: true }, (24, 480)),
        ] {
            let mut c = begun(limits);
            for _ in 0..40 {
                tick(&mut c, 50, 500.0);
            }
            assert_eq!((c.current().fps, c.current().max_res), low, "{limits:?}");
        }
    }
}
