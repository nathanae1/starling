//! Wave 3 (#10) — Phone-side MASQUE `CONNECT-UDP` (RFC 9298) blind QUIC relay
//! dialer and wildcard-bind responder bridge.
//!
//! Lets two phones behind dual symmetric IPv4-only NATs exchange end-to-end
//! Ed25519 mutual-TLS QUIC packets through a self-hosted `starling-relay` with
//! sub-second latency, while keeping the relay 100% blind (opaque UDP packets
//! only). When a direct P2P path validates later, [`Inner::dial_direct`]
//! seamlessly promotes the peer off the relayed connection onto direct P2P.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;

use starling_relay_quic::{MasqueClient, MasqueTarget};
use tokio::net::UdpSocket;
use tokio::sync::watch;

use super::inner::{normalize_target_addr, Inner};
use super::multiaddr::Multiaddr;
use super::peer_id::PeerId;
use super::tls::peer_id_from_connection;

/// Dial `peer` over an end-to-end Ed25519 QUIC connection tunneled through a
/// self-hosted MASQUE `CONNECT-UDP` relay targeting `target_addr`.
pub async fn dial_via_masque(
    inner: &Arc<Inner>,
    peer: PeerId,
    relay_addr: SocketAddr,
    cert_fingerprint: &str,
    bearer_token: &str,
    target_addr: SocketAddr,
    timeout: Duration,
) -> Result<i64, String> {
    // If we already have a live direct connection to this peer, prefer it!
    if let Some(existing_direct) = inner.conns.read().iter().find_map(|(id, rec)| {
        (rec.peer == peer && !rec.relayed && rec.conn.close_reason().is_none()).then_some(*id)
    }) {
        return Ok(existing_direct);
    }

    let endpoint = inner
        .endpoint
        .read()
        .clone()
        .ok_or_else(|| "endpoint not listening — call lp_listen first".to_string())?;
    let client_config = inner
        .tls
        .build_client_config(peer)
        .map_err(|e| format!("client tls config: {e:#}"))?;
    let is_v6 = *inner.socket_is_v6.read();

    let fut = async {
        // 1. Connect to the self-hosted MASQUE relay over HTTP/3 (pinned cert).
        let masque = MasqueClient::connect(relay_addr, cert_fingerprint, bearer_token)
            .await
            .map_err(|e| format!("masque connect: {e:#}"))?;
        let (status, _, session) = masque
            .connect_udp(MasqueTarget::Fixed(target_addr))
            .await
            .map_err(|e| format!("masque connect-udp: {e:#}"))?;
        if status != 200 {
            return Err(format!("masque relay rejected CONNECT-UDP with status {status}"));
        }

        // 2. Bind a local loopback UDP bridge socket that encapsulates packets
        //    from our main `quinn::Endpoint` into RFC 9298 QUIC DATAGRAMs and
        //    delivers reply datagrams back to our `quinn::Endpoint`.
        let bridge_sock = Arc::new(
            UdpSocket::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0))
                .await
                .map_err(|e| format!("bind masque loopback bridge: {e}"))?,
        );
        let bridge_addr = bridge_sock
            .local_addr()
            .map_err(|e| format!("bridge local_addr: {e}"))?;

        let (stop_tx, mut stop_rx) = watch::channel(false);
        let mut global_shutdown = inner.shutdown_tx.subscribe();
        let sock_task = Arc::clone(&bridge_sock);

        // Keep `masque` alive inside the bridge task so its HTTP/3 connection
        // and CONNECT-UDP stream remain open until the tunneled peer connection
        // closes or migrates to direct P2P.
        tokio::spawn(async move {
            let _keep_client = masque;
            let mut buf = vec![0u8; 65_535];
            let mut local_endpoint_addr: Option<SocketAddr> = None;

            loop {
                tokio::select! {
                    _ = stop_rx.changed() => {
                        if *stop_rx.borrow() { break; }
                    }
                    _ = global_shutdown.changed() => {
                        if *global_shutdown.borrow() { break; }
                    }
                    // Local quinn::Endpoint -> MASQUE relay -> remote peer.
                    local_res = sock_task.recv_from(&mut buf) => {
                        let Ok((n, src)) = local_res else { break };
                        local_endpoint_addr = Some(src);
                        if session.send_fixed(&buf[..n]).is_err() {
                            break;
                        }
                    }
                    // Remote peer -> MASQUE relay -> local quinn::Endpoint.
                    remote_res = session.recv_fixed() => {
                        let Ok(pkt) = remote_res else { break };
                        if let Some(ep_addr) = local_endpoint_addr {
                            let _ = sock_task.send_to(&pkt, ep_addr).await;
                        }
                    }
                }
            }
        });

        // 3. Dial `peer` over our shared `quinn::Endpoint` via the local bridge.
        //    Inner handshake is full Ed25519 mutual TLS 1.3 directly with `peer`.
        let dial_target = normalize_target_addr(bridge_addr, is_v6);
        let connecting = endpoint
            .connect_with(client_config, dial_target, "starling.peer")
            .map_err(|e| format!("quinn connect via masque: {e}"))?;
        let conn = connecting
            .await
            .map_err(|e| format!("quinn handshake via masque: {e}"))?;

        if let Some(actual_peer) = peer_id_from_connection(&conn) {
            if actual_peer != peer {
                let _ = stop_tx.send(true);
                conn.close(1u32.into(), b"peer identity mismatch");
                return Err("peer identity mismatch over masque".into());
            }
        }

        // Tear down the MASQUE bridge task automatically when `conn` closes.
        let conn_for_watch = conn.clone();
        let stop_on_close = stop_tx.clone();
        tokio::spawn(async move {
            let _ = conn_for_watch.closed().await;
            let _ = stop_on_close.send(true);
        });

        Ok(inner.register_connection_with_relay(peer, conn, Some(stop_tx)))
    };

    match tokio::time::timeout(timeout, fut).await {
        Ok(res) => res,
        Err(_) => Err("masque dial timed out".into()),
    }
}

