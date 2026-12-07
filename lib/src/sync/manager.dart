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
import 'relay_client.dart';
import 'session.dart';

/// Mutable, user-facing sync configuration (persisted by AppSettings).
class SyncConfig {
  SyncConfig({
    this.enabled = true,
    this.lanDiscovery = true,
    this.listenPort = Protocol.defaultPort,
    this.manualPeers = const <String>[],
    this.background = false,
    this.relayEndpoint,
    this.relayPort = Protocol.defaultPort,
    this.relayEnabled = true,
    this.relayTls = false,
  });

  bool enabled;
  bool lanDiscovery;
  int listenPort;

  /// Manually entered endpoints, `host:port` or bare `host`. Used for Tailscale
  /// MagicDNS names, static LAN addresses, or networks that block broadcast.
  List<String> manualPeers;
  bool background;

  /// Host (or `host:port`) of a blind relay. Null or empty means no relay, so
  /// an unconfigured install behaves exactly as it did before.
  String? relayEndpoint;
  int relayPort;

  /// Lets the user keep a relay address saved but switched off.
  bool relayEnabled;

  /// Wrap the relay connection in TLS. Only needed when the relay is reached
  /// over the public internet with a real certificate; the payload is sealed
  /// above the transport either way.
  bool relayTls;

  /// True when a relay dial can actually be attempted.
  bool get relayUsable => relayEnabled && (relayEndpoint?.trim().isNotEmpty ?? false);

  /// Relay socket address, with the `host:port` form the user typed honoured.
  (String, int)? get relayTarget {
    final String raw = (relayEndpoint ?? '').trim();
    if (raw.isEmpty) {
      return null;
    }
    final int colon = raw.lastIndexOf(':');
    if (colon > 0 && colon < raw.length - 1) {
      final int? port = int.tryParse(raw.substring(colon + 1));
      if (port != null && port > 0 && port < 65536) {
        return (raw.substring(0, colon), port);
      }
    }
    return (raw, relayPort);
  }

  SyncConfig copy() => SyncConfig(
        enabled: enabled,
        lanDiscovery: lanDiscovery,
        listenPort: listenPort,
        manualPeers: List<String>.of(manualPeers),
        background: background,
        relayEndpoint: relayEndpoint,
        relayPort: relayPort,
        relayEnabled: relayEnabled,
        relayTls: relayTls,
      );
}

