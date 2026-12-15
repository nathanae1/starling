import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:starling/models/models.dart';
import 'package:starling/models/profile_content.dart';
import 'package:starling/providers/app_paths_provider.dart';
import 'package:starling/providers/onboarding_provider.dart';
import 'package:starling/providers/post_provider.dart';
import 'package:starling/providers/profile_provider.dart';
import 'package:starling/providers/service_providers.dart';
import 'package:starling/services/crypto/key_cache.dart';
import 'package:starling/services/crypto/pairwise_content_key_service.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/plaintext_event_remediation.dart';
import 'package:starling/services/storage/keychain_manager.dart';

import '../helpers/mocks/mock_mdns_service.dart';
import '../helpers/mocks/mock_storage_service.dart';
import '../helpers/mocks/mock_tor_service.dart';

/// Regression for "first session after onboarding publishes with the mock
/// content-key service": onboard in-session (no restart), publish, and
/// check an independent real [PairwiseContentKeyService] decrypts it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SodiumCryptoService crypto;
  late MockStorageService storage;
  late ProviderContainer container;
  late Directory tmp;

  setUpAll(() async {
    crypto = await SodiumCryptoService.init();
  });

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    storage = MockStorageService();
    tmp = await Directory.systemTemp.createTemp('onboarding_publish_test');
    // Only platform leaves are overridden — the content-key service and
    // feed-key cache come from the real identity graph, as in production.
    container = ProviderContainer(
      overrides: [
        storageServiceProvider.overrideWithValue(storage),
        cryptoServiceProvider.overrideWithValue(crypto),
        mdnsServiceProvider.overrideWithValue(MockMdnsService()),
        torServiceProvider.overrideWithValue(MockTorService()),
        appSupportDirectoryProvider.overrideWith((ref) async => tmp),
      ],
    );
  });

  tearDown(() async {
    container.dispose();
    await tmp.delete(recursive: true);
  });

  /// Decrypts [id]'s stored wire payload with a content-key service built
  /// from scratch out of the keychain secret + identity row — nothing
  /// shared with the app's provider graph.
  Future<Event> decryptStored(String id) async {
    final payload = (await storage.getEncryptedPayload(id))!;
    expect(isMockEncryptedPayload(payload), isFalse);

    final identity = (await storage.getIdentity())!;
    final secret = (await KeychainManager().loadIdentitySecretKey())!;
    final verifier = PairwiseContentKeyService(
      crypto: crypto,
      cache: FeedKeyCache()
        ..put(identity.pubkey, identity.feedKey, identity.feedKeyEpoch),
      ownPubkey: identity.pubkey,
      ownSecretKey: secret,
    );
    return verifier.decryptEvent(
      EncryptedEvent.fromBytes(payload),
      identity.feedKey,
    );
  }

  test(
    'publishes made in the onboarding session are really encrypted',
    () async {
      // Setup screen state; autoDispose, so hold a listener like the screen.
      container.listen(onboardingProfileControllerProvider, (_, _) {});
      container
          .read(onboardingProfileControllerProvider.notifier)
          .setDisplayName('Ada');

      await container
          .read(onboardingControllerProvider.notifier)
          .createIdentity();
      final pubkey = (await storage.getIdentity())!.pubkey;

      // The initial profile publishes asynchronously once the graph is built.
      Event? profile;
      for (var i = 0; i < 100 && profile == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        profile = await storage.getLatestProfile(pubkey);
      }
      expect(profile, isNotNull, reason: 'initial profile never published');

      final decryptedProfile = await decryptStored(profile!.id);
      expect(decryptedProfile.id, profile.id);
      expect(decodeProfileContent(decryptedProfile.content)!.name, 'Ada');

      // A regular publish in the same session, before any restart.
      final tombstoneId = await container
          .read(postServiceProvider)
          .deletePost('SOME-POST-ID');
      final decryptedTombstone = await decryptStored(tombstoneId);
      expect(decryptedTombstone.kind, EventKind.delete);
      expect(decryptedTombstone.ref, 'SOME-POST-ID');
    },
  );
}
