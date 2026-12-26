//! Starling headless relay binary. See `relay/plans/relay-spec.md`.

mod admin_sock;
mod config;
mod gc;
mod supervisor;

use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use config::Config;
use starling_arti::{ArtiNode, InitMode};
use starling_relay_admin::{admin_ui_router, hash_password, pair_router, AdminState, RelayControl};
use starling_relay_http::Caps;
use starling_relay_storage::{creds, Db};
use supervisor::Supervisor;
use tokio::net::TcpListener;

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Parser)]
#[command(name = "starling-relay", version = VERSION, about = "Starling headless relay")]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run the relay (Tor + admin UI + per-Owner serving).
    Serve {
        #[arg(long)]
        config: Option<std::path::PathBuf>,
    },
    /// Mint a pairing token against a running relay (talks to admin.sock).
    Pair {
        #[arg(long)]
        config: Option<std::path::PathBuf>,
        #[arg(long)]
        label: Option<String>,
    },
    /// Create the database and run migrations, then exit.
    Migrate {
        #[arg(long)]
        config: Option<std::path::PathBuf>,
    },
    /// Set the admin UI password (read from stdin). Enables LAN exposure.
    SetPassword {
        #[arg(long)]
        config: Option<std::path::PathBuf>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    match cli.command {
        Command::Serve { config } => {
            let cfg = Config::load(config.as_deref())?;
            init_logger(&cfg.log_level);
            serve(cfg).await
        }
        Command::Pair { config, label } => {
            let cfg = Config::load(config.as_deref())?;
            cmd_pair(cfg, label).await
        }
        Command::Migrate { config } => {
            let cfg = Config::load(config.as_deref())?;
            ensure_dirs(&cfg)?;
            Db::open(&cfg.db_path())?;
            println!("migrated {}", cfg.db_path().display());
            Ok(())
        }
        Command::SetPassword { config } => {
            let cfg = Config::load(config.as_deref())?;
            ensure_dirs(&cfg)?;
            cmd_set_password(cfg)
        }
    }
}

fn init_logger(level: &str) {
    env_logger::Builder::from_env(
        env_logger::Env::default().default_filter_or(level.to_string()),
    )
    .init();
}

fn ensure_dirs(cfg: &Config) -> Result<()> {
    std::fs::create_dir_all(&cfg.data_dir)
        .with_context(|| format!("create data dir {}", cfg.data_dir.display()))?;
    // 0700 on the data dir — Arti's fs-mistrust (strict on the relay)
    // requires it, and the admin socket lives here.
    std::fs::set_permissions(&cfg.data_dir, std::fs::Permissions::from_mode(0o700)).ok();
    std::fs::create_dir_all(cfg.media_dir()).context("create media dir")?;
    std::fs::create_dir_all(cfg.arti_dir()).context("create arti dir")?;
    Ok(())
}

async fn serve(cfg: Config) -> Result<()> {
    ensure_dirs(&cfg)?;
    let db = Db::open(&cfg.db_path())?;

    // Media GC before any Owner router exists — nothing serves or writes
    // media yet, so the sweep races nothing.
    if let Err(e) = gc::sweep(&db, &cfg.media_dir()) {
        log::warn!("media gc failed (continuing): {e:?}");
    }

    log::info!("starting Tor (Arti) — this can take ~30s on first boot…");
    let arti = Arc::new(
        ArtiNode::start(cfg.arti_dir(), InitMode::Full, false)
            .await
            .context("start Arti")?,
    );

    // Admin onion → a loopback port serving ONLY the /pair route. The admin
    // UI itself is never exposed over Tor.
    let pair_listener = TcpListener::bind("127.0.0.1:0")
        .await
        .context("bind pair loopback listener")?;
    let pair_port = pair_listener.local_addr()?.port();
    let admin_onion_handle = arti
        .launch_service("starling-relay-admin", pair_port)
        .context("launch admin onion")?;
    let admin_onion = admin_onion_handle.address().to_string();
    log::info!("admin onion: http://{admin_onion}/pair");

    // Voice (SFU, Plan 20): one shared server for all owners when enabled.
    let voice = if cfg.voice.enabled {
        Some(start_voice(&cfg, &db).await?)
    } else {
        None
    };

    // Blind QUIC relay (MASQUE CONNECT-UDP, Wave 3 #10): opt-in clearnet UDP
    // port forwarding opaque QUIC datagrams for paired owners' friend circles.
    let quic_relay = if cfg.quic_relay.enabled {
        Some(start_quic_relay(&cfg).await?)
    } else {
        None
    };

    let caps = Caps {
        per_owner_default: cfg.per_owner_default_cap_bytes,
        disk_cap: cfg.disk_cap_bytes,
    };
    let supervisor = Arc::new(Supervisor::new(
        db.clone(),
        arti.clone() as Arc<dyn supervisor::OnionLauncher>,
        cfg.media_dir(),
        caps,
        admin_onion.clone(),
        (cfg.local_port_range[0], cfg.local_port_range[1]),
        voice,
        quic_relay.clone(),
    ));
    // Service wire `POST /unpair` requests from the per-Owner routers (A3).
    supervisor.spawn_unpair_dispatcher();
    supervisor.restore_all().await?;

    let admin_state = AdminState {
        db: db.clone(),
        ctrl: supervisor.clone() as Arc<dyn RelayControl>,
        relay_version: VERSION.to_string(),
        pairing_ttl_secs: cfg.pairing_token_ttl_seconds,
        auth_cache: Default::default(),
    };

    // /pair over Tor.
    {
        let router = pair_router(admin_state.clone());
        tokio::spawn(async move {
            if let Err(e) = axum::serve(pair_listener, router).await {
                log::error!("pair router exited: {e}");
            }
        });
    }

    // Admin UI (localhost / LAN).
    warn_if_admin_exposed_without_password(&cfg.bind_admin, &db);
    let admin_listener = TcpListener::bind(&cfg.bind_admin)
        .await
        .with_context(|| format!("bind admin UI on {}", cfg.bind_admin))?;
    log::info!("admin UI: http://{}", cfg.bind_admin);
    {
        let router = admin_ui_router(admin_state.clone());
        tokio::spawn(async move {
            if let Err(e) = axum::serve(admin_listener, router).await {
                log::error!("admin UI exited: {e}");
            }
        });
    }

    // Unix-socket CLI control channel.
    {
        let sock = cfg.admin_sock();
        let db = db.clone();
        let admin_onion = admin_onion.clone();
        let ttl = cfg.pairing_token_ttl_seconds;
        tokio::spawn(async move {
            if let Err(e) =
                admin_sock::serve(sock, db, admin_onion, VERSION.to_string(), ttl).await
            {
                log::error!("admin socket exited: {e:?}");
            }
        });
    }

    log::info!("relay ready");
    wait_for_shutdown().await;
    log::info!("shutting down…");
    supervisor.shutdown_all().await;
    if let Some((ref qr, _)) = quic_relay {
        qr.shutdown();
    }
    drop(admin_onion_handle);
    let _ = std::fs::remove_file(cfg.admin_sock());
    Ok(())
}

