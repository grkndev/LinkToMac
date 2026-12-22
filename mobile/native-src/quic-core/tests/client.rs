//! The phone-side client against an in-process quinn server that speaks the Mac's session protocol (stage 1.7): first bidi stream = the 32
//! raw token bytes, `OK\n` / `NO\n` back, `END\n` to end, channel varint on every other stream. No JNI, no device: everything the client
//! decides (error codes, timeouts, batching, closing) is proven here.

use std::net::{SocketAddr, UdpSocket};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use quic_core::channel::QuicChannel;
use quic_core::client::{Client, Event, EventSink, FileDecision, SendResult, Timeouts};
use quic_core::error::ErrorCode;
use quic_core::file::{encode_header, parse_result, send_file, FinalResult, Header, Refusal, SendError, Sent, WireError};
use quic_core::params::{encode_token, ConnectParams};
use quic_core::pin::{fingerprint_hex, ALPN};

// ---------------------------------------------------------------- the test server

#[derive(Clone, Copy, PartialEq, Eq)]
enum Behavior {
    /// `OK` for the right token (`NO` for any other), then echo session lines and datagrams; `COUNT` reports finished uni streams.
    Echo,
    /// Reads the token and says nothing.
    SilentAfterToken,
    /// `OK`, then closes the connection abruptly.
    DropAfterOk,
    /// `OK`, then `END`.
    EndAfterOk,
    /// `OK`, then finishes its session stream but keeps the connection (and echoes datagrams).
    FinSessionAfterOk,
    /// `OK`, then opens three uni streams toward the client: screen (3 parts), file (2.1 MB) and an unknown channel.
    SendUni,
    /// `OK`, then hands the connection to the test (`TestServer::conn`), which drives it from its own thread (file streams, stage 2.3).
    HandOver,
}

#[derive(Debug)]
enum Report {
    Closed(quinn::ConnectionError),
    UnknownStreamStopped(Option<u64>),
}

struct TestServer {
    addr: SocketAddr,
    fp: String,
    token: [u8; 32],
    reports: Receiver<Report>,
    conn: Receiver<quinn::Connection>,
}

const TOKEN: [u8; 32] = {
    let mut t = [0u8; 32];
    let mut i = 0;
    while i < 32 {
        t[i] = i as u8;
        i += 1;
    }
    t
};

fn file_pattern(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i % 251) as u8).collect()
}

fn start_server(behavior: Behavior) -> TestServer {
    let generated = rcgen::generate_simple_self_signed(vec!["link-to-mac".to_string()]).unwrap();
    let cert_der = generated.cert.der().clone();
    let fp = fingerprint_hex(cert_der.as_ref());
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(generated.key_pair.serialize_der());
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key.into())
        .unwrap();
    tls.alpn_protocols = vec![ALPN.to_vec()];
    let quic = quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap();
    let config = quinn::ServerConfig::with_crypto(Arc::new(quic));

    let (addr_tx, addr_rx) = mpsc::channel();
    let (report_tx, reports) = mpsc::channel();
    let (conn_tx, conn) = mpsc::channel();
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async move {
            let endpoint = quinn::Endpoint::server(config, "127.0.0.1:0".parse().unwrap()).unwrap();
            addr_tx.send(endpoint.local_addr().unwrap()).unwrap();
            if let Some(incoming) = endpoint.accept().await {
                if let Ok(conn) = incoming.await {
                    serve(conn, behavior, report_tx, conn_tx).await;
                }
            }
            // Without this the endpoint is dropped with the CONNECTION_CLOSE still queued and the client never hears it.
            let _ = tokio::time::timeout(Duration::from_secs(2), endpoint.wait_idle()).await;
        });
    });
    TestServer { addr: addr_rx.recv().unwrap(), fp, token: TOKEN, reports, conn }
}

async fn read_line(recv: &mut quinn::RecvStream, buf: &mut Vec<u8>) -> Option<String> {
    loop {
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = buf.drain(..=pos).collect();
            return Some(String::from_utf8_lossy(&line[..line.len() - 1]).into_owned());
        }
        match recv.read_chunk(4096, true).await {
            Ok(Some(chunk)) => buf.extend_from_slice(&chunk.bytes),
            _ => return None,
        }
    }
}

async fn serve(conn: quinn::Connection, behavior: Behavior, report: Sender<Report>, handover: Sender<quinn::Connection>) {
    let Ok((mut send, mut recv)) = conn.accept_bi().await else { return };
    let mut token = [0u8; 32];
    if recv.read_exact(&mut token).await.is_err() {
        return;
    }
    let reporter = conn.clone();
    let closed_report = report.clone();
    tokio::spawn(async move {
        let reason = reporter.closed().await;
        let _ = closed_report.send(Report::Closed(reason));
    });
    if behavior == Behavior::SilentAfterToken {
        conn.closed().await;
        return;
    }
    if token != TOKEN {
        let _ = send.write_all(b"NO\n").await;
        let _ = send.finish();
        conn.closed().await;
        return;
    }
    let _ = send.write_all(b"OK\n").await;
    match behavior {
        Behavior::DropAfterOk => {
            tokio::time::sleep(Duration::from_millis(100)).await;
            conn.close(7u32.into(), b"");
            conn.closed().await;
            return;
        }
        Behavior::EndAfterOk => {
            let _ = send.write_all(b"END\n").await;
            conn.closed().await;
            return;
        }
        Behavior::SendUni => {
            send_uni_streams(&conn, &report).await;
        }
        Behavior::HandOver => {
            let _ = handover.send(conn.clone());
            conn.closed().await;
            return;
        }
        Behavior::FinSessionAfterOk => {
            let _ = send.finish();
        }
        _ => {}
    }
    // Echo: datagrams, uni stream counting, session lines.
    let counted = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let dg = conn.clone();
    tokio::spawn(async move {
        while let Ok(d) = dg.read_datagram().await {
            let _ = dg.send_datagram(d);
        }
    });
    let uni = conn.clone();
    let uni_count = Arc::clone(&counted);
    tokio::spawn(async move {
        while let Ok(mut s) = uni.accept_uni().await {
            let count = Arc::clone(&uni_count);
            tokio::spawn(async move {
                let mut sink = Vec::new();
                loop {
                    match s.read_chunk(65536, true).await {
                        Ok(Some(c)) => sink.extend_from_slice(&c.bytes),
                        Ok(None) => break,
                        Err(_) => return,
                    }
                }
                count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            });
        }
    });
    let mut buf = Vec::new();
    while let Some(line) = read_line(&mut recv, &mut buf).await {
        let reply = if line == "COUNT" { format!("COUNT {}", counted.load(std::sync::atomic::Ordering::SeqCst)) } else { line };
        if send.write_all(format!("{reply}\n").as_bytes()).await.is_err() {
            return;
        }
    }
    conn.closed().await;
}

