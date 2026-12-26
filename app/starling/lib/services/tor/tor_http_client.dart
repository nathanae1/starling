import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'socks5_socket.dart';

typedef _HostKey = (String host, int port);

/// Routes [http.BaseClient] requests through Arti's in-process SOCKS5
/// proxy, pooling HTTP/1.1 keep-alive tunnels per `(host, port)` so
/// sequential requests to the same `.onion` peer avoid paying per-request
/// SOCKS5 + Tor stream setup latency.
///
/// We bypass `dart:io`'s [HttpClient] entirely. `HttpClient.connectionFactory`
/// can hand a pre-connected [Socket] to `HttpClient`, but only one that
/// hasn't been listened to yet — and we have to listen to drive the SOCKS
/// handshake. Doing the HTTP/1.1 framing ourselves over a tunnel sidesteps
/// the issue and is small (we only talk to our own Starling servers and
/// relays, so we don't need to handle every HTTP edge case).
class TorHttpClient extends http.BaseClient {
  TorHttpClient({
    required this.socksHost,
    required this.socksPort,
    this.timeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 60),
    this.maxIdlePerHost = 4,
    this.maxTotalIdle = 16,
  }) : assert(maxIdlePerHost >= 0, 'maxIdlePerHost must be non-negative'),
       assert(maxTotalIdle >= 0, 'maxTotalIdle must be non-negative');

  final String socksHost;
  final int socksPort;
  final Duration timeout;
  final Duration idleTimeout;
  final int maxIdlePerHost;
  final int maxTotalIdle;

  final Map<_HostKey, List<_PooledConnection>> _idleByHost = {};

  // Dart's default Set is a LinkedHashSet preserving insertion order, so
  // `.first` is always the globally oldest idle connection.
  final Set<_PooledConnection> _idleGlobal = {};

  bool _closed = false;

  /// Number of idle SOCKS5 tunnels currently held in the pool.
  int get idleConnectionCount => _idleGlobal.length;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw http.ClientException('TorHttpClient is closed', request.url);
    }

    final uri = request.url;
    final targetHost = uri.host;
    final targetPort = uri.hasPort ? uri.port : 80;
    final key = (targetHost.toLowerCase(), targetPort);

    // Buffer the request body once up front so we can safely retry once on a
    // fresh SOCKS5 tunnel if a pooled connection turns out to be stale/EOF.
    final body = await request.finalize().toBytes();
    if (_closed) {
      throw http.ClientException('TorHttpClient is closed', request.url);
    }

    final callerRequestedClose =
        !request.persistentConnection || _hasConnectionClose(request.headers);
    final allowReuse =
        !callerRequestedClose &&
        maxIdlePerHost > 0 &&
        maxTotalIdle > 0 &&
        idleTimeout > Duration.zero;

    final requestHeadBytes = _encodeRequestHead(
      request: request,
      uri: uri,
      bodyLength: body.length,
      keepAlive: allowReuse,
    );

    // Try a pooled idle connection first. If writing or reading response
    // headers fails because the remote closed the idle socket, discard it
    // and retry once on a fresh tunnel.
    final pooled = _takeIdle(key);
    if (pooled != null) {
      try {
        return await _executeOnConnection(
          conn: pooled,
          request: request,
          requestHeadBytes: requestHeadBytes,
          body: body,
          allowReuse: allowReuse,
        );
      } catch (e) {
        _discardConnection(pooled);
        if (_closed || !_isRetryablePooledError(e)) {
          rethrow;
        }
      }
    }

    if (_closed) {
      throw http.ClientException('TorHttpClient is closed', request.url);
    }

    final fresh = await _openConnection(
      key: key,
      targetHost: targetHost,
      targetPort: targetPort,
    );
    if (_closed) {
      _discardConnection(fresh);
      throw http.ClientException('TorHttpClient is closed', request.url);
    }

    try {
      return await _executeOnConnection(
        conn: fresh,
        request: request,
        requestHeadBytes: requestHeadBytes,
        body: body,
        allowReuse: allowReuse,
      );
    } catch (_) {
      _discardConnection(fresh);
      rethrow;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    final toClose = _idleGlobal.toList(growable: false);
    _idleGlobal.clear();
    _idleByHost.clear();
    for (final conn in toClose) {
      _discardConnection(conn);
    }
  }

  Future<_PooledConnection> _openConnection({
    required _HostKey key,
    required String targetHost,
    required int targetPort,
  }) async {
    final tunnel = await openSocks5(
      proxyHost: socksHost,
      proxyPort: socksPort,
      targetHost: targetHost,
      targetPort: targetPort,
      timeout: timeout,
    );
    return _PooledConnection(key: key, tunnel: tunnel);
  }

  Future<http.StreamedResponse> _executeOnConnection({
    required _PooledConnection conn,
    required http.BaseRequest request,
    required Uint8List requestHeadBytes,
    required Uint8List body,
    required bool allowReuse,
  }) {
    return _writeAndReadResponse(
      conn: conn,
      request: request,
      requestHeadBytes: requestHeadBytes,
      body: body,
      allowReuse: allowReuse,
    ).timeout(timeout);
  }

  Future<http.StreamedResponse> _writeAndReadResponse({
    required _PooledConnection conn,
    required http.BaseRequest request,
    required Uint8List requestHeadBytes,
    required Uint8List body,
    required bool allowReuse,
  }) async {
    conn.tunnel.socket.add(requestHeadBytes);
    if (body.isNotEmpty) {
      conn.tunnel.socket.add(body);
    }
    await conn.tunnel.socket.flush();

    return _readResponse(conn, request, allowReuse: allowReuse);
  }

  Uint8List _encodeRequestHead({
    required http.BaseRequest request,
    required Uri uri,
    required int bodyLength,
    required bool keepAlive,
  }) {
    final headers = <String, String>{};
    final includeContentLength =
        bodyLength > 0 || _methodHasBody(request.method);

    // Strip case-insensitive duplicates of transport-owned headers so we
    // never emit conflicting Host / Connection / Accept-Encoding /
    // Content-Length lines on the wire.
    request.headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'host' ||
          lower == 'connection' ||
          lower == 'accept-encoding' ||
          (includeContentLength && lower == 'content-length')) {
        return;
      }
      headers[k] = v;
    });
    headers['host'] = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    headers['connection'] = keepAlive ? 'keep-alive' : 'close';
    headers['accept-encoding'] = 'identity';
    if (includeContentLength) {
      headers['content-length'] = bodyLength.toString();
    }

    final pathAndQuery = uri.hasQuery
        ? '${uri.path.isEmpty ? '/' : uri.path}?${uri.query}'
        : (uri.path.isEmpty ? '/' : uri.path);

    final reqHead = StringBuffer()
      ..write('${request.method} $pathAndQuery HTTP/1.1\r\n');
    headers.forEach((k, v) {
      reqHead.write('$k: $v\r\n');
    });
    reqHead.write('\r\n');
    return utf8.encode(reqHead.toString());
  }

  bool _methodHasBody(String method) {
    final upper = method.toUpperCase();
    return upper == 'POST' || upper == 'PUT' || upper == 'PATCH';
  }

  bool _hasConnectionClose(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() != 'connection') continue;
      final tokens = entry.value
          .split(',')
          .map((t) => t.trim().toLowerCase());
      if (tokens.contains('close')) return true;
    }
    return false;
  }

  bool _isRetryablePooledError(Object error) {
    if (error is SocketException ||
        error is IOException ||
        error is StateError) {
      return true;
    }
    if (error is _TorHttpException && error.isEof) {
      return true;
    }
    return false;
  }

  Future<http.StreamedResponse> _readResponse(
    _PooledConnection conn,
    http.BaseRequest request, {
    required bool allowReuse,
  }) async {
    final reader = conn.reader;
    final headerBytes = await reader.readUntilDoubleCrlf();
    final headerText = utf8.decode(headerBytes, allowMalformed: true);
    final lines = headerText.split('\r\n')..removeWhere((l) => l.isEmpty);
    if (lines.isEmpty) {
      throw const _TorHttpException('empty HTTP response', isEof: true);
    }
    final statusLine = lines.removeAt(0);
    final statusParts = statusLine.split(' ');
    if (statusParts.length < 2 || !statusParts[0].startsWith('HTTP/')) {
      throw _TorHttpException('bad status line: $statusLine');
    }
    final httpVersion = statusParts[0].toUpperCase();
    final statusCode = int.tryParse(statusParts[1]);
    if (statusCode == null) {
      throw _TorHttpException('non-numeric status: $statusLine');
    }
    final reasonPhrase = statusParts.length > 2
        ? statusParts.sublist(2).join(' ')
        : null;

    final headers = <String, String>{};
    for (final line in lines) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      if (headers.containsKey(name)) {
        headers[name] = '${headers[name]}, $value';
      } else {
        headers[name] = value;
      }
    }

    final connectionTokens = (headers['connection'] ?? '')
        .split(',')
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toSet();
    final serverWantsClose = connectionTokens.contains('close');
    final serverWantsKeepAlive = connectionTokens.contains('keep-alive');

    final bool versionAllowsKeepAlive;
    if (httpVersion == 'HTTP/1.1') {
      versionAllowsKeepAlive = !serverWantsClose;
    } else if (httpVersion == 'HTTP/1.0') {
      versionAllowsKeepAlive = serverWantsKeepAlive && !serverWantsClose;
    } else {
      versionAllowsKeepAlive = false;
    }

    final transferEncoding = headers['transfer-encoding']?.toLowerCase();
    final hasTransferEncoding =
        transferEncoding != null && transferEncoding.trim().isNotEmpty;
    final transferCodings = hasTransferEncoding
        ? transferEncoding
              .split(',')
              .map((t) => t.trim())
              .where((t) => t.isNotEmpty)
              .toList()
        : const <String>[];
    final isChunked =
        transferCodings.isNotEmpty && transferCodings.last == 'chunked';

    final parsedContentLength = int.tryParse(
      (headers['content-length'] ?? '').trim(),
    );
    final int? contentLength =
        !hasTransferEncoding &&
            parsedContentLength != null &&
            parsedContentLength >= 0
        ? parsedContentLength
        : null;

    final isNoBodyResponse =
        request.method.toUpperCase() == 'HEAD' ||
        statusCode == 204 ||
        statusCode == 304 ||
        (statusCode >= 100 && statusCode < 200);

    final hasDeterministicEnd =
        (isNoBodyResponse && statusCode != 101) ||
        isChunked ||
        contentLength != null;

    final canKeepAlive =
        !_closed &&
        allowReuse &&
        versionAllowsKeepAlive &&
        hasDeterministicEnd;

    // Responses with no body bytes on the wire (HEAD, 204, 304, 1xx,
    // Content-Length: 0) are already framed and done; settle the tunnel
    // immediately so callers that inspect status without draining the empty
    // stream do not leak the connection.
    if (isNoBodyResponse || (!isChunked && contentLength == 0)) {
      if (canKeepAlive) {
        _releaseToPool(conn);
      } else {
        _discardConnection(conn);
      }
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        statusCode,
        contentLength: contentLength,
        request: request,
        headers: headers,
        isRedirect: false,
        persistentConnection: canKeepAlive,
        reasonPhrase: reasonPhrase,
      );
    }

    final Stream<List<int>> rawBodyStream;
    if (isChunked) {
      rawBodyStream = reader.readChunked();
    } else if (contentLength != null) {
      rawBodyStream = reader.readExact(contentLength);
    } else {
      rawBodyStream = reader.readToEnd();
    }

    final managedStream = _wrapBodyStream(
      rawBodyStream,
      conn,
      canKeepAlive: canKeepAlive,
    );

    return http.StreamedResponse(
      managedStream,
      statusCode,
      contentLength: contentLength,
      request: request,
      headers: headers,
      isRedirect: false,
      persistentConnection: canKeepAlive,
      reasonPhrase: reasonPhrase,
    );
  }

  Stream<List<int>> _wrapBodyStream(
    Stream<List<int>> source,
    _PooledConnection conn, {
    required bool canKeepAlive,
  }) {
    var settled = false;
    var hadError = false;
    StreamSubscription<List<int>>? sub;

    void finish({required bool cleanComplete}) {
      if (settled) return;
      settled = true;
      if (cleanComplete && !hadError && canKeepAlive) {
        _releaseToPool(conn);
      } else {
        _discardConnection(conn);
      }
    }

    late final StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        sub = source.listen(
          controller.add,
          onError: (Object error, StackTrace st) {
            hadError = true;
            finish(cleanComplete: false);
            controller.addError(error, st);
            unawaited(controller.close());
          },
          onDone: () {
            // Settle before closing the controller so the tunnel is already
            // back in the idle pool by the time `await stream.toBytes()`
            // resumes for the caller's next sequential request.
            finish(cleanComplete: !hadError);
            unawaited(controller.close());
          },
          cancelOnError: true,
        );
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () async {
        // Early cancellation leaves unread bytes on the wire; always close
        // the tunnel rather than returning a desynchronized stream to the pool.
        finish(cleanComplete: false);
        try {
          await sub?.cancel();
        } catch (_) {}
      },
    );
    return controller.stream;
  }

  _PooledConnection? _takeIdle(_HostKey key) {
    final list = _idleByHost[key];
    if (list == null) return null;
    // LIFO: prefer the most recently used tunnel, which is least likely to
    // have been closed by the remote peer or Tor circuit.
    while (list.isNotEmpty) {
      final conn = list.removeLast();
      _idleGlobal.remove(conn);
      conn.cancelIdleTimer();
      if (!conn.isClosed) {
        if (list.isEmpty) _idleByHost.remove(key);
        return conn;
      }
    }
    _idleByHost.remove(key);
    return null;
  }

  void _releaseToPool(_PooledConnection conn) {
    if (_closed ||
        conn.isClosed ||
        conn.reader.hasBufferedData ||
        maxIdlePerHost <= 0 ||
        maxTotalIdle <= 0 ||
        idleTimeout <= Duration.zero) {
      _discardConnection(conn);
      return;
    }

    // Enforce per-host cap by evicting the oldest idle tunnel for this host.
    final existingForHost = _idleByHost[conn.key];
    if (existingForHost != null) {
      while (existingForHost.length >= maxIdlePerHost) {
        final evicted = existingForHost.removeAt(0);
        _idleGlobal.remove(evicted);
        _discardConnection(evicted);
      }
      if (existingForHost.isEmpty) {
        _idleByHost.remove(conn.key);
      }
    }

    // Enforce global cap by evicting the oldest idle tunnel across all hosts.
    while (_idleGlobal.length >= maxTotalIdle) {
      final evicted = _idleGlobal.first;
      _removeFromPool(evicted);
      _discardConnection(evicted);
    }

    _idleByHost.putIfAbsent(conn.key, () => <_PooledConnection>[]).add(conn);
    _idleGlobal.add(conn);
    conn.armIdleTimer(idleTimeout, () {
      if (_removeFromPool(conn)) {
        _discardConnection(conn);
      }
    });
  }

  bool _removeFromPool(_PooledConnection conn) {
    final removed = _idleGlobal.remove(conn);
    if (!removed) return false;
    final list = _idleByHost[conn.key];
    if (list != null) {
      list.remove(conn);
      if (list.isEmpty) _idleByHost.remove(conn.key);
    }
    conn.cancelIdleTimer();
    return true;
  }

  void _discardConnection(_PooledConnection conn) {
    unawaited(conn.close());
  }
}

