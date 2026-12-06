import 'dart:async';
import 'dart:io';

import '../core/blobs.dart';
import '../core/crypto.dart';
import '../core/db.dart';
import '../core/hlc.dart';
import '../core/models.dart';
import '../core/notifier.dart';
import 'channel.dart';
import 'discovery.dart';
import 'protocol.dart';
import 'session.dart';

/// Mutable, user-facing sync configuration (persisted by AppSettings).
class SyncConfig {
  SyncConfig({
    this.enabled = true,
    this.lanDiscovery = true,
    this.listenPort = Protocol.defaultPort,
    this.manualPeers = const <String>[],
    this.background = false,
  });

  bool enabled;
  bool lanDiscovery;
  int listenPort;

  /// Manually entered endpoints, `host:port` or bare `host`. Used for Tailscale
  /// MagicDNS names, static LAN addresses, or networks that block broadcast.
  List<String> manualPeers;
  bool background;

  SyncConfig copy() => SyncConfig(
        enabled: enabled,
        lanDiscovery: lanDiscovery,
        listenPort: listenPort,
        manualPeers: List<String>.of(manualPeers),
        background: background,
      );
}

/// Owns the network side of Trove: listens for peers, dials the ones it knows,
/// keeps at most one live session per peer, and exposes a status snapshot for
/// the UI.
///
/// Concurrency notes:
///  * Both devices dial each other. When a second session for the same peer
///    appears, the deterministic rule "the device with the smaller id keeps
///    its outbound connection" means both sides agree on which socket survives.
///  * Every session is symmetric and idempotent, so a duplicate that is closed
///    a moment later causes no data problems.
class SyncManager {
  SyncManager({
    required this.db,
    required this.blobs,
    required this.crypto,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required SyncConfig config,
    this.onItemsApplied,
    this.onRemoteHlc,
    this.onEvent,
  }) : _config = config;

  final VaultDb db;
  final BlobStore blobs;
  final VaultCrypto crypto;
  final String deviceId;
  final String deviceName;
  final String platform;
  final void Function(List<TroveItem> items)? onItemsApplied;
  final void Function(Hlc hlc)? onRemoteHlc;
  final void Function(String message)? onEvent;

  final TroveNotifier<SyncStatus> status = TroveNotifier<SyncStatus>(const SyncStatus());

  SyncConfig _config;
  ServerSocket? _server;
  DiscoveryService? _discovery;
  Timer? _redialTimer;
  final Map<String, _LiveSession> _live = <String, _LiveSession>{};
  final Set<String> _dialing = <String>{};
  final Map<String, DateTime> _nextAttempt = <String, DateTime>{};
  final Map<String, int> _backoff = <String, int>{};
  bool _started = false;
  bool _disposed = false;
  int _actualPort = Protocol.defaultPort;

