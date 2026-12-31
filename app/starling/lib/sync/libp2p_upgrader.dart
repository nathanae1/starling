import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';
import 'dart:typed_data';

import 'package:cbor/simple.dart';

import '../models/connection_card.dart';
import '../models/signaling_message.dart';
import '../services/clock.dart';
import '../services/crypto_service.dart';
import '../services/libp2p/libp2p_service.dart';
import '../services/signaling/signaling_envelope.dart';
import '../services/signaling_service.dart';
import '../services/types.dart';
import 'peer_reachability_monitor.dart';

/// Plan 11a — orchestrates the DCUtR upgrade from a Tor signaling
/// channel to a direct libp2p connection.
///
/// Flow (initiator):
///   1. Caller (sync engine, post fanout, media fetcher) calls
///      [tryUpgrade] fire-and-forget when it has a Tor [PeerConnection]
///      for a peer whose connection card advertises `libp2p-direct-v1`.
///   2. Open a [SignalingChannel] to the peer via [SignalingService]
///      (rides the same LAN/Tor priority as everything else).
///   3. Send a `libp2pConnect` [SignalingMessage] with our PeerId, our
///      currently-observed multiaddrs (STUN + local listen), a fresh
///      nonce, and a proposed simultaneous-open time ≥ `now + 800ms`.
///   4. Wait up to [signalingTimeout] for the peer to reply with a
///      matching `libp2pConnect` echoing the nonce and proposing/agreeing
///      a punch time. Synchronize clocks via the timestamp on the reply.
///   5. At the agreed instant call [Libp2pService.dialDirect].
///   6. On success, open a `/starling/sync/ping/1` stream and round-trip
///      one empty CBOR map. Only then call
///      [PeerReachabilityMonitor.markReachable] — passing the ping is
///      proof that both directions of the new connection work.
///
/// Flow (responder):
///   [handleInboundLibp2pConnect] is wired (by the app DI layer) to fire
///   for every inbound `libp2pConnect` SignalingMessage. We respond on
///   the same channel with our own PeerId, addrs, and the agreed punch
///   time. The initiator's `dialDirect` and our `dialDirect` race; QUIC
///   simultaneous-open resolves whichever side won the path.
///
/// Failures (timeout, dial failure, signaling channel drop) are silent:
/// the per-peer attempt is recorded so we don't retry within
/// [_retryBackoff], the sync engine continues on Tor for the current
/// pump, the next pump (≥60s later) re-attempts naturally.
///
/// State is session-scoped. NAT mappings expire; restarting starts
/// fresh.
class Libp2pUpgrader {
  Libp2pUpgrader({
    required Libp2pService libp2p,
    required SignalingService signaling,
    required PeerReachabilityMonitor reachability,
    required Clock clock,
    required CryptoService crypto,
    required Future<String?> Function() localPubkeyLookup,
    required Future<Uint8List?> Function() localSecretKeyLookup,
    QuicRelayEndpoint? Function()? localQuicRelayLookup,
    Duration signalingTimeout = const Duration(seconds: 4),
    Duration dialTimeout = const Duration(seconds: 8),
    Duration pingTimeout = const Duration(seconds: 3),
    Duration retryBackoff = const Duration(seconds: 60),
  }) : _libp2p = libp2p,
       _signaling = signaling,
       _reachability = reachability,
       _clock = clock,
       _crypto = crypto,
       _localPubkeyLookup = localPubkeyLookup,
       _localSecretKeyLookup = localSecretKeyLookup,
       _localQuicRelayLookup = localQuicRelayLookup,
       _signalingTimeout = signalingTimeout,
       _dialTimeout = dialTimeout,
       _pingTimeout = pingTimeout,
       _retryBackoff = retryBackoff;

  final Libp2pService _libp2p;
  final SignalingService _signaling;
  final PeerReachabilityMonitor _reachability;
  final Clock _clock;
  final CryptoService _crypto;
  final Future<String?> Function() _localPubkeyLookup;
  final Future<Uint8List?> Function() _localSecretKeyLookup;
  final QuicRelayEndpoint? Function()? _localQuicRelayLookup;
  final Duration _signalingTimeout;
  final Duration _dialTimeout;
  final Duration _pingTimeout;
  final Duration _retryBackoff;

