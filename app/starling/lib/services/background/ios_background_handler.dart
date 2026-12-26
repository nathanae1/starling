import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import 'background_sync_runner.dart';

/// Submission strategy for iOS 26 `BGContinuedProcessingTaskRequest`.
///
/// Matches `BGContinuedProcessingTaskRequest.SubmissionStrategy`:
/// - [fail]: immediately fail submission if the system cannot start the task
///   right away (safe default so callers know whether background continuation
///   was granted).
/// - [queue]: queue the request to run as soon as resources become available.
enum ContinuedTaskStrategy { fail, queue }

/// Handle for a foreground-initiated iOS 26 `BGContinuedProcessingTask`.
///
/// On iOS < 26, non-iOS platforms, or when the native plugin rejects/does not
/// implement the request, [isActiveOnPlatform] is `false` and [updateProgress]
/// / [finish] are safe no-ops.
class ContinuedProcessingSession {
  ContinuedProcessingSession._({
    required this.id,
    required IosBackgroundHandler? handler,
    void Function()? onExpired,
  }) : _handler = handler,
       _onExpired = onExpired;

  final String id;
  final IosBackgroundHandler? _handler;
  final void Function()? _onExpired;

  bool _activeOnPlatform = false;
  bool _expired = false;
  bool _finished = false;

  /// Whether iOS accepted and submitted a `BGContinuedProcessingTaskRequest`
  /// for this session.
  bool get isActiveOnPlatform => _activeOnPlatform;

  /// Whether iOS fired `expirationHandler` (or the user cancelled via system
  /// UI / Live Activity).
  bool get isExpired => _expired;

  /// Convenience alias for [isExpired] so long-running loops can check
  /// `if (session.isCancelled) return;`.
  bool get isCancelled => _expired;

  /// Whether [finish] has been called or the task has expired.
  bool get isFinished => _finished;

  void _markActiveOnPlatform() {
    _activeOnPlatform = true;
  }

  void _markExpired() {
    _expired = true;
    _finished = true;
  }

  /// Reports progress to iOS so the system Live Activity stays accurate and
  /// iOS does not consider the continued task stalled. Safe no-op when
  /// inactive, finished, or expired.
  Future<void> updateProgress({
    required int completedUnits,
    int? totalUnits,
    String? title,
    String? subtitle,
  }) async {
    if (!_activeOnPlatform || _finished || _expired) return;
    final handler = _handler;
    if (handler == null) return;
    await handler._sendProgress(
      id: id,
      completedUnits: completedUnits,
      totalUnits: totalUnits,
      title: title,
      subtitle: subtitle,
    );
  }

  /// Completes the continued processing task cleanly. Idempotent: calling
  /// [finish] multiple times or after [isExpired] is always safe.
  Future<void> finish({bool success = true}) async {
    if (_finished) return;
    _finished = true;
    final handler = _handler;
    if (handler == null) return;
    await handler._finishSession(this, success: success);
  }
}

/// Plan 14 Phase D + Wave 1 (#6) — Dart side of the iOS background-sync method
/// channel (`org.starlingsocial.background_sync`).
///
/// Native → Dart calls (`AppDelegate.swift`):
/// - `runBackgroundSync` — invoked when `BGAppRefreshTask` (LAN-only, ~30s) or
///   `BGProcessingTask` (Tor-allowed, plugged-in-and-idle) fires.
/// - `refreshTorDirectory` — invoked from `applicationWillResignActive`.
/// - `continuedTaskExpired` — invoked when an iOS 26 `BGContinuedProcessingTask`
///   expires or is cancelled by the user from the system Live Activity.
///
/// Dart → Native calls (iOS 26+ `BGContinuedProcessingTask`):
/// - `beginContinuedTask` — registers and submits a foreground-initiated
///   `BGContinuedProcessingTaskRequest` so post publish / relay push / manual
///   sync survives screen lock or app switch.
/// - `updateContinuedTaskProgress` — updates `task.progress` and
///   `task.updateTitle(_:subtitle:)`.
/// - `endContinuedTask` — completes (or cancels pre-launch) the task safely.
///
/// Initialize from the main isolate's startup (e.g.
/// [LifecycleManager.start]). The channel handler stays installed for the
/// lifetime of the process.
class IosBackgroundHandler {
  IosBackgroundHandler._({
    MethodChannel? channel,
    bool Function()? isIosCheck,
  }) : _channel = channel ?? defaultChannel,
       _isIos = isIosCheck ?? (() => Platform.isIOS);

