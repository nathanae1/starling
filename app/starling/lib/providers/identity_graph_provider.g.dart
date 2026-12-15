// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'identity_graph_provider.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Reads the 64-byte identity secret from the OS keychain. A provider so
/// tests can supply a key without a platform channel.

@ProviderFor(identitySecretKeyLookup)
final identitySecretKeyLookupProvider = IdentitySecretKeyLookupProvider._();

/// Reads the 64-byte identity secret from the OS keychain. A provider so
/// tests can supply a key without a platform channel.

final class IdentitySecretKeyLookupProvider
    extends
        $FunctionalProvider<
          Future<Uint8List?> Function(),
          Future<Uint8List?> Function(),
          Future<Uint8List?> Function()
        >
    with $Provider<Future<Uint8List?> Function()> {
  /// Reads the 64-byte identity secret from the OS keychain. A provider so
  /// tests can supply a key without a platform channel.
  IdentitySecretKeyLookupProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'identitySecretKeyLookupProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$identitySecretKeyLookupHash();

  @$internal
  @override
  $ProviderElement<Future<Uint8List?> Function()> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  Future<Uint8List?> Function() create(Ref ref) {
    return identitySecretKeyLookup(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(Future<Uint8List?> Function() value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<Future<Uint8List?> Function()>(
        value,
      ),
    );
  }
}

String _$identitySecretKeyLookupHash() =>
    r'fb1f90fb608d1b378be9a5e6f681ff86f3ed2366';

/// The foreground's [IdentityGraph]. `null` until onboarding (or restore)
/// completes, or when the keychain secret is missing for the stored
/// identity. Every identity-bound provider derives from this one.
///
/// Rebuilds only when the identity's pubkey changes — msgSeq bumps and
/// feed-key rotation update the row but must not tear down the graph
/// (rotation mutates the cache in place; a rebuild would drop signaling).

@ProviderFor(identityGraph)
final identityGraphProvider = IdentityGraphProvider._();

/// The foreground's [IdentityGraph]. `null` until onboarding (or restore)
/// completes, or when the keychain secret is missing for the stored
/// identity. Every identity-bound provider derives from this one.
///
/// Rebuilds only when the identity's pubkey changes — msgSeq bumps and
/// feed-key rotation update the row but must not tear down the graph
/// (rotation mutates the cache in place; a rebuild would drop signaling).

final class IdentityGraphProvider
    extends
        $FunctionalProvider<
          AsyncValue<IdentityGraph?>,
          IdentityGraph?,
          FutureOr<IdentityGraph?>
        >
    with $FutureModifier<IdentityGraph?>, $FutureProvider<IdentityGraph?> {
  /// The foreground's [IdentityGraph]. `null` until onboarding (or restore)
  /// completes, or when the keychain secret is missing for the stored
  /// identity. Every identity-bound provider derives from this one.
  ///
  /// Rebuilds only when the identity's pubkey changes — msgSeq bumps and
  /// feed-key rotation update the row but must not tear down the graph
  /// (rotation mutates the cache in place; a rebuild would drop signaling).
  IdentityGraphProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'identityGraphProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$identityGraphHash();

  @$internal
  @override
  $FutureProviderElement<IdentityGraph?> $createElement(
    $ProviderPointer pointer,
  ) => $FutureProviderElement(pointer);

  @override
  FutureOr<IdentityGraph?> create(Ref ref) {
    return identityGraph(ref);
  }
}

String _$identityGraphHash() => r'02d9ad32241a15eedc4f4b0bc5b44f60d8271213';
