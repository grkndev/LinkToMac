//! The bytes of one QUIC file stream (stage 2.2 of `docs/plans/2026-11-14-quic-data-plane.md`, Faz 2): one bidirectional stream per file.
//!
//! ```text
//! sender   ->  0x01 (the file channel varint)  ‖  header message
//! receiver ->  {"have":N}  or  {"err":"…","ok":false}          (N = bytes it already holds, 0 <= N <= size)
//! sender   ->  exactly size - have raw bytes, then it closes its side
//! receiver ->  {"ok":true}  (only after the file is in its final place)  or  {"err":"…","ok":false}
//! ```
//!
//! Every message is `u16 BE length ‖ JSON`. This module is the codec and the rules; the Swift twin is `Quic/QuicFileStream.swift` and the Kotlin
//! one `quic/QuicFileStream.kt`, and all three run the `file_stream` section of `protocol-vectors/quic-control.json`. It never touches a file
//! name: the receivers sanitise name and directory themselves; this layer checks syntax and limits only.

use std::future::Future;
use std::time::Duration;

use crate::batch::{ChunkBatcher, FILE_BATCH_BYTES};
use crate::channel::{ChannelParse, QuicChannel};
use serde_json::{Map, Value};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::timeout;

pub const HEADER_MAX_BYTES: usize = 4096;
pub const NAME_MAX_BYTES: usize = 200;
pub const MIME_MAX_BYTES: usize = 255;
/// How long a receiver waits for the first byte of a bidirectional stream before it ignores the stream (Network.framework's reserved,
/// byte-less server-initiated stream, see the plan's stage 2.2 item 7).
pub const FIRST_BYTE_TIMEOUT_MS: u64 = 2000;
/// 2^53 - 1: every JSON library reads it exactly.
pub const SIZE_MAX: u64 = 9_007_199_254_740_991;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Header {
    pub dir: Option<String>,
    pub id: String,
    pub mime: String,
    pub mtime: u64,
    pub name: String,
    pub size: u64,
}

/// The refusal codes on the wire.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WireError {
    Space,
    Busy,
    BadId,
    Write,
    TooMany,
    BadHeader,
    Size,
    /// The person on the receiving side stopped it (stage 2.9). Not a failure: the sender must not try again by itself, and the partial stays.
    Cancelled,
}

impl WireError {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Space => "space",
            Self::Busy => "busy",
            Self::BadId => "bad-id",
            Self::Write => "write",
            Self::TooMany => "too-many",
            Self::BadHeader => "bad-header",
            Self::Size => "size",
            Self::Cancelled => "cancelled",
        }
    }

    pub fn from_wire(s: &str) -> Option<Self> {
        [Self::Space, Self::Busy, Self::BadId, Self::Write, Self::TooMany, Self::BadHeader, Self::Size, Self::Cancelled].into_iter().find(|e| e.wire() == s)
    }

    /// The number that crosses the JNI boundary (0 is "no error" there). Kotlin's `QuicFileStream.WireError.number` mirrors it:
    /// both are pinned by a test, never reorder.
    pub fn number(self) -> i32 {
        match self {
            Self::Space => 1,
            Self::Busy => 2,
            Self::BadId => 3,
            Self::Write => 4,
            Self::TooMany => 5,
            Self::BadHeader => 6,
            Self::Size => 7,
            Self::Cancelled => 8,
        }
    }

    pub fn from_number(n: i32) -> Option<Self> {
        [Self::Space, Self::Busy, Self::BadId, Self::Write, Self::TooMany, Self::BadHeader, Self::Size, Self::Cancelled].into_iter().find(|e| e.number() == n)
    }
}

/// A refusal the peer sent: a code we know, or one a newer peer invented (or none at all).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    Known(WireError),
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeaderInvalid {
    /// The first varint names another channel: not ours, nothing is answered.
    NotFile,
    /// Anything wrong with the structure or the limits.
    BadHeader,
    /// The structure is fine but `id` is not 8 lower-case hex (checked last).
    BadId,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HeaderResult {
    NeedMore,
    /// The header, and how many bytes it used; later bytes belong to the body.
    Header(Header, usize),
    Invalid(HeaderInvalid),
}

/// Feeds the bytes the way a stream delivers them. The answer for the bytes so far; an `Invalid` is final, `NeedMore` is not.
#[derive(Debug, Default)]
pub struct HeaderDecoder {
    buffer: Vec<u8>,
}

impl HeaderDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    /// Everything fed so far (the bytes after a decoded header belong to the file body).
    pub fn buffered(&self) -> &[u8] {
        &self.buffer
    }

    pub fn feed(&mut self, bytes: &[u8]) -> HeaderResult {
        self.buffer.extend_from_slice(bytes);
        decode_header(&self.buffer)
    }
}

