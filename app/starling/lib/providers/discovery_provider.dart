import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../services/types.dart';
import 'identity_provider.dart';
import 'server_provider.dart';
import 'service_providers.dart';

part 'discovery_provider.g.dart';

/// Owns the local proximity discovery lifecycle (mDNS + Wave 2 Wi-Fi Aware).
/// Once both the identity is loaded and the HTTP server has bound a port,
/// registers `_starling._tcp` (mDNS) and starts Wi-Fi Aware proximity
/// discovery, merging both peer maps into the published stream. Disposes by
/// deregistering mDNS and stopping Wi-Fi Aware.
///
/// Pull-to-refresh in the feed can call [DiscoveryController.rescan] to
/// trigger a fresh browse round on both transports.
@riverpod
class DiscoveryController extends _$DiscoveryController {
  StreamSubscription<Map<String, LanPeer>>? _mdnsSub;
  StreamSubscription<Map<String, LanPeer>>? _awareSub;
  bool _registered = false;

  Map<String, LanPeer> _mergePeers(
    Map<String, LanPeer> mdnsPeers,
    Map<String, LanPeer> awarePeers,
  ) {
    if (awarePeers.isEmpty) return mdnsPeers;
    // Prefer mDNS if a peer is reachable on both shared Wi-Fi and Wi-Fi Aware.
    return Map<String, LanPeer>.unmodifiable({...awarePeers, ...mdnsPeers});
  }

  @override
  Future<Map<String, LanPeer>> build() async {
    final identityAsync = ref.watch(identityControllerProvider);
    final identity = identityAsync.value;
    final port = await ref.watch(httpServerControllerProvider.future);
    final mdns = ref.watch(mdnsServiceProvider);
    final wifiAware = ref.watch(wifiAwareServiceProvider);

    if (identity == null || port == null) {
      return _mergePeers(mdns.currentPeers(), wifiAware.currentPeers());
    }

    await mdns.register(pubkey: identity.pubkey, port: port);
    // Wi-Fi Aware is best-effort and degrades cleanly to mDNS-only on
    // unsupported hardware/OS versions.
    unawaited(wifiAware.start(pubkey: identity.pubkey, port: port));
    _registered = true;

    unawaited(_mdnsSub?.cancel());
    unawaited(_awareSub?.cancel());

    void publishMerged() {
      state = AsyncData(
        _mergePeers(mdns.currentPeers(), wifiAware.currentPeers()),
      );
    }

    _mdnsSub = mdns.peers.listen(
      (_) => publishMerged(),
      onError: (Object e, StackTrace st) {
        // Swallow stream errors; the cache stays at its last value.
      },
    );
    _awareSub = wifiAware.peers.listen(
      (_) => publishMerged(),
      onError: (Object e, StackTrace st) {
        // Swallow stream errors; mDNS peers remain unaffected.
      },
    );

    ref.onDispose(() {
      unawaited(_mdnsSub?.cancel());
      _mdnsSub = null;
      unawaited(_awareSub?.cancel());
      _awareSub = null;
      if (_registered) {
        _registered = false;
        unawaited(mdns.deregister());
        unawaited(wifiAware.stop());
      }
    });

    return _mergePeers(mdns.currentPeers(), wifiAware.currentPeers());
  }

  Future<void> rescan() async {
    final mdns = ref.read(mdnsServiceProvider);
    final wifiAware = ref.read(wifiAwareServiceProvider);
    await mdns.rescan();
    unawaited(wifiAware.rescan());
  }
}
