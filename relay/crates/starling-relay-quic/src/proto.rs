//! Minimal standards-compliant RFC 9114 (HTTP/3) + RFC 9297 (HTTP Datagrams) +
//! RFC 9298 (MASQUE `CONNECT-UDP`) wire framing, plus `connect-udp-listen`
//! wildcard bind support (`/.well-known/masque/udp/*/*/`) for dual symmetric
//! NAT rendezvous.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use anyhow::{anyhow, bail, Result};
use bytes::{BufMut, Bytes, BytesMut};
use tokio::io::{AsyncRead, AsyncReadExt};

// HTTP/3 unidirectional stream types (RFC 9114 §6.2).
pub const H3_UNI_CONTROL: u64 = 0x00;
pub const H3_UNI_QPACK_ENCODER: u64 = 0x02;
pub const H3_UNI_QPACK_DECODER: u64 = 0x03;

// HTTP/3 frame types (RFC 9114 §7.2).
pub const H3_FRAME_DATA: u64 = 0x00;
pub const H3_FRAME_HEADERS: u64 = 0x01;
pub const H3_FRAME_SETTINGS: u64 = 0x04;

// HTTP/3 SETTINGS identifiers.
pub const SETTINGS_ENABLE_CONNECT_PROTOCOL: u64 = 0x08; // RFC 9220
pub const SETTINGS_H3_DATAGRAM: u64 = 0x33; // RFC 9297

// RFC 9298 DATAGRAM Context IDs.
/// Standard RFC 9298 fixed-target UDP payload context ID.
pub const CONTEXT_ID_FIXED_UDP: u64 = 0x00;
/// Wildcard-bind (`/.well-known/masque/udp/*/*/`) addressed UDP payload context ID.
pub const CONTEXT_ID_ADDRESSED_UDP: u64 = 0x01;

/// RFC 9298 DATAGRAM Capsule type on the request stream.
pub const CAPSULE_TYPE_DATAGRAM: u64 = 0x00;

/// Maximum HTTP/3 HEADERS payload we will buffer (16 KiB).
pub const MAX_HEADERS_LEN: usize = 16 * 1024;

/// Parsed target of a MASQUE `CONNECT-UDP` request path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MasqueTarget {
    /// RFC 9298 fixed target `/.well-known/masque/udp/<host>/<port>/`.
    Fixed(SocketAddr),
    /// Wildcard bind `/.well-known/masque/udp/*/*/` — relay allocates a UDP
    /// socket and returns `proxy-public-address` in the `200 OK` response so
    /// peers behind dual symmetric NATs can rendezvous.
    WildcardBind,
}

// --- QUIC variable-length integer codec (RFC 9000 §16) ---

pub fn encode_varint(val: u64, out: &mut impl BufMut) {
    if val < (1 << 6) {
        out.put_u8(val as u8);
    } else if val < (1 << 14) {
        out.put_u16((val as u16) | 0x4000);
    } else if val < (1 << 30) {
        out.put_u32((val as u32) | 0x8000_0000);
    } else {
        out.put_u64((val & 0x3fff_ffff_ffff_ffff) | 0xc000_0000_0000_0000);
    }
}

pub fn decode_varint(input: &mut &[u8]) -> Result<u64> {
    let Some(&first) = input.first() else {
        bail!("truncated varint");
    };
    let tag = first >> 6;
    let len = 1usize << tag;
    if input.len() < len {
        bail!("truncated varint (need {len}, have {})", input.len());
    }
    let val = match len {
        1 => (first & 0x3f) as u64,
        2 => u16::from_be_bytes([first & 0x3f, input[1]]) as u64,
        4 => u32::from_be_bytes([first & 0x3f, input[1], input[2], input[3]]) as u64,
        8 => u64::from_be_bytes([
            first & 0x3f,
            input[1],
            input[2],
            input[3],
            input[4],
            input[5],
            input[6],
            input[7],
        ]),
        _ => unreachable!(),
    };
    *input = &input[len..];
    Ok(val)
}

