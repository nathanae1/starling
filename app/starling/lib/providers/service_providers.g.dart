// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'service_providers.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(cryptoService)
final cryptoServiceProvider = CryptoServiceProvider._();

final class CryptoServiceProvider
    extends $FunctionalProvider<CryptoService, CryptoService, CryptoService>
    with $Provider<CryptoService> {
  CryptoServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'cryptoServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$cryptoServiceHash();

  @$internal
  @override
  $ProviderElement<CryptoService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  CryptoService create(Ref ref) {
    return cryptoService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(CryptoService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<CryptoService>(value),
    );
  }
}

String _$cryptoServiceHash() => r'05b5bcf786ca4ae073f9dac3b5b7c049ab3c833b';

@ProviderFor(storageService)
final storageServiceProvider = StorageServiceProvider._();

final class StorageServiceProvider
    extends $FunctionalProvider<StorageService, StorageService, StorageService>
    with $Provider<StorageService> {
  StorageServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'storageServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$storageServiceHash();

  @$internal
  @override
  $ProviderElement<StorageService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  StorageService create(Ref ref) {
    return storageService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(StorageService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<StorageService>(value),
    );
  }
}

String _$storageServiceHash() => r'96ec29ec8d049de40a2e6c4a053ea8a32b122236';

@ProviderFor(torService)
final torServiceProvider = TorServiceProvider._();

final class TorServiceProvider
    extends $FunctionalProvider<TorService, TorService, TorService>
    with $Provider<TorService> {
  TorServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'torServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$torServiceHash();

  @$internal
  @override
  $ProviderElement<TorService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  TorService create(Ref ref) {
    return torService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(TorService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<TorService>(value),
    );
  }
}

String _$torServiceHash() => r'9d65c233abbce7c2a2218f548e489bad6ee8e26b';

/// Identity-bound: the graph's [PairwiseContentKeyService].

@ProviderFor(contentKeyService)
final contentKeyServiceProvider = ContentKeyServiceProvider._();

/// Identity-bound: the graph's [PairwiseContentKeyService].

final class ContentKeyServiceProvider
    extends
        $FunctionalProvider<
          ContentKeyService,
          ContentKeyService,
          ContentKeyService
        >
    with $Provider<ContentKeyService> {
  /// Identity-bound: the graph's [PairwiseContentKeyService].
  ContentKeyServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'contentKeyServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$contentKeyServiceHash();

  @$internal
  @override
  $ProviderElement<ContentKeyService> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  ContentKeyService create(Ref ref) {
    return contentKeyService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(ContentKeyService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<ContentKeyService>(value),
    );
  }
}

String _$contentKeyServiceHash() => r'bc35e17a3cc8d1d8ffca595cd81de8e2ae249cea';

/// Plan 11a — libp2p direct-connect tier. Selects the real FFI-backed
/// bridge on iOS and Android when `kLibp2pEnabled` is true; falls back to
/// the no-op stub on desktop, in tests, or when the feature flag is off.
/// `main.dart` may still override this in test setups.

@ProviderFor(libp2pService)
final libp2pServiceProvider = Libp2pServiceProvider._();

/// Plan 11a — libp2p direct-connect tier. Selects the real FFI-backed
/// bridge on iOS and Android when `kLibp2pEnabled` is true; falls back to
/// the no-op stub on desktop, in tests, or when the feature flag is off.
/// `main.dart` may still override this in test setups.

final class Libp2pServiceProvider
    extends $FunctionalProvider<Libp2pService, Libp2pService, Libp2pService>
    with $Provider<Libp2pService> {
  /// Plan 11a — libp2p direct-connect tier. Selects the real FFI-backed
  /// bridge on iOS and Android when `kLibp2pEnabled` is true; falls back to
  /// the no-op stub on desktop, in tests, or when the feature flag is off.
  /// `main.dart` may still override this in test setups.
  Libp2pServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'libp2pServiceProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$libp2pServiceHash();

  @$internal
  @override
  $ProviderElement<Libp2pService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  Libp2pService create(Ref ref) {
    return libp2pService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(Libp2pService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<Libp2pService>(value),
    );
  }
}

