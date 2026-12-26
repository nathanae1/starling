import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:web_socket_channel/io.dart';

import '../tor/socks5_socket.dart';

/// RFC 6455 §1.3 WebSocket handshake GUID.
const _wsGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/// Upper bound on HTTP/1.1 upgrade response headers to guard against a
/// misbehaving peer stalling memory without sending `\r\n\r\n`.
const _maxUpgradeHeaderBytes = 16 * 1024;

/// Standard RFC 6455 client-handshake headers that [connectTorWebSocket]
/// owns and must not be duplicated by caller-supplied [headers].
const _reservedUpgradeHeaders = <String>{
  'host',
  'upgrade',
  'connection',
  'sec-websocket-key',
  'sec-websocket-version',
};

/// Opens a client WebSocket connection to [uri] through a local SOCKS5
/// proxy at [socksHost]:[socksPort] (Arti's in-process SOCKS5 listener).
///
/// The TCP tunnel is opened via [openSocks5] using `ATYP=0x03` domain-name
/// addressing so `.onion` targets are resolved by Tor rather than the OS
/// DNS resolver. Because [openSocks5] has already listened to the underlying
/// [Socket] during the SOCKS5 handshake, this helper performs the RFC 6455
/// HTTP/1.1 upgrade directly over [SocksTunnel.socket] / [SocksTunnel.stream]
/// and adapts the post-upgrade byte stream (including any bytes pipelined
/// immediately after the HTTP 101 `\r\n\r\n` terminator) into a [Socket]
/// passed to [WebSocket.fromUpgradedSocket].
///
/// Throws [TorWebSocketException] if the server rejects the upgrade or
/// returns an invalid RFC 6455 handshake response, [SocksException] on
/// SOCKS5 errors, or [TimeoutException] on timeout. The underlying tunnel
/// is always closed on failure.
Future<IOWebSocketChannel> connectTorWebSocket({
  required Uri uri,
  required String socksHost,
  required int socksPort,
  Map<String, String> headers = const <String, String>{},
  Duration timeout = const Duration(seconds: 30),
}) async {
  if (uri.scheme != 'ws') {
    throw TorWebSocketException(
      'unsupported WebSocket scheme over Tor SOCKS5: ${uri.scheme}',
    );
  }
  if (uri.host.isEmpty) {
    throw const TorWebSocketException('WebSocket URI is missing host');
  }

  final targetPort = uri.hasPort ? uri.port : 80;
  final tunnel = await openSocks5(
    proxyHost: socksHost,
    proxyPort: socksPort,
    targetHost: uri.host,
    targetPort: targetPort,
    timeout: timeout,
  );

  final headerBuf = BytesBuilder(copy: false);
  final leftoverBuf = BytesBuilder(copy: false);
  final headersComplete = Completer<Uint8List>();
  // Prevent an uncaught async error if the peer closes the socket while the
  // request flush is still in flight; awaiting headersComplete.future still
  // surfaces the error normally.
  headersComplete.future.ignore();

  var upgraded = false;
  var sourceDone = false;
  Object? sourceError;
  StackTrace? sourceStackTrace;
  StreamController<Uint8List>? inbound;

  late StreamSubscription<Uint8List> sub;
  sub = tunnel.stream.listen(
    (chunk) {
      if (upgraded) {
        final ctrl = inbound;
        if (ctrl != null) {
          if (!ctrl.isClosed) ctrl.add(chunk);
        } else {
          leftoverBuf.add(chunk);
        }
        return;
      }

      headerBuf.add(chunk);
      final snap = headerBuf.toBytes();
      final idx = _findDoubleCrlf(snap);
      if (idx < 0) {
        if (snap.length > _maxUpgradeHeaderBytes) {
          if (!headersComplete.isCompleted) {
            headersComplete.completeError(
              const TorWebSocketException(
                'HTTP upgrade response headers exceeded limit',
              ),
            );
          }
          sub.pause();
        }
        return;
      }

      upgraded = true;
      sub.pause();
      final headerBytes = Uint8List.sublistView(snap, 0, idx);
      if (snap.length > idx + 4) {
        leftoverBuf.add(Uint8List.sublistView(snap, idx + 4));
      }
      headerBuf.clear();
      if (!headersComplete.isCompleted) {
        headersComplete.complete(headerBytes);
      }
    },
    onError: (Object error, StackTrace st) {
      if (!headersComplete.isCompleted) {
        headersComplete.completeError(error, st);
        return;
      }
      final ctrl = inbound;
      if (ctrl != null) {
        if (!ctrl.isClosed) ctrl.addError(error, st);
      } else {
        sourceError = error;
        sourceStackTrace = st;
      }
    },
    onDone: () {
      if (!headersComplete.isCompleted) {
        headersComplete.completeError(
          const TorWebSocketException(
            'connection closed before HTTP upgrade response completed',
          ),
        );
        return;
      }
      final ctrl = inbound;
      if (ctrl != null) {
        if (!ctrl.isClosed) unawaited(ctrl.close());
      } else {
        sourceDone = true;
      }
    },
    cancelOnError: false,
  );

  try {
    final wsKey = _generateWebSocketKey();
    final requestBytes = _buildUpgradeRequest(
      uri: uri,
      targetPort: targetPort,
      wsKey: wsKey,
      headers: headers,
    );

    Future<Uint8List> sendAndReadHeaders() async {
      tunnel.socket.add(requestBytes);
      await tunnel.socket.flush();
      return headersComplete.future;
    }

    final headerBytes = await sendAndReadHeaders().timeout(timeout);
    _validateUpgradeResponse(headerBytes, wsKey: wsKey);

    final ctrl = StreamController<Uint8List>();
    inbound = ctrl;
    ctrl.onListen = () {
      if (leftoverBuf.isNotEmpty) {
        ctrl.add(leftoverBuf.takeBytes());
      }
      final err = sourceError;
      if (err != null) {
        sourceError = null;
        ctrl.addError(err, sourceStackTrace);
        sourceStackTrace = null;
      }
      if (sourceDone) {
        if (!ctrl.isClosed) unawaited(ctrl.close());
      } else if (!ctrl.isPaused) {
        sub.resume();
      }
    };
    ctrl.onPause = () => sub.pause();
    ctrl.onResume = () => sub.resume();
    ctrl.onCancel = () => sub.cancel();

    final adapted = _TunnelSocket(tunnel.socket, ctrl.stream);
    final ws = WebSocket.fromUpgradedSocket(
      adapted,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
    return IOWebSocketChannel(ws);
  } catch (_) {
    try {
      await sub.cancel();
    } catch (_) {}
    final ctrl = inbound;
    if (ctrl != null && !ctrl.isClosed) {
      // Never await close() on an un-listened single-subscription controller:
      // its Future only completes once a listener drains the stream.
      unawaited(ctrl.close());
    }
    await _closeTunnel(tunnel);
    rethrow;
  }
}

/// Computes the RFC 6455 §1.3 `Sec-WebSocket-Accept` value for [wsKey]:
/// `base64(SHA-1(wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))`.
String computeWebSocketAccept(String wsKey) {
  final digest = _sha1(utf8.encode('$wsKey$_wsGuid'));
  return base64.encode(digest);
}

String _generateWebSocketKey() {
  final random = Random.secure();
  final keyBytes = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    keyBytes[i] = random.nextInt(256);
  }
  return base64.encode(keyBytes);
}

