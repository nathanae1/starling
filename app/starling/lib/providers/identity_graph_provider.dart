import 'dart:typed_data';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../services/identity_graph.dart';
import '../services/storage/keychain_manager.dart';
import 'identity_provider.dart';
import 'service_providers.dart';

part 'identity_graph_provider.g.dart';

/// Reads the 64-byte identity secret from the OS keychain. A provider so
/// tests can supply a key without a platform channel.
@riverpod
Future<Uint8List?> Function() identitySecretKeyLookup(Ref ref) =>
    () => KeychainManager().loadIdentitySecretKey();

/// The foreground's [IdentityGraph]. `null` until onboarding (or restore)
/// completes, or when the keychain secret is missing for the stored
/// identity. Every identity-bound provider derives from this one.
///
/// Rebuilds only when the identity's pubkey changes — msgSeq bumps and
/// feed-key rotation update the row but must not tear down the graph
/// (rotation mutates the cache in place; a rebuild would drop signaling).
@Riverpod(keepAlive: true)
Future<IdentityGraph?> identityGraph(Ref ref) async {
  final pubkey = await ref.watch(
    identityControllerProvider.selectAsync((identity) => identity?.pubkey),
  );
  if (pubkey == null) return null;
  return IdentityGraph.load(
    storage: ref.read(storageServiceProvider),
    crypto: ref.read(cryptoServiceProvider),
    secretKeyLookup: ref.read(identitySecretKeyLookupProvider),
  );
}

/// For providers that only make sense with an identity. Throws instead of
/// falling back to a mock, so a pre-identity read is a loud failure rather
/// than a silently unencrypted one. Callers that can run pre-identity must
/// gate on [identityGraphProvider] first.
IdentityGraph requireIdentityGraph(Ref ref) {
  final graph = ref.watch(identityGraphProvider).value;
  if (graph == null) {
    throw StateError(
      'identity-bound provider read before the identity graph is ready',
    );
  }
  return graph;
}