// ---- header -----------------------------------------------------------------------------------------------------------------------------

/// What a sender writes first: the file channel varint and the header message (canonical JSON). The sender keeps the header within the limits.
pub fn encode_header(h: &Header) -> Vec<u8> {
    let mut json = String::from("{");
    if let Some(dir) = &h.dir {
        json.push_str("\"dir\":");
        json.push_str(&quoted(dir));
        json.push(',');
    }
    json.push_str(&format!(
        "\"id\":{},\"mime\":{},\"mtime\":{},\"name\":{},\"size\":{}}}",
        quoted(&h.id),
        quoted(&h.mime),
        h.mtime,
        quoted(&h.name),
        h.size
    ));
    let mut out = QuicChannel::File.header();
    out.extend(message(&json));
    out
}

/// The answer for ALL the bytes received so far.
pub fn decode_header(bytes: &[u8]) -> HeaderResult {
    let channel_length = match QuicChannel::parse(bytes) {
        ChannelParse::NeedMoreBytes => return HeaderResult::NeedMore,
        ChannelParse::Unknown(_, _) => return HeaderResult::Invalid(HeaderInvalid::NotFile),
        ChannelParse::Known(QuicChannel::File, consumed) => consumed,
        ChannelParse::Known(_, _) => return HeaderResult::Invalid(HeaderInvalid::NotFile),
    };
    if bytes.len() < channel_length + 2 {
        return HeaderResult::NeedMore;
    }
    let length = (usize::from(bytes[channel_length]) << 8) | usize::from(bytes[channel_length + 1]);
    if length == 0 || length > HEADER_MAX_BYTES {
        return HeaderResult::Invalid(HeaderInvalid::BadHeader); // known as soon as the two length bytes are
    }
    let end = channel_length + 2 + length;
    if bytes.len() < end {
        return HeaderResult::NeedMore;
    }
    let Some(header) = parse_header_body(&bytes[channel_length + 2..end]) else { return HeaderResult::Invalid(HeaderInvalid::BadHeader) };
    if !is_id(&header.id) {
        return HeaderResult::Invalid(HeaderInvalid::BadId);
    }
    HeaderResult::Header(header, end)
}

/// Structure and limits. The id's PATTERN is checked by the caller afterwards so that a structural fault wins over a bad id.
fn parse_header_body(body: &[u8]) -> Option<Header> {
    let o = json_object(body)?;
    let name = o.get("name")?.as_str()?;
    if !(1..=NAME_MAX_BYTES).contains(&name.len()) {
        return None;
    }
    let mime = o.get("mime")?.as_str()?;
    if !(1..=MIME_MAX_BYTES).contains(&mime.len()) {
        return None;
    }
    let size = integer(o.get("size"))?;
    let mtime = integer(o.get("mtime"))?;
    let id = o.get("id")?.as_str()?;
    let dir = match o.get("dir") {
        None => None,
        Some(v) => Some(v.as_str()?.to_string()),
    };
    Some(Header { dir, id: id.to_string(), mime: mime.to_string(), mtime, name: name.to_string(), size })
}

