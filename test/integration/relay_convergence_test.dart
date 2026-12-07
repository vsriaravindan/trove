import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:trove/src/core/db.dart';
import 'package:trove/src/core/engine.dart';
import 'package:trove/src/core/ids.dart';
import 'package:trove/src/core/models.dart';
import 'package:trove/src/core/secrets.dart';

/// Two real vaults converging through the real Python relay with LAN discovery
/// and direct addresses switched off.
///
/// This is the milestone's actual claim: two devices that cannot reach each
/// other directly still sync, and the relay only ever sees ciphertext.

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 40),
  String label = 'condition',
}) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) {
      fail('Timed out after ${watch.elapsed} waiting for $label');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

class Device {
  Device({required this.engine, required this.root, required this.port});

  final VaultEngine engine;
  final Directory root;
  final int port;

  Future<void> dispose() async {
    try {
      await engine.close();
    } catch (_) {}
    try {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    } catch (_) {}
  }
}

Future<Device> makeDevice({
  required Directory parent,
  required String name,
  required String deviceId,
  required String vaultId,
  required String vaultKey,
  required int port,
}) async {
  final Directory root = Directory('${parent.path}/$name')..createSync(recursive: true);
  final MemorySecretStore store = MemorySecretStore();
  await store.write(
    identityStorageKey(root.path),
    jsonEncode(VaultIdentity(
      vaultId: vaultId,
      vaultKey: vaultKey,
      deviceId: deviceId,
      deviceName: name,
    ).toJson()),
  );
  final VaultEngine engine = await VaultEngine.open(
    root: root,
    secrets: store,
    deviceName: name,
    platform: 'test',
    createIfMissing: false,
  );
  return Device(engine: engine, root: root, port: port);
}

/// Reserve a port by binding and immediately releasing it.
Future<int> freePort() async {
  final ServerSocket probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final int port = probe.port;
  await probe.close();
  return port;
}

void main() {
  late Directory tmpRoot;
  late Process relay;
  late int relayPort;
  late String vaultId;
  late String vaultKey;
  late Device alpha;
  late Device beta;

  setUp(() async {
    tmpRoot = await Directory.systemTemp.createTemp('trove-relay-test-');
    vaultId = base64UrlNoPad(randomBytes(16));
    vaultKey = base64UrlNoPad(randomBytes(32));
    relayPort = await freePort();
    relay = await Process.start(
      'python3',
      <String>['relay/relay.py', '--host', '127.0.0.1', '--port', '$relayPort', '--max-lifetime', '120'],
      workingDirectory: Directory.current.path,
    );
    relay.stdout.drain<void>();
    relay.stderr.drain<void>();
    // Wait for the listening socket instead of sleeping a fixed time.
    final Stopwatch up = Stopwatch()..start();
    while (true) {
      try {
        final Socket probe = await Socket.connect('127.0.0.1', relayPort, timeout: const Duration(milliseconds: 300));
        probe.destroy();
        break;
      } catch (_) {
        if (up.elapsed > const Duration(seconds: 15)) {
          fail('relay did not start on port $relayPort');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  tearDown(() async {
    try {
      await alpha.dispose();
    } catch (_) {}
    try {
      await beta.dispose();
    } catch (_) {}
    relay.kill();
    await relay.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    try {
      if (await tmpRoot.exists()) {
        await tmpRoot.delete(recursive: true);
      }
    } catch (_) {}
  });

  Future<void> connectViaRelay() async {
    final int alphaPort = await freePort();
    final int betaPort = await freePort();
    alpha = await makeDevice(
      parent: tmpRoot,
      name: 'alpha',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: alphaPort,
    );
    beta = await makeDevice(
      parent: tmpRoot,
      name: 'beta',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: betaPort,
    );
    final String relayEndpoint = '127.0.0.1:$relayPort';
    // No discovery, and no direct peer address: the relay is the only route.
    await alpha.engine.startSync(
      lanDiscovery: false,
      listenPort: alphaPort,
      relayEndpoint: relayEndpoint,
    );
    await beta.engine.startSync(
      lanDiscovery: false,
      listenPort: betaPort,
      relayEndpoint: relayEndpoint,
    );
    // Let both managers register on the relay.
    await Future<void>.delayed(const Duration(seconds: 3));
    await alpha.engine.sync!.syncNow();
    await beta.engine.sync!.syncNow();
  }

  test('two devices converge through the relay with discovery disabled', () async {
    await connectViaRelay();
    final String collectionId = alpha.engine.defaultCollection!.id;

    final TroveItem fromAlpha = await alpha.engine.addText(
      collectionId: collectionId,
      text: 'hello across the internet',
    );
    await waitFor(
      () => beta.engine.db.item(fromAlpha.id) != null,
      label: 'beta receives alpha text via relay',
    );
    expect(beta.engine.db.item(fromAlpha.id)!.body, 'hello across the internet');

    final TroveItem fromBeta = await beta.engine.addText(
      collectionId: collectionId,
      text: 'reply from the other network',
    );
    await waitFor(
      () => alpha.engine.db.item(fromBeta.id) != null,
      label: 'alpha receives beta text via relay',
    );
    expect(alpha.engine.db.item(fromBeta.id)!.body, 'reply from the other network');
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('the peer is actually marked as relayed, not direct', () async {
    await connectViaRelay();
    await waitFor(
      () => alpha.engine.sync!.isRelayed(beta.engine.deviceId) || beta.engine.sync!.isRelayed(alpha.engine.deviceId),
      label: 'one side records a relayed session',
    );
    final List<PeerRecord> peers = alpha.engine.db.peers();
    expect(peers, hasLength(1));
    expect(
      peers.first.lastAddress,
      isNot(contains('$relayPort')),
      reason: 'the relay address must not be stored as a direct peer address',
    );
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('no relay configured means no relay traffic', () async {
    final int alphaPort = await freePort();
    final int betaPort = await freePort();
    alpha = await makeDevice(
      parent: tmpRoot,
      name: 'alpha',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: alphaPort,
    );
    beta = await makeDevice(
      parent: tmpRoot,
      name: 'beta',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: betaPort,
    );
    await alpha.engine.startSync(lanDiscovery: false, listenPort: alphaPort);
    await beta.engine.startSync(lanDiscovery: false, listenPort: betaPort);
    await alpha.engine.sync!.syncNow();
    await beta.engine.sync!.syncNow();
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(alpha.engine.sync!.config.relayUsable, isFalse);
    expect(alpha.engine.db.peers(), isEmpty, reason: 'nothing is reachable without a route');
  }, timeout: const Timeout(Duration(seconds: 120)));
}
