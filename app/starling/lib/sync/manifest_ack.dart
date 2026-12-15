import 'dart:convert';
import 'dart:typed_data';

import '../services/crypto_service.dart';

/// Possession proof for `/manifest` delivery acks (review finding S3a).
///
/// `ack_rotation_at` / `card_seen_at` mark pending key-rotation and
/// Connection-card distributions delivered, so they must come from the
/// follower they claim to — otherwise anyone asserting a victim's
/// `requester_pubkey` could permanently suppress that follower's pending
/// deliveries. The requester signs a canonical message binding both ack
/// values to the *serving owner's* pubkey:
///
///   msg = utf8("starling-manifest-ack-v1") || owner_ed25519_pubkey(32)
///         || u64be(ack_rotation_at) || u64be(card_seen_at)
///   sig = Ed25519.sign(requester_sk, blake2b256(msg))
///
/// (sign-the-digest matches the relay pairing-claim convention). Absent
/// acks are encoded as 0. Binding the owner's pubkey stops cross-owner
/// replay; same-owner replay is harmless because mark-delivered is
/// monotonic (`created_at <= acked value`).
const String manifestAckTag = 'starling-manifest-ack-v1';

Uint8List _manifestAckDigest(
  CryptoService crypto, {
  required Uint8List ownerPubkey,
  required int ackRotationAt,
  required int cardSeenAt,
}) {
  final msg = BytesBuilder(copy: false)
    ..add(utf8.encode(manifestAckTag))
    ..add(ownerPubkey)
    ..add(_u64be(ackRotationAt))
    ..add(_u64be(cardSeenAt));
  return crypto.blake2b256(msg.toBytes());
}

/// Sign the ack proof with the requester's Ed25519 secret key.
Uint8List signManifestAck(
  CryptoService crypto, {
  required Uint8List requesterSecretKey,
  required Uint8List ownerPubkey,
  required int ackRotationAt,
  required int cardSeenAt,
}) => crypto.sign(
  requesterSecretKey,
  _manifestAckDigest(
    crypto,
    ownerPubkey: ownerPubkey,
    ackRotationAt: ackRotationAt,
    cardSeenAt: cardSeenAt,
  ),
);

/// Verify an ack proof against the asserted requester pubkey.
bool verifyManifestAck(
  CryptoService crypto, {
  required Uint8List requesterPubkey,
  required Uint8List ownerPubkey,
  required int ackRotationAt,
  required int cardSeenAt,
  required Uint8List sig,
}) => crypto.verify(
  requesterPubkey,
  _manifestAckDigest(
    crypto,
    ownerPubkey: ownerPubkey,
    ackRotationAt: ackRotationAt,
    cardSeenAt: cardSeenAt,
  ),
  sig,
);

Uint8List _u64be(int value) =>
    Uint8List(8)..buffer.asByteData().setUint64(0, value, Endian.big);

/// Lowercase hex for the `ack_sig` query parameter (HTTP transport; the
/// libp2p transport carries the raw bytes in CBOR).
String hexEncodeAckSig(Uint8List sig) =>
    sig.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// Inverse of [hexEncodeAckSig]. Returns null on malformed input.
Uint8List? hexDecodeAckSig(String hex) {
  if (hex.length.isOdd) return null;
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final byte = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    if (byte == null) return null;
    out[i] = byte;
  }
  return out;
}
