import 'dart:typed_data';

import 'package:starling/models/models.dart';
import 'package:starling/services/types.dart';
import 'package:starling/sync/sync_engine.dart';
import 'package:starling/sync/transport_router.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records every call so tests can assert which backing transport
/// [TransportRouter] picked for a given [PeerTransport].
class _RecordingTransport implements SyncTransport {
  final calls = <String>[];

  @override
  Future<Manifest> fetchManifest(
    PeerConnection peer, {
    int? since,
    int? until,
    String? untilId,
    String? requesterPubkey,
    int? ackRotationAt,
    int? cardSeenAt,
    Uint8List? ackSig,
  }) async {
    calls.add('fetchManifest');
    return Manifest(pubkey: peer.pubkey, events: const [], hasOlder: false);
  }

  @override
  Future<Envelope> fetchEnvelope(PeerConnection peer, {int? since}) async {
    calls.add('fetchEnvelope');
    return const Envelope(version: '1', items: []);
  }

  @override
  Future<Envelope> fetchEventsByIds(
    PeerConnection peer,
    List<String> ids,
  ) async {
    calls.add('fetchEventsByIds');
    return const Envelope(version: '1', items: []);
  }

  @override
  Future<Uint8List> fetchMedia(PeerConnection peer, String hash) async {
    calls.add('fetchMedia');
    return Uint8List(0);
  }

  @override
  Future<void> pushEnvelope(PeerConnection peer, Envelope envelope) async {
    calls.add('pushEnvelope');
  }
}

PeerConnection _peer(PeerTransport transport) => PeerConnection(
  pubkey: 'alice',
  baseUrl: transport.dialsViaTor
      ? 'http://example.onion'
      : 'http://192.168.1.2:8080',
  transport: transport,
);

void main() {
  late _RecordingTransport lan;
  late _RecordingTransport tor;
  late _RecordingTransport libp2p;
  late TransportRouter router;

  setUp(() {
    lan = _RecordingTransport();
    tor = _RecordingTransport();
    libp2p = _RecordingTransport();
    router = TransportRouter(lan: lan, tor: tor, libp2p: libp2p);
  });

  test('routes lan connections to the LAN transport', () async {
    await router.fetchManifest(_peer(PeerTransport.lan));
    expect(lan.calls, ['fetchManifest']);
    expect(tor.calls, isEmpty);
    expect(libp2p.calls, isEmpty);
  });

  test('routes tor connections to the Tor transport', () async {
    await router.fetchManifest(_peer(PeerTransport.tor));
    expect(tor.calls, ['fetchManifest']);
    expect(lan.calls, isEmpty);
  });

  test(
    'routes relay connections to the Tor transport (.onion endpoints)',
    () async {
      // Plan 15 review B2: relay endpoints are .onion hosts; dialing them
      // with the LAN http.Client can never succeed, so relay MUST share the
      // Tor dialer (and agree with PeerReachabilityMonitor's probe client).
      await router.fetchManifest(_peer(PeerTransport.relay));
      await router.fetchEnvelope(_peer(PeerTransport.relay));
      await router.fetchMedia(_peer(PeerTransport.relay), 'abc');
      await router.pushEnvelope(
        _peer(PeerTransport.relay),
        const Envelope(version: '1', items: []),
      );
      expect(tor.calls, [
        'fetchManifest',
        'fetchEnvelope',
        'fetchMedia',
        'pushEnvelope',
      ]);
      expect(lan.calls, isEmpty);
    },
  );

  test('routes libp2pDirect to the libp2p transport', () async {
    await router.fetchManifest(_peer(PeerTransport.libp2pDirect));
    expect(libp2p.calls, ['fetchManifest']);
    expect(lan.calls, isEmpty);
    expect(tor.calls, isEmpty);
  });

  test('libp2pDirect without a libp2p transport throws StateError', () {
    final bare = TransportRouter(lan: lan, tor: tor);
    expect(
      () => bare.fetchManifest(_peer(PeerTransport.libp2pDirect)),
      throwsStateError,
    );
  });

  test('dialsViaTor covers exactly tor and relay', () {
    // Pins the predicate the reachability monitor uses so the router's
    // case grouping and the monitor's probe client can't drift apart.
    expect(PeerTransport.tor.dialsViaTor, isTrue);
    expect(PeerTransport.relay.dialsViaTor, isTrue);
    expect(PeerTransport.lan.dialsViaTor, isFalse);
    expect(PeerTransport.libp2pDirect.dialsViaTor, isFalse);
  });
}
