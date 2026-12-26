# Starling — TODO

Status snapshot (2026-07-02): App plans 01–14 substantially built. Plan 15 shipped as a **standalone Rust relay** (`relay/`, R3 multi-owner, embedded Arti, `cargo test --workspace` green) — the earlier phone/desktop-as-relay tier was abandoned; packaging/release is what remains (Track C). Plan 16 (voice) is spec-only. No store presence, no website, no public distribution.

## Do this week (unblocks everything else)

- [x] Enroll in Apple Developer Program (Individual, Team ID `QV68R7TWZJ`, renews 2027-05-03)
- [ ] Enroll in Google Play Console ($25 one-time)
- [x] Buy domain — `starlingsocial.org` (supersedes `starlinghome.app` + `getstarlinghome.com`)
- [ ] Set up email forwarding for `starlingsocial.org` (`support@`, `security@`, `hello@`, `legal@`, `abuse@`, `dmca@` → personal Gmail with `+starling.*` aliasing)
- [ ] `cd app/starling && flutter create . --platforms=macos,linux,windows` to scaffold desktop runners
- [ ] Point `starlinghome.app` + `getstarlinghome.com` → `starlingsocial.org` via URL forwarding (301)

## Track A — iOS App Store

- [x] Apple Developer account (Individual, Team ID `QV68R7TWZJ`)
- [ ] Register App ID (`org.starlingsocial.starling`) with capabilities: App Groups, Associated Domains, Push Notifications, Communication Notifications
- [ ] Create the app record in App Store Connect (unlocks TestFlight)
- [ ] Wire Team ID + bundle ID into `ios/Runner.xcodeproj` (Xcode → automatic signing should handle cert + profile)
- [ ] Switch invite links from `starling://connect?card=…` (custom scheme) to Universal Links: `https://starlingsocial.org/connect#card=…` (fragment payload — never sent to server)
- [ ] Host `.well-known/apple-app-site-association` at `starlingsocial.org` declaring `/connect` paths
- [ ] Audit `ios/Runner/Info.plist`: `NSCameraUsageDescription`, `NSPhotoLibraryUsageDescription`, `NSLocalNetworkUsageDescription`, `NSBonjourServices` (`_starling._tcp`), `UIBackgroundModes` (fetch, processing — no `voip` until Plan 16), `LSApplicationQueriesSchemes` if any
- [ ] Audit `ios/Runner/Info.plist` purpose strings: camera, photo library, local network (Bonjour `_starling._tcp`), background modes
- [ ] Privacy nutrition labels ("No data collected")
- [ ] Hosted privacy policy URL (link from store listing)
- [ ] App Store assets: icon, 6.9" screenshots, optional preview video, description, keywords (pull from `pitch.md`)
- [ ] TestFlight beta with 20–50 real users (catches background-sync + real-Tor-latency issues)
- [ ] Prep App Review response for embedded Tor: "Arti is used only as transport for the user's own P2P feed; no anonymous browsing, no third-party traffic proxying"
- [ ] Submit to review

## Track B — Google Play

- [ ] Play Console account + Play App Signing enrollment
- [ ] Data Safety form
- [ ] Foreground-service permission rationale (for opt-in always-on relay)
- [ ] Internal testing track → closed testing → production
- [ ] Verify Android 16KB page-size build works on real device (gphone16k emulator already covered per memory)

## Track C — Standalone Rust relay (Plan 15) ship-out

The headless Rust relay (`relay/`, R3 multi-owner design) is **built and
tested** — six crates, embedded Arti, per-Owner onions, admin UI + CLI
pairing, `cargo test --workspace` green. Remaining is packaging + release,
not implementation. (The abandoned phone/desktop-as-relay tier is gone; there
is no `15-desktop-relay.md`.)

- [ ] Wire up `.github/workflows/relay.yml` release job (multi-arch musl
      binaries + `ghcr.io` image on `relay-v*` tags)
- [ ] Verify the `cargo-zigbuild` amd64 + arm64 musl cross-compile end to end
- [ ] Smoke-test the Proxmox LXC helper (`relay/scripts/proxmox-install.sh`)
      and the Debian installer on a clean box
- [ ] Real-device end-to-end per `app/plans/15-headless-relay.md` §Verification
      (pair a phone, publish, force-quit phone, fetch via relay, unpair)
- [ ] Write the self-hoster setup guide (link from `/self-host` — Track D)
- [ ] Follow-ups tracked in `relay/plans/relay-spec.md`: owner-driven
      deletion/retention + orphan GC; clearnet TLS ingress (v2)

## Track D — Marketing site

- [x] Register domain (`starlingsocial.org`)
- [ ] Single-page landing site at `starlingsocial.org` (Astro / 11ty / plain HTML on Cloudflare Pages or Netlify)
  - [ ] Hero: "no ads, no algorithm, no corporation"
  - [ ] How it works
  - [ ] Screenshots
  - [ ] FAQ
  - [ ] Download buttons (iOS + Android + macOS relay)
  - [ ] Footer with privacy policy, terms, source link
- [ ] Privacy policy page
- [ ] Terms of service page
- [ ] `/self-host` page pointing at desktop relay download (after Track C ships)

## Track E — Ops / legal / community

- [ ] `support@starlingsocial.org` email forwarding
- [ ] Publish `security.txt` at `starlingsocial.org/.well-known/security.txt` (RFC 9116) with `security@starlingsocial.org` + response policy
- [x] Pick open-source license (`MIT OR Apache-2.0`)
- [ ] Pick public repo host (GitHub default); decide PR policy (accepting / not accepting yet)
- [ ] Crash reporting decision — no-servers ethos rules out Sentry/Crashlytics; either accept blind post-launch debugging or add opt-in local crash-log export
- [ ] Short threat-model writeup (LAN mDNS leakage, iOS background limits, recovery-phrase loss)
- [ ] Decide launch channel: HN, Reddit (r/privacy, r/degoogle), Mastodon, niche newsletters

## Deferred / Phase 2

- [ ] Plan 15b — relay settings polish
- [ ] Plan 16 — voice chatrooms
- [ ] Multi-device pairing (same identity on phone + laptop)
- [ ] Direct messages
- [ ] Desktop Starling (social mode, not relay) — same flutter create unlocks it
