//! Mutual Ed25519 TLS 1.3 configuration for Starling's raw-quinn transport.
//!
//! Each Starling node generates an ephemeral self-signed X.509 certificate
//! carrying its long-term Ed25519 identity key (derived from the 32-byte seed).
//! Both client and server verify the peer's certificate via custom rustls
//! verifiers that extract the 32-byte Ed25519 SubjectPublicKeyInfo directly
//! and verify the TLS 1.3 CertificateVerify signature via `ring`. No CA roots,
//! no DNS names, no libp2p-tls ASN.1 extension overhead.

use std::sync::Arc;
use std::time::Duration;

use anyhow::{anyhow, Result};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{IdleTimeout, MtuDiscoveryConfig, TransportConfig};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls13_signature, CryptoProvider};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{DigitallySignedStruct, DistinguishedName, Error as TlsError, SignatureScheme};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use zeroize::Zeroize;

use super::peer_id::PeerId;

/// ALPN for Starling's raw-quinn direct P2P protocol.
pub const STARLING_QUIC_ALPN: &[u8] = b"starling-quic-v1";

/// RFC 8410 Ed25519 PKCS#8 v1 prefix (16 bytes) preceding the 32-byte seed.
const ED25519_PKCS8_PREFIX: [u8; 16] = [
    0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
];

/// OID `1.3.101.112` (id-Ed25519) AlgorithmIdentifier DER sequence.
const ED25519_ALGO_ID_DER: [u8; 7] = [0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70];

/// Long-lived identity material needed to construct server and per-peer client
/// QUIC TLS configs without retaining raw seed bytes on the heap beyond the
/// DER private key rustls requires.
pub struct IdentityTls {
    pub local_peer_id: PeerId,
    pub cert_der: CertificateDer<'static>,
    pub key_der: PrivatePkcs8KeyDer<'static>,
    pub crypto_provider: Arc<CryptoProvider>,
}

impl IdentityTls {
    /// Derive the Ed25519 PeerId and self-signed X.509 certificate from a
    /// 32-byte Ed25519 seed.
    pub fn from_seed(seed: &[u8; 32]) -> Result<Self> {
        let signing = ed25519_dalek::SigningKey::from_bytes(seed);
        let pubkey_bytes = signing.verifying_key().to_bytes();
        let local_peer_id = PeerId::from_ed25519_public(pubkey_bytes);

        let mut pkcs8 = [0u8; 48];
        pkcs8[..16].copy_from_slice(&ED25519_PKCS8_PREFIX);
        pkcs8[16..].copy_from_slice(seed);

        let key_der = PrivatePkcs8KeyDer::from(pkcs8.to_vec());
        pkcs8.zeroize();

        let rcgen_key = rcgen::KeyPair::from_pkcs8_der_and_sign_algo(
            &key_der,
            &rcgen::PKCS_ED25519,
        )
        .map_err(|e| anyhow!("rcgen Ed25519 keypair: {e}"))?;

        let mut params = rcgen::CertificateParams::new(vec!["starling.peer".to_string()])
            .map_err(|e| anyhow!("rcgen params: {e}"))?;
        params.distinguished_name.push(
            rcgen::DnType::CommonName,
            local_peer_id.to_base58(),
        );
        let cert = params
            .self_signed(&rcgen_key)
            .map_err(|e| anyhow!("rcgen self_signed: {e}"))?;
        let cert_der = cert.der().clone();

        // Sanity-check our own SPKI extractor round-trips the Ed25519 key.
        let extracted = extract_ed25519_pubkey_from_cert(&cert_der)
            .map_err(|e| anyhow!("self-cert SPKI check failed: {e}"))?;
        if extracted != pubkey_bytes {
            return Err(anyhow!("self-cert SPKI pubkey mismatch"));
        }

        #[allow(deprecated)]
        let crypto_provider = Arc::new(rustls::crypto::ring::default_provider());
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();

        Ok(Self {
            local_peer_id,
            cert_der,
            key_der,
            crypto_provider,
        })
    }

