import 'dart:typed_data';

import 'package:cbor/simple.dart';
import 'package:collection/collection.dart';

class Endpoint {
  const Endpoint({required this.type, required this.address});

  final String type; // "onion", "relay", or "quic_relay"
  final String address;

  Map<String, dynamic> toMap() => {'type': type, 'address': address};

  static Endpoint fromMap(Map<dynamic, dynamic> map) =>
      Endpoint(type: map['type'] as String, address: map['address'] as String);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Endpoint && type == other.type && address == other.address;

  @override
  int get hashCode => Object.hash(type, address);

  @override
  String toString() => 'Endpoint(type: $type, address: $address)';
}

/// Parsed fields of a `quic_relay` [Endpoint] (Wave 3 #10, MASQUE CONNECT-UDP).
///
/// Encoded in [Endpoint.address] as:
/// `<host>:<port>?fp=<base64url-sha256-cert-fp>&token=<bearer-token>`
/// (IPv6 hosts use brackets: `[2001:db8::1]:4433?fp=...&token=...`).
class QuicRelayEndpoint {
  const QuicRelayEndpoint({
    required this.relayAddr,
    required this.certFingerprint,
    required this.bearerToken,
  });

  final String relayAddr;
  final String certFingerprint;
  final String bearerToken;

  Endpoint toEndpoint() => Endpoint(
    type: 'quic_relay',
    address: '$relayAddr?fp=$certFingerprint&token=$bearerToken',
  );

  static QuicRelayEndpoint? tryParse(Endpoint endpoint) {
    if (endpoint.type != 'quic_relay') return null;
    final qIdx = endpoint.address.indexOf('?');
    if (qIdx <= 0) return null;
    final relayAddr = endpoint.address.substring(0, qIdx).trim();
    if (relayAddr.isEmpty) return null;
    final query = Uri.splitQueryString(endpoint.address.substring(qIdx + 1));
    final fp = query['fp']?.trim() ?? '';
    final token = query['token']?.trim() ?? '';
    if (fp.isEmpty || token.isEmpty) return null;
    return QuicRelayEndpoint(
      relayAddr: relayAddr,
      certFingerprint: fp,
      bearerToken: token,
    );
  }
}

class ConnectionCard {
  const ConnectionCard({
    required this.pubkey,
    this.endpoints = const [],
    this.capabilities = const [
      'pairwise-v1',
      'quic-direct-v1',
      'libp2p-direct-v1',
    ],
  });

  final String pubkey;
  final List<Endpoint> endpoints;
  final List<String> capabilities;

  Map<String, dynamic> toMap() => {
    'pubkey': pubkey,
    'endpoints': endpoints.map((e) => e.toMap()).toList(),
    'capabilities': capabilities,
  };

  Uint8List toBytes() => Uint8List.fromList(cbor.encode(toMap()));

  static ConnectionCard fromMap(Map<dynamic, dynamic> map) => ConnectionCard(
    pubkey: map['pubkey'] as String,
    endpoints: (map['endpoints'] as List<dynamic>)
        .map((item) => Endpoint.fromMap(item as Map<dynamic, dynamic>))
        .toList(),
    capabilities:
        (map['capabilities'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toList() ??
        const ['pairwise-v1'],
  );

  static ConnectionCard fromBytes(Uint8List bytes) =>
      fromMap(cbor.decode(bytes) as Map<dynamic, dynamic>);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ConnectionCard &&
          pubkey == other.pubkey &&
          const ListEquality<Endpoint>().equals(endpoints, other.endpoints) &&
          const ListEquality<String>().equals(capabilities, other.capabilities);

  @override
  int get hashCode =>
      Object.hash(pubkey, endpoints.length, capabilities.length);

  @override
  String toString() =>
      'ConnectionCard(pubkey: $pubkey, endpoints: ${endpoints.length}, '
      'capabilities: $capabilities)';

  ConnectionCard copyWith({
    String? pubkey,
    List<Endpoint>? endpoints,
    List<String>? capabilities,
  }) => ConnectionCard(
    pubkey: pubkey ?? this.pubkey,
    endpoints: endpoints ?? this.endpoints,
    capabilities: capabilities ?? this.capabilities,
  );
}
