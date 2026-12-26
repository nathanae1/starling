//! MASQUE `CONNECT-UDP` (RFC 9298) blind QUIC relay server.
//!
//! Accepts HTTP/3 QUIC connections on one opt-in clearnet UDP port, validates
//! owner-scoped bearer tokens, enforces global + per-owner session caps and
//! per-session byte rate limits, and forwards opaque UDP/QUIC datagrams without
//! inspecting or decrypting inner peer-to-peer payloads.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use base64::Engine;
use bytes::Bytes;
use quinn::crypto::rustls::QuicServerConfig;
use quinn::{IdleTimeout, TransportConfig};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, watch, Mutex, RwLock};

use crate::auth::{is_allowed_target_ip, ByteRateLimiter, TokenRegistry};
use crate::proto::{
    decode_datagram, decode_qpack_headers, encode_addressed_datagram, encode_control_stream_init,
    encode_fixed_datagram, encode_h3_frame, encode_qpack_headers, parse_masque_udp_path,
    read_varint, DecodedDatagram, MasqueTarget, H3_FRAME_HEADERS, H3_UNI_CONTROL,
    H3_UNI_QPACK_DECODER, H3_UNI_QPACK_ENCODER, MAX_HEADERS_LEN,
};

pub const H3_ALPN: &[u8] = b"h3";

#[derive(Debug, Clone)]
pub struct QuicRelayCfg {
    /// Local UDP bind address (e.g. `[::]:4433` or `127.0.0.1:0`).
    pub bind: SocketAddr,
    /// Optional public IP advertised in `proxy-public-address` for wildcard binds
    /// when behind a port-forward (e.g. `"203.0.113.10"`). Defaults to the
    /// relayed socket's local IP.
    pub advertised_ip: Option<IpAddr>,
    /// Maximum concurrent CONNECT-UDP sessions across all owners.
    pub max_sessions: usize,
    /// Maximum concurrent CONNECT-UDP sessions per owner.
    pub max_sessions_per_owner: usize,
    /// Per-session throughput cap in bytes/second.
    pub max_bytes_per_sec: u64,
    /// Reclaim CONNECT-UDP sessions idle longer than this duration.
    pub idle_timeout: Duration,
    /// Allow forwarding to loopback/private IPs (false in production; true only
    /// in loopback integration tests).
    pub allow_private_targets: bool,
}

impl Default for QuicRelayCfg {
    fn default() -> Self {
        Self {
            bind: SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0),
            advertised_ip: None,
            max_sessions: 64,
            max_sessions_per_owner: 16,
            max_bytes_per_sec: 5 * 1024 * 1024,
            idle_timeout: Duration::from_secs(120),
            allow_private_targets: false,
        }
    }
}

struct SharedState {
    cfg: QuicRelayCfg,
    tokens: RwLock<TokenRegistry>,
    total_sessions: AtomicUsize,
    owner_sessions: Mutex<HashMap<[u8; 32], usize>>,
    owner_shutdown: Mutex<HashMap<[u8; 32], watch::Sender<bool>>>,
    shutdown_tx: watch::Sender<bool>,
}

impl SharedState {
    async fn try_acquire_session(&self, owner: [u8; 32]) -> Option<SessionGuard> {
        let mut by_owner = self.owner_sessions.lock().await;
        let current_total = self.total_sessions.load(Ordering::Acquire);
        if current_total >= self.cfg.max_sessions {
            return None;
        }
        let owner_count = by_owner.entry(owner).or_insert(0);
        if *owner_count >= self.cfg.max_sessions_per_owner {
            return None;
        }
        *owner_count += 1;
        self.total_sessions.fetch_add(1, Ordering::AcqRel);
        let owner_rx = self
            .owner_shutdown
            .lock()
            .await
            .entry(owner)
            .or_insert_with(|| watch::channel(false).0)
            .subscribe();
        Some(SessionGuard {
            owner,
            owner_rx,
        })
    }

