//! Raw-quinn P2P transport core for [`super::LpHandle`].
//!
//! Wave 2 (#7): replaces `rust-libp2p` + `libp2p-stream` with raw `quinn` over
//! a directly-owned dual-stack UDP socket, mutual Ed25519 TLS 1.3 peer
//! authentication, length-delimited CBOR stream multiplexing over
//! `/starling/sync/*/1` protocols, and native QUIC connection migration via
//! `quinn::Endpoint::rebind`.
//!
//! Lifetime invariant (#25 / #7): `Inner` NEVER owns a `tokio::runtime::Runtime`
//! — the runtime lives on `LpHandle` in `mod.rs`, and background tasks hold
//! `Weak<Inner>` + `shutdown_rx` so `lp_shutdown` never leaks OS threads.

use std::collections::{HashMap, HashSet};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6};
use std::str::FromStr;
use std::sync::atomic::{AtomicI64, AtomicU16, Ordering};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use ciborium::value::Value as CborValue;
use parking_lot::RwLock;
use socket2::{Domain, Protocol as SockProtocol, Socket, Type};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot, watch, Mutex};
use tokio::task::JoinSet;

use super::interfaces;
use super::multiaddr::Multiaddr;
use super::peer_id::PeerId;
use super::tls::{peer_id_from_connection, IdentityTls};

/// Maximum incoming application frame size (16 MiB). Checked BEFORE adding
/// header bytes or allocating (invariant from #25 / #7).
pub const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;

/// Maximum length of a stream protocol identifier (e.g. `/starling/sync/manifest/1`).
const MAX_PROTOCOL_LEN: usize = 256;

/// Handshake timeout for reading the initial protocol header on an inbound stream.
const STREAM_HEADER_TIMEOUT: Duration = Duration::from_secs(5);

/// Single-byte protocol negotiation acknowledgments on each QUIC bi-stream.
const PROTO_ACK_OK: u8 = 0x01;
const PROTO_ACK_UNSUPPORTED: u8 = 0x00;

/// One frame received from a stream, or terminator on close/error.
pub enum ReadEvent {
    Frame(Vec<u8>),
    Closed,
    Error(String),
}

pub enum WriteCmd {
    Frame {
        data: Vec<u8>,
        finish: bool,
        reply: oneshot::Sender<Result<(), String>>,
    },
    Close(oneshot::Sender<Result<(), String>>),
}

pub struct StreamHandle {
    #[allow(dead_code)]
    pub remote_peer: PeerId,
    #[allow(dead_code)]
    pub protocol: String,
    pub write_tx: mpsc::UnboundedSender<WriteCmd>,
    pub read_rx: Mutex<mpsc::UnboundedReceiver<ReadEvent>>,
    /// Preserves a frame that did not fit in the caller's read buffer so a
    /// doubling-buffer retry on the Dart side gets the exact same frame back.
    pub pending_frame: parking_lot::Mutex<Option<Vec<u8>>>,
    pub closed: parking_lot::Mutex<bool>,
}

pub struct ConnRecord {
    pub peer: PeerId,
    pub conn: quinn::Connection,
    /// True when this connection currently traverses a blind MASQUE relay
    /// rather than a direct P2P path. Calling `dial_direct` for `peer` later
    /// will probe direct candidates and atomically migrate off the relay.
    pub relayed: bool,
    /// Optional shutdown trigger for the MASQUE bridge task if `relayed == true`.
    pub relay_stop: Option<watch::Sender<bool>>,
}

pub struct Inner {
    pub tls: IdentityTls,
    pub local_peer_id: PeerId,
    pub event_port: AtomicI64,
    pub endpoint: RwLock<Option<quinn::Endpoint>>,
    /// True when the bound UDP socket is dual-stack IPv6 (`[::]:port`) so IPv4
    /// dial targets must be mapped to `::ffff:a.b.c.d`.
    pub socket_is_v6: parking_lot::RwLock<bool>,
    /// Bound UDP port of the shared QUIC socket (`0` until `start_listen`).
    pub listen_port: AtomicU16,
    pub conns: RwLock<HashMap<i64, ConnRecord>>,
    pub conn_counter: AtomicI64,
    pub streams: RwLock<HashMap<i64, Arc<StreamHandle>>>,
    pub stream_counter: AtomicI64,
    pub inbound_handlers: RwLock<HashSet<String>>,
    pub observed_addrs: RwLock<HashSet<Multiaddr>>,
    pub listening: parking_lot::Mutex<bool>,
    pub shutdown_tx: watch::Sender<bool>,
}

