import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:trove/src/core/db.dart';
import 'package:trove/src/core/engine.dart';
import 'package:trove/src/core/ids.dart';
import 'package:trove/src/core/models.dart';
import 'package:trove/src/core/secrets.dart';

/// End-to-end sync tests with two real vaults, real SQLite files, real blob
/// files and a real TCP connection over loopback. Nothing is mocked: if these
/// pass, the dangerous parts (handshake, delta protocol, LWW merge, blob
/// transfer) actually work together.

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 25),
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
  Device({
    required this.engine,
    required this.root,
    required this.name,
    required this.port,
  });

  final VaultEngine engine;
  final Directory root;
  final String name;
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
    // The engine scopes the stored identity by vault path, so the seeding must
    // use the same key the engine will look up.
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
  return Device(engine: engine, root: root, name: name, port: port);
}

void main() {
  late Directory tmpRoot;
  late String vaultId;
  late String vaultKey;
  late Device alpha;
  late Device beta;
  int portBase = 47300;

  setUp(() async {
    tmpRoot = await Directory.systemTemp.createTemp('trove-sync-test-');
    vaultId = base64UrlNoPad(randomBytes(16));
    vaultKey = base64UrlNoPad(randomBytes(32));
    portBase += 3;
  });

  tearDown(() async {
    try {
      await alpha.dispose();
    } catch (_) {}
    try {
      await beta.dispose();
    } catch (_) {}
    try {
      if (await tmpRoot.exists()) {
        await tmpRoot.delete(recursive: true);
      }
    } catch (_) {}
  });

  Future<void> connect() async {
    alpha = await makeDevice(
      parent: tmpRoot,
      name: 'alpha',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: portBase,
    );
    beta = await makeDevice(
      parent: tmpRoot,
      name: 'beta',
      deviceId: uuidv7(),
      vaultId: vaultId,
      vaultKey: vaultKey,
      port: portBase + 1,
    );
    await alpha.engine.startSync(
      lanDiscovery: false,
      listenPort: portBase,
      manualPeers: <String>['127.0.0.1:${portBase + 1}'],
    );
    await beta.engine.startSync(
      lanDiscovery: false,
      listenPort: portBase + 1,
      manualPeers: <String>['127.0.0.1:$portBase'],
    );
  }

  test('both devices agree on the deterministic default collection', () async {
    await connect();
    final String? a = alpha.engine.defaultCollection?.id;
    final String? b = beta.engine.defaultCollection?.id;
    expect(a, isNotNull);
    expect(a, equals(b));
    expect(alpha.engine.defaultCollection?.name, 'Notes to Self');
    expect(beta.engine.db.collections().length, 1, reason: 'no duplicate collections before syncing');
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('text messages converge in both directions', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    final TroveItem fromAlpha = await alpha.engine.addText(collectionId: collectionId, text: 'hello from the laptop');
    await waitFor(
      () => beta.engine.db.item(fromAlpha.id) != null,
      label: 'beta receives alpha text',
    );
    expect(beta.engine.db.item(fromAlpha.id)!.body, 'hello from the laptop');

    final TroveItem fromBeta = await beta.engine.addText(collectionId: collectionId, text: 'reply from the phone');
    await waitFor(
      () => alpha.engine.db.item(fromBeta.id) != null,
      label: 'alpha receives beta text',
    );
    expect(alpha.engine.db.item(fromBeta.id)!.body, 'reply from the phone');

    // And the replies are on the right author.
    expect(beta.engine.db.item(fromAlpha.id)!.authorDevice, alpha.engine.deviceId);
    expect(alpha.engine.db.item(fromBeta.id)!.authorDevice, beta.engine.deviceId);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('attachments transfer and decrypt to identical bytes', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    // 1.5 MiB of pseudo-random data crosses the 512 KiB chunk boundary.
    final Random random = Random(7);
    final Uint8List payload = Uint8List.fromList(List<int>.generate(1536 * 1024, (_) => random.nextInt(256)));
    final File source = File('${tmpRoot.path}/photo.bin');
    await source.writeAsBytes(payload);

    final TroveItem item = await alpha.engine.addFiles(
      collectionId: collectionId,
      files: <File>[source],
      caption: 'a big file',
    );
    expect(item.attachments, hasLength(1));
    final Attachment attachment = item.attachments.first;
    expect(attachment.status, AttachmentStatus.ready);

    await waitFor(
      () => beta.engine.db.item(item.id) != null,
      label: 'beta receives item row',
    );

    // Blobs arrive after the rows.
    await waitFor(
      () {
        final TroveItem? remote = beta.engine.db.item(item.id);
        return remote != null && remote.attachments.isNotEmpty && remote.attachments.first.status == AttachmentStatus.ready;
      },
      label: 'beta receives attachment bytes',
      timeout: const Duration(seconds: 40),
    );

    final TroveItem remote = beta.engine.db.item(item.id)!;
    final Uint8List received = await beta.engine.blobs.readBytes(remote.attachments.first.hash);
    expect(received.length, payload.length);
    expect(received, equals(payload), reason: 'decrypted bytes must match exactly');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('edits, stars, pins and deletes converge', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    final TroveItem item = await alpha.engine.addText(collectionId: collectionId, text: 'draft note');
    await waitFor(() => beta.engine.db.item(item.id) != null, label: 'beta receives note');

    await alpha.engine.editItem(item.id, 'final note');
    await waitFor(
      () => beta.engine.db.item(item.id)?.body == 'final note',
      label: 'beta sees edit',
    );

    await beta.engine.toggleStarred(item.id);
    await waitFor(
      () => alpha.engine.db.item(item.id)?.starred == true,
      label: 'alpha sees star',
    );

    await beta.engine.togglePinned(item.id);
    await waitFor(
      () => alpha.engine.db.item(item.id)?.pinned == true,
      label: 'alpha sees pin',
    );

    await alpha.engine.deleteItem(item.id);
    await waitFor(
      () => beta.engine.db.item(item.id)?.deleted == true,
      label: 'beta sees delete',
    );
    // Tombstones carry no content.
    expect(beta.engine.db.item(item.id)!.body, isNull);
    expect(beta.engine.db.itemsInCollection(collectionId).where((TroveItem i) => i.id == item.id), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('offline writes are queued and delivered on reconnect', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    // Let the first connection settle.
    final TroveItem first = await alpha.engine.addText(collectionId: collectionId, text: 'online one');
    await waitFor(() => beta.engine.db.item(first.id) != null, label: 'first sync');

    // Beta goes offline.
    await beta.engine.stopSync();
    final TroveItem offline = await alpha.engine.addText(collectionId: collectionId, text: 'written while beta slept');
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(beta.engine.db.item(offline.id), isNull, reason: 'beta is offline');

    // Beta comes back (same port, fresh server).
    await beta.engine.startSync(
      lanDiscovery: false,
      listenPort: portBase + 1,
      manualPeers: <String>['127.0.0.1:$portBase'],
    );
    await waitFor(
      () => beta.engine.db.item(offline.id) != null,
      label: 'queued item arrives after reconnect',
      timeout: const Duration(seconds: 40),
    );
    expect(beta.engine.db.item(offline.id)!.body, 'written while beta slept');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('simultaneous conflicting edits converge to one winner on both sides', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    final TroveItem item = await alpha.engine.addText(collectionId: collectionId, text: 'baseline');
    await waitFor(() => beta.engine.db.item(item.id) != null, label: 'baseline sync');

    // Both edit at the same time, without waiting for each other.
    await Future.wait(<Future<void>>[
      alpha.engine.editItem(item.id, 'alpha version'),
      beta.engine.editItem(item.id, 'beta version'),
    ]);

    await waitFor(
      () {
        final String? a = alpha.engine.db.item(item.id)?.body;
        final String? b = beta.engine.db.item(item.id)?.body;
        return a != null && a == b;
      },
      label: 'both sides converge on the same body',
      timeout: const Duration(seconds: 40),
    );

    final String? winner = alpha.engine.db.item(item.id)!.body;
    expect(winner, anyOf('alpha version', 'beta version'));
    expect(alpha.engine.db.item(item.id)!.hlc, beta.engine.db.item(item.id)!.hlc, reason: 'same winning row');
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a peer never sends rows back to their author (no echo storm)', () async {
    await connect();
    final String collectionId = alpha.engine.defaultCollection!.id;

    for (int i = 0; i < 12; i++) {
      await alpha.engine.addText(collectionId: collectionId, text: 'note $i');
    }
    await waitFor(
      () => beta.engine.db.itemsInCollection(collectionId, limit: 100).length >= 12,
      label: 'all notes arrive',
    );
    final int betaCountBefore = beta.engine.db.itemCount;

    // Give the protocol time to do anything pathological (it would show up as
    // repeated batches / growing cursors).
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(beta.engine.db.itemCount, betaCountBefore, reason: 'no duplicate rows from echoes');

    final List<PeerRecord> peersA = alpha.engine.db.peers();
    final List<PeerRecord> peersB = beta.engine.db.peers();
    expect(peersA, hasLength(1));
    expect(peersB, hasLength(1));
    expect(peersA.first.cursorIn, isNotEmpty);
    expect(peersA.first.cursorOut, isNotEmpty);
    expect(peersB.first.cursorIn, isNotEmpty);
    // Both sides should be tracking roughly the same watermark once idle.
    expect(peersA.first.cursorIn, equals(peersA.first.cursorOut));
    expect(peersB.first.cursorIn, equals(peersB.first.cursorOut));
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('deletion of a collection removes its items on the other device', () async {
    await connect();
    final Collection extra = await alpha.engine.createCollection(name: 'Temporary', emoji: '🧪');
    await waitFor(
      () => beta.engine.db.collection(extra.id) != null,
      label: 'collection arrives',
    );
    final TroveItem item = await alpha.engine.addText(collectionId: extra.id, text: 'inside temporary');
    await waitFor(() => beta.engine.db.item(item.id) != null, label: 'item arrives');

    await alpha.engine.deleteCollection(extra.id);
    await waitFor(
      () => beta.engine.db.collection(extra.id)?.deleted == true,
      label: 'collection tombstone arrives',
    );
    await waitFor(
      () => beta.engine.db.item(item.id)?.deleted == true,
      label: 'child item tombstone arrives',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));
}