    async fn release_session(&self, owner: [u8; 32]) {
        let mut by_owner = self.owner_sessions.lock().await;
        if let Some(cnt) = by_owner.get_mut(&owner) {
            *cnt = cnt.saturating_sub(1);
            if *cnt == 0 {
                by_owner.remove(&owner);
            }
        }
        self.total_sessions.fetch_sub(1, Ordering::AcqRel);
    }
}

struct SessionGuard {
    owner: [u8; 32],
    owner_rx: watch::Receiver<bool>,
}

/// Cloneable control handle to a running MASQUE `CONNECT-UDP` relay server.
#[derive(Clone)]
pub struct QuicRelayHandle {
    state: Arc<SharedState>,
    endpoint: quinn::Endpoint,
    local_addr: SocketAddr,
    cert_fingerprint_b64url: String,
    cert_der: CertificateDer<'static>,
}

impl QuicRelayHandle {
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// Base64url (no-pad) SHA-256 fingerprint of the relay's self-signed TLS
    /// certificate DER, carried in `ConnectionCard` endpoints for pinning.
    pub fn cert_fingerprint_b64url(&self) -> &str {
        &self.cert_fingerprint_b64url
    }

    pub fn cert_der(&self) -> &CertificateDer<'static> {
        &self.cert_der
    }

    pub fn active_sessions(&self) -> usize {
        self.state.total_sessions.load(Ordering::Acquire)
    }

    pub async fn register_token_hash(&self, owner_pubkey: [u8; 32], token_hash: [u8; 32]) {
        self.state
            .tokens
            .write()
            .await
            .add_token_hash(owner_pubkey, token_hash);
    }

    pub async fn replace_owner_tokens(&self, owner_pubkey: [u8; 32], hashes: Vec<[u8; 32]>) {
        self.state
            .tokens
            .write()
            .await
            .replace_owner_tokens(owner_pubkey, hashes);
    }

    /// Revoke all tokens and tear down live CONNECT-UDP sessions for `owner_pubkey`.
    pub async fn drop_owner(&self, owner_pubkey: [u8; 32]) {
        self.state.tokens.write().await.drop_owner(&owner_pubkey);
        if let Some(tx) = self.state.owner_shutdown.lock().await.remove(&owner_pubkey) {
            let _ = tx.send(true);
        }
    }

    pub fn shutdown(&self) {
        let _ = self.state.shutdown_tx.send(true);
        self.endpoint.close(0u32.into(), b"relay shutdown");
    }
}

pub struct QuicRelayServer;

impl QuicRelayServer {
    /// Start the MASQUE `CONNECT-UDP` server with an optional directory to
    /// persist the self-signed TLS certificate across boots (so clients' pinned
    /// certificate fingerprints stay stable).
    pub async fn start(cfg: QuicRelayCfg, cert_dir: Option<&Path>) -> Result<QuicRelayHandle> {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();

        let (cert_der, key_der) = load_or_generate_cert(cert_dir)?;
        let digest = ring::digest::digest(&ring::digest::SHA256, cert_der.as_ref());
        let cert_fingerprint_b64url =
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(digest.as_ref());

        let server_config = build_h3_server_config(&cert_der, &key_der, cfg.idle_timeout)?;
        let udp_sock = bind_udp_socket(cfg.bind)?;
        let local_addr = udp_sock.local_addr()?;

        let endpoint = quinn::Endpoint::new(
            quinn::EndpointConfig::default(),
            Some(server_config),
            udp_sock,
            Arc::new(quinn::TokioRuntime),
        )
        .context("create quinn endpoint for MASQUE relay")?;

        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
        let state = Arc::new(SharedState {
            cfg,
            tokens: RwLock::new(TokenRegistry::default()),
            total_sessions: AtomicUsize::new(0),
            owner_sessions: Mutex::new(HashMap::new()),
            owner_shutdown: Mutex::new(HashMap::new()),
            shutdown_tx,
        });

        let ep_accept = endpoint.clone();
        let state_accept = Arc::clone(&state);
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    incoming = ep_accept.accept() => {
                        let Some(incoming) = incoming else { break };
                        let st = Arc::clone(&state_accept);
                        tokio::spawn(async move {
                            if let Err(e) = handle_connection(st, incoming).await {
                                log::debug!("quic_relay conn ended: {e:#}");
                            }
                        });
                    }
                }
            }
        });

        Ok(QuicRelayHandle {
            state,
            endpoint,
            local_addr,
            cert_fingerprint_b64url,
            cert_der,
        })
    }
}