    pub fn build_server_config(&self) -> Result<quinn::ServerConfig> {
        let client_verifier = Arc::new(StarlingClientCertVerifier {
            crypto_provider: Arc::clone(&self.crypto_provider),
        });
        let mut tls = rustls::ServerConfig::builder_with_provider(Arc::clone(&self.crypto_provider))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| anyhow!("rustls server versions: {e}"))?
            .with_client_cert_verifier(client_verifier)
            .with_single_cert(
                vec![self.cert_der.clone()],
                PrivateKeyDer::Pkcs8(self.key_der.clone_key()),
            )
            .map_err(|e| anyhow!("rustls server cert: {e}"))?;
        tls.alpn_protocols = vec![STARLING_QUIC_ALPN.to_vec()];
        tls.max_early_data_size = 0;

        let quic_crypto = QuicServerConfig::try_from(tls)
            .map_err(|e| anyhow!("QuicServerConfig: {e}"))?;
        let mut server_config = quinn::ServerConfig::with_crypto(Arc::new(quic_crypto));
        server_config.transport_config(Arc::new(build_transport_config()?));
        server_config.migration(true);
        Ok(server_config)
    }

    pub fn build_client_config(&self, expected_peer: PeerId) -> Result<quinn::ClientConfig> {
        let server_verifier = Arc::new(StarlingServerCertVerifier {
            expected_peer,
            crypto_provider: Arc::clone(&self.crypto_provider),
        });
        let mut tls = rustls::ClientConfig::builder_with_provider(Arc::clone(&self.crypto_provider))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|e| anyhow!("rustls client versions: {e}"))?
            .dangerous()
            .with_custom_certificate_verifier(server_verifier)
            .with_client_auth_cert(
                vec![self.cert_der.clone()],
                PrivateKeyDer::Pkcs8(self.key_der.clone_key()),
            )
            .map_err(|e| anyhow!("rustls client auth cert: {e}"))?;
        tls.alpn_protocols = vec![STARLING_QUIC_ALPN.to_vec()];

        let quic_crypto = QuicClientConfig::try_from(tls)
            .map_err(|e| anyhow!("QuicClientConfig: {e}"))?;
        let mut client_config = quinn::ClientConfig::new(Arc::new(quic_crypto));
        client_config.transport_config(Arc::new(build_transport_config()?));
        Ok(client_config)
    }
}

pub fn build_transport_config() -> Result<TransportConfig> {
    let mut transport = TransportConfig::default();
    transport.max_idle_timeout(Some(
        IdleTimeout::try_from(Duration::from_secs(300))
            .map_err(|e| anyhow!("idle timeout: {e}"))?,
    ));
    transport.keep_alive_interval(Some(Duration::from_secs(15)));
    transport.allow_spin(false);
    transport.mtu_discovery_config(Some(MtuDiscoveryConfig::default()));
    Ok(transport)
}

/// Extract the authenticated peer's [`PeerId`] from an established
/// `quinn::Connection`.
pub fn peer_id_from_connection(conn: &quinn::Connection) -> Option<PeerId> {
    let identity = conn.peer_identity()?;
    let certs = identity.downcast::<Vec<CertificateDer<'static>>>().ok()?;
    let leaf = certs.first()?;
    let pk = extract_ed25519_pubkey_from_cert(leaf).ok()?;
    Some(PeerId::from_ed25519_public(pk))
}

// --- Custom rustls Ed25519 certificate verifiers ---

#[derive(Debug)]
struct StarlingServerCertVerifier {
    expected_peer: PeerId,
    crypto_provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for StarlingServerCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let pk = extract_ed25519_pubkey_from_cert(end_entity)?;
        if pk != *self.expected_peer.as_bytes() {
            return Err(TlsError::InvalidCertificate(
                rustls::CertificateError::Other(rustls::OtherError(Arc::new(
                    std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        "peer Ed25519 public key does not match expected PeerId",
                    ),
                ))),
            ));
        }
        Ok(ServerCertVerified::assertion())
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
            &self.crypto_provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }
}

#[derive(Debug)]
struct StarlingClientCertVerifier {
    crypto_provider: Arc<CryptoProvider>,
}

impl ClientCertVerifier for StarlingClientCertVerifier {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _now: UnixTime,
    ) -> Result<ClientCertVerified, TlsError> {
        // Require a valid 32-byte Ed25519 SPKI; TLS 1.3 CertificateVerify
        // proves possession of the matching private key.
        let _pk = extract_ed25519_pubkey_from_cert(end_entity)?;
        Ok(ClientCertVerified::assertion())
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
            &self.crypto_provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ED25519]
    }

    fn client_auth_mandatory(&self) -> bool {
        true
    }
}

