import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:starling/models/models.dart';
import 'package:starling/services/signaling/tor_websocket.dart';
import 'package:starling/services/signaling/ws_signaling_service.dart';
import 'package:starling/services/types.dart';

import '../../helpers/mocks/mock_crypto_service.dart';

void main() {
  late MockCryptoService crypto;
  late Uint8List localSecretKey;
  const localPubkey = 'LOCALPUBKEY1234567890ABCDEF';
  const remotePubkey = 'REMOTEPUBKEY1234567890ABCDEF';
  const remoteCard = ConnectionCard(pubkey: remotePubkey);

  setUp(() {
    crypto = MockCryptoService();
    localSecretKey = Uint8List.fromList(List<int>.filled(64, 0x42));
  });

  group('computeWebSocketAccept', () {
    test('matches RFC 6455 §1.3 test vector', () {
      expect(
        computeWebSocketAccept('dGhlIHNhbXBsZSBub25jZQ=='),
        's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
      );
    });
  });

  group('WsSignalingService Tor SOCKS5 tunneling', () {
    test(
      'routes .onion / PeerTransport.tor through SOCKS5 (ATYP=0x03), '
      'preserves X-Starling-* auth headers, and exchanges binary messages',
      () async {
        final wsServer = await _MockWsEchoServer.start();
        addTearDown(wsServer.close);

        final proxy = await _MockSocks5Proxy.start(upstreamPort: wsServer.port);
        addTearDown(proxy.close);

        const onionHost =
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion';
        var socksLookupCalls = 0;

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://$onionHost:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () {
            socksLookupCalls++;
            return (host: InternetAddress.loopbackIPv4.address, port: proxy.port);
          },
        );
        addTearDown(service.closeAll);

        final channel = await service.connect(remoteCard);

        expect(socksLookupCalls, 1);
        expect(proxy.requests, hasLength(1));
        expect(proxy.requests.single.atyp, 0x03);
        expect(proxy.requests.single.host, onionHost);
        expect(proxy.requests.single.port, 80);

        expect(wsServer.requests, hasLength(1));
        final captured = wsServer.requests.single;
        expect(captured.path, '/ws/signal');
        expect(captured.host, onionHost);
        expect(captured.pubkey, localPubkey);
        expect(captured.timestamp, isNotNull);
        final parsedTs = int.tryParse(captured.timestamp!);
        expect(parsedTs, isNotNull);
        final expectedSig = base64.encode(
          crypto.sign(
            localSecretKey,
            Uint8List.fromList(utf8.encode('websocket-upgrade$parsedTs')),
          ),
        );
        expect(captured.sig, expectedSig);

        // Bidirectional binary framing over the tunneled WebSocket.
        final outgoing = Uint8List.fromList(<int>[1, 2, 3, 4, 5]);
        final replyFuture = channel.messages.first;
        await channel.send(outgoing);
        final reply = await replyFuture.timeout(const Duration(seconds: 5));
        expect(reply, Uint8List.fromList(<int>[0xee, 1, 2, 3, 4, 5]));
        expect(wsServer.receivedMessages, [outgoing]);

        await channel.close();
      },
    );

    test(
      'routes PeerTransport.relay (dialsViaTor) through SOCKS5',
      () async {
        final wsServer = await _MockWsEchoServer.start();
        addTearDown(wsServer.close);

        final proxy = await _MockSocks5Proxy.start(upstreamPort: wsServer.port);
        addTearDown(proxy.close);

        const relayHost =
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.onion';

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://$relayHost:8080',
            transport: PeerTransport.relay,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (
            host: InternetAddress.loopbackIPv4.address,
            port: proxy.port,
          ),
        );
        addTearDown(service.closeAll);

        final channel = await service.connect(remoteCard);
        expect(proxy.requests, hasLength(1));
        expect(proxy.requests.single.atyp, 0x03);
        expect(proxy.requests.single.host, relayHost);
        expect(proxy.requests.single.port, 8080);
        expect(wsServer.requests.single.host, '$relayHost:8080');

        await channel.close();
      },
    );

    test(
      'routes .onion host through SOCKS5 even when transport is PeerTransport.lan',
      () async {
        final wsServer = await _MockWsEchoServer.start();
        addTearDown(wsServer.close);

        final proxy = await _MockSocks5Proxy.start(upstreamPort: wsServer.port);
        addTearDown(proxy.close);

        const onionHost =
            'cccccccccccccccccccccccccccccccccccccccccccccccccccccccc.onion';

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://$onionHost:80',
            transport: PeerTransport.lan,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (
            host: InternetAddress.loopbackIPv4.address,
            port: proxy.port,
          ),
        );
        addTearDown(service.closeAll);

        final channel = await service.connect(remoteCard);
        expect(proxy.requests, hasLength(1));
        expect(proxy.requests.single.atyp, 0x03);
        expect(proxy.requests.single.host, onionHost);

        await channel.close();
      },
    );

    test(
      'preserves WebSocket frame bytes pipelined immediately after HTTP 101 headers',
      () async {
        final rawServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final acceptedSockets = <Socket>[];

        final serverSub = rawServer.listen((socket) {
          acceptedSockets.add(socket);
          final buf = BytesBuilder(copy: false);
          late StreamSubscription<Uint8List> connSub;
          connSub = socket.listen((chunk) {
            buf.add(chunk);
            final text = utf8.decode(buf.toBytes(), allowMalformed: true);
            if (!text.contains('\r\n\r\n')) return;
            unawaited(connSub.cancel());

            final keyLine = text
                .split('\r\n')
                .firstWhere(
                  (line) => line.toLowerCase().startsWith('sec-websocket-key:'),
                );
            final key = keyLine.substring(keyLine.indexOf(':') + 1).trim();
            final accept = computeWebSocketAccept(key);

            // Combine HTTP 101 response headers and an unmasked server->client
            // RFC 6455 binary frame ([0xde, 0xad, 0xbe, 0xef]) in one write.
            final responseHeader = utf8.encode(
              'HTTP/1.1 101 Switching Protocols\r\n'
              'Upgrade: websocket\r\n'
              'Connection: Upgrade\r\n'
              'Sec-WebSocket-Accept: $accept\r\n'
              '\r\n',
            );
            const pipelinedFrame = <int>[0x82, 0x04, 0xde, 0xad, 0xbe, 0xef];
            final combined = Uint8List(
              responseHeader.length + pipelinedFrame.length,
            )
              ..setRange(0, responseHeader.length, responseHeader)
              ..setRange(
                responseHeader.length,
                responseHeader.length + pipelinedFrame.length,
                pipelinedFrame,
              );
            socket.add(combined);
            unawaited(socket.flush());
          });
        });
        addTearDown(() async {
          await serverSub.cancel();
          for (final s in acceptedSockets) {
            s.destroy();
          }
          await rawServer.close();
        });

        final proxy = await _MockSocks5Proxy.start(
          upstreamPort: rawServer.port,
        );
        addTearDown(proxy.close);

        final wsChannel = await connectTorWebSocket(
          uri: Uri.parse(
            'ws://dddddddddddddddddddddddddddddddddddddddddddddddddddddddd.onion:80/ws/signal',
          ),
          socksHost: InternetAddress.loopbackIPv4.address,
          socksPort: proxy.port,
        );
        addTearDown(() => wsChannel.sink.close());

        final firstFrame = await wsChannel.stream.first.timeout(
          const Duration(seconds: 5),
        );
        expect(firstFrame, Uint8List.fromList(<int>[0xde, 0xad, 0xbe, 0xef]));
      },
    );
  });

  group('WsSignalingService LAN direct path', () {
    test(
      'connects directly via WebSocket without invoking socksProxyLookup',
      () async {
        final wsServer = await _MockWsEchoServer.start();
        addTearDown(wsServer.close);

        var socksLookupCalls = 0;
        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://127.0.0.1:${wsServer.port}',
            transport: PeerTransport.lan,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () {
            socksLookupCalls++;
            return (host: '127.0.0.1', port: 1);
          },
        );
        addTearDown(service.closeAll);

        final channel = await service.connect(remoteCard);

        expect(socksLookupCalls, 0);
        expect(wsServer.requests, hasLength(1));
        expect(wsServer.requests.single.path, '/ws/signal');
        expect(wsServer.requests.single.pubkey, localPubkey);
        expect(wsServer.requests.single.sig, isNotNull);
        expect(wsServer.requests.single.timestamp, isNotNull);

        final payload = Uint8List.fromList(<int>[10, 20, 30]);
        final replyFuture = channel.messages.first;
        await channel.send(payload);
        final reply = await replyFuture.timeout(const Duration(seconds: 5));
        expect(reply, Uint8List.fromList(<int>[0xee, 10, 20, 30]));

        await channel.close();
      },
    );
  });

  group('WsSignalingService Tor error handling & cleanup', () {
    test('throws StateError when socksProxyLookup is null', () async {
      final service = WsSignalingService(
        crypto: crypto,
        peerFactory: (_) async => const PeerConnection(
          pubkey: remotePubkey,
          baseUrl: 'http://example.onion:80',
          transport: PeerTransport.tor,
        ),
        localPubkey: localPubkey,
        localSecretKey: localSecretKey,
      );

      await expectLater(
        service.connect(remoteCard),
        throwsA(isA<StateError>()),
      );
      expect(service.activeChannels, isEmpty);
    });

    test(
      'throws StateError when socksProxyLookup returns null or port 0',
      () async {
        final serviceNull = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://example.onion:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => null,
        );
        await expectLater(
          serviceNull.connect(remoteCard),
          throwsA(isA<StateError>()),
        );

        final serviceZeroPort = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://example.onion:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (host: '127.0.0.1', port: 0),
        );
        await expectLater(
          serviceZeroPort.connect(remoteCard),
          throwsA(isA<StateError>()),
        );
        expect(serviceZeroPort.activeChannels, isEmpty);
      },
    );

    test(
      'rejects non-101 HTTP upgrade response and closes tunnel socket',
      () async {
        final rawServer = await _startRawHttpServer(
          'HTTP/1.1 401 Unauthorized\r\n'
          'Content-Length: 12\r\n'
          '\r\n'
          'Unauthorized',
        );
        addTearDown(rawServer.close);

        final proxy = await _MockSocks5Proxy.start(
          upstreamPort: rawServer.port,
        );
        addTearDown(proxy.close);

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://reject.onion:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (
            host: InternetAddress.loopbackIPv4.address,
            port: proxy.port,
          ),
        );

        await expectLater(
          service.connect(remoteCard),
          throwsA(isA<TorWebSocketException>()),
        );
        // Verify the client cleaned up and closed the SOCKS5 tunnel socket.
        await proxy.clientClosed.future.timeout(const Duration(seconds: 5));
        expect(service.activeChannels, isEmpty);
      },
    );

    test(
      'rejects invalid Sec-WebSocket-Accept and closes tunnel socket',
      () async {
        final rawServer = await _startRawHttpServer(
          'HTTP/1.1 101 Switching Protocols\r\n'
          'Upgrade: websocket\r\n'
          'Connection: Upgrade\r\n'
          'Sec-WebSocket-Accept: wrong-accept-value==\r\n'
          '\r\n',
        );
        addTearDown(rawServer.close);

        final proxy = await _MockSocks5Proxy.start(
          upstreamPort: rawServer.port,
        );
        addTearDown(proxy.close);

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://badaccept.onion:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (
            host: InternetAddress.loopbackIPv4.address,
            port: proxy.port,
          ),
        );

        await expectLater(
          service.connect(remoteCard),
          throwsA(isA<TorWebSocketException>()),
        );
        await proxy.clientClosed.future.timeout(const Duration(seconds: 5));
        expect(service.activeChannels, isEmpty);
      },
    );

    test(
      'times out stalled HTTP upgrade and closes tunnel socket',
      () async {
        // Accepts TCP connections and never writes a response.
        final stalledServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final openSockets = <Socket>[];
        final serverSub = stalledServer.listen((socket) {
          openSockets.add(socket);
          socket.listen((_) {}, onError: (Object _) {});
        });
        addTearDown(() async {
          await serverSub.cancel();
          for (final s in openSockets) {
            s.destroy();
          }
          await stalledServer.close();
        });

        final proxy = await _MockSocks5Proxy.start(
          upstreamPort: stalledServer.port,
        );
        addTearDown(proxy.close);

        final service = WsSignalingService(
          crypto: crypto,
          peerFactory: (_) async => const PeerConnection(
            pubkey: remotePubkey,
            baseUrl: 'http://stalled.onion:80',
            transport: PeerTransport.tor,
          ),
          localPubkey: localPubkey,
          localSecretKey: localSecretKey,
          socksProxyLookup: () => (
            host: InternetAddress.loopbackIPv4.address,
            port: proxy.port,
          ),
          torConnectTimeout: const Duration(milliseconds: 150),
        );

        await expectLater(
          service.connect(remoteCard),
          throwsA(isA<TimeoutException>()),
        );
        await proxy.clientClosed.future.timeout(const Duration(seconds: 5));
        expect(service.activeChannels, isEmpty);
      },
    );
  });
}

