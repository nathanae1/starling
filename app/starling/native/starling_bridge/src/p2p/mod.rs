//! p2p — raw-quinn direct-connect FFI surface (Ed25519 mutual TLS 1.3 +
//! shared-socket QUIC + connection migration) for Starling's mobile app.
//!
//! Wave 2 (#7) + FFI invariants folded from #25:
//! - [`LpHandle`] owns `tokio::runtime::Runtime` directly (never inside
//!   `Arc<Inner>`), matching `ArtiHandle`, so `lp_shutdown` and re-init
//!   cleanly tear down `IfWatcher` and all child tasks without leaking threads.
//! - `lp_init` tears down any prior orphaned handle in `HANDLE_SLOT` before
//!   building a fresh one.
//! - Every FFI entrypoint wraps all handle derefs and logic in `catch_unwind`,
//!   null-checks input and output pointers, and short-circuits `len == 0`
//!   before `std::slice::from_raw_parts`.
//! - Incoming frames > 16 MiB are rejected before buffering/allocating.

#![allow(clippy::missing_safety_doc)]

use std::cell::RefCell;
use std::ffi::{c_char, c_int, CStr, CString};
use std::os::raw::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;

use parking_lot::Mutex;
use tokio::runtime::Runtime;
use tokio::sync::oneshot;
use zeroize::Zeroize;

pub(crate) mod inner;
pub(crate) mod interfaces;
pub(crate) mod masque;
pub(crate) mod multiaddr;
pub(crate) mod peer_id;
pub(crate) mod tls;

use inner::{Inner, ReadEvent, WriteCmd};
use multiaddr::Multiaddr;

thread_local! {
    static LAST_ERROR: RefCell<Option<String>> = const { RefCell::new(None) };
}

/// Process-wide handle slot. Survives Flutter hot restart (which destroys the
/// Dart isolate but leaves the native process alive). Tracks the most recent
/// live handle so a subsequent `lp_init` tears the orphan down before building
/// a fresh one. Cleared by [`lp_shutdown`].
static HANDLE_SLOT: Mutex<Option<usize>> = Mutex::new(None);

fn set_last_error(msg: impl Into<String>) {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = Some(msg.into()));
}

fn clear_last_error() {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = None);
}

// --- Status codes ---
// Layout MUST match `Libp2pStatusCode` in `lib/services/libp2p/ffi_bindings.dart`.

pub const LP_OK: c_int = 0;
pub const LP_ERR_NULL: c_int = -1;
pub const LP_ERR_UTF8: c_int = -2;
pub const LP_ERR_PANIC: c_int = -3;
pub const LP_ERR_NOT_INITIALIZED: c_int = -4;
pub const LP_ERR_LISTEN: c_int = -5;
pub const LP_ERR_DIAL_TIMEOUT: c_int = -6;
pub const LP_ERR_PROTOCOL: c_int = -7;
pub const LP_ERR_STREAM_CLOSED: c_int = -8;
pub const LP_ERR_BUFFER_TOO_SMALL: c_int = -9;
pub const LP_ERR_UNIMPLEMENTED: c_int = -10;

/// Opaque handle returned by [`lp_init`].
///
/// Owns the Tokio runtime directly (NOT inside `Arc<Inner>`) so shutdown drops
/// all spawned tasks (`IfWatcher`, accept loops, stream tasks) without cycles.
pub struct LpHandle {
    runtime: Runtime,
    inner: Arc<Inner>,
}

fn teardown_handle(handle: Box<LpHandle>) {
    handle.inner.shutdown();
    let LpHandle { runtime, inner } = *handle;
    drop(inner);
    runtime.shutdown_timeout(Duration::from_secs(2));
}

// --- FFI surface ---

/// Initialize the raw-quinn P2P bridge and return an opaque handle.
///
/// Tears down any prior orphaned handle in `HANDLE_SLOT` (hot-restart safety).
/// Returns NULL on failure with [`lp_last_error`] populated.
#[no_mangle]
pub unsafe extern "C" fn lp_init(
    data_dir: *const c_char,
    seed_ptr: *const u8,
    seed_len: usize,
    post_c_object_fn_ptr: *mut c_void,
) -> *mut LpHandle {
    clear_last_error();
    let res = catch_unwind(AssertUnwindSafe(|| -> Result<*mut LpHandle, String> {
        // Hot-restart / re-init safety (#25): tear down any prior orphaned
        // handle before constructing a fresh runtime + endpoint.
        if let Some(addr) = HANDLE_SLOT.lock().take() {
            let prior = Box::from_raw(addr as *mut LpHandle);
            teardown_handle(prior);
        }

        if data_dir.is_null() || seed_ptr.is_null() {
            return Err("data_dir or seed pointer was null".into());
        }
        if seed_len != 32 {
            return Err(format!("expected 32-byte Ed25519 seed, got {seed_len}"));
        }
        let _data_dir = CStr::from_ptr(data_dir)
            .to_str()
            .map_err(|e| format!("data_dir not UTF-8: {e}"))?;

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("quic-p2p-bridge")
            .enable_all()
            .build()
            .map_err(|e| format!("tokio runtime: {e}"))?;

        let mut seed = [0u8; 32];
        seed.copy_from_slice(std::slice::from_raw_parts(seed_ptr, 32));
        let inner = Inner::new(&seed).map_err(|e| format!("inner: {e:#}"))?;
        seed.zeroize();

        if !post_c_object_fn_ptr.is_null() {
            let f: allo_isolate::ffi::DartPostCObjectFnType =
                std::mem::transmute(post_c_object_fn_ptr);
            allo_isolate::store_dart_post_cobject(f);
        }

        let handle = Box::new(LpHandle { runtime, inner });
        let raw = Box::into_raw(handle);
        *HANDLE_SLOT.lock() = Some(raw as usize);
        Ok(raw)
    }));
    match res {
        Ok(Ok(handle)) => handle,
        Ok(Err(msg)) => {
            set_last_error(msg);
            ptr::null_mut()
        }
        Err(_) => {
            set_last_error("panic in lp_init");
            ptr::null_mut()
        }
    }
}

