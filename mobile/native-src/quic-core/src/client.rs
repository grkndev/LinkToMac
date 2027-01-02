//! The phone-side QUIC client (plan stage 1.7). A library API with no JNI in it: `connect` starts a thread that owns a current-thread
//! tokio runtime and one connection; commands go in through a queue, events come out of one [`EventSink`] in order. The JNI layer is
//! only a translation of this API, which is what lets everything here be tested on the host against an in-process server.
//!
//! The session, as the Mac's listener speaks it (stage 1.6): the first bidirectional stream carries the 32 raw token bytes and is the
//! session stream; the server answers `OK\n` (go on) or `NO\n` + FIN (refused: the client closes by itself, because Network.framework
//! cannot close for us); later it may say `END\n`. Every other stream starts with its channel's varint. Datagrams are plain.
//!
//! Nothing here formats an address, port, fingerprint, token or line into an error or a log: failures are an [`ErrorCode`].

use std::collections::HashMap;
use std::io::SeekFrom;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc as std_mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::io::AsyncSeekExt;
use tokio::sync::{mpsc, oneshot};
use tokio::time::timeout;

use crate::batch::{ChunkBatcher, StreamMode};
use crate::channel::{ChannelParse, QuicChannel};
use crate::error::ErrorCode;
use crate::file::{
    classify_incoming, receive_file, refuse, send_source, FdSource, Header, Incoming, PatternReader, Progress, ReceiveError, Refusal, SendError, WireError, WriteProgress,
    FIRST_BYTE_TIMEOUT_MS,
};
use crate::params::ConnectParams;
use crate::pin::{client_config_with_flag, SERVER_NAME};
use crate::rate::{Carried, EncodeAs, Limits, RateController, Window, TICK_MS};
use crate::video::{self, DropPolicy, FrameHeader, Picture};

/// Application close codes (the peer sees them; they carry no data).
const CLOSE_NORMAL: u32 = 0;
const CLOSE_REFUSED: u32 = 1;
/// A stream we do not understand: STOP_SENDING with this code.
const STOP_UNKNOWN_CHANNEL: u32 = 1;
/// How many parts one `read_chunks` call may take (stage 0.6 finding 20).
const READ_PARTS: usize = 64;
/// How many file offers may wait for Kotlin's answer at once; more are refused `too-many` without asking (the Mac is one peer, so this is
/// only a bound on what a misbehaving one can make the phone hold).
const MAX_OPEN_OFFERS: usize = 8;
/// How often a file's progress is reported, in both directions: every MiB, but at most four times a second.
const PROGRESS_STEP: u64 = 1_048_576;
const PROGRESS_EVERY: Duration = Duration::from_millis(250);
/// After a refusal in the middle of a file: how long the sender gets to read the answer and stop by itself before we stop its stream.
const REFUSAL_LINGER: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stats {
    pub rtt_ms: u64,
    pub cwnd: u64,
    pub lost_packets: u64,
    pub congestion_events: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// The server accepted the token (`OK`): the session is open.
    Connected,
    /// The connection could not be opened (or the token was refused). Nothing else follows except `Closed`.
    Failed(ErrorCode),
    /// A line of the session stream that is not protocol (`OK`, `NO` and `END` are handled here).
    SessionLine(String),
    /// The server said `END`: the session is over and the connection is being closed.
    PeerEnded,
    Datagram(Vec<u8>),
    /// A unidirectional stream of a known channel arrived (an unknown channel is refused silently).
    UniStream { id: u64, channel: QuicChannel },
    /// Bytes of that stream; `fin` marks the end. File streams arrive in big pieces, media streams as they come.
    StreamData { id: u64, bytes: Vec<u8>, fin: bool },
    /// The Mac started a file stream and its header is valid (stage 2.3). The owner answers with [`Client::file_decide`] within
    /// [`Timeouts::file_decide`] (else the Mac is told `busy`). **Every offer ends with exactly one `FileWritten` or `FileFailed`.**
    FileOffer { key: u64, header: Header },
    /// Every byte of that offer is in the file we were given and synced; the Mac hears `ok` only once [`Client::file_finish`] says `Ok`
    /// (within [`Timeouts::file_finish`], else it hears `write`). The file's owner publishes it between the two.
    FileWritten { key: u64 },
    /// An offer ended without a `FileWritten`: we or Kotlin refused it (`Some(code)`, the code the Mac was sent) or the stream / connection
    /// broke (`None`). Whatever bytes arrived stay in the file: a retry resumes after them.
    FileFailed { key: u64, code: Option<WireError> },
    /// How many bytes of the offered file we hold (stage 2.9), the ones an earlier attempt left included. Not sent for every write.
    FileReceiveProgress { key: u64, done: u64 },
    /// The debug test sender finished ([`Client::send_test_file`], stage 2.4): `ok` = the Mac said the file is in its final place; `have` = how
    /// many bytes it already held (a resume); `ms` = from opening the stream to the verdict; `code` = the Mac's refusal when it sent one we know.
    TestFileSent { ok: bool, have: u64, ms: u64, code: Option<WireError> },
    /// How far the file sent under `key` has come (stage 2.5): bytes the sender has taken from the source, a resumed transfer's skipped
    /// bytes included. That is not delivery (the stream's flow control keeps it within a few MiB of it): only `FileSent` says the file arrived.
    FileProgress { key: u64, done: u64 },
    /// The file sent under `key` is over (stage 2.5). **Every `send_file` that returned true ends with exactly one `FileSent`, before `Closed`.**
    FileSent { key: u64, result: SendResult },
    /// Ask the encoder for a key frame (stage 3.4): the Mac wants one, or frames were left out. `left_out` = how many since the start.
    KeyFrameWanted { left_out: u64 },
    /// How the encoder should work from now on (stage 3.5): after [`Client::limit_video`], and whenever the link carries less or more than before.
    EncodeAs(EncodeAs),
    Stats(Stats),
    /// The end. `None`: we or the peer ended it. `Some(LinkLost)`: an open connection was lost. `Some(NoCredit)`: the Mac takes no more frames.
    Closed(Option<ErrorCode>),
}

