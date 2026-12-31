//! Owner-scoped bearer-token authentication, SSRF target filtering, and
//! per-session token-bucket rate limiting for the blind QUIC relay.
//!
//! Ensures the MASQUE `CONNECT-UDP` proxy can NEVER be abused as an open
//! public proxy or LAN/loopback SSRF pivot.

use std::collections::{HashMap, HashSet};
use std::net::IpAddr;
use std::time::Instant;

use subtle::ConstantTimeEq;

/// Owner-scoped registry of BLAKE2b-256 hashes of authorized bearer tokens.
/// Plaintext tokens are never retained on the relay.
#[derive(Default)]
pub struct TokenRegistry {
    by_owner: HashMap<[u8; 32], HashSet<[u8; 32]>>,
}

impl TokenRegistry {
    /// Register a single token hash for `owner_pubkey`.
    pub fn add_token_hash(&mut self, owner_pubkey: [u8; 32], token_hash: [u8; 32]) {
        self.by_owner
            .entry(owner_pubkey)
            .or_default()
            .insert(token_hash);
    }

    /// Replace all registered token hashes for `owner_pubkey`.
    pub fn replace_owner_tokens(&mut self, owner_pubkey: [u8; 32], hashes: Vec<[u8; 32]>) {
        if hashes.is_empty() {
            self.by_owner.remove(&owner_pubkey);
        } else {
            self.by_owner
                .insert(owner_pubkey, hashes.into_iter().collect());
        }
    }

    /// Remove all tokens for an unpaired owner.
    pub fn drop_owner(&mut self, owner_pubkey: &[u8; 32]) {
        self.by_owner.remove(owner_pubkey);
    }

    /// Constant-time verify a raw bearer token string (hex or arbitrary UTF-8)
    /// against registered owner token hashes. Returns the matching owner pubkey.
    pub fn verify_token(&self, raw_token: &[u8]) -> Option<[u8; 32]> {
        if raw_token.is_empty() {
            return None;
        }
        let candidate = starling_wire::blake2b256(raw_token);
        // Also support hex-encoded 32-byte tokens transparently.
        let decoded_candidate = std::str::from_utf8(raw_token)
            .ok()
            .and_then(|s| hex::decode(s).ok())
            .filter(|b| b.len() == 32)
            .map(|b| starling_wire::blake2b256(&b));

        let mut matched: Option<[u8; 32]> = None;
        for (owner, hashes) in &self.by_owner {
            for h in hashes {
                let mut hit = h.ct_eq(&candidate);
                if let Some(ref dc) = decoded_candidate {
                    hit |= h.ct_eq(dc);
                }
                if bool::from(hit) {
                    matched = Some(*owner);
                }
            }
        }
        matched
    }
}

/// Derive a deterministic per-owner default QUIC relay bearer token hash from
/// `(relay_secret, owner_pubkey)` so a newly paired owner immediately gets an
/// owner-scoped token without extra DB schema churn (and can also rotate via
/// `replace_owner_tokens`).
pub fn derive_owner_relay_token(relay_secret: &[u8; 32], owner_pubkey: &[u8; 32]) -> [u8; 32] {
    let mut preimage = Vec::with_capacity(24 + 32 + 32);
    preimage.extend_from_slice(b"starling-masque-token-v1");
    preimage.extend_from_slice(relay_secret);
    preimage.extend_from_slice(owner_pubkey);
    starling_wire::blake2b256(&preimage)
}

/// Reject non-public target IPs by default (prevents SSRF into localhost,
/// metadata endpoints, or operator LANs). Tests can pass `allow_private = true`.
pub fn is_allowed_target_ip(ip: IpAddr, allow_private: bool) -> bool {
    if allow_private {
        return !ip.is_unspecified() && !ip.is_multicast();
    }
    match ip {
        IpAddr::V4(v4) => {
            !(v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || v4.is_multicast()
                // CGNAT 100.64.0.0/10
                || (v4.octets()[0] == 100 && (v4.octets()[1] & 0xc0) == 64))
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_allowed_target_ip(IpAddr::V4(v4), allow_private);
            }
            !(v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || v6.is_unicast_link_local()
                || v6.is_unique_local())
        }
    }
}

/// Token-bucket byte-rate limiter per CONNECT-UDP session.
pub struct ByteRateLimiter {
    rate_bytes_per_sec: f64,
    burst_bytes: f64,
    tokens: f64,
    last_refill: Instant,
}

impl ByteRateLimiter {
    pub fn new(bytes_per_sec: u64) -> Self {
        let rate = (bytes_per_sec.max(1024)) as f64;
        // Allow up to 0.5s burst (minimum 64 KiB for QUIC handshakes/MTUs).
        let burst = (rate * 0.5).max(65_536.0);
        Self {
            rate_bytes_per_sec: rate,
            burst_bytes: burst,
            tokens: burst,
            last_refill: Instant::now(),
        }
    }

    /// Consume `bytes` from the bucket. Returns `false` if the session has
    /// exceeded its rate limit and the packet should be dropped.
    pub fn allow(&mut self, bytes: usize) -> bool {
        let now = Instant::now();
        let elapsed = now.duration_since(self.last_refill).as_secs_f64();
        self.last_refill = now;
        self.tokens = (self.tokens + elapsed * self.rate_bytes_per_sec).min(self.burst_bytes);
        let cost = bytes as f64;
        if self.tokens >= cost {
            self.tokens -= cost;
            true
        } else {
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_registry_verifies_and_revokes() {
        let mut reg = TokenRegistry::default();
        let owner = [0x11u8; 32];
        let raw_token = [0xab; 32];
        let hash = starling_wire::blake2b256(&raw_token);
        reg.add_token_hash(owner, hash);

        assert_eq!(reg.verify_token(&raw_token), Some(owner));
        assert_eq!(reg.verify_token(hex::encode(raw_token).as_bytes()), Some(owner));
        assert_eq!(reg.verify_token(b"wrong-token"), None);

        reg.drop_owner(&owner);
        assert_eq!(reg.verify_token(&raw_token), None);
    }

    #[test]
    fn ssrf_filter_blocks_private_and_loopback() {
        assert!(!is_allowed_target_ip("127.0.0.1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("10.0.0.1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("192.168.1.1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("169.254.169.254".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("100.64.0.1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("::1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("fe80::1".parse().unwrap(), false));
        assert!(!is_allowed_target_ip("fd00::1".parse().unwrap(), false));
        assert!(is_allowed_target_ip("1.1.1.1".parse().unwrap(), false));
        assert!(is_allowed_target_ip("2606:4700:4700::1111".parse().unwrap(), false));
        assert!(is_allowed_target_ip("127.0.0.1".parse().unwrap(), true));
    }

    #[test]
    fn rate_limiter_drops_excess_burst() {
        let mut limiter = ByteRateLimiter::new(100_000); // 100 KB/s, 64 KiB burst
        assert!(limiter.allow(60_000));
        assert!(!limiter.allow(20_000));
    }
}
