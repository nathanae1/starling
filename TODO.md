# Starling — TODO

Status snapshot (2026-12-26): App plans 01–19 are built (chatrooms gated behind `kChatroomsEnabled = false`; DB schema v13). Plan 15 shipped as a **standalone Rust relay** (`relay/`, R3 multi-owner, 7 crates, embedded Arti, `cargo test --workspace` green — the earlier spare-device phone/desktop relay tier was abandoned). Plan 20 (relay-hosted SFU voice) Phases A–B landed in `relay/`; Phases C–F (Dart client) remain. No store presence, no website, no public distribution.

## Active Engineering & Verification

- [ ] **Plan 20 (`app/plans/20-relay-hosted-voice.md`) Phases C–F** — Dart SFU voice client: `rooms.voiceToken` (schema v13→v14), `relay-voice-v1` card capability, `SfuCallSession` + `FrameCryptor` E2EE verification on iOS/Android, DTX munge (`usedtx=1`), UI + manual test matrix
- [ ] **Plan 17 (`app/plans/archive/17-chatrooms.md`)** — verify two-device chatroom flows and flip `kChatroomsEnabled` when ready; Phase H room-scoped pull convergence (`GET /room-events?room_id=`) deferred
- [ ] **Plan 11c (`app/plans/archive/11c-libp2p-direct-fixes.md`) open verification**:
  - [ ] >64 KiB `lp_stream_read` frame-preservation Rust test
  - [ ] Two-phone cellular IPv6 smoke test (both v6 direct QUIC, one-sided v6 → Tor fallback, no-v6 → Tor fallback)
  - [ ] UI 60 Hz frame-rate check under a simulated 10 s stream stall

## Do this week (unblocks everything else)

- [x] Enroll in Apple Developer Program (Individual, Team ID `QV68R7TWZJ`, renews 2027-05-03)
- [ ] Enroll in Google Play Console ($25 one-time)
- [x] Buy domain — `starlingsocial.org` (supersedes `starlinghome.app` + `getstarlinghome.com`)
- [ ] Set up email forwarding for `starlingsocial.org` (`support@`, `security@`, `hello@`, `legal@`, `abuse@`, `dmca@` → personal Gmail with `+starling.*` aliasing)
- [ ] `cd app/starling && flutter create . --platforms=macos,linux,windows` to scaffold desktop runners
- [ ] Point `starlinghome.app` + `getstarlinghome.com` → `starlingsocial.org` via URL forwarding (301)

## Track A — iOS App Store

- [x] Apple Developer account (Individual, Team ID `QV68R7TWZJ`)
- [ ] Register App ID (`org.starlingsocial.starling`) with capabilities: App Groups, Associated Domains *(no Push Notifications — Starling has no push infrastructure by design)*
- [ ] Create the app record in App Store Connect (unlocks TestFlight)
- [ ] Wire Team ID (`QV68R7TWZJ`) into `ios/Runner.xcodeproj` (bundle ID `org.starlingsocial.starling` is already set; Xcode automatic signing should handle cert + profile)
- [ ] Switch invite links from `starling://connect?card=…` (custom scheme) to Universal Links: `https://starlingsocial.org/connect#card=…` (fragment payload — never sent to server)
- [ ] Host `.well-known/apple-app-site-association` at `starlingsocial.org` declaring `/connect` paths
- [ ] Audit `ios/Runner/Info.plist`: purpose strings (`NSCameraUsageDescription`, `NSPhotoLibraryUsageDescription`, `NSMicrophoneUsageDescription`, `NSLocalNetworkUsageDescription`), `NSBonjourServices` (`_starling._tcp`), `UIBackgroundModes` (`fetch`, `processing`, `audio` — no `voip`), and `LSApplicationQueriesSchemes` if any
- [ ] Privacy nutrition labels ("No data collected")
- [ ] Hosted privacy policy URL (link from store listing)
- [ ] App Store assets: icon, 6.9" screenshots, optional preview video, description, keywords (pull from `pitch.md`)
- [ ] TestFlight beta with 20–50 real users (catches background-sync + real-Tor-latency issues)
- [ ] Prep App Review response for embedded Tor: "Arti is used only as transport for the user's own P2P feed; no anonymous browsing, no third-party traffic proxying"
- [ ] Submit to review

## Track B — Google Play

- [ ] Play Console account + Play App Signing enrollment
- [ ] Data Safety form
- [ ] Foreground-service permission rationale (for opt-in background Tor/on-device server availability)
- [ ] Internal testing track → closed testing → production
- [ ] Verify Android 16KB page-size build works on real device (gphone16k emulator already covered)

## Track C — Standalone Rust relay (Plan 15) ship-out

The headless Rust relay (`relay/`, R3 multi-owner design) is **built and
tested** — seven crates (including `starling-relay-voice`), embedded Arti,
per-Owner onions, admin UI + CLI pairing, `cargo test --workspace` green.
Remaining is packaging + release, not implementation. (The abandoned
phone/desktop-as-relay tier is gone.)

- [ ] Wire up `.github/workflows/relay.yml` release job (multi-arch musl
      binaries + `ghcr.io` image on `relay-v*` tags)
- [ ] Verify the `cargo-zigbuild` amd64 + arm64 musl cross-compile end to end
- [ ] Smoke-test the Proxmox LXC helper (`relay/scripts/proxmox-install.sh`)
      and the Debian installer on a clean box
- [ ] Real-device end-to-end per `app/plans/archive/15-headless-relay.md` §Verification
      (pair a phone, publish, force-quit phone, fetch via relay, unpair)
- [ ] Write the self-hoster setup guide (link from `/self-host` — Track D)
- [ ] Follow-ups tracked in `relay/plans/relay-spec.md`: clearnet TLS ingress (v2)

## Track D — Marketing site

- [x] Register domain (`starlingsocial.org`)
- [ ] Single-page landing site at `starlingsocial.org` (Astro / 11ty / plain HTML on Cloudflare Pages or Netlify)
  - [ ] Hero: "no ads, no algorithm, no corporation"
  - [ ] How it works
  - [ ] Screenshots
  - [ ] FAQ
  - [ ] Download buttons (iOS + Android + link to self-hosted Linux/Docker relay)
  - [ ] Footer with privacy policy, terms, source link
- [ ] Privacy policy page
- [ ] Terms of service page
- [ ] `/self-host` page pointing at the Linux/Docker/Proxmox standalone relay install guide (after Track C ships)

## Track E — Ops / legal / community

- [ ] `support@starlingsocial.org` email forwarding
- [ ] Publish `security.txt` at `starlingsocial.org/.well-known/security.txt` (RFC 9116) with `security@starlingsocial.org` + response policy
- [x] Pick open-source license (`MIT OR Apache-2.0`)
- [ ] Pick public repo host (GitHub default); decide PR policy (accepting / not accepting yet)
- [ ] Crash reporting decision — no-servers ethos rules out Sentry/Crashlytics; either accept blind post-launch debugging or add opt-in local crash-log export
- [ ] Short threat-model writeup (LAN mDNS leakage, iOS background limits, recovery-phrase loss)
- [ ] Decide launch channel: HN, Reddit (r/privacy, r/degoogle), Mastodon, niche newsletters

## Deferred / Phase 2

- [ ] Plan 17 Phase H — room-scoped pull convergence (`GET /room-events?room_id=`)
- [ ] Multi-device pairing (same identity on phone + laptop)
- [ ] Direct messages
- [ ] Desktop Starling (social mode, not relay) — same `flutter create` unlocks it
