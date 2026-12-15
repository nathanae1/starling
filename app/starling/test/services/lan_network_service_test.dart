import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:starling/services/lan_network_service.dart';
import '../helpers/mocks/mock_mdns_service.dart';
import 'package:starling/services/types.dart';

void main() {
  // S7: relay connections must not carry follower-identifying params —
  // the relay ignores them, but its operator/logs would see each
  // follower's pubkey + poll cadence. Direct connections keep them.
  group('LanNetworkService.fetchManifest identity params', () {
    late Uri captured;
    late LanNetworkService service;

    setUp(() {
      service = LanNetworkService(
        mdns: MockMdnsService(),
        httpClient: MockClient((req) async {
          captured = req.url;
          return http.Response.bytes(
            cbor.encode(<String, dynamic>{
              'pubkey': 'peer-1',
              'events': <dynamic>[],
              'has_older': false,
            }),
            200,
            headers: const {'content-type': 'application/cbor'},
          );
        }),
      );
    });

    Future<void> fetch(PeerTransport transport) => service.fetchManifest(
      PeerConnection(
        pubkey: 'peer-1',
        baseUrl: 'http://peer.example:80',
        transport: transport,
      ),
      since: 100,
      requesterPubkey: 'me-pubkey',
      ackRotationAt: 500,
      cardSeenAt: 600,
      ackSig: Uint8List.fromList(List.filled(64, 0xAB)),
    );

    test(
      'relay transport strips requester_pubkey and all ack params',
      () async {
        await fetch(PeerTransport.relay);
        expect(captured.queryParameters, {'since': '100'});
      },
    );

    for (final transport in [PeerTransport.lan, PeerTransport.tor]) {
      test('${transport.name} transport sends identity + ack params', () async {
        await fetch(transport);
        final q = captured.queryParameters;
        expect(q['since'], '100');
        expect(q['requester_pubkey'], 'me-pubkey');
        expect(q['ack_rotation_at'], '500');
        expect(q['card_seen_at'], '600');
        expect(q['ack_sig'], 'ab' * 64);
        expect(q['include_comments'], '1');
      });
    }
  });

  group('LanNetworkService.fetchEventsByIds (STR-03)', () {
    const peer = PeerConnection(
      pubkey: 'peer-1',
      baseUrl: 'http://peer.example:80',
      transport: PeerTransport.lan,
    );

    LanNetworkService serviceAnswering(
      int status, {
      void Function(http.Request)? onRequest,
    }) => LanNetworkService(
      mdns: MockMdnsService(),
      httpClient: MockClient((req) async {
        onRequest?.call(req);
        return http.Response.bytes(
          status == 200
              ? cbor.encode(<String, dynamic>{
                  'version': '2026-03-24',
                  'items': <dynamic>[],
                })
              : const <int>[],
          status,
        );
      }),
    );

    test('POSTs {ids} as CBOR to /events/fetch', () async {
      late http.Request captured;
      await serviceAnswering(
        200,
        onRequest: (r) => captured = r,
      ).fetchEventsByIds(peer, ['a', 'b']);
      expect(captured.method, 'POST');
      expect(captured.url.path, '/events/fetch');
      final body = cbor.decode(captured.bodyBytes) as Map<dynamic, dynamic>;
      expect(body['ids'], ['a', 'b']);
    });

    for (final status in [404, 405]) {
      test('$status means the peer predates the route', () async {
        await expectLater(
          serviceAnswering(status).fetchEventsByIds(peer, ['a']),
          throwsA(isA<FetchByIdsUnsupportedException>()),
        );
      });
    }

    test('other failures stay NetworkException', () async {
      await expectLater(
        serviceAnswering(500).fetchEventsByIds(peer, ['a']),
        throwsA(isA<NetworkException>()),
      );
    });
  });
}
