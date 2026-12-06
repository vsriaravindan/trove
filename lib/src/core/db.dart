import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'models.dart';

/// Thrown when the vault on disk was created by a newer app version.
class VaultTooNewException implements Exception {
  VaultTooNewException(this.found, this.supported);
  final int found;
  final int supported;
  @override
  String toString() => 'This vault was written by a newer Trove (schema $found > $supported). Update the app.';
}

/// SQLite-backed store for one vault.
///
/// Everything is local-first: the UI reads only from here, and the sync engine
/// is the only other writer. SQLite in WAL mode with an immediate-write
/// transaction per mutation keeps readers unblocked and makes a crash mid-write
/// safe.
///
/// Deliberate choices worth knowing:
///  * Deletions are tombstone rows (`deleted = 1`) with a fresh HLC, so a delete
///    beats a concurrent edit and propagates to peers that never saw the item.
///  * `items.hlc` is the *only* version field: whole-row LWW. No field-level
///    merge, no vector clocks. Simple enough to never surprise the user.
///  * Attachments are rows keyed by content fingerprint; the same photo sent
///    twice stores (and syncs) its bytes once.
class VaultDb {
  VaultDb._(this._db, {required this.deviceId});

  static const int schemaVersion = 1;

  final Database _db;
  final String deviceId;

  bool _hasFts = false;
  bool _closed = false;
  final StreamController<void> _localChanges = StreamController<void>.broadcast();

  /// Fires after every local mutation, for the UI and the sync pusher.
  Stream<void> get localChanges => _localChanges.stream;
  bool get hasFullTextSearch => _hasFts;

  static Future<VaultDb> open(String path, {required String deviceId}) async {
    if (path != ':memory:') {
      final Directory parent = File(path).parent;
      if (!await parent.exists()) {
        await parent.create(recursive: true);
      }
    }
    final Database db = sqlite3.open(path);
    final VaultDb store = VaultDb._(db, deviceId: deviceId);
    store._configure();
    store._migrate();
    return store;
  }

  void _configure() {
    _db.execute('PRAGMA journal_mode = WAL');
    // FULL: a personal vault is small and write volume is low. Losing the last
    // message because the laptop lost power is not an acceptable trade for
    // microseconds of fsync.
    _db.execute('PRAGMA synchronous = FULL');
    _db.execute('PRAGMA foreign_keys = ON');
    _db.execute('PRAGMA busy_timeout = 8000');
    _db.execute('PRAGMA temp_store = MEMORY');
  }

  int get _userVersion => _db.userVersion;

  void _migrate() {
    final int version = _userVersion;
    if (version > schemaVersion) {
      throw VaultTooNewException(version, schemaVersion);
    }
    if (version == 0) {
      _tx(() {
        _db.execute('''
          CREATE TABLE meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
          )''');
        _db.execute('''
          CREATE TABLE devices (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            platform TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            last_seen_at INTEGER NOT NULL DEFAULT 0,
            is_self INTEGER NOT NULL DEFAULT 0,
            revoked INTEGER NOT NULL DEFAULT 0
          )''');
        _db.execute('''
          CREATE TABLE collections (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            emoji TEXT,
            color TEXT,
            sort_key REAL NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            hlc TEXT NOT NULL,
            archived INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0
          )''');
        _db.execute('''
          CREATE TABLE items (
            id TEXT PRIMARY KEY,
            collection_id TEXT NOT NULL,
            author_device TEXT NOT NULL,
            kind TEXT NOT NULL,
            body TEXT,
            meta TEXT,
            reply_to TEXT,
            created_at INTEGER NOT NULL,
            edited_at INTEGER,
            pinned INTEGER NOT NULL DEFAULT 0,
            starred INTEGER NOT NULL DEFAULT 0,
            deleted INTEGER NOT NULL DEFAULT 0,
            hlc TEXT NOT NULL
          )''');
        _db.execute('''
          CREATE TABLE attachments (
            id TEXT PRIMARY KEY,
            item_id TEXT NOT NULL,
            hash TEXT NOT NULL,
            name TEXT,
            mime TEXT,
            size INTEGER NOT NULL DEFAULT 0,
            width INTEGER,
            height INTEGER,
            duration_ms INTEGER,
            status TEXT NOT NULL DEFAULT 'missing',
            created_at INTEGER NOT NULL
          )''');
        _db.execute('''
          CREATE TABLE peers (
            device_id TEXT PRIMARY KEY,
            name TEXT NOT NULL DEFAULT '',
            platform TEXT NOT NULL DEFAULT '',
            cursor_in TEXT NOT NULL DEFAULT '',
            cursor_out TEXT NOT NULL DEFAULT '',
            last_sync_at INTEGER NOT NULL DEFAULT 0,
            last_address TEXT,
            manual_addresses TEXT
          )''');

        _db.execute('CREATE INDEX idx_items_hlc ON items(hlc)');
        _db.execute('CREATE INDEX idx_items_collection ON items(collection_id, created_at DESC, id DESC)');
        _db.execute('CREATE INDEX idx_items_starred ON items(starred, created_at DESC)');
        _db.execute('CREATE INDEX idx_items_pinned ON items(collection_id, pinned)');
        _db.execute('CREATE INDEX idx_att_item ON attachments(item_id)');
        _db.execute('CREATE INDEX idx_att_hash ON attachments(hash)');
        _db.execute('CREATE INDEX idx_att_status ON attachments(status)');
        _db.execute('CREATE INDEX idx_collections_sort ON collections(sort_key, created_at)');

        _db.userVersion = schemaVersion;
      });
    }
    // Future migrations: `if (version < 2) { ... }` blocks that only ever add.
    _initFts();
  }

