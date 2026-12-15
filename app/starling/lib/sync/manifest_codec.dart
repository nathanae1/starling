import 'dart:typed_data';

import '../services/types.dart';
import 'sealed_delivery.dart';

/// Decode a manifest response map (already CBOR-decoded) into a
/// [Manifest]. Shared by the LAN/Tor HTTP client and the libp2p stream
/// client so the two can't drift on the wire shape — the owner-side
/// counterpart is `buildManifestResponseBytes` in
/// `server/handlers/manifest_handler.dart`.
///
/// Callers keep their own "body not a CBOR map" guard (the error context
/// is per-transport) and pass [toBytes] to adapt their decoder's byte
/// shape.
Manifest parseManifestResponse(
  Map<dynamic, dynamic> decoded, {
  required Uint8List Function(dynamic) toBytes,
}) {
  final events = (decoded['events'] as List<dynamic>? ?? const [])
      .map((e) => e as Map<dynamic, dynamic>)
      .map(
        (e) => ManifestEntry(
          id: e['id'] as String,
          createdAt: e['created_at'] as int,
        ),
      )
      .toList();
  return Manifest(
    pubkey: decoded['pubkey'] as String,
    events: events,
    hasOlder: (decoded['has_older'] as bool?) ?? false,
    newFeedKey: parseManifestDelivery(decoded, feedKeyChannel, toBytes),
    newConnectionCard: parseManifestDelivery(
      decoded,
      connectionCardChannel,
      toBytes,
    ),
  );
}