String _$libp2pServiceHash() => r'29d00ed368a142eb108b042cfb40ee584e83a5a8';

/// Reactive holder for the local `.onion` address. Updated by `main.dart`
/// after `TorService.createOnionService` returns; watched by
/// `ownEndpoints` so the published connection card picks up the onion
/// endpoint as soon as it's available.

@ProviderFor(OnionAddress)
final onionAddressProvider = OnionAddressProvider._();

/// Reactive holder for the local `.onion` address. Updated by `main.dart`
/// after `TorService.createOnionService` returns; watched by
/// `ownEndpoints` so the published connection card picks up the onion
/// endpoint as soon as it's available.
final class OnionAddressProvider
    extends $NotifierProvider<OnionAddress, String?> {
  /// Reactive holder for the local `.onion` address. Updated by `main.dart`
  /// after `TorService.createOnionService` returns; watched by
  /// `ownEndpoints` so the published connection card picks up the onion
  /// endpoint as soon as it's available.
  OnionAddressProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'onionAddressProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$onionAddressHash();

  @$internal
  @override
  OnionAddress create() => OnionAddress();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(String? value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<String?>(value),
    );
  }
}

String _$onionAddressHash() => r'f1d213aee3b6e1dcde4a6b9f7b5b805d9ab4a40a';

/// Reactive holder for the local `.onion` address. Updated by `main.dart`
/// after `TorService.createOnionService` returns; watched by
/// `ownEndpoints` so the published connection card picks up the onion
/// endpoint as soon as it's available.

abstract class _$OnionAddress extends $Notifier<String?> {
  String? build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<String?, String?>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<String?, String?>,
              String?,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}

@ProviderFor(mdnsService)
final mdnsServiceProvider = MdnsServiceProvider._();

final class MdnsServiceProvider
    extends $FunctionalProvider<MdnsService, MdnsService, MdnsService>
    with $Provider<MdnsService> {
  MdnsServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'mdnsServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$mdnsServiceHash();

  @$internal
  @override
  $ProviderElement<MdnsService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  MdnsService create(Ref ref) {
    return mdnsService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(MdnsService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<MdnsService>(value),
    );
  }
}

String _$mdnsServiceHash() => r'1de8778ad4d4820e900e0783e759f5367e88315e';

/// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ / Android API 26+) proximity discovery.
/// Defaults to [DisabledWifiAwareService] on desktop/tests; `main()` overrides
/// with [MethodChannelWifiAwareService] on mobile platforms.

@ProviderFor(wifiAwareService)
final wifiAwareServiceProvider = WifiAwareServiceProvider._();

/// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ / Android API 26+) proximity discovery.
/// Defaults to [DisabledWifiAwareService] on desktop/tests; `main()` overrides
/// with [MethodChannelWifiAwareService] on mobile platforms.

final class WifiAwareServiceProvider
    extends
        $FunctionalProvider<
          WifiAwareService,
          WifiAwareService,
          WifiAwareService
        >
    with $Provider<WifiAwareService> {
  /// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ / Android API 26+) proximity discovery.
  /// Defaults to [DisabledWifiAwareService] on desktop/tests; `main()` overrides
  /// with [MethodChannelWifiAwareService] on mobile platforms.
  WifiAwareServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'wifiAwareServiceProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$wifiAwareServiceHash();

  @$internal
  @override
  $ProviderElement<WifiAwareService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  WifiAwareService create(Ref ref) {
    return wifiAwareService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(WifiAwareService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<WifiAwareService>(value),
    );
  }
}

String _$wifiAwareServiceHash() => r'6b7716c82765d10fffdfc60a22f85a40caf53db6';

/// Identity-bound: production [WsSignalingService] from the graph. Rebuilt
/// (and the old one's channels closed) if the identity changes.