pub async fn read_varint<R: AsyncRead + Unpin>(reader: &mut R) -> Result<u64> {
    let mut b0 = [0u8; 1];
    reader.read_exact(&mut b0).await?;
    let len = 1usize << (b0[0] >> 6);
    let mut buf = [0u8; 8];
    buf[0] = b0[0] & 0x3f;
    if len > 1 {
        reader.read_exact(&mut buf[1..len]).await?;
    }
    let val = match len {
        1 => buf[0] as u64,
        2 => u16::from_be_bytes([buf[0], buf[1]]) as u64,
        4 => u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as u64,
        8 => u64::from_be_bytes(buf),
        _ => unreachable!(),
    };
    Ok(val)
}

// --- HTTP/3 frames ---

pub fn encode_h3_frame(frame_type: u64, payload: &[u8]) -> Vec<u8> {
    let mut buf = BytesMut::with_capacity(16 + payload.len());
    encode_varint(frame_type, &mut buf);
    encode_varint(payload.len() as u64, &mut buf);
    buf.put_slice(payload);
    buf.to_vec()
}

pub fn encode_settings_frame() -> Vec<u8> {
    let mut body = BytesMut::new();
    encode_varint(SETTINGS_ENABLE_CONNECT_PROTOCOL, &mut body);
    encode_varint(1, &mut body);
    encode_varint(SETTINGS_H3_DATAGRAM, &mut body);
    encode_varint(1, &mut body);
    encode_h3_frame(H3_FRAME_SETTINGS, &body)
}

pub fn encode_control_stream_init() -> Vec<u8> {
    let mut out = BytesMut::new();
    encode_varint(H3_UNI_CONTROL, &mut out);
    out.put_slice(&encode_settings_frame());
    out.to_vec()
}

// --- Minimal RFC 9204 QPACK literal/static header block codec ---
// Zero dynamic table (`Required Insert Count = 0`, `Delta Base = 0`).
// Encodes headers using RFC 9204 §4.5.6 Literal Field Line With Literal Name
// (pattern `0010 H name_len(3+)` + name + `0 H val_len(7+)` + value, no Huffman)
// so any RFC 9204 QPACK decoder (including h3/quiche/nghttp3/curl) parses it!

pub fn encode_qpack_headers(headers: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::with_capacity(128);
    // Required Insert Count = 0, Sign=0 Delta Base = 0.
    out.push(0x00);
    out.push(0x00);
    for (name, value) in headers {
        let name_bytes = name.as_bytes();
        let val_bytes = value.as_bytes();
        // RFC 9204 §4.5.6: 001 N=0 H=0 | 3-bit prefix integer for name len
        encode_prefixed_int(0x20, 3, name_bytes.len(), &mut out);
        out.extend_from_slice(name_bytes);
        // H=0 | 7-bit prefix integer for value len
        encode_prefixed_int(0x00, 7, val_bytes.len(), &mut out);
        out.extend_from_slice(val_bytes);
    }
    out
}

pub fn decode_qpack_headers(mut block: &[u8]) -> Result<Vec<(String, String)>> {
    if block.len() < 2 {
        bail!("truncated QPACK header block");
    }
    let ric = decode_prefixed_int(8, &mut block)?;
    if ric != 0 {
        bail!("dynamic QPACK table not supported (RIC={ric})");
    }
    let _delta_base = decode_prefixed_int(7, &mut block)?;

    let mut headers = Vec::new();
    while !block.is_empty() {
        let b = block[0];
        if (b & 0x80) != 0 {
            // Indexed Field Line (1 T=static idx(6+))
            let is_static = (b & 0x40) != 0;
            let idx = decode_prefixed_int(6, &mut block)?;
            if !is_static {
                bail!("dynamic QPACK index not supported");
            }
            if let Some((k, v)) = qpack_static_entry(idx) {
                headers.push((k.to_string(), v.to_string()));
            }
        } else if (b & 0x40) != 0 {
            // Literal Field Line With Name Reference (01 N T idx(4+))
            let is_static = (b & 0x10) != 0;
            let idx = decode_prefixed_int(4, &mut block)?;
            if !is_static {
                bail!("dynamic QPACK name ref not supported");
            }
            let val = decode_qpack_string(7, &mut block)?;
            if let Some((k, _)) = qpack_static_entry(idx) {
                headers.push((k.to_string(), val));
            }
        } else if (b & 0x20) != 0 {
            // Literal Field Line With Literal Name (001 N H name_len(3+))
            let name = decode_qpack_string(3, &mut block)?;
            let val = decode_qpack_string(7, &mut block)?;
            headers.push((name.to_ascii_lowercase(), val));
        } else {
            bail!("unsupported QPACK field line prefix 0x{b:02x}");
        }
    }
    Ok(headers)
}