fn load_or_generate_cert(
    cert_dir: Option<&Path>,
) -> Result<(CertificateDer<'static>, PrivatePkcs8KeyDer<'static>)> {
    if let Some(dir) = cert_dir {
        let cert_path = dir.join("quic_relay_cert.der");
        let key_path = dir.join("quic_relay_key.der");
        if cert_path.exists() && key_path.exists() {
            let cert_bytes = std::fs::read(&cert_path).context("read quic_relay_cert.der")?;
            let key_bytes = std::fs::read(&key_path).context("read quic_relay_key.der")?;
            return Ok((
                CertificateDer::from(cert_bytes),
                PrivatePkcs8KeyDer::from(key_bytes),
            ));
        }
        let (cert, key) = generate_self_signed_cert()?;
        std::fs::create_dir_all(dir)?;
        std::fs::write(&cert_path, cert.as_ref())?;
        std::fs::write(&key_path, key.secret_pkcs8_der())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&key_path, std::fs::Permissions::from_mode(0o600));
        }
        return Ok((cert, key));
    }
    generate_self_signed_cert()
}

fn generate_self_signed_cert() -> Result<(CertificateDer<'static>, PrivatePkcs8KeyDer<'static>)> {
    let key_pair = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)
        .map_err(|e| anyhow!("rcgen keypair: {e}"))?;
    let mut params = rcgen::CertificateParams::new(vec!["starling-relay.local".to_string()])
        .map_err(|e| anyhow!("rcgen params: {e}"))?;
    params
        .distinguished_name
        .push(rcgen::DnType::CommonName, "starling-quic-relay");
    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| anyhow!("rcgen self_signed: {e}"))?;
    let key_der = PrivatePkcs8KeyDer::from(key_pair.serialize_der());
    Ok((cert.der().clone(), key_der))
}

fn build_h3_server_config(
    cert_der: &CertificateDer<'static>,
    key_der: &PrivatePkcs8KeyDer<'static>,
    idle_timeout: Duration,
) -> Result<quinn::ServerConfig> {
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_no_client_auth()
        .with_single_cert(
            vec![cert_der.clone()],
            PrivateKeyDer::Pkcs8(key_der.clone_key()),
        )?;
    tls.alpn_protocols = vec![H3_ALPN.to_vec()];
    let quic_crypto = QuicServerConfig::try_from(tls)?;
    let mut server_cfg = quinn::ServerConfig::with_crypto(Arc::new(quic_crypto));
    let mut transport = TransportConfig::default();
    transport.max_idle_timeout(Some(IdleTimeout::try_from(idle_timeout)?));
    transport.keep_alive_interval(Some(Duration::from_secs(20)));
    transport.datagram_receive_buffer_size(Some(2 * 1024 * 1024));
    transport.datagram_send_buffer_size(2 * 1024 * 1024);
    transport.allow_spin(false);
    server_cfg.transport_config(Arc::new(transport));
    server_cfg.migration(true);
    Ok(server_cfg)
}

fn bind_udp_socket(bind: SocketAddr) -> Result<std::net::UdpSocket> {
    match bind {
        SocketAddr::V6(v6) => {
            if let Ok(sock) = Socket::new(Domain::IPV6, Type::DGRAM, Some(Protocol::UDP)) {
                let _ = sock.set_only_v6(false);
                if sock.bind(&SocketAddr::V6(v6).into()).is_ok() {
                    let std_sock: std::net::UdpSocket = sock.into();
                    std_sock.set_nonblocking(true)?;
                    return Ok(std_sock);
                }
            }
            // Fall back to IPv4 if host lacks IPv6.
            let v4 = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), v6.port());
            let std_sock = std::net::UdpSocket::bind(v4)?;
            std_sock.set_nonblocking(true)?;
            Ok(std_sock)
        }
        SocketAddr::V4(v4) => {
            let std_sock = std::net::UdpSocket::bind(v4)?;
            std_sock.set_nonblocking(true)?;
            Ok(std_sock)
        }
    }
}

