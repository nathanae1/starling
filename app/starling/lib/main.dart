import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'providers/deep_link_provider.dart';
import 'providers/identity_graph_provider.dart';
import 'providers/identity_provider.dart';
import 'providers/service_providers.dart';
import 'router.dart';
import 'screens/friends/confirm_relay_pairing_sheet.dart';
import 'screens/friends/confirm_request_sheet.dart';
import 'services/crypto/sodium_crypto_service.dart';
import 'services/follow_service.dart';
import 'services/lifecycle/lifecycle_manager.dart';
import 'services/mdns_service.dart';
import 'services/storage/keychain_manager.dart';
import 'services/storage/open_storage.dart';
import 'services/storage/retention.dart';
import 'services/storage_service.dart';
import 'services/tor/arti_tor_service.dart';
import 'services/tor/disabled_tor_service.dart';
import 'theme/starling_theme.dart';
import 'utils/connection_card_parser.dart';
import 'utils/debug_log.dart';
import 'widgets/sheet.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final storage = await openEncryptedStorage(
    KeychainManager(),
    createKeyIfMissing: true,
  );
  final crypto = await SodiumCryptoService.init();

  // The only composition root. Platform leaves are overridden here;
  // everything identity-bound derives from `identityGraphProvider`, which
  // builds once identity exists — at launch or mid-session after
  // onboarding.
  final container = ProviderContainer(
    overrides: [
      storageServiceProvider.overrideWithValue(storage),
      cryptoServiceProvider.overrideWithValue(crypto),
      mdnsServiceProvider.overrideWithValue(MethodChannelMdnsService()),
      torServiceProvider.overrideWithValue(
        _shouldUseRealTor() ? ArtiTorService() : const DisabledTorService(),
      ),
    ],
  );

  // Warm the graph before the first frame so the router sees a settled
  // state. Null (pre-onboarding) is fine; a load failure is logged and
  // the router falls back to onboarding.
  try {
    await container.read(identityGraphProvider.future);
  } catch (e, st) {
    debugLog('starling.keys', 'identity graph load failed: $e\n$st');
  }

  // Run retention once per launch — fire-and-forget. The DB is already
  // open and encrypted by the time we get here.
  unawaited(_runRetention(storage));

  runApp(
    UncontrolledProviderScope(container: container, child: const StarlingApp()),
  );
}

Future<void> _runRetention(StorageService storage) async {
  try {
    final supportDir = await getApplicationSupportDirectory();
    final retention = RetentionService(storage: storage, mediaRoot: supportDir);
    await retention.run();
  } catch (e, st) {
    developer.log(
      'retention failed: $e',
      name: 'starling.retention',
      stackTrace: st,
    );
  }
}

/// Real Tor only on iOS/Android — those are the only platforms the
/// `arti_bridge` Rust crate is cross-compiled for in Plan 11. Desktop
/// `flutter run` on macOS gets [DisabledTorService] and stays LAN-only.
bool _shouldUseRealTor() {
  if (kIsWeb) return false;
  return Platform.isIOS || Platform.isAndroid;
}

class StarlingApp extends ConsumerStatefulWidget {
  const StarlingApp({super.key});

  @override
  ConsumerState<StarlingApp> createState() => _StarlingAppState();
}

class _StarlingAppState extends ConsumerState<StarlingApp>
    with WidgetsBindingObserver {
  LifecycleManager? _lifecycle;
  ProviderSubscription<AsyncValue<ParsedInvite>>? _deepLinkSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycle = LifecycleManager(ref: ref)..start();
    _deepLinkSub = ref.listenManual<AsyncValue<ParsedInvite>>(
      deepLinkInvitesProvider,
      (_, next) {
        final invite = next.value;
        if (invite == null) return;
        final ctx = ref
            .read(routerProvider)
            .routerDelegate
            .navigatorKey
            .currentContext;
        if (ctx == null) return;
        if (invite is InvalidInvite) {
          // Messaging apps routinely truncate the long base64url links —
          // dropped-on-the-floor was indistinguishable from "nothing
          // happened". Parser reasons are developer strings; log only.
          debugLog('deep_link', 'invite parse failed: ${invite.reason}');
          ScaffoldMessenger.of(ctx).showSnackBar(
            const SnackBar(
              content: Text(
                'This invite link looks incomplete — ask your friend to '
                're-send it.',
              ),
            ),
          );
          return;
        }
        if (invite is ValidRelayPair) {
          showStarlingSheet(
            context: ctx,
            builder: (_) => ConfirmRelayPairingSheet(payload: invite.payload),
          );
          return;
        }
        final messenger = ScaffoldMessenger.of(ctx);
        unawaited(
          showStarlingSheet<RequestDelivery>(
            context: ctx,
            builder: (_) =>
                ConfirmRequestSheet(card: (invite as ValidInvite).card),
          ).then((delivery) => showRequestDeliveryToast(messenger, delivery)),
        );
      },
    );
    // Debug: dump identity + per-follow key state every time the
    // identity controller hydrates. Fires on first launch and again
    // after any subsequent identity refresh — so a hot restart is
    // enough to surface the dump (no full kill required).
    ref.listenManual<AsyncValue<dynamic>>(identityControllerProvider, (
      _,
      next,
    ) {
      if (next is AsyncData) {
        unawaited(_debugDumpKeyState());
      }
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_lifecycle?.stop());
    _deepLinkSub?.close();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_lifecycle?.onResume());
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        unawaited(_lifecycle?.onPause());
      case AppLifecycleState.inactive:
        break;
    }
  }

  Future<void> _debugDumpKeyState() async {
    // Diagnostic-only — skip the DB reads entirely in release builds.
    if (!kDebugMode) return;
    try {
      final storage = ref.read(storageServiceProvider);
      final identity = await storage.getIdentity();
      if (identity == null) {
        debugLog('starling.debug.keys', 'no identity row');
        return;
      }
      debugLog(
        'starling.debug.keys',
        'IDENTITY pubkey=${identity.pubkey} '
            'feedKey=${shortFingerprint(identity.feedKey)} '
            'epoch=${identity.feedKeyEpoch}',
      );
      final follows = await storage.getFollows();
      debugLog('starling.debug.keys', 'FOLLOWS count=${follows.length}');
      for (final f in follows) {
        debugLog(
          'starling.debug.keys',
          'FOLLOW pubkey=${f.pubkey} '
              'feedKey=${shortFingerprint(f.feedKey)} '
              'epoch=${f.feedKeyEpoch} '
              'lastSyncedAt=${f.lastSyncedAt} '
              'lastReceivedRotationAt=${f.lastReceivedRotationAt} '
              'lastDecryptFailureAt=${f.lastDecryptFailureAt}',
        );
      }
    } catch (e, st) {
      debugLog('starling.debug.keys', 'KEY DUMP FAILED: $e\n$st');
    }
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    return MaterialApp.router(
      title: 'Starling',
      theme: buildStarlingMaterialTheme(),
      routerConfig: router,
      debugShowCheckedModeBanner: false,
    );
  }
}

final routerProvider = Provider((ref) => buildRouter(ref));
