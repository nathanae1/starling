# Starling

A private, peer-to-peer social feed. No central servers, no ads, no algorithm. End-to-end encrypted, runs on your phone.

**Home:** [starlingsocial.org](https://starlingsocial.org) *(site coming soon)*
**Contact:** `hello@starlingsocial.org` · **Security:** `security@starlingsocial.org` · **Support:** `support@starlingsocial.org`

Starling is a social feed for your real friends. You post photos and captions; the people you've added see them in chronological order. There is no explore page, no suggested users, no infinite scroll, and no company between you and your friends. Your posts live on your phone, encrypted, and sync directly to your friends' phones over LAN, direct IPv6/QUIC (`libp2p`), or Tor — with an optional self-hosted relay for 24/7 availability.

See [`pitch.md`](pitch.md) for the product positioning.

## Status

Pre-1.0. Both the Flutter app ([`app/starling/`](app/starling/)) and the optional standalone Rust relay ([`relay/`](relay/)) are built and tested. Core feed, LAN/direct/Tor sync, key rotation, background sync, relay store-and-forward, and mesh voice rooms are implemented (chatrooms are implemented behind `kChatroomsEnabled = false`). Active work is tracked in [`app/plans/20-relay-hosted-voice.md`](app/plans/20-relay-hosted-voice.md) (relay-hosted SFU voice client) and [`TODO.md`](TODO.md).

## How it works

- **Identity**: Ed25519 keypair generated on first launch, backed up by a recovery phrase. No accounts, no usernames, no central registry.
- **Encryption**: Posts and media are encrypted with a per-author feed key (XChaCha20-Poly1305). Per-message keys are derived MegOLM-style from a chain root — `BLAKE2b-256(chainRoot || "starling-msg-key-v1" || u64_be(msg_seq))` — so forward-secrecy upgrades require only changing the derivation, not the wire format. Feed keys are shared with followers via X25519 Diffie-Hellman.
- **Networking**: Each device runs a small HTTP server (Dart `shelf`). Peers connect over LAN (mDNS), direct IPv6/QUIC (`rust-libp2p`), Tor onion services (embedded Arti), or an optional self-hosted relay — all native networking lives in a single Rust FFI crate (`app/starling/native/starling_bridge/`).
- **Storage**: Drift over SQLite Multiple Ciphers (SQLCipher v4 mode), with the key in the OS keychain.
- **Sync**: Async. On app open, the client builds a want-list, exchanges manifests with reachable peers, and pulls missing events. Media is lazy-loaded.

For the system-level overview, see [`plans/starling-architecture.md`](plans/starling-architecture.md). The wire format lives in [`protocol/plans/protocol-spec.md`](protocol/plans/protocol-spec.md).

## Repository layout

```
app/
  app-spec.md                Architecture and responsibilities for the mobile app
  plans/                     Active implementation plans (`archive/` holds completed plans 01–19)
  starling/                  The Flutter app itself (Dart + native FFI)
    lib/                     Dart sources (services, screens, providers, …)
    native/starling_bridge/  Merged Rust FFI crate (Arti for Tor + rust-libp2p)
plans/
  starling-architecture.md   System-level architecture
protocol/plans/
  protocol-spec.md           Wire format, event model, envelope, sync protocol
relay/
  README.md                  Standalone Rust relay build & deploy guide
  crates/                    7-crate Rust workspace (Arti, SQLite, HTTP, admin, SFU voice)
  plans/relay-spec.md        Standalone relay specification
pitch.md                     Product pitch and positioning
TODO.md                      Active engineering items and release checklist
UBIQUITOUS_LANGUAGE.md       Shared domain vocabulary
AGENTS.md                    Project notes for AI coding agents (`CLAUDE.md` symlinks here)
```

## Building the app

Prerequisites:

- Dart SDK `^3.12.0-0` / Flutter `3.44+` (matching `app/starling/pubspec.yaml`)
- Xcode (iOS 26+ deployment target) and/or Android SDK with NDK r28.2 (the `starling_bridge` Rust crate is built with NDK r28.2 for 16 KB page-size alignment)
- Rust toolchain (for the `starling_bridge` native library and `relay/`)

```bash
cd app/starling
flutter pub get
flutter run
```

The `sqlite3` native asset hook in `pubspec.yaml` selects the `sqlite3mc` (SQLite Multiple Ciphers) build automatically.

To build and test the standalone Rust relay, see [`relay/README.md`](relay/README.md).

## Design principles

1. **No developer-operated infrastructure.** No relays, no push proxies, no signaling servers run by the project.
2. **Free forever.** No monetization, no paid tiers, no managed hosting. Public good, not a business.
3. **The crypto is invisible.** Users never see a key or a signature — they see friends and posts.
4. **Async by design.** Posts arrive when friends are around. The slower pace is the product.
5. **Self-hosting is a gradient.** Phone-to-phone by default; optional standalone Rust relay for 24/7 availability (and larger voice calls). Each level adds availability, not lock-in.

## Tech stack

- **App**: Flutter (Dart), Riverpod for state, `go_router` for navigation
- **Crypto**: libsodium via the `sodium` Dart package (v4)
- **Storage**: `drift` over `sqlite3mc`
- **HTTP server**: `shelf` + `shelf_router`
- **Tor & direct WAN**: Arti (Tor) + `rust-libp2p` via a merged Rust FFI bridge in `app/starling/native/starling_bridge/`
- **Voice**: WebRTC via `flutter_webrtc` (serverless mesh, plus opt-in relay SFU via `str0m`)
- **mDNS**: Bespoke platform channel (NWBrowser/NWListener on iOS, NsdManager on Android)
- **QR**: Bespoke AVFoundation/CameraX scanner, `qr_flutter` for rendering
- **Serialization**: CBOR
- **Standalone relay**: Rust workspace (`relay/`), SQLite, embedded Arti, `str0m` SFU

## License

Licensed under either of:

- Apache License, Version 2.0 ([`LICENSE-APACHE`](LICENSE-APACHE) or https://www.apache.org/licenses/LICENSE-2.0)
- MIT license ([`LICENSE-MIT`](LICENSE-MIT) or https://opensource.org/licenses/MIT)

at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Starling by you, as defined in the Apache-2.0 license, shall be dual licensed as above, without any additional terms or conditions.