  /// `pubkey -> unix seconds of most recent attempt that failed.` Caps
  /// retry frequency without persisting (state is meaningful only within
  /// one app foreground session).
  final Map<String, int> _lastFailedAttempt = {};

  /// `pubkey -> Future` of in-flight upgrade attempts. We dedupe so two
  /// concurrent sync calls (e.g., post-fanout overlapping a regular
  /// sync pump) don't both try to upgrade the same peer.
  final Map<String, Future<bool>> _inflight = {};

  final Random _random = Random.secure();

  /// Fire-and-forget upgrade attempt. Resolves to `true` when the peer
  /// is now reachable via libp2p, `false` otherwise. Callers MAY await
  /// to gate behavior, but the sync engine intentionally does not — the
  /// upgrade is observable on the next [PeerReachabilityMonitor] tick.
  Future<bool> tryUpgrade(PeerConnection connection, Follow follow) async {
    if (!_libp2p.isReady) return false;
    if (connection.transport == PeerTransport.libp2pDirect) return true;
    if (!_followAdvertisesLibp2p(follow)) return false;

    final now = _clock.nowUnixSeconds();
    final lastFail = _lastFailedAttempt[follow.pubkey];
    if (lastFail != null && now - lastFail < _retryBackoff.inSeconds) {
      return false;
    }

    final existing = _inflight[follow.pubkey];
    if (existing != null) return existing;

    final future = _attemptUpgrade(follow).whenComplete(() {
      _inflight.remove(follow.pubkey);
    });
    _inflight[follow.pubkey] = future;
    return future;
  }

  /// Wired by the DI layer for each inbound [SignalingChannel] the
  /// shelf signaling handler authenticates. Filters libp2pConnect
  /// messages and responds inline. Messages of other types pass through
  /// untouched (consumers like Plan 16 voice rooms see them).
  void handleInboundLibp2pConnect(
    SignalingChannel channel,
    SignalingMessage incoming,
  ) {
    if (incoming.type != SignalingMessageType.libp2pConnect) return;
    if (incoming.senderPubkey != channel.remotePubkey) {
      developer.log(
        'libp2p-connect senderPubkey ${incoming.senderPubkey} != '
        'channel.remotePubkey ${channel.remotePubkey} — dropping',
        name: 'libp2p_upgrader',
      );
      return;
    }
    unawaited(_respondToInbound(channel, incoming));
  }

  // --- internals ---

  bool _followAdvertisesLibp2p(Follow follow) {
    try {
      // The follow's stored card is JSON-serialized; parse loosely.
      // ConnectionCard.fromMap accepts either bytes-of-CBOR or JSON-decoded
      // maps; we only need the capability list which is a flat List<String>.
      // Using a fast path that doesn't depend on the full ConnectionCard
      // parse so a malformed card downgrades gracefully to "no libp2p."
      final raw = follow.connectionCard;
      if (raw.isEmpty) return false;
      // Heuristic: contains the capability literal. False positives are
      // benign (we'd just attempt and fail). The full parse would happen
      // in the connection-resolution path anyway.
      return raw.contains('quic-direct-v1') ||
          raw.contains('libp2p-direct-v1');
    } catch (_) {
      return false;
    }
  }

