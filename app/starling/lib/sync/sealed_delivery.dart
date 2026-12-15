import 'dart:typed_data';

import '../services/crypto/crockford_base32.dart';
import '../services/crypto_service.dart';
import '../services/storage_service.dart';
import '../services/types.dart';
import 'manifest_ack.dart';

/// Sealed per-follower delivery — the one construction behind feed-key
/// rotation (Plan 13) and Connection-card distribution (Plan 15).
///
/// Lifecycle: the owner seals a payload to each accepted follower and
/// queues it ([sealAndQueueForAcceptedFollowers]); the owner's `/manifest`
/// attaches the latest pending row per kind ([attachPendingDeliveries],
/// behind the S4 accepted-follower gate) and marks rows delivered on a
/// signed ack ([applyDeliveryAcks], S3a possession proof); the follower
/// unseals with the reversed DH derivation ([unsealDeliveryPayload]);
/// follower removal clears every kind's rows ([clearPendingDeliveriesFor]).
///
/// Each kind is a [SealedDeliveryChannel] in [sealedDeliveryChannels].
/// Adding a kind means adding a channel — the acceptance gate, removal
/// sweep, and transport parsing then cover it automatically. The one thing
/// that does NOT generalize is the ack digest (`manifest_ack.dart`): it is
/// a fixed two-slot construction (`ack_rotation_at`, `card_seen_at`), so a
/// third kind needs a versioned `starling-manifest-ack-v2` message.
///
/// Storage intentionally stays two separate tables/DAOs — the channels
/// close over the existing [StorageService] methods.

/// Seal [plaintext] to [recipientEdPk]: XChaCha20-Poly1305 under the
/// X25519 DH shared key with [createdAt] bound into the derivation, so a
/// replayed delivery with a tampered `created_at` changes the key and
/// fails AEAD decryption. `requester` = the sender/author, `responder` =
/// the recipient (the follow-handshake key-exchange convention); the
/// recipient reverses them to derive the same key.
SealedDelivery sealDeliveryPayload(
  CryptoService crypto, {
  required Uint8List senderEdPk,
  required Uint8List senderSecretKey,
  required Uint8List recipientEdPk,
  required Uint8List plaintext,
  required int createdAt,
}) {
  final myXSk = crypto.ed25519ToX25519SecretKey(senderSecretKey);
  final theirXPk = crypto.ed25519ToX25519PublicKey(recipientEdPk);
  final shared = crypto.deriveSharedKey(
    myXSk,
    theirXPk,
    senderEdPk,
    recipientEdPk,
    createdAt,
  );
  final nonce = crypto.randomBytes(24);
  return SealedDelivery(
    payload: crypto.encrypt(plaintext, nonce, shared),
    nonce: nonce,
    createdAt: createdAt,
  );
}

/// Recipient side of [sealDeliveryPayload] — same derivation with the
/// roles reversed. Throws on AEAD failure (tampered payload, wrong
/// recipient, or a replay with a doctored `created_at`).
Uint8List unsealDeliveryPayload(
  CryptoService crypto, {
  required Uint8List senderEdPk,
  required Uint8List recipientEdPk,
  required Uint8List recipientSecretKey,
  required SealedDelivery delivery,
}) {
  final myXSk = crypto.ed25519ToX25519SecretKey(recipientSecretKey);
  final theirXPk = crypto.ed25519ToX25519PublicKey(senderEdPk);
  final shared = crypto.deriveSharedKey(
    myXSk,
    theirXPk,
    senderEdPk,
    recipientEdPk,
    delivery.createdAt,
  );
  return crypto.decrypt(delivery.payload, delivery.nonce, shared);
}

/// One delivery kind: its manifest/wire field names and the storage
/// methods its pending rows live behind.
class SealedDeliveryChannel {
  const SealedDeliveryChannel({
    required this.manifestField,
    required this.payloadField,
    required this.latestPending,
    required this.markDelivered,
    required this.enqueue,
    required this.clearFor,
  });

  /// Key in the manifest response map (`new_feed_key` /
  /// `new_connection_card`). Wire-pinned.
  final String manifestField;

