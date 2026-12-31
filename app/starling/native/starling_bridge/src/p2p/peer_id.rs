//! PeerId representation backed by a raw 32-byte Ed25519 public key.
//!
//! Wire-compatible with libp2p's Ed25519 identity-multihash PeerId encoding
//! (`12D3KooW...`, 38 bytes: `[0x00, 0x24, 0x08, 0x01, 0x12, 0x20, <32-byte pk>]`)
//! without pulling in any `libp2p` dependency.

use std::fmt;
use std::str::FromStr;

/// Prefix of a protobuf-encoded libp2p Ed25519 PublicKey wrapped in an
/// identity multihash (code=0x00, len=36=0x24; proto field 1 varint 1 = Ed25519;
/// proto field 2 bytes len 32).
const ED25519_MULTIHASH_PREFIX: [u8; 6] = [0x00, 0x24, 0x08, 0x01, 0x12, 0x20];

/// A Starling peer's Ed25519 public-key identity.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct PeerId([u8; 32]);

impl PeerId {
    pub fn from_ed25519_public(bytes: [u8; 32]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// Base58-encoded Ed25519 identity multihash (`12D3KooW...`), identical to
    /// what `libp2p::PeerId::to_base58()` produced for the same Ed25519 key.
    pub fn to_base58(&self) -> String {
        let mut raw = [0u8; 38];
        raw[..6].copy_from_slice(&ED25519_MULTIHASH_PREFIX);
        raw[6..].copy_from_slice(&self.0);
        bs58::encode(raw).into_string()
    }
}

impl fmt::Display for PeerId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_base58())
    }
}

impl fmt::Debug for PeerId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "PeerId({})", self.to_base58())
    }
}

impl FromStr for PeerId {
    type Err = String;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        // Primary format: base58-encoded 38-byte Ed25519 identity multihash.
        if let Ok(decoded) = bs58::decode(s).into_vec() {
            if decoded.len() == 38 && decoded[..6] == ED25519_MULTIHASH_PREFIX {
                let mut pk = [0u8; 32];
                pk.copy_from_slice(&decoded[6..]);
                return Ok(Self(pk));
            }
            if decoded.len() == 32 {
                let mut pk = [0u8; 32];
                pk.copy_from_slice(&decoded);
                return Ok(Self(pk));
            }
        }
        // Fallback: 64-char hex Ed25519 pubkey.
        if s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()) {
            let mut pk = [0u8; 32];
            for i in 0..32 {
                pk[i] = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16)
                    .map_err(|_| format!("invalid hex peer id: {s}"))?;
            }
            return Ok(Self(pk));
        }
        Err(format!("invalid Ed25519 peer id: {s}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_base58_multihash() {
        let key = [0x42u8; 32];
        let pid = PeerId::from_ed25519_public(key);
        let b58 = pid.to_base58();
        assert!(b58.starts_with("12D3KooW"), "got {b58}");
        let parsed: PeerId = b58.parse().unwrap();
        assert_eq!(parsed, pid);
        assert_eq!(parsed.as_bytes(), &key);
    }

    #[test]
    fn rejects_garbage() {
        assert!("not-a-peer-id!".parse::<PeerId>().is_err());
        assert!("".parse::<PeerId>().is_err());
    }
}