fn encode_prefixed_int(mask: u8, prefix_bits: u8, mut val: usize, out: &mut Vec<u8>) {
    let max_prefix = (1usize << prefix_bits) - 1;
    if val < max_prefix {
        out.push(mask | (val as u8));
    } else {
        out.push(mask | (max_prefix as u8));
        val -= max_prefix;
        while val >= 128 {
            out.push(((val & 0x7f) as u8) | 0x80);
            val >>= 7;
        }
        out.push(val as u8);
    }
}

fn decode_prefixed_int(prefix_bits: u8, input: &mut &[u8]) -> Result<usize> {
    let Some(&first) = input.first() else {
        bail!("truncated QPACK integer");
    };
    *input = &input[1..];
    let max_prefix = (1usize << prefix_bits) - 1;
    let mut val = (first as usize) & max_prefix;
    if val < max_prefix {
        return Ok(val);
    }
    let mut shift = 0u32;
    loop {
        let Some(&b) = input.first() else {
            bail!("truncated QPACK continuation integer");
        };
        *input = &input[1..];
        let add = ((b & 0x7f) as usize)
            .checked_shl(shift)
            .ok_or_else(|| anyhow!("QPACK integer overflow"))?;
        val = val
            .checked_add(add)
            .ok_or_else(|| anyhow!("QPACK integer overflow"))?;
        if (b & 0x80) == 0 {
            return Ok(val);
        }
        shift += 7;
        if shift > 28 {
            bail!("QPACK integer too large");
        }
    }
}

fn decode_qpack_string(prefix_bits: u8, input: &mut &[u8]) -> Result<String> {
    let Some(&first) = input.first() else {
        bail!("truncated QPACK string");
    };
    let huffman_mask = 1u8 << prefix_bits;
    if (first & huffman_mask) != 0 {
        bail!("Huffman-encoded QPACK strings are not supported");
    }
    let len = decode_prefixed_int(prefix_bits, input)?;
    if input.len() < len {
        bail!("truncated QPACK string body");
    }
    let s = std::str::from_utf8(&input[..len])
        .map_err(|e| anyhow!("invalid UTF-8 in QPACK header: {e}"))?
        .to_string();
    *input = &input[len..];
    Ok(s)
}

/// Subset of RFC 9204 Appendix A static table relevant to MASQUE CONNECT-UDP.
fn qpack_static_entry(idx: usize) -> Option<(&'static str, &'static str)> {
    match idx {
        0 => Some((":authority", "")),
        1 => Some((":path", "/")),
        15 => Some((":method", "CONNECT")),
        17 => Some((":method", "GET")),
        20 => Some((":method", "POST")),
        22 => Some((":scheme", "http")),
        23 => Some((":scheme", "https")),
        25 => Some((":status", "200")),
        26 => Some((":status", "304")),
        27 => Some((":status", "404")),
        28 => Some((":status", "503")),
        63 => Some((":status", "100")),
        64 => Some((":status", "204")),
        68 => Some((":status", "400")),
        69 => Some((":status", "403")),
        71 => Some((":status", "500")),
        84 => Some(("authorization", "")),
        _ => None,
    }
}

// --- RFC 9298 path parser ---

