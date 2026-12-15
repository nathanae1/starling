import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:shelf/shelf.dart';

import '../../models/envelope.dart';
import '../../models/event.dart';
import '../../models/protocol_version.dart';
import '../../services/content_key_service.dart';
import '../../services/plaintext_event_remediation.dart';
import '../../services/storage_service.dart';
import '../../services/types.dart';

/// `GET /events?since={ts}` — CBOR `Envelope` of `EnvelopeItem(type:'event')`.
///
/// Legacy window fetch, kept for peers that predate `POST /events/fetch`
/// (STR-03). Serves the owner's servable set (see
/// [StorageService.getServableEvents]):
///   1. The owner's own events (kind=1 posts, kind=4 outgoing comments,
///      kind=5 likes, kind=6 deletes/unlikes).
///   2. Third-party comments on the owner's events, and those comments'
///      deletes by their author — pushed via `POST /events` and
///      re-distributed to other followers. Third-party likes are not.
///
/// Own events authored after the schema-v2 migration ship as the original
/// wire-format `EncryptedEvent` bytes captured at author time — the only
/// way to keep the per-message AEAD key aligned with the media blobs that
/// were encrypted under that same author-time `msgSeq`. Re-distributed
/// third-party events (and own events from before the migration) are
/// re-encrypted on the fly under the owner's current chain root with a
/// fresh `msgSeq`. The receiver derives the event id from the inner
/// signed `Event` and verifies the inner Ed25519 signature.
Handler eventsHandler({
  required StorageService storage,
  required ContentKeyService contentKey,
  required Future<Identity?> Function() identityLookup,
  int pageLimit = 500,
}) {
  return (Request request) async {
    final identity = await identityLookup();
    if (identity == null) {
      return Response(503, body: 'not ready');
    }
    final params = request.url.queryParameters;
    int? since;
    if (params.containsKey('since')) {
      since = int.tryParse(params['since']!);
      if (since == null) {
        return Response(400, body: 'invalid since');
      }
    }
    final envelope = await buildEventsEnvelope(
      storage: storage,
      contentKey: contentKey,
      identity: identity,
      since: since,
      pageLimit: pageLimit,
    );
    return Response.ok(
      envelope.toBytes(),
      headers: const {'content-type': 'application/cbor'},
    );
  };
}

/// Max ids per `POST /events/fetch` request. Mirrors the relay's
/// `starling_wire::fetch::MAX_FETCH_IDS`.
const int kMaxFetchIds = 200;

/// `POST /events/fetch` — body CBOR `{ids: [string]}` (≤ [kMaxFetchIds]).
/// Returns a CBOR `Envelope` of exactly the requested ids that are in the
/// owner's servable set, oldest first. Unknown / non-servable ids are
/// silently omitted. The id-targeted fetch the sync engine uses to pull
/// exactly its manifest diff (STR-03).
Handler eventsFetchHandler({
  required StorageService storage,
  required ContentKeyService contentKey,
  required Future<Identity?> Function() identityLookup,
}) {
  return (Request request) async {
    final identity = await identityLookup();
    if (identity == null) {
      return Response(503, body: 'not ready');
    }
    final body = await request.read().expand((c) => c).toList();
    final ids = parseFetchIdsRequest(Uint8List.fromList(body));
    if (ids == null) {
      return Response(400, body: 'invalid fetch request');
    }
    final envelope = await buildEventsEnvelopeByIds(
      storage: storage,
      contentKey: contentKey,
      identity: identity,
      ids: ids,
    );
    return Response.ok(
      envelope.toBytes(),
      headers: const {'content-type': 'application/cbor'},
    );
  };
}

/// Parses a `{ids: [string]}` fetch request. Null when malformed or over
/// [kMaxFetchIds]. Shared by the HTTP and libp2p servers.
List<String>? parseFetchIdsRequest(Uint8List bytes) {
  if (bytes.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = cbor.decode(bytes);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final raw = decoded['ids'];
  if (raw is! List || raw.length > kMaxFetchIds) return null;
  final ids = <String>[];
  for (final id in raw) {
    if (id is! String) return null;
    ids.add(id);
  }
  return ids;
}

/// Pure envelope build for `/events` / `/starling/sync/events/1`. Persists
/// the bumped `msgSeqCounter` if any fallback re-encryptions ran.
Future<Envelope> buildEventsEnvelope({
  required StorageService storage,
  required ContentKeyService contentKey,
  required Identity identity,
  int? since,
  int pageLimit = 500,
}) async {
  final events = await storage.getServableEvents(
    identity.pubkey,
    since: since,
    limit: pageLimit,
  );
  return _envelopeFor(storage, contentKey, identity, events);
}

/// Pure envelope build for `/events/fetch` /
/// `/starling/sync/events-fetch/1`.
Future<Envelope> buildEventsEnvelopeByIds({
  required StorageService storage,
  required ContentKeyService contentKey,
  required Identity identity,
  required List<String> ids,
}) async {
  final events = await storage.getServableEventsByIds(identity.pubkey, ids);
  return _envelopeFor(storage, contentKey, identity, events);
}

Future<Envelope> _envelopeFor(
  StorageService storage,
  ContentKeyService contentKey,
  Identity identity,
  List<Event> servable,
) async {
  // Defense-in-depth: the DAO already excludes chatroom kinds (100-103)
  // from this seam; never re-encrypt a room event under the feed key and
  // serve it to followers.
  final events = servable.where((e) => !e.kind.isRoomScoped).toList();
  // For each event row, prefer the persisted wire-EncryptedEvent
  // captured at author time — that's the only encryption whose msgSeq
  // matches the media blobs on disk. Fall back to on-the-fly re-encrypt
  // for re-distributed third-party events (no media) and for own events
  // from before the v2 migration (no stored payload). The fresh-msgSeq
  // counter only advances when the fallback fires.
  var nextSeq = identity.msgSeqCounter;
  final items = <EnvelopeItem>[];
  for (final event in events) {
    if (event.pubkey == identity.pubkey) {
      final stored = await storage.getEncryptedPayload(event.id);
      // Plaintext from the pre-STR-02 mock content key: serve nothing
      // (its id isn't a real BLAKE2b id, so re-encrypting can't help).
      // PlaintextEventRemediation purges these rows.
      if (stored != null && isMockEncryptedPayload(stored)) continue;
      if (stored != null) {
        items.add(EnvelopeItem(type: 'event', payload: stored));
        continue;
      }
    }
    final msgSeq = nextSeq++;
    final encrypted = contentKey.encryptEvent(
      event,
      identity.feedKey,
      identity.feedKeyEpoch,
      msgSeq,
    );
    items.add(EnvelopeItem(type: 'event', payload: encrypted.toBytes()));
  }
  if (nextSeq != identity.msgSeqCounter) {
    await storage.saveIdentity(identity.copyWith(msgSeqCounter: nextSeq));
  }
  return Envelope(version: kStarlingProtocolVersion, items: items);
}
