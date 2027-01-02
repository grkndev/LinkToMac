//! A small QUIC client for the Mac's session server (plan stage 1.6): proves the listener without a phone.
//!
//!   echo_client --addr 127.0.0.1:53125 --fp <64 hex> --tok <43 chars base64url> --scenario <name> [--count N] [--wait SECS] [--expect-block]
//!
//! The wire format is the one stage 1.7's real client will speak: the first bidirectional stream carries the 32 raw token bytes
//! (no type byte); the server answers `OK\n`, or `NO\n` + FIN when it refuses. After `OK` the debug `echo` kind echoes every line of the
//! session stream and every datagram, answers `COUNT\n` with `COUNT <finished uni streams>\n`, and sends `END\n` when it ends the session.
//! Other streams start with their channel's varint (1 file, 2 screen, 3 camera).
//!
//! Scenarios (one `RESULT <name> PASS|FAIL <ms>ms <detail>` line each; exit 0 only on PASS):
//!   happy        correct fp + tok: OK, session lines echoed, one datagram echoed
//!   early-datagram  a datagram sent BEFORE the token is dropped (no echo), one sent after it is echoed (stage 0.4 finding 11)
//!   wrong-tok    last token byte flipped: `NO` within 1 s, then this client closes the connection itself
//!   wrong-fp     fingerprint flipped: the TLS handshake is refused
//!   streams      --count N short uni streams; none may block and COUNT must report N (with --expect-block: the sender MUST stall)
//!   chatter      one echoed line per second for --wait SECS (default 6), then silence: `END` must follow 2.5-4.5 s after the last echoed line
//!                (meant for a server with a 3 s idle limit: traffic must keep the session alive, silence must end it)
//!   idle         authenticate and stay silent: the server ends the session with `END` after about 30 s (--wait SECS, default 40)
//!   hold         authenticate and wait up to --wait SECS (default 15) for `END` (the Mac ended the session)
//!   linger       authenticate, then stay connected and never read the session stream for --wait SECS (default 8), then close
//!   second-conn  a second connection with the SAME token must not get `OK`
//!   file         (stage 2.4) sends the Mac ONE file over a new bidirectional stream: --size N bytes (default 1 MiB) of the test pattern
//!                `(i*31+7)%251`, --id (default 0a1b2c3d), --name (default test.bin), --expect ok|<code> (default ok; a code is one of
//!                space busy bad-id write too-many bad-header size: the Mac must refuse with exactly that). Prints `have=<n> bytes=<n>` on ok.
//!   file-many    (stage 2.4) three files at once: the first two headers get a `have`, the third is refused `too-many`; the first two then finish `ok`
//!   frame-cut  three encoded frames, the second taken back half way (stage 3.4): the Mac asks for a key frame within a second
//!   file-cut     (stage 2.4) sends half of --size N (default 8 MiB) and then closes the CONNECTION (not the stream): the Mac must keep what it got
//!                (a `.qpart` to resume from), free its slot and save nothing
//!   file-stall   (stage 2.4) --size N (default 1 MiB): header, a third of the body, then NOTHING for --wait SECS (default 5), then the rest: the
//!                transfer must finish ok even when the session's idle limit is shorter than the pause (a transfer in progress is not idle).
//!                With --expect <code> (stage 2.9) the Mac must refuse with it DURING the pause (it cancelled); the rest is never sent
//!   file-short   (stage 2.4) the header says --size N (default 100000) but only N-1 bytes follow before the stream is closed: the Mac must answer `size`
//!   recv         (stage 2.5) the PHONE's side of a file the Mac sends: waits (--wait SECS, default 20) for a file stream, holds --have N bytes
//!                already (default 0, a resume), receives the rest and checks it against the test pattern. --expect ok (default) | a code
//!                (the phone refuses the file with it) | broken (the Mac drops the stream: this must see the stream break). --delay SECS
//!                waits that long before answering the header. --refuse-at N (stage 2.9): takes N bytes of the body and THEN refuses with the
//!                --expect code (what a full disk or the Cancel button does): the Mac must report that refusal, not a lost connection. Prints `have=<n> bytes=<n> size=<n>` on ok.
//!
//! Not part of the Android library: an example, built only with `cargo build --example echo_client`.