impl Inner {
    pub fn new(seed: &[u8; 32]) -> Result<Arc<Self>> {
        let tls = IdentityTls::from_seed(seed)?;
        let local_peer_id = tls.local_peer_id;
        let (shutdown_tx, _) = watch::channel(false);

        Ok(Arc::new(Self {
            tls,
            local_peer_id,
            event_port: AtomicI64::new(0),
            endpoint: RwLock::new(None),
            socket_is_v6: parking_lot::RwLock::new(false),
            listen_port: AtomicU16::new(0),
            conns: RwLock::new(HashMap::new()),
            conn_counter: AtomicI64::new(0),
            streams: RwLock::new(HashMap::new()),
            stream_counter: AtomicI64::new(0),
            inbound_handlers: RwLock::new(HashSet::new()),
            observed_addrs: RwLock::new(HashSet::new()),
            listening: parking_lot::Mutex::new(false),
            shutdown_tx,
        }))
    }

    /// Bind the shared dual-stack UDP socket, construct the `quinn::Endpoint`,
    /// and spawn the inbound connection accept loop + IPv6 interface watcher.
    /// Must be called within a Tokio runtime context. Idempotent.
    pub fn start_listen(self: &Arc<Self>, rt_handle: &tokio::runtime::Handle) -> Result<()> {
        let mut lst = self.listening.lock();
        if *lst {
            return Ok(());
        }

        let (udp_socket, is_v6) = bind_shared_udp_socket()?;
        let local_addr = udp_socket
            .local_addr()
            .map_err(|e| anyhow!("local_addr: {e}"))?;
        let port = local_addr.port();

        let server_config = self.tls.build_server_config()?;
        let _enter = rt_handle.enter();
        let endpoint = quinn::Endpoint::new(
            quinn::EndpointConfig::default(),
            Some(server_config),
            udp_socket,
            Arc::new(quinn::TokioRuntime),
        )
        .map_err(|e| anyhow!("quinn Endpoint::new: {e}"))?;

        *self.socket_is_v6.write() = is_v6;
        self.listen_port.store(port, Ordering::Release);
        *self.endpoint.write() = Some(endpoint.clone());
        *lst = true;
        drop(lst);

        // Spawn inbound QUIC connection accept loop.
        let weak_self = Arc::downgrade(self);
        let mut shutdown_rx = self.shutdown_tx.subscribe();
        rt_handle.spawn(async move {
            loop {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    incoming = endpoint.accept() => {
                        let Some(incoming) = incoming else { break };
                        let Some(inner) = weak_self.upgrade() else { break };
                        tokio::spawn(async move {
                            handle_incoming_connection(inner, incoming).await;
                        });
                    }
                }
            }
        });

        // Spawn IPv6 interface enumerator + network-change migration watcher.
        interfaces::spawn_v6_enumerator(Arc::downgrade(self), self.shutdown_tx.subscribe());