/// Parse `/.well-known/masque/udp/<host>/<port>/` or `/.well-known/masque/udp/*/*/`.
pub fn parse_masque_udp_path(path: &str) -> Result<MasqueTarget> {
    const PREFIX: &str = "/.well-known/masque/udp/";
    let rest = path
        .strip_prefix(PREFIX)
        .ok_or_else(|| anyhow!("path must start with {PREFIX}"))?;
    let trimmed = rest.trim_end_matches('/');
    let mut parts = trimmed.split('/');
    let host_raw = parts.next().ok_or_else(|| anyhow!("missing target host"))?;
    let port_raw = parts.next().ok_or_else(|| anyhow!("missing target port"))?;
    if parts.next().is_some() {
        bail!("unexpected trailing segments in MASQUE UDP path");
    }
    if host_raw == "*" && port_raw == "*" {
        return Ok(MasqueTarget::WildcardBind);
    }
    let host_decoded = percent_decode(host_raw)?;
    let ip: IpAddr = host_decoded
        .parse()
        .map_err(|_| anyhow!("target host must be an IP literal, got {host_decoded:?}"))?;
    let port: u16 = port_raw
        .parse()
        .map_err(|_| anyhow!("invalid target port {port_raw:?}"))?;
    if port == 0 {
        bail!("target port must be > 0");
    }
    Ok(MasqueTarget::Fixed(SocketAddr::new(ip, port)))
}

pub fn format_masque_udp_path(target: &MasqueTarget) -> String {
    match target {
        MasqueTarget::WildcardBind => "/.well-known/masque/udp/*/*/".to_string(),
        MasqueTarget::Fixed(addr) => {
            let host = match addr.ip() {
                IpAddr::V4(v4) => v4.to_string(),
                IpAddr::V6(v6) => v6.to_string().replace(':', "%3A"),
            };
            format!("/.well-known/masque/udp/{host}/{}/", addr.port())
        }
    }
}

fn percent_decode(s: &str) -> Result<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                bail!("truncated percent-encoding");
            }
            let hi = hex_nibble(bytes[i + 1])?;
            let lo = hex_nibble(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|e| anyhow!("invalid UTF-8 in path: {e}"))
}

fn hex_nibble(b: u8) -> Result<u8> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        b'A'..=b'F' => Ok(b - b'A' + 10),
        _ => bail!("invalid hex escape byte 0x{b:02x}"),
    }
}

// --- RFC 9297 / 9298 HTTP/3 DATAGRAM framing ---

/// Encode a fixed-target RFC 9298 QUIC DATAGRAM payload:
/// `varint(quarter_stream_id) || varint(0) || udp_payload`.
pub fn encode_fixed_datagram(quarter_stream_id: u64, payload: &[u8]) -> Bytes {
    let mut buf = BytesMut::with_capacity(10 + payload.len());
    encode_varint(quarter_stream_id, &mut buf);
    encode_varint(CONTEXT_ID_FIXED_UDP, &mut buf);
    buf.put_slice(payload);
    buf.freeze()
}

/// Encode a wildcard-bind addressed QUIC DATAGRAM payload:
/// `varint(quarter_stream_id) || varint(1) || ip_ver(4|6) || ip_bytes || port_be16 || udp_payload`.
pub fn encode_addressed_datagram(
    quarter_stream_id: u64,
    peer_addr: SocketAddr,
    payload: &[u8],
) -> Bytes {
    let mut buf = BytesMut::with_capacity(32 + payload.len());
    encode_varint(quarter_stream_id, &mut buf);
    encode_varint(CONTEXT_ID_ADDRESSED_UDP, &mut buf);
    match peer_addr.ip() {
        IpAddr::V4(v4) => {
            buf.put_u8(4);
            buf.put_slice(&v4.octets());
        }
        IpAddr::V6(v6) => {
            buf.put_u8(6);
            buf.put_slice(&v6.octets());
        }
    }
    buf.put_u16(peer_addr.port());
    buf.put_slice(payload);
    buf.freeze()
}

#[derive(Debug, PartialEq, Eq)]
pub enum DecodedDatagram<'a> {
    Fixed {
        quarter_stream_id: u64,
        payload: &'a [u8],
    },
    Addressed {
        quarter_stream_id: u64,
        peer_addr: SocketAddr,
        payload: &'a [u8],
    },
}

