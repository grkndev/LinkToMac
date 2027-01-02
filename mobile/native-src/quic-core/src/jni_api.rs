//! JNI layer of the QUIC client (stage 1.7). It only TRANSLATES `client.rs`: Kotlin calls become commands, client events become calls on
//! a Kotlin `QuicEvents` object. No rule lives here, because this is the one layer that cannot be tested on the host (it needs a JVM);
//! the registry below and the translation tables are the only parts with any logic and those are unit-tested.
//!
//! Rules of this file: every entry point is wrapped in `catch_unwind` (a panic must never unwind into the JVM); an exception that a Kotlin
//! callback throws is cleared and dropped; nothing but fixed texts and numbers is returned; no address, port, fingerprint or token is
//! ever formatted anywhere.
//!
//! Return conventions (Kotlin `QuicCore` mirrors them): `nativeConnect` gives a handle > 0 or a negative [`ConnectFailure`]; `nativeOpenUni`
//! a stream id > 0 or the negative of an [`ErrorCode`] number; booleans say whether the command was queued.

use std::collections::HashMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};

use bytes::Bytes;
use jni::objects::{GlobalRef, JByteArray, JByteBuffer, JClass, JObject, JString, JValue};
use jni::sys::{jboolean, jint, jlong, JNI_FALSE, JNI_TRUE};
use jni::{JNIEnv, JavaVM};

use crate::channel::QuicChannel;
use crate::client::{Client, Event, EventSink, FileDecision, SendResult, Stats, Timeouts};
use crate::error::ErrorCode;
use crate::file::{Header, WireError};
use crate::params::{ConnectParams, ParamError};
use crate::rate::Limits;
use crate::video::{Picture, VideoCodec};

/// Why `nativeConnect` returned no handle (negative values).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnectFailure {
    Host = -1,
    Port = -2,
    Fingerprint = -3,
    Token = -4,
    Internal = -5,
}

impl From<ParamError> for ConnectFailure {
    fn from(error: ParamError) -> Self {
        match error {
            ParamError::Host => Self::Host,
            ParamError::Port => Self::Port,
            ParamError::Fingerprint => Self::Fingerprint,
            ParamError::Token => Self::Token,
        }
    }
}

/// Handle table: Kotlin holds a plain number, never a pointer, so a stale or invented handle is a lookup miss and not a crash.
pub struct Registry<T> {
    next: AtomicI64,
    items: Mutex<HashMap<i64, Arc<T>>>,
}

impl<T> Registry<T> {
    pub fn new() -> Self {
        Self { next: AtomicI64::new(1), items: Mutex::new(HashMap::new()) }
    }

    pub fn insert(&self, item: T) -> i64 {
        let handle = self.next.fetch_add(1, Ordering::SeqCst);
        if let Ok(mut items) = self.items.lock() {
            items.insert(handle, Arc::new(item));
        }
        handle
    }

    pub fn get(&self, handle: i64) -> Option<Arc<T>> {
        self.items.lock().ok()?.get(&handle).cloned()
    }

    pub fn remove(&self, handle: i64) -> Option<Arc<T>> {
        self.items.lock().ok()?.remove(&handle)
    }