  Future<bool> _attemptUpgrade(Follow follow) async {
    try {
      developer.log(
        'libp2p upgrade start pubkey=${follow.pubkey}',
        name: 'libp2p_upgrader',
      );

      final card = ConnectionCard.fromMap({
        // ConnectionCard.fromMap requires a 'pubkey' and an 'endpoints'
        // list; the SignalingService.connect impl only needs the pubkey
        // to look up a reachable transport via the reachability monitor.
        'pubkey': follow.pubkey,
        'endpoints': const [],
        'capabilities': const ['quic-direct-v1', 'libp2p-direct-v1'],
      });
      final channel = await _signaling.connect(card).timeout(_signalingTimeout);

      final ourPeerId = _libp2p.localPeerId;
      if (ourPeerId.isEmpty) {
        developer.log(
          'libp2p upgrade aborted — local PeerId not yet known',
          name: 'libp2p_upgrader',
        );
        return _recordFailure(follow.pubkey);
      }

      final ourAddrs = await _libp2p.observedAddrs();
      // Plan 11c: do NOT bail on empty observedAddrs. With STUN gone,
      // observed_addrs is populated from (a) the per-interface v6
      // enumerator (filled within ~250ms of `listen()`) and (b) peer
      // `Identify` reflections post-connect. On an absolutely cold
      // start with no v6 and no prior libp2p sessions, the list IS
      // empty — and that's OK to advertise: the peer will see an empty
      // candidate list, try to dial via *their* observed addrs of us
      // (if they have any from a prior connection), and the upgrade
      // may still succeed. If they have nothing either, the dial
      // fails and we cleanly fall back to Tor.
      if (ourAddrs.isEmpty) {
        developer.log(
          'libp2p upgrade: no local observed addrs — sending empty '
          'candidate list, relying on peer-side observation',
          name: 'libp2p_upgrader',
        );
      }

      final localPubkey = await _localPubkeyLookup();
      if (localPubkey == null || localPubkey.isEmpty) {
        developer.log(
          'libp2p upgrade aborted — local pubkey not yet loaded',
          name: 'libp2p_upgrader',
        );
        return _recordFailure(follow.pubkey);
      }
      final localSecretKey = await _localSecretKeyLookup();
      if (localSecretKey == null) {
        developer.log(
          'libp2p upgrade aborted — local secret key not available',
          name: 'libp2p_upgrader',
        );
        return _recordFailure(follow.pubkey);
      }

      final nonce = _randomBytes(8);
      final punchAtMs = DateTime.now().millisecondsSinceEpoch + 800;

      final outgoing = SignalingMessage(
        type: SignalingMessageType.libp2pConnect,
        roomId: '',
        senderPubkey: localPubkey,
        timestamp: _clock.nowUnixSeconds(),
        payload: {
          'peer_id': ourPeerId,
          'observed_addrs': ourAddrs,
          'nonce': nonce,
          'punch_at_unix_ms': punchAtMs,
        },
      );

      final replyFuture = _awaitReply(
        channel,
        nonce,
        localPubkey: localPubkey,
        localSecretKey: localSecretKey,
      );
      final envelope = wrapSignalingMessage(
        crypto: _crypto,
        message: outgoing,
        myPubkey: localPubkey,
        mySecretKey: localSecretKey,
        recipientPubkey: follow.pubkey,
      );
      await channel.send(envelope);

      final reply = await replyFuture.timeout(_signalingTimeout);

      final remotePeerId = reply.payload['peer_id'] as String?;
      final remoteAddrsRaw = reply.payload['observed_addrs'];
      final remoteMasqueAddr = reply.payload['masque_addr'] as String?;
      final agreedPunchAtMs =
          reply.payload['punch_at_unix_ms'] as int? ?? punchAtMs;

      if (remotePeerId == null || remotePeerId.isEmpty) {
        return _recordFailure(follow.pubkey);
      }
      final remoteAddrs = _asBytesList(remoteAddrsRaw);
      final quicRelay = _extractQuicRelay(follow) ?? _localQuicRelayLookup?.call();

      if (remoteAddrs.isEmpty && (quicRelay == null || remoteMasqueAddr == null)) {
        return _recordFailure(follow.pubkey);
      }

      final delay = agreedPunchAtMs - DateTime.now().millisecondsSinceEpoch;
      if (delay > 0) {
        await Future.delayed(Duration(milliseconds: delay));
      }

      // First try direct QUIC (IPv6 / IPv4). On failure (e.g., dual symmetric
      // IPv4-only NATs), fall back to blind MASQUE CONNECT-UDP through the
      // peer's or mutual friend's self-hosted relay.
      var dialed = false;
      if (remoteAddrs.isNotEmpty) {
        try {
          await _libp2p
              .dialDirect(remotePeerId, remoteAddrs, timeout: _dialTimeout)
              .timeout(_dialTimeout);
          dialed = true;
        } catch (directErr) {
          developer.log(
            'direct QUIC dial failed for ${follow.pubkey}: $directErr',
            name: 'libp2p_upgrader',
          );
        }
      }

      if (!dialed) {
        final targetAddr = remoteMasqueAddr;
        if (quicRelay == null || targetAddr == null || targetAddr.isEmpty) {
          return _recordFailure(follow.pubkey);
        }
        await _libp2p
            .dialViaMasqueRelay(
              remotePeerId: remotePeerId,
              relayAddr: quicRelay.relayAddr,
              certFingerprint: quicRelay.certFingerprint,
              bearerToken: quicRelay.bearerToken,
              targetAddr: targetAddr,
              timeout: _dialTimeout,
            )
            .timeout(_dialTimeout);
      }

      // Round-trip a ping to confirm both directions of the new connection
      // actually work — DCUtR can claim success while one direction
      // silently drops on a misbehaving NAT.
      await _pingTest(remotePeerId);

      _reachability.markReachable(
        follow.pubkey,
        PeerTransport.libp2pDirect,
        'libp2p://$remotePeerId',
      );
      _lastFailedAttempt.remove(follow.pubkey);
      developer.log(
        'libp2p upgrade ok pubkey=${follow.pubkey} peer_id=$remotePeerId',
        name: 'libp2p_upgrader',
      );
      return true;
    } catch (e) {
      developer.log(
        'libp2p upgrade failed for ${follow.pubkey}: $e',
        name: 'libp2p_upgrader',
      );
      return _recordFailure(follow.pubkey);
    }
    // Intentionally no `finally` close — the channel is pooled in
    // `WsSignalingService._channels` and shared with any other consumer
    // (Plan 16 voice rooms, future signaling features). The service is
    // the sole owner of the channel lifecycle; we are a consumer. The
    // WebSocket goes away on `WsSignalingService.closeAll()` (lifecycle
    // pause) or when the underlying transport drops.
  }