/// How a file send ended ([`Event::FileSent`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SendResult {
    /// The receiver said the file is in its final place; `have` = what it already held (a resume), `ms` = from opening the stream to that.
    Ok { have: u64, ms: u64 },
    /// The receiver refused with a code we know (`space`, `bad-id`, …).
    Refused(WireError),
    /// [`Client::cancel_file`] stopped it. The receiver keeps what it got, so sending the file again resumes.
    Cancelled,
    /// The stream or the connection broke, the source ran short, or the receiver's answer made no sense.
    Failed,
}

/// Where events go. Called on the client's own thread, in order; keep it quick and never block.
pub trait EventSink: Send + Sync + 'static {
    fn event(&self, event: Event);
}

#[derive(Debug, Clone, Copy)]
pub struct Timeouts {
    /// The QUIC + TLS handshake.
    pub connect: Duration,
    /// The server's answer to the token. Longer than the Mac's 5 s token window, so the Mac's own refusal arrives first.
    pub token_reply: Duration,
    pub stats_every: Duration,
    /// How long `close` waits for the CONNECTION_CLOSE to leave the socket.
    pub close_wait: Duration,
    /// How long a file offer waits for [`Client::file_decide`] (the answer opens a MediaStore row, so it is not instant).
    pub file_decide: Duration,
    /// How long a written file waits for [`Client::file_finish`] (the answer makes the file visible).
    pub file_finish: Duration,
}

impl Default for Timeouts {
    fn default() -> Self {
        Self {
            connect: Duration::from_secs(5),
            token_reply: Duration::from_secs(6),
            stats_every: Duration::from_millis(500),
            close_wait: Duration::from_secs(2),
            file_decide: Duration::from_secs(10),
            file_finish: Duration::from_secs(30),
        }
    }
}

enum Command {
    SessionWrite(Vec<u8>),
    Datagram(Vec<u8>),
    OpenUni(QuicChannel, std_mpsc::Sender<Result<u64, ErrorCode>>),
    StreamWrite(u64, Vec<u8>),
    StreamFinish(u64),
    SendTestFile(Header),
    /// A real file send (stage 2.5): `file` is ours from here on and is closed when the transfer ends (or when this command is dropped).
    SendFile { key: u64, header: Header, file: std::fs::File },
    CancelFile(u64),
    Frame { channel: QuicChannel, pts_us: u64, picture: Option<Picture>, data: Bytes },
    LimitVideo(Limits),
    Close(u32),
}

/// The answer to a [`Event::FileOffer`].
#[derive(Debug)]
pub enum FileDecision {
    /// Write the body into `file` (already open for writing) after the first `have` bytes: the client seeks to `have` itself. The client
    /// owns the file from here on and closes it when the transfer ends (or at once when the answer is too late).
    Accept { have: u64, file: std::fs::File },
    Refuse(WireError),
}

/// Who waits for what: the file tasks park a sender here and the owner's answer finds it by key (from any thread).
#[derive(Default)]
struct FileGate {
    offers: Mutex<HashMap<u64, oneshot::Sender<FileDecision>>>,
    finishes: Mutex<HashMap<u64, oneshot::Sender<Result<(), WireError>>>>,
    /// Files being received that can still be stopped (from the offer until the last byte is written).
    cancels: Mutex<HashMap<u64, oneshot::Sender<()>>>,
}

/// One session toward the Mac. Dropping it closes the connection (without waiting); [`Client::close`] waits for the thread.
pub struct Client {
    tx: mpsc::UnboundedSender<Command>,
    thread: Mutex<Option<JoinHandle<()>>>,
    gate: Arc<FileGate>,
}

impl Client {
    /// Starts connecting. The outcome arrives as `Connected` or `Failed(code)`.
    pub fn connect(params: ConnectParams, sink: Arc<dyn EventSink>, timeouts: Timeouts) -> Client {
        let (tx, rx) = mpsc::unbounded_channel();
        let failed_sink = Arc::clone(&sink);
        let gate = Arc::new(FileGate::default());
        let run_gate = Arc::clone(&gate);
        let thread = std::thread::Builder::new().name("quic-core".into()).spawn(move || {
            let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_all().build() else {
                sink.event(Event::Failed(ErrorCode::Internal));
                return;
            };
            runtime.block_on(run(params, sink, timeouts, rx, run_gate));
        });
        let thread = match thread {
            Ok(handle) => Some(handle),
            Err(_) => {
                failed_sink.event(Event::Failed(ErrorCode::Internal));
                None
            }
        };
        Client { tx, thread: Mutex::new(thread), gate }
    }

    /// A line on the session stream (the newline is added). False when the client is gone.
    pub fn session_write(&self, line: &str) -> bool {
        let mut bytes = line.as_bytes().to_vec();
        bytes.push(b'\n');
        self.tx.send(Command::SessionWrite(bytes)).is_ok()
    }

    pub fn send_datagram(&self, bytes: &[u8]) -> bool {
        self.tx.send(Command::Datagram(bytes.to_vec())).is_ok()
    }

    /// Opens a unidirectional stream of `channel` and returns its id (waits at most 2 s: the peer may be out of stream credit).
    pub fn open_uni(&self, channel: QuicChannel) -> Result<u64, ErrorCode> {
        let (reply, answer) = std_mpsc::channel();
        self.tx.send(Command::OpenUni(channel, reply)).map_err(|_| ErrorCode::LinkLost)?;
        answer.recv_timeout(Duration::from_secs(2)).map_err(|_| ErrorCode::Timeout)?
    }

    pub fn stream_write(&self, id: u64, bytes: &[u8]) -> bool {
        self.tx.send(Command::StreamWrite(id, bytes.to_vec())).is_ok()
    }

    pub fn stream_finish(&self, id: u64) -> bool {
        self.tx.send(Command::StreamFinish(id)).is_ok()
    }