  void _initFts() {
    try {
      _db.execute('''
        CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
          id UNINDEXED,
          text,
          tokenize = 'unicode61 remove_diacritics 2'
        )''');
      _hasFts = true;
    } catch (_) {
      // SQLite built without FTS5: search falls back to LIKE, everything else
      // keeps working.
      _hasFts = false;
    }
    if (_hasFts) {
      final int indexed = (_db.select('SELECT count(*) AS c FROM items_fts').first['c'] as int?) ?? 0;
      final int total = (_db.select('SELECT count(*) AS c FROM items WHERE deleted = 0').first['c'] as int?) ?? 0;
      if (indexed != total) {
        _reindexFts();
      }
    }
  }

  void _reindexFts() {
    if (!_hasFts) {
      return;
    }
    _db.execute('DELETE FROM items_fts');
    final ResultSet rows = _db.select('SELECT id, body, meta FROM items WHERE deleted = 0');
    for (final Row row in rows) {
      final String text = _ftsText(row['body'] as String?, row['meta'] as String?);
      if (text.isNotEmpty) {
        _db.execute('INSERT INTO items_fts(id, text) VALUES (?, ?)', <Object?>[row['id'], text]);
      }
    }
  }

  static String _ftsText(String? body, String? metaJson) {
    final StringBuffer sb = StringBuffer();
    if (body != null && body.trim().isNotEmpty) {
      sb.write(body);
    }
    if (metaJson != null && metaJson.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(metaJson);
        if (decoded is Map) {
          final Object? tags = decoded['tags'];
          if (tags is List) {
            for (final Object? tag in tags) {
              sb.write(' ');
              sb.write(tag);
            }
          }
          for (final String key in <String>['linkTitle', 'linkDescription', 'fileName']) {
            final Object? value = decoded[key];
            if (value is String && value.isNotEmpty) {
              sb.write(' ');
              sb.write(value);
            }
          }
        }
      } catch (_) {}
    }
    return sb.toString().trim();
  }

  void _tx(void Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      body();
      _db.execute('COMMIT');
    } catch (_) {
      try {
        _db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
  }

  void _notify() {
    if (!_localChanges.isClosed) {
      _localChanges.add(null);
    }
  }

  // ---------------------------------------------------------------------------
  // Meta / identity
  // ---------------------------------------------------------------------------

  String? meta(String key) {
    final ResultSet rs = _db.select('SELECT value FROM meta WHERE key = ?', <Object?>[key]);
    if (rs.isEmpty) {
      return null;
    }
    return rs.first['value'] as String?;
  }

  void setMeta(String key, String value) {
    _db.execute('INSERT INTO meta(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value', <Object?>[key, value]);
  }

  int get itemCount {
    final Row row = _db.select('SELECT count(*) AS c FROM items WHERE deleted = 0').first;
    return (row['c'] as int?) ?? 0;
  }

  int get totalBytes {
    final Row row = _db.select('SELECT coalesce(sum(size), 0) AS s FROM attachments').first;
    return (row['s'] as int?) ?? 0;
  }

  // ---------------------------------------------------------------------------
  // Devices
  // ---------------------------------------------------------------------------

  void upsertDevice(DeviceInfo device) {
    _db.execute('''
      INSERT INTO devices(id, name, platform, created_at, last_seen_at, is_self, revoked)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        platform = excluded.platform,
        last_seen_at = max(devices.last_seen_at, excluded.last_seen_at),
        revoked = excluded.revoked
      ''', <Object?>[
      device.id,
      device.name,
      device.platform,
      device.createdAt,
      device.lastSeenAt,
      device.isSelf ? 1 : 0,
      device.revoked ? 1 : 0,
    ]);
  }

  void touchDevice(String id, {int? lastSeenAt}) {
    _db.execute('UPDATE devices SET last_seen_at = max(last_seen_at, ?) WHERE id = ?', <Object?>[lastSeenAt ?? DateTime.now().millisecondsSinceEpoch, id]);
  }

  List<DeviceInfo> devices() {
    final ResultSet rs = _db.select('SELECT * FROM devices ORDER BY is_self DESC, created_at ASC');
    return rs.map(_deviceFromRow).toList();
  }

  DeviceInfo? device(String id) {
    final ResultSet rs = _db.select('SELECT * FROM devices WHERE id = ?', <Object?>[id]);
    return rs.isEmpty ? null : _deviceFromRow(rs.first);
  }

  DeviceInfo _deviceFromRow(Row row) => DeviceInfo(
        id: row['id'] as String,
        name: row['name'] as String,
        platform: row['platform'] as String,
        createdAt: (row['created_at'] as int?) ?? 0,
        lastSeenAt: (row['last_seen_at'] as int?) ?? 0,
        isSelf: ((row['is_self'] as int?) ?? 0) == 1,
        revoked: ((row['revoked'] as int?) ?? 0) == 1,
      );

  // ---------------------------------------------------------------------------
  // Collections
  // ---------------------------------------------------------------------------

  void saveCollection(Collection collection, {bool notify = true}) {
    _db.execute('''
      INSERT INTO collections(id, name, emoji, color, sort_key, created_at, hlc, archived, deleted)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        name = excluded.name,
        emoji = excluded.emoji,
        color = excluded.color,
        sort_key = excluded.sort_key,
        hlc = excluded.hlc,
        archived = excluded.archived,
        deleted = excluded.deleted
      ''', <Object?>[
      collection.id,
      collection.name,
      collection.emoji,
      collection.color,
      collection.sortKey,
      collection.createdAt,
      collection.hlc,
      collection.archived ? 1 : 0,
      collection.deleted ? 1 : 0,
    ]);
    if (notify) {
      _notify();
    }
  }

  Collection? collection(String id) {
    final ResultSet rs = _db.select('SELECT * FROM collections WHERE id = ?', <Object?>[id]);
    return rs.isEmpty ? null : _collectionFromRow(rs.first);
  }

  List<Collection> collections({bool includeArchived = false, bool includeDeleted = false}) {
    final String where = <String>[
      if (!includeDeleted) 'deleted = 0',
      if (!includeArchived) 'archived = 0',
    ].join(' AND ');
    final String sql = 'SELECT * FROM collections${where.isEmpty ? '' : ' WHERE $where'} ORDER BY sort_key ASC, created_at ASC';
    return _db.select(sql).map(_collectionFromRow).toList();
  }

  Collection _collectionFromRow(Row row) => Collection(
        id: row['id'] as String,
        name: row['name'] as String,
        createdAt: (row['created_at'] as int?) ?? 0,
        hlc: (row['hlc'] as String?) ?? '',
        emoji: row['emoji'] as String?,
        color: row['color'] as String?,
        sortKey: (row['sort_key'] as num?)?.toDouble() ?? 0,
        archived: ((row['archived'] as int?) ?? 0) == 1,
        deleted: ((row['deleted'] as int?) ?? 0) == 1,
      );

  /// Collections changed after [cursor], for delta sync.
  List<Collection> collectionsForSync(String cursor, {int limit = 500}) {
    final ResultSet rs = _db.select('SELECT * FROM collections WHERE hlc > ? ORDER BY hlc ASC LIMIT ?', <Object?>[cursor, limit]);
    return rs.map(_collectionFromRow).toList();
  }

  /// Unread-ish summary used by the home list: last item per collection.
  Map<String, TroveItem> lastItemPerCollection() {
    final ResultSet rs = _db.select('''
      SELECT i.* FROM items i
      JOIN (
        SELECT collection_id, max(created_at || '|' || id) AS k
        FROM items WHERE deleted = 0 GROUP BY collection_id
      ) latest ON latest.k = i.created_at || '|' || i.id
      ''');
    final Map<String, TroveItem> out = <String, TroveItem>{};
    final List<TroveItem> hydrated = _hydrate(rs.map(_itemFromRow).toList());
    for (final TroveItem item in hydrated) {
      out[item.collectionId] = item;
    }
    return out;
  }

  Map<String, int> itemCountsPerCollection() {
    final ResultSet rs = _db.select('SELECT collection_id, count(*) AS c FROM items WHERE deleted = 0 GROUP BY collection_id');
    final Map<String, int> out = <String, int>{};
    for (final Row row in rs) {
      out[row['collection_id'] as String] = (row['c'] as int?) ?? 0;
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // Items
  // ---------------------------------------------------------------------------

  void saveItem(TroveItem item, {bool notify = true}) {
    _tx(() {
      _db.execute('''
        INSERT INTO items(id, collection_id, author_device, kind, body, meta, reply_to,
                          created_at, edited_at, pinned, starred, deleted, hlc)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
          collection_id = excluded.collection_id,
          author_device = excluded.author_device,
          kind = excluded.kind,
          body = excluded.body,
          meta = excluded.meta,
          reply_to = excluded.reply_to,
          created_at = excluded.created_at,
          edited_at = excluded.edited_at,
          pinned = excluded.pinned,
          starred = excluded.starred,
          deleted = excluded.deleted,
          hlc = excluded.hlc
        ''', <Object?>[
        item.id,
        item.collectionId,
        item.authorDevice,
        item.kind.name,
        item.body,
        item.meta.isEmpty ? null : jsonEncode(item.meta),
        item.replyTo,
        item.createdAt,
        item.editedAt,
        item.pinned ? 1 : 0,
        item.starred ? 1 : 0,
        item.deleted ? 1 : 0,
        item.hlc,
      ]);
      // Attachments are replaced wholesale: the item row is the source of truth
      // for which files belong to it.
      _db.execute('DELETE FROM attachments WHERE item_id = ?', <Object?>[item.id]);
      for (final Attachment att in item.attachments) {
        _db.execute('''
          INSERT INTO attachments(id, item_id, hash, name, mime, size, width, height, duration_ms, status, created_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET
            item_id = excluded.item_id, hash = excluded.hash, name = excluded.name,
            mime = excluded.mime, size = excluded.size, width = excluded.width,
            height = excluded.height, duration_ms = excluded.duration_ms,
            status = excluded.status
          ''', <Object?>[
          att.id,
          item.id,
          att.hash,
          att.name,
          att.mime,
          att.size,
          att.width,
          att.height,
          att.durationMs,
          att.status.name,
          att.createdAt == 0 ? DateTime.now().millisecondsSinceEpoch : att.createdAt,
        ]);
      }
      _syncFts(item);
    });
    if (notify) {
      _notify();
    }
  }

  void _syncFts(TroveItem item) {
    if (!_hasFts) {
      return;
    }
    _db.execute('DELETE FROM items_fts WHERE id = ?', <Object?>[item.id]);
    if (item.deleted) {
      return;
    }
    final String text = _ftsText(item.body, item.meta.isEmpty ? null : jsonEncode(item.meta));
    if (text.isEmpty) {
      return;
    }
    _db.execute('INSERT INTO items_fts(id, text) VALUES (?, ?)', <Object?>[item.id, text]);
  }

  TroveItem _itemFromRow(Row row) => TroveItem(
        id: row['id'] as String,
        collectionId: row['collection_id'] as String,
        authorDevice: row['author_device'] as String,
        kind: ItemKind.parse(row['kind'] as String?),
        createdAt: (row['created_at'] as int?) ?? 0,
        hlc: (row['hlc'] as String?) ?? '',
        body: row['body'] as String?,
        meta: _decodeMeta(row['meta'] as String?),
        replyTo: row['reply_to'] as String?,
        editedAt: row['edited_at'] as int?,
        pinned: ((row['pinned'] as int?) ?? 0) == 1,
        starred: ((row['starred'] as int?) ?? 0) == 1,
        deleted: ((row['deleted'] as int?) ?? 0) == 1,
      );

  static Map<String, dynamic> _decodeMeta(String? raw) {
    if (raw == null || raw.isEmpty) {
      return const <String, dynamic>{};
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return const <String, dynamic>{};
  }

  /// Load attachments for a batch of items in one query (avoids N+1).
  Map<String, List<Attachment>> attachmentsFor(List<String> itemIds) {
    if (itemIds.isEmpty) {
      return <String, List<Attachment>>{};
    }
    final String inClause = List<String>.filled(itemIds.length, '?').join(',');
    final ResultSet rs = _db.select('SELECT * FROM attachments WHERE item_id IN ($inClause)', itemIds);
    final Map<String, List<Attachment>> out = <String, List<Attachment>>{};
    for (final Row row in rs) {
      final Attachment att = _attachmentFromRow(row);
      (out[att.itemId] ??= <Attachment>[]).add(att);
    }
    for (final List<Attachment> list in out.values) {
      list.sort((Attachment a, Attachment b) => a.createdAt.compareTo(b.createdAt));
    }
    return out;
  }

  Attachment _attachmentFromRow(Row row) => Attachment(
        id: row['id'] as String,
        itemId: row['item_id'] as String,
        hash: row['hash'] as String,
        size: (row['size'] as int?) ?? 0,
        name: row['name'] as String?,
        mime: row['mime'] as String?,
        width: row['width'] as int?,
        height: row['height'] as int?,
        durationMs: row['duration_ms'] as int?,
        status: AttachmentStatus.parse(row['status'] as String?),
        createdAt: (row['created_at'] as int?) ?? 0,
      );

  List<TroveItem> _hydrate(List<TroveItem> items) {
    if (items.isEmpty) {
      return items;
    }
    final Map<String, List<Attachment>> atts = attachmentsFor(items.map((TroveItem i) => i.id).toList());
    return items
        .map((TroveItem i) => atts.containsKey(i.id) ? i.copyWith(attachments: atts[i.id]) : i)
        .toList();
  }

  TroveItem? item(String id) {
    final ResultSet rs = _db.select('SELECT * FROM items WHERE id = ?', <Object?>[id]);
    if (rs.isEmpty) {
      return null;
    }
    final TroveItem item = _itemFromRow(rs.first);
    return _hydrate(<TroveItem>[item]).first;
  }

  /// Page of items in a collection, newest first. Keyset pagination on
  /// (created_at, id) so it stays stable while new items arrive.
  List<TroveItem> itemsInCollection(
    String collectionId, {
    int limit = 100,
    int? beforeCreatedAt,
    String? beforeId,
  }) {
    List<Object?> params = <Object?>[collectionId];
    String where = 'collection_id = ? AND deleted = 0';
    if (beforeCreatedAt != null && beforeId != null) {
      where += ' AND (created_at < ? OR (created_at = ? AND id < ?))';
      params = <Object?>[collectionId, beforeCreatedAt, beforeCreatedAt, beforeId];
    }
    params = <Object?>[...params, limit];
    final ResultSet rs = _db.select('SELECT * FROM items WHERE $where ORDER BY created_at DESC, id DESC LIMIT ?', params);
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  /// Everything pinned in a collection, for the header strip.
  List<TroveItem> pinnedItems(String collectionId) {
    final ResultSet rs = _db.select(
      'SELECT * FROM items WHERE collection_id = ? AND pinned = 1 AND deleted = 0 ORDER BY created_at DESC',
      <Object?>[collectionId],
    );
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  /// Newest items across every collection (the CLI's `trove list`).
  List<TroveItem> recentItems({int limit = 20}) {
    final ResultSet rs = _db.select(
      'SELECT * FROM items WHERE deleted = 0 ORDER BY created_at DESC, id DESC LIMIT ?',
      <Object?>[limit],
    );
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  List<TroveItem> starredItems({int limit = 200}) {
    final ResultSet rs = _db.select(
      'SELECT * FROM items WHERE starred = 1 AND deleted = 0 ORDER BY created_at DESC LIMIT ?',
      <Object?>[limit],
    );
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  TroveItem? itemBefore(String collectionId, int createdAt, String id) {
    final ResultSet rs = _db.select(
      'SELECT * FROM items WHERE collection_id = ? AND deleted = 0 AND (created_at < ? OR (created_at = ? AND id < ?)) ORDER BY created_at DESC, id DESC LIMIT 1',
      <Object?>[collectionId, createdAt, createdAt, id],
    );
    if (rs.isEmpty) {
      return null;
    }
    return _hydrate(<TroveItem>[_itemFromRow(rs.first)]).first;
  }

  /// Delta feed for sync: every row whose HLC is past [cursor], in HLC order.
  List<TroveItem> itemsForSync(String cursor, {int limit = 200}) {
    final ResultSet rs = _db.select(
      'SELECT * FROM items WHERE hlc > ? ORDER BY hlc ASC LIMIT ?',
      <Object?>[cursor, limit],
    );
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  int itemCountAfterCursor(String cursor) {
    final Row row = _db.select('SELECT count(*) AS c FROM items WHERE hlc > ?', <Object?>[cursor]).first;
    return (row['c'] as int?) ?? 0;
  }

  /// Fingerprints referenced by live items that we do not have bytes for.
  List<Attachment> missingAttachments({int limit = 200}) {
    final ResultSet rs = _db.select('''
      SELECT a.* FROM attachments a
      JOIN items i ON i.id = a.item_id
      WHERE a.status = 'missing' AND i.deleted = 0
      ORDER BY a.created_at ASC LIMIT ?
      ''', <Object?>[limit]);
    return rs.map(_attachmentFromRow).toList();
  }

  void markAttachmentStatus(String attachmentId, AttachmentStatus status) {
    _db.execute('UPDATE attachments SET status = ? WHERE id = ?', <Object?>[status.name, attachmentId]);
  }

  void markHashReady(String hash) {
    _db.execute("UPDATE attachments SET status = 'ready' WHERE hash = ? AND status = 'missing'", <Object?>[hash]);
  }

  /// All attachment rows still needed for a hash (to know when bytes can go).
  bool hashStillReferenced(String hash) {
    final Row row = _db.select('SELECT count(*) AS c FROM attachments WHERE hash = ?', <Object?>[hash]).first;
    return ((row['c'] as int?) ?? 0) > 0;
  }

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  /// Full text search. FTS5 with a LIKE fallback on builds without it.
  /// [query] is user input: we quote every token so MATCH syntax cannot be
  /// abused and so a trailing `*` gives prefix matching.
  List<TroveItem> search(
    String query, {
    String? collectionId,
    Set<ItemKind> kinds = const <ItemKind>{},
    bool starredOnly = false,
    bool includeDeleted = false,
    int limit = 100,
  }) {
    final String trimmed = query.trim();
    if (trimmed.isEmpty && kinds.isEmpty && !starredOnly && collectionId == null) {
      return <TroveItem>[];
    }

    final List<String> conditions = <String>[];
    final List<Object?> params = <Object?>[];

    if (trimmed.isNotEmpty) {
      if (_hasFts) {
        final String match = _ftsMatchQuery(trimmed);
        if (match.isNotEmpty) {
          conditions.add('items.id IN (SELECT id FROM items_fts WHERE items_fts MATCH ?)');
          params.add(match);
        } else {
          conditions.add('items.body LIKE ?');
          params.add('%$trimmed%');
        }
      } else {
        conditions.add('items.body LIKE ?');
        params.add('%$trimmed%');
      }
    }
    if (!includeDeleted) {
      conditions.add('items.deleted = 0');
    }
    if (collectionId != null) {
      conditions.add('items.collection_id = ?');
      params.add(collectionId);
    }
    if (kinds.isNotEmpty) {
      conditions.add('items.kind IN (${List<String>.filled(kinds.length, '?').join(',')})');
      params.addAll(kinds.map((ItemKind k) => k.name));
    }
    if (starredOnly) {
      conditions.add('items.starred = 1');
    }

    final String where = conditions.isEmpty ? '' : 'WHERE ${conditions.join(' AND ')}';
    params.add(limit);
    final ResultSet rs = _db.select('SELECT items.* FROM items $where ORDER BY items.created_at DESC, items.id DESC LIMIT ?', params);
    return _hydrate(rs.map(_itemFromRow).toList());
  }

  static String _ftsMatchQuery(String input) {
    final List<String> tokens = input
        .split(RegExp(r'[^\p{L}\p{N}_]+', unicode: true))
        .where((String t) => t.isNotEmpty)
        .take(12)
        .toList();
    if (tokens.isEmpty) {
      return '';
    }
    return tokens.map((String t) => '"${t.replaceAll('"', '""')}"*').join(' ');
  }

  /// Media gallery for a collection (or everything).
  List<Attachment> mediaGallery({String? collectionId, AttachmentKindFilter filter = AttachmentKindFilter.media, int limit = 300, int? before}) {
    final List<String> conditions = <String>['i.deleted = 0'];
    final List<Object?> params = <Object?>[];
    if (collectionId != null) {
      conditions.add('i.collection_id = ?');
      params.add(collectionId);
    }
    switch (filter) {
      case AttachmentKindFilter.images:
        conditions.add("a.mime LIKE 'image/%'");
      case AttachmentKindFilter.videos:
        conditions.add("a.mime LIKE 'video/%'");
      case AttachmentKindFilter.audio:
        conditions.add("a.mime LIKE 'audio/%'");
      case AttachmentKindFilter.files:
        conditions.add("a.mime NOT LIKE 'image/%' AND a.mime NOT LIKE 'video/%' AND a.mime NOT LIKE 'audio/%'");
      case AttachmentKindFilter.media:
        conditions.add("(a.mime LIKE 'image/%' OR a.mime LIKE 'video/%' OR a.mime LIKE 'audio/%')");
    }
    if (before != null) {
      conditions.add('a.created_at < ?');
      params.add(before);
    }
    params.add(limit);
    final ResultSet rs = _db.select('''
      SELECT a.* FROM attachments a JOIN items i ON i.id = a.item_id
      WHERE ${conditions.join(' AND ')}
      ORDER BY a.created_at DESC LIMIT ?
      ''', params);
    return rs.map(_attachmentFromRow).toList();
  }

  /// Storage statistics for the settings screen.
  Map<String, int> storageBreakdown() {
    final Map<String, int> out = <String, int>{};
    final ResultSet rs = _db.select('''
      SELECT CASE
        WHEN a.mime LIKE 'image/%' THEN 'photos'
        WHEN a.mime LIKE 'video/%' THEN 'videos'
        WHEN a.mime LIKE 'audio/%' THEN 'audio'
        ELSE 'files' END AS bucket,
        sum(a.size) AS bytes
      FROM attachments a JOIN items i ON i.id = a.item_id
      WHERE i.deleted = 0 GROUP BY bucket
      ''');
    for (final Row row in rs) {
      out[row['bucket'] as String] = (row['bytes'] as int?) ?? 0;
    }
    return out;
  }

  /// Fingerprints that no longer belong to any attachment row.
  List<String> unusedHashes(List<String> allHashes) {
    final List<String> unused = <String>[];
    for (final String hash in allHashes) {
      if (!hashStillReferenced(hash)) {
        unused.add(hash);
      }
    }
    return unused;
  }

  // ---------------------------------------------------------------------------
  // Peers / sync bookkeeping
  // ---------------------------------------------------------------------------

  void savePeer({
    required String deviceId,
    required String name,
    required String platform,
    String? cursorIn,
    String? cursorOut,
    int? lastSyncAt,
    String? lastAddress,
    List<String>? manualAddresses,
  }) {
    _db.execute('''
      INSERT INTO peers(device_id, name, platform, cursor_in, cursor_out, last_sync_at, last_address, manual_addresses)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(device_id) DO UPDATE SET
        name = excluded.name,
        platform = excluded.platform,
        cursor_in = coalesce(excluded.cursor_in, peers.cursor_in),
        cursor_out = coalesce(excluded.cursor_out, peers.cursor_out),
        last_sync_at = coalesce(excluded.last_sync_at, peers.last_sync_at),
        last_address = coalesce(excluded.last_address, peers.last_address),
        manual_addresses = coalesce(excluded.manual_addresses, peers.manual_addresses)
      ''', <Object?>[
      deviceId,
      name,
      platform,
      cursorIn ?? '',
      cursorOut ?? '',
      lastSyncAt ?? 0,
      lastAddress,
      manualAddresses == null ? null : jsonEncode(manualAddresses),
    ]);
  }

  void updateCursor({required String deviceId, String? cursorIn, String? cursorOut}) {
    if (cursorIn == null && cursorOut == null) {
      return;
    }
    _db.execute('''
      UPDATE peers SET
        cursor_in = coalesce(?, cursor_in),
        cursor_out = coalesce(?, cursor_out),
        last_sync_at = ?
      WHERE device_id = ?
      ''', <Object?>[cursorIn, cursorOut, DateTime.now().millisecondsSinceEpoch, deviceId]);
  }

  List<PeerRecord> peers() {
    final ResultSet rs = _db.select('SELECT * FROM peers ORDER BY last_sync_at DESC');
    return rs.map((Row row) {
      List<String> manual = <String>[];
      final String? raw = row['manual_addresses'] as String?;
      if (raw != null && raw.isNotEmpty) {
        try {
          final Object? decoded = jsonDecode(raw);
          if (decoded is List) {
            manual = decoded.map((Object? e) => '$e').toList();
          }
        } catch (_) {}
      }
      return PeerRecord(
        deviceId: row['device_id'] as String,
        name: (row['name'] as String?) ?? '',
        platform: (row['platform'] as String?) ?? '',
        cursorIn: (row['cursor_in'] as String?) ?? '',
        cursorOut: (row['cursor_out'] as String?) ?? '',
        lastSyncAt: (row['last_sync_at'] as int?) ?? 0,
        lastAddress: row['last_address'] as String?,
        manualAddresses: manual,
      );
    }).toList();
  }

  PeerRecord? peer(String deviceId) {
    for (final PeerRecord record in peers()) {
      if (record.deviceId == deviceId) {
        return record;
      }
    }
    return null;
  }

  void deletePeer(String deviceId) {
    _db.execute('DELETE FROM peers WHERE device_id = ?', <Object?>[deviceId]);
    _db.execute('DELETE FROM devices WHERE id = ?', <Object?>[deviceId]);
  }

  // ---------------------------------------------------------------------------
  // Backup / export
  // ---------------------------------------------------------------------------

  /// Dump everything that defines the vault, for a portable backup.
  Map<String, dynamic> exportAll() {
    final List<Map<String, dynamic>> cols = _db
        .select('SELECT * FROM collections ORDER BY created_at ASC')
        .map((Row row) => _collectionFromRow(row).toWire())
        .toList();
    final List<Map<String, dynamic>> items = _db
        .select('SELECT * FROM items ORDER BY created_at ASC')
        .map((Row row) {
      final TroveItem item = _hydrate(<TroveItem>[_itemFromRow(row)]).first;
      return <String, dynamic>{
        ...item.toWire(),
        'status': <String, String>{
          for (final Attachment a in item.attachments) a.id: a.status.name,
        },
      };
    }).toList();
    return <String, dynamic>{
      'schema': schemaVersion,
      'exportedAt': DateTime.now().millisecondsSinceEpoch,
      'deviceId': deviceId,
      'meta': <String, String>{
        for (final String key in <String>['vaultId', 'vaultCreatedAt', 'deviceName', 'vaultName']) if (meta(key) != null) key: meta(key)!,
      },
      'collections': cols,
      'items': items,
    };
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    try {
      _db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } catch (_) {}
    _db.close();
    if (!_localChanges.isClosed) {
      _localChanges.close();
    }
  }

  /// Test/debug helper: raw row counts.
  Map<String, int> debugCounts() {
    final Map<String, int> out = <String, int>{};
    for (final String table in <String>['items', 'collections', 'attachments', 'devices', 'peers']) {
      final Row row = _db.select('SELECT count(*) AS c FROM $table').first;
      out[table] = (row['c'] as int?) ?? 0;
    }
    return out;
  }

  /// Only for tests: force an HLC value onto a row.
  void debugSetHlc(String itemId, String hlc) {
    _db.execute('UPDATE items SET hlc = ? WHERE id = ?', <Object?>[hlc, itemId]);
  }
}

enum AttachmentKindFilter { media, images, videos, audio, files }

class PeerRecord {
  const PeerRecord({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.cursorIn,
    required this.cursorOut,
    required this.lastSyncAt,
    this.lastAddress,
    this.manualAddresses = const <String>[],
  });

  final String deviceId;
  final String name;
  final String platform;

  /// Highest HLC we have received from this peer.
  final String cursorIn;

  /// Highest HLC we believe the peer has received from us.
  final String cursorOut;
  final int lastSyncAt;
  final String? lastAddress;
  final List<String> manualAddresses;

  PeerRecord copyWith({String? name, String? platform, String? cursorIn, String? cursorOut, int? lastSyncAt, String? lastAddress, List<String>? manualAddresses}) {
    return PeerRecord(
      deviceId: deviceId,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      cursorIn: cursorIn ?? this.cursorIn,
      cursorOut: cursorOut ?? this.cursorOut,
      lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      lastAddress: lastAddress ?? this.lastAddress,
      manualAddresses: manualAddresses ?? this.manualAddresses,
    );
  }
}