Uint8List _buildUpgradeRequest({
  required Uri uri,
  required int targetPort,
  required String wsKey,
  required Map<String, String> headers,
}) {
  final path = uri.path.isEmpty ? '/' : uri.path;
  final pathAndQuery = uri.hasQuery ? '$path?${uri.query}' : path;
  final hostHeader = targetPort == 80 ? uri.host : '${uri.host}:$targetPort';

  final buf = StringBuffer()
    ..write('GET $pathAndQuery HTTP/1.1\r\n')
    ..write('Host: $hostHeader\r\n')
    ..write('Upgrade: websocket\r\n')
    ..write('Connection: Upgrade\r\n')
    ..write('Sec-WebSocket-Key: $wsKey\r\n')
    ..write('Sec-WebSocket-Version: 13\r\n');

  headers.forEach((name, value) {
    if (_reservedUpgradeHeaders.contains(name.toLowerCase())) return;
    buf.write('$name: $value\r\n');
  });
  buf.write('\r\n');

  return Uint8List.fromList(utf8.encode(buf.toString()));
}

void _validateUpgradeResponse(
  Uint8List headerBytes, {
  required String wsKey,
}) {
  final headerText = utf8.decode(headerBytes, allowMalformed: true);
  final lines = headerText.split('\r\n')..removeWhere((l) => l.isEmpty);
  if (lines.isEmpty) {
    throw const TorWebSocketException('empty HTTP upgrade response');
  }

  final statusLine = lines.removeAt(0);
  final statusParts = statusLine.split(' ');
  if (statusParts.length < 2 || !statusParts[0].startsWith('HTTP/')) {
    throw TorWebSocketException('malformed HTTP status line: $statusLine');
  }
  final statusCode = int.tryParse(statusParts[1]);
  if (statusCode == null) {
    throw TorWebSocketException('non-numeric HTTP status: $statusLine');
  }
  if (statusCode != 101) {
    throw TorWebSocketException(
      'WebSocket upgrade rejected with HTTP $statusCode ($statusLine)',
    );
  }

  final responseHeaders = <String, String>{};
  for (final line in lines) {
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    final name = line.substring(0, colon).trim().toLowerCase();
    final value = line.substring(colon + 1).trim();
    if (responseHeaders.containsKey(name)) {
      responseHeaders[name] = '${responseHeaders[name]}, $value';
    } else {
      responseHeaders[name] = value;
    }
  }

  final upgrade = responseHeaders['upgrade'] ?? '';
  final hasWebSocketUpgrade = upgrade
      .toLowerCase()
      .split(',')
      .any((t) => t.trim() == 'websocket');
  if (!hasWebSocketUpgrade) {
    throw TorWebSocketException(
      'missing or invalid Upgrade header: "$upgrade"',
    );
  }

  final connection = responseHeaders['connection'] ?? '';
  final hasConnectionUpgrade = connection
      .toLowerCase()
      .split(',')
      .any((t) => t.trim() == 'upgrade');
  if (!hasConnectionUpgrade) {
    throw TorWebSocketException(
      'missing or invalid Connection header: "$connection"',
    );
  }

  final accept = responseHeaders['sec-websocket-accept'];
  final expectedAccept = computeWebSocketAccept(wsKey);
  if (accept != expectedAccept) {
    throw TorWebSocketException(
      'invalid Sec-WebSocket-Accept header: '
      'expected "$expectedAccept", got "${accept ?? '<missing>'}"',
    );
  }
}