    pub fn len(&self) -> usize {
        self.items.lock().map(|items| items.len()).unwrap_or(0)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

impl<T> Default for Registry<T> {
    fn default() -> Self {
        Self::new()
    }
}

static CLIENTS: LazyLock<Registry<Client>> = LazyLock::new(Registry::new);
static VM: OnceLock<JavaVM> = OnceLock::new();

/// Events go to Kotlin on the client's own thread, in order; the Kotlin side hands them to its single executor.
struct JniSink {
    vm: JavaVM,
    events: GlobalRef,
}

impl JniSink {
    fn call(&self, name: &str, signature: &str, build: impl for<'a> FnOnce(&mut JNIEnv<'a>) -> Option<Vec<JValueOwned<'a>>>) {
        // The client thread lives for the whole session: attach it once and for good instead of once per event.
        let Ok(mut env) = self.vm.attach_current_thread_permanently() else { return };
        let _ = env.with_local_frame(16, |env| -> jni::errors::Result<()> {
            let Some(owned) = build(env) else { return Ok(()) };
            let args: Vec<JValue> = owned.iter().map(JValueOwned::as_value).collect();
            let _ = env.call_method(&self.events, name, signature, &args);
            // A Kotlin callback that throws must not poison the thread: drop the exception, keep delivering.
            if env.exception_check().unwrap_or(false) {
                let _ = env.exception_clear();
            }
            Ok(())
        });
    }
}

/// Owns the objects/values an event call needs while the local frame is open.
enum JValueOwned<'a> {
    Int(jint),
    Long(jlong),
    Bool(jboolean),
    Object(JObject<'a>),
}

impl JValueOwned<'_> {
    fn as_value(&self) -> JValue<'_, '_> {
        match self {
            JValueOwned::Int(v) => JValue::Int(*v),
            JValueOwned::Long(v) => JValue::Long(*v),
            JValueOwned::Bool(v) => JValue::Bool(*v),
            JValueOwned::Object(o) => JValue::Object(o),
        }
    }
}

impl EventSink for JniSink {
    fn event(&self, event: Event) {
        let result = catch_unwind(AssertUnwindSafe(|| self.deliver(event)));
        let _ = result; // a panic in delivery drops that one event; the client thread keeps running
    }
}