@ProviderFor(signalingService)
final signalingServiceProvider = SignalingServiceProvider._();

/// Identity-bound: production [WsSignalingService] from the graph. Rebuilt
/// (and the old one's channels closed) if the identity changes.

final class SignalingServiceProvider
    extends
        $FunctionalProvider<
          SignalingService,
          SignalingService,
          SignalingService
        >
    with $Provider<SignalingService> {
  /// Identity-bound: production [WsSignalingService] from the graph. Rebuilt
  /// (and the old one's channels closed) if the identity changes.
  SignalingServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'signalingServiceProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$signalingServiceHash();

  @$internal
  @override
  $ProviderElement<SignalingService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  SignalingService create(Ref ref) {
    return signalingService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(SignalingService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<SignalingService>(value),
    );
  }
}

String _$signalingServiceHash() => r'f340b3aaeebc89fe18315aa7cadb50377f3b80d0';

@ProviderFor(clock)
final clockProvider = ClockProvider._();

final class ClockProvider extends $FunctionalProvider<Clock, Clock, Clock>
    with $Provider<Clock> {
  ClockProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'clockProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$clockHash();

  @$internal
  @override
  $ProviderElement<Clock> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  Clock create(Ref ref) {
    return clock(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(Clock value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<Clock>(value),
    );
  }
}

String _$clockHash() => r'51dfbf45b6f587fbcfbb074c52c85416118b4ff3';

/// Identity-bound: the graph's shared feed-key cache, hydrated with the
/// identity's current key + each follow's, then mutated by
/// KeyRotationService and the sync engine.

@ProviderFor(feedKeyCache)
final feedKeyCacheProvider = FeedKeyCacheProvider._();

/// Identity-bound: the graph's shared feed-key cache, hydrated with the
/// identity's current key + each follow's, then mutated by
/// KeyRotationService and the sync engine.

final class FeedKeyCacheProvider
    extends $FunctionalProvider<FeedKeyCache, FeedKeyCache, FeedKeyCache>
    with $Provider<FeedKeyCache> {
  /// Identity-bound: the graph's shared feed-key cache, hydrated with the
  /// identity's current key + each follow's, then mutated by
  /// KeyRotationService and the sync engine.
  FeedKeyCacheProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'feedKeyCacheProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$feedKeyCacheHash();

  @$internal
  @override
  $ProviderElement<FeedKeyCache> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  FeedKeyCache create(Ref ref) {
    return feedKeyCache(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(FeedKeyCache value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<FeedKeyCache>(value),
    );
  }
}

String _$feedKeyCacheHash() => r'2a8fac83663963cad329cbc3d159616d43d08d30';

/// Shared mutex serializing post publication against feed-key rotation
/// (Plan 13). All post-publish services and the rotation service must
/// pull from this single instance — without it, a post in flight could
/// be encrypted with a stale key mid-rotation.

@ProviderFor(publishLock)
final publishLockProvider = PublishLockProvider._();

/// Shared mutex serializing post publication against feed-key rotation
/// (Plan 13). All post-publish services and the rotation service must
/// pull from this single instance — without it, a post in flight could
/// be encrypted with a stale key mid-rotation.

final class PublishLockProvider
    extends $FunctionalProvider<PublishLock, PublishLock, PublishLock>
    with $Provider<PublishLock> {
  /// Shared mutex serializing post publication against feed-key rotation
  /// (Plan 13). All post-publish services and the rotation service must
  /// pull from this single instance — without it, a post in flight could
  /// be encrypted with a stale key mid-rotation.
  PublishLockProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'publishLockProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$publishLockHash();

  @$internal
  @override
  $ProviderElement<PublishLock> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  PublishLock create(Ref ref) {
    return publishLock(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(PublishLock value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<PublishLock>(value),
    );
  }
}

String _$publishLockHash() => r'2e4b82c49bcb0fa8a4072951aa7ccb3c3b0cb9e2';

@ProviderFor(saveService)
final saveServiceProvider = SaveServiceProvider._();

final class SaveServiceProvider
    extends $FunctionalProvider<SaveService, SaveService, SaveService>
    with $Provider<SaveService> {
  SaveServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'saveServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$saveServiceHash();

  @$internal
  @override
  $ProviderElement<SaveService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  SaveService create(Ref ref) {
    return saveService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(SaveService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<SaveService>(value),
    );
  }
}

String _$saveServiceHash() => r'9d95bea13731c72442485145daa07bab5f97fe31';

@ProviderFor(commentService)
final commentServiceProvider = CommentServiceProvider._();

final class CommentServiceProvider
    extends $FunctionalProvider<CommentService, CommentService, CommentService>
    with $Provider<CommentService> {
  CommentServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'commentServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$commentServiceHash();

  @$internal
  @override
  $ProviderElement<CommentService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  CommentService create(Ref ref) {
    return commentService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(CommentService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<CommentService>(value),
    );
  }
}

String _$commentServiceHash() => r'd3cc2c7daf83634d841cda24bbe124f77a122d89';

@ProviderFor(reactionService)
final reactionServiceProvider = ReactionServiceProvider._();

final class ReactionServiceProvider
    extends
        $FunctionalProvider<ReactionService, ReactionService, ReactionService>
    with $Provider<ReactionService> {
  ReactionServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'reactionServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$reactionServiceHash();

  @$internal
  @override
  $ProviderElement<ReactionService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  ReactionService create(Ref ref) {
    return reactionService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(ReactionService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<ReactionService>(value),
    );
  }
}

String _$reactionServiceHash() => r'd1f0c6141b6ec35b0a8bc17e16f45a292712375a';

@ProviderFor(roomKeyRotationService)
final roomKeyRotationServiceProvider = RoomKeyRotationServiceProvider._();

final class RoomKeyRotationServiceProvider
    extends
        $FunctionalProvider<
          RoomKeyRotationService,
          RoomKeyRotationService,
          RoomKeyRotationService
        >
    with $Provider<RoomKeyRotationService> {
  RoomKeyRotationServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'roomKeyRotationServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$roomKeyRotationServiceHash();

  @$internal
  @override
  $ProviderElement<RoomKeyRotationService> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  RoomKeyRotationService create(Ref ref) {
    return roomKeyRotationService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(RoomKeyRotationService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<RoomKeyRotationService>(value),
    );
  }
}

String _$roomKeyRotationServiceHash() =>
    r'a3bfcaf2cd4a5020fc6f76faee34a90dd8a7ad4c';

@ProviderFor(roomService)
final roomServiceProvider = RoomServiceProvider._();

final class RoomServiceProvider
    extends $FunctionalProvider<RoomService, RoomService, RoomService>
    with $Provider<RoomService> {
  RoomServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'roomServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$roomServiceHash();

  @$internal
  @override
  $ProviderElement<RoomService> $createElement($ProviderPointer pointer) =>
      $ProviderElement(pointer);

  @override
  RoomService create(Ref ref) {
    return roomService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(RoomService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<RoomService>(value),
    );
  }
}

String _$roomServiceHash() => r'21768899a99daf1ef1728a063492f7df7d22d72e';

@ProviderFor(roomMessageService)
final roomMessageServiceProvider = RoomMessageServiceProvider._();

final class RoomMessageServiceProvider
    extends
        $FunctionalProvider<
          RoomMessageService,
          RoomMessageService,
          RoomMessageService
        >
    with $Provider<RoomMessageService> {
  RoomMessageServiceProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'roomMessageServiceProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$roomMessageServiceHash();

  @$internal
  @override
  $ProviderElement<RoomMessageService> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  RoomMessageService create(Ref ref) {
    return roomMessageService(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(RoomMessageService value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<RoomMessageService>(value),
    );
  }
}

String _$roomMessageServiceHash() =>
    r'3f0ab8db7c02b4224910c6182be3b8c5241ebc94';