    /// DEBUG AID (stage 2.4): sends the Mac a file of `size` bytes of the test pattern ([`PatternReader`]) over a new bidirectional stream, so the
    /// Mac's receiver can be tried on a real device before the real sender exists (stage 2.5). The outcome is one [`Event::TestFileSent`].
    /// Nothing in the shipped app calls this; the only caller is the debug-only broadcast receiver. False when the client is gone or `id` /
    /// `name` are not usable (they are checked by the Mac as well: a bad id is exactly what some tests send on purpose).
    pub fn send_test_file(&self, size: u64, id: &str, name: &str) -> bool {
        let header = Header { dir: None, id: id.to_owned(), mime: "application/octet-stream".into(), mtime: 1_700_000_000, name: name.to_owned(), size };
        self.tx.send(Command::SendTestFile(header)).is_ok()
    }

    /// Sends `file` (an open, readable descriptor the caller no longer touches) to the Mac as `header` over a new bidirectional stream
    /// (stage 2.5). Progress comes as [`Event::FileProgress`], the end as exactly one [`Event::FileSent`]. False when the client is gone:
    /// the file is then closed, never leaked. `key` names this send in both events and in [`Client::cancel_file`]; the caller keeps keys unique.
    pub fn send_file(&self, key: u64, header: Header, file: std::fs::File) -> bool {
        self.tx.send(Command::SendFile { key, header, file }).is_ok()
    }

    /// Stops the send under `key`: its stream is reset, the Mac keeps the partial file, and the send ends with `FileSent { Cancelled }`
    /// (unless it had already ended). Callable from any thread.
    pub fn cancel_file(&self, key: u64) -> bool {
        self.tx.send(Command::CancelFile(key)).is_ok()
    }

    /// Answers a [`Event::FileOffer`]. False when nobody waits for `key` any more (too late, or the connection is gone): the file inside an
    /// `Accept` is then closed, never leaked. Callable from any thread.
    pub fn file_decide(&self, key: u64, decision: FileDecision) -> bool {
        answer(&self.gate.offers, key, decision)
    }

    /// Answers a [`Event::FileWritten`]: `Ok` once the file is in its final place (the Mac then hears `ok`), `Err(code)` otherwise (the Mac
    /// hears that code and keeps what it sent resumable). False when nobody waits for `key` any more.
    pub fn file_finish(&self, key: u64, result: Result<(), WireError>) -> bool {
        answer(&self.gate.finishes, key, result)
    }

    /// Stops the file being received under `key` (stage 2.9): the Mac hears `cancelled`, what arrived stays in the file (a later attempt
    /// resumes) and the offer ends with `FileFailed { Some(Cancelled) }`. False when there is nothing to stop any more, which includes a file
    /// whose last byte is already written: it is finished, not cancelled. Callable from any thread.
    pub fn cancel_receive(&self, key: u64) -> bool {
        answer(&self.gate.cancels, key, ())
    }

    /// Sends one encoded frame on a stream of its own (stage 3.4); `picture` for a key frame and only then. Frames are left out when the link does
    /// not keep up ([`DropPolicy`]), and then, or when the Mac asks, [`Event::KeyFrameWanted`] follows. Never blocks. False when the client is
    /// gone or the frame is empty or larger than [`video::MAX_FRAME_BYTES`].
    pub fn send_frame(&self, channel: QuicChannel, pts_us: u64, picture: Option<Picture>, data: Bytes) -> bool {
        if data.is_empty() || data.len() > video::MAX_FRAME_BYTES {
            return false;
        }
        self.tx.send(Command::Frame { channel, pts_us, picture, data }).is_ok()
    }

    /// What the user allows the picture to take (stage 3.5); from the first call on [`Event::EncodeAs`] says how to encode. May be called again at
    /// any time. Without it the frames are sent as they come.
    pub fn limit_video(&self, limits: Limits) -> bool {
        self.tx.send(Command::LimitVideo(limits)).is_ok()
    }

    /// Closes the connection and waits for the client thread (which gives the CONNECTION_CLOSE time to leave).
    pub fn close(&self, code: u32) {
        let _ = self.tx.send(Command::Close(code));
        let handle = self.thread.lock().ok().and_then(|mut slot| slot.take());
        if let Some(handle) = handle {
            let _ = handle.join();
        }
    }
}

/// Hands `value` to whoever waits under `key`. False when nobody waits or the waiter has just given up (its receiver is gone): the value is
/// then dropped here, which for a [`FileDecision::Accept`] closes the file instead of leaking the descriptor.
fn answer<T>(waiting: &Mutex<HashMap<u64, oneshot::Sender<T>>>, key: u64, value: T) -> bool {
    let Some(sender) = waiting.lock().ok().and_then(|mut map| map.remove(&key)) else { return false };
    sender.send(value).is_ok()
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = self.tx.send(Command::Close(CLOSE_NORMAL));
    }
}

fn classify(error: &quinn::ConnectionError, mismatch: &AtomicBool) -> ErrorCode {
    if mismatch.load(Ordering::SeqCst) {
        return ErrorCode::FpMismatch;
    }
    match error {
        quinn::ConnectionError::TimedOut => ErrorCode::Timeout,
        quinn::ConnectionError::TransportError(_) | quinn::ConnectionError::VersionMismatch => ErrorCode::Protocol,
        _ => ErrorCode::LinkLost,
    }
}

/// Reads newline-terminated lines from a stream.
struct LineReader {
    recv: quinn::RecvStream,
    buf: Vec<u8>,
}

impl LineReader {
    fn new(recv: quinn::RecvStream) -> Self {
        Self { recv, buf: Vec::new() }
    }

    /// The next line, or `None` when the stream ended without one.
    async fn next_line(&mut self) -> Result<Option<String>, quinn::ReadError> {
        loop {
            if let Some(pos) = self.buf.iter().position(|&b| b == b'\n') {
                let line: Vec<u8> = self.buf.drain(..=pos).collect();
                return Ok(Some(String::from_utf8_lossy(&line[..line.len() - 1]).into_owned()));
            }
            match self.recv.read_chunk(4096, true).await? {
                Some(chunk) => self.buf.extend_from_slice(&chunk.bytes),
                None => return Ok(None),
            }
        }
    }
}