/// Start the SFU and boot-load the slot registry from `voice_slots`.
/// Returns `(handle, max_participants)` for the supervisor.
async fn start_voice(
    cfg: &Config,
    db: &Db,
) -> Result<(starling_relay_voice::VoiceHandle, u16)> {
    use starling_relay_voice::{VoiceServer, VoiceServerCfg};

    if cfg.voice.udp_port == 0 {
        log::warn!(
            "[voice] udp_port = 0: the OS assigns a fresh port every boot — \
             fine on a LAN or with direct v6, useless behind a port-forward. \
             Set an explicit udp_port to forward."
        );
    }
    let advertised = cfg
        .voice
        .advertised_addrs
        .iter()
        .map(|s| s.parse())
        .collect::<Result<Vec<_>>>()
        .context("parse voice.advertised_addrs")?;
    let handle = VoiceServer::start(VoiceServerCfg {
        bind: std::net::SocketAddr::from(([0, 0, 0, 0], cfg.voice.udp_port)),
        advertised_addrs: advertised,
        max_participants: cfg.voice.max_participants,
        max_concurrent_calls: cfg.voice.max_concurrent_calls as usize,
        idle_reap: std::time::Duration::from_secs(60),
    })
    .await
    .context("start voice (SFU) server")?;

    // Boot-load the live registry from the durable rows.
    let rows = db
        .run(|conn| starling_relay_storage::voice_slots::list_all(conn))
        .await
        .context("load voice_slots")?;
    let mut by_owner: std::collections::HashMap<[u8; 32], Vec<starling_wire::voice::VoiceSlotEntry>> =
        std::collections::HashMap::new();
    for row in rows {
        let Ok(pubkey) = <[u8; 32]>::try_from(row.pubkey.as_slice()) else {
            continue;
        };
        by_owner.entry(pubkey).or_default().push(starling_wire::voice::VoiceSlotEntry {
            token_hash: row.token_hash,
            max_participants: row.max_participants,
        });
    }
    let owner_count = by_owner.len();
    for (owner, slots) in by_owner {
        handle.register_slots(owner, slots).await;
    }
    log::info!(
        "voice: enabled (max {} participants/call, {} concurrent calls, slots for {} owners)",
        cfg.voice.max_participants,
        cfg.voice.max_concurrent_calls,
        owner_count,
    );
    Ok((handle, cfg.voice.max_participants))
}

