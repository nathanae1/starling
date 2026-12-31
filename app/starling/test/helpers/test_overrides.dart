import 'dart:typed_data';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:starling/providers/identity_graph_provider.dart';
import 'package:starling/providers/service_providers.dart';
import 'package:starling/services/content_key_service.dart';
import 'package:starling/services/crypto/key_cache.dart';
import 'package:starling/services/crypto_service.dart';
import 'package:starling/services/mdns_service.dart';
import 'package:starling/services/signaling_service.dart';
import 'package:starling/services/storage_service.dart';
import 'package:starling/services/tor_service.dart';
import 'package:starling/services/wifi_aware_service.dart';

import 'mocks/mock_content_key_service.dart';
import 'mocks/mock_crypto_service.dart';
import 'mocks/mock_mdns_service.dart';
import 'mocks/mock_signaling_service.dart';
import 'mocks/mock_storage_service.dart';
import 'mocks/mock_tor_service.dart';

/// Explicit mock bindings for every provider `main()` overrides in
/// production, plus the identity-bound leaves. Production providers have no
/// mock defaults, so any test that builds a `ProviderContainer` or
/// `ProviderScope` starts from this list.
///
/// The identity graph is built for real against [storage] (so routing and
/// lifecycle gates see "onboarded" when the storage holds an identity), but
/// the identity-bound leaves ([contentKeyServiceProvider],
/// [feedKeyCacheProvider], [signalingServiceProvider]) are overridden
/// directly with mocks so tests don't depend on real crypto.
List<Override> testOverrides({
  StorageService? storage,
  CryptoService? crypto,
  ContentKeyService? contentKey,
  FeedKeyCache? feedKeyCache,
  TorService? tor,
  MdnsService? mdns,
  WifiAwareService? wifiAware,
  SignalingService? signaling,
}) => [
  storageServiceProvider.overrideWithValue(storage ?? MockStorageService()),
  cryptoServiceProvider.overrideWithValue(crypto ?? MockCryptoService()),
  contentKeyServiceProvider.overrideWithValue(
    contentKey ?? MockContentKeyService(),
  ),
  feedKeyCacheProvider.overrideWithValue(feedKeyCache ?? FeedKeyCache()),
  torServiceProvider.overrideWithValue(tor ?? MockTorService()),
  mdnsServiceProvider.overrideWithValue(mdns ?? MockMdnsService()),
  wifiAwareServiceProvider.overrideWithValue(
    wifiAware ?? const DisabledWifiAwareService(),
  ),
  signalingServiceProvider.overrideWithValue(
    signaling ?? MockSignalingService(),
  ),
  identitySecretKeyLookupProvider.overrideWithValue(() async => Uint8List(64)),
];