impl JniSink {
    fn deliver(&self, event: Event) {
        match event {
            Event::Connected => self.call("onConnected", "()V", |_| Some(vec![])),
            Event::Failed(code) => self.call("onFailed", "(I)V", |_| Some(vec![JValueOwned::Int(code.as_i32())])),
            Event::SessionLine(line) => self.call("onSessionLine", "(Ljava/lang/String;)V", |env| {
                let text = env.new_string(&line).ok()?;
                Some(vec![JValueOwned::Object(text.into())])
            }),
            Event::PeerEnded => self.call("onPeerEnded", "()V", |_| Some(vec![])),
            Event::Datagram(bytes) => self.call("onDatagram", "([B)V", |env| {
                let array = env.byte_array_from_slice(&bytes).ok()?;
                Some(vec![JValueOwned::Object(array.into())])
            }),
            Event::UniStream { id, channel } => self.call("onUniStream", "(JI)V", |_| {
                Some(vec![JValueOwned::Long(id as jlong), JValueOwned::Int(channel.type_id() as jint)])
            }),
            Event::StreamData { id, bytes, fin } => self.call("onStreamData", "(J[BZ)V", |env| {
                let array = env.byte_array_from_slice(&bytes).ok()?;
                Some(vec![
                    JValueOwned::Long(id as jlong),
                    JValueOwned::Object(array.into()),
                    JValueOwned::Bool(if fin { JNI_TRUE } else { JNI_FALSE }),
                ])
            }),
            Event::Stats(Stats { rtt_ms, cwnd, lost_packets, congestion_events }) => self.call("onStats", "(JJJJ)V", |_| {
                Some(vec![
                    JValueOwned::Long(rtt_ms as jlong),
                    JValueOwned::Long(cwnd as jlong),
                    JValueOwned::Long(lost_packets as jlong),
                    JValueOwned::Long(congestion_events as jlong),
                ])
            }),
            Event::FileOffer { key, header } => self.call(
                "onFileOffer",
                "(JLjava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;JJ)V",
                |env| {
                    let id = env.new_string(&header.id).ok()?;
                    let name = env.new_string(&header.name).ok()?;
                    let dir = match &header.dir {
                        Some(dir) => JObject::from(env.new_string(dir).ok()?),
                        None => JObject::null(),
                    };
                    let mime = env.new_string(&header.mime).ok()?;
                    Some(vec![
                        JValueOwned::Long(key as jlong),
                        JValueOwned::Object(id.into()),
                        JValueOwned::Object(name.into()),
                        JValueOwned::Object(dir),
                        JValueOwned::Object(mime.into()),
                        JValueOwned::Long(header.size as jlong),
                        JValueOwned::Long(header.mtime as jlong),
                    ])
                },
            ),
            Event::FileWritten { key } => self.call("onFileWritten", "(J)V", |_| Some(vec![JValueOwned::Long(key as jlong)])),
            // 0 = the stream or the connection broke; otherwise the `WireError` number the Mac was sent.
            Event::FileFailed { key, code } => self.call("onFileFailed", "(JI)V", |_| {
                Some(vec![JValueOwned::Long(key as jlong), JValueOwned::Int(code.map_or(0, WireError::number))])
            }),
            // The debug test sender's verdict (stage 2.4). `code` 0 = none known (a success, or a broken stream).
            Event::TestFileSent { ok, have, ms, code } => self.call("onTestFileSent", "(ZJJI)V", |_| {
                Some(vec![
                    JValueOwned::Bool(if ok { JNI_TRUE } else { JNI_FALSE }),
                    JValueOwned::Long(have as jlong),
                    JValueOwned::Long(ms as jlong),
                    JValueOwned::Int(code.map_or(0, WireError::number)),
                ])
            }),
            Event::FileProgress { key, done } => self.call("onFileProgress", "(JJ)V", |_| Some(vec![JValueOwned::Long(key as jlong), JValueOwned::Long(done as jlong)])),
            // kind: 0 = delivered (`have`, `ms` are meaningful), 1 = the Mac refused (`code` is the WireError number), 2 = cancelled, 3 = broke.
            Event::FileSent { key, result } => self.call("onFileSent", "(JIJJI)V", |_| {
                let (kind, have, ms, code) = match result {
                    SendResult::Ok { have, ms } => (0, have, ms, 0),
                    SendResult::Refused(code) => (1, 0, 0, code.number()),
                    SendResult::Cancelled => (2, 0, 0, 0),
                    SendResult::Failed => (3, 0, 0, 0),
                };
                Some(vec![
                    JValueOwned::Long(key as jlong),
                    JValueOwned::Int(kind),
                    JValueOwned::Long(have as jlong),
                    JValueOwned::Long(ms as jlong),
                    JValueOwned::Int(code),
                ])
            }),
            Event::FileReceiveProgress { key, done } => {
                self.call("onFileReceiveProgress", "(JJ)V", |_| Some(vec![JValueOwned::Long(key as jlong), JValueOwned::Long(done as jlong)]))
            }
            Event::KeyFrameWanted { left_out } => self.call("onKeyFrameWanted", "(J)V", |_| Some(vec![JValueOwned::Long(left_out as jlong)])),
            Event::EncodeAs(now) => self.call("onEncodeAs", "(III)V", |_| {
                Some(vec![JValueOwned::Int(now.kbps as jint), JValueOwned::Int(now.fps as jint), JValueOwned::Int(now.max_res as jint)])
            }),
            // 0 = ended cleanly (we or the peer); otherwise the error code number.
            Event::Closed(code) => self.call("onClosed", "(I)V", |_| Some(vec![JValueOwned::Int(code.map_or(0, ErrorCode::as_i32))])),
        }
    }
}

fn read_string(env: &mut JNIEnv, value: &JString) -> Option<String> {
    env.get_string(value).ok().map(String::from)
}

/// JNI: `QuicCore.nativeConnect(host, port, fpHex, tokB64, events): Long`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeConnect(
    mut env: JNIEnv,
    _class: JClass,
    host: JString,
    port: jint,
    fp_hex: JString,
    tok_b64: JString,
    events: JObject,
) -> jlong {
    let outcome = catch_unwind(AssertUnwindSafe(|| -> Result<jlong, ConnectFailure> {
        let (Some(host), Some(fp), Some(tok)) = (read_string(&mut env, &host), read_string(&mut env, &fp_hex), read_string(&mut env, &tok_b64)) else {
            return Err(ConnectFailure::Internal);
        };
        let port = u16::try_from(port).map_err(|_| ConnectFailure::Port)?;
        let params = ConnectParams::parse(&host, port, &fp, &tok).map_err(ConnectFailure::from)?;
        let vm = env.get_java_vm().map_err(|_| ConnectFailure::Internal)?;
        let _ = VM.set(env.get_java_vm().map_err(|_| ConnectFailure::Internal)?);
        let events = env.new_global_ref(&events).map_err(|_| ConnectFailure::Internal)?;
        let client = Client::connect(params, Arc::new(JniSink { vm, events }), Timeouts::default());
        Ok(CLIENTS.insert(client))
    }));
    match outcome {
        Ok(Ok(handle)) => handle,
        Ok(Err(failure)) => failure as i64,
        Err(_) => ConnectFailure::Internal as i64,
    }
}