use std::net::SocketAddr;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use quic_core::channel::QuicChannel;
use quic_core::file::{
    classify_incoming, encode_header, message_length, parse_have, parse_result, pattern_byte, receive_file, refuse, send_file, FinalResult, HaveResult, Header, Incoming, PatternReader,
    ReceiveError, Refusal, SendError, WireError,
};
use quic_core::params::decode_token;
use quic_core::pin::{client_config, parse_fingerprint_hex, FINGERPRINT_LEN, SERVER_NAME};
use quic_core::video::{encode_header as encode_frame_header, FrameHeader, Picture, VideoCodec, KEY_REQUEST};
use tokio::time::timeout;

type Res<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[derive(Debug, Default)]
struct Args {
    addr: Option<SocketAddr>,
    fp: Option<[u8; FINGERPRINT_LEN]>,
    tok: Option<[u8; 32]>,
    scenario: String,
    count: u32,
    wait: Option<u64>,
    expect_block: bool,
    size: Option<u64>,
    id: Option<String>,
    name: Option<String>,
    expect: Option<String>,
    have: Option<u64>,
    delay: Option<u64>,
    refuse_at: Option<u64>,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args { scenario: "happy".into(), ..Args::default() };
    let mut it = std::env::args().skip(1);
    while let Some(flag) = it.next() {
        if flag == "--expect-block" {
            args.expect_block = true;
            continue;
        }
        let value = it.next().ok_or(format!("{flag} needs a value"))?;
        match flag.as_str() {
            "--addr" => args.addr = Some(value.parse().map_err(|e| format!("--addr: {e}"))?),
            "--fp" => args.fp = Some(parse_fingerprint_hex(&value).map_err(|e| format!("--fp: {e:?}"))?),
            "--tok" => args.tok = Some(decode_token(&value).map_err(|e| e.to_string())?),
            "--scenario" => args.scenario = value,
            "--count" => args.count = value.parse().map_err(|e| format!("--count: {e}"))?,
            "--wait" => args.wait = Some(value.parse().map_err(|e| format!("--wait: {e}"))?),
            "--size" => args.size = Some(value.parse().map_err(|e| format!("--size: {e}"))?),
            "--id" => args.id = Some(value),
            "--name" => args.name = Some(value),
            "--expect" => args.expect = Some(value),
            "--have" => args.have = Some(value.parse().map_err(|e| format!("--have: {e}"))?),
            "--delay" => args.delay = Some(value.parse().map_err(|e| format!("--delay: {e}"))?),
            "--refuse-at" => args.refuse_at = Some(value.parse().map_err(|e| format!("--refuse-at: {e}"))?),
            other => return Err(format!("unknown flag {other}")),
        }
    }
    Ok(args)
}

async fn connect(addr: SocketAddr, fp: &[u8]) -> Res<(quinn::Endpoint, quinn::Connection)> {
    let mut endpoint = quinn::Endpoint::client("0.0.0.0:0".parse()?)?;
    endpoint.set_default_client_config(client_config(fp)?);
    let conn = endpoint.connect(addr, SERVER_NAME)?.await?;
    Ok((endpoint, conn))
}

async fn read_line(recv: &mut quinn::RecvStream, buf: &mut Vec<u8>) -> Res<String> {
    loop {
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = buf.drain(..=pos).collect();
            return Ok(String::from_utf8_lossy(&line[..line.len() - 1]).into_owned());
        }
        match recv.read_chunk(4096, true).await? {
            Some(chunk) => buf.extend_from_slice(&chunk.bytes),
            None => return Err("session stream closed before a full line".into()),
        }
    }
}

struct Session {
    conn: quinn::Connection,
    endpoint: quinn::Endpoint,
    send: quinn::SendStream,
    recv: quinn::RecvStream,
    lines: Vec<u8>,
}

/// Connects, writes the token on the first bidi stream and returns the server's first line with the open streams.
async fn open(addr: SocketAddr, fp: &[u8], tok: &[u8; 32]) -> Res<(Session, String)> {
    let (endpoint, conn) = connect(addr, fp).await?;
    let (mut send, mut recv) = conn.open_bi().await?;
    send.write_all(tok).await?;
    let mut lines = Vec::new();
    let first = read_line(&mut recv, &mut lines).await?;
    Ok((Session { conn, endpoint, send, recv, lines }, first))
}