async fn finish_connection(conn: &quinn::Connection, endpoint: &quinn::Endpoint, code: u32, wait: Duration) {
    conn.close(code.into(), b"");
    let _ = timeout(wait, endpoint.wait_idle()).await;
}

async fn run(params: ConnectParams, sink: Arc<dyn EventSink>, timeouts: Timeouts, mut rx: mpsc::UnboundedReceiver<Command>, gate: Arc<FileGate>) {
    let Ok((config, mismatch)) = client_config_with_flag(&params.fp) else {
        sink.event(Event::Failed(ErrorCode::Internal));
        return;
    };
    let bind: SocketAddr = if params.addr.is_ipv6() { ([0u16; 8], 0).into() } else { ([0u8; 4], 0).into() };
    let Ok(mut endpoint) = quinn::Endpoint::client(bind) else {
        sink.event(Event::Failed(ErrorCode::Internal));
        return;
    };
    endpoint.set_default_client_config(config);
    let Ok(connecting) = endpoint.connect(params.addr, SERVER_NAME) else {
        sink.event(Event::Failed(ErrorCode::Internal));
        return;
    };
    let conn = match timeout(timeouts.connect, connecting).await {
        Err(_) => {
            sink.event(Event::Failed(ErrorCode::Timeout));
            return;
        }
        Ok(Err(error)) => {
            sink.event(Event::Failed(classify(&error, &mismatch)));
            return;
        }
        Ok(Ok(conn)) => conn,
    };

    // The session stream: token out, `OK`/`NO` back.
    let Ok((mut session_tx, session_rx)) = conn.open_bi().await else {
        sink.event(Event::Failed(ErrorCode::LinkLost));
        return;
    };
    if session_tx.write_all(&params.tok).await.is_err() {
        sink.event(Event::Failed(ErrorCode::LinkLost));
        return;
    }
    let mut lines = LineReader::new(session_rx);
    let verdict = match timeout(timeouts.token_reply, lines.next_line()).await {
        Err(_) => Err(ErrorCode::Timeout),
        Ok(Err(_)) => Err(ErrorCode::LinkLost),
        Ok(Ok(Some(line))) if line == "OK" => Ok(()),
        Ok(Ok(Some(line))) if line == "NO" => Err(ErrorCode::TokenRejected),
        Ok(Ok(_)) => Err(ErrorCode::Protocol),
    };
    if let Err(code) = verdict {
        // A refusal is the end: the server cannot close the connection for us, so we do it ourselves.
        finish_connection(&conn, &endpoint, CLOSE_REFUSED, timeouts.close_wait).await;
        sink.event(Event::Failed(code));
        return;
    }
    sink.event(Event::Connected);

    let next_id = Arc::new(AtomicU64::new(1));
    let (said_tx, mut said_rx) = mpsc::unbounded_channel::<PeerSaid>();
    let _ = session_tx.set_priority(video::SESSION_PRIORITY);
    spawn_session_reader(lines, Arc::clone(&sink), said_tx);
    spawn_datagram_reader(conn.clone(), Arc::clone(&sink));
    spawn_uni_acceptor(conn.clone(), Arc::clone(&sink), Arc::clone(&next_id));
    let file_tasks = spawn_bi_acceptor(conn.clone(), Arc::clone(&sink), Arc::clone(&next_id), gate, timeouts);
    spawn_stats(conn.clone(), Arc::clone(&sink), timeouts.stats_every);

    let mut streams: HashMap<u64, quinn::SendStream> = HashMap::new();
    let mut test_sends = tokio::task::JoinSet::new();
    let mut cancels: HashMap<u64, oneshot::Sender<()>> = HashMap::new();
    let mut frames = Frames::new(conn.clone(), Arc::clone(&sink));
    let mut close_code = CLOSE_NORMAL;
    let outcome = loop {
        tokio::select! {
            command = rx.recv() => match command {
                None => break None,
                Some(Command::Close(code)) => { close_code = code; break None; }
                Some(Command::SessionWrite(bytes)) => {
                    if session_tx.write_all(&bytes).await.is_err() { break Some(ErrorCode::LinkLost); }
                }
                Some(Command::Datagram(bytes)) => {
                    // A datagram is best effort: too big or not ready is dropped, not an error of the session.
                    let _ = conn.send_datagram(Bytes::from(bytes));
                }
                Some(Command::OpenUni(channel, reply)) => {
                    let result = open_uni(&conn, channel, &next_id, &mut streams).await;
                    let _ = reply.send(result);
                }
                Some(Command::StreamWrite(id, bytes)) => {
                    if let Some(stream) = streams.get_mut(&id) {
                        if stream.write_all(&bytes).await.is_err() { streams.remove(&id); }
                    }
                }
                Some(Command::StreamFinish(id)) => {
                    if let Some(mut stream) = streams.remove(&id) { let _ = stream.finish(); }
                }
                Some(Command::SendTestFile(header)) => {
                    test_sends.spawn(send_test_file_task(conn.clone(), Arc::clone(&sink), header));
                }
                Some(Command::SendFile { key, header, file }) => {
                    let (cancel_tx, cancel_rx) = oneshot::channel();
                    cancels.insert(key, cancel_tx);
                    test_sends.spawn(send_file_task(conn.clone(), Arc::clone(&sink), key, header, file, cancel_rx));
                }
                Some(Command::CancelFile(key)) => {
                    if let Some(cancel) = cancels.remove(&key) { let _ = cancel.send(()); }
                }
                Some(Command::Frame { channel, pts_us, picture, data }) => frames.send(channel, pts_us, picture, data),
                Some(Command::LimitVideo(limits)) => frames.limit(limits),
            },
            no_credit = frames.step() => if no_credit { break Some(ErrorCode::NoCredit); },
            // Only a real END ends the session cleanly. The reader task also drops its sender when the connection dies; that closed channel
            // must not look like an END (the pattern disables this branch then, and `conn.closed()` reports the loss).
            Some(said) = said_rx.recv() => match said {
                PeerSaid::End => break None,
                PeerSaid::WantsKeyFrame => frames.peer_asked(),
            },
            _ = conn.closed() => break Some(ErrorCode::LinkLost),
        }
    };
    drop(frames);
    if matches!(outcome, None | Some(ErrorCode::NoCredit)) {
        finish_connection(&conn, &endpoint, close_code, timeouts.close_wait).await;
    }
    // The connection is over, so every file task fails on its next read. They must be allowed to SAY so (their `FileFailed` events come before
    // `Closed`): dropping the runtime now would cancel them silently and the owner would count those transfers as running forever.
    let _ = timeout(Duration::from_secs(2), file_tasks).await;
    // The same for a debug test send that was still running: it must report (its transfer failed) before `Closed`.
    let _ = timeout(Duration::from_secs(2), async { while test_sends.join_next().await.is_some() {} }).await;
    sink.event(Event::Closed(outcome));
}

