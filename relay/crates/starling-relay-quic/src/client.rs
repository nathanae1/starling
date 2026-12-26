//! MASQUE `CONNECT-UDP` (RFC 9298) HTTP/3 client used by integration tests
//! (and mirrored in the mobile bridge `starling_bridge/src/p2p/masque.rs`).

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use base64::Engine;
use bytes::Bytes;
use quinn::crypto::rustls::QuicClientConfig;
use quinn::{IdleTimeout, TransportConfig};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls13_signature, CryptoProvider};
use rustls::{DigitallySignedStruct, Error as TlsError, SignatureScheme};
use rustls_pki_types::{CertificateDer, ServerName, UnixTime};
use subtle::ConstantTimeEq;

use crate::proto::{
    decode_datagram, decode_qpack_headers, encode_addressed_datagram, encode_control_stream_init,
    encode_fixed_datagram, encode_h3_frame, encode_qpack_headers, format_masque_udp_path,
    read_varint, DecodedDatagram, MasqueTarget, H3_FRAME_HEADERS, MAX_HEADERS_LEN,
};
use crate::server::H3_ALPN;

/// Pinned-certificate SHA-256 verifier for self-hosted Starling relays (no CA needed).
#[derive(Debug)]
struct PinnedCertVerifier {
    expected_sha256: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let actual = ring::digest::digest(&ring::digest::SHA256, end_entity.as_ref());
        if bool::from(actual.as_ref().ct_eq(&self.expected_sha256)) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(TlsError::InvalidCertificate(
                rustls::CertificateError::BadEncoding,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        Err(TlsError::PeerIncompatible(
            rustls::PeerIncompatible::Tls12NotOffered,
        ))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

pub struct MasqueClient {
    _endpoint: quinn::Endpoint,
    conn: quinn::Connection,
    authority: String,
    bearer_token: String,
}

impl MasqueClient {
    pub async fn connect(
        relay_addr: SocketAddr,
        cert_fingerprint_b64url: &str,
        bearer_token: impl Into<String>,
    ) -> Result<Self> {
        let fp_bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(cert_fingerprint_b64url)
            .map_err(|e| anyhow!("invalid cert fingerprint base64url: {e}"))?;
        let expected_sha256: [u8; 32] = fp_bytes
            .try_into()
            .map_err(|_| anyhow!("cert fingerprint must be 32 bytes"))?;

        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let mut tls = rustls::ClientConfig::builder_with_provider(Arc::clone(&provider))
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCertVerifier {
                expected_sha256,
                provider,
            }))
            .with_no_client_auth();
        tls.alpn_protocols = vec![H3_ALPN.to_vec()];

        let quic_crypto = QuicClientConfig::try_from(tls)?;
        let mut client_cfg = quinn::ClientConfig::new(Arc::new(quic_crypto));
        let mut transport = TransportConfig::default();
        transport.max_idle_timeout(Some(IdleTimeout::try_from(Duration::from_secs(60))?));
        transport.datagram_receive_buffer_size(Some(2 * 1024 * 1024));
        transport.datagram_send_buffer_size(2 * 1024 * 1024);
        client_cfg.transport_config(Arc::new(transport));

        let bind_addr: SocketAddr = if relay_addr.is_ipv6() {
            "[::]:0".parse().unwrap()
        } else {
            "0.0.0.0:0".parse().unwrap()
        };
        let mut endpoint = quinn::Endpoint::client(bind_addr)?;
        endpoint.set_default_client_config(client_cfg);

        let conn = endpoint.connect(relay_addr, "starling-relay.local")?.await?;

        // Open client HTTP/3 control stream and send SETTINGS.
        let mut ctrl = conn.open_uni().await?;
        ctrl.write_all(&encode_control_stream_init()).await?;

        Ok(Self {
            _endpoint: endpoint,
            conn,
            authority: relay_addr.to_string(),
            bearer_token: bearer_token.into(),
        })
    }

    /// Open a CONNECT-UDP session (either fixed target or wildcard bind).
    /// Returns `(status_code, optional_proxy_public_addr, session)`.
    pub async fn connect_udp(
        &self,
        target: MasqueTarget,
    ) -> Result<(u16, Option<SocketAddr>, MasqueUdpSession)> {
        let (mut send, mut recv) = self.conn.open_bi().await?;
        let quarter_stream_id = send.id().index();
        let path = format_masque_udp_path(&target);
        let auth = format!("Bearer {}", self.bearer_token);
        let mut headers = vec![
            (":method", "CONNECT"),
            (":protocol", "connect-udp"),
            (":scheme", "https"),
            (":authority", self.authority.as_str()),
            (":path", path.as_str()),
            ("capsule-protocol", "?1"),
        ];
        if !self.bearer_token.is_empty() {
            headers.push(("authorization", auth.as_str()));
        }
        let block = encode_qpack_headers(&headers);
        send.write_all(&encode_h3_frame(H3_FRAME_HEADERS, &block))
            .await?;

        let frame_type = read_varint(&mut recv).await?;
        let frame_len = read_varint(&mut recv).await? as usize;
        if frame_type != H3_FRAME_HEADERS || frame_len > MAX_HEADERS_LEN {
            bail!("unexpected HTTP/3 response frame {frame_type}");
        }
        let mut body = vec![0u8; frame_len];
        recv.read_exact(&mut body).await?;
        let resp_hdrs = decode_qpack_headers(&body)?;
        let status: u16 = resp_hdrs
            .iter()
            .find(|(k, _)| k == ":status")
            .and_then(|(_, v)| v.parse().ok())
            .ok_or_else(|| anyhow!("missing :status in CONNECT-UDP response"))?;
        let public_addr = resp_hdrs
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("proxy-public-address"))
            .and_then(|(_, v)| v.parse::<SocketAddr>().ok());

        Ok((
            status,
            public_addr,
            MasqueUdpSession {
                conn: self.conn.clone(),
                quarter_stream_id,
                _send: send,
                _recv: recv,
            },
        ))
    }
}

pub struct MasqueUdpSession {
    conn: quinn::Connection,
    quarter_stream_id: u64,
    _send: quinn::SendStream,
    _recv: quinn::RecvStream,
}

impl MasqueUdpSession {
    pub fn send_fixed(&self, payload: &[u8]) -> Result<()> {
        let encoded = encode_fixed_datagram(self.quarter_stream_id, payload);
        self.conn.send_datagram(encoded)?;
        Ok(())
    }

    pub fn send_addressed(&self, peer_addr: SocketAddr, payload: &[u8]) -> Result<()> {
        let encoded = encode_addressed_datagram(self.quarter_stream_id, peer_addr, payload);
        self.conn.send_datagram(encoded)?;
        Ok(())
    }

    pub async fn recv_fixed(&self) -> Result<Bytes> {
        loop {
            let raw = self.conn.read_datagram().await?;
            if let Ok(DecodedDatagram::Fixed {
                quarter_stream_id,
                payload,
            }) = decode_datagram(&raw)
            {
                if quarter_stream_id == self.quarter_stream_id {
                    return Ok(Bytes::copy_from_slice(payload));
                }
            }
        }
    }

    pub async fn recv_addressed(&self) -> Result<(SocketAddr, Bytes)> {
        loop {
            let raw = self.conn.read_datagram().await?;
            if let Ok(DecodedDatagram::Addressed {
                quarter_stream_id,
                peer_addr,
                payload,
            }) = decode_datagram(&raw)
            {
                if quarter_stream_id == self.quarter_stream_id {
                    return Ok((peer_addr, Bytes::copy_from_slice(payload)));
                }
            }
        }
    }
}
