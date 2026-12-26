import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:starling/models/connection_card.dart';
import 'package:starling/models/signaling_message.dart';
import 'package:starling/services/clock.dart';
import 'package:starling/services/crypto/crockford_base32.dart';
import 'package:starling/services/crypto/sodium_crypto_service.dart';
import 'package:starling/services/libp2p/libp2p_service.dart';
import 'package:starling/services/signaling/signaling_envelope.dart';
import 'package:starling/services/signaling_service.dart';
import 'package:starling/services/types.dart';
import 'package:starling/sync/libp2p_upgrader.dart';
import 'package:starling/sync/peer_reachability_monitor.dart';

import '../helpers/mocks/mock_mdns_service.dart';
import '../helpers/mocks/mock_storage_service.dart';
import '../helpers/mocks/mock_tor_service.dart';

class _LoopbackChannel implements SignalingChannel {
  _LoopbackChannel({required this.remotePubkey, required this.onSend});

  final void Function(Uint8List) onSend;
  final _incoming = StreamController<Uint8List>.broadcast();

  @override
  final String remotePubkey;

  @override
  PeerTransport get transport => PeerTransport.tor;

  @override
  bool get isOpen => !_incoming.isClosed;

  @override
  Stream<Uint8List> get messages => _incoming.stream;

  @override
  Future<void> send(Uint8List data) async => onSend(data);

  void deliver(Uint8List data) => _incoming.add(data);

  @override
  Future<void> close() async {
    await _incoming.close();
  }
}

class _FakeSignalingService implements SignalingService {
  _FakeSignalingService(this.channel);
  final _LoopbackChannel channel;

  @override
  Future<SignalingChannel> connect(ConnectionCard card) async => channel;

  @override
  void onInboundConnection(void Function(SignalingChannel channel) handler) {}

  @override
  Map<String, SignalingChannel> get activeChannels => {
    channel.remotePubkey: channel,
  };

  @override
  Future<void> closeAll() async => channel.close();
}

class _MasqueRecordingLibp2p implements Libp2pService {
  bool directShouldFail = true;
  bool masqueDialed = false;
  String? lastRelayAddr;
  String? lastTargetAddr;
  String? lastToken;

  @override
  bool get isReady => true;

  @override
  String get localPeerId => '12D3KooWAlice';

  @override
  Stream<Libp2pEvent> get events => const Stream.empty();

  @override
  Future<void> init(String dataDir, Uint8List ed25519Seed) async {}

  @override
  Future<void> listen() async {}

  @override
  Future<void> rebindNetwork() async {}

  @override
  Future<List<Uint8List>> observedAddrs() async => const [];

  @override
  Future<void> addObservedAddr(Uint8List multiaddr) async {}

  @override
  Future<void> dialDirect(
    String remotePeerId,
    List<Uint8List> remoteAddrs, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (directShouldFail) {
      throw const Libp2pDialException('dual symmetric NAT blocked direct UDP');
    }
  }

  @override
  Future<void> dialViaMasqueRelay({
    required String remotePeerId,
    required String relayAddr,
    required String certFingerprint,
    required String bearerToken,
    required String targetAddr,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    masqueDialed = true;
    lastRelayAddr = relayAddr;
    lastTargetAddr = targetAddr;
    lastToken = bearerToken;
  }

  @override
  Future<String?> bindMasqueRelay({
    required String relayAddr,
    required String certFingerprint,
    required String bearerToken,
  }) async => '203.0.113.10:55555';

  @override
  Future<Libp2pStream> openStream(String remotePeerId, String protocol) async =>
      _PingStream(remotePeerId, protocol);

  @override
  void registerInboundHandler(
    String protocol,
    void Function(Libp2pStream stream) handler,
  ) {}

  @override
  Future<void> shutdown() async {}
}

class _PingStream implements Libp2pStream {
  _PingStream(this.remotePeerId, this.protocol);
  @override
  final String remotePeerId;
  @override
  final String protocol;

  @override
  Future<void> write(Uint8List data, {bool finish = false}) async {}

