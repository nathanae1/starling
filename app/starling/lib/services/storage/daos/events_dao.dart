import 'package:drift/drift.dart';

import '../database.dart';
import '../tables/events_table.dart';
import '../tables/follows_table.dart';
import '../tables/identity_table.dart';

part 'events_dao.g.dart';

@DriftAccessor(tables: [EventEntries, FollowEntries, IdentityEntries])
class EventsDao extends DatabaseAccessor<AppDatabase> with _$EventsDaoMixin {
  EventsDao(super.db);

  /// Max bound variables per `IN (...)` chunk.
  static const _kInChunk = 500;

  /// Ordered `(created_at DESC, id DESC)`. With [untilId], `(until,
  /// untilId)` is a strict keyset cursor (rows ordered after it) so
  /// same-second events truncated by [limit] are picked up by the next
  /// page; bare [until] keeps the inclusive `created_at <= until` bound.
  /// Mirrors the relay's `manifest_page` semantics (TEXT ids compare
  /// bytewise on both).
  Future<List<EventEntry>> getEvents({
    String? pubkey,
    int? since,
    int? until,
    String? untilId,
    int? limit,
  }) {
    final q = select(eventEntries);
    if (pubkey != null || since != null || until != null) {
      q.where((e) {
        Expression<bool> condition = const Constant(true);
        if (pubkey != null) {
          condition = condition & e.pubkey.equals(pubkey);
        }
        if (since != null) {
          condition = condition & e.createdAt.isBiggerOrEqualValue(since);
        }
        if (until != null) {
          if (untilId != null) {
            condition =
                condition &
                (e.createdAt.isSmallerThanValue(until) |
                    (e.createdAt.equals(until) &
                        e.id.isSmallerThanValue(untilId)));
          } else {
            condition = condition & e.createdAt.isSmallerOrEqualValue(until);
          }
        }
        return condition;
      });
    }
    q.orderBy([
      (e) => OrderingTerm.desc(e.createdAt),
      (e) => OrderingTerm.desc(e.id),
    ]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.get();
  }

  Future<EventEntry?> getEvent(String id) =>
      (select(eventEntries)..where((e) => e.id.equals(id))).getSingleOrNull();

  /// The most recent kind=2 (profile) event authored by [pubkey], or null.
  /// Profiles are latest-`created_at`-wins; this returns the authoritative
  /// row without loading every event for that author.
  Future<EventEntry?> getLatestProfile(String pubkey) {
    final q = select(eventEntries)
      ..where((e) => e.pubkey.equals(pubkey) & e.kind.equals(2))
      ..orderBy([
        (e) => OrderingTerm.desc(e.createdAt),
        (e) => OrderingTerm.desc(e.id),
      ])
      ..limit(1);
    return q.getSingleOrNull();
  }

  Future<void> upsertEvent(EventEntriesCompanion entry) =>
      into(eventEntries).insertOnConflictUpdate(entry);

  /// Returns the persisted wire-EncryptedEvent bytes for [id], if any.
  /// Set at author time on own posts; null for received events and for
  /// own posts authored before the schema v2 migration.
  Future<Uint8List?> getEncryptedPayload(String id) async {
    final row =
        await (selectOnly(eventEntries)
              ..addColumns([eventEntries.encryptedPayload])
              ..where(eventEntries.id.equals(id)))
            .getSingleOrNull();
    return row?.read(eventEntries.encryptedPayload);
  }

  Future<void> deleteEvent(String id) =>
      (delete(eventEntries)..where((e) => e.id.equals(id))).go();

  /// Feed events: kind=1 posts from own identity + active follows, with
  /// per-author kind=6 tombstones excluded. Newest first.
  Future<List<EventEntry>> getFeedEvents({int? since, int? limit}) async {
    final identity = await (select(
      identityEntries,
    )..limit(1)).getSingleOrNull();
    final follows = await (select(
      followEntries,
    )..where((f) => f.status.equals('active'))).get();

    final allPubkeys = <String>{
      if (identity != null) identity.pubkey,
      ...follows.map((f) => f.pubkey),
    };

    if (allPubkeys.isEmpty) return [];

    final q = select(eventEntries);
    q.where((e) {
      Expression<bool> condition =
          e.pubkey.isIn(allPubkeys) & e.kind.equals(1) & _notTombstoned(e);
      if (since != null) {
        condition = condition & e.createdAt.isBiggerOrEqualValue(since);
      }
      return condition;
    });
    q.orderBy([(e) => OrderingTerm.desc(e.createdAt)]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.get();
  }

  /// Reactive variant of [getFeedEvents]: re-emits on any write to
  /// `event_entries`, `follow_entries`, or `identity_entries`, regardless of
  /// which path stored it (sync pull, inbound push, background sync on this
  /// connection, own publish). Membership is expressed as subqueries rather
  /// than pre-fetched pubkey sets so the whole thing is one watchable
  /// statement — drift tracks all three tables as stream dependencies.
  Stream<List<EventEntry>> watchFeedEvents({int? limit}) {
    final identityPubkeys = selectOnly(identityEntries)
      ..addColumns([identityEntries.pubkey]);
    final followPubkeys = selectOnly(followEntries)
      ..addColumns([followEntries.pubkey])
      ..where(followEntries.status.equals('active'));

    final q = select(eventEntries)
      ..where(
        (e) =>
            (e.pubkey.isInQuery(identityPubkeys) |
                e.pubkey.isInQuery(followPubkeys)) &
            e.kind.equals(1) &
            _notTombstoned(e),
      )
      ..orderBy([(e) => OrderingTerm.desc(e.createdAt)]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.watch();
  }

  /// Reactive variant of [getProfilePosts].
  Stream<List<EventEntry>> watchProfilePosts(String pubkey, {int? limit}) {
    final q = select(eventEntries)
      ..where(
        (e) => e.pubkey.equals(pubkey) & e.kind.equals(1) & _notTombstoned(e),
      )
      ..orderBy([(e) => OrderingTerm.desc(e.createdAt)]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.watch();
  }

  /// Reactive variant of [getEventsByRef].
  Stream<List<EventEntry>> watchEventsByRef(String refId, {int? kind}) {
    final q = select(eventEntries)
      ..where((e) {
        Expression<bool> condition = e.refId.equals(refId);
        if (kind != null) {
          condition = condition & e.kind.equals(kind);
        }
        return condition;
      })
      ..orderBy([(e) => OrderingTerm.asc(e.createdAt)]);
    return q.watch();
  }

  /// Posts authored by [pubkey] for grid display: kind=1 only, deletes
  /// (kind=6 with matching ref_id) excluded. Newest first.
  Future<List<EventEntry>> getProfilePosts(String pubkey, {int? limit}) {
    final q = select(eventEntries);
    q.where(
      (e) => e.pubkey.equals(pubkey) & e.kind.equals(1) & _notTombstoned(e),
    );
    q.orderBy([(e) => OrderingTerm.desc(e.createdAt)]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.get();
  }

  /// Events whose `ref_id == refId`, ordered ASC by `created_at`. Optional
  /// `kind` filter narrows to one event kind (4=comment, 5=like, 6=delete).
  Future<List<EventEntry>> getEventsByRef(String refId, {int? kind}) {
    final q = select(eventEntries);
    q.where((e) {
      Expression<bool> condition = e.refId.equals(refId);
      if (kind != null) {
        condition = condition & e.kind.equals(kind);
      }
      return condition;
    });
    q.orderBy([(e) => OrderingTerm.asc(e.createdAt)]);
    return q.get();
  }

  /// The owner's *servable* set, paged: what `GET /manifest?include_comments`
  /// lists and `GET /events` serves. See [_servable]. Same ordering and
  /// `(until, untilId)` keyset semantics as [getEvents].
  Future<List<EventEntry>> getServableEvents(
    String ownerPubkey, {
    int? since,
    int? until,
    String? untilId,
    int? limit,
  }) {
    final q = select(eventEntries);
    q.where((e) {
      var condition = _servable(e, ownerPubkey);
      if (since != null) {
        condition = condition & e.createdAt.isBiggerOrEqualValue(since);
      }
      if (until != null) {
        if (untilId != null) {
          condition =
              condition &
              (e.createdAt.isSmallerThanValue(until) |
                  (e.createdAt.equals(until) &
                      e.id.isSmallerThanValue(untilId)));
        } else {
          condition = condition & e.createdAt.isSmallerOrEqualValue(until);
        }
      }
      return condition;
    });
    q.orderBy([
      (e) => OrderingTerm.desc(e.createdAt),
      (e) => OrderingTerm.desc(e.id),
    ]);
    if (limit != null) {
      q.limit(limit);
    }
    return q.get();
  }

  /// The servable subset of [ids], ordered `(created_at ASC, id ASC)` so a
  /// post precedes the comments anchored to it. Backs `POST /events/fetch`;
  /// ids outside the servable set are silently dropped — this predicate is
  /// the access-control boundary for id-targeted fetches.
  Future<List<EventEntry>> getServableEventsByIds(
    String ownerPubkey,
    List<String> ids,
  ) async {
    if (ids.isEmpty) return const [];
    final out = <EventEntry>[];
    for (var i = 0; i < ids.length; i += _kInChunk) {
      final chunk = ids.sublist(i, (i + _kInChunk).clamp(0, ids.length));
      final q = select(eventEntries)
        ..where((e) => e.id.isIn(chunk) & _servable(e, ownerPubkey));
      out.addAll(await q.get());
    }
    out.sort((a, b) {
      final c = a.createdAt.compareTo(b.createdAt);
      return c != 0 ? c : a.id.compareTo(b.id);
    });
    return out;
  }

  /// Which of [ids] are stored locally.
  Future<Set<String>> getExistingEventIds(Iterable<String> ids) async {
    final all = ids.toList();
    final out = <String>{};
    for (var i = 0; i < all.length; i += _kInChunk) {
      final chunk = all.sublist(i, (i + _kInChunk).clamp(0, all.length));
      final q = selectOnly(eventEntries)
        ..addColumns([eventEntries.id])
        ..where(eventEntries.id.isIn(chunk));
      for (final row in await q.get()) {
        out.add(row.read(eventEntries.id)!);
      }
    }
    return out;
  }

  /// Events the owner hands to followers (STR-03):
  ///   - own events, or
  ///   - a third-party comment (kind=4) whose `ref_id` is an own event, or
  ///   - a third-party delete (kind=6) of such a comment by the comment's
  ///     own author.
  /// Third-party likes and unlikes are deliberately NOT re-distributed.
  /// Chatroom kinds (100-103) are excluded throughout: they're
  /// membership-scoped (room key) and must never be re-encrypted under the
  /// feed key and handed to followers.
  Expression<bool> _servable($EventEntriesTable e, String ownerPubkey) {
    final own = alias(eventEntries, 'srv_own');
    final ownIds = selectOnly(own)
      ..addColumns([own.id])
      ..where(own.pubkey.equals(ownerPubkey));

    final own2 = alias(eventEntries, 'srv_own2');
    final ownIds2 = selectOnly(own2)
      ..addColumns([own2.id])
      ..where(own2.pubkey.equals(ownerPubkey));
    final cm = alias(eventEntries, 'srv_cm');
    final sameAuthorComments = selectOnly(cm)
      ..addColumns([cm.id])
      ..where(
        cm.kind.equals(4) &
            cm.pubkey.equalsExp(e.pubkey) &
            cm.refId.isInQuery(ownIds2),
      );

    final notRoom =
        e.kind.isSmallerThanValue(100) | e.kind.isBiggerThanValue(103);
    return notRoom &
        (e.pubkey.equals(ownerPubkey) |
            (e.kind.equals(4) & e.refId.isInQuery(ownIds)) |
            (e.kind.equals(6) & e.refId.isInQuery(sameAuthorComments)));
  }

  Future<bool> isEventSaved(String id) async {
    final row = await (select(
      eventEntries,
    )..where((e) => e.id.equals(id))).getSingleOrNull();
    return row != null && row.isSaved == 1;
  }

  Future<void> setEventSaved(String id, bool saved) =>
      (update(eventEntries)..where((e) => e.id.equals(id))).write(
        EventEntriesCompanion(isSaved: Value(saved ? 1 : 0)),
      );

  Future<void> setLastViewed(String id, int timestamp) =>
      (update(eventEntries)..where((e) => e.id.equals(id))).write(
        EventEntriesCompanion(lastViewed: Value(timestamp)),
      );

  Future<int> evictOldEvents(
    int maxAgeSeconds,
    int graceLastViewedSeconds, {
    required int now,
  }) {
    final cutoff = now - maxAgeSeconds;
    final graceCutoff = now - graceLastViewedSeconds;

    return (delete(eventEntries)..where(
          (e) =>
              e.isOwn.equals(0) &
              e.isSaved.equals(0) &
              e.createdAt.isSmallerThanValue(cutoff) &
              (e.lastViewed.isNull() |
                  e.lastViewed.isSmallerThanValue(graceCutoff)),
        ))
        .go();
  }

  /// Returns the raw `media_refs` JSON strings for events flagged is_saved=1
  /// or is_own=1. Used by retention to compute the pin set — media hashes
  /// referenced from saved/own events must survive cache eviction.
  Future<List<String>> getPinnedMediaRefsJson() async {
    final rows =
        await (select(eventEntries)..where(
              (e) =>
                  (e.isSaved.equals(1) | e.isOwn.equals(1)) &
                  e.mediaRefs.isNotNull(),
            ))
            .get();
    return [
      for (final r in rows)
        if (r.mediaRefs != null && r.mediaRefs!.isNotEmpty) r.mediaRefs!,
    ];
  }

  /// `id NOT IN (SELECT ref_id FROM event_entries WHERE kind=6 AND
  /// pubkey=outer.pubkey AND ref_id IS NOT NULL)` — covered by `idx_events_ref`.
  Expression<bool> _notTombstoned($EventEntriesTable e) {
    final inner = alias(eventEntries, 'tomb');
    final tombstones = selectOnly(inner)
      ..addColumns([inner.refId])
      ..where(
        inner.kind.equals(6) &
            inner.pubkey.equalsExp(e.pubkey) &
            inner.refId.isNotNull(),
      );
    return e.id.isNotInQuery(tombstones);
  }
}
