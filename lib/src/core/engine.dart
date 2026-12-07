import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:path/path.dart' as p;

import '../sync/manager.dart';
import 'blobs.dart';
import 'crypto.dart';
import 'db.dart';
import 'hlc.dart';
import 'ids.dart';
import 'link_preview.dart';
import 'media.dart';
import 'models.dart';
import 'notifier.dart';
import 'secrets.dart';

/// The front door to one local vault: identity, database, blob store, search,
/// and (optionally) the sync engine.
///
/// Everything here is Flutter-free so the exact same code powers the GUI, the
/// `trove` CLI used for instant capture, and the headless convergence tests.
class VaultEngine {
  VaultEngine._({
    required this.root,
    required this.identity,
    required this.crypto,
    required this.db,
    required this.blobs,
    required this.clock,
    required this.platform,
    required this.secrets,
  });

  final Directory root;
  final VaultIdentity identity;
  final VaultCrypto crypto;
  final VaultDb db;
  final BlobStore blobs;
  final HlcClock clock;
  final String platform;
  final SecretStore secrets;

  final StreamController<void> _changes = StreamController<void>.broadcast();
  final TroveNotifier<SyncStatus> _idleStatus = TroveNotifier<SyncStatus>(const SyncStatus());

  SyncManager? _sync;
  StreamSubscription<void>? _dbSub;
  Timer? _linkTimer;
  Timer? _watchTimer;
  int _lastDbStamp = 0;
  final Set<Future<void>> _pendingLinkFetches = <Future<void>>{};
  bool _closed = false;

  String get vaultId => identity.vaultId;
  String get deviceId => identity.deviceId;
  String get deviceName => identity.deviceName;

  /// Fires on every change that the UI should react to (local or remote).
  Stream<void> get changes => _changes.stream;

  SyncManager? get sync => _sync;

  /// Live sync status, or an idle one before sync has been started.
  TroveNotifier<SyncStatus> get syncStatus => _sync?.status ?? _idleStatus;

  static Future<VaultEngine> open({
    required Directory root,
    required SecretStore secrets,
    required String deviceName,
    required String platform,
    bool createIfMissing = true,
  }) async {
    final VaultIdentity identity = await loadOrCreateIdentity(
      store: secrets,
      deviceName: deviceName,
      storageKey: identityStorageKey(root.path),
      createIfMissing: createIfMissing,
    );
    final VaultCrypto crypto = VaultCrypto(
      vaultId: base64UrlDecode(identity.vaultId),
      vaultKey: base64UrlDecode(identity.vaultKey),
    );
    await root.create(recursive: true);
    final VaultDb db = await VaultDb.open(p.join(root.path, 'vault.db'), deviceId: identity.deviceId);
    db.setMeta('vaultId', identity.vaultId);
    db.setMeta('deviceName', deviceName);

    final HlcClock clock = HlcClock(hlcNodeFor(identity.deviceId), persisted: Hlc.tryDecode(db.meta('hlc')));
    final BlobStore blobs = BlobStore(vaultDir: root, crypto: crypto);
    await blobs.init();

    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    db.upsertDevice(DeviceInfo(
      id: identity.deviceId,
      name: deviceName,
      platform: platform,
      createdAt: nowMs,
      lastSeenAt: nowMs,
      isSelf: true,
    ));

    final VaultEngine engine = VaultEngine._(
      root: root,
      identity: identity,
      crypto: crypto,
      db: db,
      blobs: blobs,
      clock: clock,
      platform: platform,
      secrets: secrets,
    );
    await engine._ensureDefaultCollection();
    engine._wire();
    return engine;
  }