        Ok(())
    }

    /// Rebind the QUIC endpoint onto a freshly-bound UDP socket to trigger
    /// native QUIC connection migration across network changes (Wi-Fi ↔ 5G).
    /// Must be called within a Tokio runtime context. Returns the newly bound
    /// UDP port.
    pub fn rebind_socket(&self) -> Result<u16> {
        let endpoint = self
            .endpoint
            .read()
            .clone()
            .ok_or_else(|| anyhow!("endpoint not listening"))?;
        let (new_sock, is_v6) = bind_shared_udp_socket()?;
        let new_port = new_sock
            .local_addr()
            .map_err(|e| anyhow!("new local_addr: {e}"))?
            .port();
        endpoint
            .rebind(new_sock)
            .map_err(|e| anyhow!("quinn endpoint rebind: {e}"))?;
        *self.socket_is_v6.write() = is_v6;
        let old_port = self.listen_port.swap(new_port, Ordering::AcqRel);

        // Refresh cached observed multiaddrs that carried the old port.
        if old_port != 0 && old_port != new_port {
            let mut addrs = self.observed_addrs.write();
            let updated: Vec<Multiaddr> = addrs
                .iter()
                .map(|m| {
                    let sa = m.socket_addr();
                    if sa.port() == old_port {
                        Multiaddr::from_socket_addr(SocketAddr::new(sa.ip(), new_port))
                    } else {
                        m.clone()
                    }
                })
                .collect();
            addrs.clear();
            for ma in updated {
                if ma.is_routable() {
                    addrs.insert(ma);
                }
            }
        }
        Ok(new_port)
    }

    /// Insert `addr` into `observed_addrs` iff it is routable. Emits
    /// `observed_addr_changed` to Dart when newly inserted.
    pub fn insert_observed_if_routable(&self, addr: Multiaddr) -> bool {
        if !addr.is_routable() {
            return false;
        }
        let inserted = self.observed_addrs.write().insert(addr.clone());
        if inserted {
            post_event(self, cbor_observed_addr_changed(&addr));
        }
        true
    }

    /// Register a direct peer connection, spawn its inbound-stream acceptor and
    /// close-watcher, and post `peer_connected` to Dart.
    pub fn register_connection(self: &Arc<Self>, peer: PeerId, conn: quinn::Connection) -> i64 {
        self.register_connection_with_relay(peer, conn, None)
    }

    /// Register a peer connection (direct when `relay_stop.is_none()`, or
    /// MASQUE-relayed when `relay_stop.is_some()`). When a direct connection
    /// replaces an existing relayed connection for the same peer, upgrades
    /// the peer's existing `conn_id` in place so callers migrate to direct P2P
    /// without dropping reachability!
    pub fn register_connection_with_relay(
        self: &Arc<Self>,
        peer: PeerId,
        conn: quinn::Connection,
        relay_stop: Option<watch::Sender<bool>>,
    ) -> i64 {
        let relayed = relay_stop.is_some();
        let (conn_id, replaced_relay) = {
            let mut conns = self.conns.write();
            if !relayed {
                // If upgrading a relayed connection to direct P2P, keep the
                // same `conn_id` so in-flight Dart holders immediately open
                // subsequent streams over the direct QUIC path!
                if let Some((&existing_id, rec)) = conns
                    .iter_mut()
                    .find(|(_, r)| r.peer == peer && r.relayed)
                {
                    let old_stop = rec.relay_stop.take();
                    rec.conn = conn.clone();
                    rec.relayed = false;
                    (existing_id, old_stop)
                } else {
                    let id = self.conn_counter.fetch_add(1, Ordering::SeqCst) + 1;
                    conns.insert(
                        id,
                        ConnRecord {
                            peer,
                            conn: conn.clone(),
                            relayed: false,
                            relay_stop: None,
                        },
                    );
                    (id, None)
                }
            } else {
                let id = self.conn_counter.fetch_add(1, Ordering::SeqCst) + 1;
                conns.insert(
                    id,
                    ConnRecord {
                        peer,
                        conn: conn.clone(),
                        relayed: true,
                        relay_stop,
                    },
                );
                (id, None)
            }
        };

        if let Some(old_stop) = replaced_relay {
            // Gracefully retire the old MASQUE relay tunnel after migrating.
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(250)).await;
                let _ = old_stop.send(true);
            });
        }

        post_event(self, cbor_peer_connected(&peer));

        // Spawn inbound bidirectional stream acceptor for this connection.
        let weak = Arc::downgrade(self);
        let mut shutdown_rx = self.shutdown_tx.subscribe();
        let conn_for_accept = conn.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    accepted = conn_for_accept.accept_bi() => {
                        match accepted {
                            Ok((send, recv)) => {
                                let Some(inner) = weak.upgrade() else { break };
                                tokio::spawn(async move {
                                    handle_inbound_stream(inner, peer, send, recv).await;
                                });
                            }
                            Err(_) => break,
                        }
                    }
                }
            }
        });

        // Watch connection close so we prune `conns` and notify Dart (only if
        // this exact connection is still the active one for `conn_id`).
        let weak_close = Arc::downgrade(self);
        let watched_stable_id = conn.stable_id();
        tokio::spawn(async move {
            let _ = conn.closed().await;
            if let Some(inner) = weak_close.upgrade() {
                let removed = {
                    let mut conns = inner.conns.write();
                    if conns
                        .get(&conn_id)
                        .is_some_and(|r| r.conn.stable_id() == watched_stable_id)
                    {
                        conns.remove(&conn_id);
                        true
                    } else {
                        false
                    }
                };
                if removed {
                    let still_connected = inner
                        .conns
                        .read()
                        .values()
                        .any(|r| r.peer == peer && r.conn.close_reason().is_none());
                    if !still_connected {
                        post_event(&inner, cbor_peer_disconnected(&peer));
                    }
                }
            }
        });

        conn_id
    }

    pub fn allocate_stream_id(&self, handle: Arc<StreamHandle>) -> i64 {
        let id = self.stream_counter.fetch_add(1, Ordering::SeqCst) + 1;
        self.streams.write().insert(id, handle);
        id
    }

    pub fn drop_stream(&self, stream_id: i64) {
        self.streams.write().remove(&stream_id);
    }

    /// Dial `peer` across candidate `addrs` using the shared QUIC endpoint.
    /// Races candidate addresses in parallel (IPv6 prioritized) and returns
    /// the first authenticated connection's `conn_id`.
    pub async fn dial_direct(
        self: &Arc<Self>,
        peer: PeerId,
        addrs: Vec<Multiaddr>,
        timeout: Duration,
    ) -> Result<i64, String> {
        // Reuse existing live DIRECT connection to this peer if one is open.
        // If only a MASQUE-relayed connection exists, proceed to dial direct
        // candidates so we can migrate off the relay onto direct P2P!
        if let Some(existing) = self.conns.read().iter().find_map(|(id, rec)| {
            (rec.peer == peer && !rec.relayed && rec.conn.close_reason().is_none()).then_some(*id)
        }) {
            return Ok(existing);
        }

        if addrs.is_empty() {
            return Err("no candidate addresses to dial".into());
        }

        let endpoint = self
            .endpoint
            .read()
            .clone()
            .ok_or_else(|| "endpoint not listening — call lp_listen first".to_string())?;
        let client_config = self
            .tls
            .build_client_config(peer)
            .map_err(|e| format!("client tls config: {e:#}"))?;
        let is_v6 = *self.socket_is_v6.read();

        // Order IPv6 candidates ahead of IPv4 (happy eyeballs / cellular v6 priority).
        let mut targets: Vec<SocketAddr> = addrs
            .into_iter()
            .map(|m| normalize_target_addr(m.socket_addr(), is_v6))
            .collect();
        targets.sort_by_key(|sa| match sa {
            SocketAddr::V6(v6) if v6.ip().to_ipv4_mapped().is_none() => 0u8,
            _ => 1u8,
        });
        targets.dedup();

        let dial_fut = async {
            let mut set = JoinSet::new();
            for (idx, target) in targets.into_iter().enumerate() {
                let ep = endpoint.clone();
                let cfg = client_config.clone();
                set.spawn(async move {
                    // Slight stagger for secondary candidates (50ms) so IPv6
                    // wins without wasting handshakes when reachable.
                    if idx > 0 {
                        tokio::time::sleep(Duration::from_millis(50 * (idx as u64).min(4))).await;
                    }
                    let connecting = ep
                        .connect_with(cfg, target, "starling.peer")
                        .map_err(|e| format!("connect {target}: {e}"))?;
                    connecting
                        .await
                        .map_err(|e| format!("handshake {target}: {e}"))
                });
            }

            let mut last_err = "dial failed".to_string();
            while let Some(res) = set.join_next().await {
                match res {
                    Ok(Ok(conn)) => {
                        set.abort_all();
                        return Ok(conn);
                    }
                    Ok(Err(e)) => last_err = e,
                    Err(e) => last_err = format!("dial task panicked: {e}"),
                }
            }
            Err(last_err)
        };

        let conn = match tokio::time::timeout(timeout, dial_fut).await {
            Ok(Ok(conn)) => conn,
            Ok(Err(e)) => return Err(e),
            Err(_) => return Err("dial timed out".into()),
        };

        // Verify peer identity matches expected peer (defense-in-depth beyond verifier).
        if let Some(actual_peer) = peer_id_from_connection(&conn) {
            if actual_peer != peer {
                conn.close(1u32.into(), b"peer identity mismatch");
                return Err("peer identity mismatch".into());
            }
        }

        Ok(self.register_connection(peer, conn))
    }

    /// Open a bidirectional QUIC stream on `conn_id`, negotiate `protocol_str`,
    /// and spawn reader/writer IO tasks.
    pub async fn open_outbound_stream(
        self: &Arc<Self>,
        conn_id: i64,
        protocol_str: String,
    ) -> Result<i64, String> {
        if protocol_str.is_empty() || protocol_str.len() > MAX_PROTOCOL_LEN {
            return Err("invalid protocol length".into());
        }
        let (peer, conn) = {
            let conns = self.conns.read();
            let rec = conns
                .get(&conn_id)
                .ok_or_else(|| format!("unknown conn_id {conn_id}"))?;
            (rec.peer, rec.conn.clone())
        };

        let (mut send, mut recv) = conn
            .open_bi()
            .await
            .map_err(|e| format!("open_bi: {e}"))?;

        // Write protocol negotiation header: u16_be(len) || protocol_utf8.
        let proto_bytes = protocol_str.as_bytes();
        let len_bytes = (proto_bytes.len() as u16).to_be_bytes();
        send.write_all(&len_bytes)
            .await
            .map_err(|e| format!("write protocol len: {e}"))?;
        send.write_all(proto_bytes)
            .await
            .map_err(|e| format!("write protocol name: {e}"))?;

        // Await single-byte protocol ACK from responder.
        let mut ack = [0u8; 1];
        tokio::time::timeout(STREAM_HEADER_TIMEOUT, recv.read_exact(&mut ack))
            .await
            .map_err(|_| "protocol negotiation timed out".to_string())?
            .map_err(|e| format!("protocol negotiation failed: {e}"))?;

        if ack[0] != PROTO_ACK_OK {
            let _ = send.finish();
            return Err(format!("remote peer does not support {protocol_str}"));
        }

        let handle = spawn_stream_io(peer, protocol_str, send, recv);
        Ok(self.allocate_stream_id(handle))
    }

    /// Signal all background tasks to exit and close the QUIC endpoint.
    pub fn shutdown(&self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(ep) = self.endpoint.write().take() {
            ep.close(0u32.into(), b"shutdown");
        }
        self.conns.write().clear();
        self.streams.write().clear();
        self.listen_port.store(0, Ordering::Release);
        *self.listening.lock() = false;
    }

    /// Local bound socket address (used in Rust loopback tests).
    #[cfg(test)]
    pub fn local_socket_addr(&self) -> Option<SocketAddr> {
        self.endpoint.read().as_ref()?.local_addr().ok()
    }
}

