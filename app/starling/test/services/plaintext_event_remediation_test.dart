import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:starling/models/audience.dart';
import 'package:starling/models/models.dart';
import 'package:starling/models/profile_content.dart';
import 'package:starling/models/protocol_version.dart';
import 'package:starling/services/content_key_service.dart';
import 'package:starling/services/crypto/crockford_base32.dart';
import 'package:starling/services/crypto/key_cache.dart';
import 'package:starling/services/crypto/pairwise_content_key_service.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/media_service.dart';
import 'package:starling/services/plaintext_event_remediation.dart';
import 'package:starling/services/types.dart';

import '../helpers/mocks/mock_content_key_service.dart';
import '../helpers/mocks/mock_storage_service.dart';

void main() {
  late SodiumCryptoService crypto;
  late MockStorageService storage;
  late ContentKeyService real;
  late ContentKeyService mock;
  late Identity identity;
  var nextSeq = 0;

  late List<List<String>> withdrawn;
  late bool relayConfirms;
  late List<({String displayName, String? bio, Uint8List? avatarBytes})>
  republished;
  late List<String> reissued;

  setUpAll(() async {
    crypto = await SodiumCryptoService.init();
  });

  setUp(() async {
    storage = MockStorageService();
    final keypair = await crypto.generateKeyPair();
    identity = Identity(
      pubkey: crockfordBase32Encode(keypair.publicKey),
      feedKey: Uint8List.fromList(List.filled(32, 7)),
      createdAt: 0,
    );
    await storage.saveIdentity(identity);
    real = PairwiseContentKeyService(
      crypto: crypto,
      cache: FeedKeyCache()..put(identity.pubkey, identity.feedKey, 0),
      ownPubkey: identity.pubkey,
      ownSecretKey: keypair.secretKey,
    );
    mock = MockContentKeyService();
    nextSeq = 0;
    withdrawn = [];
    relayConfirms = true;
    republished = [];
    reissued = [];
  });

  PlaintextEventRemediation remediation() => PlaintextEventRemediation(
    storage: storage,
    crypto: crypto,
    media: _NoMedia(),
    identityLookup: storage.getIdentity,
    withdrawFromRelay: (ids) async {
      withdrawn.add(ids);
      return relayConfirms;
    },
    republishProfile: ({required displayName, bio, avatarBytes}) async {
      republished.add((
        displayName: displayName,
        bio: bio,
        avatarBytes: avatarBytes,
      ));
    },
    reissueTombstone: (target) async => reissued.add(target),
  );

  /// Publishes an own event through [keys] and stores it the way the
  /// publish path does. Returns the stored id.
  Future<String> publish(
    ContentKeyService keys,
    EventKind kind, {
    String? ref,
    Uint8List? content,
    int createdAt = 1,
  }) async {
    final result = keys.signAndEncryptForAudience(
      Event(
        version: kStarlingProtocolVersion,
        id: '',
        pubkey: identity.pubkey,
        createdAt: createdAt,
        kind: kind,
        ref: ref,
        content: content ?? Uint8List(0),
        media: const [],
        extensions: const {},
        sig: Uint8List(0),
      ),
      Audience.broadcast,
      msgSeq: nextSeq++,
    );
    await storage.saveOwnEventWithEncrypted(
      result.signed,
      result.encrypted.toBytes(),
    );
    return result.signed.id;
  }

  group('isMockEncryptedPayload', () {
    test('flags mock output and nothing real', () async {
      final mockId = await publish(mock, EventKind.post);
      final realId = await publish(real, EventKind.post);
      expect(
        isMockEncryptedPayload((await storage.getEncryptedPayload(mockId))!),
        isTrue,
      );
      expect(
        isMockEncryptedPayload((await storage.getEncryptedPayload(realId))!),
        isFalse,
      );
      expect(isMockEncryptedPayload(Uint8List.fromList([1, 2, 3])), isFalse);
    });
  });

  test('clean storage: no relay call, remembered for later passes', () async {
    await publish(real, EventKind.post);
    final r = remediation();
    expect(await r.run(), RemediationOutcome.clean);
    expect(await r.run(), RemediationOutcome.clean);
    expect(withdrawn, isEmpty);
  });

  test(
    'withdraws mock rows from the relay, then purges them locally',
    () async {
      final realPost = await publish(real, EventKind.post);
      final mockPost = await publish(mock, EventKind.post);
      final mockComment = await publish(mock, EventKind.comment, ref: 'X');
      final mockRoomMsg = await publish(mock, EventKind.roomMessage, ref: 'R');

      final r = remediation();
      expect(await r.run(), RemediationOutcome.purged);

      // Room-scoped kinds were never mirrored, so aren't withdrawn.
      expect(withdrawn.single, unorderedEquals([mockPost, mockComment]));
      expect(await storage.getEvent(mockPost), isNull);
      expect(await storage.getEvent(mockComment), isNull);
      expect(await storage.getEvent(mockRoomMsg), isNull);
      expect(await storage.getEvent(realPost), isNotNull);

      expect(await r.run(), RemediationOutcome.clean);
      expect(withdrawn, hasLength(1));
    },
  );

  test('unconfirmed relay withdrawal defers without purging', () async {
    final mockPost = await publish(mock, EventKind.post);
    relayConfirms = false;

    final r = remediation();
    expect(await r.run(), RemediationOutcome.deferred);
    expect(await storage.getEvent(mockPost), isNotNull);

    relayConfirms = true;
    expect(await r.run(), RemediationOutcome.purged);
    expect(await storage.getEvent(mockPost), isNull);
  });

  test('republishes the current profile when it is affected', () async {
    await publish(
      mock,
      EventKind.profile,
      content: encodeProfileContent(name: 'Ada', bio: 'hi', avatarHash: null),
    );

    await remediation().run();

    expect(republished.single.displayName, 'Ada');
    expect(republished.single.bio, 'hi');
    expect(republished.single.avatarBytes, isNull);
  });

  test('leaves the profile alone when a real one is already current', () async {
    await publish(
      mock,
      EventKind.profile,
      content: encodeProfileContent(name: 'Old', bio: null, avatarHash: null),
    );
    await publish(
      real,
      EventKind.profile,
      content: encodeProfileContent(name: 'New', bio: null, avatarHash: null),
      createdAt: 2,
    );

    await remediation().run();

    expect(republished, isEmpty);
  });

  test('re-issues a mock tombstone only for real, uncovered targets', () async {
    final realPost = await publish(real, EventKind.post, createdAt: 10);
    final coveredPost = await publish(real, EventKind.post, createdAt: 11);
    await publish(real, EventKind.delete, ref: coveredPost);
    final mockPost = await publish(mock, EventKind.post, createdAt: 12);

    await publish(mock, EventKind.delete, ref: realPost);
    await publish(mock, EventKind.delete, ref: coveredPost);
    await publish(mock, EventKind.delete, ref: mockPost);

    await remediation().run();

    expect(reissued, [realPost]);
  });
}

class _NoMedia implements MediaService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
