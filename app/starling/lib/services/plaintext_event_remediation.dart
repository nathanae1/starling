import 'dart:typed_data';

import '../models/models.dart';
import '../models/profile_content.dart';
import '../utils/debug_log.dart';
import 'crypto/feed_key_ratchet.dart';
import 'crypto_service.dart';
import 'media_service.dart';
import 'storage_service.dart';
import 'types.dart';

/// True when [encryptedBytes] is a wire `EncryptedEvent` written by the old
/// mock content-key service: an all-zero 24-byte nonce over a plaintext CBOR
/// payload. Real XChaCha20-Poly1305 nonces are random, so an all-zero one
/// never occurs in genuine output.
bool isMockEncryptedPayload(Uint8List encryptedBytes) {
  final EncryptedEvent encrypted;
  try {
    encrypted = EncryptedEvent.fromBytes(encryptedBytes);
  } catch (_) {
    return false;
  }
  final nonce = encrypted.nonce;
  return nonce.length == 24 && nonce.every((b) => b == 0);
}

/// Outcome of one [PlaintextEventRemediation.run] pass.
enum RemediationOutcome {
  /// No mock-encrypted own rows remain. Later passes are skipped.
  clean,

  /// Affected rows were withdrawn from the relay and purged locally.
  purged,

  /// A relay is paired but the withdrawal couldn't be confirmed (Tor not
  /// ready, relay unreachable). Nothing was purged, so the rows stay
  /// detectable and the next pass retries.
  deferred,
}

/// Cleans up own events that builds before STR-02 published with the mock
/// content-key service during the first session after onboarding. Those rows
/// carry the plaintext CBOR event as their "encrypted" payload, and
/// `GET /events` + the relay mirror served it verbatim.
///
/// Their ids are XOR folds, not BLAKE2b ids, so they can't be re-encrypted
/// in place. Instead each pass:
///
/// 1. Withdraws the affected ids from the paired relay. The relay's
///    reconcile never deletes ids the phone doesn't hold, so this must
///    happen while they're still local — the local rows are the only record
///    of what to withdraw.
/// 2. Republishes what can't simply vanish: the current profile (with its
///    avatar, when the blob is still decryptable) and any real post a
///    mock tombstone deleted.
/// 3. Purges the affected rows locally.
///
/// Any failure leaves the rows in place so the next pass retries; step 2 is
/// idempotent across retries.
class PlaintextEventRemediation {
  PlaintextEventRemediation({
    required StorageService storage,
    required CryptoService crypto,
    required MediaService media,
    required Future<Identity?> Function() identityLookup,
    required Future<bool> Function(List<String> ids) withdrawFromRelay,
    required Future<void> Function({
      required String displayName,
      String? bio,
      Uint8List? avatarBytes,
    })
    republishProfile,
    required Future<void> Function(String targetEventId) reissueTombstone,
  }) : _storage = storage,
       _crypto = crypto,
       _media = media,
       _identityLookup = identityLookup,
       _withdrawFromRelay = withdrawFromRelay,
       _republishProfile = republishProfile,
       _reissueTombstone = reissueTombstone;

  final StorageService _storage;
  final CryptoService _crypto;
  final MediaService _media;
  final Future<Identity?> Function() _identityLookup;
  final Future<bool> Function(List<String> ids) _withdrawFromRelay;
  final Future<void> Function({
    required String displayName,
    String? bio,
    Uint8List? avatarBytes,
  })
  _republishProfile;
  final Future<void> Function(String targetEventId) _reissueTombstone;

  /// The mock is gone from the provider graph, so once a pass finds nothing
  /// no new affected rows can appear for the rest of the process.
  bool _clean = false;
  Future<RemediationOutcome>? _inFlight;

  Future<RemediationOutcome> run() {
    if (_clean) return Future.value(RemediationOutcome.clean);
    return _inFlight ??= _run().whenComplete(() => _inFlight = null);
  }