  @visibleForTesting
  factory IosBackgroundHandler.forTest({
    MethodChannel? channel,
    bool isIos = true,
  }) => IosBackgroundHandler._(channel: channel, isIosCheck: () => isIos);

  static const MethodChannel defaultChannel = MethodChannel(
    'org.starlingsocial.background_sync',
  );

  static final IosBackgroundHandler instance = IosBackgroundHandler._();

  final MethodChannel _channel;
  final bool Function() _isIos;

  bool _installed = false;
  int _nextSessionSeq = 0;
  final Map<String, ContinuedProcessingSession> _activeSessions = {};
  final List<void Function()> _activeTasksListeners = [];

  /// Whether at least one iOS 26 `BGContinuedProcessingTask` is currently
  /// active on the platform. Checked by [LifecycleManager] so its 30s pause
  /// debounce does not tear down Tor / HTTP / libp2p mid-task.
  bool get hasActiveContinuedTasks =>
      _activeSessions.values.any((s) => s.isActiveOnPlatform && !s.isFinished);

  /// Number of currently active platform-backed continued processing sessions.
  int get activeContinuedTaskCount => _activeSessions.values
      .where((s) => s.isActiveOnPlatform && !s.isFinished)
      .length;

  void addActiveTasksListener(void Function() listener) {
    if (!_activeTasksListeners.contains(listener)) {
      _activeTasksListeners.add(listener);
    }
  }

  void removeActiveTasksListener(void Function() listener) {
    _activeTasksListeners.remove(listener);
  }

  void install() {
    if (!_isIos()) return;
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler(_onMethodCall);
    developer.log('iOS background channel installed', name: 'starling.bgsync');
  }

  /// Requests an iOS 26 `BGContinuedProcessingTask` for a **user-initiated
  /// foreground** operation (post publish, manual sync, relay backfill).
  ///
  /// On iOS < 26, non-iOS platforms, or if native rejects/lacks support for
  /// the request, returns a graceful no-op [ContinuedProcessingSession] with
  /// [ContinuedProcessingSession.isActiveOnPlatform] set to `false` without
  /// throwing.
  Future<ContinuedProcessingSession> beginContinuedTask({
    required String kind,
    required String title,
    required String subtitle,
    int totalUnits = 1,
    ContinuedTaskStrategy strategy = ContinuedTaskStrategy.fail,
    void Function()? onExpired,
  }) async {
    final sanitizedKind = _sanitizeIdSegment(kind);
    final id = '${sanitizedKind.isEmpty ? 'task' : sanitizedKind}_${++_nextSessionSeq}';

    if (!_isIos()) {
      return ContinuedProcessingSession._(id: id, handler: null);
    }

    // Ensure the method call handler is installed so `continuedTaskExpired`
    // callbacks from native are always delivered.
    install();

    final session = ContinuedProcessingSession._(
      id: id,
      handler: this,
      onExpired: onExpired,
    );
    // Track before awaiting native so an immediate expiration callback cannot
    // race ahead of registration.
    _activeSessions[id] = session;

    try {
      final started = await _channel.invokeMethod<bool>('beginContinuedTask', {
        'id': id,
        'title': title,
        'subtitle': subtitle,
        'totalUnits': totalUnits < 1 ? 1 : totalUnits,
        'strategy': strategy.name,
      });
      if (started == true && !session.isFinished) {
        session._markActiveOnPlatform();
        _notifyActiveTasksListeners();
        return session;
      }
      _activeSessions.remove(id);
      return session;
    } on MissingPluginException {
      _activeSessions.remove(id);
      return session;
    } on PlatformException catch (e) {
      _activeSessions.remove(id);
      developer.log(
        'beginContinuedTask failed ($id): ${e.code} ${e.message}',
        name: 'starling.bgsync',
      );
      return session;
    }
  }

  /// Convenience wrapper that starts a continued processing session, runs
  /// [body], and always finishes the session cleanly on normal return or
  /// error.
  Future<T> runWithContinuedTask<T>({
    required String kind,
    required String title,
    required String subtitle,
    int totalUnits = 1,
    ContinuedTaskStrategy strategy = ContinuedTaskStrategy.fail,
    void Function()? onExpired,
    required Future<T> Function(ContinuedProcessingSession session) body,
  }) async {
    final session = await beginContinuedTask(
      kind: kind,
      title: title,
      subtitle: subtitle,
      totalUnits: totalUnits,
      strategy: strategy,
      onExpired: onExpired,
    );
    try {
      final result = await body(session);
      await session.finish(success: !session.isExpired);
      return result;
    } catch (_) {
      await session.finish(success: false);
      rethrow;
    }
  }