fn with_client<R>(handle: jlong, default: R, f: impl FnOnce(&Client) -> R) -> R {
    match catch_unwind(AssertUnwindSafe(|| CLIENTS.get(handle).map(|client| f(&client)))) {
        Ok(Some(value)) => value,
        _ => default,
    }
}

fn flag(ok: bool) -> jboolean {
    if ok {
        JNI_TRUE
    } else {
        JNI_FALSE
    }
}

/// JNI: `QuicCore.nativeSessionWrite(handle, line): Boolean`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeSessionWrite(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
    line: JString,
) -> jboolean {
    let Some(line) = read_string(&mut env, &line) else { return JNI_FALSE };
    flag(with_client(handle, false, |client| client.session_write(&line)))
}

/// JNI: `QuicCore.nativeSendDatagram(handle, bytes): Boolean`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeSendDatagram(
    env: JNIEnv,
    _class: JClass,
    handle: jlong,
    bytes: JByteArray,
) -> jboolean {
    let Ok(data) = env.convert_byte_array(&bytes) else { return JNI_FALSE };
    flag(with_client(handle, false, |client| client.send_datagram(&data)))
}

/// JNI: `QuicCore.nativeOpenUni(handle, channel): Long`: a stream id > 0, or the negative of an `ErrorCode` number.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeOpenUni(_env: JNIEnv, _class: JClass, handle: jlong, channel: jint) -> jlong {
    let Some(channel) = QuicChannel::from_type_id(channel as u64) else { return -i64::from(ErrorCode::Protocol.as_i32()) };
    with_client(handle, -i64::from(ErrorCode::LinkLost.as_i32()), |client| match client.open_uni(channel) {
        Ok(id) => id as i64,
        Err(code) => -i64::from(code.as_i32()),
    })
}

/// JNI: `QuicCore.nativeStreamWrite(handle, id, bytes): Boolean`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeStreamWrite(
    env: JNIEnv,
    _class: JClass,
    handle: jlong,
    id: jlong,
    bytes: JByteArray,
) -> jboolean {
    let Ok(data) = env.convert_byte_array(&bytes) else { return JNI_FALSE };
    flag(with_client(handle, false, |client| client.stream_write(id as u64, &data)))
}

/// JNI: `QuicCore.nativeStreamFinish(handle, id): Boolean`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeStreamFinish(_env: JNIEnv, _class: JClass, handle: jlong, id: jlong) -> jboolean {
    flag(with_client(handle, false, |client| client.stream_finish(id as u64)))
}

/// JNI: `QuicCore.nativeSendFrame(handle, channel, data, offset, size, ptsUs, codec, width, height): Boolean` (stage 3.4). `data` is a DIRECT
/// buffer (what an encoder hands out); it is read during the call only. `codec` 0 = not a key frame, and `width` / `height` are ignored then.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeSendFrame(
    env: JNIEnv,
    _class: JClass,
    handle: jlong,
    channel: jint,
    data: JByteBuffer,
    offset: jint,
    size: jint,
    pts_us: jlong,
    codec: jint,
    width: jint,
    height: jint,
) -> jboolean {
    let Some(channel) = QuicChannel::from_type_id(channel as u64).filter(|c| !c.is_bidirectional()) else { return JNI_FALSE };
    let Some(picture) = picture_from_jni(codec, width, height) else { return JNI_FALSE };
    let (Ok(start), Ok(capacity)) = (env.get_direct_buffer_address(&data), env.get_direct_buffer_capacity(&data)) else { return JNI_FALSE };
    let (Ok(offset), Ok(size)) = (usize::try_from(offset), usize::try_from(size)) else { return JNI_FALSE };
    if start.is_null() || offset.checked_add(size).is_none_or(|end| end > capacity) {
        return JNI_FALSE;
    }
    // SAFETY: `start` is the address of a direct buffer of `capacity` bytes that the caller's `data` keeps alive during this call, and
    // `offset + size` was just checked against it. The bytes are copied before the call returns.
    let frame = Bytes::copy_from_slice(unsafe { std::slice::from_raw_parts(start.add(offset), size) });
    flag(with_client(handle, false, |client| client.send_frame(channel, pts_us as u64, picture, frame)))
}

