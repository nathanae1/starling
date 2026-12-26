# Starling

A private, peer-to-peer social feed. No central servers, no ads, no algorithm. E2E encrypted, runs on your phone (with an optional self-hosted Rust relay).

## Key documents

- `pitch.md` — product pitch and positioning
- `UBIQUITOUS_LANGUAGE.md` — shared domain vocabulary and terminology rules
- `TODO.md` — active engineering items and launch checklist
- `plans/starling-architecture.md` — system architecture overview
- `app/app-spec.md` — mobile app architecture and spec
- `app/plans/` — active implementation plans (completed historical plans live in `app/plans/archive/`)
- `protocol/plans/protocol-spec.md` — wire format, crypto, and sync protocol
- `relay/plans/relay-spec.md` — standalone Rust relay specification

## Architecture

- Flutter (Dart) app (`app/starling/`) that acts as both client and server
- Crypto: libsodium via `sodium` Dart package v4 (Ed25519 identity, XChaCha20-Poly1305 feed encryption, BLAKE2b hashing, X25519 DH + `crypto_kdf` with 8-byte contexts `"starfk00"` and `"starsig0"`). MegOLM-shaped per-message keys: each post's AEAD key is derived as `BLAKE2b-256(chainRoot || "starling-msg-key-v1" || u64_be(msgSeq))`. Wire format carries `epoch` + `msg_seq` on every `EncryptedEvent`. Receivers archive prior chain roots in `follow_feed_key_history` so cached content stays decryptable across rotations. Derivation is currently flat (no within-epoch ratchet); a forward-secrecy upgrade swaps the derivation only, no wire change.
- Networking: merged Rust FFI bridge (`app/starling/native/starling_bridge/`) providing embedded Arti (Tor) and `rust-libp2p` (direct IPv6 QUIC WAN, no STUN); bespoke mDNS platform channels for LAN; WebRTC (`flutter_webrtc`) for voice rooms
- Storage: drift over sqlite3mc (SQLite Multiple Ciphers, SQLCipher v4 mode), key passed via `PRAGMA key`. Configured by the sqlite3 native asset hook in pubspec (`hooks.user_defines.sqlite3.source: sqlite3mc`).
- Serialization: CBOR
- On-device HTTP server via shelf
- Optional standalone relay (`relay/`): headless multi-owner zero-knowledge Rust workspace (7 crates, embedded Arti, SQLite, opt-in `str0m` SFU for relay-hosted voice)

## Constraints

- No developer-operated servers, no central backend, no corporation
- No monetization, free forever
- No push notifications
- App store distribution (not sideload-only) — avoid teen-specific marketing for compliance reasons