async fn authenticate(addr: SocketAddr, fp: &[u8], tok: &[u8; 32]) -> Res<Session> {
    let (session, first) = open(addr, fp, tok).await?;
    if first != "OK" {
        return Err(format!("the server answered {first:?}, expected OK").into());
    }
    Ok(session)
}

/// Closes the connection and gives the endpoint a moment to actually put the CONNECTION_CLOSE on the wire: a process that exits right
/// after `close()` would leave the peer waiting for a connection that is already gone (the phone's process keeps running, this one ends).
async fn shutdown(conn: &quinn::Connection, endpoint: &quinn::Endpoint, code: u32, reason: &[u8]) {
    conn.close(code.into(), reason);
    let _ = timeout(Duration::from_secs(2), endpoint.wait_idle()).await;
}

async fn happy(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let mut s = authenticate(addr, &fp, &tok).await?;
    for i in 0..5 {
        let line = format!("ping-{i}-{}", "x".repeat(i * 100));
        s.send.write_all(format!("{line}\n").as_bytes()).await?;
        let back = timeout(Duration::from_secs(3), read_line(&mut s.recv, &mut s.lines)).await??;
        if back != line {
            return Err(format!("line {i} came back as {back:?}").into());
        }
    }
    let datagram: Vec<u8> = (0..300u32).map(|i| (i * 7 % 251) as u8).collect();
    s.conn.send_datagram(datagram.clone().into())?;
    let back = timeout(Duration::from_secs(3), s.conn.read_datagram()).await??;
    if back.as_ref() != datagram.as_slice() {
        return Err(format!("datagram came back with {} bytes, sent {}", back.len(), datagram.len()).into());
    }
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    Ok("OK, 5 session lines and 1 datagram echoed".into())
}

/// A datagram can overtake the stream message that authorises it (stage 0.4 finding 11), so the server drops everything that arrives
/// before the token has been accepted. The early one must never come back; the late one must.
async fn early_datagram(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let (endpoint, conn) = connect(addr, &fp).await?;
    conn.send_datagram(b"early".to_vec().into())?;
    match timeout(Duration::from_millis(1200), conn.read_datagram()).await {
        Err(_) => {} // nothing came back: dropped, as intended
        Ok(Ok(d)) => return Err(format!("a datagram arrived before the token: {} bytes {:?}", d.len(), String::from_utf8_lossy(&d)).into()),
        Ok(Err(e)) => return Err(format!("the connection died after a datagram sent before the token: {e}").into()),
    }
    let (mut send, mut recv) = conn.open_bi().await?;
    send.write_all(&tok).await?;
    let mut lines = Vec::new();
    let first = read_line(&mut recv, &mut lines).await?;
    if first != "OK" {
        return Err(format!("the server answered {first:?}, expected OK").into());
    }
    conn.send_datagram(b"late".to_vec().into())?;
    let back = timeout(Duration::from_secs(3), conn.read_datagram()).await??;
    if back.as_ref() != b"late" {
        return Err(format!("expected the late datagram back, got {} bytes", back.len()).into());
    }
    shutdown(&conn, &endpoint, 0, b"done").await;
    Ok("early datagram dropped, late datagram echoed".into())
}

async fn wrong_tok(args: &Args) -> Res<String> {
    let (addr, fp, mut tok) = need(args)?;
    tok[31] ^= 0x01;
    let started = Instant::now();
    let (s, first) = timeout(Duration::from_secs(3), open(addr, &fp, &tok)).await??;
    let elapsed = started.elapsed();
    if first != "NO" {
        return Err(format!("expected NO, got {first:?}").into());
    }
    if elapsed > Duration::from_secs(1) {
        return Err(format!("NO took {} ms (limit 1000)", elapsed.as_millis()).into());
    }
    // The server cannot close the connection for us (Network.framework): the client leaves by itself.
    shutdown(&s.conn, &s.endpoint, 1, b"refused").await;
    Ok(format!("NO after {} ms, client closed", elapsed.as_millis()))
}

async fn wrong_fp(args: &Args) -> Res<String> {
    let (addr, mut fp, _tok) = need(args)?;
    fp[0] ^= 0x01;
    match timeout(Duration::from_secs(5), connect(addr, &fp)).await {
        Ok(Ok(_)) => Err("connected with the wrong fingerprint".into()),
        Ok(Err(e)) => Ok(format!("handshake refused: {e}")),
        Err(_) => Err("the handshake neither finished nor failed within 5 s".into()),
    }
}