/// Bind the shared dual-stack UDP/QUIC endpoint and start accepting inbound
/// connections + interface events. Idempotent.
#[no_mangle]
pub unsafe extern "C" fn lp_listen(handle: *mut LpHandle) -> c_int {
    guard_handle(handle, |h| match h.inner.start_listen(h.runtime.handle()) {
        Ok(()) => LP_OK,
        Err(e) => {
            set_last_error(format!("listen: {e:#}"));
            LP_ERR_LISTEN
        }
    })
}

/// Rebind the QUIC endpoint onto a fresh UDP socket to trigger QUIC connection
/// migration (e.g., when the mobile OS reports a Wi-Fi ↔ cellular transition).
#[no_mangle]
pub unsafe extern "C" fn lp_rebind_network(handle: *mut LpHandle) -> c_int {
    guard_handle(handle, |h| {
        let _enter = h.runtime.enter();
        match h.inner.rebind_socket() {
            Ok(_) => LP_OK,
            Err(e) => {
                set_last_error(format!("rebind_network: {e:#}"));
                LP_ERR_LISTEN
            }
        }
    })
}

/// Write a CBOR-encoded list of currently-observed external multiaddrs into
/// `out_buf`. Returns the number of bytes written or a negative [`LP_ERR_*`].
#[no_mangle]
pub unsafe extern "C" fn lp_observed_addrs(
    handle: *mut LpHandle,
    out_buf: *mut u8,
    buf_len: usize,
) -> isize {
    guard_handle_isize(handle, |h| {
        if out_buf.is_null() && buf_len != 0 {
            set_last_error("null out_buf");
            return LP_ERR_NULL as isize;
        }
        let addrs = h.inner.observed_addrs.read();
        let bytes = inner::encode_observed_addrs_cbor(&addrs);
        if bytes.len() > buf_len {
            return LP_ERR_BUFFER_TOO_SMALL as isize;
        }
        if !bytes.is_empty() {
            if out_buf.is_null() {
                set_last_error("null out_buf");
                return LP_ERR_NULL as isize;
            }
            ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
        }
        bytes.len() as isize
    })
}

/// Inject an externally observed multiaddr.
#[no_mangle]
pub unsafe extern "C" fn lp_add_observed_addr(
    handle: *mut LpHandle,
    multiaddr_ptr: *const u8,
    len: usize,
) -> c_int {
    guard_handle(handle, |h| {
        if len == 0 {
            set_last_error("empty multiaddr");
            return LP_ERR_PROTOCOL;
        }
        if multiaddr_ptr.is_null() {
            set_last_error("null multiaddr_ptr");
            return LP_ERR_NULL;
        }
        let bytes = std::slice::from_raw_parts(multiaddr_ptr, len);
        let addr = match Multiaddr::from_bytes(bytes) {
            Ok(a) => a,
            Err(e) => {
                set_last_error(format!("bad multiaddr: {e}"));
                return LP_ERR_PROTOCOL;
            }
        };
        h.inner.insert_observed_if_routable(addr);
        LP_OK
    })
}

/// Issue a direct QUIC dial authenticating `peer_id_cstr`'s Ed25519 identity.
/// Returns a positive connection id or a negative [`LP_ERR_*`].
#[no_mangle]
pub unsafe extern "C" fn lp_dial_direct(
    handle: *mut LpHandle,
    peer_id_cstr: *const c_char,
    addrs_cbor: *const u8,
    addrs_len: usize,
    timeout_ms: u32,
) -> i64 {
    guard_handle_i64(handle, |h| {
        if peer_id_cstr.is_null() || (addrs_cbor.is_null() && addrs_len != 0) {
            set_last_error("null argument to lp_dial_direct");
            return LP_ERR_NULL as i64;
        }
        let peer_str = match CStr::from_ptr(peer_id_cstr).to_str() {
            Ok(s) => s,
            Err(_) => {
                set_last_error("peer_id not UTF-8");
                return LP_ERR_UTF8 as i64;
            }
        };
        let peer = match inner::parse_peer_id(peer_str) {
            Ok(p) => p,
            Err(e) => {
                set_last_error(e);
                return LP_ERR_PROTOCOL as i64;
            }
        };
        let addrs_bytes = if addrs_len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(addrs_cbor, addrs_len)
        };
        let addrs = match inner::decode_addrs_cbor(addrs_bytes) {
            Ok(a) => a,
            Err(e) => {
                set_last_error(e);
                return LP_ERR_PROTOCOL as i64;
            }
        };
        let timeout = Duration::from_millis(timeout_ms.into());
        let inner_arc = Arc::clone(&h.inner);
        let result = h
            .runtime
            .block_on(async move { inner_arc.dial_direct(peer, addrs, timeout).await });
        match result {
            Ok(id) => id,
            Err(e) => {
                set_last_error(e);
                LP_ERR_DIAL_TIMEOUT as i64
            }
        }
    })
}