  void _wire() {
    _dbSub = db.localChanges.listen((_) {
      _emit();
      _sync?.notifyLocalChange();
    });
    // Link previews are fetched lazily, on a timer, so adding a link never
    // blocks the UI and a dead site cannot stall the app.
    _linkTimer = Timer.periodic(const Duration(seconds: 25), (_) => unawaited(enrichPendingLinks()));
    // The quick-capture CLI writes straight into the same SQLite file from a
    // different process. Watching the WAL file's mtime is a cheap way to notice
    // that and refresh the open window within a second.
    _lastDbStamp = _dbStamp();
    _watchTimer = Timer.periodic(const Duration(milliseconds: 900), (_) {
      final int stamp = _dbStamp();
      if (stamp != _lastDbStamp) {
        _lastDbStamp = stamp;
        _emit();
        _sync?.notifyLocalChange();
      }
    });
  }

  int _dbStamp() {
    int stamp = 0;
    for (final String name in <String>['vault.db', 'vault.db-wal']) {
      try {
        final File file = File('${root.path}/$name');
        if (file.existsSync()) {
          stamp ^= file.lastModifiedSync().microsecondsSinceEpoch;
        }
      } catch (_) {}
    }
    return stamp;
  }

  void _emit() {
    if (!_changes.isClosed) {
      _changes.add(null);
    }
  }

  Future<void> _ensureDefaultCollection() async {
    final Collection? existing = db.collection(defaultCollectionId(vaultId));
    final Collection? any = db.collections(includeArchived: true).isEmpty ? null : db.collections(includeArchived: true).first;
    if (existing != null || any != null) {
      return;
    }
    final Hlc hlc = _stamp();
    db.saveCollection(Collection(
      id: defaultCollectionId(vaultId),
      name: 'Notes to Self',
      emoji: '✨',
      color: 'violet',
      createdAt: DateTime.now().millisecondsSinceEpoch,
      hlc: hlc.encode(),
    ));
  }

  /// Deterministic id for the built-in collection, identical on every device
  /// that shares the vault, so nothing has to be synced before it can be used.
  static String defaultCollectionId(String vaultId) {
    final List<int> digest = hash.sha256.convert(<int>[...utf8.encode('trove/default-collection/v1'), ...base64UrlDecode(vaultId)]).bytes;
    return uuidFromDigest(digest);
  }

  Collection? get defaultCollection {
    final Collection? byId = db.collection(defaultCollectionId(vaultId));
    if (byId != null && !byId.deleted) {
      return byId;
    }
    final List<Collection> all = db.collections();
    return all.isEmpty ? null : all.first;
  }

  Hlc _stamp() {
    final Hlc hlc = clock.now();
    db.setMeta('hlc', hlc.encode());
    return hlc;
  }

  void observeRemote(Hlc hlc) {
    clock.observe(hlc);
    db.setMeta('hlc', clock.last.encode());
  }

  // ---------------------------------------------------------------------------
  // Writing
  // ---------------------------------------------------------------------------

  Future<TroveItem> addText({
    required String collectionId,
    required String text,
    String? replyTo,
    List<String> tags = const <String>[],
    Map<String, dynamic> extraMeta = const <String, dynamic>{},
  }) async {
    final String trimmed = text.trim();
    final String? url = firstUrl(trimmed);
    final bool isOnlyLink = url != null && trimmed.replaceAll(url, '').trim().isEmpty;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final TroveItem item = TroveItem(
      id: uuidv7(),
      collectionId: collectionId,
      authorDevice: deviceId,
      kind: isOnlyLink ? ItemKind.link : ItemKind.text,
      createdAt: nowMs,
      hlc: _stamp().encode(),
      body: trimmed,
      replyTo: replyTo,
      meta: <String, dynamic>{
        if (url != null) 'linkUrl': url,
        if (tags.isNotEmpty) 'tags': tags,
        ...extraMeta,
      },
    );
    db.saveItem(item);
    if (isOnlyLink) {
      // Fire and forget, but tracked: closing the vault must not race with a
      // preview fetch that still wants to write.
      final Future<void> fetch = enrichLink(item.id).catchError((Object _) {});
      _pendingLinkFetches.add(fetch);
      fetch.whenComplete(() => _pendingLinkFetches.remove(fetch));
    }
    return item;
  }

