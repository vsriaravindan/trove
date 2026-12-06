import 'dart:convert';
import 'dart:typed_data';

/// What a message inside a collection is.
///
/// Deliberately small: everything the app shows is one of these, and every one
/// of them can carry a caption and attachments.
enum ItemKind {
  text,
  image,
  video,
  audio,
  file,
  link;

  static ItemKind parse(String? raw) {
    for (final ItemKind kind in ItemKind.values) {
      if (kind.name == raw) {
        return kind;
      }
    }
    return ItemKind.text;
  }

  bool get isMedia => this == ItemKind.image || this == ItemKind.video || this == ItemKind.audio;

  /// What kind of message an attachment implies.
  static ItemKind forMime(String? mime, String? name) {
    final String m = (mime ?? '').toLowerCase();
    final String n = (name ?? '').toLowerCase();
    if (m.startsWith('image/')) {
      return ItemKind.image;
    }
    if (m.startsWith('video/')) {
      return ItemKind.video;
    }
    if (m.startsWith('audio/')) {
      return ItemKind.audio;
    }
    if (RegExp(r'\.(jpe?g|png|gif|webp|bmp|heic|heif|avif)$').hasMatch(n)) {
      return ItemKind.image;
    }
    if (RegExp(r'\.(mp4|mov|mkv|webm|avi|m4v|3gp)$').hasMatch(n)) {
      return ItemKind.video;
    }
    if (RegExp(r'\.(mp3|m4a|aac|ogg|opus|wav|flac|amr)$').hasMatch(n)) {
      return ItemKind.audio;
    }
    return ItemKind.file;
  }
}

enum AttachmentStatus {
  /// Referenced by an item, bytes not present locally yet.
  missing,

  /// Bytes present and verified.
  ready;

  static AttachmentStatus parse(String? raw) => raw == 'ready' ? ready : missing;
}

/// One file belonging to one item.
class Attachment {
  const Attachment({
    required this.id,
    required this.itemId,
    required this.hash,
    required this.size,
    this.name,
    this.mime,
    this.width,
    this.height,
    this.durationMs,
    this.status = AttachmentStatus.missing,
    this.createdAt = 0,
  });

  final String id;
  final String itemId;

  /// Content fingerprint (see `fingerprintFile` in crypto.dart).
  final String hash;
  final int size;
  final String? name;
  final String? mime;
  final int? width;
  final int? height;
  final int? durationMs;
  final AttachmentStatus status;
  final int createdAt;

  bool get isImage => (mime ?? '').startsWith('image/');
  bool get isVideo => (mime ?? '').startsWith('video/');

  Attachment copyWith({
    String? id,
    String? itemId,
    String? hash,
    int? size,
    String? name,
    String? mime,
    int? width,
    int? height,
    int? durationMs,
    AttachmentStatus? status,
    int? createdAt,
  }) {
    return Attachment(
      id: id ?? this.id,
      itemId: itemId ?? this.itemId,
      hash: hash ?? this.hash,
      size: size ?? this.size,
      name: name ?? this.name,
      mime: mime ?? this.mime,
      width: width ?? this.width,
      height: height ?? this.height,
      durationMs: durationMs ?? this.durationMs,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'hash': hash,
        'size': size,
        if (name != null) 'name': name,
        if (mime != null) 'mime': mime,
        if (width != null) 'w': width,
        if (height != null) 'h': height,
        if (durationMs != null) 'dur': durationMs,
      };

  static Attachment fromJson(Map<String, dynamic> json, {required String itemId, AttachmentStatus status = AttachmentStatus.missing}) {
    return Attachment(
      id: (json['id'] as String?) ?? '',
      itemId: itemId,
      hash: (json['hash'] as String?) ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
      name: json['name'] as String?,
      mime: json['mime'] as String?,
      width: (json['w'] as num?)?.toInt(),
      height: (json['h'] as num?)?.toInt(),
      durationMs: (json['dur'] as num?)?.toInt(),
      status: status,
    );
  }

  @override
  bool operator ==(Object other) => other is Attachment && other.id == id && other.hash == hash && other.status == status;

  @override
  int get hashCode => Object.hash(id, hash, status);
}

/// A message: text, a photo, a voice note, a file, a link.
///
/// Conflict policy is whole-row last-writer-wins on [hlc]. Partial field merge
/// is intentionally not attempted: with a single human writing, competing
/// field edits are rare, and whole-row LWW is trivial to reason about and to
/// prove convergent.
class TroveItem {
  const TroveItem({
    required this.id,
    required this.collectionId,
    required this.authorDevice,
    required this.kind,
    required this.createdAt,
    required this.hlc,
    this.body,
    this.meta = const <String, dynamic>{},
    this.replyTo,
    this.editedAt,
    this.pinned = false,
    this.starred = false,
    this.deleted = false,
    this.attachments = const <Attachment>[],
  });

  final String id;
  final String collectionId;
  final String authorDevice;
  final ItemKind kind;
  final int createdAt;