/// Owns one [SocksTunnel] and its single persistent [_ResponseReader] so
/// sequential HTTP/1.1 requests reuse the same single-subscription
/// `StreamIterator` and any buffered bytes without re-listening.
class _PooledConnection {
  _PooledConnection({required this.key, required this.tunnel})
    : reader = _ResponseReader(tunnel.stream) {
    // Absorb async socket-done errors if the peer resets the connection while
    // it sits idle in the pool.
    unawaited(tunnel.socket.done.then<void>((_) {}, onError: (Object _) {}));
  }

  final _HostKey key;
  final SocksTunnel tunnel;
  final _ResponseReader reader;

  Timer? _idleTimer;
  bool _closed = false;

  bool get isClosed => _closed;

  void armIdleTimer(Duration duration, void Function() onTimeout) {
    _idleTimer?.cancel();
    _idleTimer = Timer(duration, onTimeout);
  }

  void cancelIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    cancelIdleTimer();
    try {
      await reader.cancel();
    } catch (_) {}
    try {
      tunnel.socket.destroy();
    } catch (_) {}
  }
}

/// Buffered reader over the SOCKS tunnel's inbound stream. Provides
/// "read until \r\n\r\n", "read N bytes", "read chunked", and "read to EOF"
/// helpers keyed off a single persistent [StreamIterator] subscription.
class _ResponseReader {
  _ResponseReader(Stream<Uint8List> source)
    : _source = StreamIterator<Uint8List>(source);