/// The code a cancelled file stream is reset with (the Mac only needs to see a reset, not read this).
const STREAM_CANCELLED: u32 = 1;

/// One real file send (stage 2.5): a new bidirectional stream, the file protocol with the descriptor as the source, progress while it runs
/// and exactly one verdict at the end. A cancel drops the stream mid-flight (quinn resets it), which the Mac reads as a broken transfer and
/// answers by keeping its partial file.
async fn send_file_task(conn: quinn::Connection, sink: Arc<dyn EventSink>, key: u64, header: Header, file: std::fs::File, mut cancel: oneshot::Receiver<()>) {
    let started = Instant::now();
    let progress_sink = Arc::clone(&sink);
    let mut source = Progress::new(
        Box::new(FdSource::new(file)),
        PROGRESS_STEP,
        PROGRESS_EVERY,
        Box::new(move |done| progress_sink.event(Event::FileProgress { key, done })),
    );
    // A cancel whose sender is gone (the session is ending anyway) must not look like a cancel: it never fires.
    let cancelled = async {
        if (&mut cancel).await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    tokio::pin!(cancelled);
    let opened = tokio::select! {
        streams = conn.open_bi() => Some(streams.map_err(|e| SendError::Io(e.to_string()))),
        _ = &mut cancelled => None,
    };
    let outcome = match opened {
        None => None,
        Some(Err(e)) => Some(Err(e)),
        Some(Ok((mut send, mut recv))) => {
            let result = tokio::select! {
                result = send_source(&mut send, &mut recv, &header, &mut source) => Some(result),
                _ = &mut cancelled => None,
            };
            if matches!(result, None | Some(Err(SendError::Refused(_)))) {
                // Dropping a quinn send stream FINISHES it, which the Mac would read as a complete (but short) file and throw the partial
                // one away. A reset is a broken transfer: the Mac keeps what it has and the next attempt resumes. (After a refusal in the middle the Mac has already ended it; the reset only stops the rest.)
                let _ = send.reset(quinn::VarInt::from_u32(STREAM_CANCELLED));
            }
            result
        }
    };
    let ms = started.elapsed().as_millis() as u64;
    sink.event(Event::FileSent {
        key,
        result: match outcome {
            None => SendResult::Cancelled,
            Some(Ok(sent)) => SendResult::Ok { have: sent.have, ms },
            Some(Err(SendError::Refused(Refusal::Known(code)))) => SendResult::Refused(code),
            Some(Err(_)) => SendResult::Failed,
        },
    });
}

/// One debug test send: a new bidirectional stream, the file protocol with a pattern source, one event with the verdict.
async fn send_test_file_task(conn: quinn::Connection, sink: Arc<dyn EventSink>, header: Header) {
    let started = Instant::now();
    let outcome = async {
        let (mut send, mut recv) = conn.open_bi().await.map_err(|e| SendError::Io(e.to_string()))?;
        send_source(&mut send, &mut recv, &header, &mut PatternReader::new(header.size)).await
    }
    .await;
    let ms = started.elapsed().as_millis() as u64;
    sink.event(match outcome {
        Ok(sent) => Event::TestFileSent { ok: true, have: sent.have, ms, code: None },
        Err(SendError::Refused(Refusal::Known(code))) => Event::TestFileSent { ok: false, have: 0, ms, code: Some(code) },
        Err(_) => Event::TestFileSent { ok: false, have: 0, ms, code: None },
    });
}

async fn open_uni(
    conn: &quinn::Connection,
    channel: QuicChannel,
    next_id: &AtomicU64,
    streams: &mut HashMap<u64, quinn::SendStream>,
) -> Result<u64, ErrorCode> {
    let mut stream = timeout(Duration::from_secs(2), conn.open_uni())
        .await
        .map_err(|_| ErrorCode::Timeout)?
        .map_err(|_| ErrorCode::LinkLost)?;
    stream.write_all(&channel.header()).await.map_err(|_| ErrorCode::LinkLost)?;
    let id = next_id.fetch_add(1, Ordering::SeqCst);
    streams.insert(id, stream);
    Ok(id)
}

/// What the Mac says on the session stream that the client handles itself.
enum PeerSaid {
    End,
    WantsKeyFrame,
}

/// How one frame's stream ended.
#[derive(Clone, Copy, PartialEq, Eq)]
enum FrameEnd {
    Arrived,
    /// It was taken back, or the connection broke (which the main loop sees by itself).
    Over,
    NoCredit,
}

/// How long a frame may wait for the Mac to let its stream begin.
const CREDIT_WAIT: Duration = Duration::from_secs(2);

/// The frames on their way, each on a stream and in a task of its own, so that a slow link holds up neither the commands nor a newer frame.
struct Frames {
    conn: quinn::Connection,
    sink: Arc<dyn EventSink>,
    policy: DropPolicy,
    started: Instant,
    tasks: tokio::task::JoinSet<(u32, FrameEnd)>,
    /// What is on its way: how to take it back, how large it is and when it was sent.
    under_way: HashMap<u32, (oneshot::Sender<()>, u64, Instant)>,
    rate: Option<RateController>,
    window: Window,
    carried: Carried,
    next_tick: tokio::time::Instant,
}

impl Frames {
    fn new(conn: quinn::Connection, sink: Arc<dyn EventSink>) -> Self {
        Self { conn, sink, policy: DropPolicy::default(), started: Instant::now(), tasks: tokio::task::JoinSet::new(), under_way: HashMap::new(), rate: None, window: Window::default(), carried: Carried::default(), next_tick: tokio::time::Instant::now() }
    }

    fn now_ms(&self) -> u64 {
        self.started.elapsed().as_millis() as u64
    }

    fn send(&mut self, channel: QuicChannel, pts_us: u64, picture: Option<Picture>, data: Bytes) {
        let offer = self.policy.offer(self.now_ms(), picture.is_some());
        let size = data.len() as u64;
        self.window.made += size;
        if offer.fell_behind {
            if let Some(now) = self.rate.as_mut().and_then(RateController::fell_behind) {
                self.carried.smaller_frames();
                self.sink.event(Event::EncodeAs(now)); // before the key frame is asked for, below
            }
        }
        for old in offer.abandon {
            if let Some((stop, ..)) = self.under_way.remove(&old) {
                let _ = stop.send(());
            }
        }
        if offer.send {
            let header = FrameHeader { channel, frame_no: offer.frame_no, pts_us, length: data.len() as u32, picture };
            let (stop_tx, stop_rx) = oneshot::channel();
            self.under_way.insert(offer.frame_no, (stop_tx, size, Instant::now()));
            self.tasks.spawn(frame_task(self.conn.clone(), header, data, stop_rx));
        }
        self.ask();
    }

    fn limit(&mut self, limits: Limits) {
        let now = match &mut self.rate {
            Some(rate) => rate.allow(limits),
            None => {
                self.next_tick = tokio::time::Instant::now() + Duration::from_millis(TICK_MS);
                self.rate.insert(RateController::new(limits)).current()
            }
        };
        self.sink.event(Event::EncodeAs(now));
    }

    fn tick(&mut self) {
        self.next_tick += Duration::from_millis(TICK_MS);
        let window = std::mem::take(&mut self.window);
        let before = self.rate.as_ref().map(|rate| rate.current().kbps);
        if let Some(now) = self.rate.as_mut().and_then(|rate| rate.tick(&window)) {
            if before.is_some_and(|kbps| now.kbps < kbps) {
                self.carried.smaller_frames();
            }
            self.sink.event(Event::EncodeAs(now));
        }
    }

    fn peer_asked(&mut self) {
        self.policy.peer_asked();
        self.ask();
    }

    fn ask(&mut self) {
        if self.policy.ask_now(self.now_ms()) {
            self.sink.event(Event::KeyFrameWanted { left_out: self.policy.left_out() });
        }
    }

    /// Waits for the next thing that happens to a frame on its way. True: the Mac lets no more streams begin. Nothing is lost when this future
    /// is dropped half way (the main loop drops it whenever a command comes first).
    async fn step(&mut self) -> bool {
        let ended = tokio::select! {
            Some(ended) = self.tasks.join_next() => ended.ok(),
            _ = tokio::time::sleep(Duration::from_millis(100)), if self.policy.is_waiting() => None,
            _ = tokio::time::sleep_until(self.next_tick), if self.rate.is_some() => {
                self.tick();
                None
            }
            else => std::future::pending().await,
        };
        if let Some((frame_no, end)) = ended {
            self.policy.done(frame_no, self.now_ms());
            if let (Some((_, size, sent)), FrameEnd::Arrived) = (self.under_way.remove(&frame_no), end) {
                let ms = |at: Instant| (at - self.started).as_secs_f64() * 1000.0;
                let (sent, now) = (ms(sent), ms(Instant::now()));
                self.carried.arrived(sent, now, size, &mut self.window);
            }
            if end == FrameEnd::NoCredit {
                return true;
            }
        }
        self.ask();
        false
    }
}

async fn frame_task(conn: quinn::Connection, header: FrameHeader, data: Bytes, mut stop: oneshot::Receiver<()>) -> (u32, FrameEnd) {
    let frame_no = header.frame_no;
    let opened = tokio::select! {
        opened = timeout(CREDIT_WAIT, conn.open_uni()) => opened,
        _ = &mut stop => return (frame_no, FrameEnd::Over),
    };
    let mut stream = match opened {
        Err(_) => return (frame_no, FrameEnd::NoCredit),
        Ok(Err(_)) => return (frame_no, FrameEnd::Over),
        Ok(Ok(stream)) => stream,
    };
    let _ = stream.set_priority(video::priority(frame_no));
    let arrived = async {
        stream.write_all_chunks(&mut [video::encode_header(&header).into(), data]).await.ok()?;
        stream.finish().ok()?;
        stream.stopped().await.ok()
    };
    let end = tokio::select! {
        arrived = arrived => if arrived.is_some() { FrameEnd::Arrived } else { FrameEnd::Over },
        _ = &mut stop => FrameEnd::Over,
    };
    if end == FrameEnd::Over {
        // Also after `finish`: what is not sent yet is then thrown away instead of taking the key frame's place.
        let _ = stream.reset(quinn::VarInt::from_u32(STREAM_CANCELLED));
    }
    (frame_no, end)
}

fn spawn_session_reader(mut lines: LineReader, sink: Arc<dyn EventSink>, said: mpsc::UnboundedSender<PeerSaid>) {
    tokio::spawn(async move {
        loop {
            match lines.next_line().await {
                Ok(Some(line)) if line == "END" => {
                    sink.event(Event::PeerEnded);
                    let _ = said.send(PeerSaid::End);
                    return;
                }
                Ok(Some(line)) if line == video::KEY_REQUEST => {
                    let _ = said.send(PeerSaid::WantsKeyFrame);
                }
                Ok(Some(line)) => sink.event(Event::SessionLine(line)),
                // The session stream closing or failing is the connection's business (`conn.closed()` reports it).
                Ok(None) | Err(_) => return,
            }
        }
    });
}

fn spawn_datagram_reader(conn: quinn::Connection, sink: Arc<dyn EventSink>) {
    tokio::spawn(async move {
        while let Ok(datagram) = conn.read_datagram().await {
            sink.event(Event::Datagram(datagram.to_vec()));
        }
    });
}

fn spawn_stats(conn: quinn::Connection, sink: Arc<dyn EventSink>, every: Duration) {
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(every);
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ticker.tick().await; // the first tick is immediate
        loop {
            ticker.tick().await;
            if conn.close_reason().is_some() {
                return;
            }
            let path = conn.stats().path;
            sink.event(Event::Stats(Stats {
                rtt_ms: path.rtt.as_millis() as u64,
                cwnd: path.cwnd,
                lost_packets: path.lost_packets,
                congestion_events: path.congestion_events,
            }));
        }
    });
}