  Future<TroveItem> addFiles({
    required String collectionId,
    required List<File> files,
    String? caption,
    ItemKind? forceKind,
    int? durationMs,
    void Function(String name, double fraction)? onProgress,
  }) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final String itemId = uuidv7();
    final List<Attachment> attachments = <Attachment>[];
    ItemKind kind = forceKind ?? ItemKind.file;

    for (final File file in files) {
      final int size = await file.length();
      final String fingerprint = await fingerprintFile(file);
      final Uint8List head = await readHead(file);
      final String mime = guessMimeType(file.path, head);
      final ItemKind fileKind = forceKind ?? ItemKind.forMime(mime, file.path);
      if (attachments.isEmpty) {
        kind = fileKind;
      }

      int? width;
      int? height;
      if (mime.startsWith('image/') && size <= 64 * 1024 * 1024) {
        try {
          final Uint8List bytes = await file.readAsBytes();
          final ImageProbe probe = await probeImageAsync(bytes);
          width = probe.width;
          height = probe.height;
          if (probe.thumbJpeg != null) {
            await blobs.writeThumb(fingerprint, probe.thumbJpeg!);
          }
        } catch (_) {}
      }

      await blobs.putFile(file, fingerprint, onProgress: (double f) => onProgress?.call(p.basename(file.path), f));

      attachments.add(Attachment(
        id: uuidv7(),
        itemId: itemId,
        hash: fingerprint,
        size: size,
        name: p.basename(file.path),
        mime: mime,
        width: width,
        height: height,
        durationMs: durationMs,
        status: AttachmentStatus.ready,
        createdAt: nowMs,
      ));
    }

