//! Minimal binary multiaddr codec for `/ip4/.../udp/.../quic-v1` and
//! `/ip6/.../udp/.../quic-v1` endpoints.
//!
//! Preserves wire compatibility with Dart's CBOR multiaddr lists (signaling,
//! `lp_observed_addrs`, `lp_add_observed_addr`, `lp_dial_direct`) without
//! depending on `libp2p` or `multiaddr`.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

// Multicodec protocol codes.
const PROTO_IP4: u64 = 4;
const PROTO_IP6: u64 = 41;
const PROTO_UDP: u64 = 273;
const PROTO_P2P: u64 = 421;
const PROTO_QUIC: u64 = 460;
const PROTO_QUIC_V1: u64 = 461;

/// Canonical QUIC endpoint represented in binary multiaddr form.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Multiaddr {
    addr: SocketAddr,
    raw: Vec<u8>,
}

impl Multiaddr {
    /// Construct `/ip4/<ip>/udp/<port>/quic-v1` or `/ip6/<ip>/udp/<port>/quic-v1`.
    pub fn from_socket_addr(addr: SocketAddr) -> Self {
        let mut raw = Vec::with_capacity(24);
        match addr.ip() {
            IpAddr::V4(ip) => {
                write_uvarint(PROTO_IP4, &mut raw);
                raw.extend_from_slice(&ip.octets());
            }
            IpAddr::V6(ip) => {
                write_uvarint(PROTO_IP6, &mut raw);
                raw.extend_from_slice(&ip.octets());
            }
        }
        write_uvarint(PROTO_UDP, &mut raw);
        raw.extend_from_slice(&addr.port().to_be_bytes());
        write_uvarint(PROTO_QUIC_V1, &mut raw);
        Self { addr, raw }
    }

    /// Decode a binary multiaddr containing an IPv4 or IPv6 address and a UDP
    /// port (with optional `/quic`, `/quic-v1`, or `/p2p/<id>` suffix).
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, String> {
        let mut rest = bytes;
        let mut ip: Option<IpAddr> = None;
        let mut port: Option<u16> = None;

        while !rest.is_empty() {
            let code = read_uvarint(&mut rest)?;
            match code {
                PROTO_IP4 => {
                    if rest.len() < 4 {
                        return Err("truncated ip4 multiaddr".into());
                    }
                    let octets: [u8; 4] = rest[..4].try_into().unwrap();
                    rest = &rest[4..];
                    ip = Some(IpAddr::V4(Ipv4Addr::from(octets)));
                }
                PROTO_IP6 => {
                    if rest.len() < 16 {
                        return Err("truncated ip6 multiaddr".into());
                    }
                    let octets: [u8; 16] = rest[..16].try_into().unwrap();
                    rest = &rest[16..];
                    ip = Some(IpAddr::V6(Ipv6Addr::from(octets)));
                }
                PROTO_UDP => {
                    if rest.len() < 2 {
                        return Err("truncated udp multiaddr".into());
                    }
                    port = Some(u16::from_be_bytes([rest[0], rest[1]]));
                    rest = &rest[2..];
                }
                PROTO_QUIC | PROTO_QUIC_V1 => {
                    // Zero-length protocol markers.
                }
                PROTO_P2P => {
                    let len = read_uvarint(&mut rest)? as usize;
                    if rest.len() < len {
                        return Err("truncated p2p multiaddr component".into());
                    }
                    rest = &rest[len..];
                }
                other => {
                    return Err(format!("unsupported multiaddr protocol code {other}"));
                }
            }
        }

        let ip = ip.ok_or_else(|| "multiaddr missing ip4/ip6".to_string())?;
        let port = port.ok_or_else(|| "multiaddr missing udp port".to_string())?;
        let addr = SocketAddr::new(ip, port);
        Ok(Self::from_socket_addr(addr))
    }

    pub fn socket_addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn to_vec(&self) -> Vec<u8> {
        self.raw.clone()
    }

    /// True if a peer could in principle reach us by dialing this address.
    /// Rejects unspecified (`0.0.0.0`, `::`), loopback (`127/8`, `::1`), and
    /// link-local (`169.254/16`, `fe80::/10`). Keeps LAN-private v4 and ULA v6.
    pub fn is_routable(&self) -> bool {
        match self.addr.ip() {
            IpAddr::V4(a) => !(a.is_unspecified() || a.is_loopback() || a.is_link_local()),
            IpAddr::V6(a) => !(a.is_unspecified() || a.is_loopback() || a.is_unicast_link_local()),
        }
    }
}

fn write_uvarint(mut v: u64, out: &mut Vec<u8>) {
    loop {
        let mut b = (v & 0x7f) as u8;
        v >>= 7;
        if v != 0 {
            b |= 0x80;
        }
        out.push(b);
        if v == 0 {
            break;
        }
    }
}

fn read_uvarint(input: &mut &[u8]) -> Result<u64, String> {
    let mut val: u64 = 0;
    let mut shift: u32 = 0;
    for i in 0..10 {
        let Some(&b) = input.get(i) else {
            return Err("truncated varint in multiaddr".into());
        };
        val |= ((b & 0x7f) as u64)
            .checked_shl(shift)
            .ok_or_else(|| "varint overflow in multiaddr".to_string())?;
        if (b & 0x80) == 0 {
            *input = &input[i + 1..];
            return Ok(val);
        }
        shift += 7;
    }
    Err("unterminated varint in multiaddr".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_v4_and_v6() {
        let v4: SocketAddr = "192.168.1.42:4001".parse().unwrap();
        let ma4 = Multiaddr::from_socket_addr(v4);
        assert!(ma4.is_routable());
        let parsed4 = Multiaddr::from_bytes(&ma4.to_vec()).unwrap();
        assert_eq!(parsed4.socket_addr(), v4);

        let v6: SocketAddr = "[2001:db8::1]:9000".parse().unwrap();
        let ma6 = Multiaddr::from_socket_addr(v6);
        assert!(ma6.is_routable());
        let parsed6 = Multiaddr::from_bytes(&ma6.to_vec()).unwrap();
        assert_eq!(parsed6.socket_addr(), v6);
    }

    #[test]
    fn routability_filters() {
        assert!(!Multiaddr::from_socket_addr("0.0.0.0:1234".parse().unwrap()).is_routable());
        assert!(!Multiaddr::from_socket_addr("127.0.0.1:1234".parse().unwrap()).is_routable());
        assert!(!Multiaddr::from_socket_addr("169.254.1.1:1234".parse().unwrap()).is_routable());
        assert!(!Multiaddr::from_socket_addr("[::]:1234".parse().unwrap()).is_routable());
        assert!(!Multiaddr::from_socket_addr("[::1]:1234".parse().unwrap()).is_routable());
        assert!(!Multiaddr::from_socket_addr("[fe80::1]:1234".parse().unwrap()).is_routable());
        assert!(Multiaddr::from_socket_addr("10.0.0.5:1234".parse().unwrap()).is_routable());
        assert!(Multiaddr::from_socket_addr("[fd00::1]:1234".parse().unwrap()).is_routable());
    }
}
