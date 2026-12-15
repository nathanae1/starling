import '../tor_service.dart';
import '../types.dart';

/// [TorService] for contexts with no Tor client: desktop builds (the
/// `arti_bridge` crate is only cross-compiled for iOS/Android) and the
/// background runner's LAN-only path. Never ready, so the reachability
/// monitor skips Tor probes and sync stays on LAN.
class DisabledTorService implements TorService {
  const DisabledTorService();

  @override
  Future<void> init(
    String dataDir, {
    int bootstrapMode = TorBootstrapMode.full,
  }) async {}

  @override
  Future<void> bootstrap({Duration? timeout}) async {}

  @override
  Future<String> createOnionService(int localPort) =>
      throw UnsupportedError('Tor is not available on this platform');

  @override
  Future<PeerConnection> connectToOnion(String address, int port) =>
      throw UnsupportedError('Tor is not available on this platform');

  @override
  TorStatus getStatus() => const TorStatus(
    bootstrapPercent: 0,
    circuitCount: 0,
    isReady: false,
    onionAddress: null,
  );

  @override
  Future<void> shutdown() async {}

  @override
  String? get onionAddress => null;

  @override
  int get socksPort => 0;

  @override
  bool get isReady => false;
}
