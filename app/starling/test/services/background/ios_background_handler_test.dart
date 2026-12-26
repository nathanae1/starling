import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:starling/services/background/ios_background_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = IosBackgroundHandler.defaultChannel;

  late IosBackgroundHandler handler;
  late List<MethodCall> outgoingCalls;
  late Future<Object?> Function(MethodCall call) mockNativeHandler;

  Future<Object?> simulateNativeCall(String method, [Object? arguments]) {
    final completer = Completer<Object?>();
    final binary =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final encoded = const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, arguments),
    );
    binary.handlePlatformMessage(channel.name, encoded, (ByteData? reply) {
      if (reply == null) {
        completer.complete(null);
        return;
      }
      try {
        completer.complete(const StandardMethodCodec().decodeEnvelope(reply));
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  setUp(() {
    outgoingCalls = <MethodCall>[];
    mockNativeHandler = (call) async {
      outgoingCalls.add(call);
      if (call.method == 'beginContinuedTask') {
        return true;
      }
      return null;
    };

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) => mockNativeHandler(call));

    handler = IosBackgroundHandler.forTest(channel: channel, isIos: true);
  });

  tearDown(() {
    handler.reset();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('IosBackgroundHandler BGContinuedProcessingTask', () {
    test(
      'starts, reports progress, and completes a continued processing session',
      () async {
        var listenerCalls = 0;
        handler.addActiveTasksListener(() => listenerCalls++);

        final session = await handler.beginContinuedTask(
          kind: 'publish',
          title: 'Publishing post',
          subtitle: 'Preparing photo…',
          totalUnits: 3,
        );

        expect(session.isActiveOnPlatform, isTrue);
        expect(session.isFinished, isFalse);
        expect(session.isExpired, isFalse);
        expect(session.isCancelled, isFalse);
        expect(handler.hasActiveContinuedTasks, isTrue);
        expect(handler.activeContinuedTaskCount, equals(1));
        expect(listenerCalls, equals(1));

        expect(outgoingCalls, hasLength(1));
        expect(outgoingCalls.first.method, equals('beginContinuedTask'));
        expect(outgoingCalls.first.arguments, {
          'id': session.id,
          'title': 'Publishing post',
          'subtitle': 'Preparing photo…',
          'totalUnits': 3,
          'strategy': 'fail',
        });

        await session.updateProgress(
          completedUnits: 1,
          totalUnits: 4,
          subtitle: 'Sending to friends…',
        );
        expect(outgoingCalls, hasLength(2));
        expect(outgoingCalls[1].method, equals('updateContinuedTaskProgress'));
        expect(outgoingCalls[1].arguments, {
          'id': session.id,
          'completedUnits': 1,
          'totalUnits': 4,
          'subtitle': 'Sending to friends…',
        });

        await session.finish(success: true);
        expect(session.isFinished, isTrue);
        expect(handler.hasActiveContinuedTasks, isFalse);
        expect(handler.activeContinuedTaskCount, equals(0));
        expect(listenerCalls, equals(2));

        expect(outgoingCalls, hasLength(3));
        expect(outgoingCalls[2].method, equals('endContinuedTask'));
        expect(outgoingCalls[2].arguments, {
          'id': session.id,
          'success': true,
        });
      },
    );

    test(
      'native expiration invokes onExpired callback and marks session cancelled',
      () async {
        var expiredCount = 0;
        var listenerCalls = 0;
        handler.addActiveTasksListener(() => listenerCalls++);

        final session = await handler.beginContinuedTask(
          kind: 'sync',
          title: 'Syncing feeds',
          subtitle: 'Checking friends…',
          totalUnits: 5,
          strategy: ContinuedTaskStrategy.queue,
          onExpired: () => expiredCount++,
        );

        expect(session.isActiveOnPlatform, isTrue);
        expect(outgoingCalls.single.arguments, {
          'id': session.id,
          'title': 'Syncing feeds',
          'subtitle': 'Checking friends…',
          'totalUnits': 5,
          'strategy': 'queue',
        });

        await simulateNativeCall('continuedTaskExpired', {'id': session.id});

        expect(expiredCount, equals(1));
        expect(session.isExpired, isTrue);
        expect(session.isCancelled, isTrue);
        expect(session.isFinished, isTrue);
        expect(handler.hasActiveContinuedTasks, isFalse);
        expect(listenerCalls, equals(2));

        // Subsequent progress and finish calls are safe no-ops and do not hit
        // the native channel after expiration.
        await session.updateProgress(completedUnits: 3, subtitle: 'Late');
        await session.finish(success: false);
        expect(outgoingCalls, hasLength(1));
      },
    );

    test(
      'graceful no-op fallback when native returns false (e.g. iOS < 26)',
      () async {
        mockNativeHandler = (call) async {
          outgoingCalls.add(call);
          return false;
        };

        final session = await handler.beginContinuedTask(
          kind: 'sync',
          title: 'Syncing feeds',
          subtitle: 'Checking friends…',
          totalUnits: 2,
        );

        expect(session.isActiveOnPlatform, isFalse);
        expect(session.isExpired, isFalse);
        expect(session.isFinished, isFalse);
        expect(handler.hasActiveContinuedTasks, isFalse);
        expect(outgoingCalls, hasLength(1));

        // Progress and finish are no-ops and do not invoke native.
        await session.updateProgress(completedUnits: 1);
        await session.finish(success: true);
        expect(session.isFinished, isTrue);
        expect(outgoingCalls, hasLength(1));
      },
    );

    test(
      'graceful no-op fallback when native throws MissingPluginException',
      () async {
        mockNativeHandler = (call) async {
          outgoingCalls.add(call);
          throw MissingPluginException('not registered');
        };

        final session = await handler.beginContinuedTask(
          kind: 'publish',
          title: 'Publishing post',
          subtitle: 'Preparing photo…',
        );

        expect(session.isActiveOnPlatform, isFalse);
        expect(handler.hasActiveContinuedTasks, isFalse);

        await session.updateProgress(completedUnits: 1);
        await session.finish(success: true);
        expect(session.isFinished, isTrue);
        expect(outgoingCalls, hasLength(1));
      },
    );

    test(
      'graceful no-op fallback when native throws PlatformException',
      () async {
        mockNativeHandler = (call) async {
          outgoingCalls.add(call);
          throw PlatformException(code: 'submit_failed', message: 'busy');
        };

        final session = await handler.beginContinuedTask(
          kind: 'relay_backfill',
          title: 'Syncing to relay',
          subtitle: 'Uploading…',
        );

        expect(session.isActiveOnPlatform, isFalse);
        expect(handler.hasActiveContinuedTasks, isFalse);
        await session.finish();
        expect(outgoingCalls, hasLength(1));
      },
    );

    test(
      'graceful no-op on non-iOS platforms without invoking channel',
      () async {
        final nonIos = IosBackgroundHandler.forTest(
          channel: channel,
          isIos: false,
        );
        addTearDown(nonIos.reset);

        final session = await nonIos.beginContinuedTask(
          kind: 'sync',
          title: 'Syncing feeds',
          subtitle: 'Checking friends…',
        );

        expect(session.isActiveOnPlatform, isFalse);
        expect(nonIos.hasActiveContinuedTasks, isFalse);
        await session.updateProgress(completedUnits: 1);
        await session.finish(success: true);
        expect(outgoingCalls, isEmpty);
      },
    );

    test('finish is idempotent and ignores late progress updates', () async {
      final session = await handler.beginContinuedTask(
        kind: 'publish',
        title: 'Publishing post',
        subtitle: 'Preparing…',
        totalUnits: 2,
      );

      await session.finish(success: true);
      await session.finish(success: false);
      await session.updateProgress(completedUnits: 2, subtitle: 'Too late');

      expect(outgoingCalls, hasLength(2));
      expect(outgoingCalls[0].method, equals('beginContinuedTask'));
      expect(outgoingCalls[1].method, equals('endContinuedTask'));
      expect(outgoingCalls[1].arguments, {'id': session.id, 'success': true});
    });

    test('runWithContinuedTask finishes with success on return', () async {
      final value = await handler.runWithContinuedTask<int>(
        kind: 'sync',
        title: 'Syncing feeds',
        subtitle: 'Starting…',
        totalUnits: 2,
        body: (session) async {
          expect(session.isActiveOnPlatform, isTrue);
          await session.updateProgress(completedUnits: 1, subtitle: 'Halfway');
          return 42;
        },
      );

      expect(value, equals(42));
      expect(handler.hasActiveContinuedTasks, isFalse);
      expect(outgoingCalls.map((c) => c.method).toList(), [
        'beginContinuedTask',
        'updateContinuedTaskProgress',
        'endContinuedTask',
      ]);
      expect(
        (outgoingCalls.last.arguments as Map)['success'],
        isTrue,
      );
    });

    test(
      'runWithContinuedTask finishes with success=false and rethrows on error',
      () async {
        await expectLater(
          handler.runWithContinuedTask<void>(
            kind: 'publish',
            title: 'Publishing post',
            subtitle: 'Starting…',
            body: (_) async => throw StateError('boom'),
          ),
          throwsA(isA<StateError>()),
        );

        expect(handler.hasActiveContinuedTasks, isFalse);
        expect(outgoingCalls.map((c) => c.method).toList(), [
          'beginContinuedTask',
          'endContinuedTask',
        ]);
        expect(
          (outgoingCalls.last.arguments as Map)['success'],
          isFalse,
        );
      },
    );

    test(
      'multiple concurrent sessions track active state and expire independently',
      () async {
        var firstExpired = false;
        var secondExpired = false;

        final s1 = await handler.beginContinuedTask(
          kind: 'publish',
          title: 'Publishing post',
          subtitle: 'Uploading…',
          onExpired: () => firstExpired = true,
        );
        final s2 = await handler.beginContinuedTask(
          kind: 'sync',
          title: 'Syncing feeds',
          subtitle: 'Checking friends…',
          onExpired: () => secondExpired = true,
        );

        expect(s1.id, isNot(equals(s2.id)));
        expect(handler.activeContinuedTaskCount, equals(2));
        expect(handler.hasActiveContinuedTasks, isTrue);

        await simulateNativeCall('continuedTaskExpired', {'id': s1.id});

        expect(firstExpired, isTrue);
        expect(secondExpired, isFalse);
        expect(s1.isExpired, isTrue);
        expect(s2.isExpired, isFalse);
        expect(handler.activeContinuedTaskCount, equals(1));
        expect(handler.hasActiveContinuedTasks, isTrue);

        await s2.finish(success: true);
        expect(handler.activeContinuedTaskCount, equals(0));
        expect(handler.hasActiveContinuedTasks, isFalse);
      },
    );

    test('refreshTorDirectory and unknown native calls are handled', () async {
      handler.install();

      final refreshResult = await simulateNativeCall('refreshTorDirectory');
      expect(refreshResult, isNull);

      // MissingPluginException from Dart's method call handler produces a null
      // reply envelope on the binary messenger.
      final unknownResult = await simulateNativeCall('doesNotExist');
      expect(unknownResult, isNull);
    });
  });
}