class _CapturedUpgradeRequest {
  const _CapturedUpgradeRequest({
    required this.path,
    required this.host,
    required this.pubkey,
    required this.sig,
    required this.timestamp,
  });

  final String path;
  final String? host;
  final String? pubkey;
  final String? sig;
  final String? timestamp;
}

/// Local HTTP/WebSocket echo server that captures upgrade headers and echoes
/// every received binary frame back prefixed with `0xee`.
class _MockWsEchoServer {
  _MockWsEchoServer._(this._server);

  final HttpServer _server;
  final List<_CapturedUpgradeRequest> requests = <_CapturedUpgradeRequest>[];
  final List<Uint8List> receivedMessages = <Uint8List>[];
  final List<WebSocket> _sockets = <WebSocket>[];

  int get port => _server.port;

  static Future<_MockWsEchoServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _MockWsEchoServer._(server);
    server.listen((req) async {
      mock.requests.add(
        _CapturedUpgradeRequest(
          path: req.uri.path,
          host: req.headers.value('host'),
          pubkey: req.headers.value('x-starling-pubkey'),
          sig: req.headers.value('x-starling-sig'),
          timestamp: req.headers.value('x-starling-timestamp'),
        ),
      );
      final ws = await WebSocketTransformer.upgrade(req);
      mock._sockets.add(ws);
      ws.listen((dynamic data) {
        if (data is List<int>) {
          final bytes = Uint8List.fromList(data);
          mock.receivedMessages.add(bytes);
          ws.add(Uint8List.fromList(<int>[0xee, ...bytes]));
        }
      });
    });
    return mock;
  }

  Future<void> close() async {
    for (final ws in _sockets) {
      try {
        await ws.close();
      } catch (_) {}
    }
    await _server.close(force: true);
  }
}