// --- Minimal ASN.1 DER parser to extract the Ed25519 SPKI from X.509 cert ---

/// Extract the 32-byte Ed25519 public key from a DER-encoded X.509 certificate's
/// `TBSCertificate.subjectPublicKeyInfo`.
pub fn extract_ed25519_pubkey_from_cert(cert: &CertificateDer<'_>) -> Result<[u8; 32], TlsError> {
    let invalid = || TlsError::InvalidCertificate(rustls::CertificateError::BadEncoding);

    // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    let (cert_body, rest) = read_der_tlv(cert.as_ref(), 0x30).ok_or_else(invalid)?;
    if !rest.is_empty() {
        return Err(invalid());
    }
    // TBSCertificate ::= SEQUENCE { [0] version OPTIONAL, serialNumber, signature,
    //                               issuer, validity, subject, subjectPublicKeyInfo, ... }
    let (mut tbs, _) = read_der_tlv(cert_body, 0x30).ok_or_else(invalid)?;

    // Optional explicit [0] version tag (0xa0).
    if tbs.first() == Some(&0xa0) {
        let (_, r) = read_der_tlv(tbs, 0xa0).ok_or_else(invalid)?;
        tbs = r;
    }
    // Skip serialNumber (INTEGER 0x02), signature (SEQUENCE 0x30),
    // issuer (SEQUENCE 0x30), validity (SEQUENCE 0x30), subject (SEQUENCE 0x30).
    for expected_tag in [0x02u8, 0x30, 0x30, 0x30, 0x30] {
        let (_, r) = read_der_tlv(tbs, expected_tag).ok_or_else(invalid)?;
        tbs = r;
    }

    // SubjectPublicKeyInfo ::= SEQUENCE { algorithm AlgorithmIdentifier, subjectPublicKey BIT STRING }
    let (spki_body, _) = read_der_tlv(tbs, 0x30).ok_or_else(invalid)?;
    if spki_body.len() < ED25519_ALGO_ID_DER.len() {
        return Err(invalid());
    }
    if &spki_body[..ED25519_ALGO_ID_DER.len()] != ED25519_ALGO_ID_DER {
        return Err(TlsError::InvalidCertificate(
            rustls::CertificateError::BadEncoding,
        ));
    }
    let after_algo = &spki_body[ED25519_ALGO_ID_DER.len()..];
    let (bit_string, trailing) = read_der_tlv(after_algo, 0x03).ok_or_else(invalid)?;
    if !trailing.is_empty() || bit_string.len() != 33 || bit_string[0] != 0x00 {
        return Err(invalid());
    }
    let mut pk = [0u8; 32];
    pk.copy_from_slice(&bit_string[1..]);
    Ok(pk)
}

fn read_der_tlv(input: &[u8], expected_tag: u8) -> Option<(&[u8], &[u8])> {
    if *input.first()? != expected_tag {
        return None;
    }
    let b1 = *input.get(1)?;
    let (len, header_len) = if (b1 & 0x80) == 0 {
        (b1 as usize, 2usize)
    } else {
        let num_bytes = (b1 & 0x7f) as usize;
        if num_bytes == 0 || num_bytes > 4 || input.len() < 2 + num_bytes {
            return None;
        }
        let mut len = 0usize;
        for &b in &input[2..2 + num_bytes] {
            len = (len << 8) | (b as usize);
        }
        (len, 2 + num_bytes)
    };
    let end = header_len.checked_add(len)?;
    if input.len() < end {
        return None;
    }
    Some((&input[header_len..end], &input[end..]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_and_verifies_ed25519_cert() {
        let seed = [0x11u8; 32];
        let tls = IdentityTls::from_seed(&seed).unwrap();
        let extracted = extract_ed25519_pubkey_from_cert(&tls.cert_der).unwrap();
        assert_eq!(&extracted, tls.local_peer_id.as_bytes());
        assert!(tls.build_server_config().is_ok());
        assert!(tls.build_client_config(tls.local_peer_id).is_ok());
    }
}