pub fn decode_datagram(mut raw: &[u8]) -> Result<DecodedDatagram<'_>> {
    let qsid = decode_varint(&mut raw)?;
    let ctx_id = decode_varint(&mut raw)?;
    match ctx_id {
        CONTEXT_ID_FIXED_UDP => Ok(DecodedDatagram::Fixed {
            quarter_stream_id: qsid,
            payload: raw,
        }),
        CONTEXT_ID_ADDRESSED_UDP => {
            let Some(&ver) = raw.first() else {
                bail!("truncated addressed datagram");
            };
            raw = &raw[1..];
            let ip = match ver {
                4 => {
                    if raw.len() < 6 {
                        bail!("truncated ipv4 addressed datagram");
                    }
                    let octets: [u8; 4] = raw[..4].try_into().unwrap();
                    raw = &raw[4..];
                    IpAddr::V4(Ipv4Addr::from(octets))
                }
                6 => {
                    if raw.len() < 18 {
                        bail!("truncated ipv6 addressed datagram");
                    }
                    let octets: [u8; 16] = raw[..16].try_into().unwrap();
                    raw = &raw[16..];
                    IpAddr::V6(Ipv6Addr::from(octets))
                }
                other => bail!("invalid ip version {other} in addressed datagram"),
            };
            let port = u16::from_be_bytes([raw[0], raw[1]]);
            raw = &raw[2..];
            Ok(DecodedDatagram::Addressed {
                quarter_stream_id: qsid,
                peer_addr: SocketAddr::new(ip, port),
                payload: raw,
            })
        }
        other => bail!("unsupported MASQUE context id {other}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn varint_roundtrip() {
        for v in [0u64, 1, 63, 64, 16383, 16384, (1 << 30) - 1, 1 << 30, 1 << 50] {
            let mut buf = BytesMut::new();
            encode_varint(v, &mut buf);
            let mut slice: &[u8] = &buf;
            assert_eq!(decode_varint(&mut slice).unwrap(), v);
            assert!(slice.is_empty());
        }
    }

    #[test]
    fn qpack_headers_roundtrip() {
        let hdrs = vec![
            (":method", "CONNECT"),
            (":protocol", "connect-udp"),
            (":scheme", "https"),
            (":authority", "relay.example:4433"),
            (":path", "/.well-known/masque/udp/198.51.100.7/4000/"),
            ("capsule-protocol", "?1"),
            ("authorization", "Bearer deadbeef"),
        ];
        let encoded = encode_qpack_headers(&hdrs);
        let decoded = decode_qpack_headers(&encoded).unwrap();
        let expected: Vec<(String, String)> =
            hdrs.into_iter().map(|(k, v)| (k.into(), v.into())).collect();
        assert_eq!(decoded, expected);
    }

    #[test]
    fn masque_path_roundtrip_v4_v6_wildcard() {
        let v4 = MasqueTarget::Fixed("198.51.100.7:4001".parse().unwrap());
        assert_eq!(parse_masque_udp_path(&format_masque_udp_path(&v4)).unwrap(), v4);

        let v6 = MasqueTarget::Fixed("[2001:db8::42]:9000".parse().unwrap());
        let p6 = format_masque_udp_path(&v6);
        assert!(p6.contains("2001%3Adb8%3A%3A42"));
        assert_eq!(parse_masque_udp_path(&p6).unwrap(), v6);

        assert_eq!(
            parse_masque_udp_path("/.well-known/masque/udp/*/*/").unwrap(),
            MasqueTarget::WildcardBind
        );
    }

    #[test]
    fn datagram_roundtrip() {
        let d1 = encode_fixed_datagram(7, b"opaque-quic");
        assert_eq!(
            decode_datagram(&d1).unwrap(),
            DecodedDatagram::Fixed {
                quarter_stream_id: 7,
                payload: b"opaque-quic",
            }
        );

        let peer: SocketAddr = "203.0.113.9:51820".parse().unwrap();
        let d2 = encode_addressed_datagram(3, peer, b"hello-nat");
        assert_eq!(
            decode_datagram(&d2).unwrap(),
            DecodedDatagram::Addressed {
                quarter_stream_id: 3,
                peer_addr: peer,
                payload: b"hello-nat",
            }
        );
    }
}
