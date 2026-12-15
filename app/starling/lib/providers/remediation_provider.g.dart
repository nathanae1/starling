// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'remediation_provider.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Upgrade remediation for own events the pre-STR-02 mock content-key
/// service published in plaintext. keepAlive so a clean pass is remembered
/// for the rest of the process. Run from the sync tick, ahead of relay
/// reconcile, so it retries until the relay withdrawal is confirmed.

@ProviderFor(plaintextEventRemediation)
final plaintextEventRemediationProvider = PlaintextEventRemediationProvider._();

/// Upgrade remediation for own events the pre-STR-02 mock content-key
/// service published in plaintext. keepAlive so a clean pass is remembered
/// for the rest of the process. Run from the sync tick, ahead of relay
/// reconcile, so it retries until the relay withdrawal is confirmed.

final class PlaintextEventRemediationProvider
    extends
        $FunctionalProvider<
          PlaintextEventRemediation,
          PlaintextEventRemediation,
          PlaintextEventRemediation
        >
    with $Provider<PlaintextEventRemediation> {
  /// Upgrade remediation for own events the pre-STR-02 mock content-key
  /// service published in plaintext. keepAlive so a clean pass is remembered
  /// for the rest of the process. Run from the sync tick, ahead of relay
  /// reconcile, so it retries until the relay withdrawal is confirmed.
  PlaintextEventRemediationProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'plaintextEventRemediationProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$plaintextEventRemediationHash();

  @$internal
  @override
  $ProviderElement<PlaintextEventRemediation> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  PlaintextEventRemediation create(Ref ref) {
    return plaintextEventRemediation(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(PlaintextEventRemediation value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<PlaintextEventRemediation>(value),
    );
  }
}

String _$plaintextEventRemediationHash() =>
    r'16c6e546f8e86b23b3e5e0388f75a46ab6af06ed';