/// Bind a dual-stack IPv6 UDP socket (`IPV6_V6ONLY = false`) so one shared
/// socket carries both IPv6 and IPv4 traffic. Falls back to IPv4 `0.0.0.0:0`
/// if IPv6 is disabled in the kernel.
pub fn bind_shared_udp_socket() -> Result<(std::net::UdpSocket, bool)> {
    if let Ok(sock) = Socket::new(Domain::IPV6, Type::DGRAM, Some(SockProtocol::UDP)) {
        let _ = sock.set_only_v6(false);
        let addr = SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0);
        if sock.bind(&addr.into()).is_ok() {
            let std_sock: std::net::UdpSocket = sock.into();
            std_sock
                .set_nonblocking(true)
                .map_err(|e| anyhow!("set_nonblocking v6: {e}"))?;
            return Ok((std_sock, true));
        }
    }

    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(SockProtocol::UDP))
        .map_err(|e| anyhow!("create v4 udp socket: {e}"))?;
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0);
    sock.bind(&addr.into())
        .map_err(|e| anyhow!("bind v4 udp socket: {e}"))?;
    let std_sock: std::net::UdpSocket = sock.into();
    std_sock
        .set_nonblocking(true)
        .map_err(|e| anyhow!("set_nonblocking v4: {e}"))?;
    Ok((std_sock, false))
}

