import 'package:flutter/foundation.dart';

import '../sync/libp2p_upgrader.dart';
import '../sync/peer_connection_factory.dart';
import '../sync/peer_reachability_monitor.dart';
import '../sync/sync_engine.dart';
import '../utils/debug_log.dart';
import 'clock.dart';
import 'content_key_service.dart';
import 'crypto/crockford_base32.dart';
import 'crypto/key_cache.dart';
import 'crypto/pairwise_content_key_service.dart';
import 'crypto_service.dart';
import 'signaling/ws_signaling_service.dart';
import 'storage_service.dart';
import 'types.dart';

/// The single composition root for everything bound to the local identity:
/// feed-key cache, content-key service, signaling, and the sync engine.
///
/// Built by `identityGraphProvider` in the foreground (rebuilt when the
/// identity's pubkey changes) and called directly by `BackgroundSyncRunner`,
/// which has no Riverpod scope. Adding an identity-bound service means
/// adding it here — both roots pick it up.
class IdentityGraph {
  IdentityGraph._({
    required this.identity,
    required this.secretKey,
    required this.crypto,
    required this.storage,
    required this.feedKeyCache,
    required this.contentKey,
  });

  final Identity identity;

  /// 64-byte expanded Ed25519 secret (seed || pubkey).
  final Uint8List secretKey;
  final CryptoService crypto;
  final StorageService storage;

  /// Shared by the publish path, KeyRotationService and the sync engine —
  /// rotations must update the same cache the publish path reads from.
  final FeedKeyCache feedKeyCache;
  final ContentKeyService contentKey;

  /// Loads the identity row + secret key and hydrates the feed-key cache.
  /// Returns null when there is no identity yet (pre-onboarding or
  /// restore-in-progress) or the keychain secret is missing or malformed.
  static Future<IdentityGraph?> load({
    required StorageService storage,
    required CryptoService crypto,
    required Future<Uint8List?> Function() secretKeyLookup,
  }) async {
    final identity = await storage.getIdentity();
    if (identity == null) {
      debugLog(
        'starling.keys',
        'graph identity=null (pre-onboarding or restore-in-progress)',
      );
      return null;
    }
    debugLog(
      'starling.keys',
      'graph identity pubkey=${identity.pubkey} '
          'feedKeyFp=${shortFingerprint(identity.feedKey)} '
          'epoch=${identity.feedKeyEpoch} '
          'msgSeq=${identity.msgSeqCounter}',
    );

    final secretKey = await secretKeyLookup();
    if (secretKey == null) {
      debugLog(
        'starling.keys',
        'WARNING graph secret_key=null but identity row present — '
            'identity graph NOT built (signing/decrypt unavailable)',
      );
      return null;
    }
    if (secretKey.length != 64) {
      debugLog(
        'starling.keys',
        'WARNING graph secret_key unexpected len=${secretKey.length} '
            '(expected 64 for Ed25519) — identity graph NOT built',
      );
      return null;
    }
    debugLog(
      'starling.keys',
      'graph secret_key loaded len=${secretKey.length} '
          'fp=${shortFingerprint(secretKey)}',
    );
    // libsodium Ed25519: the 64-byte secret key carries the 32-byte public
    // key in its trailing half. Compare against the DB-stored pubkey to
    // surface the silent-mismatch failure mode (rebuild bumped one store
    // but not the other).
    final derivedPubEnc = _crockfordSafe(
      Uint8List.sublistView(secretKey, 32, 64),
    );
    if (derivedPubEnc != identity.pubkey) {
      debugLog(
        'starling.keys',
        'WARNING pubkey MISMATCH: '
            'identity.pubkey=${identity.pubkey} '
            'derivedFromSecret=$derivedPubEnc — '
            'keychain secret was regenerated independently of DB identity',
      );
    } else {
      debugLog(
        'starling.keys',
        'graph pubkey match OK (keychain secret ↔ DB identity)',
      );
    }

    final follows = await storage.getFollows();
    final cache = FeedKeyCache()
      ..put(identity.pubkey, identity.feedKey, identity.feedKeyEpoch);
    for (final f in follows) {
      cache.put(f.pubkey, f.feedKey, f.feedKeyEpoch);
    }
    debugLog(
      'starling.keys',
      'graph FeedKeyCache hydrated entries=${follows.length + 1}',
    );
    if (kDebugMode) {
      for (final f in follows.take(20)) {
        debugLog(
          'starling.keys',
          'graph follow pubkey=${f.pubkey} '
              'feedKeyFp=${shortFingerprint(f.feedKey)} '
              'epoch=${f.feedKeyEpoch} '
              'lastDecryptFailureAt=${f.lastDecryptFailureAt}',
        );
      }
      if (follows.length > 20) {
        debugLog(
          'starling.keys',
          'graph follow … (+${follows.length - 20} more)',
        );
      }
    }

    return IdentityGraph._(
      identity: identity,
      secretKey: secretKey,
      crypto: crypto,
      storage: storage,
      feedKeyCache: cache,
      contentKey: PairwiseContentKeyService(
        crypto: crypto,
        cache: cache,
        ownPubkey: identity.pubkey,
        ownSecretKey: secretKey,
      ),
    );
  }

  /// Production signaling bound to this identity. [resolvePeer] is a lazy
  /// lookup so the caller can route through its own reachability state.
  /// [socksProxyLookup] resolves Arti's local SOCKS5 proxy for `.onion` /
  /// Tor-backed signaling endpoints (optional so LAN-only or unit-test
  /// callers can omit it).
  WsSignalingService buildSignaling({
    required PeerConnectionLookup resolvePeer,
    SocksProxyLookup? socksProxyLookup,
  }) => WsSignalingService(
    crypto: crypto,
    peerFactory: resolvePeer,
    localPubkey: identity.pubkey,
    localSecretKey: secretKey,
    socksProxyLookup: socksProxyLookup,
  );

  /// The one place a [SyncEngine] is constructed. Transports and
  /// reachability differ between foreground and background; the
  /// identity-bound half (keys, cache, storage, crypto) does not.
  SyncEngine buildSyncEngine({
    required SyncTransport transport,
    required PeerConnectionFactory peerFactory,
    required PeerReachabilityMonitor reachabilityMonitor,
    required Clock clock,
    Libp2pUpgrader? libp2pUpgrader,
  }) => SyncEngine(
    storage: storage,
    contentKey: contentKey,
    crypto: crypto,
    transport: transport,
    peerFactory: peerFactory,
    reachabilityMonitor: reachabilityMonitor,
    clock: clock,
    ownSecretKeyLookup: () async => secretKey,
    feedKeyCache: feedKeyCache,
    libp2pUpgrader: libp2pUpgrader,
  );
}

String _crockfordSafe(Uint8List bytes) {
  try {
    return crockfordBase32Encode(bytes);
  } catch (e) {
    return 'encode_failed:$e';
  }
}
