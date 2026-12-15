import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:starling/services/crypto/crockford_base32.dart';
import 'package:starling/services/crypto/pairwise_content_key_service.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/identity_graph.dart';
import 'package:starling/services/signaling/ws_signaling_service.dart';
import 'package:starling/services/types.dart';

import '../helpers/mocks/mock_storage_service.dart';

void main() {
  late SodiumCryptoService crypto;
  late MockStorageService storage;
  late Uint8List secretKey;
  late String pubkey;
  final ownFeedKey = Uint8List.fromList(List.filled(32, 0x11));
  final friendFeedKey = Uint8List.fromList(List.filled(32, 0x22));

  setUpAll(() async {
    crypto = await SodiumCryptoService.init();
  });

  setUp(() async {
    storage = MockStorageService();
    final keypair = await crypto.generateKeyPair();
    secretKey = keypair.secretKey;
    pubkey = crockfordBase32Encode(keypair.publicKey);
  });

  Future<void> seedIdentity() => storage.saveIdentity(
    Identity(
      pubkey: pubkey,
      feedKey: ownFeedKey,
      feedKeyEpoch: 3,
      createdAt: 0,
    ),
  );

  Future<IdentityGraph?> load({Uint8List? secret}) => IdentityGraph.load(
    storage: storage,
    crypto: crypto,
    secretKeyLookup: () async => secret,
  );

  group('IdentityGraph.load', () {
    test('returns null before onboarding', () async {
      expect(await load(secret: secretKey), isNull);
    });

    test('returns null when the keychain secret is missing', () async {
      await seedIdentity();
      expect(await load(), isNull);
    });

    test('returns null when the keychain secret is malformed', () async {
      await seedIdentity();
      expect(await load(secret: Uint8List(32)), isNull);
    });

    test('hydrates the feed-key cache with own and follow keys', () async {
      await seedIdentity();
      await storage.saveFollow(
        Follow(
          pubkey: 'FRIEND',
          connectionCard: '{}',
          feedKey: friendFeedKey,
          feedKeyEpoch: 7,
        ),
      );

      final graph = (await load(secret: secretKey))!;

      expect(graph.identity.pubkey, pubkey);
      expect(graph.feedKeyCache.get(pubkey)!.key, ownFeedKey);
      expect(graph.feedKeyCache.get(pubkey)!.epoch, 3);
      expect(graph.feedKeyCache.get('FRIEND')!.key, friendFeedKey);
      expect(graph.feedKeyCache.get('FRIEND')!.epoch, 7);
    });

    test('wires the real content-key service, never a mock', () async {
      await seedIdentity();
      final graph = (await load(secret: secretKey))!;
      expect(graph.contentKey, isA<PairwiseContentKeyService>());
    });
  });

  test('buildSignaling binds the local identity', () async {
    await seedIdentity();
    final graph = (await load(secret: secretKey))!;

    final signaling = graph.buildSignaling(resolvePeer: (_) async => null);

    expect(signaling, isA<WsSignalingService>());
    expect(signaling.localPubkey, pubkey);
    expect(signaling.localSecretKey, secretKey);
  });
}