async fn send_uni_streams(conn: &quinn::Connection, report: &Sender<Report>) {
    // 1: screen (immediate delivery): the channel byte, then three parts.
    if let Ok(mut s) = conn.open_uni().await {
        let _ = s.write_all(&[2]).await;
        for part in [b"aaa".as_slice(), b"bbb", b"ccc"] {
            let _ = s.write_all(part).await;
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let _ = s.finish();
    }
    // 2: file (batched): 2.1 MB written in packet-sized parts.
    if let Ok(mut s) = conn.open_uni().await {
        let _ = s.write_all(&[1]).await;
        for chunk in file_pattern(2_100_000).chunks(1400) {
            let _ = s.write_all(chunk).await;
        }
        let _ = s.finish();
    }
    // 3: a channel nobody knows: the client must refuse it (STOP_SENDING), and we report what we saw.
    if let Ok(mut s) = conn.open_uni().await {
        let _ = s.write_all(&[0x3f, 1, 2, 3]).await;
        let stopped = tokio::time::timeout(Duration::from_secs(3), s.stopped()).await;
        let code = match stopped {
            Ok(Ok(Some(code))) => Some(u64::from(code)),
            _ => None,
        };
        let _ = report.send(Report::UnknownStreamStopped(code));
    }
}

// ---------------------------------------------------------------- the test client side

struct Collector(Mutex<Sender<Event>>);

impl EventSink for Collector {
    fn event(&self, event: Event) {
        let _ = self.0.lock().unwrap().send(event);
    }
}

struct Events {
    rx: Receiver<Event>,
    seen: Vec<Event>,
}

impl Events {
    /// Waits for an event the predicate accepts; everything that arrives meanwhile is kept in `seen`.
    fn wait(&mut self, within: Duration, pred: impl Fn(&Event) -> bool) -> Option<Event> {
        let deadline = Instant::now() + within;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.rx.recv_timeout(left) {
                Ok(event) => {
                    let hit = pred(&event);
                    self.seen.push(event.clone());
                    if hit {
                        return Some(event);
                    }
                }
                Err(_) => return None,
            }
        }
    }
}

fn fast() -> Timeouts {
    Timeouts {
        connect: Duration::from_secs(3),
        token_reply: Duration::from_secs(2),
        stats_every: Duration::from_millis(150),
        close_wait: Duration::from_secs(2),
        ..Timeouts::default()
    }
}

fn start_client(addr: SocketAddr, fp: &str, token: &[u8; 32], timeouts: Timeouts) -> (Client, Events) {
    let (tx, rx) = mpsc::channel();
    let params = ConnectParams::parse(&addr.ip().to_string(), addr.port(), fp, &encode_token(token)).unwrap();
    let client = Client::connect(params, Arc::new(Collector(Mutex::new(tx))), timeouts);
    (client, Events { rx, seen: Vec::new() })
}

const WAIT: Duration = Duration::from_secs(5);

fn is_stats(e: &Event) -> bool {
    matches!(e, Event::Stats(_))
}

// ---------------------------------------------------------------- tests

#[test]
fn a_session_opens_and_echoes_lines_datagrams_and_counts_uni_streams() {
    let server = start_server(Behavior::Echo);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert_eq!(events.wait(WAIT, |e| *e == Event::Connected), Some(Event::Connected));

    assert!(client.session_write("hello"));
    assert!(events.wait(WAIT, |e| *e == Event::SessionLine("hello".into())).is_some());

    assert!(client.send_datagram(&[1, 2, 3]));
    assert!(events.wait(WAIT, |e| *e == Event::Datagram(vec![1, 2, 3])).is_some());

    let id = client.open_uni(QuicChannel::Screen).unwrap();
    assert!(client.stream_write(id, b"xyz"));
    assert!(client.stream_finish(id));
    // The server counts a stream once it has read it to the end: ask until it reports one.
    let mut counted = false;
    for _ in 0..20 {
        client.session_write("COUNT");
        if events.wait(Duration::from_millis(300), |e| *e == Event::SessionLine("COUNT 1".into())).is_some() {
            counted = true;
            break;
        }
    }
    assert!(counted, "the server never counted the uni stream");
    client.close(0);
}

#[test]
fn the_wrong_certificate_is_a_fingerprint_mismatch() {
    let server = start_server(Behavior::Echo);
    let mut wrong = server.fp.clone();
    wrong.replace_range(0..1, if wrong.starts_with('a') { "b" } else { "a" });
    let (_client, mut events) = start_client(server.addr, &wrong, &server.token, fast());
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Failed(_))), Some(Event::Failed(ErrorCode::FpMismatch)));
    assert!(!events.seen.contains(&Event::Connected));
}

#[test]
fn the_wrong_token_is_refused_and_the_client_closes_the_connection_itself() {
    let server = start_server(Behavior::Echo);
    let mut wrong = server.token;
    wrong[31] ^= 1;
    let (_client, mut events) = start_client(server.addr, &server.fp, &wrong, fast());
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Failed(_))), Some(Event::Failed(ErrorCode::TokenRejected)));
    // The server cannot close for us (Network.framework): it must SEE the client close, with the refusal code.
    let closed = server.reports.recv_timeout(Duration::from_secs(3)).expect("the server never saw the connection close");
    assert!(matches!(&closed, Report::Closed(quinn::ConnectionError::ApplicationClosed(c)) if u64::from(c.error_code) == 1), "{closed:?}");
}

#[test]
fn a_server_that_never_answers_the_token_is_a_timeout() {
    let server = start_server(Behavior::SilentAfterToken);
    let mut t = fast();
    t.token_reply = Duration::from_millis(500);
    let started = Instant::now();
    let (_client, mut events) = start_client(server.addr, &server.fp, &server.token, t);
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Failed(_))), Some(Event::Failed(ErrorCode::Timeout)));
    assert!(started.elapsed() < Duration::from_secs(3));
}

#[test]
fn nobody_there_is_a_timeout() {
    // A socket that is bound and never answers: the handshake can neither finish nor fail.
    let silent = UdpSocket::bind("127.0.0.1:0").unwrap();
    let addr = silent.local_addr().unwrap();
    let mut t = fast();
    t.connect = Duration::from_millis(600);
    let (_client, mut events) = start_client(addr, &"ab".repeat(32), &TOKEN, t);
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Failed(_))), Some(Event::Failed(ErrorCode::Timeout)));
}

#[test]
fn a_connection_lost_after_the_session_opened_is_link_lost() {
    let server = start_server(Behavior::DropAfterOk);
    let (_client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    let closed = events.wait(WAIT, |e| matches!(e, Event::Closed(_)));
    assert_eq!(closed, Some(Event::Closed(Some(ErrorCode::LinkLost))), "events seen: {:?}", events.seen);
}

#[test]
fn the_server_saying_end_ends_the_session_cleanly() {
    let server = start_server(Behavior::EndAfterOk);
    let (_client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    assert!(events.wait(WAIT, |e| *e == Event::PeerEnded).is_some());
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Closed(_))), Some(Event::Closed(None)));
    let pos = |wanted: &Event| events.seen.iter().position(|e| e == wanted).unwrap();
    assert!(pos(&Event::PeerEnded) < pos(&Event::Closed(None)), "PeerEnded must come before Closed");
}