  Future<SignalingMessage> _awaitReply(
    SignalingChannel channel,
    Uint8List nonce, {
    required String localPubkey,
    required Uint8List localSecretKey,
  }) async {
    await for (final raw in channel.messages) {
      try {
        final msg = unwrapSignalingMessage(
          crypto: _crypto,
          envelopeBytes: raw,
          myPubkey: localPubkey,
          mySecretKey: localSecretKey,
        );
        if (msg.type != SignalingMessageType.libp2pConnect) continue;
        final replyNonce = msg.payload['nonce'];
        if (!_bytesEqual(_asBytes(replyNonce), nonce)) continue;
        return msg;
      } on SignalingEnvelopeException catch (e) {
        developer.log(
          'libp2p_upgrader: dropped malformed envelope while awaiting '
          'reply: $e',
          name: 'libp2p_upgrader',
        );
      } catch (_) {
        // Malformed inner message — skip and keep listening.
      }
    }
    throw const Libp2pDialException(
      'signaling channel closed before libp2p-connect reply arrived',
    );
  }

  Future<void> _pingTest(String remotePeerId) async {
    final stream = await _libp2p.openStream(
      remotePeerId,
      '/starling/sync/ping/1',
    );
    try {
      await stream.write(
        Uint8List.fromList(cbor.encode(const <String, dynamic>{})),
        finish: true,
      );
      await stream.read(timeout: _pingTimeout);
    } finally {
      await stream.close();
    }
  }

