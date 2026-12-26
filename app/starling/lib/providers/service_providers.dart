import 'dart:io' show Platform;

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../services/clock.dart';
import '../services/comment_service.dart';
import '../services/content_key_service.dart';
import '../services/crypto/key_cache.dart';
import '../services/crypto/publish_lock.dart';
import '../services/crypto_service.dart';
import '../services/libp2p/libp2p_bridge.dart';
import '../services/libp2p/libp2p_bridge_stub.dart';
import '../services/libp2p/libp2p_service.dart';
import '../utils/feature_flags.dart';
import '../services/mdns_service.dart';
import '../services/wifi_aware_service.dart';
import '../services/reaction_service.dart';
import '../services/room_key_rotation_service.dart';
import '../services/room_message_service.dart';
import '../services/room_service.dart';
import '../services/save_service.dart';
import '../services/signaling_service.dart';
import '../services/storage/keychain_manager.dart';
import '../services/storage_service.dart';
import '../services/tor_service.dart';
import 'identity_graph_provider.dart';
import 'sync_provider.dart';

part 'service_providers.g.dart';

// Platform leaves. No defaults: `main()` overrides each with the real
// implementation, and tests override with the mocks in `test/helpers/`.
// A missed override is a crash, never a silently insecure fallback.

@riverpod
CryptoService cryptoService(Ref ref) =>
    throw UnimplementedError('cryptoServiceProvider must be overridden');

@riverpod
StorageService storageService(Ref ref) =>
    throw UnimplementedError('storageServiceProvider must be overridden');

@riverpod
TorService torService(Ref ref) =>
    throw UnimplementedError('torServiceProvider must be overridden');

/// Identity-bound: the graph's [PairwiseContentKeyService].
@riverpod
ContentKeyService contentKeyService(Ref ref) =>
    requireIdentityGraph(ref).contentKey;

/// Plan 11a — libp2p direct-connect tier. Selects the real FFI-backed
/// bridge on iOS and Android when `kLibp2pEnabled` is true; falls back to
/// the no-op stub on desktop, in tests, or when the feature flag is off.
/// `main.dart` may still override this in test setups.
@Riverpod(keepAlive: true)
Libp2pService libp2pService(Ref ref) {
  final canUseNative = kLibp2pEnabled && (Platform.isIOS || Platform.isAndroid);
  final Libp2pService bridge = canUseNative
      ? Libp2pBridge()
      : Libp2pBridgeStub();
  ref.onDispose(bridge.shutdown);
  return bridge;
}

/// Reactive holder for the local `.onion` address. Updated by `main.dart`
/// after `TorService.createOnionService` returns; watched by
/// `ownEndpoints` so the published connection card picks up the onion
/// endpoint as soon as it's available.
@Riverpod(keepAlive: true)
class OnionAddress extends _$OnionAddress {
  @override
  String? build() => null;
  void set(String? address) => state = address;
}

@riverpod
MdnsService mdnsService(Ref ref) =>
    throw UnimplementedError('mdnsServiceProvider must be overridden');

/// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ / Android API 26+) proximity discovery.
/// Defaults to [DisabledWifiAwareService] on desktop/tests; `main()` overrides
/// with [MethodChannelWifiAwareService] on mobile platforms.
@Riverpod(keepAlive: true)
WifiAwareService wifiAwareService(Ref ref) {
  final canUseAware = Platform.isIOS || Platform.isAndroid;
  if (!canUseAware) {
    return const DisabledWifiAwareService();
  }
  final svc = MethodChannelWifiAwareService();
  ref.onDispose(() {
    svc.dispose();
  });
  return svc;
}

/// Identity-bound: production [WsSignalingService] from the graph. Rebuilt
/// (and the old one's channels closed) if the identity changes.
@Riverpod(keepAlive: true)
SignalingService signalingService(Ref ref) {
  final svc = requireIdentityGraph(ref).buildSignaling(
    resolvePeer: (pubkey) =>
        ref.read(peerConnectionFactoryProvider).resolve(pubkey),
    socksProxyLookup: () {
      final port = ref.read(torServiceProvider).socksPort;
      if (port == 0) return null;
      return (host: '127.0.0.1', port: port);
    },
  );
  ref.onDispose(svc.closeAll);
  return svc;
}

@riverpod
Clock clock(Ref ref) => const SystemClock();

/// Identity-bound: the graph's shared feed-key cache, hydrated with the
/// identity's current key + each follow's, then mutated by
/// KeyRotationService and the sync engine.
@Riverpod(keepAlive: true)
FeedKeyCache feedKeyCache(Ref ref) => requireIdentityGraph(ref).feedKeyCache;

/// Shared mutex serializing post publication against feed-key rotation
/// (Plan 13). All post-publish services and the rotation service must
/// pull from this single instance — without it, a post in flight could
/// be encrypted with a stale key mid-rotation.
@Riverpod(keepAlive: true)
PublishLock publishLock(Ref ref) => PublishLock();

@riverpod
SaveService saveService(Ref ref) =>
    DefaultSaveService(ref.watch(storageServiceProvider));

@riverpod
CommentService commentService(Ref ref) => DefaultCommentService(
  contentKey: ref.watch(contentKeyServiceProvider),
  storage: ref.watch(storageServiceProvider),
  clock: ref.watch(clockProvider),
  identityLookup: () => ref.read(storageServiceProvider).getIdentity(),
  publishLock: ref.watch(publishLockProvider),
);

@riverpod
ReactionService reactionService(Ref ref) => DefaultReactionService(
  contentKey: ref.watch(contentKeyServiceProvider),
  storage: ref.watch(storageServiceProvider),
  clock: ref.watch(clockProvider),
  identityLookup: () => ref.read(storageServiceProvider).getIdentity(),
  publishLock: ref.watch(publishLockProvider),
);

// --- Chatrooms (Plan 17) ---

@riverpod
RoomKeyRotationService roomKeyRotationService(Ref ref) =>
    DefaultRoomKeyRotationService(
      crypto: ref.watch(cryptoServiceProvider),
      contentKey: ref.watch(contentKeyServiceProvider),
      storage: ref.watch(storageServiceProvider),
      clock: ref.watch(clockProvider),
      identityLookup: () => ref.read(storageServiceProvider).getIdentity(),
      ownSecretKeyLookup: () => KeychainManager().loadIdentitySecretKey(),
      publishLock: ref.watch(publishLockProvider),
    );

@riverpod
RoomService roomService(Ref ref) => DefaultRoomService(
  crypto: ref.watch(cryptoServiceProvider),
  contentKey: ref.watch(contentKeyServiceProvider),
  storage: ref.watch(storageServiceProvider),
  clock: ref.watch(clockProvider),
  identityLookup: () => ref.read(storageServiceProvider).getIdentity(),
  ownSecretKeyLookup: () => KeychainManager().loadIdentitySecretKey(),
  rotationService: ref.watch(roomKeyRotationServiceProvider),
  publishLock: ref.watch(publishLockProvider),
);

@riverpod
RoomMessageService roomMessageService(Ref ref) => DefaultRoomMessageService(
  contentKey: ref.watch(contentKeyServiceProvider),
  storage: ref.watch(storageServiceProvider),
  clock: ref.watch(clockProvider),
  identityLookup: () => ref.read(storageServiceProvider).getIdentity(),
  publishLock: ref.watch(publishLockProvider),
);