#[test]
fn closing_puts_the_connection_close_on_the_wire() {
    // Stage 1.6 lesson: a process that exits right after `close()` leaves the peer waiting. `Client::close` waits for the datagram to go.
    let server = start_server(Behavior::Echo);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    let started = Instant::now();
    client.close(5);
    let closed = server.reports.recv_timeout(Duration::from_secs(2)).expect("the server never saw the close");
    assert!(matches!(&closed, Report::Closed(quinn::ConnectionError::ApplicationClosed(c)) if u64::from(c.error_code) == 5), "{closed:?}");
    assert!(started.elapsed() < Duration::from_secs(2));
    assert_eq!(events.wait(WAIT, |e| matches!(e, Event::Closed(_))), Some(Event::Closed(None)));
}

#[test]
fn statistics_arrive_regularly() {
    let server = start_server(Behavior::Echo);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    assert!(events.wait(WAIT, is_stats).is_some());
    assert!(events.wait(WAIT, is_stats).is_some());
    if let Some(Event::Stats(s)) = events.seen.iter().rev().find(|e| is_stats(e)) {
        assert!(s.cwnd > 0, "a congestion window of 0 means the stats are not read from the connection");
    }
    client.close(0);
}

#[test]
fn incoming_streams_are_batched_for_files_immediate_for_media_and_refused_for_unknown_channels() {
    let server = start_server(Behavior::SendUni);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());

    // Wait until both known streams ended (a StreamData with fin for each).
    let fins = |events: &Events| events.seen.iter().filter(|e| matches!(e, Event::StreamData { fin: true, .. })).count();
    let deadline = Instant::now() + Duration::from_secs(15);
    while fins(&events) < 2 && Instant::now() < deadline {
        events.wait(Duration::from_millis(200), |_| false);
    }
    assert_eq!(fins(&events), 2, "both known streams must finish");

    let mut screen_id = None;
    let mut file_id = None;
    for e in &events.seen {
        if let Event::UniStream { id, channel } = e {
            match channel {
                QuicChannel::Screen => screen_id = Some(*id),
                QuicChannel::File => file_id = Some(*id),
                QuicChannel::Camera => panic!("no camera stream was sent"),
            }
        }
    }
    let (screen_id, file_id) = (screen_id.expect("no screen stream"), file_id.expect("no file stream"));
    assert_eq!(events.seen.iter().filter(|e| matches!(e, Event::UniStream { .. })).count(), 2, "the unknown channel must not surface");

    let data = |wanted: u64| -> Vec<(Vec<u8>, bool)> {
        events.seen.iter().filter_map(|e| match e {
            Event::StreamData { id, bytes, fin } if *id == wanted => Some((bytes.clone(), *fin)),
            _ => None,
        }).collect()
    };

    // Media: delivered as it comes, never collected: the three parts of 3 bytes are not one 9-byte piece.
    let screen = data(screen_id);
    let screen_bytes: Vec<u8> = screen.iter().flat_map(|(b, _)| b.clone()).collect();
    assert_eq!(screen_bytes, b"aaabbbccc");
    assert!(screen.iter().filter(|(b, _)| !b.is_empty()).count() >= 2, "media must not be batched: {} pieces", screen.len());
    assert!(screen.last().unwrap().1, "the last piece carries the end marker");

    // File: complete, in order, in big pieces (at least 1 MiB each except the last).
    let file = data(file_id);
    let file_bytes: Vec<u8> = file.iter().flat_map(|(b, _)| b.clone()).collect();
    assert!(file_bytes == file_pattern(2_100_000), "the file differs or is out of order ({} bytes)", file_bytes.len());
    for (bytes, fin) in &file[..file.len() - 1] {
        assert!(!fin);
        assert!(bytes.len() >= 1024 * 1024, "a piece of {} bytes: the batching is not working", bytes.len());
    }
    assert!(file.last().unwrap().1);
    assert!(file.len() <= 4, "{} deliveries for 2.1 MB", file.len());

    // The unknown channel was refused with STOP_SENDING.
    let mut stopped = None;
    while let Ok(report) = server.reports.recv_timeout(Duration::from_secs(4)) {
        if let Report::UnknownStreamStopped(code) = report {
            stopped = Some(code);
            break;
        }
    }
    assert_eq!(stopped, Some(Some(1)), "the unknown stream must be refused with the unknown-channel code");
    client.close(0);
}

#[test]
fn a_client_that_is_dropped_closes_quietly() {
    let server = start_server(Behavior::Echo);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    drop(client);
    let closed = server.reports.recv_timeout(Duration::from_secs(3));
    assert!(matches!(closed, Ok(Report::Closed(_))), "{closed:?}");
}

#[test]
fn a_session_stream_that_ends_while_the_connection_lives_is_not_the_end_of_the_session() {
    // Only `END` (or a lost connection) ends a session. The session stream alone finishing says nothing about the connection:
    // the datagram path must keep working and no `Closed` may be reported.
    let server = start_server(Behavior::FinSessionAfterOk);
    let (client, mut events) = start_client(server.addr, &server.fp, &server.token, fast());
    assert!(events.wait(WAIT, |e| *e == Event::Connected).is_some());
    assert!(events.wait(Duration::from_millis(700), |e| matches!(e, Event::Closed(_))).is_none(), "{:?}", events.seen);
    assert!(client.send_datagram(&[9, 9]));
    assert!(events.wait(WAIT, |e| *e == Event::Datagram(vec![9, 9])).is_some(), "the connection died with its session stream");
    client.close(0);
}

// ---------------------------------------------------------------- files the server starts (stage 2.3)

mod files {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::fs::{File, OpenOptions};
    use std::io::{Cursor, Read, Seek, SeekFrom, Write};
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixStream;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::thread::JoinHandle;

    const MIB: usize = 1024 * 1024;

    fn header(len: usize) -> Header {
        Header { dir: None, id: "0a1b2c3d".into(), mime: "application/octet-stream".into(), mtime: 1_700_000_000, name: "pushed.bin".into(), size: len as u64 }
    }

    fn digest(bytes: &[u8]) -> [u8; 32] {
        Sha256::digest(bytes).into()
    }

    /// A scratch file the test owns (removed when dropped).
    struct Scratch(PathBuf);

    impl Scratch {
        fn new() -> Self {
            static N: AtomicU32 = AtomicU32::new(0);
            Self(std::env::temp_dir().join(format!("quic-core-files-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst))))
        }
        fn open(&self) -> File {
            OpenOptions::new().read(true).write(true).create(true).truncate(false).open(&self.0).unwrap()
        }
        fn bytes(&self) -> Vec<u8> {
            std::fs::read(&self.0).unwrap()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    /// The server side of a transfer: opens a bidirectional stream toward the client and sends `data` with the file protocol.
    fn push(conn: quinn::Connection, header: Header, data: Vec<u8>) -> JoinHandle<Result<Sent, SendError>> {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.open_bi().await.unwrap();
                send_file(&mut send, &mut recv, &header, &mut Cursor::new(data)).await
            })
        })
    }

    /// Runs `body` with a connected client whose server hands the connection over.
    fn session(timeouts: Timeouts) -> (Client, Events, quinn::Connection, TestServer) {
        let server = start_server(Behavior::HandOver);
        let (client, mut events) = start_client(server.addr, &server.fp, &server.token, timeouts);
        assert_eq!(events.wait(WAIT, |e| *e == Event::Connected), Some(Event::Connected));
        let conn = server.conn.recv_timeout(WAIT).expect("the server never handed the connection over");
        (client, events, conn, server)
    }