/// Start the optional MASQUE `CONNECT-UDP` blind QUIC relay and load/generate
/// its persistent per-host token derivation secret.
async fn start_quic_relay(
    cfg: &Config,
) -> Result<(starling_relay_quic::QuicRelayHandle, [u8; 32])> {
    use starling_relay_quic::{QuicRelayCfg, QuicRelayServer};

    if cfg.quic_relay.udp_port == 0 {
        log::warn!(
            "[quic_relay] udp_port = 0: the OS assigns a fresh port every boot — \
             set an explicit udp_port if behind a port-forward."
        );
    }
    let advertised_ip = cfg
        .quic_relay
        .advertised_ip
        .as_deref()
        .map(|s| s.parse::<std::net::IpAddr>())
        .transpose()
        .context("parse quic_relay.advertised_ip")?;

    let secret_path = cfg.data_dir.join("quic_relay_secret.bin");
    let secret: [u8; 32] = if secret_path.exists() {
        let bytes = std::fs::read(&secret_path).context("read quic_relay_secret.bin")?;
        bytes
            .try_into()
            .map_err(|_| anyhow::anyhow!("quic_relay_secret.bin must be 32 bytes"))?
    } else {
        let mut buf = [0u8; 32];
        let seed_time = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let mut material = Vec::new();
        material.extend_from_slice(&seed_time.to_be_bytes());
        material.extend_from_slice(&std::process::id().to_be_bytes());
        if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
            use std::io::Read;
            let mut tmp = [0u8; 32];
            if f.read_exact(&mut tmp).is_ok() {
                material.extend_from_slice(&tmp);
            }
        }
        buf.copy_from_slice(&starling_wire::blake2b256(&material));
        std::fs::write(&secret_path, buf).context("write quic_relay_secret.bin")?;
        std::fs::set_permissions(&secret_path, std::fs::Permissions::from_mode(0o600)).ok();
        buf
    };

    let bind = std::net::SocketAddr::new(
        std::net::IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED),
        cfg.quic_relay.udp_port,
    );
    let handle = QuicRelayServer::start(
        QuicRelayCfg {
            bind,
            advertised_ip,
            max_sessions: cfg.quic_relay.max_sessions,
            max_sessions_per_owner: cfg.quic_relay.max_sessions_per_owner,
            max_bytes_per_sec: cfg.quic_relay.max_bytes_per_sec,
            idle_timeout: std::time::Duration::from_secs(cfg.quic_relay.idle_timeout_secs),
            allow_private_targets: false,
        },
        Some(&cfg.data_dir),
    )
    .await
    .context("start MASQUE CONNECT-UDP quic_relay server")?;

    log::info!(
        "quic_relay: enabled on {} (cert fp={}, max {} sessions, {} per owner)",
        handle.local_addr(),
        handle.cert_fingerprint_b64url(),
        cfg.quic_relay.max_sessions,
        cfg.quic_relay.max_sessions_per_owner,
    );
    Ok((handle, secret))
}

async fn cmd_pair(cfg: Config, label: Option<String>) -> Result<()> {
    let resp = admin_sock::request(&cfg.admin_sock(), &admin_sock::Request::Pair { label })
        .await
        .context("talk to running relay")?;
    match resp {
        admin_sock::Response::Ok {
            pair_url,
            expires_at,
        } => {
            println!("\nScan this with the Starling app:\n");
            print_qr(&pair_url);
            println!("\n{pair_url}\n");
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);
            println!("Expires in {}s.", (expires_at - now).max(0));
            Ok(())
        }
        admin_sock::Response::Error { message } => {
            anyhow::bail!("relay error: {message}")
        }
    }
}

/// The admin UI has no auth until a password is set (`basic_auth_mw` passes
/// everything through when no creds row exists) — fine on loopback, an open
/// door on anything else. Warn loudly; the operator may genuinely want this
/// on a trusted network (e.g. Tailscale).
fn warn_if_admin_exposed_without_password(bind_admin: &str, db: &Db) {
    let loopback = bind_admin.starts_with("localhost:")
        || bind_admin
            .parse::<std::net::SocketAddr>()
            .map(|a| a.ip().is_loopback())
            .unwrap_or(false);
    if loopback {
        return;
    }
    let has_password = db
        .get()
        .ok()
        .and_then(|c| creds::get(&c).ok().flatten())
        .is_some();
    if !has_password {
        log::warn!(
            "admin UI is bound to {bind_admin} with NO PASSWORD set — anyone \
             who can reach it can pair phones and unpair owners. Run \
             `starling-relay set-password`, or bind the admin UI to \
             127.0.0.1 in config/STARLING_RELAY_BIND_ADMIN."
        );
    }
}

fn cmd_set_password(cfg: Config) -> Result<()> {
    let db = Db::open(&cfg.db_path())?;
    eprint!("New admin password: ");
    use std::io::Write;
    std::io::stderr().flush().ok();
    let mut pw = String::new();
    std::io::stdin().read_line(&mut pw)?;
    let pw = pw.trim();
    if pw.is_empty() {
        anyhow::bail!("empty password");
    }
    let hash = hash_password(pw)?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let conn = db.get()?;
    creds::set(&conn, &hash, now)?;
    println!("admin password set; admin UI now requires HTTP Basic auth.");
    Ok(())
}

fn print_qr(data: &str) {
    match qrcode::QrCode::new(data.as_bytes()) {
        Ok(code) => {
            let s = code
                .render::<qrcode::render::unicode::Dense1x2>()
                .quiet_zone(true)
                .build();
            println!("{s}");
        }
        Err(_) => println!("(could not render QR; use the URL below)"),
    }
}

async fn wait_for_shutdown() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut term = match signal(SignalKind::terminate()) {
            Ok(s) => s,
            Err(_) => {
                let _ = tokio::signal::ctrl_c().await;
                return;
            }
        };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