/// When our local QUIC endpoint is bound to `[::]` (dual-stack IPv6), convert
/// IPv4 dial targets into IPv4-mapped IPv6 (`::ffff:a.b.c.d`) so `quinn` sends
/// them over the shared socket cleanly on macOS, iOS, Linux, and Android.
pub(crate) fn normalize_target_addr(target: SocketAddr, local_is_v6: bool) -> SocketAddr {
    match (target, local_is_v6) {
        (SocketAddr::V4(v4), true) => {
            SocketAddr::V6(SocketAddrV6::new(v4.ip().to_ipv6_mapped(), v4.port(), 0, 0))
        }
        (other, _) => other,
    }
}

async fn handle_incoming_connection(inner: Arc<Inner>, incoming: quinn::Incoming) {
    let conn = match incoming.await {
        Ok(c) => c,
        Err(e) => {
            log::debug!("p2p: incoming QUIC handshake failed: {e}");
            return;
        }
    };
    let Some(peer) = peer_id_from_connection(&conn) else {
        log::warn!("p2p: incoming QUIC connection missing Ed25519 peer identity — closing");
        conn.close(1u32.into(), b"missing identity");
        return;
    };
    let _ = inner.register_connection(peer, conn);
}

async fn handle_inbound_stream(
    inner: Arc<Inner>,
    peer: PeerId,
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
) {
    let mut len_buf = [0u8; 2];
    if tokio::time::timeout(STREAM_HEADER_TIMEOUT, recv.read_exact(&mut len_buf))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        return;
    }
    let proto_len = u16::from_be_bytes(len_buf) as usize;
    if proto_len == 0 || proto_len > MAX_PROTOCOL_LEN {
        let _ = send.write_all(&[PROTO_ACK_UNSUPPORTED]).await;
        let _ = send.finish();
        return;
    }
    let mut proto_buf = vec![0u8; proto_len];
    if tokio::time::timeout(STREAM_HEADER_TIMEOUT, recv.read_exact(&mut proto_buf))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        return;
    }
    let Ok(protocol) = String::from_utf8(proto_buf) else {
        let _ = send.write_all(&[PROTO_ACK_UNSUPPORTED]).await;
        let _ = send.finish();
        return;
    };

    let registered = inner.inbound_handlers.read().contains(&protocol);
    if !registered {
        let _ = send.write_all(&[PROTO_ACK_UNSUPPORTED]).await;
        let _ = send.finish();
        return;
    }

    if send.write_all(&[PROTO_ACK_OK]).await.is_err() {
        return;
    }

    let handle = spawn_stream_io(peer, protocol.clone(), send, recv);
    let stream_id = inner.allocate_stream_id(handle);
    post_event(&inner, cbor_inbound_stream(&peer, &protocol, stream_id));
}

