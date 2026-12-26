import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../models/models.dart';
import '../models/protocol_version.dart';
import '../utils/debug_log.dart';
import 'background/ios_background_handler.dart';
import 'clock.dart';
import 'content_key_service.dart';
import 'crypto/feed_key_ratchet.dart';
import 'crypto/publish_lock.dart';
import 'crypto_service.dart';
import 'media_service.dart';
import 'post_fanout_service.dart';
import 'storage_service.dart';
import 'types.dart';

/// Hard cap on post caption length, in grapheme clusters. Enforced at input
/// by the compose editor (with a counter); feed cards clamp display to a few
/// lines regardless.
const kCaptionMaxLength = 1000;

abstract class PostService {
  /// Create a kind=1 post with optional caption + one compressed photo.
  /// Returns the new event id.
  Future<String> createPost({
    required Uint8List photoBytes,
    required String caption,
  });

  /// Create a kind=6 delete event pointing at [targetEventId]. Returns the
  /// new delete event's id. Does not remove the target row from storage —
  /// feed queries filter by kind=6 refs at read time.
  Future<String> deletePost(String targetEventId);
}

/// Callback invoked after a post/delete is persisted so the relay push
/// coordinator can mirror it to the paired relay with cooperative cancellation
/// and progress updates for iOS 26 `BGContinuedProcessingTask`.
typedef OnPublishedWithProgress =
    Future<void> Function(
      Event signed,
      Uint8List encryptedBytes, {
      bool Function()? isCancelled,
      void Function(int completed, int total, String subtitle)? onProgress,
    });

/// Builds signed events, encrypts media, and persists both locally. Does NOT
/// touch the outbound queue — that lands in Plan 07/11.
///
/// Ordering: media file writes happen before DB writes. A crash between a
/// successful file write and the event row insert leaves orphan files (Plan
/// 14's retention sweep), never a ghost event without backing media.
class DefaultPostService implements PostService {
  DefaultPostService({
    required ContentKeyService contentKey,
    required CryptoService crypto,
    required StorageService storage,
    required MediaService media,
    required Clock clock,
    required Future<Identity?> Function() identityLookup,
    PostFanoutService fanout = PostFanoutService.noop,
    Future<void> Function(Event signed, Uint8List encryptedBytes)? onPublished,
    OnPublishedWithProgress? onPublishedWithProgress,
    PublishLock? publishLock,
    IosBackgroundHandler? backgroundHandler,
  }) : _contentKey = contentKey,
       _crypto = crypto,
       _storage = storage,
       _media = media,
       _clock = clock,
       _identityLookup = identityLookup,
       _fanout = fanout,
       _onPublished = onPublished,
       _onPublishedWithProgress = onPublishedWithProgress,
       _publishLock = publishLock ?? PublishLock(),
       _backgroundHandler = backgroundHandler ?? IosBackgroundHandler.instance;

  final ContentKeyService _contentKey;
  final CryptoService _crypto;
  final StorageService _storage;
  final MediaService _media;
  final Clock _clock;
  final Future<Identity?> Function() _identityLookup;
  final PostFanoutService _fanout;
  // Plan 15: fired after fanout with the freshly-published event so the
  // relay push coordinator can mirror it to the paired relay (if any).
  final Future<void> Function(Event signed, Uint8List encryptedBytes)?
  _onPublished;
  final OnPublishedWithProgress? _onPublishedWithProgress;
  final PublishLock _publishLock;
  final IosBackgroundHandler _backgroundHandler;