/// Wave 3 (#10) — Dial `peer_id_cstr` through a self-hosted MASQUE
/// `CONNECT-UDP` relay when direct IPv6/IPv4 fails.
#[no_mangle]
pub unsafe extern "C" fn lp_dial_masque(
    handle: *mut LpHandle,
    peer_id_cstr: *const c_char,
    relay_addr_cstr: *const c_char,
    cert_fp_cstr: *const c_char,
    token_cstr: *const c_char,
    target_addr_cstr: *const c_char,
    timeout_ms: u32,
) -> i64 {
    guard_handle_i64(handle, |h| {
        if peer_id_cstr.is_null()
            || relay_addr_cstr.is_null()
            || cert_fp_cstr.is_null()
            || token_cstr.is_null()
            || target_addr_cstr.is_null()
        {
            set_last_error("null argument to lp_dial_masque");
            return LP_ERR_NULL as i64;
        }
        let Ok(peer_str) = CStr::from_ptr(peer_id_cstr).to_str() else {
            set_last_error("peer_id not UTF-8");
            return LP_ERR_UTF8 as i64;
        };
        let Ok(relay_str) = CStr::from_ptr(relay_addr_cstr).to_str() else {
            set_last_error("relay_addr not UTF-8");
            return LP_ERR_UTF8 as i64;
        };
        let Ok(fp_str) = CStr::from_ptr(cert_fp_cstr).to_str() else {
            set_last_error("cert_fp not UTF-8");
            return LP_ERR_UTF8 as i64;
        };
        let Ok(token_str) = CStr::from_ptr(token_cstr).to_str() else {
            set_last_error("token not UTF-8");
            return LP_ERR_UTF8 as i64;
        };
        let Ok(target_str) = CStr::from_ptr(target_addr_cstr).to_str() else {
            set_last_error("target_addr not UTF-8");
            return LP_ERR_UTF8 as i64;
        };

        let peer = match inner::parse_peer_id(peer_str) {
            Ok(p) => p,
            Err(e) => {
                set_last_error(e);
                return LP_ERR_PROTOCOL as i64;
            }
        };
        let relay_addr: std::net::SocketAddr = match relay_str.parse() {
            Ok(a) => a,
            Err(e) => {
                set_last_error(format!("bad relay_addr: {e}"));
                return LP_ERR_PROTOCOL as i64;
            }
        };
        let target_addr: std::net::SocketAddr = match target_str.parse() {
            Ok(a) => a,
            Err(e) => {
                set_last_error(format!("bad target_addr: {e}"));
                return LP_ERR_PROTOCOL as i64;
            }
        };

        let fp = fp_str.to_string();
        let token = token_str.to_string();
        let timeout = Duration::from_millis(timeout_ms.into());
        let inner_arc = Arc::clone(&h.inner);
        let result = h.runtime.block_on(async move {
            masque::dial_via_masque(
                &inner_arc,
                peer,
                relay_addr,
                &fp,
                &token,
                target_addr,
                timeout,
            )
            .await
        });
        match result {
            Ok(id) => id,
            Err(e) => {
                set_last_error(e);
                LP_ERR_DIAL_TIMEOUT as i64
            }
        }
    })
}

/// Wave 3 (#10) — Allocate a wildcard UDP bind on a self-hosted MASQUE relay
/// and bridge inbound peer QUIC packets to the local endpoint. Writes the
/// allocated `ip:port` UTF-8 string into `out_buf`.
#[no_mangle]
pub unsafe extern "C" fn lp_bind_masque_relay(
    handle: *mut LpHandle,
    relay_addr_cstr: *const c_char,
    cert_fp_cstr: *const c_char,
    token_cstr: *const c_char,
    out_buf: *mut u8,
    buf_len: usize,
) -> isize {
    guard_handle_isize(handle, |h| {
        if relay_addr_cstr.is_null()
            || cert_fp_cstr.is_null()
            || token_cstr.is_null()
            || (out_buf.is_null() && buf_len != 0)
        {
            set_last_error("null argument to lp_bind_masque_relay");
            return LP_ERR_NULL as isize;
        }
        let Ok(relay_str) = CStr::from_ptr(relay_addr_cstr).to_str() else {
            set_last_error("relay_addr not UTF-8");
            return LP_ERR_UTF8 as isize;
        };
        let Ok(fp_str) = CStr::from_ptr(cert_fp_cstr).to_str() else {
            set_last_error("cert_fp not UTF-8");
            return LP_ERR_UTF8 as isize;
        };
        let Ok(token_str) = CStr::from_ptr(token_cstr).to_str() else {
            set_last_error("token not UTF-8");
            return LP_ERR_UTF8 as isize;
        };
        let relay_addr: std::net::SocketAddr = match relay_str.parse() {
            Ok(a) => a,
            Err(e) => {
                set_last_error(format!("bad relay_addr: {e}"));
                return LP_ERR_PROTOCOL as isize;
            }
        };
        let fp = fp_str.to_string();
        let token = token_str.to_string();
        let inner_arc = Arc::clone(&h.inner);
        let result = h.runtime.block_on(async move {
            masque::bind_masque_relay(&inner_arc, relay_addr, &fp, &token).await
        });
        match result {
            Ok(public_addr) => {
                let s = public_addr.to_string();
                let bytes = s.as_bytes();
                if bytes.len() > buf_len {
                    return LP_ERR_BUFFER_TOO_SMALL as isize;
                }
                if !bytes.is_empty() {
                    if out_buf.is_null() {
                        return LP_ERR_NULL as isize;
                    }
                    ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
                }
                bytes.len() as isize
            }
            Err(e) => {
                set_last_error(e);
                LP_ERR_DIAL_TIMEOUT as isize
            }
        }
    })
}

/// Open a multiplexed QUIC stream for `protocol_cstr` over an existing
/// connection. Returns a positive stream id or a negative [`LP_ERR_*`].
#[no_mangle]
pub unsafe extern "C" fn lp_open_stream(
    handle: *mut LpHandle,
    conn_id: i64,
    protocol_cstr: *const c_char,
) -> i64 {
    guard_handle_i64(handle, |h| {
        if protocol_cstr.is_null() {
            set_last_error("null protocol_cstr");
            return LP_ERR_NULL as i64;
        }
        let protocol = match CStr::from_ptr(protocol_cstr).to_str() {
            Ok(s) => s.to_string(),
            Err(_) => {
                set_last_error("protocol not UTF-8");
                return LP_ERR_UTF8 as i64;
            }
        };
        let inner_arc = Arc::clone(&h.inner);
        let result = h
            .runtime
            .block_on(async move { inner_arc.open_outbound_stream(conn_id, protocol).await });
        match result {
            Ok(id) => id,
            Err(e) => {
                set_last_error(e);
                LP_ERR_PROTOCOL as i64
            }
        }
    })
}

