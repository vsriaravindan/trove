import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/crypto.dart';
import '../core/ids.dart';
import '../core/models.dart';
import 'protocol.dart';

class DiscoveredPeer {
  DiscoveredPeer({
    required this.deviceId,
    required this.name,
    required this.address,
    required this.port,
    required this.platform,
    required this.lastSeen,
  });

  final String deviceId;
  final String name;
  final String address;
  final int port;
  final String platform;
  final DateTime lastSeen;

  String get endpoint => '$address:$port';

  DiscoveredPeer copyWith({String? name, String? address, int? port, String? platform, DateTime? lastSeen}) {
    return DiscoveredPeer(
      deviceId: deviceId,
      name: name ?? this.name,
      address: address ?? this.address,
      port: port ?? this.port,
      platform: platform ?? this.platform,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }
}

/// Same-network peer discovery via encrypted UDP beacons.
///
/// Plain mDNS would leak the fact that a vault exists and the device names to
/// the whole network, and it drags in platform-specific plugin stacks that
/// behave differently on Android, Linux and Windows. A broadcast UDP beacon is
/// ~150 lines, works identically on all three, and every beacon is sealed with
/// a key derived from the vault key so only devices of *this* vault can read or
/// forge it.
///
/// Beacons are best effort only: Tailscale addresses and manually added
/// hostnames are how devices reach each other when they are not on the same
/// L2 network.
class DiscoveryService {
  DiscoveryService({
    required VaultCrypto crypto,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.port,
    this.onPeerFound,
  }) : _crypto = crypto;

  final VaultCrypto _crypto;
  final String deviceId;
  final String deviceName;
  final String platform;
  final int port;
  final void Function(DiscoveredPeer peer)? onPeerFound;

  final Map<String, DiscoveredPeer> _peers = <String, DiscoveredPeer>{};
  final StreamController<DiscoveredPeer> _peerStream = StreamController<DiscoveredPeer>.broadcast();

  RawDatagramSocket? _socket;
  Timer? _timer;
  bool _running = false;
  Uint8List? _discoveryKey;

  Stream<DiscoveredPeer> get peers => _peerStream.stream;
  List<DiscoveredPeer> get knownPeers => _peers.values.toList(growable: false);

  Future<void> start({bool announce = true}) async {
    if (_running) {
      return;
    }
    _discoveryKey ??= await hkdfDerive(
      ikm: _crypto.vaultKey,
      salt: _crypto.vaultId,
      info: 'trove/discovery/v1',
    );
    try {
      final RawDatagramSocket socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, Protocol.discoveryPort, reuseAddress: true);
      socket.broadcastEnabled = true;
      socket.listen(_onEvent, onError: (Object _) {});
      _socket = socket;
      _running = true;
      if (announce) {
        _announce();
        _timer = Timer.periodic(const Duration(seconds: 5), (_) => _announce());
      }
    } catch (_) {
      // Port busy (another instance) or no network: discovery is optional.
      _running = false;
    }
  }

  /// Send a beacon right now (used when the app comes to the foreground).
  Future<void> announceNow() async {
    if (_discoveryKey == null) {
      _discoveryKey = await hkdfDerive(ikm: _crypto.vaultKey, salt: _crypto.vaultId, info: 'trove/discovery/v1');
    }
    if (!_running) {
      await start(announce: false);
    }
    _announce();
  }