  SyncConfig get config => _config;
  int get port => _actualPort;
  List<DiscoveredPeer> get discoveredPeers => _discovery?.knownPeers ?? const <DiscoveredPeer>[];

  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;
    if (!_config.enabled) {
      _publish();
      return;
    }
    await _bindServer();
    if (_config.lanDiscovery) {
      await _startDiscovery();
    }
    _redialTimer = Timer.periodic(const Duration(seconds: 12), (_) => _periodicDial());
    _periodicDial();
    _publish();
  }

  Future<void> stop() async {
    _started = false;
    _redialTimer?.cancel();
    _redialTimer = null;
    await _discovery?.stop();
    for (final _LiveSession live in List<_LiveSession>.of(_live.values)) {
      await live.session.close();
    }
    _live.clear();
    await _server?.close();
    _server = null;
    status.value = const SyncStatus();
  }

  Future<void> applyConfig(SyncConfig config) async {
    final SyncConfig previous = _config;
    _config = config;
    if (!config.enabled) {
      await stop();
      _started = true;
      _publish();
      return;
    }
    if (config.listenPort != previous.listenPort) {
      await _server?.close();
      _server = null;
      await _bindServer();
    }
    if (config.lanDiscovery != previous.lanDiscovery) {
      if (config.lanDiscovery) {
        await _startDiscovery();
      } else {
        await _discovery?.stop();
      }
    }
    _periodicDial();
    _publish();
  }

  Future<void> _bindServer() async {
    int candidate = _config.listenPort;
    for (int attempt = 0; attempt < 10; attempt++) {
      try {
        _server = await ServerSocket.bind(InternetAddress.anyIPv4, candidate, shared: false);
        _actualPort = candidate;
        _server!.listen(_onIncoming, onError: (Object _) {});
        return;
      } catch (_) {
        candidate++;
      }
    }
    onEvent?.call('Could not open a sync port (tried ${_config.listenPort}..${candidate - 1}).');
  }

  Future<void> _startDiscovery() async {
    if (_discovery != null) {
      return;
    }
    final DiscoveryService discovery = DiscoveryService(
      crypto: crypto,
      deviceId: deviceId,
      deviceName: deviceName,
      platform: platform,
      port: _actualPort,
      onPeerFound: (DiscoveredPeer peer) {
        unawaited(_dialEndpoint(peer.address, peer.port, expectDeviceId: peer.deviceId));
      },
    );
    await discovery.start();
    _discovery = discovery;
  }

  void _onIncoming(Socket socket) {
    unawaited(_accept(socket));
  }

  Future<void> _accept(Socket socket) async {
    try {
      final SecureChannel channel = await SecureChannel.accept(
        socket: socket,
        crypto: crypto,
        me: LocalHello(deviceId: deviceId, deviceName: deviceName, platform: platform, vaultTag: crypto.publicTag, listenPort: _config.listenPort),
      );
      await _register(channel, outbound: false, endpoint: socket.remoteAddress.address);
    } catch (_) {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  Future<void> _register(SecureChannel channel, {required bool outbound, required String endpoint}) async {
    final String peerId = channel.remote.deviceId;
    db.touchDevice(peerId);
    db.savePeer(
      deviceId: peerId,
      name: channel.remote.deviceName,
      platform: channel.remote.platform,
      lastSyncAt: DateTime.now().millisecondsSinceEpoch,
      lastAddress: endpoint,
    );

    final _LiveSession? existing = _live[peerId];
    if (existing != null) {
      // Both sides dialled at the same time. Keep the connection opened by the
      // device with the smaller id, so both ends discard the same one.
      final bool keepOutbound = deviceId.compareTo(peerId) < 0;
      final bool newWins = outbound == keepOutbound;
      if (!newWins) {
        await channel.close();
        return;
      }
      await existing.session.close();
      _live.remove(peerId);
    }

    final SyncSession session = SyncSession(
      channel: channel,
      db: db,
      blobs: blobs,
      crypto: crypto,
      selfDeviceId: deviceId,
      onRemoteHlc: (Hlc hlc) => onRemoteHlc?.call(hlc),
      onItemApplied: (List<TroveItem> items) => onItemsApplied?.call(items),
      onStats: (SyncSessionStats stats) => _publishSessionStats(peerId, stats),
    );
    _live[peerId] = _LiveSession(session: session, outbound: outbound);
    _backoff[peerId] = 2;
    _publish();

    unawaited(session.run().whenComplete(() {
      try {
        _live.remove(peerId);
        _nextAttempt[peerId] = DateTime.now().add(Duration(seconds: _backoff[peerId] ?? 5));
        _backoff[peerId] = ((_backoff[peerId] ?? 5) * 2).clamp(5, 60);
        _publish();
      } catch (_) {
        // The vault was closed while this session was shutting down.
      }
    }));
  }

  final Map<String, SyncSessionStats> _stats = <String, SyncSessionStats>{};

  void _publishSessionStats(String peerId, SyncSessionStats stats) {
    if (_disposed) {
      return;
    }
    _stats[peerId] = stats;
    _publish();
  }

  /// Called by the app when local data changed: push deltas immediately so the
  /// other device updates while you watch.
  void notifyLocalChange() {
    for (final _LiveSession live in _live.values) {
      live.session.notifyLocalChange();
    }
  }

  Future<void> syncNow() async {
    _nextAttempt.clear();
    await _periodicDial();
  }

  Future<void> _periodicDial() async {
    if (!_started || !_config.enabled) {
      return;
    }
    final DateTime now = DateTime.now();
    final Set<String> targets = <String>{};

    for (final PeerRecord record in db.peers()) {
      if (_live.containsKey(record.deviceId) || _dialing.contains(record.deviceId)) {
        continue;
      }
      final DateTime? next = _nextAttempt[record.deviceId];
      if (next != null && next.isAfter(now)) {
        continue;
      }
      targets.add(record.deviceId);
      for (final _Candidate candidate in _candidatesFor(record)) {
        unawaited(_dialEndpoint(candidate.host, candidate.port, expectDeviceId: record.deviceId));
      }
    }

    // Endpoints the user entered manually, even for devices we have not seen.
    for (final String entry in _config.manualPeers) {
      final _Candidate? candidate = _Candidate.parse(entry);
      if (candidate == null) {
        continue;
      }
      final bool covered = db.peers().any((PeerRecord r) =>
          r.lastAddress == entry || r.manualAddresses.contains(entry));
      if (!covered) {
        unawaited(_dialEndpoint(candidate.host, candidate.port));
      }
    }

    if (_discovery == null && _config.lanDiscovery && _started) {
      unawaited(_startDiscovery());
    }
  }

  List<_Candidate> _candidatesFor(PeerRecord record) {
    final List<_Candidate> out = <_Candidate>[];
    void add(String? raw) {
      final _Candidate? candidate = _Candidate.parse(raw);
      if (candidate == null) {
        return;
      }
      if (out.any((_Candidate c) => c.host == candidate.host && c.port == candidate.port)) {
        return;
      }
      out.add(candidate);
    }

    // Freshest LAN address from discovery first: cheapest and fastest.
    if (_discovery != null) {
      for (final DiscoveredPeer peer in _discovery!.knownPeers) {
        if (peer.deviceId == record.deviceId) {
          add('${peer.address}:${peer.port}');
        }
      }
    }
    add(record.lastAddress);
    for (final String address in record.manualAddresses) {
      add(address);
    }
    for (final String address in _config.manualPeers) {
      add(address);
    }
    return out;
  }

  Future<void> _dialEndpoint(String host, int port, {String? expectDeviceId}) async {
    final String key = '$host:$port';
    if (_dialing.contains(key)) {
      return;
    }
    if (expectDeviceId != null && _live.containsKey(expectDeviceId)) {
      return;
    }
    _dialing.add(key);
    try {
      final SecureChannel channel = await SecureChannel.connect(
        host: host,
        port: port,
        crypto: crypto,
        me: LocalHello(deviceId: deviceId, deviceName: deviceName, platform: platform, vaultTag: crypto.publicTag, listenPort: _config.listenPort),
      );
      if (expectDeviceId != null && channel.remote.deviceId != expectDeviceId) {
        // Someone else's vault answered on that address.
        await channel.close();
        return;
      }
      await _register(channel, outbound: true, endpoint: '$host:$port');
    } catch (_) {
      // Unreachable, wrong vault, or asleep: retried on the next cycle.
    } finally {
      _dialing.remove(key);
    }
  }

  void _publish() {
    if (_disposed) {
      return;
    }
    try {
      _publishUnsafe();
    } catch (_) {
      // Database closed during shutdown: nothing left to publish.
    }
  }

  void _publishUnsafe() {
    final List<PeerStatus> peers = <PeerStatus>[];
    final Map<String, DeviceInfo> devices = <String, DeviceInfo>{for (final DeviceInfo d in db.devices()) d.id: d};
    for (final PeerRecord record in db.peers()) {
      final _LiveSession? live = _live[record.deviceId];
      final SyncSessionStats stats = _stats[record.deviceId] ?? const SyncSessionStats();
      final DeviceInfo? device = devices[record.deviceId];
      peers.add(PeerStatus(
        deviceId: record.deviceId,
        name: live?.session.channel.remote.deviceName ?? record.name.ifEmpty(device?.name ?? 'Device'),
        platform: live?.session.channel.remote.platform ?? record.platform,
        connected: live != null,
        address: record.lastAddress,
        lastSyncAt: record.lastSyncAt == 0 ? null : DateTime.fromMillisecondsSinceEpoch(record.lastSyncAt),
        itemsIn: stats.itemsIn,
        itemsOut: stats.itemsOut,
      ));
    }
    status.value = SyncStatus(
      running: _started && _config.enabled,
      peers: peers,
      lastSyncAt: status.value.lastSyncAt,
    );
  }

  /// Close one peer's connection (used by "disconnect" in settings).
  Future<void> disconnect(String peerDeviceId) async {
    final _LiveSession? live = _live.remove(peerDeviceId);
    await live?.session.close();
    _publish();
  }

  Future<void> dispose() async {
    _disposed = true;
    await stop();
    await _discovery?.dispose();
    _discovery = null;
    status.dispose();
  }
}

class _LiveSession {
  _LiveSession({required this.session, required this.outbound});
  final SyncSession session;
  final bool outbound;
}

class _Candidate {
  const _Candidate(this.host, this.port);

  final String host;
  final int port;

  static _Candidate? parse(String? raw) {
    if (raw == null) {
      return null;
    }
    String value = raw.trim();
    if (value.isEmpty) {
      return null;
    }
    int port = Protocol.defaultPort;
    final int colon = value.lastIndexOf(':');
    if (colon > 0 && colon < value.length - 1) {
      final String portPart = value.substring(colon + 1);
      final int? parsed = int.tryParse(portPart);
      if (parsed != null && parsed > 0 && parsed < 65536) {
        port = parsed;
        value = value.substring(0, colon);
      }
    }
    // Tolerate bracketed IPv6 and strip a scheme if the user pasted a URL.
    value = value.replaceAll(RegExp(r'^https?://'), '');
    if (value.startsWith('[') && value.contains(']')) {
      value = value.substring(1, value.indexOf(']'));
    }
    value = value.split('/').first;
    if (value.isEmpty) {
      return null;
    }
    return _Candidate(value, port);
  }
}

extension _StringIfEmpty on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