/// Write one length-delimited frame to a stream.
///
/// Short-circuits `len == 0` BEFORE calling `std::slice::from_raw_parts` so a
/// null pointer with `len == 0` never triggers UB (#25 / #7).
#[no_mangle]
pub unsafe extern "C" fn lp_stream_write(
    handle: *mut LpHandle,
    stream_id: i64,
    data_ptr: *const u8,
    len: usize,
    finish: bool,
) -> c_int {
    guard_handle(handle, |h| {
        let data = if len == 0 {
            Vec::new()
        } else {
            if data_ptr.is_null() {
                set_last_error("null data_ptr with non-zero len");
                return LP_ERR_NULL;
            }
            std::slice::from_raw_parts(data_ptr, len).to_vec()
        };
        let stream = match h.inner.streams.read().get(&stream_id).cloned() {
            Some(s) => s,
            None => {
                set_last_error("unknown stream id");
                return LP_ERR_STREAM_CLOSED;
            }
        };
        let (tx, rx) = oneshot::channel();
        if stream
            .write_tx
            .send(WriteCmd::Frame {
                data,
                finish,
                reply: tx,
            })
            .is_err()
        {
            set_last_error("stream writer task gone");
            return LP_ERR_STREAM_CLOSED;
        }
        let result = h
            .runtime
            .block_on(async move { tokio::time::timeout(Duration::from_secs(30), rx).await });
        match result {
            Ok(Ok(Ok(()))) => LP_OK,
            Ok(Ok(Err(e))) => {
                set_last_error(e);
                LP_ERR_STREAM_CLOSED
            }
            Ok(Err(_)) => {
                set_last_error("write reply dropped");
                LP_ERR_STREAM_CLOSED
            }
            Err(_) => {
                set_last_error("write timeout");
                LP_ERR_DIAL_TIMEOUT
            }
        }
    })
}

/// Read exactly one length-delimited frame. Returns bytes written into
/// `out_buf`, or a negative [`LP_ERR_*`].
#[no_mangle]
pub unsafe extern "C" fn lp_stream_read(
    handle: *mut LpHandle,
    stream_id: i64,
    out_buf: *mut u8,
    buf_len: usize,
    timeout_ms: u32,
) -> isize {
    guard_handle_isize(handle, |h| {
        if out_buf.is_null() && buf_len != 0 {
            set_last_error("null out_buf");
            return LP_ERR_NULL as isize;
        }
        let stream = match h.inner.streams.read().get(&stream_id).cloned() {
            Some(s) => s,
            None => {
                set_last_error("unknown stream id");
                return LP_ERR_STREAM_CLOSED as isize;
            }
        };

        // Check stashed frame from a previous LP_ERR_BUFFER_TOO_SMALL retry.
        if let Some(bytes) = stream.pending_frame.lock().take() {
            if bytes.len() > buf_len {
                set_last_error(format!(
                    "frame too large for buffer ({} > {})",
                    bytes.len(),
                    buf_len
                ));
                *stream.pending_frame.lock() = Some(bytes);
                return LP_ERR_BUFFER_TOO_SMALL as isize;
            }
            if !bytes.is_empty() {
                if out_buf.is_null() {
                    *stream.pending_frame.lock() = Some(bytes);
                    set_last_error("null out_buf");
                    return LP_ERR_NULL as isize;
                }
                ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
            }
            return bytes.len() as isize;
        }

        let timeout = Duration::from_millis(timeout_ms.into());
        let result = h.runtime.block_on(async {
            let mut rx_guard = stream.read_rx.lock().await;
            tokio::time::timeout(timeout, rx_guard.recv()).await
        });
        match result {
            Ok(Some(ReadEvent::Frame(bytes))) => {
                if bytes.len() > buf_len {
                    set_last_error(format!(
                        "frame too large for buffer ({} > {})",
                        bytes.len(),
                        buf_len
                    ));
                    *stream.pending_frame.lock() = Some(bytes);
                    LP_ERR_BUFFER_TOO_SMALL as isize
                } else {
                    if !bytes.is_empty() {
                        if out_buf.is_null() {
                            *stream.pending_frame.lock() = Some(bytes);
                            set_last_error("null out_buf");
                            return LP_ERR_NULL as isize;
                        }
                        ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, bytes.len());
                    }
                    bytes.len() as isize
                }
            }
            Ok(Some(ReadEvent::Closed)) | Ok(None) => {
                set_last_error("stream closed");
                LP_ERR_STREAM_CLOSED as isize
            }
            Ok(Some(ReadEvent::Error(e))) => {
                set_last_error(e);
                LP_ERR_STREAM_CLOSED as isize
            }
            Err(_) => {
                set_last_error("read timeout");
                LP_ERR_DIAL_TIMEOUT as isize
            }
        }
    })
}

/// Close a stream.
#[no_mangle]
pub unsafe extern "C" fn lp_stream_close(handle: *mut LpHandle, stream_id: i64) -> c_int {
    guard_handle(handle, |h| {
        let stream = match h.inner.streams.read().get(&stream_id).cloned() {
            Some(s) => s,
            None => return LP_OK,
        };
        let (tx, rx) = oneshot::channel();
        let _ = stream.write_tx.send(WriteCmd::Close(tx));
        let _ = h
            .runtime
            .block_on(async { tokio::time::timeout(Duration::from_secs(2), rx).await });
        h.inner.drop_stream(stream_id);
        LP_OK
    })
}