  Future<void> _announce() async {
    final RawDatagramSocket? socket = _socket;
    if (socket == null) {
      return;
    }
    try {
      final Uint8List sealed = await aeadSeal(
        key: _discoveryKey!,
        nonce: randomNonce(),
        plain: jsonPayload(<String, dynamic>{
          'v': Protocol.version,
          'tag': _crypto.publicTag,
          'id': deviceId,
          'n': deviceName,
          'os': platform,
          'p': port,
          't': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      final Uint8List beacon = Uint8List.fromList(<int>[...ascii.encode('TRV1'), ...sealed]);
      // The limited broadcast only leaves through one interface, so a laptop
      // that is on Wi-Fi *and* USB-tethering would never be seen on the second
      // network. Send to every interface's /24 subnet broadcast as well.
      final Set<String> targets = <String>{'255.255.255.255', ...await _subnetBroadcasts()};
      for (final String target in targets) {
        try {
          socket.send(beacon, InternetAddress(target), Protocol.discoveryPort);
        } catch (_) {}
      }
      // Also send to known peer addresses so discovery still works on networks
      // that drop broadcast traffic but allow unicast.
      for (final DiscoveredPeer peer in _peers.values) {
        try {
          socket.send(beacon, InternetAddress(peer.address), Protocol.discoveryPort);
        } catch (_) {}
      }
    } catch (_) {}
  }

  List<String> _broadcastCache = const <String>[];
  DateTime _broadcastCacheAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// /24 broadcast addresses for each IPv4 interface. Dart does not expose the
  /// netmask, so this assumes the very common /24 home-network case; anything
  /// else is still covered by the limited broadcast and by manual peers.
  Future<List<String>> _subnetBroadcasts() async {
    final DateTime now = DateTime.now();
    if (now.difference(_broadcastCacheAt) < const Duration(seconds: 30)) {
      return _broadcastCache;
    }
    final List<String> out = <String>[];
    try {
      for (final NetworkInterface iface in await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      )) {
        for (final InternetAddress addr in iface.addresses) {
          if (addr.isLoopback || addr.address.startsWith('169.254.')) {
            continue;
          }
          final List<String> parts = addr.address.split('.');
          if (parts.length == 4) {
            out.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
          }
        }
      }
    } catch (_) {}
    _broadcastCache = out;
    _broadcastCacheAt = now;
    return out;
  }

  Future<void> _onEvent(RawSocketEvent event) async {
    if (event != RawSocketEvent.read) {
      return;
    }
    final Datagram? datagram = _socket?.receive();
    if (datagram == null || datagram.data.length < 24) {
      return;
    }
    final Uint8List packet = datagram.data;
    if (packet.length < 4 || ascii.decode(packet.sublist(0, 4), allowInvalid: true) != 'TRV1') {
      return;
    }
    try {
      final Uint8List sealed = Uint8List.sublistView(packet, 4);
      final Uint8List plain = await aeadOpen(
        key: _discoveryKey!,
        nonce: Uint8List.sublistView(sealed, 0, aeadNonceLength),
        sealed: Uint8List.sublistView(sealed, aeadNonceLength),
      );
      final Map<String, dynamic> json = decodeJsonObject(utf8.decode(plain));
      if ((json['tag'] as String?) != _crypto.publicTag) {
        return;
      }
      final String id = (json['id'] as String?) ?? '';
      if (id.isEmpty || id == deviceId) {
        return;
      }
      final int peerPort = (json['p'] as num?)?.toInt() ?? Protocol.defaultPort;
      final String address = datagram.address.address;
      final DiscoveredPeer peer = DiscoveredPeer(
        deviceId: id,
        name: (json['n'] as String?) ?? 'Device',
        address: address,
        port: peerPort,
        platform: (json['os'] as String?) ?? 'unknown',
        lastSeen: DateTime.now(),
      );
      final DiscoveredPeer? existing = _peers[id];
      // Avoid spamming listeners with unchanged peers; only notify on first
      // sighting or when the address changed.
      _peers[id] = peer;
      if (existing == null || existing.address != address || existing.port != peerPort) {
        if (!_peerStream.isClosed) {
          _peerStream.add(peer);
        }
        onPeerFound?.call(peer);
      }
    } catch (_) {
      // Not our beacon, wrong vault, or corrupted: ignore silently.
    }
  }

  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _timer = null;
    _socket?.close();
    _socket = null;
  }

  Future<void> dispose() async {
    await stop();
    await _peerStream.close();
  }
}

/// 12 random bytes for a one-shot AEAD nonce.
Uint8List randomNonce() => randomBytes(12);