    fn offer_key(events: &mut Events) -> (u64, Header) {
        match events.wait(WAIT, |e| matches!(e, Event::FileOffer { .. })) {
            Some(Event::FileOffer { key, header }) => (key, header),
            other => panic!("no offer: {other:?}"),
        }
    }

    fn has(events: &Events, wanted: impl Fn(&Event) -> bool) -> bool {
        events.seen.iter().any(wanted)
    }

    #[test]
    fn an_offered_file_is_written_where_we_say_and_acknowledged_only_after_finish() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(3 * MIB + 777);
        let pusher = push(conn, header(data.len()), data.clone());
        let (key, offered) = offer_key(&mut events);
        assert_eq!((offered.id.as_str(), offered.name.as_str(), offered.size), ("0a1b2c3d", "pushed.bin", data.len() as u64));
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        assert_eq!(events.wait(WAIT, |e| *e == Event::FileWritten { key }), Some(Event::FileWritten { key }));
        assert_eq!(digest(&scratch.bytes()), digest(&data), "the bytes are in the file before the finish decision");
        // The sender must not hear `ok` while Kotlin has not said the file is in its final place.
        std::thread::sleep(Duration::from_millis(400));
        assert!(!pusher.is_finished(), "the receipt came before the finish decision");
        assert!(client.file_finish(key, Ok(())));
        let sent = pusher.join().unwrap().expect("delivered");
        assert_eq!((sent.have, sent.bytes_written), (0, data.len() as u64));
        assert!(!has(&events, |e| matches!(e, Event::FileFailed { .. })), "{:?}", events.seen);
        client.close(0);
    }