/// JNI: `QuicCore.nativeLimitVideo(handle, maxRes, fps, maxKbps, adapt): Boolean` (stage 3.5).
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeLimitVideo(
    _env: JNIEnv,
    _class: JClass,
    handle: jlong,
    max_res: jint,
    fps: jint,
    max_kbps: jint,
    adapt: jboolean,
) -> jboolean {
    let (Ok(max_res), Ok(fps), Ok(max_kbps)) = (u32::try_from(max_res), u32::try_from(fps), u32::try_from(max_kbps)) else { return JNI_FALSE };
    if max_res == 0 || fps == 0 || max_kbps == 0 {
        return JNI_FALSE;
    }
    flag(with_client(handle, false, |client| client.limit_video(Limits { max_res, fps, max_kbps, adapt: adapt != JNI_FALSE })))
}

/// `Some(None)` = not a key frame, `None` = numbers that cannot be a picture.
pub fn picture_from_jni(codec: i32, width: i32, height: i32) -> Option<Option<Picture>> {
    if codec == 0 {
        return Some(None);
    }
    let codec = u8::try_from(codec).ok().and_then(VideoCodec::from_number)?;
    let (width, height) = (u16::try_from(width).ok()?, u16::try_from(height).ok()?);
    (width > 0 && height > 0).then_some(Some(Picture { codec, width, height }))
}

/// JNI: `QuicCore.nativeClose(handle, code)`: closes, waits for the CONNECTION_CLOSE to leave (at most a few seconds) and forgets the handle.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeClose(_env: JNIEnv, _class: JClass, handle: jlong, code: jint) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(client) = CLIENTS.remove(handle) {
            client.close(u32::try_from(code).unwrap_or(0));
        }
    }));
}

/// What Kotlin's `nativeFileDecide(have, fd, err)` means. `err != 0` refuses (an unknown number is read as `write`); otherwise the
/// descriptor is the file to write. The descriptor is OURS from the moment it arrives, so every way out that does not hand it on closes it.
pub fn decision_from_jni(have: i64, fd: i32, err: i32) -> Option<FileDecision> {
    use std::os::fd::FromRawFd;
    // SAFETY: Kotlin passes a descriptor it detached (`ParcelFileDescriptor.detachFd`) and never touches again; -1 means none.
    let file = (fd >= 0).then(|| unsafe { std::fs::File::from_raw_fd(fd) });
    if err != 0 {
        return Some(FileDecision::Refuse(WireError::from_number(err).unwrap_or(WireError::Write)));
    }
    let have = u64::try_from(have).ok()?;
    Some(FileDecision::Accept { have, file: file? })
}

/// JNI: `QuicCore.nativeFileDecide(handle, key, have, fd, err): Boolean`: answers an `onFileOffer`. False when it was too late.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeFileDecide(
    _env: JNIEnv,
    _class: JClass,
    handle: jlong,
    key: jlong,
    have: jlong,
    fd: jint,
    err: jint,
) -> jboolean {
    let Some(decision) = decision_from_jni(have, fd, err) else { return JNI_FALSE };
    flag(with_client(handle, false, move |client| client.file_decide(key as u64, decision)))
}

