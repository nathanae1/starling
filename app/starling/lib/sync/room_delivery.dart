import 'dart:typed_data';

import 'package:cbor/simple.dart';

import '../services/crypto/crockford_base32.dart';
import '../services/crypto_service.dart';
import '../services/storage_service.dart';
import '../services/types.dart';
import 'sealed_delivery.dart';

/// Wire wrappers for the two Plan 17 chatroom EnvelopeItem types delivered
/// over the outbound queue (`enqueueTyped`) and re-hydrated in `room_ingest`.
///
/// Neither is an `Event`: a `room-key` carries a DH-sealed room key; a
/// `room-event` wraps an `EncryptedEvent` with the roomId in cleartext so the
/// receiver can pick the room key *before* decrypting (the roomId is not
/// visible inside the ciphertext).

/// A sealed room key delivered as a `room-key` item. [sealed] is the 32-byte
/// room key DH-sealed via [sealDeliveryPayload]; [sender] names the sealer
/// (the creator/admin) so the recipient can reverse the DH. A forged [sender]
/// cannot produce a valid seal, so unsealing doubles as a possession proof.
class RoomKeyDelivery {
  const RoomKeyDelivery({
    required this.roomId,
    required this.sender,
    required this.epoch,
    required this.validFrom,
    required this.sealed,
  });

  final String roomId;
  final String sender;
  final int epoch;
  final int validFrom;
  final SealedDelivery sealed;

  Uint8List toBytes() => Uint8List.fromList(
    cbor.encode({
      'room_id': roomId,
      'sender': sender,
      'epoch': epoch,
      'valid_from': validFrom,
      'sealed': {
        'payload': sealed.payload,
        'nonce': sealed.nonce,
        'created_at': sealed.createdAt,
      },
    }),
  );

  static RoomKeyDelivery fromBytes(Uint8List bytes) {
    final m = cbor.decode(bytes) as Map<dynamic, dynamic>;
    final s = m['sealed'] as Map<dynamic, dynamic>;
    return RoomKeyDelivery(
      roomId: m['room_id'] as String,
      sender: m['sender'] as String,
      epoch: m['epoch'] as int,
      validFrom: m['valid_from'] as int,
      sealed: SealedDelivery(
        payload: _bytes(s['payload']),
        nonce: _bytes(s['nonce']),
        createdAt: s['created_at'] as int,
      ),
    );
  }
}

/// A room text/membership/call event delivered as a `room-event` item.
/// [roomId] is cleartext so the receiver can select the room key; [event] is
/// the `EncryptedEvent` wire bytes (verbatim, so it re-serves later).
class RoomEventDelivery {
  const RoomEventDelivery({required this.roomId, required this.event});

  final String roomId;
  final Uint8List event;

  Uint8List toBytes() =>
      Uint8List.fromList(cbor.encode({'room_id': roomId, 'event': event}));

  static RoomEventDelivery fromBytes(Uint8List bytes) {
    final m = cbor.decode(bytes) as Map<dynamic, dynamic>;
    return RoomEventDelivery(
      roomId: m['room_id'] as String,
      event: _bytes(m['event']),
    );
  }
}

/// Seal [roomKey] to each recipient and enqueue it as a `room-key` item.
/// [validFrom] is bound into the seal (as the DH `createdAt`) AND carried as
/// the key's window start, so every member archives the same `[validFrom, …)`.
Future<void> sealRoomKeyToMembers({
  required CryptoService crypto,
  required StorageService storage,
  required String roomId,
  required String senderPubkey,
  required Uint8List senderSecretKey,
  required Uint8List roomKey,
  required int epoch,
  required int validFrom,
  required Iterable<String> recipientPubkeys,
}) async {
  final senderEd = crockfordBase32Decode(senderPubkey);
  for (final recipient in recipientPubkeys) {
    final sealed = sealDeliveryPayload(
      crypto,
      senderEdPk: senderEd,
      senderSecretKey: senderSecretKey,
      recipientEdPk: crockfordBase32Decode(recipient),
      plaintext: roomKey,
      createdAt: validFrom,
    );
    final item = RoomKeyDelivery(
      roomId: roomId,
      sender: senderPubkey,
      epoch: epoch,
      validFrom: validFrom,
      sealed: sealed,
    ).toBytes();
    await storage.enqueueTyped(recipient, item, 'room-key');
  }
}

/// Enqueue an already-encrypted room event ([encryptedEventBytes] =
/// `EncryptedEvent.toBytes()`) to [recipient] as a `room-event` item.
Future<void> fanOutRoomEvent(
  StorageService storage,
  String recipient,
  String roomId,
  Uint8List encryptedEventBytes,
) => storage.enqueueTyped(
  recipient,
  RoomEventDelivery(roomId: roomId, event: encryptedEventBytes).toBytes(),
  'room-event',
);

Uint8List _bytes(dynamic v) {
  if (v is Uint8List) return v;
  if (v is List) return Uint8List.fromList(v.cast<int>());
  throw ArgumentError('Expected bytes, got ${v.runtimeType}');
}