/// Allocate a wildcard UDP bind on our self-hosted MASQUE relay and bridge
/// inbound remote QUIC flows into our local `quinn::Endpoint`.
/// Returns the allocated `proxy-public-address` (`ip:port`).
pub async fn bind_masque_relay(
    inner: &Arc<Inner>,
    relay_addr: SocketAddr,
    cert_fingerprint: &str,
    bearer_token: &str,
) -> Result<SocketAddr, String> {
    let local_port = inner.listen_port.load(Ordering::Acquire);
    if local_port == 0 {
        return Err("endpoint not listening — call lp_listen first".into());
    }
    let local_quic_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), local_port);

    let masque = MasqueClient::connect(relay_addr, cert_fingerprint, bearer_token)
        .await
        .map_err(|e| format!("masque bind connect: {e:#}"))?;
    let (status, public_addr, session) = masque
        .connect_udp(MasqueTarget::WildcardBind)
        .await
        .map_err(|e| format!("masque wildcard bind: {e:#}"))?;
    if status != 200 {
        return Err(format!("masque wildcard bind rejected with status {status}"));
    }
    let public_addr =
        public_addr.ok_or_else(|| "relay omitted proxy-public-address header".to_string())?;

    // Publish the allocated address as an observed candidate if routable.
    inner.insert_observed_if_routable(Multiaddr::from_socket_addr(public_addr));

    // Spawn addressed-datagram demuxer: each distinct remote peer SocketAddr
    // gets its own local loopback UDP socket talking to `local_quic_addr`, so
    // `quinn::Endpoint` sees each remote peer as a unique flow and replies
    // route cleanly back through `session.send_addressed(remote_src, reply)`.
    let mut global_shutdown = inner.shutdown_tx.subscribe();
    let session = Arc::new(session);
    tokio::spawn(async move {
        let _keep_client = masque;
        let mut peer_sockets: HashMap<SocketAddr, Arc<UdpSocket>> = HashMap::new();
        loop {
            tokio::select! {
                _ = global_shutdown.changed() => {
                    if *global_shutdown.borrow() { break; }
                }
                res = session.recv_addressed() => {
                    let Ok((remote_src, pkt)) = res else { break };
                    let sock = if let Some(existing) = peer_sockets.get(&remote_src) {
                        Arc::clone(existing)
                    } else {
                        let Ok(new_sock) = UdpSocket::bind("127.0.0.1:0").await else {
                            continue;
                        };
                        let sock = Arc::new(new_sock);
                        peer_sockets.insert(remote_src, Arc::clone(&sock));

                        // Reply pump: local quinn::Endpoint -> relay -> remote_src.
                        let sock_reply = Arc::clone(&sock);
                        let sess_reply = Arc::clone(&session);
                        let mut reply_shutdown = global_shutdown.clone();
                        tokio::spawn(async move {
                            let mut rbuf = vec![0u8; 65_535];
                            loop {
                                tokio::select! {
                                    _ = reply_shutdown.changed() => {
                                        if *reply_shutdown.borrow() { break; }
                                    }
                                    r = sock_reply.recv_from(&mut rbuf) => {
                                        let Ok((n, _)) = r else { break };
                                        if sess_reply.send_addressed(remote_src, &rbuf[..n]).is_err() {
                                            break;
                                        }
                                    }
                                }
                            }
                        });
                        sock
                    };
                    let _ = sock.send_to(&pkt, local_quic_addr).await;
                }
            }
        }
    });

    Ok(public_addr)
}