Future<void> _closeTunnel(SocksTunnel tunnel) async {
  try {
    await tunnel.close();
  } catch (_) {
    tunnel.socket.destroy();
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

/// Pure-Dart FIPS 180-4 SHA-1 used solely for RFC 6455 `Sec-WebSocket-Accept`
/// verification (no extra pub dependency required).
Uint8List _sha1(List<int> input) {
  final msgLen = input.length;
  final bitLen = msgLen * 8;
  final paddedLen = ((msgLen + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(paddedLen);
  padded.setRange(0, msgLen, input);
  padded[msgLen] = 0x80;

  final view = ByteData.sublistView(padded);
  view.setUint32(paddedLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff);
  view.setUint32(paddedLen - 4, bitLen & 0xffffffff);

  var h0 = 0x67452301;
  var h1 = 0xEFCDAB89;
  var h2 = 0x98BADCFE;
  var h3 = 0x10325476;
  var h4 = 0xC3D2E1F0;

  final w = Uint32List(80);

  for (var offset = 0; offset < paddedLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4);
    }
    for (var i = 16; i < 80; i++) {
      final v = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16];
      w[i] = _rotl32(v, 1);
    }

    var a = h0;
    var b = h1;
    var c = h2;
    var d = h3;
    var e = h4;

    for (var i = 0; i < 80; i++) {
      final int f;
      final int k;
      if (i < 20) {
        f = (b & c) | ((~b & 0xffffffff) & d);
        k = 0x5A827999;
      } else if (i < 40) {
        f = b ^ c ^ d;
        k = 0x6ED9EBA1;
      } else if (i < 60) {
        f = (b & c) | (b & d) | (c & d);
        k = 0x8F1BBCDC;
      } else {
        f = b ^ c ^ d;
        k = 0xCA62C1D6;
      }
      final temp = (_rotl32(a, 5) + f + e + k + w[i]) & 0xffffffff;
      e = d;
      d = c;
      c = _rotl32(b, 30);
      b = a;
      a = temp;
    }

    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
  }

  final out = Uint8List(20);
  final outView = ByteData.sublistView(out);
  outView.setUint32(0, h0);
  outView.setUint32(4, h1);
  outView.setUint32(8, h2);
  outView.setUint32(12, h3);
  outView.setUint32(16, h4);
  return out;
}

int _rotl32(int value, int shift) =>
    ((value << shift) & 0xffffffff) | ((value & 0xffffffff) >>> (32 - shift));

/// Adapts a [SocksTunnel]'s already-listened [Socket] (for writes, socket
/// options, and teardown) paired with a fresh post-upgrade [Stream<Uint8List>]
/// into a [Socket] acceptable to [WebSocket.fromUpgradedSocket].
class _TunnelSocket extends StreamView<Uint8List> implements Socket {
  _TunnelSocket(this._socket, super.stream);

  final Socket _socket;

  @override
  Encoding get encoding => _socket.encoding;

  @override
  set encoding(Encoding value) => _socket.encoding = value;

  @override
  void add(List<int> data) => _socket.add(data);

  @override
  void write(Object? object) => _socket.write(object);

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _socket.writeAll(objects, separator);

  @override
  void writeln([Object? object = '']) => _socket.writeln(object);

  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _socket.addError(error, stackTrace);

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _socket.addStream(stream);

  @override
  Future<dynamic> flush() => _socket.flush();

  @override
  Future<dynamic> close() => _socket.close();

  @override
  Future<dynamic> get done => _socket.done;

  @override
  void destroy() => _socket.destroy();

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _socket.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _socket.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);

  @override
  int get port => _socket.port;

  @override
  int get remotePort => _socket.remotePort;

  @override
  InternetAddress get address => _socket.address;

  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
}

class TorWebSocketException implements Exception {
  const TorWebSocketException(this.message);
  final String message;

  @override
  String toString() => 'TorWebSocketException: $message';
}
