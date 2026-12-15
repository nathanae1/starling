@Tags(['libp2p-bridge'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:starling/services/libp2p/libp2p_bridge.dart';

/// Plan 11a #18b — loopback integration test.
///
/// Spins up two `Libp2pBridge` instances bound to `127.0.0.1:0/udp/quic-v1`
/// in the same Dart test process. Alice dials Bob using Bob's locally
/// observed addrs (no DCUtR signaling needed on loopback) and exchanges
/// a ping over `/starling/sync/ping/1`. Validates the FFI surface, CBOR
/// event delivery via Dart Native Port, length-delimited stream framing,
/// and protocol multiplexing.
///
/// This test loads the native bridge via `DynamicLibrary.process()` (iOS)
/// or `DynamicLibrary.open('liblibp2p_bridge.so')` (Android). On
/// macOS/Linux host CI the bridge is not built as a host dylib (no entry
/// in `build.sh host` for a dylib output) — the test will throw at first
/// `Libp2pBindings.load()` and is skipped via `@Tags(['libp2p-bridge'])`.
///
/// Run with: `flutter test --tags libp2p-bridge test/sync/libp2p_loopback_test.dart`
void main() {
  final supportsHostLoad = Platform.isIOS || Platform.isAndroid;

  group(
    'libp2p loopback',
    skip: supportsHostLoad
        ? null
        : 'requires iOS or Android host with built bridge',
    () {
      late Libp2pBridge alice;
      late Libp2pBridge bob;

      setUp(() async {
        alice = Libp2pBridge();
        bob = Libp2pBridge();
        final tmp = await Directory.systemTemp.createTemp('libp2p-loopback-');
        // Fresh deterministic seeds — the bridge zeroizes its copy on
        // return, so reusing the local Uint8Lists between test runs is
        // fine (they're stack-scoped here).
        final aliceSeed = Uint8List(32)..fillRange(0, 32, 0x11);
        final bobSeed = Uint8List(32)..fillRange(0, 32, 0x22);
        await alice.init('${tmp.path}/alice', aliceSeed);
        await bob.init('${tmp.path}/bob', bobSeed);
        await alice.listen();
        await bob.listen();
        // Give the swarms a beat to surface NewListenAddr events into the
        // observed-addrs sets before alice tries to dial bob.
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });

      tearDown(() async {
        await alice.shutdown();
        await bob.shutdown();
      });

      test('alice → bob ping over /starling/sync/ping/1', () async {
        // Register the ping handler on bob.
        final pingDone = Completer<void>();
        bob.registerInboundHandler('/starling/sync/ping/1', (stream) {
          unawaited(() async {
            try {
              final req = await stream.read();
              expect(req, isNotNull);
              await stream.write(
                Uint8List.fromList(cbor.encode(const <String, dynamic>{})),
                finish: true,
              );
            } finally {
              await stream.close();
              if (!pingDone.isCompleted) pingDone.complete();
            }
          }());
        });

        // Dial bob over its local listen addrs.
        final bobAddrs = await bob.observedAddrs();
        expect(
          bobAddrs,
          isNotEmpty,
          reason: 'bob should publish at least one local listen addr',
        );

        await alice.dialDirect(
          bob.localPeerId,
          bobAddrs,
          timeout: const Duration(seconds: 5),
        );

        // Open the stream and round-trip the ping.
        final stream = await alice.openStream(
          bob.localPeerId,
          '/starling/sync/ping/1',
        );
        try {
          await stream.write(
            Uint8List.fromList(cbor.encode(const <String, dynamic>{})),
            finish: true,
          );
          final resp = await stream.read(timeout: const Duration(seconds: 5));
          final decoded = cbor.decode(resp);
          expect(decoded, isA<Map<dynamic, dynamic>>());
        } finally {
          await stream.close();
        }

        await pingDone.future.timeout(const Duration(seconds: 5));
      });
    },
  );
}