/// Register a Dart Native Port for event delivery.
#[no_mangle]
pub unsafe extern "C" fn lp_set_event_port(handle: *mut LpHandle, native_port: i64) -> c_int {
    guard_handle(handle, |h| {
        h.inner.event_port.store(native_port, Ordering::Release);
        LP_OK
    })
}

/// Register an inbound stream handler for `protocol_cstr`.
#[no_mangle]
pub unsafe extern "C" fn lp_register_inbound_handler(
    handle: *mut LpHandle,
    protocol_cstr: *const c_char,
) -> c_int {
    guard_handle(handle, |h| {
        if protocol_cstr.is_null() {
            set_last_error("null protocol_cstr");
            return LP_ERR_NULL;
        }
        let s = match CStr::from_ptr(protocol_cstr).to_str() {
            Ok(s) if !s.is_empty() && s.starts_with('/') => s.to_string(),
            Ok(_) => {
                set_last_error("protocol must be non-empty and start with '/'");
                return LP_ERR_PROTOCOL;
            }
            Err(_) => {
                set_last_error("protocol not UTF-8");
                return LP_ERR_UTF8;
            }
        };
        h.inner.inbound_handlers.write().insert(s);
        LP_OK
    })
}

/// Returns the local base58-encoded PeerId. Caller frees with
/// [`lp_string_free`]. Returns NULL on invalid/null handle.
#[no_mangle]
pub unsafe extern "C" fn lp_local_peer_id(handle: *mut LpHandle) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| -> *mut c_char {
        if handle.is_null() {
            set_last_error("lp_local_peer_id called with null handle");
            return ptr::null_mut();
        }
        let h = &*handle;
        let s = h.inner.local_peer_id.to_base58();
        match CString::new(s) {
            Ok(c) => c.into_raw(),
            Err(_) => ptr::null_mut(),
        }
    }));
    res.unwrap_or_else(|_| {
        set_last_error("panic in lp_local_peer_id");
        ptr::null_mut()
    })
}

/// Stop the QUIC endpoint, cancel background tasks, and shut down the runtime.
#[no_mangle]
pub unsafe extern "C" fn lp_shutdown(handle: *mut LpHandle) -> c_int {
    let res = catch_unwind(AssertUnwindSafe(|| -> c_int {
        if handle.is_null() {
            return LP_ERR_NULL;
        }
        {
            let mut slot = HANDLE_SLOT.lock();
            if matches!(*slot, Some(addr) if addr == handle as usize) {
                *slot = None;
            }
        }
        let lp = Box::from_raw(handle);
        teardown_handle(lp);
        LP_OK
    }));
    res.unwrap_or(LP_ERR_PANIC)
}

/// Most recent error message on this thread. Caller frees with
/// [`lp_string_free`].
#[no_mangle]
pub unsafe extern "C" fn lp_last_error() -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| {
        LAST_ERROR.with(|slot| {
            slot.borrow()
                .as_ref()
                .and_then(|s| CString::new(s.as_str()).ok())
                .map(|c| c.into_raw())
                .unwrap_or(ptr::null_mut())
        })
    }));
    res.unwrap_or(ptr::null_mut())
}

/// Free a string returned by the bridge.
#[no_mangle]
pub unsafe extern "C" fn lp_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let _ = CString::from_raw(ptr);
    }));
}

// --- FFI boundary guards ---

fn guard_handle<F>(handle: *mut LpHandle, f: F) -> c_int
where
    F: FnOnce(&LpHandle) -> c_int,
{
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            set_last_error("null handle");
            return LP_ERR_NULL;
        }
        let h = unsafe { &*handle };
        f(h)
    }));
    match res {
        Ok(code) => code,
        Err(_) => {
            set_last_error("panic at FFI boundary");
            LP_ERR_PANIC
        }
    }
}

fn guard_handle_i64<F>(handle: *mut LpHandle, f: F) -> i64
where
    F: FnOnce(&LpHandle) -> i64,
{
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            set_last_error("null handle");
            return LP_ERR_NULL as i64;
        }
        let h = unsafe { &*handle };
        f(h)
    }));
    match res {
        Ok(v) => v,
        Err(_) => {
            set_last_error("panic at FFI boundary");
            LP_ERR_PANIC as i64
        }
    }
}