  final StreamIterator<Uint8List> _source;
  final BytesBuilder _buf = BytesBuilder(copy: false);
  bool _cancelled = false;

  bool get hasBufferedData => _buf.isNotEmpty;

  Future<void> cancel() async {
    if (_cancelled) return;
    _cancelled = true;
    await _source.cancel();
  }

  Future<bool> _pull() async {
    final has = await _source.moveNext();
    if (!has) return false;
    _buf.add(_source.current);
    return true;
  }

  Future<Uint8List> readUntilDoubleCrlf() async {
    while (true) {
      final snap = _buf.toBytes();
      final idx = _findDoubleCrlf(snap);
      if (idx >= 0) {
        _buf.clear();
        if (snap.length > idx + 4) {
          _buf.add(Uint8List.sublistView(snap, idx + 4));
        }
        return Uint8List.sublistView(snap, 0, idx);
      }
      final more = await _pull();
      if (!more) {
        throw const _TorHttpException(
          'connection closed before HTTP headers',
          isEof: true,
        );
      }
    }
  }

  Stream<List<int>> readExact(int n) async* {
    var remaining = n;
    if (_buf.isNotEmpty && remaining > 0) {
      final snap = _buf.takeBytes();
      if (snap.length <= remaining) {
        remaining -= snap.length;
        yield snap;
      } else {
        yield Uint8List.sublistView(snap, 0, remaining);
        _buf.add(Uint8List.sublistView(snap, remaining));
        remaining = 0;
      }
    }
    while (remaining > 0) {
      final has = await _source.moveNext();
      if (!has) {
        if (_cancelled) return;
        throw _TorHttpException(
          'connection closed with $remaining bytes still expected',
        );
      }
      final chunk = _source.current;
      if (chunk.isEmpty) continue;
      if (chunk.length <= remaining) {
        remaining -= chunk.length;
        yield chunk;
      } else {
        yield Uint8List.sublistView(chunk, 0, remaining);
        _buf.add(Uint8List.sublistView(chunk, remaining));
        remaining = 0;
      }
    }
  }