  Future<RemediationOutcome> _run() async {
    final identity = await _identityLookup();
    if (identity == null) return RemediationOutcome.clean;

    final own = await _storage.getEvents(pubkey: identity.pubkey);
    final affected = <Event, Uint8List>{};
    for (final e in own) {
      final payload = await _storage.getEncryptedPayload(e.id);
      if (payload != null && isMockEncryptedPayload(payload)) {
        affected[e] = payload;
      }
    }
    if (affected.isEmpty) {
      _clean = true;
      return RemediationOutcome.clean;
    }
    final affectedIds = {for (final e in affected.keys) e.id};
    debugLog(
      'starling.remediation',
      'found ${affected.length} mock-encrypted own events',
    );

    // Room-scoped kinds are never mirrored to the relay.
    final relayIds = [
      for (final e in affected.keys)
        if (!e.kind.isRoomScoped) e.id,
    ];
    if (!await _withdrawFromRelay(relayIds)) {
      debugLog(
        'starling.remediation',
        'relay withdrawal not confirmed — deferring purge',
      );
      return RemediationOutcome.deferred;
    }

    await _republishCurrentProfile(identity, affected);
    await _reissueTombstones(own, affected.keys, affectedIds);

    for (final id in affectedIds) {
      await _storage.deleteEvent(id);
    }
    debugLog(
      'starling.remediation',
      'purged ${affectedIds.length} mock-encrypted own events '
          '(${relayIds.length} withdrawn from relay)',
    );
    _clean = true;
    return RemediationOutcome.purged;
  }

  /// If the authoritative profile is affected, publish a fresh copy under
  /// the real key. On a retry the fresh copy is already latest, so this
  /// no-ops.
  Future<void> _republishCurrentProfile(
    Identity identity,
    Map<Event, Uint8List> affected,
  ) async {
    final latest = await _storage.getLatestProfile(identity.pubkey);
    if (latest == null) return;
    Uint8List? payload;
    for (final entry in affected.entries) {
      if (entry.key.id == latest.id) payload = entry.value;
    }
    if (payload == null) return;

    final content = decodeProfileContent(latest.content);
    if (content == null) return;
    await _republishProfile(
      displayName: content.name,
      bio: content.bio,
      avatarBytes: await _readAvatar(identity, content.avatarHash, payload),
    );
  }

  /// Avatar blobs were always encrypted with the real crypto service under
  /// the real feed key, so they're recoverable while that epoch is current.
  Future<Uint8List?> _readAvatar(
    Identity identity,
    String? avatarHash,
    Uint8List payload,
  ) async {
    if (avatarHash == null || avatarHash.isEmpty) return null;
    final encrypted = EncryptedEvent.fromBytes(payload);
    if (encrypted.epoch != identity.feedKeyEpoch) return null;
    try {
      final msgKey = deriveMsgKey(identity.feedKey, encrypted.msgSeq, _crypto);
      return await _media.readPlaintext(avatarHash, msgKey);
    } catch (e) {
      debugLog('starling.remediation', 'avatar unrecoverable: $e');
      return null;
    }
  }

  /// A mock tombstone may have deleted a real post (e.g. relay history after
  /// a restore). Re-issue a real tombstone for it unless the target is being
  /// purged anyway or a real tombstone already covers it.
  Future<void> _reissueTombstones(
    List<Event> own,
    Iterable<Event> affected,
    Set<String> affectedIds,
  ) async {
    final realTombstoneRefs = {
      for (final e in own)
        if (e.kind == EventKind.delete && !affectedIds.contains(e.id)) e.ref,
    };
    for (final e in affected) {
      final ref = e.ref;
      if (e.kind != EventKind.delete || ref == null || ref.isEmpty) continue;
      if (affectedIds.contains(ref) || realTombstoneRefs.contains(ref)) {
        continue;
      }
      await _reissueTombstone(ref);
      realTombstoneRefs.add(ref);
    }
  }
}
