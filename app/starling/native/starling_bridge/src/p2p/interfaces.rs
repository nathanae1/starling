//! Per-interface IPv6 address enumerator and network-change watcher for
//! raw-quinn connection migration.
//!
//! Holds only a [`Weak<Inner>`] plus a shutdown `watch::Receiver<bool>` so it
//! can never form a reference cycle with `Inner` or keep the Tokio runtime
//! alive past [`super::lp_shutdown`] (invariant from #25 / #7).
//!
//! Responsibilities:
//! 1. Combines every routable locally-assigned IPv6 address with the shared
//!    QUIC UDP socket's bound port to form `/ip6/<addr>/udp/<port>/quic-v1`
//!    multiaddrs in `Inner::observed_addrs`.
//! 2. Removes gone IPv6 addresses on `IfEvent::Down`.
//! 3. After the initial interface snapshot settles, triggers
//!    [`Inner::rebind_socket`] when a non-loopback interface goes up/down so
//!    active QUIC connections migrate smoothly across Wi-Fi ↔ cellular handoffs.

use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::Ordering;
use std::sync::Weak;
use std::time::{Duration, Instant};

use futures::StreamExt;
use if_watch::{IfEvent, IpNet};
use tokio::sync::watch;

use super::inner::Inner;
use super::multiaddr::Multiaddr;

/// Minimum delay after startup before interface changes trigger a QUIC socket
/// rebind (avoids rebinding during the initial interface-enumeration burst).
const INITIAL_SETTLE: Duration = Duration::from_secs(2);

/// Cooldown between automatic interface-triggered QUIC socket rebinds.
const REBIND_COOLDOWN: Duration = Duration::from_secs(2);

/// Spawn the interface enumerator / migration watcher on the current Tokio
/// runtime. Exits cleanly when `shutdown_rx` signals `true` or `inner` drops.
pub(crate) fn spawn_v6_enumerator(
    inner: Weak<Inner>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    tokio::spawn(async move {
        let mut watcher = match if_watch::tokio::IfWatcher::new() {
            Ok(w) => w,
            Err(e) => {
                log::warn!("interfaces: IfWatcher::new failed: {e}");
                return;
            }
        };

        let started_at = Instant::now();
        let mut last_rebind: Option<Instant> = None;
        let mut buffered: Vec<IpNet> = Vec::new();

        loop {
            if *shutdown_rx.borrow() {
                break;
            }
            let Some(strong) = inner.upgrade() else {
                break;
            };
            let port = strong.listen_port.load(Ordering::Acquire);
            drop(strong);

            tokio::select! {
                changed = shutdown_rx.changed() => {
                    if changed.is_err() || *shutdown_rx.borrow() {
                        break;
                    }
                }
                event = watcher.next() => {
                    let Some(strong) = inner.upgrade() else { break };
                    match event {
                        Some(Ok(IfEvent::Up(net))) => {
                            let port = strong.listen_port.load(Ordering::Acquire);
                            if port == 0 {
                                buffered.push(net);
                                continue;
                            }
                            if let Some(new_port) = maybe_migrate(&strong, &net, started_at, &mut last_rebind) {
                                announce_if_routable(&strong, &net, new_port);
                            } else {
                                announce_if_routable(&strong, &net, port);
                            }
                        }
                        Some(Ok(IfEvent::Down(net))) => {
                            let port = strong.listen_port.load(Ordering::Acquire);
                            if port == 0 {
                                continue;
                            }
                            forget(&strong, &net, port);
                            let _ = maybe_migrate(&strong, &net, started_at, &mut last_rebind);
                        }
                        Some(Err(e)) => {
                            log::warn!("interfaces: watcher error: {e}");
                        }
                        None => break,
                    }
                }
                _ = tokio::time::sleep(Duration::from_millis(250)), if port == 0 => {
                    let Some(strong) = inner.upgrade() else { break };
                    let new_port = strong.listen_port.load(Ordering::Acquire);
                    if new_port != 0 {
                        for net in buffered.drain(..) {
                            announce_if_routable(&strong, &net, new_port);
                        }
                    }
                }
            }
        }
    });
}

fn is_non_loopback_non_link_local(net: &IpNet) -> bool {
    match net.addr() {
        IpAddr::V4(v4) => !(v4.is_loopback() || v4.is_link_local() || v4.is_unspecified()),
        IpAddr::V6(v6) => {
            !(v6.is_loopback() || v6.is_unicast_link_local() || v6.is_unspecified())
        }
    }
}

fn maybe_migrate(
    inner: &Inner,
    net: &IpNet,
    started_at: Instant,
    last_rebind: &mut Option<Instant>,
) -> Option<u16> {
    if !is_non_loopback_non_link_local(net) {
        return None;
    }
    let now = Instant::now();
    if now.duration_since(started_at) < INITIAL_SETTLE {
        return None;
    }
    if let Some(prev) = *last_rebind {
        if now.duration_since(prev) < REBIND_COOLDOWN {
            return None;
        }
    }
    *last_rebind = Some(now);
    match inner.rebind_socket() {
        Ok(new_port) => {
            log::info!("interfaces: QUIC endpoint rebound to port {new_port} for migration");
            Some(new_port)
        }
        Err(e) => {
            log::warn!("interfaces: QUIC rebind failed: {e:#}");
            None
        }
    }
}

fn announce_if_routable(inner: &Inner, net: &IpNet, port: u16) {
    let IpNet::V6(v6) = net else { return };
    let ma = Multiaddr::from_socket_addr(SocketAddr::new(IpAddr::V6(v6.addr()), port));
    inner.insert_observed_if_routable(ma);
}

fn forget(inner: &Inner, net: &IpNet, port: u16) {
    let IpNet::V6(v6) = net else { return };
    let ma = Multiaddr::from_socket_addr(SocketAddr::new(IpAddr::V6(v6.addr()), port));
    inner.observed_addrs.write().remove(&ma);
}