  Future<void> _respondToInbound(
    SignalingChannel channel,
    SignalingMessage incoming,
  ) async {
    try {
      if (!_libp2p.isReady) return;
      final ourPeerId = _libp2p.localPeerId;
      if (ourPeerId.isEmpty) return;
      final ourAddrs = await _libp2p.observedAddrs();
      // If we have a configured self-hosted MASQUE relay, allocate a wildcard
      // relay endpoint so peers behind symmetric NAT can reach us even when
      // direct UDP fails.
      String? masqueAddr;
      final localRelay = _localQuicRelayLookup?.call();
      if (localRelay != null) {
        masqueAddr = await _libp2p.bindMasqueRelay(
          relayAddr: localRelay.relayAddr,
          certFingerprint: localRelay.certFingerprint,
          bearerToken: localRelay.bearerToken,
        );
      }
      if (ourAddrs.isEmpty && (masqueAddr == null || masqueAddr.isEmpty)) {
        return;
      }

      final nonce = _asBytes(incoming.payload['nonce']);
      final initiatorPunchAt =
          incoming.payload['punch_at_unix_ms'] as int? ??
          DateTime.now().millisecondsSinceEpoch + 800;
      // Always honor the initiator's proposed time (within reason) — we're
      // the responder; their clock skew is what matters.
      final ourPunchAt = max(
        initiatorPunchAt,
        DateTime.now().millisecondsSinceEpoch + 600,
      );

      final localPubkey = await _localPubkeyLookup();
      if (localPubkey == null || localPubkey.isEmpty) return;
      final localSecretKey = await _localSecretKeyLookup();
      if (localSecretKey == null) return;

      final replyPayload = <String, dynamic>{
        'peer_id': ourPeerId,
        'observed_addrs': ourAddrs,
        'nonce': nonce,
        'punch_at_unix_ms': ourPunchAt,
      };
      if (masqueAddr != null && masqueAddr.isNotEmpty) {
        replyPayload['masque_addr'] = masqueAddr;
      }
      final reply = SignalingMessage(
        type: SignalingMessageType.libp2pConnect,
        roomId: '',
        senderPubkey: localPubkey,
        timestamp: _clock.nowUnixSeconds(),
        payload: replyPayload,
      );
      final envelope = wrapSignalingMessage(
        crypto: _crypto,
        message: reply,
        myPubkey: localPubkey,
        mySecretKey: localSecretKey,
        recipientPubkey: channel.remotePubkey,
      );
      await channel.send(envelope);

      // Race a dial against the initiator. Whichever side wins QUIC's
      // simultaneous-open path establishes the connection; libp2p
      // collapses duplicates by PeerId.
      final initiatorPeerId = incoming.payload['peer_id'] as String?;
      final initiatorAddrs = _asBytesList(incoming.payload['observed_addrs']);
      if (initiatorPeerId == null || initiatorAddrs.isEmpty) return;

      final delay = ourPunchAt - DateTime.now().millisecondsSinceEpoch;
      if (delay > 0) {
        await Future.delayed(Duration(milliseconds: delay));
      }
      try {
        await _libp2p
            .dialDirect(initiatorPeerId, initiatorAddrs, timeout: _dialTimeout)
            .timeout(_dialTimeout);
      } catch (_) {
        // Responder-side dial failures are common (mostly the initiator
        // succeeds first or the NAT topology favours one direction).
        // The successful path will land via the inbound connection
        // accept handler, not here.
      }
    } catch (e) {
      developer.log(
        'libp2p inbound respond failed: $e',
        name: 'libp2p_upgrader',
      );
    }
  }

  QuicRelayEndpoint? _extractQuicRelay(Follow follow) {
    try {
      if (follow.connectionCard.isEmpty) return null;
      final decoded = jsonDecode(follow.connectionCard);
      if (decoded is! Map) return null;
      final card = ConnectionCard.fromMap(decoded);
      for (final ep in card.endpoints) {
        final parsed = QuicRelayEndpoint.tryParse(ep);
        if (parsed != null) return parsed;
      }
    } catch (_) {}
    return null;
  }

  bool _recordFailure(String pubkey) {
    _lastFailedAttempt[pubkey] = _clock.nowUnixSeconds();
    return false;
  }

  Uint8List _randomBytes(int n) {
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      out[i] = _random.nextInt(256);
    }
    return out;
  }

  Uint8List _asBytes(dynamic value) {
    if (value is Uint8List) return value;
    if (value is List<int>) return Uint8List.fromList(value);
    return Uint8List(0);
  }

  List<Uint8List> _asBytesList(dynamic value) {
    if (value is! List) return const [];
    return [
      for (final entry in value) _asBytes(entry),
    ].where((b) => b.isNotEmpty).toList();
  }

  bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