  Stream<List<int>> readToEnd() async* {
    if (_buf.isNotEmpty) {
      yield _buf.takeBytes();
    }
    while (await _source.moveNext()) {
      yield _source.current;
    }
  }

  Stream<List<int>> readChunked() async* {
    while (true) {
      final lineBytes = await _readLine();
      if (lineBytes == null) return;
      final line = utf8.decode(lineBytes, allowMalformed: true).trim();
      final semi = line.indexOf(';');
      final sizeStr = (semi >= 0 ? line.substring(0, semi) : line).trim();
      final size = int.tryParse(sizeStr, radix: 16);
      if (size == null || size < 0) {
        throw _TorHttpException('bad chunk size line: $line');
      }
      if (size == 0) {
        // Drain trailers until empty line.
        while (true) {
          final trailer = await _readLine();
          if (trailer == null) return;
          if (trailer.isEmpty) return;
        }
      }
      yield* readExact(size);
      if (_cancelled) return;
      final crlf = await _readLine();
      if (crlf == null) return;
      if (crlf.isNotEmpty) {
        throw const _TorHttpException('expected CRLF after chunk');
      }
    }
  }

  Future<Uint8List?> _readLine() async {
    while (true) {
      final snap = _buf.toBytes();
      final idx = _findCrlf(snap);
      if (idx >= 0) {
        _buf.clear();
        if (snap.length > idx + 2) {
          _buf.add(Uint8List.sublistView(snap, idx + 2));
        }
        return Uint8List.sublistView(snap, 0, idx);
      }
      final more = await _pull();
      if (!more) {
        if (_cancelled) return null;
        throw const _TorHttpException('connection closed before CRLF');
      }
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

int _findCrlf(Uint8List bytes) {
  for (var i = 0; i + 1 < bytes.length; i++) {
    if (bytes[i] == 0x0d && bytes[i + 1] == 0x0a) return i;
  }
  return -1;
}

class _TorHttpException implements Exception {
  const _TorHttpException(this.message, {this.isEof = false});
  final String message;
  final bool isEof;
  @override
  String toString() => 'TorHttpException: $message';
}
