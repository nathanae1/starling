import 'dart:async';

import 'package:flutter/services.dart';

import 'types.dart';

/// Wave 2 (#9) — Wi-Fi Aware (iOS 26+ / Android API 26+ NAN) proximity
/// discovery and router-free local sync.
///
/// Mirrors [MdnsService] closely so discovered peers flow directly into
/// [PeerReachabilityMonitor]'s LAN tier with zero wire-protocol changes.
/// Native plugins (`WifiAwarePlugin.swift` on iOS, `WifiAwarePlugin.kt` on
/// Android) expose each discovered peer over a local loopback TCP proxy
/// (`127.0.0.1:<proxyPort>`) bridged across the Wi-Fi Aware data path to the
/// peer's `shelf` HTTP server.
///
/// On unsupported hardware or OS versions, [isSupported] returns `false`,
/// [start] / [stop] / [rescan] are clean no-ops, and discovery falls back
/// transparently to mDNS-only.
abstract class WifiAwareService {
  /// Returns true when the device hardware and OS support Wi-Fi Aware.
  Future<bool> isSupported();

  /// Begins publishing and subscribing over Wi-Fi Aware, exposing our local
  /// `shelf` HTTP server running on [port] under [pubkey]. No-op if
  /// unsupported.
  Future<void> start({required String pubkey, required int port});

  /// Stops Wi-Fi Aware publishing/browsing and tears down local proxies.
  /// Safe to call when not running.
  Future<void> stop();

  /// Live cache of currently visible Wi-Fi Aware peers, keyed by short pubkey.
  Stream<Map<String, LanPeer>> get peers;

  /// One-shot snapshot of currently visible Wi-Fi Aware peers.
  Map<String, LanPeer> currentPeers();

  /// Restarts discovery (e.g. on pull-to-refresh).
  Future<void> rescan();
}

/// No-op implementation for desktop, tests, and platforms without Wi-Fi Aware.
class DisabledWifiAwareService implements WifiAwareService {
  const DisabledWifiAwareService();

  @override
  Future<bool> isSupported() async => false;

  @override
  Future<void> start({required String pubkey, required int port}) async {}

  @override
  Future<void> stop() async {}

  @override
  Stream<Map<String, LanPeer>> get peers =>
      Stream<Map<String, LanPeer>>.value(const {});

  @override
  Map<String, LanPeer> currentPeers() => const {};

  @override
  Future<void> rescan() async {}
}

/// MethodChannel / EventChannel implementation backed by `WifiAwarePlugin.swift`
/// and `WifiAwarePlugin.kt`.
class MethodChannelWifiAwareService implements WifiAwareService {
  MethodChannelWifiAwareService({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _methodChannel =
           methodChannel ??
           const MethodChannel('org.starlingsocial.wifi_aware'),
       _eventChannel =
           eventChannel ??
           const EventChannel('org.starlingsocial.wifi_aware/peers');

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  final Map<String, LanPeer> _cache = {};
  final StreamController<Map<String, LanPeer>> _controller =
      StreamController<Map<String, LanPeer>>.broadcast();
  StreamSubscription<dynamic>? _eventSub;

  void _ensureSubscribed() {
    if (_eventSub != null) return;
    _eventSub = _eventChannel.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (_) {
        // Non-fatal: unsupported hardware or transient radio errors fall back
        // to mDNS-only without disturbing LAN/Tor sync.
      },
    );
  }

  void _onNativeEvent(dynamic raw) {
    if (raw is! Map) return;
    final event = raw['event'] as String?;
    if (event == null) return;

    if (event == 'cleared') {
      if (_cache.isNotEmpty) {
        _cache.clear();
        _emitSnapshot();
      }
      return;
    }

    final pubkey = raw['pubkey'] as String?;
    if (pubkey == null || pubkey.isEmpty) return;

    if (event == 'peer-found') {
      final host = raw['host'] as String?;
      final port = raw['port'] as int?;
      if (host == null || host.isEmpty || port == null || port <= 0) return;
      _cache[pubkey] = LanPeer(pubkey: pubkey, host: host, port: port);
      _emitSnapshot();
    } else if (event == 'peer-lost') {
      if (_cache.remove(pubkey) != null) {
        _emitSnapshot();
      }
    }
  }

  void _emitSnapshot() {
    if (!_controller.isClosed) {
      _controller.add(Map.unmodifiable(_cache));
    }
  }

  @override
  Future<bool> isSupported() async {
    try {
      final supported = await _methodChannel.invokeMethod<bool>('isSupported');
      return supported ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> start({required String pubkey, required int port}) async {
    _ensureSubscribed();
    try {
      await _methodChannel.invokeMethod<void>('start', {
        'pubkey': pubkey,
        'port': port,
      });
    } on MissingPluginException {
      // Unsupported host platform — degrade silently to mDNS-only.
    } on PlatformException {
      // Hardware/OS/permission unavailable — degrade silently to mDNS-only.
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _methodChannel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // No-op on unsupported platforms.
    } on PlatformException {
      // No-op.
    }
    if (_cache.isNotEmpty) {
      _cache.clear();
      _emitSnapshot();
    }
  }

  @override
  Stream<Map<String, LanPeer>> get peers async* {
    _ensureSubscribed();
    yield Map.unmodifiable(_cache);
    yield* _controller.stream;
  }

  @override
  Map<String, LanPeer> currentPeers() => Map.unmodifiable(_cache);

  @override
  Future<void> rescan() async {
    try {
      await _methodChannel.invokeMethod<void>('rescan');
    } on MissingPluginException {
      // No-op.
    } on PlatformException {
      // No-op.
    }
  }

  Future<void> dispose() async {
    await _eventSub?.cancel();
    _eventSub = null;
    await _controller.close();
  }
}