fn spawn_uni_acceptor(conn: quinn::Connection, sink: Arc<dyn EventSink>, next_id: Arc<AtomicU64>) {
    tokio::spawn(async move {
        while let Ok(recv) = conn.accept_uni().await {
            let id = next_id.fetch_add(1, Ordering::SeqCst);
            tokio::spawn(read_uni(recv, id, Arc::clone(&sink)));
        }
    });
}

/// One incoming unidirectional stream: its channel first, then its bytes (batched for files, immediate for media).
async fn read_uni(mut recv: quinn::RecvStream, id: u64, sink: Arc<dyn EventSink>) {
    let mut head: Vec<u8> = Vec::new();
    let (channel, rest) = loop {
        match recv.read_chunk(4096, true).await {
            Ok(Some(chunk)) => head.extend_from_slice(&chunk.bytes),
            _ => return, // ended before saying what it is
        }
        match QuicChannel::parse(&head) {
            ChannelParse::NeedMoreBytes => continue,
            ChannelParse::Unknown(..) => {
                let _ = recv.stop(STOP_UNKNOWN_CHANNEL.into());
                return;
            }
            ChannelParse::Known(channel, consumed) => break (channel, head.split_off(consumed)),
        }
    };
    sink.event(Event::UniStream { id, channel });
    match StreamMode::for_channel(channel) {
        StreamMode::Immediate => {
            if !rest.is_empty() {
                sink.event(Event::StreamData { id, bytes: rest, fin: false });
            }
            loop {
                match recv.read_chunk(64 * 1024, true).await {
                    Ok(Some(chunk)) => sink.event(Event::StreamData { id, bytes: chunk.bytes.to_vec(), fin: false }),
                    Ok(None) => break,
                    Err(_) => return,
                }
            }
            sink.event(Event::StreamData { id, bytes: Vec::new(), fin: true });
        }
        StreamMode::Batched(threshold) => {
            let mut batcher = ChunkBatcher::new(threshold);
            if let Some(piece) = batcher.push(rest) {
                sink.event(Event::StreamData { id, bytes: piece, fin: false });
            }
            let mut parts = vec![Bytes::new(); READ_PARTS];
            loop {
                match recv.read_chunks(&mut parts).await {
                    Ok(Some(count)) => {
                        for part in &parts[..count] {
                            if let Some(piece) = batcher.push_slice(part) {
                                sink.event(Event::StreamData { id, bytes: piece, fin: false });
                            }
                        }
                    }
                    Ok(None) => break,
                    Err(_) => return,
                }
            }
            // The end of the stream releases what is left, together with the end marker.
            sink.event(Event::StreamData { id, bytes: batcher.finish().unwrap_or_default(), fin: true });
        }
    }
}

