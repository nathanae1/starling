import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../services/plaintext_event_remediation.dart';
import 'media_provider.dart';
import 'post_provider.dart';
import 'profile_service_provider.dart';
import 'relay_providers.dart';
import 'service_providers.dart';

part 'remediation_provider.g.dart';

/// Upgrade remediation for own events the pre-STR-02 mock content-key
/// service published in plaintext. keepAlive so a clean pass is remembered
/// for the rest of the process. Run from the sync tick, ahead of relay
/// reconcile, so it retries until the relay withdrawal is confirmed.
@Riverpod(keepAlive: true)
PlaintextEventRemediation plaintextEventRemediation(Ref ref) {
  final storage = ref.watch(storageServiceProvider);
  return PlaintextEventRemediation(
    storage: storage,
    crypto: ref.watch(cryptoServiceProvider),
    media: ref.watch(mediaServiceProvider),
    identityLookup: storage.getIdentity,
    withdrawFromRelay: (ids) async {
      if (await storage.getPairedRelay() == null) return true;
      // Null until Tor is ready — defer rather than purge unconfirmed.
      final coord = await ref.read(relayPushCoordinatorProvider.future);
      if (coord == null) return false;
      return coord.withdrawEvents(ids);
    },
    republishProfile: ({required displayName, bio, avatarBytes}) => ref
        .read(profileServiceProvider)
        .publishProfile(
          displayName: displayName,
          bio: bio,
          avatarBytes: avatarBytes,
        ),
    reissueTombstone: (target) =>
        ref.read(postServiceProvider).deletePost(target),
  );
}