class _SocksConnectRequest {
  const _SocksConnectRequest({
    required this.atyp,
    required this.host,
    required this.port,
  });

  final int atyp;
  final String host;
  final int port;
}

enum _SocksPhase { greeting, connect, relay }

/// Minimal local SOCKS5 no-auth proxy that records `ATYP=0x03` CONNECT
/// requests and bridges traffic to `127.0.0.1:[upstreamPort]`.
class _MockSocks5Proxy {
  _MockSocks5Proxy._(this._server, this.upstreamPort);

  final ServerSocket _server;
  final int upstreamPort;
  final List<_SocksConnectRequest> requests = <_SocksConnectRequest>[];
  final Completer<void> clientClosed = Completer<void>();
  final List<Socket> _activeSockets = <Socket>[];
  var _closed = false;

  int get port => _server.port;

  static Future<_MockSocks5Proxy> start({required int upstreamPort}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _MockSocks5Proxy._(server, upstreamPort);
    server.listen(proxy._handleClient);
    return proxy;
  }

  void _handleClient(Socket client) {
    _activeSockets.add(client);
    final buf = BytesBuilder(copy: false);
    var phase = _SocksPhase.greeting;
    Socket? upstream;

    late StreamSubscription<Uint8List> clientSub;
    clientSub = client.listen(
      (chunk) {
        if (phase == _SocksPhase.relay) {
          upstream?.add(chunk);
          return;
        }
        buf.add(chunk);
        while (true) {
          final snap = buf.toBytes();
          if (phase == _SocksPhase.greeting) {
            if (snap.length < 2) return;
            final nMethods = snap[1];
            if (snap.length < 2 + nMethods) return;
            final all = buf.takeBytes();
            if (all.length > 2 + nMethods) {
              buf.add(Uint8List.sublistView(all, 2 + nMethods));
            }
            client.add(const <int>[0x05, 0x00]);
            phase = _SocksPhase.connect;
            continue;
          }
          if (phase == _SocksPhase.connect) {
            if (snap.length < 5) return;
            final atyp = snap[3];
            if (atyp != 0x03) {
              client.add(const <int>[0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
              client.destroy();
              return;
            }
            final domainLen = snap[4];
            final reqLen = 4 + 1 + domainLen + 2;
            if (snap.length < reqLen) return;
            final all = buf.takeBytes();
            final host = utf8.decode(
              Uint8List.sublistView(all, 5, 5 + domainLen),
            );
            final targetPort =
                (all[5 + domainLen] << 8) | all[5 + domainLen + 1];
            final leftover = all.length > reqLen
                ? Uint8List.sublistView(all, reqLen)
                : null;
            requests.add(
              _SocksConnectRequest(atyp: atyp, host: host, port: targetPort),
            );

            phase = _SocksPhase.relay;
            clientSub.pause();
            unawaited(
              Socket.connect(InternetAddress.loopbackIPv4, upstreamPort).then(
                (up) {
                  if (_closed) {
                    up.destroy();
                    return;
                  }
                  upstream = up;
                  _activeSockets.add(up);
                  up.listen(
                    (data) {
                      try {
                        client.add(data);
                      } catch (_) {}
                    },
                    onError: (Object _) {},
                    onDone: () {
                      try {
                        client.destroy();
                      } catch (_) {}
                    },
                  );
                  client.add(<int>[
                    0x05,
                    0x00,
                    0x00,
                    0x01,
                    127,
                    0,
                    0,
                    1,
                    (upstreamPort >> 8) & 0xff,
                    upstreamPort & 0xff,
                  ]);
                  if (leftover != null && leftover.isNotEmpty) {
                    up.add(leftover);
                  }
                  clientSub.resume();
                },
                onError: (Object _) {
                  client.destroy();
                },
              ),
            );
            return;
          }
        }
      },
      onError: (Object _) {
        if (!clientClosed.isCompleted) clientClosed.complete();
        upstream?.destroy();
      },
      onDone: () {
        if (!clientClosed.isCompleted) clientClosed.complete();
        upstream?.destroy();
      },
    );
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _activeSockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// Raw TCP server that reads an HTTP request up to `\r\n\r\n`, writes
/// [rawResponse], and keeps the socket open so tests can assert the client
/// closes its end on upgrade failure.
class _RawHttpServer {
  _RawHttpServer._(this._server, this._sockets);

  final ServerSocket _server;
  final List<Socket> _sockets;

  int get port => _server.port;

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

Future<_RawHttpServer> _startRawHttpServer(String rawResponse) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final sockets = <Socket>[];
  server.listen((socket) {
    sockets.add(socket);
    final buf = BytesBuilder(copy: false);
    var responded = false;
    socket.listen(
      (chunk) {
        if (responded) return;
        buf.add(chunk);
        final text = utf8.decode(buf.toBytes(), allowMalformed: true);
        if (!text.contains('\r\n\r\n')) return;
        responded = true;
        socket.add(utf8.encode(rawResponse));
        unawaited(socket.flush());
      },
      onError: (Object _) {},
    );
  });
  return _RawHttpServer._(server, sockets);
}
