//! A slow or pausing network between the phone and the Mac, on purpose (plan stage 3.5): a UDP relay that runs on the Mac in front of the app's
//! listener. Needs no administrator. The Debug app tells the phone this port when it is started with `LTM_QUIC_OFFER_PORT`.
//!
//!   narrow_link 0.0.0.0:53126 127.0.0.1:53125      then, line by line on stdin:
//!     kbps 3000      no more than 3 Mbit/s from the phone to the Mac (0 = as fast as it goes)
//!     pause 200      nothing moves for 200 ms
//!     loss 2         two packets in a hundred never arrive
//!     busy 90        a busy 2.4 GHz Wi-Fi: up to 90 ms between two turns to send, 40 ms on the way (0 = no more)
//!
//! It answers each line with `ok`, and ends with its stdin. Nothing about the traffic is printed.

#[path = "../tests/common/link.rs"]
mod link;

use std::io::BufRead;
use std::process::ExitCode;
use std::sync::atomic::Ordering;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (Some(listen), Some(Ok(to))) = (args.first(), args.get(1).map(|to| to.parse())) else {
        eprintln!("narrow_link <listen ip:port> <to ip:port>");
        return ExitCode::from(2);
    };
    let link = link::link(listen, to);
    println!("ready");
    for line in std::io::stdin().lock().lines().map_while(Result::ok) {
        let mut words = line.split_whitespace();
        match (words.next(), words.next().and_then(|n| n.parse::<u32>().ok())) {
            (Some("kbps"), Some(n)) => link.kbps(n.into()),
            (Some("pause"), Some(n)) => link.knobs.pause_ms.store(n.into(), Ordering::Relaxed),
            (Some("loss"), Some(n)) => link.knobs.loss.store(n, Ordering::Relaxed),
            (Some("busy"), Some(n)) => {
                link.knobs.moods_ms.store(n, Ordering::Relaxed);
                link.knobs.way_ms.store(if n > 0 { 40 } else { 0 }, Ordering::Relaxed);
                link.knobs.more_queue.store(if n > 0 { 400 } else { 0 }, Ordering::Relaxed);
            }
            _ => {
                println!("?");
                continue;
            }
        }
        println!("ok");
    }
    ExitCode::SUCCESS
}