    final Map<String, dynamic> meta = <String, dynamic>{};
    final String? cap = caption?.trim();
    final TroveItem item = TroveItem(
      id: itemId,
      collectionId: collectionId,
      authorDevice: deviceId,
      kind: kind,
      createdAt: nowMs,
      hlc: _stamp().encode(),
      body: (cap == null || cap.isEmpty) ? null : cap,
      meta: meta,
      attachments: attachments,
    );
    db.saveItem(item);
    return item;
  }

  Future<TroveItem> addBytes({
    required String collectionId,
    required List<int> bytes,
    required String fileName,
    String? mime,
    String? caption,
    ItemKind? forceKind,
    int? durationMs,
  }) async {
    final Directory tmp = Directory('${root.path}/cache/tmp');
    await tmp.create(recursive: true);
    final File file = File(p.join(tmp.path, 'upload-${DateTime.now().microsecondsSinceEpoch}-${p.basename(fileName)}'));
    await file.writeAsBytes(bytes, flush: true);
    try {
      final TroveItem item = await addFiles(
        collectionId: collectionId,
        files: <File>[file],
        caption: caption,
        forceKind: forceKind ?? ItemKind.forMime(mime, fileName),
        durationMs: durationMs,
      );
      if (mime != null) {
        final List<Attachment> updated = item.attachments
            .map((Attachment a) => a.mime == null ? a.copyWith(mime: mime) : a)
            .toList();
        final TroveItem withMime = item.copyWith(attachments: updated);
        db.saveItem(withMime);
        return withMime;
      }
      return item;
    } finally {
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  Future<TroveItem?> editItem(String itemId, String newBody) async {
    final TroveItem? existing = db.item(itemId);
    if (existing == null || existing.deleted) {
      return null;
    }
    final String trimmed = newBody.trim();
    if (trimmed == (existing.body ?? '')) {
      return existing;
    }
    final TroveItem updated = existing.copyWith(
      body: trimmed.isEmpty ? null : trimmed,
      editedAt: DateTime.now().millisecondsSinceEpoch,
      hlc: _stamp().encode(),
    );
    db.saveItem(updated);
    return updated;
  }

  Future<TroveItem?> togglePinned(String itemId) => _toggleFlag(itemId, (TroveItem i) => i.copyWith(pinned: !i.pinned));

  Future<TroveItem?> toggleStarred(String itemId) => _toggleFlag(itemId, (TroveItem i) => i.copyWith(starred: !i.starred));

  Future<TroveItem?> _toggleFlag(String itemId, TroveItem Function(TroveItem) transform) async {
    final TroveItem? existing = db.item(itemId);
    if (existing == null) {
      return null;
    }
    final TroveItem updated = transform(existing).copyWith(hlc: _stamp().encode());
    db.saveItem(updated);
    return updated;
  }

  /// Delete = tombstone with the content stripped.
  ///
  /// The row stays so the deletion propagates to every device (including ones
  /// that were offline and still hold a copy). Body, metadata and attachments
  /// are cleared so the tombstone carries no private data, and the bytes can be
  /// garbage collected.
  Future<void> deleteItem(String itemId) async {
    final TroveItem? existing = db.item(itemId);
    if (existing == null || existing.deleted) {
      return;
    }
    db.saveItem(TroveItem(
      id: existing.id,
      collectionId: existing.collectionId,
      authorDevice: existing.authorDevice,
      kind: existing.kind,
      createdAt: existing.createdAt,
      hlc: _stamp().encode(),
      deleted: true,
    ));
  }

  /// Remove a batch (used by multi-select).
  Future<void> deleteItems(Iterable<String> ids) async {
    for (final String id in ids) {
      await deleteItem(id);
    }
  }

  Future<TroveItem?> setCollection(String itemId, String collectionId) => _toggleFlag(
        itemId,
        (TroveItem i) => i.copyWith(collectionId: collectionId),
      );

  Future<TroveItem?> setTags(String itemId, List<String> tags) => _toggleFlag(
        itemId,
        (TroveItem i) => i.copyWith(meta: <String, dynamic>{...i.meta, 'tags': tags}),
      );

  // ---------------------------------------------------------------------------
  // Collections
  // ---------------------------------------------------------------------------

  Future<Collection> createCollection({required String name, String? emoji, String? color}) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final Collection collection = Collection(
      id: uuidv7(),
      name: name.trim().isEmpty ? 'Untitled' : name.trim(),
      emoji: emoji,
      color: color,
      createdAt: nowMs,
      hlc: _stamp().encode(),
      sortKey: nowMs.toDouble(),
    );
    db.saveCollection(collection);
    return collection;
  }

  Future<void> renameCollection(String id, {String? name, String? emoji, String? color}) async {
    final Collection? existing = db.collection(id);
    if (existing == null) {
      return;
    }
    db.saveCollection(existing.copyWith(
      name: (name == null || name.trim().isEmpty) ? existing.name : name.trim(),
      emoji: emoji ?? existing.emoji,
      color: color ?? existing.color,
      hlc: _stamp().encode(),
    ));
  }

  Future<void> setCollectionArchived(String id, bool archived) async {
    final Collection? existing = db.collection(id);
    if (existing == null) {
      return;
    }
    db.saveCollection(existing.copyWith(archived: archived, hlc: _stamp().encode()));
  }

  /// Deletes a collection and every item in it (tombstones, so peers follow).
  Future<void> deleteCollection(String id, {bool deleteItemsToo = true}) async {
    final Collection? existing = db.collection(id);
    if (existing == null) {
      return;
    }
    if (deleteItemsToo) {
      final List<TroveItem> items = db.itemsInCollection(id, limit: 100000);
      for (final TroveItem item in items) {
        await deleteItem(item.id);
      }
    }
    db.saveCollection(existing.copyWith(deleted: true, hlc: _stamp().encode()));
  }

  // ---------------------------------------------------------------------------
  // Link previews
  // ---------------------------------------------------------------------------

  Future<void> enrichLink(String itemId) async {
    if (_closed) {
      return;
    }
    final TroveItem? item = db.item(itemId);
    if (item == null || item.deleted) {
      return;
    }
    final String? url = (item.meta['linkUrl'] as String?) ?? firstUrl(item.body ?? '');
    if (url == null) {
      return;
    }
    if (item.meta['linkTitle'] != null) {
      return;
    }
    final LinkPreview? preview = await fetchLinkPreview(url);
    if (preview == null || preview.isEmpty || _closed) {
      return;
    }
    final TroveItem? current = db.item(itemId);
    if (current == null || current.deleted) {
      return;
    }
    db.saveItem(current.copyWith(
      meta: <String, dynamic>{...current.meta, ...preview.toJson()},
      hlc: _stamp().encode(),
    ));
  }

  /// Fill in previews that never got fetched (offline when the link was added).
  Future<int> enrichPendingLinks({int limit = 3}) async {
    if (_closed) {
      return 0;
    }
    final List<TroveItem> links = db.search('', kinds: <ItemKind>{ItemKind.link}, limit: limit * 4);
    int done = 0;
    for (final TroveItem item in links) {
      if (item.meta['linkTitle'] != null || item.meta['linkUrl'] == null) {
        continue;
      }
      await enrichLink(item.id);
      done++;
      if (done >= limit) {
        break;
      }
    }
    return done;
  }

  // ---------------------------------------------------------------------------
  // Reading (thin passthroughs so the UI never touches SQL)
  // ---------------------------------------------------------------------------

  List<Collection> collections({bool includeArchived = false}) => db.collections(includeArchived: includeArchived);
  Collection? collection(String id) => db.collection(id);
  TroveItem? item(String id) => db.item(id);
  List<TroveItem> pinnedItems(String collectionId) => db.pinnedItems(collectionId);
  List<TroveItem> recentItems({int limit = 20}) => db.recentItems(limit: limit);
  List<TroveItem> starredItems({int limit = 200}) => db.starredItems(limit: limit);
  Map<String, TroveItem> lastItemPerCollection() => db.lastItemPerCollection();
  Map<String, int> itemCountsPerCollection() => db.itemCountsPerCollection();
  List<DeviceInfo> devices() => db.devices();
  List<PeerRecord> peers() => db.peers();
  int get itemCount => db.itemCount;

  List<TroveItem> itemsInCollection(
    String collectionId, {
    int limit = 100,
    int? beforeCreatedAt,
    String? beforeId,
  }) =>
      db.itemsInCollection(collectionId, limit: limit, beforeCreatedAt: beforeCreatedAt, beforeId: beforeId);

  List<TroveItem> search(
    String query, {
    String? collectionId,
    Set<ItemKind> kinds = const <ItemKind>{},
    bool starredOnly = false,
    int limit = 100,
  }) =>
      db.search(query, collectionId: collectionId, kinds: kinds, starredOnly: starredOnly, limit: limit);

  List<Attachment> mediaGallery({String? collectionId, AttachmentKindFilter filter = AttachmentKindFilter.media, int limit = 300}) =>
      db.mediaGallery(collectionId: collectionId, filter: filter, limit: limit);

  /// Size of the vault on disk: blobs plus database.
  Future<int> vaultSizeBytes() async {
    int total = 0;
    try {
      total += await File('${root.path}/vault.db').length();
      total += await blobs.totalSize();
    } catch (_) {}
    return total;
  }

  // ---------------------------------------------------------------------------
  // Sync
  // ---------------------------------------------------------------------------

  Future<SyncManager> startSync({
    bool lanDiscovery = true,
    int listenPort = 0,
    List<String> manualPeers = const <String>[],
    bool enabled = true,
    String? relayEndpoint,
    int relayPort = 45872,
    bool relayEnabled = true,
    bool relayTls = false,
  }) async {
    final SyncManager manager = _sync ??= SyncManager(
      db: db,
      blobs: blobs,
      crypto: crypto,
      deviceId: deviceId,
      deviceName: deviceName,
      platform: platform,
      config: SyncConfig(
        enabled: enabled,
        lanDiscovery: lanDiscovery,
        listenPort: listenPort == 0 ? _defaultPort : listenPort,
        manualPeers: manualPeers,
        relayEndpoint: relayEndpoint,
        relayPort: relayPort,
        relayEnabled: relayEnabled,
        relayTls: relayTls,
      ),
      onItemsApplied: (List<TroveItem> _) => _emit(),
      onRemoteHlc: observeRemote,
    );
    await manager.start();
    return manager;
  }

  static const int _defaultPort = 45872;

  Future<void> stopSync() async {
    await _sync?.stop();
  }

  // ---------------------------------------------------------------------------
  // Backup / housekeeping
  // ---------------------------------------------------------------------------

  /// Export a portable zip: plaintext database + sealed blobs + a manifest.
  ///
  /// The blobs stay encrypted with the vault key, so the archive is only fully
  /// useful together with the key. Text lives in the database in plaintext;
  /// see docs/SECURITY.md. Treat the export like the vault itself.
  Future<File> exportBackup(File target) async {
    db.setMeta('lastBackupAt', DateTime.now().millisecondsSinceEpoch.toString());
    final Directory tmp = Directory('${root.path}/cache/tmp/backup-${DateTime.now().microsecondsSinceEpoch}');
    await tmp.create(recursive: true);
    try {
      final File dbSnapshot = File(p.join(tmp.path, 'vault.db'));
      await copyFileSafely(File(p.join(root.path, 'vault.db')), dbSnapshot);
      final Archive archive = Archive();
      archive.addFile(ArchiveFile('vault.db', await dbSnapshot.length(), await dbSnapshot.readAsBytes()));
      archive.addFile(ArchiveFile(
        'manifest.json',
        utf8.encode(jsonEncode(<String, dynamic>{
          'app': 'trove',
          'schema': VaultDb.schemaVersion,
          'vaultId': vaultId,
          'deviceId': deviceId,
          'exportedAt': DateTime.now().toIso8601String(),
          'note': 'Blobs are encrypted with the vault key. Text is plaintext.',
        })).length,
        utf8.encode(jsonEncode(<String, dynamic>{
          'app': 'trove',
          'schema': VaultDb.schemaVersion,
          'vaultId': vaultId,
          'deviceId': deviceId,
          'exportedAt': DateTime.now().toIso8601String(),
          'note': 'Blobs are encrypted with the vault key. Text is plaintext.',
        })),
      ));

      final List<String> hashes = await blobs.listHashes();
      int added = 0;
      for (final String fingerprint in hashes) {
        final File blob = blobs.fileFor(fingerprint);
        if (!await blob.exists()) {
          continue;
        }
        final Uint8List bytes = await blob.readAsBytes();
        archive.addFile(ArchiveFile('blobs/$fingerprint.tblob', bytes.length, bytes));
        added++;
        if (added % 200 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      final List<int>? zipped = ZipEncoder().encode(archive);
      if (zipped == null) {
        throw StateError('zip encoder failed');
      }
      await target.parent.create(recursive: true);
      await target.writeAsBytes(zipped, flush: true);
      return target;
    } finally {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Delete blob files no item references any more, and stale thumbnails.
  Future<int> cleanOrphanBlobs() async {
    final List<String> hashes = await blobs.listHashes();
    int removed = 0;
    for (final String fingerprint in hashes) {
      final bool referenced = db.hashStillReferenced(fingerprint);
      if (!referenced) {
        await blobs.delete(fingerprint);
        removed++;
      }
    }
    return removed;
  }

  Map<String, int> storageStats() {
    final Map<String, int> out = <String, int>{...db.storageBreakdown()};
    out['messages'] = db.itemCount;
    return out;
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _linkTimer?.cancel();
    _watchTimer?.cancel();
    if (_pendingLinkFetches.isNotEmpty) {
      try {
        await Future.wait(_pendingLinkFetches.toList()).timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    await _dbSub?.cancel();
    await _sync?.dispose();
    db.close();
    await _changes.close();
  }
}

/// Copy a file byte-for-byte without loading it into memory.
Future<void> copyFileSafely(File source, File target) async {
  await target.parent.create(recursive: true);
  final RandomAccessFile input = await source.open();
  final RandomAccessFile output = await target.open(mode: FileMode.write);
  try {
    final Uint8List buffer = Uint8List(256 * 1024);
    while (true) {
      final int read = await input.readInto(buffer);
      if (read == 0) {
        break;
      }
      await output.writeFrom(buffer, 0, read);
    }
    await output.flush();
  } finally {
    await input.close();
    await output.close();
  }
}
