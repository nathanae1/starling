//! Per-Owner HTTP router.
//!
//! One [`owner_router`] instance serves exactly one Owner: the Owner's
//! pubkey is captured in router state (not a query param), so the
//! Follower-facing reads need no auth and the Owner-facing writes are
//! gated by [`middleware::verify_owner_request`] against that one pubkey.
//! Arti reverse-proxies each Owner's `.onion` to the loopback port this
//! router binds to.

use std::path::PathBuf;
use std::sync::Arc;

use axum::extract::DefaultBodyLimit;
use axum::routing::{get, post};
use axum::Router;
use starling_relay_storage::Db;

mod middleware;
pub mod rate_limit;
mod routes;

pub use rate_limit::{rate_limit_mw, RateLimiter};
pub use routes::internal;
pub use routes::media::{owner_shard_path, shard_path};

/// Max request body on Owner routes. Axum's 2 MiB default 413'd media
/// blobs; the old in-app Dart relay allowed 4 MiB.
pub const OWNER_BODY_LIMIT_BYTES: usize = 4 * 1024 * 1024;

/// Anonymous-read rate limit (`/status`, `/manifest`, `GET /events`,
/// `GET /media`). Any Follower can spend this bucket.
const READ_RATE_PER_MIN: u32 = 360;
const READ_BURST: u32 = 60;

/// Owner-signed-write rate limit (`POST /events`, `POST /media`,
/// `GET /media-manifest`, delete routes). A SEPARATE bucket so a Follower
/// flooding reads can't starve the Owner's own pushes — availability of the
/// Owner's writes must not be forfeitable by anonymous readers (M6).
const OWNER_RATE_PER_MIN: u32 = 360;
const OWNER_BURST: u32 = 60;

/// Storage caps (bytes). `0` means unlimited.
#[derive(Debug, Clone, Copy)]
pub struct Caps {
    /// Default per-Owner cap when the owner row's `storage_cap_bytes` is
    /// NULL.
    pub per_owner_default: i64,
    /// Host-wide cap across all Owners.
    pub disk_cap: i64,
}

impl Default for Caps {
    fn default() -> Self {
        Caps {
            per_owner_default: 1024 * 1024 * 1024, // 1 GiB
            disk_cap: 5 * 1024 * 1024 * 1024,      // 5 GiB
        }
    }
}

/// Fire-and-forget trigger for `POST /unpair` (A3), wired by the
/// supervisor to its own unpair path. Each router serves exactly one
/// Owner, so the closure captures the pubkey. It must NOT perform the
/// wipe synchronously: unpairing aborts this router's own serving task,
/// so an inline wipe would kill the request before its 200 flushes.
pub type UnpairHandle = Arc<dyn Fn() + Send + Sync>;

/// Applies an owner's replaced slot set to the live voice registry
/// (`starling-relay-voice`), wired by the supervisor (the `UnpairHandle`
/// pattern — this crate must NOT depend on the voice crate: its DTLS-SRTP
/// dependency tree would fail the zero-knowledge dep walk). Called only
/// after the DB write commits.
pub type SlotRegistrar = Arc<dyn Fn(Vec<starling_wire::voice::VoiceSlotEntry>) + Send + Sync>;

/// Voice-hosting context for one Owner's router. `None` on [`OwnerCtx`]
/// means voice is disabled: `/voice/rooms` answers 404 and `/status`
/// reports `voice.enabled: false`.
#[derive(Clone)]
pub struct VoiceCtx {
    /// Relay-wide per-call participant ceiling (`[voice] max_participants`).
    pub max_participants: u16,
    pub registrar: SlotRegistrar,
}

/// Everything one Owner's router needs.
#[derive(Clone)]
pub struct OwnerCtx {
    pub db: Db,
    /// Raw 32-byte Ed25519 pubkey this router speaks for.
    pub owner_pubkey: [u8; 32],
    /// Root media directory (`data_dir/media`). Blobs live under
    /// `media_dir/<owner_shard_path(owner_pubkey, hash)>` — namespaced per
    /// Owner so same-hash pushes from different Owners can't collide.
    pub media_dir: PathBuf,
    pub caps: Caps,
    /// `None` (e.g. in tests without a supervisor) → `/unpair` answers 501.
    pub unpair: Option<UnpairHandle>,
    /// `None` → voice hosting disabled for this relay.
    pub voice: Option<VoiceCtx>,
}

/// Build the per-Owner router with the relay endpoints. Reads and
/// owner-signed writes get SEPARATE rate-limit buckets (D6, M6) so a read
/// flood can't drain the budget that gates the Owner's pushes.
pub fn owner_router(ctx: OwnerCtx) -> Router {
    let reads = Router::new()
        .route("/status", get(routes::status::handler))
        .route("/manifest", get(routes::manifest::handler))
        .route("/events", get(routes::events::get_handler))
        .route("/events/fetch", post(routes::events::fetch_handler))
        .route("/media/:hash", get(routes::media::get_handler))
        .layer(axum::middleware::from_fn_with_state(
            RateLimiter::per_minute(READ_RATE_PER_MIN, READ_BURST),
            rate_limit_mw,
        ));
    let writes = Router::new()
        .route("/events", post(routes::events::push_handler))
        .route("/events/delete", post(routes::events::delete_handler))
        // Static segment wins over the `/media/:hash` capture, so a POST
        // to the literal path `delete` is never treated as a hash.
        .route("/media/delete", post(routes::media::delete_handler))
        .route("/media/:hash", post(routes::media::push_handler))
        .route("/media-manifest", get(routes::media::manifest_handler))
        .route("/unpair", post(routes::unpair::handler))
        .route("/voice/rooms", post(routes::voice::rooms_handler))
        .layer(axum::middleware::from_fn_with_state(
            RateLimiter::per_minute(OWNER_RATE_PER_MIN, OWNER_BURST),
            rate_limit_mw,
        ));
    reads
        .merge(writes)
        .layer(DefaultBodyLimit::max(OWNER_BODY_LIMIT_BYTES))
        .with_state(ctx)
}