  /// Key of the ciphertext inside the manifest entry (`encrypted_feed_key`
  /// / `encrypted_card`). Wire-pinned.
  final String payloadField;

  final Future<SealedDelivery?> Function(
    StorageService storage,
    String targetPubkey,
  )
  latestPending;

  final Future<void> Function(
    StorageService storage,
    String targetPubkey,
    int upTo,
  )
  markDelivered;

  final Future<void> Function(
    StorageService storage,
    String targetPubkey,
    SealedDelivery delivery,
  )
  enqueue;

  final Future<void> Function(StorageService storage, String targetPubkey)
  clearFor;
}

/// Plan 13: the rotated feed key, sealed per remaining follower.
final SealedDeliveryChannel feedKeyChannel = SealedDeliveryChannel(
  manifestField: 'new_feed_key',
  payloadField: 'encrypted_feed_key',
  latestPending: (storage, targetPubkey) async {
    final row = await storage.latestPendingDistributionFor(targetPubkey);
    if (row == null) return null;
    return SealedDelivery(
      payload: row.encryptedFeedKey,
      nonce: row.nonce,
      createdAt: row.createdAt,
    );
  },
  markDelivered: (storage, targetPubkey, upTo) =>
      storage.markDistributionsDelivered(targetPubkey, upTo),
  enqueue: (storage, targetPubkey, delivery) =>
      storage.addPendingKeyDistribution(
        targetPubkey: targetPubkey,
        encryptedFeedKey: delivery.payload,
        nonce: delivery.nonce,
        createdAt: delivery.createdAt,
      ),
  clearFor: (storage, targetPubkey) =>
      storage.clearPendingDistributionsFor(targetPubkey),
);

/// Plan 15: the owner's updated Connection card
/// (`ConnectionCard.toBytes()`), sealed per follower.
final SealedDeliveryChannel connectionCardChannel = SealedDeliveryChannel(
  manifestField: 'new_connection_card',
  payloadField: 'encrypted_card',
  latestPending: (storage, targetPubkey) async {
    final row = await storage.latestPendingCardFor(targetPubkey);
    if (row == null) return null;
    return SealedDelivery(
      payload: row.encryptedCard,
      nonce: row.nonce,
      createdAt: row.createdAt,
    );
  },
  markDelivered: (storage, targetPubkey, upTo) =>
      storage.markCardDistributionsDelivered(targetPubkey, upTo),
  enqueue: (storage, targetPubkey, delivery) => storage.queueCardDistribution(
    targetPubkey: targetPubkey,
    encryptedCard: delivery.payload,
    nonce: delivery.nonce,
    createdAt: delivery.createdAt,
  ),
  clearFor: (storage, targetPubkey) =>
      storage.clearCardDistributionsFor(targetPubkey),
);

/// Every delivery kind, in manifest attachment order (feed key first —
/// the order existing clients see today).
final List<SealedDeliveryChannel> sealedDeliveryChannels = [
  feedKeyChannel,
  connectionCardChannel,
];

/// Owner queue loop: seal [plaintext] once per accepted follower (minus
/// [exclude]) under [createdAt] and queue it on [channel]. Followers
/// removed after queuing are handled by [clearPendingDeliveriesFor] and by
/// the attach-time acceptance gate (S4).
Future<void> sealAndQueueForAcceptedFollowers({
  required CryptoService crypto,
  required StorageService storage,
  required SealedDeliveryChannel channel,
  required Identity identity,
  required Uint8List secretKey,
  required Uint8List plaintext,
  required int createdAt,
  Set<String> exclude = const {},
}) async {
  final myEdPk = crockfordBase32Decode(identity.pubkey);
  final followers = await storage.getAcceptedFollowerPubkeys();
  for (final followerPubkey in followers) {
    if (exclude.contains(followerPubkey)) continue;
    final delivery = sealDeliveryPayload(
      crypto,
      senderEdPk: myEdPk,
      senderSecretKey: secretKey,
      recipientEdPk: crockfordBase32Decode(followerPubkey),
      plaintext: plaintext,
      createdAt: createdAt,
    );
    await channel.enqueue(storage, followerPubkey, delivery);
  }
}