/// JNI: `QuicCore.nativeSendTestFile(handle, size, id, name): Boolean`: DEBUG AID (stage 2.4), see [`quic_core::client::Client::send_test_file`]. The
/// outcome comes back as `onTestFileSent`. Only the debug broadcast receiver reaches the Kotlin side of this.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeSendTestFile(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
    size: jlong,
    id: JString,
    name: JString,
) -> jboolean {
    let (Some(id), Some(name)) = (read_string(&mut env, &id), read_string(&mut env, &name)) else { return JNI_FALSE };
    let Ok(size) = u64::try_from(size) else { return JNI_FALSE };
    flag(with_client(handle, false, |client| client.send_test_file(size, &id, &name)))
}

/// JNI: `QuicCore.nativeSendFile(handle, key, id, name, dir, mime, size, mtime, fd): Boolean`: sends the file behind `fd` to the Mac (stage 2.5),
/// see [`quic_core::client::Client::send_file`]. The descriptor is OURS from the moment it arrives, so every way out closes it unless the
/// client took it; progress and the end come back as `onFileProgress` / `onFileSent`.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeSendFile(
    mut env: JNIEnv,
    _class: JClass,
    handle: jlong,
    key: jlong,
    id: JString,
    name: JString,
    dir: JString,
    mime: JString,
    size: jlong,
    mtime: jlong,
    fd: jint,
) -> jboolean {
    use std::os::fd::FromRawFd;
    // SAFETY: Kotlin passes a descriptor it detached (`ParcelFileDescriptor.detachFd`) and never touches again; -1 means none.
    let file = (fd >= 0).then(|| unsafe { std::fs::File::from_raw_fd(fd) });
    let (Some(id), Some(name), Some(mime)) = (read_string(&mut env, &id), read_string(&mut env, &name), read_string(&mut env, &mime)) else { return JNI_FALSE };
    let dir = if dir.is_null() { None } else { read_string(&mut env, &dir) };
    let (Some(file), Ok(size), Ok(mtime), Ok(key)) = (file, u64::try_from(size), u64::try_from(mtime), u64::try_from(key)) else { return JNI_FALSE };
    let header = Header { dir, id, mime, mtime, name, size };
    flag(with_client(handle, false, move |client| client.send_file(key, header, file)))
}

/// JNI: `QuicCore.nativeCancelFile(handle, key): Boolean`: stops the send under `key` (stage 2.5).
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeCancelFile(_env: JNIEnv, _class: JClass, handle: jlong, key: jlong) -> jboolean {
    flag(with_client(handle, false, |client| client.cancel_file(key as u64)))
}

/// JNI: `QuicCore.nativeCancelReceive(handle, key): Boolean`: stops the file being RECEIVED under `key` (stage 2.9). False = nothing to stop.
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeCancelReceive(_env: JNIEnv, _class: JClass, handle: jlong, key: jlong) -> jboolean {
    flag(with_client(handle, false, |client| client.cancel_receive(key as u64)))
}