/// Ordered `host:port` candidates to try for one peer.
///
/// Cheap-and-likely wins: a live discovery beacon, then wherever the peer was
/// last reached, then addresses this peer was paired with, then the user's
/// manual list, and only then the relay. The relay is last on purpose — it is
/// a detour through a third party, so it is the fallback, never the default.
/// Duplicates are dropped so no address is dialled twice in one pass.
List<String> orderCandidates({
  Iterable<String> discovered = const <String>[],
  String? lastAddress,
  Iterable<String> peerManual = const <String>[],
  Iterable<String> userManual = const <String>[],
  String? relay,
}) {
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  void add(String? raw) {
    final String value = (raw ?? '').trim();
    if (value.isEmpty || !seen.add(value)) {
      return;
    }
    out.add(value);
  }

  for (final String endpoint in discovered) {
    add(endpoint);
  }
  add(lastAddress);
  for (final String endpoint in peerManual) {
    add(endpoint);
  }
  for (final String endpoint in userManual) {
    add(endpoint);
  }
  add(relay);
  return out;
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

  /// Device ids that failed at least one direct dial since their last
  /// connection. Only these are allowed to spend a relay slot, so a healthy
  /// LAN peer never gets routed through a third party.
  final Set<String> _directFailed = <String>{};
  bool _unboundRelayDialing = false;

  /// Device ids whose relay dial is already in flight. A relay connection is a
  /// slot on a shared box, so exactly one attempt per peer at a time.
  final Set<String> _relayDialing = <String>{};

  /// Peers we currently reach only through the relay, so the UI can say so
  /// instead of showing a misleading LAN address.
  final Set<String> _relayed = <String>{};

  bool _started = false;
  bool _disposed = false;
  int _actualPort = Protocol.defaultPort;
  String _addressSignature = '';
  Timer? _addressWatch;

  SyncConfig get config => _config;
  int get port => _actualPort;
  List<DiscoveredPeer> get discoveredPeers => _discovery?.knownPeers ?? const <DiscoveredPeer>[];

  /// True when this peer's live connection goes through the relay.
  bool isRelayed(String peerDeviceId) => _relayed.contains(peerDeviceId);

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
    _startAddressWatch();
    _periodicDial();
    _publish();
  }

  Future<void> stop() async {
    _started = false;
    _redialTimer?.cancel();
    _redialTimer = null;
    _addressWatch?.cancel();
    _addressWatch = null;
    _addressSignature = '';
    _directFailed.clear();
    _relayed.clear();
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
    // A new relay address (or a change from LAN-only) should not wait for the
    // next backoff window before it is tried.
    if (config.relayEndpoint != previous.relayEndpoint ||
        config.relayPort != previous.relayPort ||
        config.relayEnabled != previous.relayEnabled) {
      _nextAttempt.clear();
    }
    if (!config.lanDiscovery) {
      // Discovery peers from a previous network are stale; do not keep dialling
      // addresses that may now belong to someone else.
      await _discovery?.stop();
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

  Future<void> _register(
    SecureChannel channel, {
    required bool outbound,
    required String endpoint,
    bool viaRelay = false,
  }) async {
    final String peerId = channel.remote.deviceId;
    db.touchDevice(peerId);
    db.savePeer(
      deviceId: peerId,
      name: channel.remote.deviceName,
      platform: channel.remote.platform,
      lastSyncAt: DateTime.now().millisecondsSinceEpoch,
      // A relayed endpoint is not somewhere a future direct dial can succeed,
      // so it must not overwrite the last LAN address this peer was reached at.
      lastAddress: viaRelay ? null : endpoint,
    );

    final _LiveSession? existing = _live[peerId];
    if (existing != null) {
      // Two sessions for one peer: decide which survives, identically on both
      // ends, or one side closes the socket the other is still using.
      //
      //  * A direct connection always beats a relayed one. The relay is a
      //    detour; drop it the moment the LAN works again.
      //  * Direct vs direct: both devices dialled at once, so keep the one
      //    opened by the smaller id — that rule is symmetric by construction.
      //  * Relay vs relay: the relay decided who pairs with whom, so that rule
      //    says nothing. Keep whichever session is already running (it may
      //    already hold cursors) and drop the newcomer, on both sides.
      final bool newWins;
      if (existing.viaRelay != viaRelay) {
        newWins = !viaRelay;
      } else if (viaRelay) {
        newWins = false;
      } else {
        newWins = outbound == (deviceId.compareTo(peerId) < 0);
      }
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
    _live[peerId] = _LiveSession(session: session, outbound: outbound, viaRelay: viaRelay);
    _backoff[peerId] = 2;
    _publish();

    unawaited(session.run().whenComplete(() {
      try {
        _live.remove(peerId);
        _relayed.remove(peerId);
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
        if (candidate.viaRelay) {
          // Not plain TCP: the relay needs its registration preamble first.
          unawaited(_dialViaRelay(record.deviceId));
        } else {
          unawaited(_dialEndpoint(candidate.host, candidate.port, expectDeviceId: record.deviceId));
        }
      }
    }

    // A relayed vault has no address to dial for a device it has never met —
    // a phone that paired by QR and then changed networks knows the sibling's
    // id but has no route to it. In that case open one relay slot so the peer
    // can pair with us, regardless of whether a peer row exists yet.
    if (targets.isEmpty && _config.relayUsable && db.peers().isEmpty) {
      unawaited(_dialViaRelayUnbound());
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
    final List<String> discovered = <String>[];
    if (_discovery != null) {
      for (final DiscoveredPeer peer in _discovery!.knownPeers) {
        if (peer.deviceId == record.deviceId) {
          discovered.add('${peer.address}:${peer.port}');
        }
      }
    }
    final String? relay = _relayTargetFor(record.deviceId);
    final List<String> ordered = orderCandidates(
      discovered: discovered,
      lastAddress: record.lastAddress,
      peerManual: record.manualAddresses,
      userManual: _config.manualPeers,
      relay: relay,
    );
    final List<_Candidate> out = <_Candidate>[];
    for (final String endpoint in ordered) {
      final _Candidate? candidate = _Candidate.parse(endpoint);
      if (candidate == null) {
        continue;
      }
      // The relay endpoint is flagged rather than filtered out, so one list
      // carries the whole preference order the tests pin down.
      out.add(endpoint == relay ? _Candidate(candidate.host, candidate.port, viaRelay: true) : candidate);
    }
    return out;
  }

  /// Relay endpoint for this peer, or null when the relay must not be used.
  ///
  /// Null unless a relay is configured and enabled, and this peer has no live
  /// connection. When the peer has a direct address that has already failed we
  /// go to the relay; when it has no direct address at all — a freshly joined
  /// device on another network — the relay is the only route, so it must be
  /// tried without waiting for a failure that can never happen.
  String? _relayTargetFor(String peerDeviceId) {
    if (!_config.relayUsable) {
      return null;
    }
    final (String, int)? target = _config.relayTarget;
    if (target == null) {
      return null;
    }
    final bool noDirectRoute = _directCandidatesFor(peerDeviceId).isEmpty;
    if (!noDirectRoute && !_directFailed.contains(peerDeviceId)) {
      return null;
    }
    return '${target.$1}:${target.$2}';
  }

  /// Direct (non-relay) endpoints known for a peer.
  List<String> _directCandidatesFor(String peerDeviceId) {
    final List<String> discovered = <String>[];
    if (_discovery != null) {
      for (final DiscoveredPeer peer in _discovery!.knownPeers) {
        if (peer.deviceId == peerDeviceId) {
          discovered.add('${peer.address}:${peer.port}');
        }
      }
    }
    final PeerRecord? record =
        db.peers().where((PeerRecord r) => r.deviceId == peerDeviceId).firstOrNull;
    final List<String> ordered = orderCandidates(
      discovered: discovered,
      lastAddress: record?.lastAddress ?? '',
      peerManual: record?.manualAddresses ?? const <String>[],
      userManual: _config.manualPeers,
      relay: null,
    );
    return ordered;
  }

  /// Watch the machine's own addresses; when they change, drop the stale state
  /// and redial immediately.
  ///
  /// Dart has no interface-change callback in `dart:io` and we will not take a
  /// plugin for it, so this polls. Five seconds is the most a phone hotspot
  /// switch costs the user, and the work is a single `NetworkInterface.list()`.
  void _startAddressWatch() {
    _addressWatch?.cancel();
    _addressWatch = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(_checkAddresses()));
  }

  Future<void> _checkAddresses() async {
    if (!_started || !_config.enabled || _disposed) {
      return;
    }
    final String signature = await _currentAddressSignature();
    if (signature.isEmpty) {
      // Transient failure enumerating interfaces: not evidence of a change.
      return;
    }
    if (_addressSignature.isEmpty) {
      _addressSignature = signature;
      return;
    }
    if (signature == _addressSignature) {
      return;
    }
    _addressSignature = signature;
    await onNetworkChanged();
  }

  static Future<String> _currentAddressSignature() async {
    try {
      final List<String> addresses = <String>[];
      for (final NetworkInterface iface in await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      )) {
        for (final InternetAddress address in iface.addresses) {
          if (!address.isLoopback) {
            addresses.add(address.address);
          }
        }
      }
      addresses.sort();
      return addresses.join(',');
    } catch (_) {
      return '';
    }
  }

  /// Called when the network changed (Wi-Fi switch, hotspot, VPN, sleep/wake).
  ///
  /// Drops dead sessions so they get redialled instead of sitting half-open,
  /// clears the backoff so recovery is immediate rather than after minutes,
  /// re-announces, and dials every known address rather than only the last one.
  Future<void> onNetworkChanged() async {
    if (!_started || !_config.enabled) {
      return;
    }
    _nextAttempt.clear();
    _backoff.clear();
    // A direct failure recorded on the old network says nothing about this one.
    _directFailed.clear();

    for (final _LiveSession live in List<_LiveSession>.of(_live.values)) {
      if (!live.session.channel.isClosed) {
        continue;
      }
      _live.remove(live.session.channel.remote.deviceId);
    }

    if (_config.lanDiscovery) {
      if (_discovery == null) {
        await _startDiscovery();
      } else {
        await _discovery!.announceNow();
      }
    }
    _publish();
    await _periodicDial();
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
      if (expectDeviceId != null) {
        _directFailed.remove(expectDeviceId);
      }
      await _register(channel, outbound: true, endpoint: '$host:$port');
    } catch (_) {
      // Unreachable, wrong vault, or asleep. Recorded so the relay path knows
      // the direct route for this peer did not work.
      if (expectDeviceId != null) {
        _directFailed.add(expectDeviceId);
      }
    } finally {
      _dialing.remove(key);
    }
  }

  /// Dial a peer through the relay.
  ///
  /// The relay hands back a socket and then stops caring: the X25519 handshake
  /// and every frame after it are sealed end to end, exactly as over a direct
  /// connection. Nothing here reads or writes a relay-level frame, so the relay
  /// stays blind.
  Future<void> _dialViaRelay(String peerDeviceId) async {
    final (String, int)? target = _config.relayTarget;
    if (target == null || !_config.relayUsable) {
      return;
    }
    // Never spend a relay slot on a peer that is already connected.
    if (_live.containsKey(peerDeviceId) || _relayDialing.contains(peerDeviceId)) {
      return;
    }
    _relayDialing.add(peerDeviceId);
    try {
      final RelayConnection relayed = await RelayClient.connect(
        host: target.$1,
        port: target.$2,
        vaultTag: crypto.publicTag,
        useTls: _config.relayTls,
        // Bounded: we only hold a relay slot while waiting for this one peer.
        timeout: const Duration(seconds: 25),
      );
      // The relay assigns the role by arrival order; both ends obey it.
      final SecureChannel channel = await SecureChannel.overSocket(
        transport: RelayTransport(relayed),
        crypto: crypto,
        me: LocalHello(deviceId: deviceId, deviceName: deviceName, platform: platform, vaultTag: crypto.publicTag, listenPort: _config.listenPort),
        asClient: relayed.isClient,
      );
      if (channel.remote.deviceId != peerDeviceId) {
        // The relay paired us with someone else's vault, or a stale slot.
        await channel.close();
        return;
      }
      _directFailed.remove(peerDeviceId);
      _relayed.add(peerDeviceId);
      await _register(channel, outbound: true, endpoint: '${target.$1}:${target.$2}', viaRelay: true);
    } catch (_) {
      // Relay down, at capacity, or the peer did not show up: retried later.
    } finally {
      _relayDialing.remove(peerDeviceId);
    }
  }

  /// Open one relay slot when this vault knows no peer at all.
  ///
  /// The relay pairs by vault tag, so whichever sibling turns up becomes the
  /// remote. The resulting session is adopted through the normal registration
  /// path; the tag is the only thing both sides must agree on, and they already
  /// share the vault key that derives it.
  Future<void> _dialViaRelayUnbound() async {
    if (_unboundRelayDialing || _live.isNotEmpty) {
      return;
    }
    final (String, int)? target = _config.relayTarget;
    if (target == null || !_config.relayUsable) {
      return;
    }
    _unboundRelayDialing = true;
    try {
      final RelayConnection relayed = await RelayClient.connect(
        host: target.$1,
        port: target.$2,
        vaultTag: crypto.publicTag,
        useTls: _config.relayTls,
        timeout: const Duration(seconds: 30),
      );
      final SecureChannel channel = await SecureChannel.overSocket(
        transport: RelayTransport(relayed),
        crypto: crypto,
        me: LocalHello(
          deviceId: deviceId,
          deviceName: deviceName,
          platform: platform,
          vaultTag: crypto.publicTag,
          listenPort: _config.listenPort,
        ),
        // Both ends emerge from the relay as diallers, so "I dialled therefore
        // I am the client" makes BOTH sides client and the handshake stalls on
        // HELLO/HELLO. The relay alone knows arrival order, so it assigns the
        // role and we simply obey it.
        asClient: relayed.isClient,
      );
      // Record that this peer is reachable only through the relay, so the UI
      // and the dial scheduler both know a direct route does not exist.
      _relayed.add(channel.remote.deviceId);
      await _register(channel, outbound: true, endpoint: '${target.$1}:${target.$2}', viaRelay: true);
    } catch (e, st) {
      // Nobody on the relay yet; try again next tick.
      onEvent?.call('relay unbound dial failed: $e');
      if (Platform.environment['TROVE_RELAY_DEBUG'] == '1') {
        print('relay unbound dial failed: $e\n$st');
      }
    } finally {
      _unboundRelayDialing = false;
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
  _LiveSession({required this.session, required this.outbound, required this.viaRelay});
  final SyncSession session;
  final bool outbound;

  /// True when this peer is reached through the relay rather than directly.
  final bool viaRelay;
}

class _Candidate {
  const _Candidate(this.host, this.port, {this.viaRelay = false});

  final String host;
  final int port;

  /// Set when this endpoint is the relay rather than a direct host, so the
  /// caller must use the relay preamble and not a bare socket connect.
  final bool viaRelay;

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