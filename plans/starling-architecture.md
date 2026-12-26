# Starling — Private Social for Your Real Friends

## Context

Starling is a peer-to-peer social feed app where your data never touches a server you don't control. No accounts, no algorithms, no ads, no corporation between you and your friends. Every photo, every post, every reaction lives on the devices of the people in the conversation — and nowhere else.

Starling is the first product in a broader vision: a platform that makes self-hosting normal. Today it's a social feed. Tomorrow it's messaging, media, and more — all built on the same identity and networking primitives, all owned by the user.

**Target audience**: People who are tired of algorithmic social media and want a private space with their real friends. Not people who care about cryptography — people who care about not being monetized. The crypto is invisible; the experience is what matters.

**Positioning**: Favs and BeReal proved that "close friends, no algorithm" resonates. But they're centralized, VC-funded, and will eventually decay (BeReal already has ads). Manyverse proved P2P social works technically, but nobody uses it because the UX is brutal. Starling sits in the gap: P2P architecture with consumer-grade UX. Your data stays yours not because of a privacy policy that can change, but because of math that can't.

## Design Principles

1. **No developer-operated infrastructure.** Starling the project runs zero servers. Not relays, not push proxies, not signaling servers. Every piece of infrastructure is on a device the user owns.
2. **Free forever.** No monetization, no paid tiers, no managed hosting. This is a public good, not a business.
3. **The crypto is invisible.** Users never see a key, a hash, or a signature. They see friends, posts, and photos. The encryption is load-bearing but silent.
4. **Async by design.** Posts arrive when your friends are around, not instantly. This isn't a bug — it's a deliberate departure from addictive, always-on social media. The slower pace is the product.
5. **Self-hosting is a gradient, not a prerequisite.** The app works phone-to-phone with zero setup. Running the optional standalone Rust relay on a Raspberry Pi, home server, NAS, or VPS gives 24/7 availability (and hosts larger voice calls). Each step gives more availability, not lock-in.

## Architecture Overview

### Identity

- **Ed25519 keypair** generated on device at first launch
- Public key = identity, displayed as a short base32 string (e.g., `starling:a3kx9m...`)
- Profile data (display name, bio, avatar) is a signed event, same as any other content
- Key backup via a 24-word BIP-39 **recovery phrase** (framed in plain language, not crypto jargon)
- No usernames, no central registry, no accounts

### Encryption

All content is encrypted before it leaves your device. There is no plaintext path.

**Key hierarchy:**
```
Identity Key (Ed25519)
  +-- X25519 conversion (for key exchange with followers)
  +-- Feed Key (XChaCha20-Poly1305 symmetric key)
       +-- encrypts all your events + media
```

- **Feed key**: A symmetric key you generate. Each post's AEAD key is derived MegOLM-style from the epoch chain root and sequence number (`BLAKE2b-256(chainRoot || "starling-msg-key-v1" || u64_be(msg_seq))`). Feed keys are shared with each follower individually via X25519 Diffie-Hellman + `crypto_kdf` (context `"starfk00"`), and rotated to a fresh random key when a follower is removed.
- **At rest on device**: Local SQLite DB encrypted via `sqlite3mc` (SQLCipher v4 mode). Media files encrypted with a device-local key stored in OS keychain.
- **In transit**: Content payloads are E2E encrypted. LAN connections expose HTTP metadata (request paths, timing) to local network observers — accepted trade-off for LAN simplicity. Tor connections are fully private.
- **On relay (if configured)**: Relay stores encrypted blobs it cannot decrypt. It sees only: pubkey, timestamps, blob sizes.

### Content Model

Everything is a **signed-then-encrypted event**:

```
Event (plaintext, before encryption) {
  version:    date-based protocol version (e.g., "2026-04-28")
  id:         blake2b_256(version + pubkey + created_at + kind + ref + content + media + extensions)
  pubkey:     creator's Ed25519 public key
  created_at: unix timestamp
  kind:       1=post, 2=profile, 3=follow_list, 4=comment, 5=like, 6=delete, 100-103=chatrooms (open enum — see protocol spec)
  ref:        optional reference to another event id
  content:    kind-specific payload
  media:      [{ hash, mime_type, size }]
  extensions: Map<string, bytes> (empty map if none — included in ID hash and signature)
  sig:        Ed25519 signature over id
}

EncryptedEvent (what gets stored in Envelopes) {
  pubkey:     creator's public key (plaintext, needed for routing)
  created_at: unix timestamp (plaintext, needed for sync)
  epoch:      feed key epoch number
  msg_seq:    per-message key sequence within the epoch
  nonce:      random 24 bytes (unique per event)
  payload:    XChaCha20-Poly1305(msg_key, nonce, serialized Event)
}

Envelope (what transports actually move) {
  version:    protocol version
  items:      [EnvelopeItem { type, payload, extensions }]
  extensions: Map<string, bytes> (untrusted — see protocol spec trust model)
}
```