fn spawn_stream_io(
    peer: PeerId,
    protocol: String,
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
) -> Arc<StreamHandle> {
    let (write_tx, mut write_rx) = mpsc::unbounded_channel::<WriteCmd>();
    let (read_tx, read_rx) = mpsc::unbounded_channel::<ReadEvent>();

    let handle = Arc::new(StreamHandle {
        remote_peer: peer,
        protocol,
        write_tx,
        read_rx: Mutex::new(read_rx),
        pending_frame: parking_lot::Mutex::new(None),
        closed: parking_lot::Mutex::new(false),
    });

    // Reader task: decode length-delimited frames bounded by MAX_FRAME_BYTES.
    tokio::spawn(async move {
        loop {
            match read_one_frame(&mut recv).await {
                Ok(frame) => {
                    if read_tx.send(ReadEvent::Frame(frame)).is_err() {
                        break;
                    }
                }
                Err(e) if matches!(e.kind(), io::ErrorKind::UnexpectedEof) => {
                    let _ = read_tx.send(ReadEvent::Closed);
                    break;
                }
                Err(e) => {
                    let _ = read_tx.send(ReadEvent::Error(e.to_string()));
                    break;
                }
            }
        }
    });

    // Writer task: serialize frames and handle half-close/full-close.
    let handle_for_closed = Arc::clone(&handle);
    tokio::spawn(async move {
        while let Some(cmd) = write_rx.recv().await {
            match cmd {
                WriteCmd::Frame {
                    data,
                    finish,
                    reply,
                } => {
                    let result = write_one_frame(&mut send, &data).await;
                    if let Err(e) = result {
                        let _ = reply.send(Err(e.to_string()));
                        break;
                    }
                    if finish {
                        let _ = send.finish();
                        *handle_for_closed.closed.lock() = true;
                    }
                    let _ = reply.send(Ok(()));
                }
                WriteCmd::Close(reply) => {
                    let _ = send.finish();
                    *handle_for_closed.closed.lock() = true;
                    let _ = reply.send(Ok(()));
                    break;
                }
            }
        }
    });

    handle
}

