//! Optional blind QUIC relay (MASQUE `CONNECT-UDP`, RFC 9298) for
//! `starling-relay` (Wave 3, #10).
//!
//! Off by default (`[quic_relay] enabled = false`), matching `[voice]` posture.
//! Forwards opaque UDP/QUIC datagrams for owner-scoped tokens without ever
//! decrypting inner peer-to-peer QUIC streams or Starling content.

pub mod auth;
pub mod client;
pub mod proto;
pub mod server;

pub use auth::{derive_owner_relay_token, is_allowed_target_ip, TokenRegistry};
pub use client::{MasqueClient, MasqueUdpSession};
pub use proto::MasqueTarget;
pub use server::{QuicRelayCfg, QuicRelayHandle, QuicRelayServer};

#[cfg(test)]
mod tests {
    use std::net::{IpAddr, Ipv4Addr, SocketAddr};
    use std::time::Duration;

    use tokio::net::UdpSocket;

    use super::*;

    async fn start_test_relay(allow_private: bool, max_per_owner: usize) -> (QuicRelayHandle, [u8; 32], String) {
        let handle = QuicRelayServer::start(
            QuicRelayCfg {
                bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
                advertised_ip: Some(IpAddr::V4(Ipv4Addr::LOCALHOST)),
                max_sessions: 16,
                max_sessions_per_owner: max_per_owner,
                max_bytes_per_sec: 10 * 1024 * 1024,
                idle_timeout: Duration::from_secs(30),
                allow_private_targets: allow_private,
            },
            None,
        )
        .await
        .unwrap();
        let owner = [0x44u8; 32];
        let raw_token = [0x99u8; 32];
        handle
            .register_token_hash(owner, starling_wire::blake2b256(&raw_token))
            .await;
        (handle, owner, hex::encode(raw_token))
    }

    #[tokio::test]
    async fn rejects_unauthenticated_client_with_401() {
        let (relay, _owner, _token) = start_test_relay(true, 4).await;
        let client = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            "invalid-token",
        )
        .await
        .unwrap();
        let (status, _, _) = client
            .connect_udp(MasqueTarget::Fixed("127.0.0.1:9999".parse().unwrap()))
            .await
            .unwrap();
        assert_eq!(status, 401, "relay must never act as an open public proxy");
        relay.shutdown();
    }

    #[tokio::test]
    async fn blocks_ssrf_loopback_target_by_default() {
        let (relay, _owner, token) = start_test_relay(false, 4).await;
        let client = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            token,
        )
        .await
        .unwrap();
        let (status, _, _) = client
            .connect_udp(MasqueTarget::Fixed("127.0.0.1:9999".parse().unwrap()))
            .await
            .unwrap();
        assert_eq!(status, 403, "loopback SSRF must be blocked when allow_private=false");
        relay.shutdown();
    }

    #[tokio::test]
    async fn enforces_per_owner_session_cap() {
        let (relay, _owner, token) = start_test_relay(true, 1).await;
        let client = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            token,
        )
        .await
        .unwrap();
        let (status1, _, _sess1) = client
            .connect_udp(MasqueTarget::Fixed("127.0.0.1:19991".parse().unwrap()))
            .await
            .unwrap();
        assert_eq!(status1, 200);

        let (status2, _, _sess2) = client
            .connect_udp(MasqueTarget::Fixed("127.0.0.1:19992".parse().unwrap()))
            .await
            .unwrap();
        assert_eq!(status2, 429, "second session should hit per-owner cap");
        relay.shutdown();
    }

    #[tokio::test]
    async fn forwards_opaque_udp_packets_byte_identically() {
        let (relay, _owner, token) = start_test_relay(true, 4).await;

        // Echo peer simulating a remote QUIC endpoint.
        let echo_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let echo_addr = echo_sock.local_addr().unwrap();
        let echo_task = tokio::spawn(async move {
            let mut buf = [0u8; 2048];
            let (n, src) = echo_sock.recv_from(&mut buf).await.unwrap();
            echo_sock.send_to(&buf[..n], src).await.unwrap();
        });

        let client = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            token,
        )
        .await
        .unwrap();
        let (status, _, sess) = client
            .connect_udp(MasqueTarget::Fixed(echo_addr))
            .await
            .unwrap();
        assert_eq!(status, 200);

        let opaque_quic_pkt = b"\xc3\x00\x00\x00\x01opaque-encrypted-quic-packet";
        sess.send_fixed(opaque_quic_pkt).unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(3), sess.recv_fixed())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(reply.as_ref(), opaque_quic_pkt);

        echo_task.await.unwrap();
        relay.shutdown();
    }

    /// Verifies the dual symmetric IPv4-only NAT rendezvous path:
    /// Phone B binds a wildcard relay port via `/.well-known/masque/udp/*/*/`,
    /// Phone A connects via `CONNECT-UDP` targeting Phone B's allocated relay
    /// port, and both exchange opaque QUIC packets sub-second without ever
    /// having direct UDP connectivity between them!
    #[tokio::test]
    async fn dual_symmetric_nat_rendezvous_via_wildcard_bind() {
        let (relay, _owner, token) = start_test_relay(true, 4).await;

        let phone_b = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            token.clone(),
        )
        .await
        .unwrap();
        let (status_b, b_public_addr, sess_b) = phone_b
            .connect_udp(MasqueTarget::WildcardBind)
            .await
            .unwrap();
        assert_eq!(status_b, 200);
        let b_public_addr = b_public_addr.expect("wildcard bind must return proxy-public-address");

        let phone_a = MasqueClient::connect(
            relay.local_addr(),
            relay.cert_fingerprint_b64url(),
            token,
        )
        .await
        .unwrap();
        let (status_a, _, sess_a) = phone_a
            .connect_udp(MasqueTarget::Fixed(b_public_addr))
            .await
            .unwrap();
        assert_eq!(status_a, 200);

        let started = std::time::Instant::now();
        let pkt_a_to_b = b"quic-client-hello-from-nat-a";
        sess_a.send_fixed(pkt_a_to_b).unwrap();

        let (seen_a_addr, received_by_b) =
            tokio::time::timeout(Duration::from_secs(3), sess_b.recv_addressed())
                .await
                .unwrap()
                .unwrap();
        assert_eq!(received_by_b.as_ref(), pkt_a_to_b);

        let pkt_b_to_a = b"quic-server-hello-from-nat-b";
        sess_b.send_addressed(seen_a_addr, pkt_b_to_a).unwrap();

        let received_by_a = tokio::time::timeout(Duration::from_secs(3), sess_a.recv_fixed())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(received_by_a.as_ref(), pkt_b_to_a);
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "dual-NAT rendezvous round-trip should be sub-second"
        );

        relay.shutdown();
    }
}
