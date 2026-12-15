import 'dart:developer' as developer;

import '../services/types.dart';

/// One manifest page fetch; the pager threads the keyset cursor through.
typedef ManifestPageFetch =
    Future<Manifest> Function({int? until, String? untilId});

/// Runaway guard (50 pages × 1000 entries = 50k events). On hitting the
/// cap the pages collected so far stand — callers diff conservatively.
const int kMaxManifestPages = 50;

/// Page a peer's manifest to completion via the `until`/`until_id` keyset
/// cursor (newest-first; the cursor pair is strict, so same-second events
/// at page boundaries are never skipped). Returns every page, newest
/// first — page deliveries (`new_feed_key` etc.) ride the FIRST page.
Future<List<Manifest>> pageManifestToCompletion(
  ManifestPageFetch fetchPage, {
  int maxPages = kMaxManifestPages,
}) async {
  final pages = <Manifest>[];
  int? until;
  String? untilId;
  for (var i = 0; i < maxPages; i++) {
    final page = await fetchPage(until: until, untilId: untilId);
    pages.add(page);
    if (!page.hasOlder || page.events.isEmpty) return pages;
    final oldest = page.events.last;
    until = oldest.createdAt;
    untilId = oldest.id;
  }
  developer.log(
    'manifest paging hit the $maxPages-page cap; diffing a partial set',
    name: 'manifest_pager',
  );
  return pages;
}