async fn streams(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let n = args.count.max(1);
    let mut s = authenticate(addr, &fp, &tok).await?;
    let mut opened = 0u32;
    let mut blocked_at = None;
    let mut handles = Vec::new();
    for i in 0..n {
        match timeout(Duration::from_secs(3), s.conn.open_uni()).await {
            Ok(Ok(mut stream)) => {
                handles.push(tokio::spawn(async move {
                    // channel 2 (screen) and a short body; the server drains it and counts it
                    let _ = stream.write_all(&[0x02, 1, 2, 3, 4, 5, 6, 7, 8]).await;
                    let _ = stream.finish();
                }));
                opened += 1;
                if handles.len() >= 200 {
                    for h in handles.drain(..) {
                        h.await?;
                    }
                }
            }
            Ok(Err(e)) => return Err(format!("open_uni #{i} failed: {e}").into()),
            Err(_) => {
                blocked_at = Some(i);
                break;
            }
        }
    }
    for h in handles.drain(..) {
        h.await?;
    }
    if args.expect_block {
        return match blocked_at {
            Some(at) => Ok(format!("stalled at stream {at} as expected ({opened} opened)")),
            None => Err(format!("expected the sender to stall but all {opened} streams opened").into()),
        };
    }
    if let Some(at) = blocked_at {
        return Err(format!("open_uni blocked at stream {at} (no credit)").into());
    }
    // The server counts a stream when it has read it to the end: poll until it has seen them all.
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut last = String::new();
    while Instant::now() < deadline {
        s.send.write_all(b"COUNT\n").await?;
        last = timeout(Duration::from_secs(3), read_line(&mut s.recv, &mut s.lines)).await??;
        if last == format!("COUNT {opened}") {
            shutdown(&s.conn, &s.endpoint, 0, b"done").await;
            return Ok(format!("{opened} uni streams opened and counted"));
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Err(format!("the server never reported {opened} streams (last answer {last:?})").into())
}

async fn chatter(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let mut s = authenticate(addr, &fp, &tok).await?;
    let lines = args.wait.unwrap_or(6);
    let mut last_echo = Instant::now();
    for i in 0..lines {
        let line = format!("tick-{i}");
        s.send.write_all(format!("{line}\n").as_bytes()).await?;
        let back = timeout(Duration::from_secs(2), read_line(&mut s.recv, &mut s.lines))
            .await
            .map_err(|_| format!("session ended or silent at line {i}"))??;
        if back != line {
            return Err(format!("line {i} came back as {back:?} (END before the silence?)").into());
        }
        last_echo = Instant::now();
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    let line = timeout(Duration::from_secs(8), read_line(&mut s.recv, &mut s.lines)).await.map_err(|_| "no END after the silence")??;
    let gap = last_echo.elapsed().as_secs_f64();
    if line != "END" || !(2.5..=4.5).contains(&gap) {
        return Err(format!("expected END 2.5-4.5 s after the last line, got {line:?} after {gap:.1} s").into());
    }
    shutdown(&s.conn, &s.endpoint, 0, b"ended").await;
    Ok(format!("{lines} lines kept the session alive, END {gap:.1} s after the last echoed line"))
}

async fn idle(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let mut s = authenticate(addr, &fp, &tok).await?;
    let started = Instant::now();
    let limit = Duration::from_secs(args.wait.unwrap_or(40));
    let line = timeout(limit, read_line(&mut s.recv, &mut s.lines)).await.map_err(|_| "no END within the wait")??;
    let secs = started.elapsed().as_secs_f64();
    if line != "END" {
        return Err(format!("expected END, got {line:?}").into());
    }
    if !(29.0..=34.0).contains(&secs) {
        return Err(format!("END after {secs:.1} s (expected about 30)").into());
    }
    shutdown(&s.conn, &s.endpoint, 0, b"ended").await;
    Ok(format!("END after {secs:.1} s"))
}

async fn hold(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let mut s = authenticate(addr, &fp, &tok).await?;
    let started = Instant::now();
    let limit = Duration::from_secs(args.wait.unwrap_or(15));
    let line = timeout(limit, read_line(&mut s.recv, &mut s.lines)).await.map_err(|_| "no END within the wait")??;
    if line != "END" {
        return Err(format!("expected END, got {line:?}").into());
    }
    shutdown(&s.conn, &s.endpoint, 0, b"ended").await;
    Ok(format!("END after {} ms", started.elapsed().as_millis()))
}

async fn linger(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let s = authenticate(addr, &fp, &tok).await?;
    // Deliberately not reading anything: the connection stays up whatever the server does with its side.
    tokio::time::sleep(Duration::from_secs(args.wait.unwrap_or(8))).await;
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    Ok("stayed connected".into())
}

async fn second_conn(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let first = authenticate(addr, &fp, &tok).await?;
    let outcome = match timeout(Duration::from_secs(3), open(addr, &fp, &tok)).await {
        Ok(Ok((_second, reply))) if reply == "OK" => Err("the second connection with the same token got OK".into()),
        Ok(Ok((second, reply))) => {
            shutdown(&second.conn, &second.endpoint, 1, b"refused").await;
            Ok(format!("second connection answered {reply:?}"))
        }
        Ok(Err(e)) => Ok(format!("second connection failed: {e}")),
        Err(_) => Ok("second connection got no OK within 3 s".to_string()),
    };
    shutdown(&first.conn, &first.endpoint, 0, b"done").await;
    outcome
}

// ---------------------------------------------------------------- files (stage 2.4)

fn file_header(args: &Args, size: u64) -> Header {
    Header {
        dir: None,
        id: args.id.clone().unwrap_or_else(|| "0a1b2c3d".into()),
        mime: "application/octet-stream".into(),
        mtime: 1_700_000_000,
        name: args.name.clone().unwrap_or_else(|| "test.bin".into()),
        size,
    }
}

/// One complete `u16 BE length ‖ JSON` message.
async fn read_msg(recv: &mut quinn::RecvStream) -> Res<Vec<u8>> {
    let mut length = [0u8; 2];
    recv.read_exact(&mut length).await?;
    let total = message_length(&length).ok_or("no length")?;
    let mut message = length.to_vec();
    message.resize(total, 0);
    recv.read_exact(&mut message[2..]).await?;
    Ok(message)
}

fn code_word(code: WireError) -> &'static str {
    code.wire()
}

/// The `--expect` check shared by the scenarios: `ok`, or the refusal the Mac must have sent.
fn matches_expectation(expect: &str, result: &Result<quic_core::file::Sent, SendError>) -> bool {
    match (expect, result) {
        ("ok", Ok(_)) => true,
        (word, Err(SendError::Refused(Refusal::Known(code)))) => code_word(*code) == word,
        _ => false,
    }
}

async fn file(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let size = args.size.unwrap_or(1_048_576);
    let expect = args.expect.clone().unwrap_or_else(|| "ok".into());
    let s = authenticate(addr, &fp, &tok).await?;
    let (mut send, mut recv) = s.conn.open_bi().await?;
    let header = file_header(args, size);
    let result = send_file(&mut send, &mut recv, &header, &mut PatternReader::new(size)).await;
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    if !matches_expectation(&expect, &result) {
        return Err(format!("expected {expect}, got {result:?}").into());
    }
    Ok(match result {
        Ok(sent) => format!("ok have={} bytes={}", sent.have, sent.bytes_written),
        Err(_) => format!("refused as expected ({expect})"),
    })
}

/// A disk that takes `left` bytes and then never finishes the next write; `full` says when.
struct StallAfter {
    left: u64,
    full: tokio::sync::mpsc::UnboundedSender<()>,
}

impl tokio::io::AsyncWrite for StallAfter {
    fn poll_write(mut self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        if self.left == 0 {
            let _ = self.full.send(());
            return std::task::Poll::Pending;
        }
        let n = buf.len().min(usize::try_from(self.left).unwrap_or(usize::MAX));
        self.left -= n as u64;
        std::task::Poll::Ready(Ok(n))
    }
    fn poll_flush(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(Ok(()))
    }
    fn poll_shutdown(self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::task::Poll::Ready(Ok(()))
    }
}

async fn recv(args: &Args) -> Res<String> {
    use std::sync::{Arc, Mutex};
    let (addr, fp, tok) = need(args)?;
    let have = args.have.unwrap_or(0);
    let expect = args.expect.clone().unwrap_or_else(|| "ok".into());
    let refuse_code = WireError::from_wire(&expect);
    let delay = Duration::from_secs(args.delay.unwrap_or(0));
    let s = authenticate(addr, &fp, &tok).await?;
    // Network.framework reserves a byte-less server-initiated stream first (plan 2.2, item 7): `Ignored`, skipped like the real client does.
    let deadline = Instant::now() + Duration::from_secs(args.wait.unwrap_or(20));
    let (mut send, mut recv, seed) = loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let (send, mut recv) = timeout(left, s.conn.accept_bi()).await??;
        match classify_incoming(&mut recv, Duration::from_secs(2)).await {
            Incoming::File(seed) => break (send, recv, seed),
            Incoming::Ignored => continue,
            Incoming::Other(_) => return Err("the stream the Mac opened is not a file stream".into()),
        }
    };
    if let Some(at) = args.refuse_at {
        let code = refuse_code.ok_or("--refuse-at needs --expect <code>")?;
        let (full, mut is_full) = tokio::sync::mpsc::unbounded_channel();
        let body = StallAfter { left: at, full };
        {
            let accept = move |_: Header| async move { Ok((have, body)) };
            let receiving = receive_file(&mut recv, &mut send, &seed, accept, |_: StallAfter, _: Header| async { Ok(()) });
            tokio::select! {
                early = receiving => return Err(format!("the transfer ended before {at} bytes: {early:?}").into()),
                _ = is_full.recv() => {}
            }
        }
        let _ = refuse::<_, ()>(&mut send, code).await;
        // As the real client: the sender gets a moment to read the answer before its stream is stopped.
        let stopped = matches!(timeout(Duration::from_secs(1), recv.received_reset()).await, Ok(Ok(Some(_))));
        drop(recv);
        tokio::time::sleep(Duration::from_millis(500)).await;
        shutdown(&s.conn, &s.endpoint, 0, b"done").await;
        return Ok(format!("refused in the middle ({expect}), reset seen: {stopped}"));
    }
    type Kept = Arc<Mutex<Option<(Vec<u8>, Header)>>>;
    let kept: Kept = Arc::new(Mutex::new(None));
    let out = Arc::clone(&kept);
    let result = receive_file(
        &mut recv,
        &mut send,
        &seed,
        move |_: Header| async move {
            tokio::time::sleep(delay).await;
            refuse_code.map_or(Ok((have, Vec::<u8>::new())), Err)
        },
        move |bytes: Vec<u8>, header: Header| async move {
            *out.lock().unwrap() = Some((bytes, header));
            Ok(())
        },
    )
    .await;
    // The real phone keeps the session open; closing the connection at once would cut the receipt off before the Mac has read it.
    if expect != "broken" {
        tokio::time::sleep(Duration::from_millis(1500)).await;
    }
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    match (expect.as_str(), result) {
        ("broken", Err(ReceiveError::Io(_))) => Ok("the stream broke as expected".into()),
        ("broken", other) => Err(format!("expected a broken stream, got {other:?}").into()),
        (_, Err(ReceiveError::Refused(code))) if refuse_code == Some(code) => Ok(format!("refused as expected ({expect})")),
        (_, Err(e)) => Err(format!("receiving failed: {e:?}").into()),
        (_, Ok(received)) => {
            if refuse_code.is_some() {
                return Err(format!("expected a refusal ({expect}) but the file was received").into());
            }
            let (body, header) = kept.lock().unwrap().take().ok_or("nothing was kept")?;
            let want: Vec<u8> = (have..header.size).map(pattern_byte).collect();
            if body != want {
                return Err(format!("the body does not match the pattern ({} bytes, wanted {})", body.len(), want.len()).into());
            }
            Ok(format!("ok have={} bytes={} size={} name={}", received.have, received.bytes_received, header.size, header.name))
        }
    }
}

async fn file_many(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let s = authenticate(addr, &fp, &tok).await?;
    let size = 5_000u64;
    let mut streams = Vec::new();
    for i in 0..3 {
        let (mut send, mut recv) = s.conn.open_bi().await?;
        let mut header = file_header(args, size);
        header.id = format!("0000000{i}");
        header.name = format!("many-{i}.bin");
        send.write_all(&encode_header(&header)).await?;
        let answer = timeout(Duration::from_secs(5), read_msg(&mut recv)).await??;
        streams.push((send, recv, parse_have(&answer, size)));
    }
    let first_two_ok = streams[..2].iter().all(|(_, _, a)| *a == HaveResult::Have(0));
    let third_refused = streams[2].2 == HaveResult::Refused(Refusal::Known(WireError::TooMany));
    if !first_two_ok || !third_refused {
        let answers: Vec<_> = streams.iter().map(|(_, _, a)| a.clone()).collect();
        return Err(format!("expected have, have, too-many; got {answers:?}").into());
    }
    for (mut send, mut recv, _) in streams.into_iter().take(2) {
        let body: Vec<u8> = (0..size).map(pattern_byte).collect();
        send.write_all(&body).await?;
        send.finish()?;
        let result = timeout(Duration::from_secs(10), read_msg(&mut recv)).await??;
        if parse_result(&result) != FinalResult::Ok {
            return Err(format!("a transfer that was accepted did not finish ok: {:?}", parse_result(&result)).into());
        }
    }
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    Ok("two accepted and finished, the third refused too-many".into())
}

/// A frame that is taken back half way (stage 3.4): the Mac must not hand it on, must ask for a key frame within a second, and go on with that one.
async fn frame_cut(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let mut s = authenticate(addr, &fp, &tok).await?;
    let picture = Picture { codec: VideoCodec::H264, width: 1080, height: 2340 };
    let head = |frame_no, key: bool| encode_frame_header(&FrameHeader { channel: QuicChannel::Screen, frame_no, pts_us: 1, length: 50_000, picture: key.then_some(picture) });
    for (frame_no, key, bytes) in [(0, true, 50_000), (1, false, 20_000), (2, false, 50_000)] {
        let mut stream = s.conn.open_uni().await?;
        stream.write_all(&head(frame_no, key)).await?;
        stream.write_all(&vec![frame_no as u8; bytes]).await?;
        if bytes < 50_000 {
            tokio::time::sleep(Duration::from_millis(50)).await; // let the half cross first
            stream.reset(1u32.into())?;
        } else {
            stream.finish()?;
        }
    }
    let sent = Instant::now();
    let asked = timeout(Duration::from_secs(1), read_line(&mut s.recv, &mut s.lines)).await??;
    if asked != KEY_REQUEST {
        return Err(format!("the Mac said {asked:?}").into());
    }
    let after = sent.elapsed().as_millis();
    let mut stream = s.conn.open_uni().await?;
    stream.write_all(&head(3, true)).await?;
    stream.write_all(&[3; 50_000]).await?;
    stream.finish()?;
    let _ = timeout(Duration::from_secs(5), stream.stopped()).await?;
    let _ = timeout(Duration::from_secs(10), read_line(&mut s.recv, &mut s.lines)).await; // END
    shutdown(&s.conn, &s.endpoint, 0, b"").await;
    Ok(format!("asked for a key frame after {after} ms"))
}

async fn file_cut(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let size = args.size.unwrap_or(8 * 1_048_576);
    let s = authenticate(addr, &fp, &tok).await?;
    let (mut send, mut recv) = s.conn.open_bi().await?;
    send.write_all(&encode_header(&file_header(args, size))).await?;
    let have = match parse_have(&timeout(Duration::from_secs(5), read_msg(&mut recv)).await??, size) {
        HaveResult::Have(n) => n,
        other => return Err(format!("the header was not accepted: {other:?}").into()),
    };
    let cut = size / 2;
    let body: Vec<u8> = (have..cut.max(have)).map(pattern_byte).collect();
    send.write_all(&body).await?;
    tokio::time::sleep(Duration::from_millis(500)).await; // let it cross the wire; the close discards whatever is still queued
    shutdown(&s.conn, &s.endpoint, 9, b"cut").await;
    Ok(format!("cut after {cut} bytes (have={have})"))
}

async fn file_stall(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let size = args.size.unwrap_or(1_048_576);
    let pause = Duration::from_secs(args.wait.unwrap_or(5));
    let s = authenticate(addr, &fp, &tok).await?;
    let (mut send, mut recv) = s.conn.open_bi().await?;
    send.write_all(&encode_header(&file_header(args, size))).await?;
    let have = parse_have(&timeout(Duration::from_secs(5), read_msg(&mut recv)).await??, size);
    if have != HaveResult::Have(0) {
        return Err(format!("the header was not accepted: {have:?}").into());
    }
    let first = size / 3;
    send.write_all(&(0..first).map(pattern_byte).collect::<Vec<u8>>()).await?;
    if let Some(code) = args.expect.as_deref().and_then(WireError::from_wire) {
        let verdict = parse_result(&timeout(pause, read_msg(&mut recv)).await??);
        let _ = send.reset(0u32.into());
        shutdown(&s.conn, &s.endpoint, 0, b"done").await;
        return match verdict {
            FinalResult::Refused(Refusal::Known(got)) if got == code => Ok(format!("refused {} in the middle", got.wire())),
            other => Err(format!("expected {}, got {other:?}", code.wire()).into()),
        };
    }
    tokio::time::sleep(pause).await;
    send.write_all(&(first..size).map(pattern_byte).collect::<Vec<u8>>()).await?;
    send.finish()?;
    let verdict = parse_result(&timeout(Duration::from_secs(10), read_msg(&mut recv)).await??);
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    if verdict == FinalResult::Ok {
        Ok(format!("ok after a pause of {} s", pause.as_secs()))
    } else {
        Err(format!("expected ok, got {verdict:?}").into())
    }
}

async fn file_short(args: &Args) -> Res<String> {
    let (addr, fp, tok) = need(args)?;
    let size = args.size.unwrap_or(100_000);
    let s = authenticate(addr, &fp, &tok).await?;
    let (mut send, mut recv) = s.conn.open_bi().await?;
    send.write_all(&encode_header(&file_header(args, size))).await?;
    let have = parse_have(&timeout(Duration::from_secs(5), read_msg(&mut recv)).await??, size);
    if have != HaveResult::Have(0) {
        return Err(format!("the header was not accepted: {have:?}").into());
    }
    let body: Vec<u8> = (0..size - 1).map(pattern_byte).collect();
    send.write_all(&body).await?;
    send.finish()?;
    let verdict = parse_result(&timeout(Duration::from_secs(10), read_msg(&mut recv)).await??);
    shutdown(&s.conn, &s.endpoint, 0, b"done").await;
    match verdict {
        FinalResult::Refused(Refusal::Known(WireError::Size)) => Ok("a short body was answered size".into()),
        other => Err(format!("expected size, got {other:?}").into()),
    }
}

fn need(args: &Args) -> Res<(SocketAddr, [u8; FINGERPRINT_LEN], [u8; 32])> {
    match (args.addr, args.fp, args.tok) {
        (Some(a), Some(f), Some(t)) => Ok((a, f, t)),
        _ => Err("--addr, --fp and --tok are required".into()),
    }
}

fn main() -> ExitCode {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::from(2);
        }
    };
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().expect("tokio runtime");
    let started = Instant::now();
    let result = runtime.block_on(async {
        match args.scenario.as_str() {
            "happy" => happy(&args).await,
            "early-datagram" => early_datagram(&args).await,
            "wrong-tok" => wrong_tok(&args).await,
            "wrong-fp" => wrong_fp(&args).await,
            "streams" => streams(&args).await,
            "chatter" => chatter(&args).await,
            "idle" => idle(&args).await,
            "hold" => hold(&args).await,
            "linger" => linger(&args).await,
            "second-conn" => second_conn(&args).await,
            "file" => file(&args).await,
            "file-many" => file_many(&args).await,
            "file-short" => file_short(&args).await,
            "file-cut" => file_cut(&args).await,
            "frame-cut" => frame_cut(&args).await,
            "file-stall" => file_stall(&args).await,
            "recv" => recv(&args).await,
            other => Err(format!("unknown scenario {other}").into()),
        }
    });
    let ms = started.elapsed().as_millis();
    match result {
        Ok(detail) => {
            println!("RESULT {} PASS {ms}ms {detail}", args.scenario);
            ExitCode::SUCCESS
        }
        Err(e) => {
            println!("RESULT {} FAIL {ms}ms {e}", args.scenario);
            ExitCode::FAILURE
        }
    }
}
