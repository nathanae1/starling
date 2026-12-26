// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'discovery_provider.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Owns the local proximity discovery lifecycle (mDNS + Wave 2 Wi-Fi Aware).
/// Once both the identity is loaded and the HTTP server has bound a port,
/// registers `_starling._tcp` (mDNS) and starts Wi-Fi Aware proximity
/// discovery, merging both peer maps into the published stream. Disposes by
/// deregistering mDNS and stopping Wi-Fi Aware.
///
/// Pull-to-refresh in the feed can call [DiscoveryController.rescan] to
/// trigger a fresh browse round on both transports.

@ProviderFor(DiscoveryController)
final discoveryControllerProvider = DiscoveryControllerProvider._();

/// Owns the local proximity discovery lifecycle (mDNS + Wave 2 Wi-Fi Aware).
/// Once both the identity is loaded and the HTTP server has bound a port,
/// registers `_starling._tcp` (mDNS) and starts Wi-Fi Aware proximity
/// discovery, merging both peer maps into the published stream. Disposes by
/// deregistering mDNS and stopping Wi-Fi Aware.
///
/// Pull-to-refresh in the feed can call [DiscoveryController.rescan] to
/// trigger a fresh browse round on both transports.
final class DiscoveryControllerProvider
    extends $AsyncNotifierProvider<DiscoveryController, Map<String, LanPeer>> {
  /// Owns the local proximity discovery lifecycle (mDNS + Wave 2 Wi-Fi Aware).
  /// Once both the identity is loaded and the HTTP server has bound a port,
  /// registers `_starling._tcp` (mDNS) and starts Wi-Fi Aware proximity
  /// discovery, merging both peer maps into the published stream. Disposes by
  /// deregistering mDNS and stopping Wi-Fi Aware.
  ///
  /// Pull-to-refresh in the feed can call [DiscoveryController.rescan] to
  /// trigger a fresh browse round on both transports.
  DiscoveryControllerProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'discoveryControllerProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$discoveryControllerHash();

  @$internal
  @override
  DiscoveryController create() => DiscoveryController();
}

String _$discoveryControllerHash() =>
    r'5998cfcc1136c2f327478c57366464c559bce79f';

/// Owns the local proximity discovery lifecycle (mDNS + Wave 2 Wi-Fi Aware).
/// Once both the identity is loaded and the HTTP server has bound a port,
/// registers `_starling._tcp` (mDNS) and starts Wi-Fi Aware proximity
/// discovery, merging both peer maps into the published stream. Disposes by
/// deregistering mDNS and stopping Wi-Fi Aware.
///
/// Pull-to-refresh in the feed can call [DiscoveryController.rescan] to
/// trigger a fresh browse round on both transports.

abstract class _$DiscoveryController
    extends $AsyncNotifier<Map<String, LanPeer>> {
  FutureOr<Map<String, LanPeer>> build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref =
        this.ref
            as $Ref<AsyncValue<Map<String, LanPeer>>, Map<String, LanPeer>>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<
                AsyncValue<Map<String, LanPeer>>,
                Map<String, LanPeer>
              >,
              AsyncValue<Map<String, LanPeer>>,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}
