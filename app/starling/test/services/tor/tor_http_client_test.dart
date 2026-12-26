import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:starling/services/tor/tor_http_client.dart';

void main() {
  group('TorHttpClient keep-alive connection pooling', () {
    test(
      'reuses a single SOCKS5 tunnel across Content-Length, POST, chunked, 204, and HEAD responses',
      () async {
        final received = <_CapturedRequest>[];
        final server = await _RawHttpServer.start((req) async {
          received.add(req);
          switch (req.path) {
            case '/status':
              const body = '{"ok":true}';
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                'Content-Type: application/json\r\n'
                'Content-Length: ${body.length}\r\n'
                '\r\n'
                '$body',
              );
            case '/echo':
              final bodyText = utf8.decode(req.body);
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: ${req.body.length}\r\n'
                '\r\n'
                '$bodyText',
              );
            case '/chunked':
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                'Transfer-Encoding: chunked\r\n'
                '\r\n'
                '5\r\nhello\r\n'
                '6\r\n world\r\n'
                '0\r\n'
                'X-Trailer: ignored\r\n'
                '\r\n',
              );
            case '/empty':
              return _RawHttpResponse.text(
                'HTTP/1.1 204 No Content\r\n'
                '\r\n',
              );
            case '/head':
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: 4096\r\n'
                '\r\n',
              );
            default:
              return _RawHttpResponse.text(
                'HTTP/1.1 404 Not Found\r\n'
                'Content-Length: 0\r\n'
                '\r\n',
              );
          }
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final base = 'http://peer-a.onion:${server.port}';

        final r1 = await client.get(Uri.parse('$base/status'));
        expect(r1.statusCode, 200);
        expect(r1.body, '{"ok":true}');

        final r2 = await client.post(
          Uri.parse('$base/echo'),
          body: 'ping-payload',
        );
        expect(r2.statusCode, 200);
        expect(r2.body, 'ping-payload');

        final r3 = await client.get(Uri.parse('$base/chunked'));
        expect(r3.statusCode, 200);
        expect(r3.body, 'hello world');

        final r4 = await client.delete(Uri.parse('$base/empty'));
        expect(r4.statusCode, 204);
        expect(r4.bodyBytes, isEmpty);

        final r5 = await client.head(Uri.parse('$base/head'));
        expect(r5.statusCode, 200);
        expect(r5.bodyBytes, isEmpty);

        expect(proxy.connectCount, 1);
        expect(server.connectionCount, 1);
        expect(client.idleConnectionCount, 1);
        expect(received.length, 5);
        for (final req in received) {
          expect(req.headers['connection'], 'keep-alive');
        }
      },
    );

    test(
      'evicts stale pooled socket closed by server and retries once on a fresh tunnel',
      () async {
        final server = await _RawHttpServer.start((req) async {
          final bodyText = utf8.decode(req.body);
          return _RawHttpResponse.text(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: ${req.body.length}\r\n'
            '\r\n'
            '$bodyText',
          );
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final uri = Uri.parse('http://peer-stale.onion:${server.port}/echo');

        final first = await client.post(uri, body: 'first');
        expect(first.statusCode, 200);
        expect(first.body, 'first');
        expect(proxy.connectCount, 1);
        expect(client.idleConnectionCount, 1);

        // Simulate the remote server closing the idle keep-alive socket.
        await server.closeAllConnections();
        await proxy.waitForActiveTunnels(0);

        // Next request must evict the stale socket and transparently retry once
        // with the full buffered request body intact.
        final second = await client.post(uri, body: 'retried-body');
        expect(second.statusCode, 200);
        expect(second.body, 'retried-body');
        expect(proxy.connectCount, 2);
        expect(server.connectionCount, 2);
        expect(client.idleConnectionCount, 1);
      },
    );

    test(
      'does not retry when a fresh (non-pooled) tunnel closes before headers',
      () async {
        final server = await _RawHttpServer.start((req) async {
          return const _RawHttpResponse.closeImmediately();
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final uri = Uri.parse('http://peer-drop.onion:${server.port}/drop');
        await expectLater(client.get(uri), throwsA(isA<Exception>()));
        expect(proxy.connectCount, 1);
        expect(client.idleConnectionCount, 0);
      },
    );

    test('does not reuse tunnel when server sends Connection: close', () async {
      final server = await _RawHttpServer.start((req) async {
        const body = 'bye';
        return _RawHttpResponse.text(
          'HTTP/1.1 200 OK\r\n'
          'Connection: close\r\n'
          'Content-Length: ${body.length}\r\n'
          '\r\n'
          '$body',
          closeAfter: true,
        );
      });
      addTearDown(server.close);

      final proxy = await _MockSocks5Proxy.start();
      addTearDown(proxy.close);

      final client = TorHttpClient(
        socksHost: '127.0.0.1',
        socksPort: proxy.port,
      );
      addTearDown(client.close);

      final uri = Uri.parse('http://peer-close.onion:${server.port}/one');

      final streamed = await client.send(http.Request('GET', uri));
      expect(streamed.persistentConnection, isFalse);
      final body1 = await streamed.stream.bytesToString();
      expect(body1, 'bye');
      expect(client.idleConnectionCount, 0);
      await proxy.waitForActiveTunnels(0);

      final res2 = await client.get(uri);
      expect(res2.statusCode, 200);
      expect(res2.body, 'bye');
      expect(proxy.connectCount, 2);
      expect(client.idleConnectionCount, 0);
    });

    test(
      'handles HTTP/1.0 keep-alive rules and read-to-EOF responses safely',
      () async {
        final server = await _RawHttpServer.start((req) async {
          switch (req.path) {
            case '/eof':
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                '\r\n'
                'until-eof',
                closeAfter: true,
              );
            case '/http10-close':
              return _RawHttpResponse.text(
                'HTTP/1.0 200 OK\r\n'
                'Content-Length: 4\r\n'
                '\r\n'
                'v1.0',
              );
            case '/http10-keepalive':
              return _RawHttpResponse.text(
                'HTTP/1.0 200 OK\r\n'
                'Connection: keep-alive\r\n'
                'Content-Length: 4\r\n'
                '\r\n'
                'kept',
              );
            default:
              return _RawHttpResponse.text(
                'HTTP/1.1 200 OK\r\n'
                'Content-Length: 2\r\n'
                '\r\n'
                'ok',
              );
          }
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final base = 'http://peer-framing.onion:${server.port}';

        // Read-to-EOF (no Content-Length, not chunked) is never pooled.
        final eofRes = await client.get(Uri.parse('$base/eof'));
        expect(eofRes.body, 'until-eof');
        expect(client.idleConnectionCount, 0);
        expect(proxy.connectCount, 1);

        // HTTP/1.0 without Connection: keep-alive is not pooled.
        final v10Close = await client.get(Uri.parse('$base/http10-close'));
        expect(v10Close.body, 'v1.0');
        expect(client.idleConnectionCount, 0);
        expect(proxy.connectCount, 2);

        // HTTP/1.0 with Connection: keep-alive IS pooled and reused.
        final v10Keep = await client.get(Uri.parse('$base/http10-keepalive'));
        expect(v10Keep.body, 'kept');
        expect(client.idleConnectionCount, 1);
        expect(proxy.connectCount, 3);

        final followUp = await client.get(Uri.parse('$base/ok'));
        expect(followUp.body, 'ok');
        expect(proxy.connectCount, 3);
      },
    );

    test(
      'discards tunnel when caller cancels response body stream early',
      () async {
        final holdRestOfBody = Completer<void>();
        addTearDown(() {
          if (!holdRestOfBody.isCompleted) holdRestOfBody.complete();
        });

        final server = await _RawHttpServer.start((req) async {
          if (req.path == '/large') {
            return _RawHttpResponse.stream((socket) async {
              socket.add(
                utf8.encode(
                  'HTTP/1.1 200 OK\r\n'
                  'Content-Length: 4096\r\n'
                  '\r\n',
                ),
              );
              socket.add(Uint8List.fromList(List<int>.filled(512, 0x78)));
              await socket.flush();
              // Hold the remaining 3584 bytes until the client cancels.
              await holdRestOfBody.future;
            });
          }
          const body = 'fresh-ok';
          return _RawHttpResponse.text(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: ${body.length}\r\n'
            '\r\n'
            '$body',
          );
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final base = 'http://peer-cancel.onion:${server.port}';
        final res = await client.send(http.Request('GET', Uri.parse('$base/large')));
        final gotFirstChunk = Completer<void>();
        late final StreamSubscription<List<int>> sub;
        sub = res.stream.listen((_) {
          if (!gotFirstChunk.isCompleted) {
            gotFirstChunk.complete();
          }
        });
        await gotFirstChunk.future;
        await sub.cancel();
        if (!holdRestOfBody.isCompleted) holdRestOfBody.complete();

        await proxy.waitForActiveTunnels(0);
        expect(client.idleConnectionCount, 0);

        final res2 = await client.get(Uri.parse('$base/next'));
        expect(res2.body, 'fresh-ok');
        expect(proxy.connectCount, 2);
      },
    );

    test('evicts and closes idle connections after idleTimeout', () async {
      final server = await _RawHttpServer.start((req) async {
        return _RawHttpResponse.text(
          'HTTP/1.1 200 OK\r\n'
          'Content-Length: 2\r\n'
          '\r\n'
          'ok',
        );
      });
      addTearDown(server.close);

      final proxy = await _MockSocks5Proxy.start();
      addTearDown(proxy.close);

      final client = TorHttpClient(
        socksHost: '127.0.0.1',
        socksPort: proxy.port,
        idleTimeout: const Duration(milliseconds: 120),
      );
      addTearDown(client.close);

      final uri = Uri.parse('http://peer-idle.onion:${server.port}/ping');

      final r1 = await client.get(uri);
      expect(r1.body, 'ok');
      expect(proxy.connectCount, 1);
      expect(client.idleConnectionCount, 1);
      expect(proxy.activeTunnelCount, 1);

      // Once idleTimeout elapses, the pooled tunnel is evicted and closed.
      await proxy.waitForActiveTunnels(0);
      expect(client.idleConnectionCount, 0);

      final r2 = await client.get(uri);
      expect(r2.body, 'ok');
      expect(proxy.connectCount, 2);
    });

    test('enforces maxIdlePerHost by evicting oldest idle tunnel', () async {
      var arrived = 0;
      final allArrived = Completer<void>();
      final release = Completer<void>();

      final server = await _RawHttpServer.start((req) async {
        arrived++;
        if (arrived == 3 && !allArrived.isCompleted) {
          allArrived.complete();
        }
        await release.future;
        return _RawHttpResponse.text(
          'HTTP/1.1 200 OK\r\n'
          'Content-Length: 2\r\n'
          '\r\n'
          'ok',
        );
      });
      addTearDown(server.close);

      final proxy = await _MockSocks5Proxy.start();
      addTearDown(proxy.close);

      final client = TorHttpClient(
        socksHost: '127.0.0.1',
        socksPort: proxy.port,
        maxIdlePerHost: 2,
        maxTotalIdle: 10,
      );
      addTearDown(client.close);

      final uri = Uri.parse('http://peer-cap.onion:${server.port}/work');
      final f1 = client.get(uri);
      final f2 = client.get(uri);
      final f3 = client.get(uri);

      await allArrived.future;
      expect(proxy.connectCount, 3);
      release.complete();

      final results = await Future.wait<http.Response>([f1, f2, f3]);
      for (final res in results) {
        expect(res.statusCode, 200);
      }

      // Only maxIdlePerHost (2) tunnels remain idle; the oldest 1 was closed.
      expect(client.idleConnectionCount, 2);
      await proxy.waitForActiveTunnels(2);
    });

    test(
      'enforces maxTotalIdle across hosts by evicting globally oldest tunnel',
      () async {
        final server = await _RawHttpServer.start((req) async {
          return _RawHttpResponse.text(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            '\r\n'
            'ok',
          );
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
          maxIdlePerHost: 2,
          maxTotalIdle: 2,
        );
        addTearDown(client.close);

        final uriA = Uri.parse('http://host-a.onion:${server.port}/x');
        final uriB = Uri.parse('http://host-b.onion:${server.port}/x');
        final uriC = Uri.parse('http://host-c.onion:${server.port}/x');

        await client.get(uriA);
        await client.get(uriB);
        expect(proxy.connectCount, 2);
        expect(client.idleConnectionCount, 2);

        // Request to host-c pushes total idle over 2, evicting host-a (oldest).
        await client.get(uriC);
        expect(proxy.connectCount, 3);
        expect(client.idleConnectionCount, 2);
        await proxy.waitForActiveTunnels(2);

        // host-b and host-c are still pooled (zero new SOCKS5 tunnels).
        await client.get(uriB);
        await client.get(uriC);
        expect(proxy.connectCount, 3);

        // host-a was evicted, so requesting it opens a fresh tunnel.
        await client.get(uriA);
        expect(proxy.connectCount, 4);
      },
    );

    test(
      'close() tears down all pooled tunnels, rejects new requests, and prevents in-flight re-pooling',
      () async {
        final inFlightStarted = Completer<void>();
        final releaseInFlight = Completer<void>();

        final server = await _RawHttpServer.start((req) async {
          if (req.path == '/slow') {
            if (!inFlightStarted.isCompleted) inFlightStarted.complete();
            await releaseInFlight.future;
          }
          return _RawHttpResponse.text(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            '\r\n'
            'ok',
          );
        });
        addTearDown(server.close);

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );

        final uriA = Uri.parse('http://close-a.onion:${server.port}/fast');
        final uriB = Uri.parse('http://close-b.onion:${server.port}/fast');
        final uriSlow = Uri.parse('http://close-c.onion:${server.port}/slow');

        await client.get(uriA);
        await client.get(uriB);
        expect(client.idleConnectionCount, 2);
        expect(proxy.activeTunnelCount, 2);

        final slowFuture = client.get(uriSlow);
        await inFlightStarted.future;
        expect(proxy.activeTunnelCount, 3);

        // Closing tears down the 2 idle tunnels immediately and blocks new sends.
        client.close();
        expect(client.idleConnectionCount, 0);
        await proxy.waitForActiveTunnels(1);

        await expectLater(
          client.get(uriA),
          throwsA(isA<http.ClientException>()),
        );

        // When the in-flight request completes, it closes rather than re-pooling.
        releaseInFlight.complete();
        final slowRes = await slowFuture;
        expect(slowRes.body, 'ok');
        expect(client.idleConnectionCount, 0);
        await proxy.waitForActiveTunnels(0);
      },
    );

    test(
      'reuses keep-alive tunnel cleanly against a real shelf_io HTTP server',
      () async {
        final shelfServer = await shelf_io.serve(
          (shelf.Request request) async {
            if (request.url.path == 'status') {
              return shelf.Response.ok(
                jsonEncode({'version': '1'}),
                headers: const {
                  'content-type': 'application/json; charset=utf-8',
                },
              );
            }
            if (request.url.path == 'media') {
              final payload = Uint8List.fromList(List<int>.filled(8192, 42));
              return shelf.Response.ok(
                Stream<List<int>>.fromIterable([
                  payload.sublist(0, 4096),
                  payload.sublist(4096),
                ]),
                headers: {
                  'content-type': 'application/octet-stream',
                  'content-length': payload.length.toString(),
                },
              );
            }
            if (request.url.path == 'empty') {
              return shelf.Response(204);
            }
            final reqBody = await request.readAsString();
            return shelf.Response.ok('echo:$reqBody');
          },
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() => shelfServer.close(force: true));

        final proxy = await _MockSocks5Proxy.start();
        addTearDown(proxy.close);

        final client = TorHttpClient(
          socksHost: '127.0.0.1',
          socksPort: proxy.port,
        );
        addTearDown(client.close);

        final base = 'http://shelf-peer.onion:${shelfServer.port}';

        final r1 = await client.get(Uri.parse('$base/status'));
        expect(r1.statusCode, 200);
        expect(jsonDecode(r1.body), {'version': '1'});

        final r2 = await client.post(Uri.parse('$base/echo'), body: 'hello');
        expect(r2.statusCode, 200);
        expect(r2.body, 'echo:hello');

        final r3 = await client.get(Uri.parse('$base/media'));
        expect(r3.statusCode, 200);
        expect(r3.bodyBytes.length, 8192);
        expect(r3.bodyBytes.every((b) => b == 42), isTrue);

        final r4 = await client.get(Uri.parse('$base/empty'));
        expect(r4.statusCode, 204);
        expect(r4.bodyBytes, isEmpty);

        expect(proxy.connectCount, 1);
        expect(client.idleConnectionCount, 1);
      },
    );
  });
}

/// Minimal local SOCKS5 no-auth proxy that maps every requested domain target
/// to `127.0.0.1:<targetPort>`, counting CONNECT handshakes and live tunnels.
class _MockSocks5Proxy {
  _MockSocks5Proxy._(this._server) {
    _server.listen(_handleClient);
  }

  static Future<_MockSocks5Proxy> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _MockSocks5Proxy._(server);
  }

  final ServerSocket _server;
  final Set<Socket> _clientSockets = {};
  final Set<Socket> _upstreamSockets = {};
  final StreamController<int> _activeCountController =
      StreamController<int>.broadcast();

  int _connectCount = 0;
  int _activeTunnels = 0;

  int get port => _server.port;
  int get connectCount => _connectCount;
  int get activeTunnelCount => _activeTunnels;

  Future<void> waitForActiveTunnels(
    int expected, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_activeTunnels == expected) return;
    await _activeCountController.stream
        .firstWhere((count) => count == expected)
        .timeout(timeout);
  }

  Future<void> close() async {
    await _server.close();
    for (final s in _clientSockets.toList(growable: false)) {
      s.destroy();
    }
    for (final s in _upstreamSockets.toList(growable: false)) {
      s.destroy();
    }
    _clientSockets.clear();
    _upstreamSockets.clear();
    await _activeCountController.close();
  }

  Future<void> _handleClient(Socket client) async {
    _clientSockets.add(client);
    unawaited(client.done.then<void>((_) {}, onError: (Object _) {}));
    final iter = StreamIterator<Uint8List>(client);
    final buf = BytesBuilder(copy: false);

    Future<Uint8List?> readExact(int count) async {
      while (buf.length < count) {
        if (!await iter.moveNext()) return null;
        buf.add(iter.current);
      }
      final all = buf.takeBytes();
      if (all.length > count) {
        buf.add(Uint8List.sublistView(all, count));
      }
      return Uint8List.sublistView(all, 0, count);
    }

    Socket? upstream;
    var tunnelTracked = false;
    var tornDown = false;

    void teardown() {
      if (tornDown) return;
      tornDown = true;
      _clientSockets.remove(client);
      if (upstream != null) _upstreamSockets.remove(upstream);
      if (tunnelTracked) {
        tunnelTracked = false;
        _activeTunnels--;
        if (!_activeCountController.isClosed) {
          _activeCountController.add(_activeTunnels);
        }
      }
      unawaited(iter.cancel().then<void>((_) {}, onError: (Object _) {}));
      try {
        client.destroy();
      } catch (_) {}
      try {
        upstream?.destroy();
      } catch (_) {}
    }

    try {
      // Step 1: method selection (VER, NMETHODS, METHODS...).
      final mHead = await readExact(2);
      if (mHead == null || mHead[0] != 0x05) {
        teardown();
        return;
      }
      if (await readExact(mHead[1]) == null) {
        teardown();
        return;
      }
      client.add(const [0x05, 0x00]);
      await client.flush();

      // Step 2: CONNECT request (VER, CMD, RSV, ATYP, ADDR, PORT).
      final reqHead = await readExact(4);
      if (reqHead == null || reqHead[0] != 0x05 || reqHead[1] != 0x01) {
        teardown();
        return;
      }
      final atyp = reqHead[3];
      if (atyp == 0x03) {
        final lenByte = await readExact(1);
        if (lenByte == null) {
          teardown();
          return;
        }
        if (await readExact(lenByte[0]) == null) {
          teardown();
          return;
        }
      } else if (atyp == 0x01) {
        if (await readExact(4) == null) {
          teardown();
          return;
        }
      } else if (atyp == 0x04) {
        if (await readExact(16) == null) {
          teardown();
          return;
        }
      } else {
        teardown();
        return;
      }
      final portBytes = await readExact(2);
      if (portBytes == null) {
        teardown();
        return;
      }
      final targetPort = (portBytes[0] << 8) | portBytes[1];

      upstream = await Socket.connect(InternetAddress.loopbackIPv4, targetPort);
      _upstreamSockets.add(upstream);
      unawaited(upstream.done.then<void>((_) {}, onError: (Object _) {}));

      _connectCount++;
      _activeTunnels++;
      tunnelTracked = true;
      if (!_activeCountController.isClosed) {
        _activeCountController.add(_activeTunnels);
      }

      // Reply: VER=5, REP=0 (succeeded), RSV=0, ATYP=1 (IPv4), 127.0.0.1:0.
      client.add(const [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0]);
      await client.flush();

      if (buf.isNotEmpty) {
        upstream.add(buf.takeBytes());
      }

      final activeUpstream = upstream;
      activeUpstream.listen(
        (Uint8List chunk) {
          if (tornDown) return;
          try {
            client.add(chunk);
          } catch (_) {
            teardown();
          }
        },
        onError: (Object _) => teardown(),
        onDone: teardown,
        cancelOnError: true,
      );

      while (await iter.moveNext()) {
        if (tornDown) break;
        activeUpstream.add(iter.current);
      }
    } catch (_) {
      // Closed or reset by either peer.
    } finally {
      teardown();
    }
  }
}

class _CapturedRequest {
  const _CapturedRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.body,
  });

  final String method;
  final String path;
  final Map<String, String> headers;
  final Uint8List body;
}

class _RawHttpResponse {
  const _RawHttpResponse._({
    required this.bytes,
    required this.closeAfter,
    required this.closeImmediately,
    required this.customWrite,
  });

  factory _RawHttpResponse.text(String raw, {bool closeAfter = false}) {
    return _RawHttpResponse._(
      bytes: utf8.encode(raw),
      closeAfter: closeAfter,
      closeImmediately: false,
      customWrite: null,
    );
  }

  const _RawHttpResponse.stream(
    this.customWrite, {
    this.closeAfter = false,
  }) : bytes = null,
       closeImmediately = false;

  const _RawHttpResponse.closeImmediately()
    : bytes = null,
      closeAfter = true,
      closeImmediately = true,
      customWrite = null;

  final Uint8List? bytes;
  final bool closeAfter;
  final bool closeImmediately;
  final Future<void> Function(Socket socket)? customWrite;
}

typedef _RawHttpHandler = Future<_RawHttpResponse> Function(_CapturedRequest);

/// Minimal raw HTTP/1.1 test server that speaks persistent connections on a
/// single TCP socket and lets tests inspect exact connection counts or drop
/// idle sockets on demand.
class _RawHttpServer {
  _RawHttpServer._(this._server, this._handler) {
    _server.listen(_handleConnection);
  }

  static Future<_RawHttpServer> start(_RawHttpHandler handler) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _RawHttpServer._(server, handler);
  }

  final ServerSocket _server;
  final _RawHttpHandler _handler;
  final Set<Socket> _sockets = {};
  int _connectionCount = 0;

  int get port => _server.port;
  int get connectionCount => _connectionCount;

  Future<void> closeAllConnections() async {
    for (final s in _sockets.toList(growable: false)) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    await closeAllConnections();
    await _server.close();
  }

  Future<void> _handleConnection(Socket socket) async {
    _connectionCount++;
    _sockets.add(socket);
    unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
    final iter = StreamIterator<Uint8List>(socket);
    final buf = BytesBuilder(copy: false);

    Future<Uint8List?> readHeaders() async {
      while (true) {
        final snap = buf.toBytes();
        final idx = _findDoubleCrlf(snap);
        if (idx >= 0) {
          buf.clear();
          if (snap.length > idx + 4) {
            buf.add(Uint8List.sublistView(snap, idx + 4));
          }
          return Uint8List.sublistView(snap, 0, idx);
        }
        if (!await iter.moveNext()) return null;
        buf.add(iter.current);
      }
    }

    Future<Uint8List?> readBody(int length) async {
      while (buf.length < length) {
        if (!await iter.moveNext()) return null;
        buf.add(iter.current);
      }
      final all = buf.takeBytes();
      if (all.length > length) {
        buf.add(Uint8List.sublistView(all, length));
      }
      return Uint8List.sublistView(all, 0, length);
    }

    try {
      while (true) {
        final headerBytes = await readHeaders();
        if (headerBytes == null) break;
        final lines = utf8
            .decode(headerBytes)
            .split('\r\n')
            .where((l) => l.isNotEmpty)
            .toList();
        if (lines.isEmpty) break;
        final parts = lines.removeAt(0).split(' ');
        final method = parts[0];
        final path = parts.length > 1 ? parts[1] : '/';

        final headers = <String, String>{};
        for (final line in lines) {
          final colon = line.indexOf(':');
          if (colon <= 0) continue;
          headers[line.substring(0, colon).trim().toLowerCase()] = line
              .substring(colon + 1)
              .trim();
        }

        final contentLength = int.tryParse(headers['content-length'] ?? '') ?? 0;
        final body = contentLength > 0
            ? (await readBody(contentLength) ?? Uint8List(0))
            : Uint8List(0);

        final resp = await _handler(
          _CapturedRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
          ),
        );
        if (resp.closeImmediately) {
          break;
        }
        final customWrite = resp.customWrite;
        if (customWrite != null) {
          await customWrite(socket);
        } else {
          final bytes = resp.bytes;
          if (bytes != null && bytes.isNotEmpty) {
            socket.add(bytes);
            await socket.flush();
          }
        }
        if (resp.closeAfter) {
          break;
        }
      }
    } catch (_) {
      // Client disconnected or test forced socket close.
    } finally {
      _sockets.remove(socket);
      unawaited(iter.cancel().then<void>((_) {}, onError: (Object _) {}));
      try {
        socket.destroy();
      } catch (_) {}
    }
  }
}

int _findDoubleCrlf(Uint8List bytes) {
  for (var i = 0; i + 3 < bytes.length; i++) {
    if (bytes[i] == 0x0d &&
        bytes[i + 1] == 0x0a &&
        bytes[i + 2] == 0x0d &&
        bytes[i + 3] == 0x0a) {
      return i;
    }
  }
  return -1;
}