  @override
  Future<String> createPost({
    required Uint8List photoBytes,
    required String caption,
  }) async {
    final session = await _backgroundHandler.beginContinuedTask(
      kind: 'publish',
      title: 'Publishing post',
      subtitle: 'Preparing photo…',
      totalUnits: 3,
    );
    try {
      return await _publishLock.synchronized(() async {
        final identity = await _identityLookup();
        if (identity == null) {
          throw StateError('createPost called before identity is loaded');
        }

        // Allocate the next per-message sequence under the publish lock,
        // derive the AEAD key once, and use it for both the post body
        // (via signAndEncryptForAudience) and every media blob.
        final msgSeq = identity.msgSeqCounter;
        final msgKey = deriveMsgKey(identity.feedKey, msgSeq, _crypto);
        debugLog(
          'starling.media',
          'pub createPost msgSeq=$msgSeq '
              'feedKeyFp=${shortFingerprint(identity.feedKey)} '
              'msgKeyFp=${shortFingerprint(msgKey)}',
        );

        final media = await _media.processAndStoreOwnPhoto(
          photoBytes: photoBytes,
          msgKey: msgKey,
        );

        final unsigned = Event(
          version: kStarlingProtocolVersion,
          id: '',
          pubkey: identity.pubkey,
          createdAt: _clock.nowUnixSeconds(),
          kind: EventKind.post,
          ref: null,
          content: Uint8List.fromList(utf8.encode(caption)),
          media: [
            MediaRef(
              hash: media.compressedHash,
              mimeType: media.compressedMime,
              size: media.compressedSize,
            ),
          ],
          extensions: const {},
          sig: Uint8List(0),
        );

        final result = _contentKey.signAndEncryptForAudience(
          unsigned,
          Audience.broadcast,
          msgSeq: msgSeq,
        );
        final encryptedBytes = result.encrypted.toBytes();
        await _storage.saveOwnEventWithEncrypted(result.signed, encryptedBytes);
        // Persist the bumped counter so the next publish allocates a
        // fresh msg_seq. Cleared/reset to 0 in KeyRotationService when
        // feedKey rotates.
        await _storage.saveIdentity(
          identity.copyWith(msgSeqCounter: msgSeq + 1),
        );
        unawaited(
          _finishRemoteDelivery(session, result.signed, encryptedBytes),
        );
        return result.signed.id;
      });
    } catch (_) {
      await session.finish(success: false);
      rethrow;
    }
  }

  @override
  Future<String> deletePost(String targetEventId) async {
    final session = await _backgroundHandler.beginContinuedTask(
      kind: 'delete',
      title: 'Deleting post',
      subtitle: 'Updating friends and relay…',
      totalUnits: 3,
    );
    try {
      return await _publishLock.synchronized(() async {
        final identity = await _identityLookup();
        if (identity == null) {
          throw StateError('deletePost called before identity is loaded');
        }

        final msgSeq = identity.msgSeqCounter;

        final unsigned = Event(
          version: kStarlingProtocolVersion,
          id: '',
          pubkey: identity.pubkey,
          createdAt: _clock.nowUnixSeconds(),
          kind: EventKind.delete,
          ref: targetEventId,
          content: Uint8List(0),
          media: const [],
          extensions: const {},
          sig: Uint8List(0),
        );

        final result = _contentKey.signAndEncryptForAudience(
          unsigned,
          Audience.broadcast,
          msgSeq: msgSeq,
        );
        final encryptedBytes = result.encrypted.toBytes();
        await _storage.saveOwnEventWithEncrypted(result.signed, encryptedBytes);
        await _storage.saveIdentity(
          identity.copyWith(msgSeqCounter: msgSeq + 1),
        );
        unawaited(
          _finishRemoteDelivery(session, result.signed, encryptedBytes),
        );
        return result.signed.id;
      });
    } catch (_) {
      await session.finish(success: false);
      rethrow;
    }
  }

  Future<void> _finishRemoteDelivery(
    ContinuedProcessingSession session,
    Event signed,
    Uint8List encryptedBytes,
  ) async {
    try {
      if (!session.isCancelled) {
        await session.updateProgress(
          completedUnits: 1,
          totalUnits: 3,
          subtitle: 'Sending to friends…',
        );
        try {
          await _fanout.fanout(encryptedBytes);
        } catch (_) {
          // Best-effort fanout; unreachable followers pull on next sync.
        }
      }
      if (!session.isCancelled) {
        await session.updateProgress(
          completedUnits: 2,
          totalUnits: 3,
          subtitle: 'Uploading to relay…',
        );
        final cbWithProgress = _onPublishedWithProgress;
        final cb = _onPublished;
        try {
          if (cbWithProgress != null) {
            await cbWithProgress(
              signed,
              encryptedBytes,
              isCancelled: () => session.isCancelled,
              onProgress: (completed, total, subtitle) {
                final safeTotal = total < 1 ? 1 : total;
                final safeDone = completed < 0
                    ? 0
                    : (completed > safeTotal ? safeTotal : completed);
                unawaited(
                  session.updateProgress(
                    completedUnits: 2 + safeDone,
                    totalUnits: 2 + safeTotal,
                    subtitle: subtitle,
                  ),
                );
              },
            );
          } else if (cb != null) {
            await cb(signed, encryptedBytes);
          }
        } catch (_) {
          // Best-effort; the next reconcile pass heals a missed mirror.
        }
      }
    } finally {
      await session.finish(success: !session.isCancelled);
    }
  }
}