    #[test]
    fn a_failed_finish_is_a_write_refusal_for_the_sender_and_no_failure_event() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(50_000);
        let pusher = push(conn, header(data.len()), data);
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        assert!(client.file_finish(key, Err(WireError::Write)));
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Write)));
        // FileWritten already told Kotlin everything it needs: one terminal event per offer, never two.
        std::thread::sleep(Duration::from_millis(200));
        events.wait(Duration::from_millis(100), |_| false);
        assert!(!has(&events, |e| matches!(e, Event::FileFailed { .. })), "{:?}", events.seen);
        client.close(0);
    }

    #[test]
    fn a_have_resumes_after_the_bytes_already_in_the_file() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(3 * MIB + 5);
        let pusher = push(conn, header(data.len()), data.clone());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        let mut file = scratch.open();
        file.write_all(&data[..MIB]).unwrap(); // what an earlier attempt left
        file.seek(SeekFrom::Start(0)).unwrap(); // the position is the receiver's job: it must seek to `have` itself
        assert!(client.file_decide(key, FileDecision::Accept { have: MIB as u64, file }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        assert!(client.file_finish(key, Ok(())));
        let sent = pusher.join().unwrap().unwrap();
        assert_eq!((sent.have, sent.bytes_written), (MIB as u64, (data.len() - MIB) as u64), "only the rest crossed the wire");
        assert_eq!(digest(&scratch.bytes()), digest(&data));
        client.close(0);
    }

    #[test]
    fn a_refused_offer_reaches_the_sender_and_ends_with_one_failure_event() {
        let (client, mut events, conn, _server) = session(fast());
        let pusher = push(conn, header(10_000), file_pattern(10_000));
        let (key, _) = offer_key(&mut events);
        assert!(client.file_decide(key, FileDecision::Refuse(WireError::Space)));
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Space)));
        let failed = Event::FileFailed { key, code: Some(WireError::Space) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        assert!(!has(&events, |e| matches!(e, Event::FileWritten { .. })));
        client.close(0);
    }

    #[test]
    fn an_offer_nobody_decides_is_refused_busy_and_a_late_file_is_closed_not_leaked() {
        let mut timeouts = fast();
        timeouts.file_decide = Duration::from_millis(400);
        let (client, mut events, conn, _server) = session(timeouts);
        let pusher = push(conn, header(10_000), file_pattern(10_000));
        let (key, _) = offer_key(&mut events);
        let waited = Instant::now();
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Busy)));
        let took = waited.elapsed();
        assert!(took >= Duration::from_millis(350) && took < Duration::from_secs(3), "busy came after {took:?}, not after the 400 ms decision time");
        let failed = Event::FileFailed { key, code: Some(WireError::Busy) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        // Too late: the answer is refused and the file we handed over is closed (the other end of the pair then reads end-of-file).
        let (ours, mut theirs) = UnixStream::pair().unwrap();
        theirs.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let file = File::from(OwnedFd::from(ours));
        assert!(!client.file_decide(key, FileDecision::Accept { have: 0, file }));
        let mut byte = [0u8; 1];
        assert_eq!(theirs.read(&mut byte).unwrap(), 0, "the late file descriptor was not closed");
        client.close(0);
    }

    #[test]
    fn an_empty_server_stream_next_to_a_real_one_is_ignored() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(30_000);
        // The empty stream first (what Network.framework's reserved stream looks like once it is announced), then the real file.
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async {
            let (mut empty, _recv) = conn.open_bi().await.unwrap();
            empty.finish().unwrap();
        });
        let pusher = push(conn, header(data.len()), data.clone());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        assert!(client.file_finish(key, Ok(())));
        pusher.join().unwrap().unwrap();
        assert_eq!(digest(&scratch.bytes()), digest(&data));
        let offers = events.seen.iter().filter(|e| matches!(e, Event::FileOffer { .. })).count();
        assert_eq!(offers, 1, "the empty stream must not become an offer");
        client.close(0);
    }

    /// A raw server-side stream: writes `bytes` and, when `read_reply`, reads the one answer message back.
    fn raw_stream(conn: quinn::Connection, bytes: Vec<u8>, body_after_have: Option<Vec<u8>>) -> JoinHandle<Option<FinalResult>> {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.open_bi().await.unwrap();
                send.write_all(&bytes).await.unwrap();
                if let Some(body) = body_after_have {
                    let mut have = [0u8; 2];
                    recv.read_exact(&mut have).await.ok()?;
                    let mut message = vec![0u8; usize::from(u16::from_be_bytes(have))];
                    recv.read_exact(&mut message).await.ok()?;
                    send.write_all(&body).await.unwrap();
                    send.finish().unwrap();
                }
                let mut answer = Vec::new();
                let mut chunk = [0u8; 256];
                while let Ok(Some(n)) = recv.read(&mut chunk).await {
                    answer.extend_from_slice(&chunk[..n]);
                }
                Some(parse_result(&answer))
            })
        })
    }

    #[test]
    fn a_stream_that_ends_short_is_a_size_failure_and_never_written() {
        let (client, mut events, conn, _server) = session(fast());
        let mut bytes = encode_header(&header(10_000));
        bytes.shrink_to_fit();
        let raw = raw_stream(conn, bytes, Some(file_pattern(4_000)));
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        let failed = Event::FileFailed { key, code: Some(WireError::Size) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        assert_eq!(raw.join().unwrap(), Some(FinalResult::Refused(Refusal::Known(WireError::Size))));
        assert!(!has(&events, |e| matches!(e, Event::FileWritten { .. })));
        assert_eq!(scratch.bytes().len(), 4_000, "the bytes that did arrive are in the file: a retry resumes after them");
        client.close(0);
    }

    #[test]
    fn a_bad_header_is_refused_without_an_offer() {
        let (client, mut events, conn, _server) = session(fast());
        let raw = raw_stream(conn, vec![0x01, 0x00, 0x05, b'[', b'1', b',', b'2', b']'], None);
        assert_eq!(raw.join().unwrap(), Some(FinalResult::Refused(Refusal::Known(WireError::BadHeader))));
        events.wait(Duration::from_millis(300), |e| matches!(e, Event::FileOffer { .. }));
        assert!(!has(&events, |e| matches!(e, Event::FileOffer { .. })), "{:?}", events.seen);
        client.close(0);
    }

    /// A server-side sender that stops half way: it sends the header, waits for `have`, sends `first` and then holds the stream open until the
    /// connection is gone. (A fast loopback can finish a whole file before a timed kill, so the test kills at a point it can see.)
    fn stalled(conn: quinn::Connection, header: Header, first: Vec<u8>, kill: Receiver<()>) -> JoinHandle<()> {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.open_bi().await.unwrap();
                send.write_all(&encode_header(&header)).await.unwrap();
                let mut length = [0u8; 2];
                if recv.read_exact(&mut length).await.is_err() {
                    return;
                }
                let mut message = vec![0u8; usize::from(u16::from_be_bytes(length))];
                if recv.read_exact(&mut message).await.is_err() {
                    return;
                }
                let _ = send.write_all(&first).await;
                // Hold the stream open until the test says so, then kill the connection from here (on a runtime thread, like `DropAfterOk`).
                let _ = tokio::task::spawn_blocking(move || kill.recv()).await;
                conn.close(9u32.into(), b"");
                conn.closed().await;
                tokio::time::sleep(Duration::from_millis(500)).await; // let the CONNECTION_CLOSE leave the socket
            })
        })
    }

    #[test]
    fn a_connection_that_dies_in_the_middle_is_a_failure_without_a_code() {
        let (client, mut events, conn, _server) = session(fast());
        let (kill, kill_rx) = mpsc::channel();
        let sender = stalled(conn, header(16 * MIB), file_pattern(3 * MIB), kill_rx);
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        // Wait until the first block is really in the file: the transfer is then certainly half way.
        let deadline = Instant::now() + WAIT;
        while std::fs::metadata(&scratch.0).map(|m| m.len()).unwrap_or(0) < MIB as u64 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(std::fs::metadata(&scratch.0).unwrap().len() >= MIB as u64, "no block arrived");
        kill.send(()).unwrap();
        let failed = Event::FileFailed { key, code: None };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed.clone()));
        events.wait(WAIT, |e| matches!(e, Event::Closed(_))).expect("the session is reported closed too");
        let at = |wanted: &Event| events.seen.iter().position(|e| e == wanted);
        let closed_at = events.seen.iter().position(|e| matches!(e, Event::Closed(_))).unwrap();
        assert!(at(&failed).unwrap() < closed_at, "the running transfer must report its end BEFORE the session is reported closed: {:?}", events.seen);
        sender.join().unwrap();
        assert!(!has(&events, |e| matches!(e, Event::FileWritten { .. })));
        assert!(!client.file_finish(key, Ok(())), "nothing waits for a finish any more");
        assert!(scratch.bytes().len() < 16 * MIB, "the file holds what arrived, not more");
    }

    #[test]
    fn a_finish_nobody_answers_is_a_write_refusal_and_the_file_is_not_acknowledged() {
        let mut timeouts = fast();
        timeouts.file_finish = Duration::from_millis(500);
        let (client, mut events, conn, _server) = session(timeouts);
        let data = file_pattern(50_000);
        let pusher = push(conn, header(data.len()), data);
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        // Nobody calls file_finish: the owner may have hung. The Mac must not hear `ok` for a file nobody confirmed.
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Write)));
        assert!(!client.file_finish(key, Ok(())), "too late: nobody waits any more");
        client.close(0);
    }

    #[test]
    fn a_stream_of_another_channel_is_stopped_and_never_offered() {
        let (client, mut events, conn, _server) = session(fast());
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let stopped = runtime.block_on(async {
            let (mut send, _recv) = conn.open_bi().await.unwrap();
            send.write_all(&[0x02, 1, 2, 3]).await.unwrap(); // the screen channel, not a file
            tokio::time::timeout(Duration::from_secs(3), send.stopped()).await
        });
        assert!(matches!(stopped, Ok(Ok(Some(code))) if u64::from(code) == 1), "the client must stop a stream it does not serve with its own code: {stopped:?}");
        events.wait(Duration::from_millis(300), |e| matches!(e, Event::FileOffer { .. }));
        assert!(!has(&events, |e| matches!(e, Event::FileOffer { .. })), "{:?}", events.seen);
        client.close(0);
    }

    #[test]
    fn more_offers_than_the_client_will_hold_open_are_refused_too_many() {
        let mut timeouts = fast();
        timeouts.file_decide = Duration::from_millis(800); // nobody decides here: the open offers end by themselves
        let (client, mut events, conn, _server) = session(timeouts);
        let mut pushers = Vec::new();
        for i in 0..9 {
            let mut h = header(1_000);
            h.id = format!("0000000{i}");
            pushers.push(push(conn.clone(), h, file_pattern(1_000)));
        }
        // Nobody decides: eight stay open, the ninth is refused by the client itself, at once.
        let refused = pushers.into_iter().map(|p| p.join().unwrap().unwrap_err()).filter(|e| *e == SendError::Refused(Refusal::Known(WireError::TooMany))).count();
        assert!(refused >= 1, "no offer was refused as too-many");
        events.wait(Duration::from_millis(200), |_| false);
        let offers = events.seen.iter().filter(|e| matches!(e, Event::FileOffer { .. })).count();
        assert!(offers <= 8, "{offers} offers were let through");
        client.close(0);
    }

    // ---------------------------------------------------------------- the debug test sender (stage 2.4)

    /// The Mac's side of `send_test_file`: accepts the phone's stream and receives the file with `have` bytes already held (or refuses it).
    /// Returns the body it was given.
    fn receive_on(conn: quinn::Connection, have: u64, refuse: Option<WireError>) -> JoinHandle<Vec<u8>> {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.accept_bi().await.unwrap();
                let seed = match quic_core::file::classify_incoming(&mut recv, Duration::from_secs(2)).await {
                    quic_core::file::Incoming::File(seed) => seed,
                    _ => panic!("not a file stream"),
                };
                let body = Arc::new(Mutex::new(Vec::new()));
                let kept = Arc::clone(&body);
                let _ = quic_core::file::receive_file(
                    &mut recv,
                    &mut send,
                    &seed,
                    move |_: Header| async move { refuse.map_or(Ok((have, Vec::<u8>::new())), Err) },
                    move |bytes: Vec<u8>, _: Header| async move {
                        *kept.lock().unwrap() = bytes;
                        Ok(())
                    },
                )
                .await;
                let out = body.lock().unwrap().clone();
                out
            })
        })
    }

    /// What `send_test_file` sends: the shared test pattern (`(i * 31 + 7) % 251`), not the `i % 251` of `file_pattern` above.
    fn debug_pattern(len: usize) -> Vec<u8> {
        (0..len as u64).map(quic_core::file::pattern_byte).collect()
    }

    fn sent(events: &mut Events) -> Event {
        events.wait(WAIT, |e| matches!(e, Event::TestFileSent { .. })).expect("the debug sender never reported")
    }

    #[test]
    fn the_debug_sender_delivers_the_pattern_and_reports_ok_only_after_the_receipt() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, None);
        let size = 3 * MIB + 17;
        assert!(client.send_test_file(size as u64, "0a1b2c3d", "t.bin"));
        let Event::TestFileSent { ok, have, ms, code } = sent(&mut events) else { unreachable!() };
        assert!(ok && have == 0 && code.is_none(), "{ok} {have} {code:?}");
        assert!(ms < 10_000);
        let got = receiver.join().unwrap();
        assert!(got.len() == size && got == debug_pattern(size), "the receiver did not get exactly the pattern ({} bytes of {size})", got.len());
        client.close(0);
    }

    #[test]
    fn the_debug_sender_skips_what_the_mac_already_holds() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, MIB as u64, None);
        let size = 3 * MIB + 5;
        assert!(client.send_test_file(size as u64, "0a1b2c3d", "t.bin"));
        let Event::TestFileSent { ok, have, .. } = sent(&mut events) else { unreachable!() };
        assert!(ok);
        assert_eq!(have, MIB as u64);
        // Only the rest crossed the stream, and it lines up with the whole file: the reader skipped `have` bytes of the same pattern.
        let got = receiver.join().unwrap();
        assert!(got.len() == size - MIB && got == debug_pattern(size)[MIB..], "the rest did not line up ({} bytes)", got.len());
        client.close(0);
    }

    #[test]
    fn the_debug_sender_reports_the_macs_refusal_code() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, Some(WireError::Space));
        assert!(client.send_test_file(10_000, "0a1b2c3d", "t.bin"));
        let Event::TestFileSent { ok, code, .. } = sent(&mut events) else { unreachable!() };
        assert!(!ok);
        assert_eq!(code, Some(WireError::Space));
        receiver.join().unwrap();
        client.close(0);
    }

    #[test]
    fn a_connection_lost_during_a_debug_send_is_reported_before_closed() {
        let (client, mut events, conn, _server) = session(fast());
        let killer = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (_send, mut recv) = conn.accept_bi().await.unwrap();
                let mut buf = vec![0u8; 4096];
                let _ = recv.read(&mut buf).await; // the header has arrived
                conn.close(7u32.into(), b"gone");
                tokio::time::sleep(Duration::from_millis(200)).await;
            })
        });
        assert!(client.send_test_file(8 * MIB as u64, "0a1b2c3d", "t.bin"));
        let Event::TestFileSent { ok, code, .. } = sent(&mut events) else { unreachable!() };
        assert!(!ok && code.is_none(), "a broken stream has no refusal code");
        events.wait(WAIT, |e| matches!(e, Event::Closed(_))).expect("closed");
        let at = |pred: &dyn Fn(&Event) -> bool| events.seen.iter().position(pred).unwrap();
        assert!(at(&|e| matches!(e, Event::TestFileSent { .. })) < at(&|e| matches!(e, Event::Closed(_))));
        killer.join().unwrap();
    }

    #[test]
    fn the_debug_sender_with_a_bad_id_gets_the_macs_bad_id() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, None);
        assert!(client.send_test_file(1_000, "NOT-AN-ID", "t.bin"));
        let Event::TestFileSent { ok, code, .. } = sent(&mut events) else { unreachable!() };
        assert!(!ok);
        assert_eq!(code, Some(WireError::BadId), "the receiver's own id check answers, whatever the sender thinks of the id");
        receiver.join().unwrap();
        client.close(0);
    }

    // ---------------------------------------------------------------- the real sender (stage 2.5)

    /// A file holding `len` bytes of the shared test pattern, to be sent from a descriptor.
    fn pattern_file(scratch: &Scratch, len: usize) -> File {
        std::fs::write(&scratch.0, debug_pattern(len)).unwrap();
        File::open(&scratch.0).unwrap()
    }

    /// A descriptor that cannot seek (a socket end), fed from a thread: what a content provider that streams hands over.
    fn unseekable(bytes: Vec<u8>) -> File {
        let (mut writer, reader) = UnixStream::pair().unwrap();
        std::thread::spawn(move || {
            let _ = writer.write_all(&bytes);
        });
        File::from(OwnedFd::from(reader))
    }

    fn sent_under(events: &mut Events, key: u64) -> SendResult {
        match events.wait(WAIT, |e| matches!(e, Event::FileSent { key: k, .. } if *k == key)).expect("the sender never reported") {
            Event::FileSent { result, .. } => result,
            _ => unreachable!(),
        }
    }

    fn progress_of(events: &Events, key: u64) -> Vec<u64> {
        events.seen.iter().filter_map(|e| match e { Event::FileProgress { key: k, done } if *k == key => Some(*done), _ => None }).collect()
    }

    #[test]
    fn a_file_from_a_descriptor_arrives_and_ok_follows_the_receipt() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, None);
        let scratch = Scratch::new();
        let size = 5 * MIB + 17;
        assert!(client.send_file(7, header(size), pattern_file(&scratch, size)));
        let SendResult::Ok { have, ms } = sent_under(&mut events, 7) else { panic!("not delivered: {:?}", events.seen) };
        assert_eq!(have, 0);
        assert!(ms < 10_000);
        let got = receiver.join().unwrap();
        assert!(got.len() == size && got == debug_pattern(size), "the receiver did not get exactly the file ({} bytes of {size})", got.len());
        let progress = progress_of(&events, 7);
        assert!(!progress.is_empty(), "no progress was reported for a 5 MiB file");
        assert!(progress.windows(2).all(|w| w[0] < w[1]), "progress must only grow: {progress:?}");
        assert!(progress.iter().all(|d| *d <= size as u64));
        client.close(0);
    }

    #[test]
    fn a_resume_seeks_over_what_the_mac_holds_and_progress_starts_there() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 2 * MIB as u64, None);
        let scratch = Scratch::new();
        let size = 4 * MIB + 5;
        assert!(client.send_file(8, header(size), pattern_file(&scratch, size)));
        let SendResult::Ok { have, .. } = sent_under(&mut events, 8) else { panic!("{:?}", events.seen) };
        assert_eq!(have, 2 * MIB as u64);
        let got = receiver.join().unwrap();
        assert!(got.len() == size - 2 * MIB && got == debug_pattern(size)[2 * MIB..], "the rest did not line up ({} bytes)", got.len());
        assert!(progress_of(&events, 8).iter().any(|d| *d >= 2 * MIB as u64), "the skipped bytes count as done");
        client.close(0);
    }

    #[test]
    fn a_source_that_cannot_seek_is_skipped_by_reading() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, MIB as u64, None);
        let size = 3 * MIB + 9;
        assert!(client.send_file(9, header(size), unseekable(debug_pattern(size))));
        let SendResult::Ok { have, .. } = sent_under(&mut events, 9) else { panic!("{:?}", events.seen) };
        assert_eq!(have, MIB as u64);
        let got = receiver.join().unwrap();
        assert!(got.len() == size - MIB && got == debug_pattern(size)[MIB..], "the rest did not line up ({} bytes)", got.len());
        client.close(0);
    }

    #[test]
    fn a_source_shorter_than_its_header_fails_and_does_not_look_delivered() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, None);
        let scratch = Scratch::new();
        // The header promises 3 MiB; the file has 1 MiB (it changed after it was measured).
        assert!(client.send_file(10, header(3 * MIB), pattern_file(&scratch, MIB)));
        assert_eq!(sent_under(&mut events, 10), SendResult::Failed);
        let _ = receiver.join();
        client.close(0);
    }

    #[test]
    fn the_macs_refusal_is_reported_with_its_code_and_the_descriptor_is_closed() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, Some(WireError::Space));
        let scratch = Scratch::new();
        assert!(client.send_file(11, header(10_000), pattern_file(&scratch, 10_000)));
        assert_eq!(sent_under(&mut events, 11), SendResult::Refused(WireError::Space));
        receiver.join().unwrap();
        client.close(0);
    }

    #[test]
    fn a_cancel_stops_the_send_and_the_mac_sees_the_stream_break() {
        let (client, mut events, conn, _server) = session(fast());
        // A receiver that answers `have = 0` and then stops reading: the flow-control window fills and the sender blocks mid-body.
        let (broke_tx, broke_rx) = mpsc::channel();
        let receiver = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.accept_bi().await.unwrap();
                let _ = quic_core::file::classify_incoming(&mut recv, Duration::from_secs(2)).await;
                // The header follows the first byte; read it whole, then answer.
                let mut head = vec![0u8; 2];
                recv.read_exact(&mut head).await.unwrap();
                let mut rest = vec![0u8; u16::from_be_bytes([head[0], head[1]]) as usize];
                recv.read_exact(&mut rest).await.unwrap();
                send.write_all(&quic_core::file::encode_have(0)).await.unwrap();
                tokio::time::sleep(Duration::from_millis(800)).await; // not reading: the sender fills the window
                let mut sink = vec![0u8; 64 * 1024];
                let broke = loop {
                    match tokio::time::timeout(Duration::from_secs(5), recv.read(&mut sink)).await {
                        Ok(Ok(Some(_))) => continue,
                        Ok(Ok(None)) => break false,
                        Ok(Err(_)) => break true,
                        Err(_) => break false,
                    }
                };
                let _ = broke_tx.send(broke);
            })
        });
        let scratch = Scratch::new();
        let size = 256 * MIB;
        assert!(client.send_file(12, header(size), pattern_file(&scratch, size)));
        std::thread::sleep(Duration::from_millis(400));
        assert!(!events.seen.iter().any(|e| matches!(e, Event::FileSent { .. })), "the send cannot be over: nobody reads it");
        assert!(client.cancel_file(12));
        assert_eq!(sent_under(&mut events, 12), SendResult::Cancelled);
        assert!(broke_rx.recv_timeout(WAIT).unwrap(), "the Mac must see the stream reset, not a clean end");
        receiver.join().unwrap();
        client.close(0);
    }

    #[test]
    fn a_cancel_for_an_unknown_or_finished_key_does_nothing() {
        let (client, mut events, conn, _server) = session(fast());
        let receiver = receive_on(conn, 0, None);
        let scratch = Scratch::new();
        assert!(client.send_file(13, header(1_000), pattern_file(&scratch, 1_000)));
        assert!(matches!(sent_under(&mut events, 13), SendResult::Ok { .. }));
        assert!(client.cancel_file(13), "the command is accepted");
        assert!(client.cancel_file(999));
        receiver.join().unwrap();
        events.wait(Duration::from_millis(300), |_| false); // let anything late arrive (it is kept in `seen`)
        let ends = events.seen.iter().filter(|e| matches!(e, Event::FileSent { .. })).count();
        assert_eq!(ends, 1, "exactly one verdict per send, and a late cancel adds none");
        client.close(0);
    }

    #[test]
    fn a_connection_that_dies_mid_send_reports_failed_before_closed() {
        let (client, mut events, conn, _server) = session(fast());
        let killer = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.accept_bi().await.unwrap();
                let _ = quic_core::file::classify_incoming(&mut recv, Duration::from_secs(2)).await;
                let mut head = vec![0u8; 2];
                recv.read_exact(&mut head).await.unwrap();
                let mut rest = vec![0u8; u16::from_be_bytes([head[0], head[1]]) as usize];
                recv.read_exact(&mut rest).await.unwrap();
                send.write_all(&quic_core::file::encode_have(0)).await.unwrap();
                tokio::time::sleep(Duration::from_millis(300)).await;
                conn.close(7u32.into(), b"gone");
                tokio::time::sleep(Duration::from_millis(200)).await;
            })
        });
        let scratch = Scratch::new();
        let size = 64 * MIB;
        assert!(client.send_file(14, header(size), pattern_file(&scratch, size)));
        assert_eq!(sent_under(&mut events, 14), SendResult::Failed);
        events.wait(WAIT, |e| matches!(e, Event::Closed(_))).expect("closed");
        let at = |pred: &dyn Fn(&Event) -> bool| events.seen.iter().position(pred).unwrap();
        assert!(at(&|e| matches!(e, Event::FileSent { .. })) < at(&|e| matches!(e, Event::Closed(_))));
        killer.join().unwrap();
    }
    // ---------------------------------------------------------------- stopping from the receiving side, and a "no" in the middle (stage 2.9)

    /// Pushes a file whose source hands over `first` bytes and then stays silent for ever: the body is never complete, so only an answer that
    /// is read WHILE the body flows can end this send.
    fn push_that_stalls(conn: quinn::Connection, header: Header, first: Vec<u8>) -> JoinHandle<Result<Sent, SendError>> {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.open_bi().await.unwrap();
                let (_silent, rest) = tokio::io::duplex(64);
                let mut source = tokio::io::AsyncReadExt::chain(Cursor::new(first), rest);
                tokio::time::timeout(WAIT, send_file(&mut send, &mut recv, &header, &mut source)).await.expect("the sender never noticed the answer")
            })
        })
    }

    fn received_progress(events: &Events, wanted: u64) -> Vec<u64> {
        events.seen.iter().filter_map(|e| match e { Event::FileReceiveProgress { key, done } if *key == wanted => Some(*done), _ => None }).collect()
    }

    #[test]
    fn a_receiver_that_stops_in_the_middle_is_a_refusal_for_the_sender_and_the_same_file_resumes() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(5 * MIB + 99);
        let pusher = push_that_stalls(conn.clone(), header(data.len()), data[..3 * MIB].to_vec());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| matches!(e, Event::FileReceiveProgress { .. })).expect("no progress before the cancel");
        assert!(client.cancel_receive(key));
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Cancelled)));
        let failed = Event::FileFailed { key, code: Some(WireError::Cancelled) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        assert!(!has(&events, |e| matches!(e, Event::FileWritten { .. })));
        assert!(!client.cancel_receive(key), "there is nothing left to stop");
        std::thread::sleep(Duration::from_millis(200)); // a write that was under way when we stopped may still land
        let held = scratch.bytes().len() / MIB * MIB;
        assert!((MIB..=3 * MIB).contains(&held), "the partial was not kept: {held}");
        assert_eq!(digest(&scratch.bytes()[..held]), digest(&data[..held]));

        let again = push(conn, header(data.len()), data.clone());
        let second = match events.wait(WAIT, |e| matches!(e, Event::FileOffer { key: k, .. } if *k != key)) {
            Some(Event::FileOffer { key, .. }) => key,
            other => panic!("no second offer: {other:?}"),
        };
        assert!(client.file_decide(second, FileDecision::Accept { have: held as u64, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key: second }).expect("written");
        assert!(client.file_finish(second, Ok(())));
        assert_eq!(again.join().unwrap().unwrap().have, held as u64);
        assert_eq!(digest(&scratch.bytes()), digest(&data));
        assert_eq!(received_progress(&events, second).first(), Some(&(held as u64)), "a resumed file must not look as if it began again");
        client.close(0);
    }

    #[test]
    fn a_stop_after_the_last_byte_comes_too_late_and_changes_nothing() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(2 * MIB);
        let pusher = push(conn, header(data.len()), data.clone());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        assert!(!client.cancel_receive(key), "the file is complete: it is being put in place, not received");
        assert!(client.file_finish(key, Ok(())));
        pusher.join().unwrap().expect("delivered all the same");
        assert!(!has(&events, |e| matches!(e, Event::FileFailed { .. })));
        client.close(0);
    }

    #[test]
    fn a_stop_while_the_offer_still_waits_answers_the_sender_and_the_late_decision_finds_nobody() {
        let (client, mut events, conn, _server) = session(fast());
        let pusher = push(conn, header(10_000), file_pattern(10_000));
        let (key, _) = offer_key(&mut events);
        assert!(client.cancel_receive(key));
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Cancelled)));
        let failed = Event::FileFailed { key, code: Some(WireError::Cancelled) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        let scratch = Scratch::new();
        assert!(!client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        assert!(!client.cancel_receive(9_999), "a key nobody knows");
        client.close(0);
    }

    #[test]
    fn a_disk_that_fails_in_the_middle_reaches_the_sender_as_write_not_as_a_broken_link() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(6 * MIB);
        let pusher = push_that_stalls(conn, header(data.len()), data[..4 * MIB].to_vec());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        drop(scratch.open());
        // Read-only: the first block cannot be written.
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: File::open(&scratch.0).unwrap() }));
        assert_eq!(pusher.join().unwrap().unwrap_err(), SendError::Refused(Refusal::Known(WireError::Write)));
        let failed = Event::FileFailed { key, code: Some(WireError::Write) };
        assert_eq!(events.wait(WAIT, |e| *e == failed), Some(failed));
        client.close(0);
    }

    #[test]
    fn receive_progress_only_grows_and_is_not_sent_for_every_block() {
        let (client, mut events, conn, _server) = session(fast());
        let data = file_pattern(24 * MIB);
        let started = Instant::now();
        let pusher = push(conn, header(data.len()), data.clone());
        let (key, _) = offer_key(&mut events);
        let scratch = Scratch::new();
        assert!(client.file_decide(key, FileDecision::Accept { have: 0, file: scratch.open() }));
        events.wait(WAIT, |e| *e == Event::FileWritten { key }).expect("written");
        let progress = received_progress(&events, key);
        let most = 2 + started.elapsed().as_millis() / 250;
        assert!(!progress.is_empty() && progress.len() as u128 <= most, "{progress:?}, at most {most}");
        assert!(progress.windows(2).all(|w| w[0] < w[1]) && progress.iter().all(|d| *d <= data.len() as u64), "{progress:?}");
        assert!(client.file_finish(key, Ok(())));
        pusher.join().unwrap().unwrap();
        client.close(0);
    }

    /// The Mac's side of a file WE send, by hand: takes the header, answers `have` 0, reads `read` bytes of the body, then does `then`.
    fn answer_by_hand<F, Fut>(conn: quinn::Connection, read: usize, then: F) -> JoinHandle<()>
    where
        F: FnOnce(quinn::SendStream, quinn::RecvStream) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()>,
    {
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            runtime.block_on(async move {
                let (mut send, mut recv) = conn.accept_bi().await.unwrap();
                let mut buf = vec![0u8; 4096];
                recv.read(&mut buf).await.unwrap(); // the header (and maybe nothing else: the sender waits for `have`)
                send.write_all(&quic_core::file::encode_have(0)).await.unwrap();
                let mut body = vec![0u8; read];
                recv.read_exact(&mut body).await.unwrap();
                then(send, recv).await;
                conn.closed().await;
            })
        })
    }

    fn send_and_get_verdict(mac: impl FnOnce(quinn::Connection) -> JoinHandle<()>) -> SendResult {
        let (client, mut events, conn, _server) = session(fast());
        let mac = mac(conn);
        let scratch = Scratch::new();
        let size = 64 * MIB; // far more than any flow-control window, so the send cannot be over before the answer
        assert!(client.send_file(9, header(size), pattern_file(&scratch, size)));
        let result = sent_under(&mut events, 9);
        client.close(0);
        mac.join().unwrap();
        result
    }

    #[test]
    fn the_macs_stop_in_the_middle_is_a_refusal_even_when_the_stop_overtakes_the_answer() {
        let result = send_and_get_verdict(|conn| {
            answer_by_hand(conn, MIB, |mut send, mut recv| async move {
                recv.stop(1u32.into()).unwrap();
                tokio::time::sleep(Duration::from_millis(300)).await;
                send.write_all(&quic_core::file::encode_result(false, Some(WireError::Cancelled))).await.unwrap();
                send.finish().unwrap();
                let _ = send.stopped().await;
            })
        });
        assert_eq!(result, SendResult::Refused(WireError::Cancelled));
    }

    #[test]
    fn a_stream_that_is_stopped_without_an_answer_is_a_failure() {
        let started = Instant::now();
        let result = send_and_get_verdict(|conn| {
            answer_by_hand(conn, MIB, |send, mut recv| async move {
                recv.stop(1u32.into()).unwrap();
                tokio::time::sleep(Duration::from_secs(4)).await;
                drop(send);
            })
        });
        assert_eq!(result, SendResult::Failed);
        assert!(started.elapsed() < Duration::from_secs(8), "the wait for an answer must end");
    }

    #[test]
    fn an_ok_for_a_file_that_is_not_fully_sent_is_not_a_delivery() {
        let result = send_and_get_verdict(|conn| {
            answer_by_hand(conn, MIB, |mut send, _recv| async move {
                send.write_all(&quic_core::file::encode_result(true, None)).await.unwrap();
                tokio::time::sleep(Duration::from_secs(1)).await;
            })
        });
        assert_eq!(result, SendResult::Failed);
    }
}