/// Active datagram router per HTTP/3 connection, keyed by Quarter Stream ID.
type DatagramRouter = Arc<RwLock<HashMap<u64, mpsc::Sender<InboundTunnelDatagram>>>>;

enum InboundTunnelDatagram {
    Fixed(Bytes),
    Addressed(SocketAddr, Bytes),
}

async fn handle_connection(state: Arc<SharedState>, incoming: quinn::Incoming) -> Result<()> {
    let conn = incoming.await?;

    // Open HTTP/3 server control stream and advertise ENABLE_CONNECT_PROTOCOL + H3_DATAGRAM.
    let mut ctrl_send = conn.open_uni().await?;
    ctrl_send.write_all(&encode_control_stream_init()).await?;

    let router: DatagramRouter = Arc::new(RwLock::new(HashMap::new()));

    // Drain client unidirectional streams (control + QPACK streams).
    let conn_uni = conn.clone();
    let mut shutdown_uni = state.shutdown_tx.subscribe();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown_uni.changed() => break,
                uni = conn_uni.accept_uni() => {
                    let Ok(mut recv) = uni else { break };
                    tokio::spawn(async move {
                        if let Ok(stype) = read_varint(&mut recv).await {
                            if matches!(stype, H3_UNI_CONTROL | H3_UNI_QPACK_ENCODER | H3_UNI_QPACK_DECODER) {
                                // Drain silently until stream ends.
                                let mut sink = [0u8; 512];
                                while let Ok(Some(_)) = recv.read(&mut sink).await {}
                            }
                        }
                    });
                }
            }
        }
    });

    // Dispatch incoming QUIC DATAGRAMs to the matching CONNECT-UDP session.
    let conn_dgram = conn.clone();
    let router_dgram = Arc::clone(&router);
    let mut shutdown_dgram = state.shutdown_tx.subscribe();
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = shutdown_dgram.changed() => break,
                res = conn_dgram.read_datagram() => {
                    let Ok(raw) = res else { break };
                    let Ok(decoded) = decode_datagram(&raw) else { continue };
                    let (qsid, msg) = match decoded {
                        DecodedDatagram::Fixed { quarter_stream_id, payload } => {
                            (quarter_stream_id, InboundTunnelDatagram::Fixed(Bytes::copy_from_slice(payload)))
                        }
                        DecodedDatagram::Addressed { quarter_stream_id, peer_addr, payload } => {
                            (quarter_stream_id, InboundTunnelDatagram::Addressed(peer_addr, Bytes::copy_from_slice(payload)))
                        }
                    };
                    if let Some(tx) = router_dgram.read().await.get(&qsid) {
                        // Drop silently if session channel is saturated (UDP semantics).
                        let _ = tx.try_send(msg);
                    }
                }
            }
        }
    });

    // Accept CONNECT-UDP request bidirectional streams.
    let mut shutdown_bi = state.shutdown_tx.subscribe();
    loop {
        tokio::select! {
            changed = shutdown_bi.changed() => {
                if changed.is_err() || *shutdown_bi.borrow() {
                    break;
                }
            }
            bi = conn.accept_bi() => {
                let Ok((send, recv)) = bi else { break };
                let st = Arc::clone(&state);
                let c = conn.clone();
                let r = Arc::clone(&router);
                tokio::spawn(async move {
                    if let Err(e) = handle_connect_udp_stream(st, c, r, send, recv).await {
                        log::debug!("connect-udp stream ended: {e:#}");
                    }
                });
            }
        }
    }
    Ok(())
}