Sign first, then encrypt. Followers decrypt, then verify signature. Media blobs encrypted separately with the same feed key, each with a random nonce.

### Networking — Tiered Connectivity

**Tier 1 — LAN (fastest, zero config):**
- Phone runs a lightweight HTTP server (`shelf`) on a high port
- Discoverable via mDNS/Bonjour (`_starling._tcp`) on the local network
- Direct device-to-device sync, sub-second latency
- Perfect for syncing with friends at home or hanging out

**Tier 2 — Direct WAN (`libp2p-direct`, fast, best-effort):**
- Merged Rust FFI bridge (`starling_bridge`) embeds `rust-libp2p` (QUIC + Noise + yamux) with local `if-watch` interface enumeration
- Peers signal their global IPv6 QUIC multiaddrs over the pairwise-encrypted Tor signaling channel (`WsSignalingService`)
- No STUN servers and no DCUtR hole-punching — zero external infrastructure
- If direct IPv6 QUIC succeeds: sync flows directly with low latency
- If either side lacks global IPv6 or carrier firewall drops inbound UDP: seamlessly falls back to Tor

**Tier 3 — Tor phone-to-phone (universal fallback):**
- Phone creates a Tor onion service via embedded Arti (inside `starling_bridge`)
- `.onion` address is stable and included in the connection card
- 3–5 second latency per request — acceptable for async feed sync
- Onion service runs in foreground (iOS) or via opt-in foreground service (Android)

**Tier 4 — Standalone Relay (optional 24/7 fallback):**
- If an Owner pairs a self-hosted Rust relay (`relay/`), the relay's per-Owner `.onion` is added to their Connection Card
- Followers prefer phone-to-phone paths (LAN > `libp2p-direct` > Tor) and fall back to the relay `.onion` only when the phone is asleep or offline

**Connection card** (encoded in QR codes / shareable links):
```
{
  pubkey: "ed25519_public_key",
  endpoints: [
    { type: "onion", address: "abc123...xyz.onion" },
    { type: "relay", address: "relay456...xyz.onion" }  // only if relay configured
  ],
  capabilities: ["pairwise-v1", "libp2p-direct-v1"]
}
```

### Sync Model

Starling is an **async social feed**, not a real-time messenger. Content propagates through direct peer connections. You don't need any peer to be online right now — you need them to have been online at some point since the content was posted, overlapping with another peer who had it.

**On app open:**
1. Build want list: for each followed pubkey, what events are we missing in the sync window (default 30 days)?
2. Discover peers: mDNS scan (LAN) + connection card endpoints for followed accounts
3. Exchange manifests with reachable peers: lightweight list of event IDs
4. Pull missing events from fastest available source (`LAN > libp2p-direct > Tor > relay`)
5. Decrypt, verify signatures, store locally
6. Our device now serves this content to other peers who ask

**Each device only stores:**
- Your own content (permanent, you are the source of truth)
- Content from groups/people you follow (your copy of the conversation, subject to retention policy)

**Media**: Fetched lazily when a post scrolls into view. Any peer that has a copy can serve it.

### Discovery & Following

- **QR code**: Scan in person — adds their connection card to your follow list
- **Invite link**: `starling://connect?card={base64url}` — tap to follow, one step
- **No global search, no explore page, no algorithmic feed, no suggested friends**
- You find people the way you find phone numbers — someone gives you theirs

**Follow handshake:**
1. Alice scans Bob's QR or taps his invite link
2. Alice sends a follow request to Bob's endpoint (including her pubkey + encrypted return endpoints)
3. Bob accepts on his device — encrypts his feed key for Alice using X25519 DH and sends it back
4. Alice can now decrypt Bob's posts
5. Mutual follows require both sides to initiate

### Data Ownership

- All your data lives on your phone (and optionally your relay)
- You can export everything as a signed bundle at any time
- Deleting the app = deleting your data (unless backed up)
- Followers have cached copies of posts they've synced — this is by design (you shared it with them)
- You can publish a "delete" event that well-behaved clients honor, but you can't force deletion from someone else's device (same as real life)

## Self-Hosting Gradient

Starling works phone-to-phone with zero infrastructure. Availability (and voice call capacity) improves when you add infrastructure you control:

