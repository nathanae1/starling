import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:starling/services/crypto/crockford_base32.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/crypto_service.dart';
import 'package:starling/services/types.dart';
import 'package:starling/sync/sealed_delivery.dart';

/// Pins the sealed-delivery construction (Plans 13 + 15). The
/// cross-compatibility tests decrypt `sealDeliveryPayload` output with the
/// LITERAL pre-refactor derivation (and vice versa) so the unification
/// cannot silently change the bytes either pipeline produces or accepts.
void main() {
  late CryptoService crypto;
  late KeyPair sender;
  late KeyPair recipient;
  late Uint8List senderEdPk;
  late Uint8List recipientEdPk;

  setUpAll(() async {
    crypto = await SodiumCryptoService.init();
    sender = await crypto.generateKeyPair();
    recipient = await crypto.generateKeyPair();
    senderEdPk = sender.publicKey;
    recipientEdPk = recipient.publicKey;
  });

  SealedDelivery seal(Uint8List plaintext, int createdAt) =>
      sealDeliveryPayload(
        crypto,
        senderEdPk: senderEdPk,
        senderSecretKey: sender.secretKey,
        recipientEdPk: recipientEdPk,
        plaintext: plaintext,
        createdAt: createdAt,
      );

  test('seal → unseal round trip', () {
    final plaintext = crypto.randomBytes(64);
    final delivery = seal(plaintext, 1_700_000_000);
    final out = unsealDeliveryPayload(
      crypto,
      senderEdPk: senderEdPk,
      recipientEdPk: recipientEdPk,
      recipientSecretKey: recipient.secretKey,
      delivery: delivery,
    );
    expect(out, plaintext);
  });

  test('legacy receiver derivation decrypts sealDeliveryPayload output', () {
    // The literal pre-refactor recipient code path (SyncEngine's
    // _applyRotatedFeedKey / _applyConnectionCard DH block).
    final plaintext = crypto.randomBytes(32);
    const createdAt = 1_700_000_123;
    final delivery = seal(plaintext, createdAt);

    final myXSk = crypto.ed25519ToX25519SecretKey(recipient.secretKey);
    final theirXPk = crypto.ed25519ToX25519PublicKey(senderEdPk);
    final sharedKey = crypto.deriveSharedKey(
      myXSk,
      theirXPk,
      senderEdPk, // requester = the sealing party
      recipientEdPk, // responder = us
      createdAt,
    );
    final out = crypto.decrypt(delivery.payload, delivery.nonce, sharedKey);
    expect(out, plaintext);
  });

  test('unsealDeliveryPayload decrypts legacy sealer output', () {
    // The literal pre-refactor owner code path (KeyRotationService /
    // RelayPairingService seal loops): derive, random nonce, encrypt.
    final plaintext = crypto.randomBytes(32);
    const createdAt = 1_700_000_456;
    final myXSk = crypto.ed25519ToX25519SecretKey(sender.secretKey);
    final theirXPk = crypto.ed25519ToX25519PublicKey(recipientEdPk);
    final shared = crypto.deriveSharedKey(
      myXSk,
      theirXPk,
      senderEdPk,
      recipientEdPk,
      createdAt,
    );
    final nonce = crypto.randomBytes(24);
    final delivery = SealedDelivery(
      payload: crypto.encrypt(plaintext, nonce, shared),
      nonce: nonce,
      createdAt: createdAt,
    );

    final out = unsealDeliveryPayload(
      crypto,
      senderEdPk: senderEdPk,
      recipientEdPk: recipientEdPk,
      recipientSecretKey: recipient.secretKey,
      delivery: delivery,
    );
    expect(out, plaintext);
  });

  test('tampered createdAt fails decryption (replay defense)', () {
    final delivery = seal(crypto.randomBytes(32), 1_700_000_000);
    final tampered = SealedDelivery(
      payload: delivery.payload,
      nonce: delivery.nonce,
      createdAt: delivery.createdAt + 1,
    );
    expect(
      () => unsealDeliveryPayload(
        crypto,
        senderEdPk: senderEdPk,
        recipientEdPk: recipientEdPk,
        recipientSecretKey: recipient.secretKey,
        delivery: tampered,
      ),
      throwsA(anything),
    );
  });

  test('wrong recipient cannot unseal', () async {
    final delivery = seal(crypto.randomBytes(32), 1_700_000_000);
    final eavesdropper = await crypto.generateKeyPair();
    expect(
      () => unsealDeliveryPayload(
        crypto,
        senderEdPk: senderEdPk,
        recipientEdPk: eavesdropper.publicKey,
        recipientSecretKey: eavesdropper.secretKey,
        delivery: delivery,
      ),
      throwsA(anything),
    );
  });

  test('channel wire field names are pinned', () {
    // These strings are the manifest wire format — changing them breaks
    // every deployed client.
    expect(feedKeyChannel.manifestField, 'new_feed_key');
    expect(feedKeyChannel.payloadField, 'encrypted_feed_key');
    expect(connectionCardChannel.manifestField, 'new_connection_card');
    expect(connectionCardChannel.payloadField, 'encrypted_card');
    expect(sealedDeliveryChannels, [
      feedKeyChannel,
      connectionCardChannel,
    ], reason: 'registry order == manifest attachment order (wire-pinned)');
  });

  test('parseManifestDelivery reads the wire shape attachPendingDeliveries '
      'writes', () {
    final delivery = seal(crypto.randomBytes(16), 42);
    final wire = <String, dynamic>{
      'new_feed_key': <String, dynamic>{
        'encrypted_feed_key': delivery.payload,
        'nonce': delivery.nonce,
        'created_at': delivery.createdAt,
      },
    };
    final parsed = parseManifestDelivery(
      wire,
      feedKeyChannel,
      (v) => v as Uint8List,
    );
    expect(parsed, isNotNull);
    expect(parsed!.payload, delivery.payload);
    expect(parsed.nonce, delivery.nonce);
    expect(parsed.createdAt, delivery.createdAt);
    expect(
      parseManifestDelivery(wire, connectionCardChannel, (v) => v as Uint8List),
      isNull,
    );
  });

  test(
    'sealAndQueueForAcceptedFollowers output unseals (pubkey text path)',
    () async {
      // End-to-end through the crockford text pubkeys the queue loop uses.
      final identity = Identity(
        pubkey: crockfordBase32Encode(senderEdPk),
        feedKey: crypto.randomBytes(32),
        createdAt: 1,
      );
      final delivery = sealDeliveryPayload(
        crypto,
        senderEdPk: crockfordBase32Decode(identity.pubkey),
        senderSecretKey: sender.secretKey,
        recipientEdPk: crockfordBase32Decode(
          crockfordBase32Encode(recipientEdPk),
        ),
        plaintext: Uint8List.fromList([1, 2, 3]),
        createdAt: 99,
      );
      final out = unsealDeliveryPayload(
        crypto,
        senderEdPk: senderEdPk,
        recipientEdPk: recipientEdPk,
        recipientSecretKey: recipient.secretKey,
        delivery: delivery,
      );
      expect(out, [1, 2, 3]);
    },
  );
}