fn guard_handle_isize<F>(handle: *mut LpHandle, f: F) -> isize
where
    F: FnOnce(&LpHandle) -> isize,
{
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            set_last_error("null handle");
            return LP_ERR_NULL as isize;
        }
        let h = unsafe { &*handle };
        f(h)
    }));
    match res {
        Ok(v) => v,
        Err(_) => {
            set_last_error("panic at FFI boundary");
            LP_ERR_PANIC as isize
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};

    fn make_handle(seed_byte: u8) -> *mut LpHandle {
        let dir = CString::new("/tmp").unwrap();
        let seed = [seed_byte; 32];
        // Note: lp_init tears down HANDLE_SLOT, so for dual-node tests we
        // construct LpHandle directly via Inner + Runtime for the second node.
        let h = unsafe { lp_init(dir.as_ptr(), seed.as_ptr(), 32, ptr::null_mut()) };
        assert!(!h.is_null());
        h
    }

    fn make_standalone_handle(seed_byte: u8) -> Box<LpHandle> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let inner = Inner::new(&[seed_byte; 32]).unwrap();
        Box::new(LpHandle { runtime, inner })
    }

    fn cbor_addrs(addrs: &[Multiaddr]) -> Vec<u8> {
        let arr = ciborium::value::Value::Array(
            addrs
                .iter()
                .map(|m| ciborium::value::Value::Bytes(m.to_vec()))
                .collect(),
        );
        let mut out = Vec::new();
        ciborium::into_writer(&arr, &mut out).unwrap();
        out
    }

    #[test]
    fn loopback_ping_large_frame_and_migration() {
        let alice = make_standalone_handle(0x11);
        let bob = make_standalone_handle(0x22);
        let alice_ptr = Box::into_raw(alice);
        let bob_ptr = Box::into_raw(bob);

        unsafe {
            assert_eq!(lp_listen(alice_ptr), LP_OK);
            assert_eq!(lp_listen(bob_ptr), LP_OK);

            let ping_proto = CString::new("/starling/sync/ping/1").unwrap();
            assert_eq!(lp_register_inbound_handler(bob_ptr, ping_proto.as_ptr()), LP_OK);

            let bob_port = (&*bob_ptr).inner.local_socket_addr().unwrap().port();
            let bob_ma = Multiaddr::from_socket_addr(SocketAddr::new(
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                bob_port,
            ));
            let bob_pid = CString::new((&*bob_ptr).inner.local_peer_id.to_base58()).unwrap();
            let addrs = cbor_addrs(&[bob_ma]);

            let conn_id = lp_dial_direct(
                alice_ptr,
                bob_pid.as_ptr(),
                addrs.as_ptr(),
                addrs.len(),
                5000,
            );
            assert!(conn_id > 0, "dial failed: rc={conn_id}");

            // Open stream & send a >64 KiB payload to verify frame preservation
            // when the reader initially supplies a smaller buffer (Plan 11c TODO).
            let stream_id = lp_open_stream(alice_ptr, conn_id, ping_proto.as_ptr());
            assert!(stream_id > 0, "open_stream failed: rc={stream_id}");

            // Wait for Bob to receive the inbound stream.
            let mut bob_stream_id = None;
            for _ in 0..50 {
                if let Some(&id) = (&*bob_ptr).inner.streams.read().keys().next() {
                    bob_stream_id = Some(id);
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let bob_sid = bob_stream_id.expect("bob should accept inbound stream");

            let big_payload: Vec<u8> = (0..(96 * 1024)).map(|i| (i % 251) as u8).collect();
            assert_eq!(
                lp_stream_write(
                    alice_ptr,
                    stream_id,
                    big_payload.as_ptr(),
                    big_payload.len(),
                    true,
                ),
                LP_OK
            );

            // First read with a 64 KiB buffer MUST return LP_ERR_BUFFER_TOO_SMALL
            // and stash the frame intact for retry.
            let mut small_buf = vec![0u8; 64 * 1024];
            let rc = lp_stream_read(
                bob_ptr,
                bob_sid,
                small_buf.as_mut_ptr(),
                small_buf.len(),
                5000,
            );
            assert_eq!(rc, LP_ERR_BUFFER_TOO_SMALL as isize);

            // Retry with 128 KiB buffer MUST receive byte-identical payload.
            let mut large_buf = vec![0u8; 128 * 1024];
            let n = lp_stream_read(
                bob_ptr,
                bob_sid,
                large_buf.as_mut_ptr(),
                large_buf.len(),
                5000,
            );
            assert_eq!(n as usize, big_payload.len());
            assert_eq!(&large_buf[..n as usize], big_payload.as_slice());

            // Bob writes a response back.
            let pong = b"pong-ok";
            assert_eq!(
                lp_stream_write(bob_ptr, bob_sid, pong.as_ptr(), pong.len(), true),
                LP_OK
            );
            let mut resp_buf = [0u8; 64];
            let rn = lp_stream_read(alice_ptr, stream_id, resp_buf.as_mut_ptr(), resp_buf.len(), 5000);
            assert_eq!(rn as usize, pong.len());
            assert_eq!(&resp_buf[..rn as usize], pong);

            assert_eq!(lp_stream_close(alice_ptr, stream_id), LP_OK);
            assert_eq!(lp_stream_close(bob_ptr, bob_sid), LP_OK);

            // Verify QUIC connection migration: rebind Alice's UDP socket to a
            // new ephemeral port and open another stream on the SAME conn_id!
            let old_alice_port = (&*alice_ptr).inner.listen_port.load(Ordering::Acquire);
            assert_eq!(lp_rebind_network(alice_ptr), LP_OK);
            let new_alice_port = (&*alice_ptr).inner.listen_port.load(Ordering::Acquire);
            assert_ne!(old_alice_port, new_alice_port, "rebind should allocate a new port");

            let stream_after_mig = lp_open_stream(alice_ptr, conn_id, ping_proto.as_ptr());
            assert!(
                stream_after_mig > 0,
                "existing QUIC connection should survive socket rebind migration"
            );
            let msg = b"after-migration";
            assert_eq!(
                lp_stream_write(alice_ptr, stream_after_mig, msg.as_ptr(), msg.len(), true),
                LP_OK
            );

            // Find Bob's new stream and confirm payload arrived over migrated path.
            let mut migrated_bob_sid = None;
            for _ in 0..50 {
                if let Some(&id) = (&*bob_ptr).inner.streams.read().keys().next() {
                    migrated_bob_sid = Some(id);
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let migrated_bob_sid = migrated_bob_sid.expect("bob should accept post-migration stream");
            let mut mig_buf = [0u8; 64];
            let mn = lp_stream_read(bob_ptr, migrated_bob_sid, mig_buf.as_mut_ptr(), mig_buf.len(), 5000);
            assert_eq!(mn as usize, msg.len());
            assert_eq!(&mig_buf[..mn as usize], msg);

            // Unsupported protocol check (maps to FetchByIdsUnsupportedException in Dart).
            let unknown_proto = CString::new("/starling/sync/unknown/1").unwrap();
            let err_rc = lp_open_stream(alice_ptr, conn_id, unknown_proto.as_ptr());
            assert_eq!(err_rc, LP_ERR_PROTOCOL as i64);
            let err_ptr = lp_last_error();
            assert!(!err_ptr.is_null());
            let err_msg = CStr::from_ptr(err_ptr).to_str().unwrap().to_string();
            lp_string_free(err_ptr);
            assert!(
                err_msg.contains("does not support"),
                "unexpected error message: {err_msg}"
            );

            assert_eq!(lp_shutdown(alice_ptr), LP_OK);
            assert_eq!(lp_shutdown(bob_ptr), LP_OK);
        }
    }

    #[test]
    fn wrong_peer_id_rejected_by_ed25519_verifier() {
        let alice = make_standalone_handle(0x31);
        let bob = make_standalone_handle(0x32);
        let charlie_pid = peer_id::PeerId::from_ed25519_public(
            ed25519_dalek::SigningKey::from_bytes(&[0x33; 32])
                .verifying_key()
                .to_bytes(),
        );
        let alice_ptr = Box::into_raw(alice);
        let bob_ptr = Box::into_raw(bob);

        unsafe {
            assert_eq!(lp_listen(alice_ptr), LP_OK);
            assert_eq!(lp_listen(bob_ptr), LP_OK);

            let bob_port = (&*bob_ptr).inner.local_socket_addr().unwrap().port();
            let bob_ma = Multiaddr::from_socket_addr(SocketAddr::new(
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                bob_port,
            ));
            let wrong_pid = CString::new(charlie_pid.to_base58()).unwrap();
            let addrs = cbor_addrs(&[bob_ma]);

            let rc = lp_dial_direct(
                alice_ptr,
                wrong_pid.as_ptr(),
                addrs.as_ptr(),
                addrs.len(),
                3000,
            );
            assert!(rc < 0, "dial with mismatched Ed25519 PeerId must fail");

            assert_eq!(lp_shutdown(alice_ptr), LP_OK);
            assert_eq!(lp_shutdown(bob_ptr), LP_OK);
        }
    }

    #[tokio::test]
    async fn oversized_frame_rejected_before_allocation() {
        // 16 MiB + 1 byte header (would OOM / overflow on 32-bit if unbounded).
        let oversized_len = (inner::MAX_FRAME_BYTES as u32) + 1;
        let header = oversized_len.to_be_bytes();
        let mut cursor = std::io::Cursor::new(header);
        let err = inner::read_one_frame(&mut cursor).await.unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);

        // u32::MAX (4 GiB) header also rejected cleanly.
        let max_header = u32::MAX.to_be_bytes();
        let mut cursor2 = std::io::Cursor::new(max_header);
        let err2 = inner::read_one_frame(&mut cursor2).await.unwrap_err();
        assert_eq!(err2.kind(), std::io::ErrorKind::InvalidData);
    }

    #[test]
    fn ffi_null_zero_len_and_reinit_safety() {
        unsafe {
            // Re-init tears down prior HANDLE_SLOT cleanly without leaking.
            let h1 = make_handle(0x51);
            assert_eq!(lp_listen(h1), LP_OK);
            let h2 = make_handle(0x52);
            assert_eq!(lp_listen(h2), LP_OK);

            // Null out_buf with non-zero len must return LP_ERR_NULL.
            assert_eq!(
                lp_stream_read(h2, 999, ptr::null_mut(), 64, 100),
                LP_ERR_NULL as isize
            );
            assert_eq!(
                lp_observed_addrs(h2, ptr::null_mut(), 64),
                LP_ERR_NULL as isize
            );

            // Zero-length write with null pointer must NOT trigger UB (returns
            // LP_ERR_STREAM_CLOSED because stream 999 doesn't exist, not crash).
            assert_eq!(
                lp_stream_write(h2, 999, ptr::null(), 0, false),
                LP_ERR_STREAM_CLOSED
            );

            // Null handle guards.
            assert_eq!(lp_listen(ptr::null_mut()), LP_ERR_NULL);
            assert_eq!(lp_rebind_network(ptr::null_mut()), LP_ERR_NULL);
            assert!(lp_local_peer_id(ptr::null_mut()).is_null());
            lp_string_free(ptr::null_mut());

            assert_eq!(lp_shutdown(h2), LP_OK);
        }
    }

    /// Wave 3 (#10) end-to-end integration test:
    /// 1. Starts a real `starling-relay-quic` MASQUE `CONNECT-UDP` server.
    /// 2. Phone B binds a wildcard relay port via `lp_bind_masque_relay`
    ///    (simulating being behind symmetric IPv4-only NAT B).
    /// 3. Phone A connects to Phone B via `lp_dial_masque` targeting Phone B's
    ///    relay-allocated port (simulating symmetric NAT A), completes a full
    ///    end-to-end Ed25519 mutual-TLS QUIC handshake, and exchanges CBOR
    ///    frames over `/starling/sync/ping/1` in sub-second latency.
    /// 4. Then a direct P2P path becomes available: Phone A calls
    ///    `lp_dial_direct` and seamlessly migrates/upgrades the same `conn_id`
    ///    off the MASQUE relay onto direct P2P!
    #[test]
    fn masque_dual_nat_fallback_and_direct_p2p_migration() {
        use starling_relay_quic::{QuicRelayCfg, QuicRelayServer};

        let relay_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap();
        let owner_pk = [0x77u8; 32];
        let raw_token = [0x55u8; 32];
        let token_hex = hex::encode(raw_token);
        let relay = relay_rt.block_on(async {
            let h = QuicRelayServer::start(
                QuicRelayCfg {
                    bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
                    advertised_ip: Some(IpAddr::V4(Ipv4Addr::LOCALHOST)),
                    max_sessions: 16,
                    max_sessions_per_owner: 8,
                    max_bytes_per_sec: 10 * 1024 * 1024,
                    idle_timeout: Duration::from_secs(30),
                    allow_private_targets: true,
                },
                None,
            )
            .await
            .unwrap();
            let mut hasher = blake2::Blake2b::<blake2::digest::consts::U32>::default();
            use blake2::Digest;
            hasher.update(raw_token);
            let hash: [u8; 32] = hasher.finalize().into();
            h.register_token_hash(owner_pk, hash).await;
            h
        });

        let alice = make_standalone_handle(0x61);
        let bob = make_standalone_handle(0x62);
        let alice_ptr = Box::into_raw(alice);
        let bob_ptr = Box::into_raw(bob);

        unsafe {
            assert_eq!(lp_listen(alice_ptr), LP_OK);
            assert_eq!(lp_listen(bob_ptr), LP_OK);
            let ping_proto = CString::new("/starling/sync/ping/1").unwrap();
            assert_eq!(lp_register_inbound_handler(bob_ptr, ping_proto.as_ptr()), LP_OK);

            let relay_addr_c = CString::new(relay.local_addr().to_string()).unwrap();
            let fp_c = CString::new(relay.cert_fingerprint_b64url()).unwrap();
            let token_c = CString::new(token_hex).unwrap();

            // Bob allocates a wildcard UDP endpoint on the MASQUE relay.
            let mut pub_buf = [0u8; 128];
            let n = lp_bind_masque_relay(
                bob_ptr,
                relay_addr_c.as_ptr(),
                fp_c.as_ptr(),
                token_c.as_ptr(),
                pub_buf.as_mut_ptr(),
                pub_buf.len(),
            );
            assert!(n > 0, "lp_bind_masque_relay failed: rc={n}");
            let bob_masque_addr = std::str::from_utf8(&pub_buf[..n as usize]).unwrap().to_string();
            let bob_masque_c = CString::new(bob_masque_addr).unwrap();
            let bob_pid = CString::new((&*bob_ptr).inner.local_peer_id.to_base58()).unwrap();

            // Alice dials Bob through the blind MASQUE relay (dual symmetric NAT).
            let started = std::time::Instant::now();
            let conn_id = lp_dial_masque(
                alice_ptr,
                bob_pid.as_ptr(),
                relay_addr_c.as_ptr(),
                fp_c.as_ptr(),
                token_c.as_ptr(),
                bob_masque_c.as_ptr(),
                5000,
            );
            assert!(conn_id > 0, "lp_dial_masque failed: rc={conn_id}");
            assert!((&*alice_ptr).inner.conns.read().get(&conn_id).unwrap().relayed);

            let s1 = lp_open_stream(alice_ptr, conn_id, ping_proto.as_ptr());
            assert!(s1 > 0, "open_stream over masque failed: rc={s1}");
            let payload = b"hello-over-masque";
            assert_eq!(lp_stream_write(alice_ptr, s1, payload.as_ptr(), payload.len(), true), LP_OK);

            let mut bob_sid = None;
            for _ in 0..50 {
                if let Some(&id) = (&*bob_ptr).inner.streams.read().keys().next() {
                    bob_sid = Some(id);
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let bob_sid = bob_sid.expect("bob should receive stream over masque");
            let mut rbuf = [0u8; 64];
            let rn = lp_stream_read(bob_ptr, bob_sid, rbuf.as_mut_ptr(), rbuf.len(), 5000);
            assert_eq!(rn as usize, payload.len());
            assert_eq!(&rbuf[..rn as usize], payload);
            assert!(started.elapsed() < Duration::from_secs(1), "MASQUE sync should be sub-second");
            assert_eq!(lp_stream_close(alice_ptr, s1), LP_OK);
            assert_eq!(lp_stream_close(bob_ptr, bob_sid), LP_OK);

            // Now a direct path validates: Alice dials Bob directly and upgrades
            // the SAME `conn_id` off the MASQUE relay onto direct P2P!
            let bob_port = (&*bob_ptr).inner.local_socket_addr().unwrap().port();
            let bob_direct_ma = Multiaddr::from_socket_addr(SocketAddr::new(
                IpAddr::V4(Ipv4Addr::LOCALHOST),
                bob_port,
            ));
            let direct_addrs = cbor_addrs(&[bob_direct_ma]);
            let migrated_id = lp_dial_direct(
                alice_ptr,
                bob_pid.as_ptr(),
                direct_addrs.as_ptr(),
                direct_addrs.len(),
                5000,
            );
            assert_eq!(migrated_id, conn_id, "direct upgrade should preserve conn_id");
            assert!(
                !(&*alice_ptr).inner.conns.read().get(&conn_id).unwrap().relayed,
                "connection must now be direct P2P, not relayed"
            );

            // Verify traffic flows over the direct P2P path even AFTER the
            // MASQUE relay shuts down!
            relay.shutdown();
            let s2 = lp_open_stream(alice_ptr, conn_id, ping_proto.as_ptr());
            assert!(s2 > 0, "post-migration direct stream must work with relay shut down");
            let msg2 = b"direct-after-relay-shutdown";
            assert_eq!(lp_stream_write(alice_ptr, s2, msg2.as_ptr(), msg2.len(), true), LP_OK);

            let mut bob_sid2 = None;
            for _ in 0..50 {
                if let Some(&id) = (&*bob_ptr).inner.streams.read().keys().next() {
                    bob_sid2 = Some(id);
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            let bob_sid2 = bob_sid2.expect("bob should receive post-migration direct stream");
            let mut rbuf2 = [0u8; 64];
            let rn2 = lp_stream_read(bob_ptr, bob_sid2, rbuf2.as_mut_ptr(), rbuf2.len(), 5000);
            assert_eq!(rn2 as usize, msg2.len());
            assert_eq!(&rbuf2[..rn2 as usize], msg2);

            assert_eq!(lp_shutdown(alice_ptr), LP_OK);
            assert_eq!(lp_shutdown(bob_ptr), LP_OK);
        }
        relay_rt.shutdown_timeout(Duration::from_secs(2));
    }
}