fn is_id(s: &str) -> bool {
    s.len() == 8 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

// ---- answers ----------------------------------------------------------------------------------------------------------------------------

pub fn encode_have(have: u64) -> Vec<u8> {
    message(&format!("{{\"have\":{have}}}"))
}

/// `{"ok":true}`, or a refusal with its code (`{"err":"space","ok":false}`).
pub fn encode_result(ok: bool, err: Option<WireError>) -> Vec<u8> {
    match (ok, err) {
        (true, _) => message("{\"ok\":true}"),
        (false, Some(e)) => message(&format!("{{\"err\":\"{}\",\"ok\":false}}", e.wire())),
        (false, None) => message("{\"ok\":false}"),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HaveResult {
    Have(u64),
    Refused(Refusal),
    Invalid,
}

/// The first answer, as ONE complete message; `size` is the file's size (a `have` beyond it is invalid).
pub fn parse_have(bytes: &[u8], size: u64) -> HaveResult {
    let Some(o) = message_body(bytes).and_then(json_object) else { return HaveResult::Invalid };
    if let Some(ok) = o.get("ok") {
        return match ok.as_bool() {
            Some(false) => HaveResult::Refused(refusal(o.get("err"))), // `ok:true` is not an answer to the header
            _ => HaveResult::Invalid,
        };
    }
    match integer(o.get("have")) {
        Some(have) if have <= size => HaveResult::Have(have),
        _ => HaveResult::Invalid,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FinalResult {
    Ok,
    Refused(Refusal),
    Invalid,
}

/// The last answer, as ONE complete message.
pub fn parse_result(bytes: &[u8]) -> FinalResult {
    let Some(o) = message_body(bytes).and_then(json_object) else { return FinalResult::Invalid };
    match o.get("ok").and_then(Value::as_bool) {
        Some(true) => FinalResult::Ok,
        Some(false) => FinalResult::Refused(refusal(o.get("err"))),
        None => FinalResult::Invalid,
    }
}

// ---- the body ---------------------------------------------------------------------------------------------------------------------------

/// How many raw bytes follow the first answer, or `None` when `have` is outside `0..=size`.
pub fn body_length(size: i64, have: i64) -> Option<u64> {
    (size >= 0 && have >= 0 && have <= size).then(|| (size - have) as u64)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Ok,
    SizeMismatch,
}

/// The sender closed its side after `received` bytes while `expected` were due.
pub fn finish_verdict(expected: i64, received: i64) -> Verdict {
    if expected == received {
        Verdict::Ok
    } else {
        Verdict::SizeMismatch
    }
}

// ---- framing and JSON -------------------------------------------------------------------------------------------------------------------

/// How long the whole message is, once its two length bytes are known (`None` before that).
pub fn message_length(prefix: &[u8]) -> Option<usize> {
    (prefix.len() >= 2).then(|| 2 + ((usize::from(prefix[0]) << 8) | usize::from(prefix[1])))
}

fn message(json: &str) -> Vec<u8> {
    let body = json.as_bytes();
    let mut out = vec![(body.len() >> 8) as u8, (body.len() & 0xff) as u8];
    out.extend_from_slice(body);
    out
}

/// The JSON of ONE complete message (length prefix matching the bytes), or `None`.
fn message_body(bytes: &[u8]) -> Option<&[u8]> {
    let total = message_length(bytes)?;
    (total == bytes.len() && total > 2 && total - 2 <= HEADER_MAX_BYTES).then(|| &bytes[2..])
}

/// A JSON object and nothing after it (`serde_json` rejects trailing text).
fn json_object(body: &[u8]) -> Option<Map<String, Value>> {
    match serde_json::from_slice::<Value>(body).ok()? {
        Value::Object(map) => Some(map),
        _ => None,
    }
}

/// A JSON integer literal 0..=SIZE_MAX: not a boolean, not a float (`5.0` and `1e3` are floats), not a string, not beyond 64 bits.
fn integer(v: Option<&Value>) -> Option<u64> {
    v?.as_u64().filter(|n| *n <= SIZE_MAX)
}

fn refusal(v: Option<&Value>) -> Refusal {
    v.and_then(Value::as_str).and_then(WireError::from_wire).map(Refusal::Known).unwrap_or(Refusal::Unknown)
}

/// Canonical JSON string: `"` `\` and control characters escaped (`\b \f \n \r \t` short, the rest `\u00xx` lower case), everything else raw.
fn quoted(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\u{c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

// ---- the drivers: one file over a bidirectional stream (generic over tokio's I/O traits, so quinn streams and in-memory pipes both work) -----

/// What an incoming bidirectional stream turned out to be, judged from its FIRST byte(s).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Incoming {
    /// A file stream; the bytes already read (the channel varint) are the seed for [`receive_file`].
    File(Vec<u8>),
    /// Another channel (the bytes already read).
    Other(Vec<u8>),
    /// No first byte within the time, or the stream ended without one: Network.framework's reserved, byte-less server-initiated stream (plan
    /// stage 2.2, item 7). It is ignored; real streams are served in parallel and never wait for it.
    Ignored,
}

/// Reads the channel varint of an incoming stream, waiting at most `first_byte_timeout` for each byte.
pub async fn classify_incoming<R: AsyncRead + Unpin>(recv: &mut R, first_byte_timeout: Duration) -> Incoming {
    let Ok(Ok(first)) = timeout(first_byte_timeout, recv.read_u8()).await else { return Incoming::Ignored };
    let mut prefix = vec![first];
    for _ in 0..(1usize << (first >> 6)) - 1 {
        let Ok(Ok(next)) = timeout(first_byte_timeout, recv.read_u8()).await else { return Incoming::Ignored };
        prefix.push(next);
    }
    match QuicChannel::parse(&prefix) {
        ChannelParse::Known(QuicChannel::File, _) => Incoming::File(prefix),
        _ => Incoming::Other(prefix),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SendError {
    /// The receiver said no (or, at the end, that the file is not in place).
    Refused(Refusal),
    /// The peer's answer was not a valid message.
    Protocol,
    /// The source has fewer bytes than the header's `size` (the stream is closed so the receiver does not wait for the rest).
    SourceTooShort,
    Io(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Sent {
    /// How many bytes the receiver already held.
    pub have: u64,
    /// How many raw bytes crossed the stream (`size - have`).
    pub bytes_written: u64,
}

/// A boxed future, so [`SendSource::skip`] stays usable through `dyn`.
pub type BoxFut<'a, T> = std::pin::Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Where a sent file's bytes come from. Besides being read it can be moved forward: after the receiver says it already holds `have` bytes
/// (a resume), the sender skips them. A source that can seek does so (a 2 GB resume costs nothing); one that cannot (a pipe, some content
/// providers) reads and discards them, which is slower but exact.
pub trait SendSource: AsyncRead + Unpin + Send {
    /// Moves `n` bytes forward and returns how many it really moved (fewer when the source ends first).
    fn skip(&mut self, n: u64) -> BoxFut<'_, std::io::Result<u64>>;
}

/// Any reader as a [`SendSource`] that skips by reading and discarding.
pub struct ReadSkip<R>(pub R);

impl<R: AsyncRead + Unpin> AsyncRead for ReadSkip<R> {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl<R: AsyncRead + Unpin + Send> SendSource for ReadSkip<R> {
    fn skip(&mut self, n: u64) -> BoxFut<'_, std::io::Result<u64>> {
        Box::pin(async move { tokio::io::copy(&mut (&mut self.0).take(n), &mut tokio::io::sink()).await })
    }
}

/// A file the phone's app handed over as a descriptor (stage 2.5): the real sender's source.
pub struct FdSource {
    file: tokio::fs::File,
}

impl FdSource {
    pub fn new(file: std::fs::File) -> Self {
        Self { file: tokio::fs::File::from_std(file) }
    }
}

impl AsyncRead for FdSource {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.file).poll_read(cx, buf)
    }
}

impl SendSource for FdSource {
    fn skip(&mut self, n: u64) -> BoxFut<'_, std::io::Result<u64>> {
        Box::pin(async move {
            use tokio::io::AsyncSeekExt;
            if n == 0 {
                return Ok(0);
            }
            if let Ok(by) = i64::try_from(n) {
                // Seeking past the end is allowed; the sender then finds the source too short when it reads the body.
                if self.file.seek(std::io::SeekFrom::Current(by)).await.is_ok() {
                    return Ok(n);
                }
            }
            tokio::io::copy(&mut (&mut self.file).take(n), &mut tokio::io::sink()).await
        })
    }
}

/// Counts bytes and reports them: at most every `step` bytes and no more often than `every` (the first report is not held back by the clock).
/// The report is a plain callback: the owner decides what to do with it. Both directions use it ([`Progress`], [`WriteProgress`]).
struct Meter {
    done: u64,
    reported: u64,
    last: Option<std::time::Instant>,
    step: u64,
    every: Duration,
    notify: Box<dyn FnMut(u64) + Send>,
}

impl Meter {
    fn new(step: u64, every: Duration, notify: Box<dyn FnMut(u64) + Send>) -> Self {
        Self { done: 0, reported: 0, last: None, step, every, notify }
    }

    fn add(&mut self, bytes: u64, force: bool) {
        self.done += bytes;
        if self.done == self.reported {
            return;
        }
        // The first report is not held back by the clock: a transfer that finishes within one interval still shows that it started.
        if force || (self.done - self.reported >= self.step && self.last.is_none_or(|at| at.elapsed() >= self.every)) {
            self.reported = self.done;
            self.last = Some(std::time::Instant::now());
            (self.notify)(self.done);
        }
    }
}

/// Wraps a source and reports how far it has come (`done` counts skipped bytes too, so a resumed transfer starts at `have`), plus once after
/// a skip. How often: see [`Meter`].
pub struct Progress {
    inner: Box<dyn SendSource>,
    meter: Meter,
}

impl Progress {
    pub fn new(inner: Box<dyn SendSource>, step: u64, every: Duration, notify: Box<dyn FnMut(u64) + Send>) -> Self {
        Self { inner, meter: Meter::new(step, every, notify) }
    }
}

impl AsyncRead for Progress {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let polled = std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
        if let std::task::Poll::Ready(Ok(())) = polled {
            self.meter.add((buf.filled().len() - before) as u64, false);
        }
        polled
    }
}

impl SendSource for Progress {
    fn skip(&mut self, n: u64) -> BoxFut<'_, std::io::Result<u64>> {
        Box::pin(async move {
            let moved = self.inner.skip(n).await?;
            self.meter.add(moved, true);
            Ok(moved)
        })
    }
}

/// The receiving side's twin of [`Progress`] (stage 2.9): wraps the writer and reports how many bytes of the file we hold. It starts at the
/// `have` bytes an earlier attempt left (reported at once), so a resumed file does not look as if it began again.
pub struct WriteProgress<W> {
    inner: W,
    meter: Meter,
}

impl<W> WriteProgress<W> {
    pub fn new(inner: W, have: u64, step: u64, every: Duration, notify: Box<dyn FnMut(u64) + Send>) -> Self {
        let mut meter = Meter::new(step, every, notify);
        meter.add(have, true);
        Self { inner, meter }
    }

    pub fn into_inner(self) -> W {
        self.inner
    }
}

impl<W: AsyncWrite + Unpin> AsyncWrite for WriteProgress<W> {
    fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        let polled = std::pin::Pin::new(&mut self.inner).poll_write(cx, buf);
        if let std::task::Poll::Ready(Ok(n)) = polled {
            self.meter.add(n as u64, false);
        }
        polled
    }
    fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// How long a sender whose stream just broke waits for the receiver's reason. A receiver that says no in the middle answers first and then
/// stops the stream; the stop can overtake the answer, and without this wait a refusal looks like a lost link and the file is sent again.
pub const ANSWER_GRACE: Duration = Duration::from_secs(2);

/// Sends one file: header, wait for `have`, skip what the receiver holds, write the rest, close the sending side, wait for the receipt.
/// `Ok` means the receiver said the file is in its final place; nothing earlier is a delivery. Any reader works; the skip reads and discards
/// (a source that can seek uses [`send_source`] instead).
pub async fn send_file<S, Rv, R>(send: &mut S, recv: &mut Rv, header: &Header, reader: &mut R) -> Result<Sent, SendError>
where
    S: AsyncWrite + Unpin,
    Rv: AsyncRead + Unpin,
    R: AsyncRead + Unpin + Send,
{
    send_source(send, recv, header, &mut ReadSkip(&mut *reader)).await
}

/// [`send_file`] for a [`SendSource`]: the same protocol, with the skip the source knows how to do.
pub async fn send_source<S, Rv, Src>(send: &mut S, recv: &mut Rv, header: &Header, source: &mut Src) -> Result<Sent, SendError>
where
    S: AsyncWrite + Unpin,
    Rv: AsyncRead + Unpin,
    Src: SendSource + ?Sized,
{
    send.write_all(&encode_header(header)).await.map_err(io)?;
    send.flush().await.map_err(io)?;
    let have = match parse_have(&read_message(recv).await?, header.size) {
        HaveResult::Have(n) => n,
        HaveResult::Refused(r) => return Err(SendError::Refused(r)),
        HaveResult::Invalid => return Err(SendError::Protocol),
    };
    if source.skip(have).await.map_err(io)? != have {
        return Err(SendError::SourceTooShort);
    }
    let body = header.size - have;
    // The receiver may say no while the body is still flowing (its disk, or a person who stopped it): the answer is listened for from the
    // first body byte on, never only after the last one (stage 2.9).
    let answer = read_message(recv);
    tokio::pin!(answer);
    let sent = async {
        let written = tokio::io::copy(&mut (&mut *source).take(body), send).await?;
        send.shutdown().await?; // closes the sending side: the receiver sees the end of the body
        Ok::<u64, std::io::Error>(written)
    };
    let written = tokio::select! {
        biased;
        early = &mut answer => return Err(refused_early(&early?)),
        sent = sent => match sent {
            Ok(written) => written,
            Err(broken) => return Err(match timeout(ANSWER_GRACE, &mut answer).await {
                Ok(Ok(late)) => refused_early(&late),
                _ => io(broken),
            }),
        },
    };
    if written != body {
        return Err(SendError::SourceTooShort);
    }
    match parse_result(&answer.await?) {
        FinalResult::Ok => Ok(Sent { have, bytes_written: written }),
        FinalResult::Refused(r) => Err(SendError::Refused(r)),
        FinalResult::Invalid => Err(SendError::Protocol),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReceiveError {
    /// The first varint was another channel: nothing was answered.
    NotFile,
    /// We refused (and told the sender): the header, the target, the size or the disk.
    Refused(WireError),
    Io(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Received {
    pub header: Header,
    /// How many bytes we already held (answered to the sender).
    pub have: u64,
    /// How many raw bytes crossed the stream.
    pub bytes_received: u64,
}

/// Receives one file whose channel varint [`classify_incoming`] already read (`seed`).
///
/// `accept` looks at the header and says how many bytes we already hold and gives the writer for the rest (already positioned), or the refusal
/// to send; it may take its time (the phone asks Kotlin). `finalize` runs when exactly `size - have` bytes arrived and the sender closed its
/// side: it puts the file in its final place, and only when it returns `Ok` is `{"ok":true}` sent. A stream that ends short or carries more is
/// refused with `size`, a writer that fails with `write`. After a refusal the caller should also stop reading the stream (a moment later, so
/// the answer arrives first). A caller that wants to stop the transfer itself drops this future and calls [`refuse`].
///
/// The body is written in blocks of at least [`FILE_BATCH_BYTES`] (the end of the stream releases the rest): quinn hands the stream out in
/// ~1.4 kB parts and a write per part cost about a millisecond each on the phone (stage 0.6 finding 20).
pub async fn receive_file<Rv, S, W, A, AF, F, FF>(recv: &mut Rv, send: &mut S, seed: &[u8], accept: A, finalize: F) -> Result<Received, ReceiveError>
where
    Rv: AsyncRead + Unpin,
    S: AsyncWrite + Unpin,
    W: AsyncWrite + Unpin,
    A: FnOnce(Header) -> AF,
    AF: Future<Output = Result<(u64, W), WireError>>,
    F: FnOnce(W, Header) -> FF,
    FF: Future<Output = Result<(), WireError>>,
{
    let mut decoder = HeaderDecoder::new();
    let mut verdict = decoder.feed(seed);
    let mut buf = vec![0u8; 64 * 1024];
    let (header, consumed) = loop {
        match verdict {
            HeaderResult::Header(h, consumed) => break (h, consumed),
            HeaderResult::Invalid(HeaderInvalid::NotFile) => return Err(ReceiveError::NotFile),
            HeaderResult::Invalid(HeaderInvalid::BadHeader) => return refuse(send, WireError::BadHeader).await,
            HeaderResult::Invalid(HeaderInvalid::BadId) => return refuse(send, WireError::BadId).await,
            HeaderResult::NeedMore => {}
        }
        let n = recv.read(&mut buf).await.map_err(|e| ReceiveError::Io(e.to_string()))?;
        if n == 0 {
            return Err(ReceiveError::Io("the stream ended inside the header".into()));
        }
        verdict = decoder.feed(&buf[..n]);
    };
    let mut pending = decoder.buffered()[consumed..].to_vec(); // body bytes that came with the header

    let (have, mut writer) = match accept(header.clone()).await {
        Ok((have, writer)) if have <= header.size => (have, writer),
        Ok(_) => return refuse(send, WireError::Write).await, // a `have` beyond the size is a bug in the receiver, not something to send
        Err(code) => return refuse(send, code).await,
    };
    send.write_all(&encode_have(have)).await.map_err(|e| ReceiveError::Io(e.to_string()))?;
    send.flush().await.map_err(|e| ReceiveError::Io(e.to_string()))?;

    let expected = header.size - have;
    let mut got = 0u64;
    let mut batcher = ChunkBatcher::new(FILE_BATCH_BYTES);
    loop {
        if !pending.is_empty() {
            let room = expected.saturating_sub(got);
            let take = (pending.len() as u64).min(room) as usize;
            got += take as u64;
            if let Some(block) = batcher.push_slice(&pending[..take]) {
                if writer.write_all(&block).await.is_err() {
                    return refuse(send, WireError::Write).await;
                }
            }
            if take < pending.len() {
                return refuse(send, WireError::Size).await; // more bytes than the size says
            }
            pending.clear();
        }
        let n = recv.read(&mut buf).await.map_err(|e| ReceiveError::Io(e.to_string()))?;
        if n == 0 {
            break; // the sender closed its side
        }
        pending.extend_from_slice(&buf[..n]);
    }
    // The end of the stream releases what is left (also when the stream was short: those bytes are real and a retry resumes after them).
    if let Some(rest) = batcher.finish() {
        if writer.write_all(&rest).await.is_err() {
            return refuse(send, WireError::Write).await;
        }
    }
    if finish_verdict(expected as i64, got as i64) != Verdict::Ok {
        return refuse(send, WireError::Size).await;
    }
    if writer.flush().await.is_err() {
        return refuse(send, WireError::Write).await;
    }
    if let Err(code) = finalize(writer, header.clone()).await {
        return refuse(send, code).await;
    }
    send.write_all(&encode_result(true, None)).await.map_err(|e| ReceiveError::Io(e.to_string()))?;
    send.shutdown().await.map_err(|e| ReceiveError::Io(e.to_string()))?;
    Ok(Received { header, have, bytes_received: got })
}

/// The byte at `offset` of the test pattern the debug senders and receivers use: `(offset * 31 + 7) % 251`. It repeats every 251 bytes, which is
/// why a resumed transfer (the reader skips `have` bytes) still lines up, and why the expected hash of a 2 GB file can be computed anywhere.
pub fn pattern_byte(offset: u64) -> u8 {
    ((offset % 251 * 31 + 7) % 251) as u8
}

/// An endless-looking source of the test pattern, `len` bytes long (stage 2.4: the phone's debug sender gives the Mac a file without any file
/// existing). Nothing in the shipped app reads from it; only the debug broadcast reaches [`crate::client::Client::send_test_file`].
pub struct PatternReader {
    pos: u64,
    len: u64,
}

impl PatternReader {
    pub fn new(len: u64) -> Self {
        Self { pos: 0, len }
    }
}

impl AsyncRead for PatternReader {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, _: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        let left = self.len - self.pos;
        let n = (buf.remaining() as u64).min(left) as usize;
        let mut phase = self.pos % 251;
        for slot in buf.initialize_unfilled_to(n) {
            *slot = ((phase * 31 + 7) % 251) as u8;
            phase = if phase == 250 { 0 } else { phase + 1 };
        }
        buf.advance(n);
        self.pos += n as u64;
        std::task::Poll::Ready(Ok(()))
    }
}

impl SendSource for PatternReader {
    fn skip(&mut self, n: u64) -> BoxFut<'_, std::io::Result<u64>> {
        let moved = n.min(self.len - self.pos);
        self.pos += moved;
        Box::pin(std::future::ready(Ok(moved)))
    }
}

/// An answer that came before the body was complete: only a refusal makes sense there (`ok` for a file we have not finished sending does not).
fn refused_early(message: &[u8]) -> SendError {
    match parse_result(message) {
        FinalResult::Refused(r) => SendError::Refused(r),
        FinalResult::Ok | FinalResult::Invalid => SendError::Protocol,
    }
}

/// Tells the sender no and closes our side.
pub async fn refuse<S: AsyncWrite + Unpin, T>(send: &mut S, code: WireError) -> Result<T, ReceiveError> {
    let _ = send.write_all(&encode_result(false, Some(code))).await;
    let _ = send.shutdown().await;
    Err(ReceiveError::Refused(code))
}

/// One complete message (`u16 BE length ‖ JSON`) from the stream.
async fn read_message<Rv: AsyncRead + Unpin>(recv: &mut Rv) -> Result<Vec<u8>, SendError> {
    let mut length = [0u8; 2];
    recv.read_exact(&mut length).await.map_err(io)?;
    let body_len = (usize::from(length[0]) << 8) | usize::from(length[1]);
    if body_len == 0 || body_len > HEADER_MAX_BYTES {
        return Err(SendError::Protocol);
    }
    let mut message = Vec::with_capacity(2 + body_len);
    message.extend_from_slice(&length);
    message.resize(2 + body_len, 0);
    recv.read_exact(&mut message[2..]).await.map_err(io)?;
    Ok(message)
}

fn io(e: std::io::Error) -> SendError {
    SendError::Io(e.to_string())
}

#[cfg(test)]
mod pattern_tests {
    use super::*;

    async fn read_all(len: u64, piece: usize) -> Vec<u8> {
        let mut reader = PatternReader::new(len);
        let mut out = Vec::new();
        let mut buf = vec![0u8; piece];
        loop {
            let n = reader.read(&mut buf).await.unwrap();
            if n == 0 {
                return out;
            }
            out.extend_from_slice(&buf[..n]);
        }
    }

    #[test]
    fn the_byte_formula_is_the_pattern_every_side_uses() {
        for offset in [0u64, 1, 2, 249, 250, 251, 252, 501, 1_048_576, 2_147_483_648, 10_737_418_240] {
            assert_eq!(u64::from(pattern_byte(offset)), (offset * 31 + 7) % 251, "offset {offset}");
        }
    }

    #[tokio::test]
    async fn it_yields_exactly_len_bytes_of_the_pattern_whatever_the_read_size() {
        for (len, piece) in [(0u64, 8usize), (1, 8), (250, 7), (251, 251), (252, 4096), (100_000, 13), (100_000, 65_536)] {
            let bytes = read_all(len, piece).await;
            assert_eq!(bytes.len() as u64, len, "len {len} piece {piece}");
            assert!(bytes.iter().enumerate().all(|(i, b)| *b == pattern_byte(i as u64)), "len {len} piece {piece}");
        }
    }

    #[tokio::test]
    async fn a_skip_of_have_bytes_lines_the_rest_up_with_the_whole_file() {
        // What `send_file` does on a resume: read `have` bytes and throw them away, then send the rest.
        let whole = read_all(10_000, 4096).await;
        let mut reader = PatternReader::new(10_000);
        let mut skipped = vec![0u8; 3_333];
        reader.read_exact(&mut skipped).await.unwrap();
        let mut rest = Vec::new();
        reader.read_to_end(&mut rest).await.unwrap();
        assert_eq!(rest, whole[3_333..]);
    }

    // ---------------------------------------------------------------- send sources (stage 2.5)

    use std::sync::{Arc, Mutex};

    fn temp_file_with(bytes: &[u8]) -> (std::path::PathBuf, std::fs::File) {
        use std::sync::atomic::{AtomicU32, Ordering};
        static N: AtomicU32 = AtomicU32::new(0);
        let path = std::env::temp_dir().join(format!("quic-core-src-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        std::fs::write(&path, bytes).unwrap();
        let file = std::fs::File::open(&path).unwrap();
        (path, file)
    }

    fn pattern(len: u64) -> Vec<u8> {
        (0..len).map(pattern_byte).collect()
    }

    #[tokio::test]
    async fn a_descriptor_source_skips_by_seeking_and_reads_the_rest_in_line() {
        let (path, file) = temp_file_with(&pattern(10_000));
        let mut source = FdSource::new(file);
        assert_eq!(source.skip(3_333).await.unwrap(), 3_333);
        let mut rest = Vec::new();
        source.read_to_end(&mut rest).await.unwrap();
        assert_eq!(rest, pattern(10_000)[3_333..]);
        let _ = std::fs::remove_file(path);
    }

    #[tokio::test]
    async fn a_descriptor_source_that_cannot_seek_skips_by_reading() {
        use std::io::Write;
        use std::os::fd::OwnedFd;
        let (mut writer, reader) = std::os::unix::net::UnixStream::pair().unwrap();
        std::thread::spawn(move || {
            let _ = writer.write_all(&pattern(10_000));
        });
        let mut source = FdSource::new(std::fs::File::from(OwnedFd::from(reader)));
        assert_eq!(source.skip(4_000).await.unwrap(), 4_000);
        let mut rest = Vec::new();
        source.read_to_end(&mut rest).await.unwrap();
        assert_eq!(rest, pattern(10_000)[4_000..]);
    }

    #[tokio::test]
    async fn a_skip_past_the_end_of_a_reading_source_says_how_far_it_got() {
        let mut source = ReadSkip(&b"short"[..]);
        assert_eq!(source.skip(100).await.unwrap(), 5);
        let mut pattern_source = PatternReader::new(10);
        assert_eq!(pattern_source.skip(100).await.unwrap(), 10);
        assert_eq!(pattern_source.skip(1).await.unwrap(), 0);
    }

    type Reports = (Arc<Mutex<Vec<u64>>>, Box<dyn FnMut(u64) + Send>);

    fn reports() -> Reports {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let kept = Arc::clone(&seen);
        (seen, Box::new(move |done| kept.lock().unwrap().push(done)))
    }

    #[tokio::test]
    async fn progress_counts_what_was_skipped_and_reports_once_right_after_it() {
        let (seen, notify) = reports();
        let mut source = Progress::new(Box::new(PatternReader::new(1_000_000)), 1_000_000_000, Duration::ZERO, notify);
        assert_eq!(source.skip(400_000).await.unwrap(), 400_000);
        assert_eq!(*seen.lock().unwrap(), vec![400_000], "the skip is reported at once, even though the step is huge");
        let mut rest = Vec::new();
        source.read_to_end(&mut rest).await.unwrap();
        assert_eq!(rest.len(), 600_000);
    }

    #[tokio::test]
    async fn progress_is_reported_per_step_and_only_ever_grows() {
        let (seen, notify) = reports();
        let mut source = Progress::new(Box::new(PatternReader::new(10 * 1024)), 4 * 1024, Duration::ZERO, notify);
        let mut chunk = [0u8; 1024];
        for _ in 0..10 {
            source.read_exact(&mut chunk).await.unwrap();
        }
        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen, vec![4096, 8192], "one report per full step, none for the 2 KiB left over");
    }

    #[tokio::test]
    async fn the_clock_holds_reports_back_except_the_first() {
        let (seen, notify) = reports();
        let mut source = Progress::new(Box::new(PatternReader::new(10 * 1024)), 1024, Duration::from_secs(3600), notify);
        let mut chunk = [0u8; 1024];
        for _ in 0..10 {
            source.read_exact(&mut chunk).await.unwrap();
        }
        assert_eq!(*seen.lock().unwrap(), vec![1024], "the first report is free; the rest wait for the interval");
    }
}
