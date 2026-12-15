import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:starling/providers/identity_graph_provider.dart';
import 'package:starling/providers/identity_provider.dart';
import 'package:starling/providers/service_providers.dart';
import 'package:starling/services/crypto/crockford_base32.dart';
import 'package:starling/services/crypto/pairwise_content_key_service.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/types.dart';

import '../helpers/mocks/mock_storage_service.dart';

void main() {
  late SodiumCryptoService crypto;
  late MockStorageService storage;
  late ProviderContainer container;
  late KeyPair keypair;

  setUpAll(() async {
    crypto = await SodiumCryptoService.init();
  });

  setUp(() async {
    storage = MockStorageService();
    keypair = await crypto.generateKeyPair();
    // Deliberately not `testOverrides()`: that overrides the identity-bound
    // leaves, and this test is about deriving them from the graph.
    container = ProviderContainer(
      overrides: [
        storageServiceProvider.overrideWithValue(storage),
        cryptoServiceProvider.overrideWithValue(crypto),
        identitySecretKeyLookupProvider.overrideWithValue(
          () async => keypair.secretKey,
        ),
      ],
    );
  });

  tearDown(() => container.dispose());

  Future<void> onboard() async {
    await storage.saveIdentity(
      Identity(
        pubkey: crockfordBase32Encode(keypair.publicKey),
        feedKey: Uint8List(32),
        createdAt: 0,
      ),
    );
    container.read(identityControllerProvider.notifier).refresh();
    await container.read(identityControllerProvider.future);
  }

  test('identity-bound providers throw before onboarding', () async {
    expect(await container.read(identityGraphProvider.future), isNull);
    expect(() => container.read(contentKeyServiceProvider), throwsA(anything));
    expect(() => container.read(feedKeyCacheProvider), throwsA(anything));
  });

  test('onboarding mid-session binds the real content-key service', () async {
    expect(await container.read(identityGraphProvider.future), isNull);

    await onboard();

    final graph = await container.read(identityGraphProvider.future);
    expect(graph, isNotNull);
    expect(
      container.read(contentKeyServiceProvider),
      isA<PairwiseContentKeyService>(),
    );
    expect(container.read(feedKeyCacheProvider), same(graph!.feedKeyCache));
  });

  test('identity row changes with the same pubkey keep the graph', () async {
    await onboard();
    final first = await container.read(identityGraphProvider.future);

    // e.g. a msgSeq bump or feed-key rotation rewriting the row.
    final identity = (await storage.getIdentity())!;
    await storage.saveIdentity(identity.copyWith(feedKeyEpoch: 1));
    container.read(identityControllerProvider.notifier).refresh();
    await container.read(identityControllerProvider.future);

    expect(await container.read(identityGraphProvider.future), same(first));
  });
}