  Future<void> _sendProgress({
    required String id,
    required int completedUnits,
    int? totalUnits,
    String? title,
    String? subtitle,
  }) async {
    try {
      await _channel.invokeMethod<void>('updateContinuedTaskProgress', {
        'id': id,
        'completedUnits': completedUnits < 0 ? 0 : completedUnits,
        if (totalUnits != null) 'totalUnits': totalUnits < 1 ? 1 : totalUnits,
        if (title != null) 'title': title,
        if (subtitle != null) 'subtitle': subtitle,
      });
    } on MissingPluginException {
      // No-op when plugin is unavailable.
    } on PlatformException catch (e) {
      developer.log(
        'updateContinuedTaskProgress failed ($id): ${e.code} ${e.message}',
        name: 'starling.bgsync',
      );
    }
  }

  Future<void> _finishSession(
    ContinuedProcessingSession session, {
    required bool success,
  }) async {
    final removed = _activeSessions.remove(session.id);
    final wasActive = session.isActiveOnPlatform;
    if (removed != null && wasActive) {
      _notifyActiveTasksListeners();
    }
    if (!wasActive || session.isExpired) return;
    try {
      await _channel.invokeMethod<void>('endContinuedTask', {
        'id': session.id,
        'success': success,
      });
    } on MissingPluginException {
      // No-op when plugin is unavailable.
    } on PlatformException catch (e) {
      developer.log(
        'endContinuedTask failed (${session.id}): ${e.code} ${e.message}',
        name: 'starling.bgsync',
      );
    }
  }

  void _handleContinuedTaskExpired(String id) {
    final session = _activeSessions.remove(id);
    if (session == null) return;
    final wasActive = session.isActiveOnPlatform;
    session._markExpired();
    if (wasActive) {
      _notifyActiveTasksListeners();
    }
    final cb = session._onExpired;
    if (cb != null) {
      try {
        cb();
      } catch (e, st) {
        developer.log(
          'continuedTaskExpired callback threw ($id): $e\n$st',
          name: 'starling.bgsync',
        );
      }
    }
  }

  void _notifyActiveTasksListeners() {
    for (final listener in List<void Function()>.of(_activeTasksListeners)) {
      try {
        listener();
      } catch (e, st) {
        developer.log(
          'activeTasksListener threw: $e\n$st',
          name: 'starling.bgsync',
        );
      }
    }
  }

  static String _sanitizeIdSegment(String raw) =>
      raw.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');

  @visibleForTesting
  void reset() {
    if (_installed) {
      _channel.setMethodCallHandler(null);
    }
    _installed = false;
    _nextSessionSeq = 0;
    _activeSessions.clear();
    _activeTasksListeners.clear();
  }

  Future<dynamic> _onMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'runBackgroundSync':
        final allowTor =
            (call.arguments as Map?)?['allowTor'] as bool? ?? false;
        developer.log(
          'iOS BGTask invoked allowTor=$allowTor',
          name: 'starling.bgsync',
        );
        final outcome = await BackgroundSyncRunner.run(allowTor: allowTor);
        switch (outcome) {
          case BackgroundSyncOutcome.ok:
          case BackgroundSyncOutcome.noIdentity:
            return true;
          case BackgroundSyncOutcome.failed:
            return false;
        }
      case 'refreshTorDirectory':
        // Hook for "pre-refresh Arti's consensus before iOS suspends us."
        // No-op by design with arti-client 0.34 — its `tor-dirmgr` already
        // refreshes the consensus on a background schedule while the
        // client is alive, and the on-disk cache is persisted as it goes.
        // There is no public "flush state to disk now" API to invoke.
        // The hook stays so a future Arti release with an explicit
        // refresh/flush primitive can fill it in without touching the
        // Swift side.
        developer.log(
          'refreshTorDirectory: dirmgr handles refresh automatically — no-op',
          name: 'starling.bgsync',
        );
        return null;
      case 'continuedTaskExpired':
        final id = (call.arguments as Map?)?['id'] as String?;
        developer.log(
          'iOS BGContinuedProcessingTask expired id=$id',
          name: 'starling.bgsync',
        );
        if (id != null) {
          _handleContinuedTaskExpired(id);
        }
        return null;
      default:
        throw MissingPluginException(
          'unknown iOS background channel method: ${call.method}',
        );
    }
  }
}