/// Attach each channel's latest pending delivery for [requesterPubkey] to
/// the manifest [response] — only when the requester is a *current*
/// accepted follower. The S4 gate lives inside so no channel (present or
/// future) can be attached without it; it also covers rows queued after a
/// removal raced in (removal itself clears rows via
/// [clearPendingDeliveriesFor]).
Future<void> attachPendingDeliveries(
  StorageService storage,
  String requesterPubkey,
  Map<String, dynamic> response,
) async {
  if (!await storage.isAcceptedFollower(requesterPubkey)) return;
  for (final channel in sealedDeliveryChannels) {
    final pending = await channel.latestPending(storage, requesterPubkey);
    if (pending == null) continue;
    response[channel.manifestField] = <String, dynamic>{
      channel.payloadField: pending.payload,
      'nonce': pending.nonce,
      'created_at': pending.createdAt,
    };
  }
}

/// Apply delivery acks (`ack_rotation_at` / `card_seen_at`) — but only
/// with a valid possession proof (S3a). Without one the acks are silently
/// ignored: the shared manifest byte-builder can't express a 400, and our
/// own clients always sign their acks. Same-owner replay is harmless
/// (mark-delivered is monotonic); cross-owner replay is blocked by the
/// owner-pubkey binding inside the digest.
Future<void> applyDeliveryAcks({
  required CryptoService crypto,
  required StorageService storage,
  required Identity identity,
  required String requesterPubkey,
  int? ackRotationAt,
  int? cardSeenAt,
  Uint8List? ackSig,
}) async {
  if (ackRotationAt == null && cardSeenAt == null) return;
  if (!_ackProofValid(
    crypto,
    identity: identity,
    requesterPubkey: requesterPubkey,
    ackRotationAt: ackRotationAt,
    cardSeenAt: cardSeenAt,
    ackSig: ackSig,
  )) {
    return;
  }
  if (ackRotationAt != null) {
    await feedKeyChannel.markDelivered(storage, requesterPubkey, ackRotationAt);
  }
  if (cardSeenAt != null) {
    await connectionCardChannel.markDelivered(
      storage,
      requesterPubkey,
      cardSeenAt,
    );
  }
}

/// Clear every channel's pending rows for [pubkey]. THE follower-removal
/// entry point (S4): unconditional across all kinds, so the rows die even
/// when a kind's producer service isn't wired.
Future<void> clearPendingDeliveriesFor(
  StorageService storage,
  String pubkey,
) async {
  for (final channel in sealedDeliveryChannels) {
    await channel.clearFor(storage, pubkey);
  }
}

/// Parse one channel's entry out of a decoded manifest map, or null when
/// absent. [toBytes] adapts the transport's byte shape (the CBOR decoders
/// hand back `Uint8List` or `List<int>` depending on path).
SealedDelivery? parseManifestDelivery(
  Map<dynamic, dynamic> decoded,
  SealedDeliveryChannel channel,
  Uint8List Function(dynamic) toBytes,
) {
  final raw = decoded[channel.manifestField];
  if (raw is! Map) return null;
  return SealedDelivery(
    payload: toBytes(raw[channel.payloadField]),
    nonce: toBytes(raw['nonce']),
    createdAt: raw['created_at'] as int,
  );
}

/// True when [ackSig] proves the requester controls [requesterPubkey] for
/// exactly these ack values against this owner. Malformed pubkeys and
/// missing signatures simply fail.
bool _ackProofValid(
  CryptoService crypto, {
  required Identity identity,
  required String requesterPubkey,
  required int? ackRotationAt,
  required int? cardSeenAt,
  required Uint8List? ackSig,
}) {
  if (ackSig == null) return false;
  final Uint8List requesterPk;
  try {
    requesterPk = crockfordBase32Decode(requesterPubkey);
  } catch (_) {
    return false;
  }
  return verifyManifestAck(
    crypto,
    requesterPubkey: requesterPk,
    ownerPubkey: crockfordBase32Decode(identity.pubkey),
    ackRotationAt: ackRotationAt ?? 0,
    cardSeenAt: cardSeenAt ?? 0,
    sig: ackSig,
  );
}