**Level 0 — Phones only (default):**
Content syncs when your phone and your friends' phones are online at the same time. Works great when you're physically together or both active. Content may be delayed when nobody with it is online. Voice rooms run as a serverless WebRTC mesh (up to 4 participants).

**Level 1 — Standalone relay (Rust binary):**
For self-hosters: a headless multi-owner Rust binary (`relay/`) that runs on a Raspberry Pi, a NAS, a VPS, or a Proxmox LXC container. Reachable per-Owner via Tor onion (zero-knowledge — stores encrypted blobs, can't read them), with an optional clearnet-UDP SFU (`[voice] enabled = true`) that hosts E2E-encrypted voice rooms beyond the 4-person phone mesh cap. *(An earlier spare-device phone relay tier was abandoned in favor of shipping the standalone Rust relay directly.)*

Each level adds availability, not lock-in. The app is fully functional at Level 0.

## The Broader Vision

Starling is the steel thread. The identity system, encryption, P2P networking, and self-hosting patterns it establishes are the foundation for a larger ecosystem:

- **Social feed** (Starling v1) — photos and posts with your real friends
- **Voice & rooms** — serverless WebRTC voice rooms (mesh) and durable group chatrooms, with opt-in relay SFU scaling
- **Messaging** — direct messages built on the same identity and pairwise crypto layer
- **Media sharing** — longer-form content, video
- **And beyond** — each new capability is a module on the same identity and networking layer

The goal is to make self-hosting normal by starting with something people actually want to use, not something they have to be convinced to care about.

## Tech Stack

- **Mobile app**: Flutter (single codebase, iOS + Android)
- **On-device server**: Dart `shelf` + `shelf_router` + `shelf_web_socket`
- **Local storage**: `drift` over `sqlite3mc` (SQLCipher v4 mode via Dart native asset hook)
- **Crypto**: libsodium via `sodium` Dart package (v4, uses Dart native asset build hooks)
- **Tor & direct WAN**: Arti (Tor) + `rust-libp2p` (IPv6 QUIC) via the merged `native/starling_bridge/` Rust FFI crate
- **Voice**: `flutter_webrtc` (mesh + opt-in relay SFU)
- **Relay (standalone)**: Rust workspace (`relay/`, 7 crates), SQLite, embedded Arti, `str0m` SFU, single static binary
- **Serialization**: CBOR
- **State management**: Riverpod (`flutter_riverpod` + `riverpod_generator`)

### Native Interop Strategy

All native library interop (libsodium, `starling_bridge` Arti/libp2p, `sqlite3mc`) is isolated behind abstract Dart service interfaces: `CryptoService`, `TorService`, `Libp2pService`, `StorageService`. App logic and UI depend only on these interfaces, never on FFI types directly. This gives testability (mock implementations), swappability (replace a native library without touching app logic), and an escape hatch to platform channels (Swift/Kotlin) if FFI proves unreliable for a specific service.

## Scope & Status

**Built (v1 target):**
1. Identity generation + recovery phrase backup
2. Profile creation (name, avatar, bio)
3. Post photos with captions
4. Invite links + QR code scanning for follow flow
5. Follow handshake with X25519 key exchange
6. LAN sync (mDNS discovery + local HTTP + manifest exchange)
7. Direct WAN (`libp2p-direct` IPv6 QUIC) + Tor onion service (Arti)
8. Chronological feed with lazy media loading + backfill
9. Encrypted local storage (`sqlite3mc`) + data export
10. Comments and likes on posts
11. Feed key rotation on unfollow
12. Standalone Rust relay (`relay/`, R3 multi-owner, embedded Arti, opt-in SFU voice)
13. Serverless WebRTC voice rooms (Plan 16) + durable chatrooms (Plan 17, gated behind `kChatroomsEnabled = false`)

**In progress:** Dart client for relay-hosted SFU voice (`app/plans/20-relay-hosted-voice.md`).
**Deferred:** Multi-device pairing, direct messages, desktop Starling, video, room-scoped pull convergence (Plan 17 Phase H).

## Competitive Landscape

| | Favs | BeReal | Manyverse | Starling |
|---|---|---|---|---|
| Private friend groups | Yes | Sort of | Yes | Yes |
| No algorithm / no ads | Yes (for now) | No (ads 2025) | Yes | Yes (forever) |
| User owns data | No (VC servers) | No | Yes | Yes |
| No server required | No | No | Yes | Yes |
| Consumer-grade UX | Yes | Yes | No | Goal |
| Sustainable model | VC (will decay) | VC (decaying) | Grants (fragile) | Free (no infra costs) |

The gap: nobody has shipped a P2P, serverless, private social feed with consumer-grade UX. Manyverse proves the architecture. Favs proves the demand. Starling combines them.
