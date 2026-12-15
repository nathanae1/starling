import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:starling/models/encrypted_event.dart';
import 'package:starling/models/event_kind.dart';
import 'package:starling/models/envelope.dart';
import 'package:starling/models/protocol_version.dart';
import 'package:starling/server/handlers/events_handler.dart';
import '../helpers/mocks/mock_clock.dart';
import '../helpers/mocks/mock_content_key_service.dart';
import 'package:starling/services/storage/database.dart';
import 'package:starling/services/storage/drift_storage_service.dart';
import 'package:starling/services/types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart';

import 'fixtures.dart';

void main() {
  late AppDatabase db;
  late DriftStorageService storage;
  late MockContentKeyService contentKey;
  late Identity identity;

  setUp(() async {
    db = AppDatabase.memory();
    storage = DriftStorageService(db, MockClock());
    contentKey = MockContentKeyService();
    identity = buildIdentity();
    await storage.saveIdentity(identity);
  });

  tearDown(() async {
    await db.close();
  });

  Future<Response> get(String path) async {
    final handler = eventsHandler(
      storage: storage,
      contentKey: contentKey,
      identityLookup: () async => identity,
    );
    return handler(Request('GET', Uri.parse('http://localhost$path')));
  }

  Future<Envelope> decode(Response res) async {
    final bytes = Uint8List.fromList(
      await res.read().expand((c) => c).toList(),
    );
    return Envelope.fromBytes(bytes);
  }

  test('returns envelope with version + event items for own events', () async {
    await storage.saveEvent(
      buildEvent(id: 'a', pubkey: identity.pubkey, createdAt: 100),
    );
    await storage.saveEvent(
      buildEvent(id: 'b', pubkey: identity.pubkey, createdAt: 200),
    );
    final res = await get('/events?since=0');
    expect(res.statusCode, 200);
    expect(res.headers['content-type'], 'application/cbor');

    final envelope = await decode(res);
    expect(envelope.version, kStarlingProtocolVersion);
    expect(envelope.items, hasLength(2));
    for (final item in envelope.items) {
      expect(item.type, 'event');
      final encrypted = EncryptedEvent.fromBytes(item.payload);
      expect(encrypted.pubkey, identity.pubkey);
    }
  });

  test('excludes foreign-pubkey events', () async {
    await storage.saveEvent(
      buildEvent(id: 'mine', pubkey: identity.pubkey, createdAt: 100),
    );
    await storage.saveEvent(
      buildEvent(id: 'theirs', pubkey: 'OTHERPUBKEY', createdAt: 100),
    );
    final envelope = await decode(await get('/events?since=0'));
    expect(envelope.items, hasLength(1));
    final encrypted = EncryptedEvent.fromBytes(envelope.items.first.payload);
    expect(encrypted.pubkey, identity.pubkey);
  });

  test('since filter applied', () async {
    await storage.saveEvent(
      buildEvent(id: 'old', pubkey: identity.pubkey, createdAt: 50),
    );
    await storage.saveEvent(
      buildEvent(id: 'new', pubkey: identity.pubkey, createdAt: 200),
    );
    final envelope = await decode(await get('/events?since=100'));
    expect(envelope.items, hasLength(1));
    final encrypted = EncryptedEvent.fromBytes(envelope.items.first.payload);
    expect(encrypted.createdAt, 200);
  });

  test('invalid since → 400', () async {
    final res = await get('/events?since=abc');
    expect(res.statusCode, 400);
  });

  test('returns 503 when identity is null', () async {
    final handler = eventsHandler(
      storage: storage,
      contentKey: contentKey,
      identityLookup: () async => null,
    );
    final res = await handler(
      Request('GET', Uri.parse('http://localhost/events')),
    );
    expect(res.statusCode, 503);
  });

  group('STR-03 servable set', () {
    // Distinct created_at per event so the (mock-)encrypted items can be
    // identified by timestamp.
    Future<void> seed() async {
      final me = identity.pubkey;
      await storage.saveEvent(
        buildEvent(id: 'post', pubkey: me, createdAt: 10),
      );
      await storage.saveEvent(
        buildEvent(
          id: 'cmt',
          pubkey: 'CAROL',
          createdAt: 20,
          kind: EventKind.comment,
        ).copyWith(ref: 'post'),
      );
      await storage.saveEvent(
        buildEvent(
          id: 'like',
          pubkey: 'CAROL',
          createdAt: 30,
          kind: EventKind.like,
        ).copyWith(ref: 'post'),
      );
      await storage.saveEvent(
        buildEvent(
          id: 'cmt-del',
          pubkey: 'CAROL',
          createdAt: 40,
          kind: EventKind.delete,
        ).copyWith(ref: 'cmt'),
      );
      await storage.saveEvent(
        buildEvent(
          id: 'dave-del',
          pubkey: 'DAVE',
          createdAt: 50,
          kind: EventKind.delete,
        ).copyWith(ref: 'cmt'),
      );
      await storage.saveEvent(
        buildEvent(
          id: 'room',
          pubkey: me,
          createdAt: 60,
          kind: const EventKind(102),
        ).copyWith(ref: 'post'),
      );
      await storage.saveEvent(
        buildEvent(id: 'friend-post', pubkey: 'FRIEND', createdAt: 70),
      );
    }

    List<int> timestamps(Envelope env) => [
      for (final i in env.items) EncryptedEvent.fromBytes(i.payload).createdAt,
    ];

    Future<Response> fetch(Object body) async {
      final handler = eventsFetchHandler(
        storage: storage,
        contentKey: contentKey,
        identityLookup: () async => identity,
      );
      return handler(
        Request(
          'POST',
          Uri.parse('http://localhost/events/fetch'),
          body: body is Uint8List ? body : cbor.encode(body as Map),
        ),
      );
    }

    test('GET /events serves own + comments + author deletes, not '
        'third-party likes', () async {
      await seed();
      final env = await decode(await get('/events?since=0'));
      expect(timestamps(env)..sort(), equals([10, 20, 40]));
    });

    test('POST /events/fetch serves exactly the requested servable ids, '
        'oldest first', () async {
      await seed();
      final res = await fetch({
        'ids': [
          'cmt-del',
          'post',
          'like',
          'dave-del',
          'room',
          'friend-post',
          'nope',
          'cmt',
        ],
      });
      expect(res.statusCode, 200);
      expect(res.headers['content-type'], 'application/cbor');
      expect(timestamps(await decode(res)), equals([10, 20, 40]));

      final one = await fetch({
        'ids': ['cmt'],
      });
      expect(timestamps(await decode(one)), equals([20]));
    });

    test(
      'POST /events/fetch rejects malformed or oversized requests',
      () async {
        expect(
          (await fetch({
            'ids': List.generate(kMaxFetchIds + 1, (i) => 'id$i'),
          })).statusCode,
          400,
        );
        expect(
          (await fetch({
            'ids': [1, 2],
          })).statusCode,
          400,
        );
        expect((await fetch({'nope': []})).statusCode, 400);
        expect((await fetch(Uint8List.fromList([0xff, 0x00]))).statusCode, 400);
        expect((await fetch(Uint8List(0))).statusCode, 400);
        expect(
          (await fetch({
            'ids': List.generate(kMaxFetchIds, (i) => 'id$i'),
          })).statusCode,
          200,
        );
      },
    );
  });
}