/// Read one length-delimited frame (`u32_be(len) || payload`).
///
/// Enforces [`MAX_FRAME_BYTES`] (16 MiB) BEFORE allocating or computing
/// `4 + len` to prevent 4 GiB OOM on 64-bit and arithmetic overflow panics on
/// 32-bit targets (#25 / #7).
pub(crate) async fn read_one_frame<R>(reader: &mut R) -> io::Result<Vec<u8>>
where
    R: tokio::io::AsyncRead + Unpin,
{
    let mut header = [0u8; 4];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof"));
        }
        Err(e) => return Err(e),
    }

    let len_u32 = u32::from_be_bytes(header);
    if (len_u32 as usize) > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("incoming frame length {len_u32} exceeds {MAX_FRAME_BYTES}-byte limit"),
        ));
    }

    let len = len_u32 as usize;
    let mut buf = vec![0u8; len];
    if len > 0 {
        reader.read_exact(&mut buf).await?;
    }
    Ok(buf)
}

async fn write_one_frame<W>(writer: &mut W, data: &[u8]) -> io::Result<()>
where
    W: tokio::io::AsyncWrite + Unpin,
{
    if data.len() > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("outgoing frame exceeds {MAX_FRAME_BYTES}-byte limit"),
        ));
    }
    let len = data.len() as u32;
    writer.write_all(&len.to_be_bytes()).await?;
    if !data.is_empty() {
        writer.write_all(data).await?;
    }
    writer.flush().await?;
    Ok(())
}

// --- CBOR event encoding (wire-identical to Plan 11a) ---

fn post_event(inner: &Inner, payload: Vec<u8>) {
    let port = inner.event_port.load(Ordering::Acquire);
    if port == 0 {
        return;
    }
    let isolate = allo_isolate::Isolate::new(port);
    isolate.post(payload);
}

fn cbor_map(entries: &[(&str, CborValue)]) -> Vec<u8> {
    let map = CborValue::Map(
        entries
            .iter()
            .map(|(k, v)| (CborValue::Text((*k).to_string()), v.clone()))
            .collect(),
    );
    let mut out = Vec::new();
    ciborium::into_writer(&map, &mut out).expect("cbor encode");
    out
}

fn cbor_peer_connected(peer: &PeerId) -> Vec<u8> {
    cbor_map(&[
        ("type", CborValue::Text("peer_connected".into())),
        ("peer_id", CborValue::Text(peer.to_base58())),
    ])
}

fn cbor_peer_disconnected(peer: &PeerId) -> Vec<u8> {
    cbor_map(&[
        ("type", CborValue::Text("peer_disconnected".into())),
        ("peer_id", CborValue::Text(peer.to_base58())),
    ])
}

fn cbor_observed_addr_changed(addr: &Multiaddr) -> Vec<u8> {
    cbor_map(&[
        ("type", CborValue::Text("observed_addr_changed".into())),
        ("multiaddr", CborValue::Bytes(addr.to_vec())),
    ])
}

fn cbor_inbound_stream(peer: &PeerId, protocol: &str, stream_id: i64) -> Vec<u8> {
    cbor_map(&[
        ("type", CborValue::Text("inbound_stream".into())),
        ("peer_id", CborValue::Text(peer.to_base58())),
        ("protocol", CborValue::Text(protocol.into())),
        ("stream_id", CborValue::Integer(stream_id.into())),
    ])
}

// --- CBOR helpers used by FFI surface in mod.rs ---

pub fn decode_addrs_cbor(bytes: &[u8]) -> Result<Vec<Multiaddr>, String> {
    let value: CborValue =
        ciborium::from_reader(bytes).map_err(|e| format!("cbor parse: {e}"))?;
    let list = match value {
        CborValue::Array(a) => a,
        _ => return Err("expected cbor array of multiaddr bytes".into()),
    };
    let mut out = Vec::with_capacity(list.len());
    for v in list {
        let bytes = match v {
            CborValue::Bytes(b) => b,
            _ => return Err("expected cbor bytes element".into()),
        };
        out.push(Multiaddr::from_bytes(&bytes)?);
    }
    Ok(out)
}

pub fn encode_observed_addrs_cbor(addrs: &HashSet<Multiaddr>) -> Vec<u8> {
    let arr = CborValue::Array(addrs.iter().map(|m| CborValue::Bytes(m.to_vec())).collect());
    let mut out = Vec::new();
    ciborium::into_writer(&arr, &mut out).expect("cbor encode");
    out
}

pub fn parse_peer_id(s: &str) -> Result<PeerId, String> {
    PeerId::from_str(s)
}
