import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:starling/services/clock.dart';
import 'package:starling/services/types.dart';
import 'package:starling/services/wifi_aware_service.dart';
import 'package:starling/sync/peer_reachability_monitor.dart';

import '../helpers/mocks/mock_mdns_service.dart';
import '../helpers/mocks/mock_storage_service.dart';
import '../helpers/mocks/mock_tor_service.dart';

class _FakeWifiAwareService implements WifiAwareService {
  final Map<String, LanPeer> _peers = {};
  final _ctrl = StreamController<Map<String, LanPeer>>.broadcast();

  void emitPeer(LanPeer peer) {
    _peers[peer.pubkey] = peer;
    _ctrl.add(Map.unmodifiable(_peers));
  }

  void removePeer(String pubkey) {
    _peers.remove(pubkey);
    _ctrl.add(Map.unmodifiable(_peers));
  }

  @override
  Future<bool> isSupported() async => true;

  @override
  Future<void> start({required String pubkey, required int port}) async {}

  @override
  Future<void> stop() async {
    _peers.clear();
    _ctrl.add(const {});
  }

  @override
  Stream<Map<String, LanPeer>> get peers => _ctrl.stream;

  @override
  Map<String, LanPeer> currentPeers() => Map.unmodifiable(_peers);

  @override
  Future<void> rescan() async {}

  Future<void> dispose() => _ctrl.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannelName = 'org.starlingsocial.wifi_aware.test';
  const eventChannelName = 'org.starlingsocial.wifi_aware.test/peers';

  group('MethodChannelWifiAwareService', () {
    late MethodChannel methodChannel;
    late EventChannel eventChannel;
    late MethodChannelWifiAwareService service;
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      methodChannel = const MethodChannel(methodChannelName);
      eventChannel = const EventChannel(eventChannelName);
      service = MethodChannelWifiAwareService(
        methodChannel: methodChannel,
        eventChannel: eventChannel,
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, (call) async {
            calls.add(call);
            if (call.method == 'isSupported') return true;
            return null;
          });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(
            eventChannel,
            MockStreamHandler.inline(onListen: (_, _) {}, onCancel: (_) {}),
          );
    });

    tearDown(() async {
      await service.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(methodChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(eventChannel, null);
    });

    void sendNativeEvent(Map<String, dynamic> event) {
      const codec = StandardMethodCodec();
      final ByteData data = codec.encodeSuccessEnvelope(event);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(eventChannelName, data, (_) {});
    }

    test('isSupported reports native capability', () async {
      expect(await service.isSupported(), isTrue);
    });

    test('peer-found, peer-lost, and cleared update cache and stream', () async {
      final snapshots = <Map<String, LanPeer>>[];
      final sub = service.peers.listen(snapshots.add);

      await service.start(pubkey: 'local-pk', port: 4567);
      expect(calls.last.method, 'start');
      expect(calls.last.arguments, {'pubkey': 'local-pk', 'port': 4567});

      sendNativeEvent({
        'event': 'peer-found',
        'pubkey': 'alice-pk',
        'host': '127.0.0.1',
        'port': 51234,
      });
      await Future<void>.delayed(Duration.zero);

      expect(service.currentPeers()['alice-pk']?.host, '127.0.0.1');
      expect(service.currentPeers()['alice-pk']?.port, 51234);

      sendNativeEvent({'event': 'peer-lost', 'pubkey': 'alice-pk'});
      await Future<void>.delayed(Duration.zero);
      expect(service.currentPeers(), isEmpty);

      sendNativeEvent({
        'event': 'peer-found',
        'pubkey': 'bob-pk',
        'host': '127.0.0.1',
        'port': 51235,
      });
      await Future<void>.delayed(Duration.zero);
      expect(service.currentPeers().containsKey('bob-pk'), isTrue);

      sendNativeEvent({'event': 'cleared'});
      await Future<void>.delayed(Duration.zero);
      expect(service.currentPeers(), isEmpty);

      await sub.cancel();
    });

    test('graceful fallback when plugin is missing on unsupported host', () async {
      final unsupported = MethodChannelWifiAwareService(
        methodChannel: const MethodChannel('org.starlingsocial.missing_aware'),
        eventChannel: const EventChannel(
          'org.starlingsocial.missing_aware/peers',
        ),
      );
      expect(await unsupported.isSupported(), isFalse);
      await unsupported.start(pubkey: 'local', port: 8080);
      await unsupported.rescan();
      await unsupported.stop();
      expect(unsupported.currentPeers(), isEmpty);
      await unsupported.dispose();
    });
  });

  group('PeerReachabilityMonitor Wi-Fi Aware LAN integration', () {
    test(
      'promotes Wi-Fi Aware peer into LAN tier when mDNS has no entry',
      () async {
        final storage = MockStorageService();
        await storage.saveFollow(
          Follow(
            pubkey: 'peer-aware',
            connectionCard: '{"pubkey":"peer-aware","endpoints":[]}',
            feedKey: Uint8List(32),
          ),
        );
        final mdns = MockMdnsService();
        final wifiAware = _FakeWifiAwareService();
        final tor = MockTorService();
        final lanClient = MockClient((req) async {
          if (req.url.toString() == 'http://127.0.0.1:54321/status') {
            return http.Response(jsonEncode({'pubkey': 'peer-aware'}), 200);
          }
          return http.Response('not found', 404);
        });

        final monitor = PeerReachabilityMonitor(
          mdns: mdns,
          wifiAware: wifiAware,
          tor: tor,
          storage: storage,
          lanProbeClient: lanClient,
          torProbeClient: () => null,
          clock: const SystemClock(),
          probeInterval: const Duration(minutes: 5),
        );

        await monitor.start();
        // Initially unreachable (no mDNS, no Wi-Fi Aware peer yet).
        expect(await monitor.bestConnectionFor('peer-aware'), isNull);

        // Wi-Fi Aware discovers the peer over local loopback proxy.
        wifiAware.emitPeer(
          const LanPeer(pubkey: 'peer-aware', host: '127.0.0.1', port: 54321),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final conn = await monitor.bestConnectionFor('peer-aware');
        expect(conn, isNotNull);
        expect(conn!.transport, PeerTransport.lan);
        expect(conn.baseUrl, 'http://127.0.0.1:54321');

        await monitor.stop();
        await wifiAware.dispose();
      },
    );
  });
}