/// JNI: `QuicCore.nativeFileFinish(handle, key, err): Boolean`: answers an `onFileWritten` (`err` 0 = the file is in its final place).
#[no_mangle]
pub extern "system" fn Java_expo_modules_selfadb_quic_QuicCore_nativeFileFinish(_env: JNIEnv, _class: JClass, handle: jlong, key: jlong, err: jint) -> jboolean {
    let result = if err == 0 { Ok(()) } else { Err(WireError::from_number(err).unwrap_or(WireError::Write)) };
    flag(with_client(handle, false, |client| client.file_finish(key as u64, result)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::IntoRawFd;

    fn open_fd() -> i32 {
        std::fs::File::open("/dev/null").unwrap().into_raw_fd()
    }

    fn is_open(fd: i32) -> bool {
        // SAFETY: only asks the kernel about a number; a closed one answers EBADF.
        extern "C" {
            fn fcntl(fd: i32, cmd: i32, ...) -> i32;
        }
        unsafe { fcntl(fd, 1 /* F_GETFD */) != -1 }
    }

    #[test]
    fn an_error_number_refuses_and_an_unknown_one_reads_as_write() {
        for (n, code) in [(1, WireError::Space), (2, WireError::Busy), (3, WireError::BadId), (4, WireError::Write), (5, WireError::TooMany), (6, WireError::BadHeader), (7, WireError::Size), (8, WireError::Cancelled)] {
            assert!(matches!(decision_from_jni(0, -1, n), Some(FileDecision::Refuse(c)) if c == code), "{n}");
        }
        assert!(matches!(decision_from_jni(0, -1, 99), Some(FileDecision::Refuse(WireError::Write))));
        assert!(matches!(decision_from_jni(0, -1, -3), Some(FileDecision::Refuse(WireError::Write))));
    }

    #[test]
    fn the_error_numbers_are_fixed() {
        // Kotlin's QuicFileStream.WireError.number mirrors these: they may not drift.
        let all = [WireError::Space, WireError::Busy, WireError::BadId, WireError::Write, WireError::TooMany, WireError::BadHeader, WireError::Size, WireError::Cancelled];
        assert_eq!(all.map(WireError::number), [1, 2, 3, 4, 5, 6, 7, 8]);
        assert!(all.into_iter().all(|e| WireError::from_number(e.number()) == Some(e)));
        assert_eq!(WireError::from_number(0), None);
        assert_eq!(WireError::from_number(9), None);
    }

    #[test]
    fn a_descriptor_and_no_error_is_an_acceptance_that_owns_the_file() {
        let fd = open_fd();
        let Some(FileDecision::Accept { have, file }) = decision_from_jni(1_048_576, fd, 0) else { panic!("not accepted") };
        assert_eq!(have, 1_048_576);
        assert!(is_open(fd));
        drop(file);
        assert!(!is_open(fd), "dropping the accepted file closes the descriptor");
    }

    #[test]
    fn a_descriptor_that_is_not_used_is_closed() {
        let refused = open_fd();
        assert!(matches!(decision_from_jni(0, refused, 2), Some(FileDecision::Refuse(WireError::Busy))));
        assert!(!is_open(refused), "a refusal that came with a descriptor must close it");
        let negative_have = open_fd();
        assert!(decision_from_jni(-1, negative_have, 0).is_none());
        assert!(!is_open(negative_have), "an invalid answer must close the descriptor too");
        assert!(decision_from_jni(0, -1, 0).is_none(), "an acceptance without a file is nothing");
    }

    #[test]
    fn handles_are_positive_unique_and_forgotten_when_removed() {
        let registry: Registry<&str> = Registry::new();
        let a = registry.insert("a");
        let b = registry.insert("b");
        assert!(a > 0 && b > 0 && a != b);
        assert_eq!(registry.get(a).as_deref(), Some(&"a"));
        assert_eq!(registry.len(), 2);
        assert_eq!(registry.remove(a).as_deref(), Some(&"a"));
        assert!(registry.get(a).is_none(), "a closed handle must be a miss, not a crash");
        assert!(registry.remove(a).is_none(), "closing twice is harmless");
        assert_eq!(registry.get(b).as_deref(), Some(&"b"));
        assert!(registry.get(0).is_none() && registry.get(-1).is_none() && registry.get(i64::MAX).is_none());
    }

    #[test]
    fn a_handle_is_never_reused() {
        let registry: Registry<u8> = Registry::new();
        let first = registry.insert(1);
        registry.remove(first);
        assert_ne!(registry.insert(2), first);
    }

    #[test]
    fn connect_failures_have_fixed_negative_numbers() {
        // Kotlin's QuicCore maps these numbers: they may not drift.
        assert_eq!(ConnectFailure::Host as i64, -1);
        assert_eq!(ConnectFailure::Port as i64, -2);
        assert_eq!(ConnectFailure::Fingerprint as i64, -3);
        assert_eq!(ConnectFailure::Token as i64, -4);
        assert_eq!(ConnectFailure::Internal as i64, -5);
        assert_eq!(ConnectFailure::from(ParamError::Fingerprint), ConnectFailure::Fingerprint);
        assert_eq!(ConnectFailure::from(ParamError::Token), ConnectFailure::Token);
    }
}