  /// Sortable HLC string; last mutation wins.
  final String hlc;
  final String? body;
  final Map<String, dynamic> meta;
  final String? replyTo;
  final int? editedAt;
  final bool pinned;
  final bool starred;
  final bool deleted;
  final List<Attachment> attachments;

  bool get hasAttachments => attachments.isNotEmpty;
  DateTime get createdAtTime => DateTime.fromMillisecondsSinceEpoch(createdAt);

  Attachment? get primaryAttachment => attachments.isEmpty ? null : attachments.first;

  String get previewText {
    if (deleted) {
      return 'Message removed';
    }
    if (kind == ItemKind.link) {
      final String title = (meta['linkTitle'] as String?)?.trim() ?? '';
      if (title.isNotEmpty) {
        return title;
      }
      return body ?? '';
    }
    final String text = body?.trim() ?? '';
    if (text.isNotEmpty) {
      return text;
    }
    switch (kind) {
      case ItemKind.image:
        return attachments.length > 1 ? '${attachments.length} photos' : 'Photo';
      case ItemKind.video:
        return 'Video';
      case ItemKind.audio:
        return 'Voice note';
      case ItemKind.file:
        return attachments.isEmpty ? 'File' : (attachments.first.name ?? 'File');
      case ItemKind.text:
      case ItemKind.link:
        return '';
    }
  }

  TroveItem copyWith({
    String? id,
    String? collectionId,
    String? authorDevice,
    ItemKind? kind,
    int? createdAt,
    String? hlc,
    String? body,
    Map<String, dynamic>? meta,
    String? replyTo,
    int? editedAt,
    bool? pinned,
    bool? starred,
    bool? deleted,
    List<Attachment>? attachments,
  }) {
    return TroveItem(
      id: id ?? this.id,
      collectionId: collectionId ?? this.collectionId,
      authorDevice: authorDevice ?? this.authorDevice,
      kind: kind ?? this.kind,
      createdAt: createdAt ?? this.createdAt,
      hlc: hlc ?? this.hlc,
      body: body ?? this.body,
      meta: meta ?? this.meta,
      replyTo: replyTo ?? this.replyTo,
      editedAt: editedAt ?? this.editedAt,
      pinned: pinned ?? this.pinned,
      starred: starred ?? this.starred,
      deleted: deleted ?? this.deleted,
      attachments: attachments ?? this.attachments,
    );
  }

  /// Wire format used by the sync protocol. Keys are short because every item
  /// crosses the wire at least once per peer.
  Map<String, dynamic> toWire() => <String, dynamic>{
        'id': id,
        'c': collectionId,
        'd': authorDevice,
        'k': kind.name,
        't': createdAt,
        'h': hlc,
        if (body != null) 'b': body,
        if (meta.isNotEmpty) 'm': meta,
        if (replyTo != null) 'r': replyTo,
        if (editedAt != null) 'e': editedAt,
        if (pinned) 'p': 1,
        if (starred) 's': 1,
        if (deleted) 'x': 1,
        if (attachments.isNotEmpty) 'a': attachments.map((Attachment a) => a.toJson()).toList(),
      };

  static TroveItem fromWire(Map<String, dynamic> json) {
    final String id = (json['id'] as String?) ?? '';
    final List<Attachment> atts = <Attachment>[];
    final Object? rawAtts = json['a'];
    if (rawAtts is List) {
      for (final Object? entry in rawAtts) {
        if (entry is Map) {
          atts.add(Attachment.fromJson(Map<String, dynamic>.from(entry), itemId: id));
        }
      }
    }
    return TroveItem(
      id: id,
      collectionId: (json['c'] as String?) ?? '',
      authorDevice: (json['d'] as String?) ?? '',
      kind: ItemKind.parse(json['k'] as String?),
      createdAt: (json['t'] as num?)?.toInt() ?? 0,
      hlc: (json['h'] as String?) ?? '',
      body: json['b'] as String?,
      meta: json['m'] is Map ? Map<String, dynamic>.from(json['m'] as Map) : const <String, dynamic>{},
      replyTo: json['r'] as String?,
      editedAt: (json['e'] as num?)?.toInt(),
      pinned: (json['p'] as num?)?.toInt() == 1,
      starred: (json['s'] as num?)?.toInt() == 1,
      deleted: (json['x'] as num?)?.toInt() == 1,
      attachments: atts,
    );
  }

  @override
  String toString() => 'TroveItem(${id.substring(0, id.length.clamp(0, 8))} ${kind.name} $hlc)';
}

/// A collection is what a WhatsApp user would call a chat — but there is only
/// ever one person in it. Renamed because "sending a message to a chat" made no
/// sense for a personal vault.
class Collection {
  const Collection({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.hlc,
    this.emoji,
    this.color,
    this.sortKey = 0,
    this.archived = false,
    this.deleted = false,
  });