  @override
  Future<Uint8List> read({Duration? timeout}) async =>
      Uint8List.fromList(cbor.encode(const <String, dynamic>{}));

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Libp2pUpgrader falls back to MASQUE CONNECT-UDP when direct dial fails',
    () async {
      final crypto = await SodiumCryptoService.init();
      final storage = MockStorageService();
      final monitor = PeerReachabilityMonitor(
        mdns: MockMdnsService(),
        tor: MockTorService(),
        storage: storage,
        lanProbeClient: MockClient((_) async => http.Response('', 404)),
        torProbeClient: () => null,
        clock: const SystemClock(),
      );

      final aliceKeys = await crypto.generateKeyPair();
      final bobKeys = await crypto.generateKeyPair();
      final alicePk = crockfordBase32Encode(aliceKeys.publicKey);
      final bobPk = crockfordBase32Encode(bobKeys.publicKey);

      late _LoopbackChannel channel;
      channel = _LoopbackChannel(
        remotePubkey: bobPk,
        onSend: (envelopeBytes) {
          final incoming = unwrapSignalingMessage(
            crypto: crypto,
            envelopeBytes: envelopeBytes,
            myPubkey: bobPk,
            mySecretKey: bobKeys.secretKey,
          );
          final reply = SignalingMessage(
            type: SignalingMessageType.libp2pConnect,
            roomId: '',
            senderPubkey: bobPk,
            timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            payload: {
              'peer_id': '12D3KooWBob',
              'observed_addrs': [
                Uint8List.fromList([4, 198, 51, 100, 1]),
              ],
              'masque_addr': '203.0.113.10:55555',
              'nonce': Uint8List.fromList(
                (incoming.payload['nonce'] as List<dynamic>).cast<int>(),
              ),
              'punch_at_unix_ms': DateTime.now().millisecondsSinceEpoch,
            },
          );
          final wrapped = wrapSignalingMessage(
            crypto: crypto,
            message: reply,
            myPubkey: bobPk,
            mySecretKey: bobKeys.secretKey,
            recipientPubkey: alicePk,
          );
          Timer(const Duration(milliseconds: 10), () => channel.deliver(wrapped));
        },
      );

      final libp2p = _MasqueRecordingLibp2p();
      final upgrader = Libp2pUpgrader(
        libp2p: libp2p,
        signaling: _FakeSignalingService(channel),
        reachability: monitor,
        clock: const SystemClock(),
        crypto: crypto,
        localPubkeyLookup: () async => alicePk,
        localSecretKeyLookup: () async => aliceKeys.secretKey,
      );

      const qr = QuicRelayEndpoint(
        relayAddr: '203.0.113.10:4433',
        certFingerprint: 'testFp123',
        bearerToken: 'ownerScopedToken',
      );
      final bobCard = ConnectionCard(
        pubkey: bobPk,
        endpoints: [
          const Endpoint(type: 'onion', address: 'bob.onion:80'),
          qr.toEndpoint(),
        ],
      );
      final follow = Follow(
        pubkey: bobPk,
        connectionCard: jsonEncode(bobCard.toMap()),
        feedKey: Uint8List(32),
      );
      final torConn = PeerConnection(
        pubkey: bobPk,
        baseUrl: 'http://bob.onion:80',
        transport: PeerTransport.tor,
      );

      final upgraded = await upgrader.tryUpgrade(torConn, follow);
      expect(upgraded, isTrue);
      expect(libp2p.masqueDialed, isTrue);
      expect(libp2p.lastRelayAddr, '203.0.113.10:4433');
      expect(libp2p.lastTargetAddr, '203.0.113.10:55555');
      expect(libp2p.lastToken, 'ownerScopedToken');

      final promoted = await monitor.bestConnectionFor(bobPk);
      expect(promoted?.transport, PeerTransport.libp2pDirect);
      expect(promoted?.baseUrl, 'libp2p://12D3KooWBob');

      await monitor.stop();
      await channel.close();
    },
  );
}