/// Streams the Mac starts toward us (the session stream is ours, so it never comes through here). Each is judged by its first byte, in its
/// own task: one that never says anything must not hold up a real one (stage 2.2 item 7).
///
/// The returned handle finishes once the connection is gone AND every file task has reported its end.
fn spawn_bi_acceptor(
    conn: quinn::Connection,
    sink: Arc<dyn EventSink>,
    next_id: Arc<AtomicU64>,
    gate: Arc<FileGate>,
    timeouts: Timeouts,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut tasks = tokio::task::JoinSet::new();
        while let Ok((send, recv)) = conn.accept_bi().await {
            let key = next_id.fetch_add(1, Ordering::SeqCst);
            tasks.spawn(serve_file_stream(send, recv, key, Arc::clone(&sink), Arc::clone(&gate), timeouts, conn.clone()));
            while tasks.try_join_next().is_some() {} // reap what has finished, so a long session does not collect them
        }
        while tasks.join_next().await.is_some() {}
    })
}

/// One incoming bidirectional stream: if it is a file, offer it to the owner and write it where the owner says.
async fn serve_file_stream(
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
    key: u64,
    sink: Arc<dyn EventSink>,
    gate: Arc<FileGate>,
    timeouts: Timeouts,
    conn: quinn::Connection,
) {
    let seed = match classify_incoming(&mut recv, Duration::from_millis(FIRST_BYTE_TIMEOUT_MS)).await {
        Incoming::File(seed) => seed,
        Incoming::Other(_) => {
            let _ = recv.stop(STOP_UNKNOWN_CHANNEL.into());
            return;
        }
        Incoming::Ignored => return,
    };
    let (cancel_tx, cancel_rx) = oneshot::channel();
    if let Ok(mut cancels) = gate.cancels.lock() {
        cancels.insert(key, cancel_tx);
    }
    let finishing = Arc::new(AtomicBool::new(false));
    let offered = Arc::new(AtomicBool::new(false));
    let written = Arc::new(AtomicBool::new(false));

    let accept = {
        let (sink, gate, offered, conn) = (Arc::clone(&sink), Arc::clone(&gate), Arc::clone(&offered), conn.clone());
        move |header: Header| async move {
            let (answer, waiting) = oneshot::channel();
            {
                let mut offers = gate.offers.lock().map_err(|_| WireError::Busy)?;
                if offers.len() >= MAX_OPEN_OFFERS {
                    return Err(WireError::TooMany);
                }
                offers.insert(key, answer);
            }
            offered.store(true, Ordering::SeqCst);
            sink.event(Event::FileOffer { key, header });
            // A connection that dies while we wait ends the wait: nobody is left to answer.
            let decision = tokio::select! {
                answer = timeout(timeouts.file_decide, waiting) => answer.ok().and_then(Result::ok),
                _ = conn.closed() => None,
            };
            if let Ok(mut offers) = gate.offers.lock() {
                offers.remove(&key); // a decision that arrives from now on finds nobody and its file is closed by the caller
            }
            match decision {
                Some(FileDecision::Accept { have, file }) => {
                    let mut file = tokio::fs::File::from_std(file);
                    file.seek(SeekFrom::Start(have)).await.map_err(|_| WireError::Write)?;
                    let progress = Box::new(move |done| sink.event(Event::FileReceiveProgress { key, done }));
                    Ok((have, WriteProgress::new(file, have, PROGRESS_STEP, PROGRESS_EVERY, progress)))
                }
                Some(FileDecision::Refuse(code)) => Err(code),
                None => Err(WireError::Busy),
            }
        }
    };
    let finalize = {
        let (sink, gate, written, finishing, conn) = (Arc::clone(&sink), Arc::clone(&gate), Arc::clone(&written), Arc::clone(&finishing), conn.clone());
        move |file: WriteProgress<tokio::fs::File>, _header: Header| async move {
            // Every byte is here: from now on it is a finished file, and a cancel no longer applies.
            finishing.store(true, Ordering::SeqCst);
            if let Ok(mut cancels) = gate.cancels.lock() {
                cancels.remove(&key);
            }
            let file = file.into_inner();
            // The Kotlin `force(false)`: what the file holds is on disk before anybody is told it is complete.
            file.sync_data().await.map_err(|_| WireError::Write)?;
            drop(file);
            let (answer, waiting) = oneshot::channel();
            gate.finishes.lock().map_err(|_| WireError::Write)?.insert(key, answer);
            written.store(true, Ordering::SeqCst);
            sink.event(Event::FileWritten { key });
            let result = tokio::select! {
                answer = timeout(timeouts.file_finish, waiting) => answer.ok().and_then(Result::ok),
                _ = conn.closed() => None,
            };
            if let Ok(mut finishes) = gate.finishes.lock() {
                finishes.remove(&key);
            }
            result.unwrap_or(Err(WireError::Write))
        }
    };

    // A cancel whose sender is gone (the file is finishing) never fires, and one that was sent just before that is too late.
    let cancelled = async {
        if cancel_rx.await.is_err() || finishing.load(Ordering::SeqCst) {
            std::future::pending::<()>().await;
        }
    };
    let finished = tokio::select! {
        biased;
        result = receive_file(&mut recv, &mut send, &seed, accept, finalize) => Some(result),
        _ = cancelled => None,
    };
    let result = match finished {
        Some(result) => result.map(|_| ()),
        None => refuse(&mut send, WireError::Cancelled).await,
    };
    if let Ok(mut cancels) = gate.cancels.lock() {
        cancels.remove(&key);
    }
    if let Ok(mut offers) = gate.offers.lock() {
        offers.remove(&key); // a cancel can end the wait for a decision; the late decision must find nobody
    }
    // One terminal event per offer: `FileWritten` already was one, so only an offer that never got there ends here.
    if let Err(error) = result {
        if offered.load(Ordering::SeqCst) && !written.load(Ordering::SeqCst) {
            let code = match &error {
                ReceiveError::Refused(code) => Some(*code),
                ReceiveError::NotFile | ReceiveError::Io(_) => None,
            };
            sink.event(Event::FileFailed { key, code });
        }
        if matches!(error, ReceiveError::Refused(_)) {
            // Dropping `recv` now would stop the sender's stream, and that stop can overtake the answer. A sender that listens resets the
            // stream as soon as it has read the answer; one that does not is stopped after a moment.
            let _ = timeout(REFUSAL_LINGER, recv.received_reset()).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixStream;

    #[test]
    fn an_answer_that_arrives_after_the_waiter_gave_up_closes_its_file() {
        // The waiter timed out between the lookup and the send: its receiver is gone while the entry was still in the map.
        let map: Mutex<HashMap<u64, oneshot::Sender<FileDecision>>> = Mutex::new(HashMap::new());
        let (sender, receiver) = oneshot::channel();
        map.lock().unwrap().insert(7, sender);
        drop(receiver);
        let (ours, mut theirs) = UnixStream::pair().unwrap();
        theirs.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let file = std::fs::File::from(OwnedFd::from(ours));
        assert!(!answer(&map, 7, FileDecision::Accept { have: 0, file }), "nobody got it, so it must not say delivered");
        let mut byte = [0u8; 1];
        assert_eq!(theirs.read(&mut byte).unwrap(), 0, "the descriptor of an undelivered answer must be closed, not leaked");
    }

    #[test]
    fn an_answer_nobody_waits_for_is_not_delivered() {
        let map: Mutex<HashMap<u64, oneshot::Sender<Result<(), WireError>>>> = Mutex::new(HashMap::new());
        assert!(!answer(&map, 1, Ok(())));
        let (sender, mut receiver) = oneshot::channel();
        map.lock().unwrap().insert(1, sender);
        assert!(answer(&map, 1, Err(WireError::Write)));
        assert_eq!(receiver.try_recv().unwrap(), Err(WireError::Write));
        assert!(!answer(&map, 1, Ok(())), "an answer is taken once");
    }
}