  final String id;
  final String name;
  final int createdAt;
  final String hlc;
  final String? emoji;
  final String? color;
  final double sortKey;
  final bool archived;
  final bool deleted;

  DateTime get createdAtTime => DateTime.fromMillisecondsSinceEpoch(createdAt);

  Collection copyWith({
    String? name,
    String? emoji,
    String? color,
    double? sortKey,
    bool? archived,
    bool? deleted,
    String? hlc,
  }) {
    return Collection(
      id: id,
      name: name ?? this.name,
      createdAt: createdAt,
      hlc: hlc ?? this.hlc,
      emoji: emoji ?? this.emoji,
      color: color ?? this.color,
      sortKey: sortKey ?? this.sortKey,
      archived: archived ?? this.archived,
      deleted: deleted ?? this.deleted,
    );
  }

  Map<String, dynamic> toWire() => <String, dynamic>{
        'id': id,
        'n': name,
        't': createdAt,
        'h': hlc,
        if (emoji != null) 'e': emoji,
        if (color != null) 'col': color,
        'o': sortKey,
        if (archived) 'ar': 1,
        if (deleted) 'x': 1,
      };

  static Collection fromWire(Map<String, dynamic> json) {
    return Collection(
      id: (json['id'] as String?) ?? '',
      name: (json['n'] as String?) ?? 'Untitled',
      createdAt: (json['t'] as num?)?.toInt() ?? 0,
      hlc: (json['h'] as String?) ?? '',
      emoji: json['e'] as String?,
      color: json['col'] as String?,
      sortKey: (json['o'] as num?)?.toDouble() ?? 0,
      archived: (json['ar'] as num?)?.toInt() == 1,
      deleted: (json['x'] as num?)?.toInt() == 1,
    );
  }
}

/// A device that knows the vault key.
class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.name,
    required this.platform,
    required this.createdAt,
    this.lastSeenAt = 0,
    this.isSelf = false,
    this.revoked = false,
  });

  final String id;
  final String name;
  final String platform;
  final int createdAt;
  final int lastSeenAt;
  final bool isSelf;
  final bool revoked;

  DeviceInfo copyWith({String? name, int? lastSeenAt, bool? revoked, bool? isSelf}) {
    return DeviceInfo(
      id: id,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      createdAt: createdAt,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      isSelf: isSelf ?? this.isSelf,
      revoked: revoked ?? this.revoked,
    );
  }
}

/// Progress of an in-flight attachment transfer, for the UI.
class TransferProgress {
  const TransferProgress({
    required this.hash,
    required this.done,
    required this.total,
    required this.direction,
    this.failed = false,
  });

  final String hash;
  final int done;
  final int total;
  final String direction;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0, 1);
}

/// Everything the UI needs to know about the sync subsystem, in one object so a
/// single ValueListenable can drive the status chips.
class SyncStatus {
  const SyncStatus({
    this.running = false,
    this.peerCount = 0,
    this.peers = const <PeerStatus>[],
    this.lastSyncAt,
    this.lastError,
    this.transfers = const <TransferProgress>[],
  });

  final bool running;
  final int peerCount;
  final List<PeerStatus> peers;
  final DateTime? lastSyncAt;
  final String? lastError;
  final List<TransferProgress> transfers;

  SyncStatus copyWith({
    bool? running,
    List<PeerStatus>? peers,
    DateTime? lastSyncAt,
    String? lastError,
    List<TransferProgress>? transfers,
  }) {
    return SyncStatus(
      running: running ?? this.running,
      peerCount: peers?.length ?? peerCount,
      peers: peers ?? this.peers,
      lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      lastError: lastError,
      transfers: transfers ?? this.transfers,
    );
  }
}

class PeerStatus {
  const PeerStatus({
    required this.deviceId,
    required this.name,
    required this.platform,
    this.connected = false,
    this.address,
    this.lastSyncAt,
    this.itemsIn = 0,
    this.itemsOut = 0,
  });

  final String deviceId;
  final String name;
  final String platform;
  final bool connected;
  final String? address;
  final DateTime? lastSyncAt;
  final int itemsIn;
  final int itemsOut;

  PeerStatus copyWith({
    String? name,
    bool? connected,
    String? address,
    DateTime? lastSyncAt,
    int? itemsIn,
    int? itemsOut,
  }) {
    return PeerStatus(
      deviceId: deviceId,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      connected: connected ?? this.connected,
      address: address ?? this.address,
      lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      itemsIn: itemsIn ?? this.itemsIn,
      itemsOut: itemsOut ?? this.itemsOut,
    );
  }
}

/// Convenience: JSON round trip through a String for settings-like blobs.
String encodeJson(Object? value) => jsonEncode(value);

Map<String, dynamic> decodeJsonObject(String text) {
  final Object? decoded = jsonDecode(text);
  if (decoded is Map) {
    return Map<String, dynamic>.from(decoded);
  }
  return <String, dynamic>{};
}

Uint8List utf8Bytes(String text) => Uint8List.fromList(utf8.encode(text));