async fn send_h3_response(
    send: &mut quinn::SendStream,
    status: &str,
    extra: &[(&str, &str)],
    finish: bool,
) -> Result<()> {
    let mut hdrs = Vec::with_capacity(1 + extra.len());
    hdrs.push((":status", status));
    hdrs.extend_from_slice(extra);
    let block = encode_qpack_headers(&hdrs);
    let frame = encode_h3_frame(H3_FRAME_HEADERS, &block);
    send.write_all(&frame).await?;
    if finish {
        let _ = send.finish();
    }
    Ok(())
}

async fn handle_connect_udp_stream(
    state: Arc<SharedState>,
    conn: quinn::Connection,
    router: DatagramRouter,
    mut send: quinn::SendStream,
    mut recv: quinn::RecvStream,
) -> Result<()> {
    let stream_id: u64 = send.id().index() * 4;
    let quarter_stream_id = stream_id / 4;

    // Read initial HTTP/3 HEADERS frame.
    let frame_type = read_varint(&mut recv).await?;
    let frame_len = read_varint(&mut recv).await? as usize;
    if frame_type != H3_FRAME_HEADERS || frame_len > MAX_HEADERS_LEN {
        send_h3_response(&mut send, "400", &[], true).await?;
        return Ok(());
    }
    let mut header_bytes = vec![0u8; frame_len];
    recv.read_exact(&mut header_bytes).await?;
    let headers = match decode_qpack_headers(&header_bytes) {
        Ok(h) => h,
        Err(_) => {
            send_h3_response(&mut send, "400", &[], true).await?;
            return Ok(());
        }
    };

    let get_hdr = |k: &str| -> Option<&str> {
        headers
            .iter()
            .find(|(hk, _)| hk.eq_ignore_ascii_case(k))
            .map(|(_, v)| v.as_str())
    };

    if get_hdr(":method") != Some("CONNECT") || get_hdr(":protocol") != Some("connect-udp") {
        send_h3_response(&mut send, "400", &[], true).await?;
        return Ok(());
    }

    // Authenticate bearer token (owner-scoped; never an open public proxy).
    let raw_token = get_hdr("authorization")
        .and_then(|v| v.strip_prefix("Bearer ").or_else(|| v.strip_prefix("bearer ")))
        .or_else(|| get_hdr("x-starling-relay-token"))
        .unwrap_or("");
    let Some(owner) = state.tokens.read().await.verify_token(raw_token.as_bytes()) else {
        send_h3_response(&mut send, "401", &[], true).await?;
        return Ok(());
    };

    // Parse RFC 9298 path.
    let Some(path) = get_hdr(":path") else {
        send_h3_response(&mut send, "400", &[], true).await?;
        return Ok(());
    };
    let target = match parse_masque_udp_path(path) {
        Ok(t) => t,
        Err(_) => {
            send_h3_response(&mut send, "400", &[], true).await?;
            return Ok(());
        }
    };

    // SSRF guard on fixed targets.
    if let MasqueTarget::Fixed(sa) = target {
        if !is_allowed_target_ip(sa.ip(), state.cfg.allow_private_targets) {
            send_h3_response(&mut send, "403", &[], true).await?;
            return Ok(());
        }
    }

    // Enforce global & per-owner concurrent session limits.
    let Some(mut guard) = state.try_acquire_session(owner).await else {
        send_h3_response(&mut send, "429", &[], true).await?;
        return Ok(());
    };

    // Bind relayed UDP socket for this CONNECT-UDP tunnel.
    let udp_bind = match target {
        MasqueTarget::Fixed(SocketAddr::V6(_)) => SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0),
        MasqueTarget::Fixed(SocketAddr::V4(_)) => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
        MasqueTarget::WildcardBind => {
            if state.cfg.allow_private_targets {
                SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0)
            } else {
                SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0)
            }
        }
    };
    let udp_socket = match UdpSocket::bind(udp_bind).await {
        Ok(s) => s,
        Err(_) => {
            state.release_session(guard.owner).await;
            send_h3_response(&mut send, "502", &[], true).await?;
            return Ok(());
        }
    };
    let bound_addr = udp_socket.local_addr()?;

    // Register datagram queue BEFORE sending 200 OK so immediate client datagrams
    // are never lost.
    let (dgram_tx, mut dgram_rx) = mpsc::channel::<InboundTunnelDatagram>(256);
    router.write().await.insert(quarter_stream_id, dgram_tx);

    match target {
        MasqueTarget::Fixed(_) => {
            send_h3_response(&mut send, "200", &[("capsule-protocol", "?1")], false).await?;
        }
        MasqueTarget::WildcardBind => {
            let public_ip = state.cfg.advertised_ip.unwrap_or_else(|| bound_addr.ip());
            let public_addr = SocketAddr::new(public_ip, bound_addr.port()).to_string();
            send_h3_response(
                &mut send,
                "200",
                &[
                    ("capsule-protocol", "?1"),
                    ("proxy-public-address", &public_addr),
                ],
                false,
            )
            .await?;
        }
    }

    // Bidirectional blind UDP forwarding loop with rate limiting + idle timeout.
    let mut tx_limiter = ByteRateLimiter::new(state.cfg.max_bytes_per_sec);
    let mut rx_limiter = ByteRateLimiter::new(state.cfg.max_bytes_per_sec);
    let mut udp_buf = vec![0u8; 65_535];
    let mut stream_watch_buf = [0u8; 64];
    let mut last_activity = Instant::now();
    let idle_timeout = state.cfg.idle_timeout;
    let mut global_shutdown = state.shutdown_tx.subscribe();
    let mut idle_tick = tokio::time::interval(Duration::from_secs(5));
    let allow_private = state.cfg.allow_private_targets;

    loop {
        tokio::select! {
            _ = global_shutdown.changed() => {
                if *global_shutdown.borrow() { break; }
            }
            _ = guard.owner_rx.changed() => {
                if *guard.owner_rx.borrow() { break; }
            }
            _ = idle_tick.tick() => {
                if last_activity.elapsed() >= idle_timeout {
                    break;
                }
            }
            // Client closing the CONNECT-UDP request stream terminates the tunnel.
            stream_res = recv.read(&mut stream_watch_buf) => {
                match stream_res {
                    Ok(None) | Err(_) => break,
                    Ok(Some(_)) => {
                        last_activity = Instant::now();
                    }
                }
            }
            // Client -> Peer (opaque QUIC/UDP datagram from HTTP/3 client).
            maybe_in = dgram_rx.recv() => {
                let Some(in_msg) = maybe_in else { break };
                last_activity = Instant::now();
                match (target.clone(), in_msg) {
                    (MasqueTarget::Fixed(dst), InboundTunnelDatagram::Fixed(payload)) => {
                        if tx_limiter.allow(payload.len()) {
                            let _ = udp_socket.send_to(&payload, dst).await;
                        }
                    }
                    (MasqueTarget::WildcardBind, InboundTunnelDatagram::Addressed(dst, payload)) => {
                        if is_allowed_target_ip(dst.ip(), allow_private) && tx_limiter.allow(payload.len()) {
                            let _ = udp_socket.send_to(&payload, dst).await;
                        }
                    }
                    _ => {}
                }
            }
            // Peer -> Client (opaque UDP packet received on relayed socket).
            udp_res = udp_socket.recv_from(&mut udp_buf) => {
                let Ok((n, src)) = udp_res else { break };
                last_activity = Instant::now();
                if !rx_limiter.allow(n) {
                    continue;
                }
                let encoded = match target {
                    MasqueTarget::Fixed(expected) => {
                        if src != expected {
                            continue;
                        }
                        encode_fixed_datagram(quarter_stream_id, &udp_buf[..n])
                    }
                    MasqueTarget::WildcardBind => {
                        encode_addressed_datagram(quarter_stream_id, src, &udp_buf[..n])
                    }
                };
                if conn.send_datagram(encoded).is_err() {
                    break;
                }
            }
        }
    }

    router.write().await.remove(&quarter_stream_id);
    let _ = send.finish();
    state.release_session(guard.owner).await;
    Ok(())
}
