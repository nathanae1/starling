import 'dart:typed_data';

import '../services/storage_service.dart';
import '../services/types.dart';
import 'manifest_pager.dart';
import 'sync_engine.dart' show SyncTransport;

/// Result of a manifest comparison: which event IDs the peer has that we
/// don't, and what range was inspected. May also carry an inline feed-key
/// rotation delivery from the peer (Plan 13).
class ManifestDiff {
  const ManifestDiff({
    required this.missingIds,
    required this.peerEvents,
    required this.windowSince,
    this.maxCreatedAt,
    this.hasOlder = false,
    this.newFeedKey,
    this.newConnectionCard,
  });

  /// Ids to fetch, ordered oldest-first by `created_at`.
  final List<String> missingIds;
  final List<ManifestEntry> peerEvents;
  final int? windowSince;

  /// Max author `created_at` across the peer entries seen; null when the
  /// manifest (window) was empty. D1: the sync cursor advances to this —
  /// never to wall-clock — so it can't slide past author-time we haven't
  /// observed.
  final int? maxCreatedAt;

  /// The peer truncated the response at its page limit — the diff is
  /// incomplete and the caller should redo it as a full paged pass.
  /// Always false from [ManifestExchange.fetchAndDiffFull].
  final bool hasOlder;

  final SealedDelivery? newFeedKey;
  final SealedDelivery? newConnectionCard;
}

/// Asks a peer for its manifest, compares against our local event IDs for
/// the same author, and returns the diff. Used by [SyncEngine] to decide
/// what to fetch.
class ManifestExchange {
  ManifestExchange({
    required SyncTransport transport,
    required StorageService storage,
  }) : _transport = transport,
       _storage = storage;

  final SyncTransport _transport;
  final StorageService _storage;

  Future<ManifestDiff> fetchAndDiff(
    PeerConnection peer,
    Follow follow, {
    int? since,
    String? requesterPubkey,
    int? ackRotationAt,
    int? cardSeenAt,
    Uint8List? ackSig,
  }) async {
    final windowSince = since ?? follow.lastSyncedAt;
    final manifest = await _transport.fetchManifest(
      peer,
      since: windowSince,
      requesterPubkey: requesterPubkey,
      ackRotationAt: ackRotationAt,
      cardSeenAt: cardSeenAt,
      ackSig: ackSig,
    );
    if (manifest.pubkey != follow.pubkey) {
      // Peer is serving someone else's content under this connection. Drop.
      return ManifestDiff(
        missingIds: const [],
        peerEvents: const [],
        windowSince: windowSince,
      );
    }

    // Presence by id, not by author: the manifest also lists third-party
    // comments the peer re-distributes (STR-03).
    final localIds = await _storage.getExistingEventIds(
      manifest.events.map((e) => e.id),
    );
    final missing = _missingOldestFirst(manifest.events, localIds);
    return ManifestDiff(
      missingIds: [for (final e in missing) e.id],
      peerEvents: manifest.events,
      windowSince: windowSince,
      maxCreatedAt: _maxCreatedAt(manifest.events),
      hasOlder: manifest.hasOlder,
      newFeedKey: manifest.newFeedKey,
      newConnectionCard: manifest.newConnectionCard,
    );
  }

  /// Full (un-windowed) diff: pages the peer's ENTIRE manifest via the
  /// `until`/`until_id` keyset cursor and diffs against all local ids for
  /// the pubkey (D1). This is what catches events that arrived at the
  /// store out of author-time order — a late-healed relay push, a
  /// redistributed comment — which no `since`-window can see.
  ///
  /// Acks and pending deliveries ride the first page only. Entries older
  /// than [horizonSince] are never reported missing: retention evicts
  /// unviewed history past that age, and without the bound every daily
  /// full pass would re-download (then re-evict) it. The returned
  /// `windowSince` is the oldest missing entry's `created_at` — only used
  /// by the legacy `GET /events?since=` fallback for peers that predate
  /// the id-targeted fetch.
  Future<ManifestDiff> fetchAndDiffFull(
    PeerConnection peer,
    Follow follow, {
    int? horizonSince,
    String? requesterPubkey,
    int? ackRotationAt,
    int? cardSeenAt,
    Uint8List? ackSig,
  }) async {
    var first = true;
    final pages = await pageManifestToCompletion(({
      int? until,
      String? untilId,
    }) {
      final attachAcks = first;
      first = false;
      return _transport.fetchManifest(
        peer,
        until: until,
        untilId: untilId,
        requesterPubkey: attachAcks ? requesterPubkey : null,
        ackRotationAt: attachAcks ? ackRotationAt : null,
        cardSeenAt: attachAcks ? cardSeenAt : null,
        ackSig: attachAcks ? ackSig : null,
      );
    });
    final firstPage = pages.first;
    if (firstPage.pubkey != follow.pubkey) {
      return const ManifestDiff(
        missingIds: [],
        peerEvents: [],
        windowSince: null,
      );
    }

    final peerEvents = [for (final p in pages) ...p.events];
    final candidates = horizonSince == null
        ? peerEvents
        : [
            for (final e in peerEvents)
              if (e.createdAt >= horizonSince) e,
          ];
    final localIds = await _storage.getExistingEventIds(
      candidates.map((e) => e.id),
    );
    final missing = _missingOldestFirst(candidates, localIds);
    return ManifestDiff(
      missingIds: [for (final e in missing) e.id],
      peerEvents: peerEvents,
      windowSince: missing.isEmpty ? null : missing.first.createdAt,
      maxCreatedAt: _maxCreatedAt(peerEvents),
      newFeedKey: firstPage.newFeedKey,
      newConnectionCard: firstPage.newConnectionCard,
    );
  }

  /// Entries not in [localIds], deduped, ordered `(createdAt, id)`
  /// ascending so a post is fetched before the comments anchored to it.
  List<ManifestEntry> _missingOldestFirst(
    List<ManifestEntry> entries,
    Set<String> localIds,
  ) {
    final seen = <String>{};
    final missing = [
      for (final e in entries)
        if (!localIds.contains(e.id) && seen.add(e.id)) e,
    ];
    missing.sort((a, b) {
      final c = a.createdAt.compareTo(b.createdAt);
      return c != 0 ? c : a.id.compareTo(b.id);
    });
    return missing;
  }

  int? _maxCreatedAt(List<ManifestEntry> entries) {
    int? max;
    for (final e in entries) {
      if (max == null || e.createdAt > max) max = e.createdAt;
    }
    return max;
  }
}
