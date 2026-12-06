import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/blobs.dart';
import '../core/crypto.dart';
import '../core/db.dart';
import '../core/hlc.dart';
import '../core/models.dart';
import 'channel.dart';
import 'protocol.dart';

/// Counters handed to the UI so it can show "syncing, 3 files left".
class SyncSessionStats {
  const SyncSessionStats({this.itemsIn = 0, this.itemsOut = 0, this.bytesIn = 0, this.bytesOut = 0});

  final int itemsIn;
  final int itemsOut;
  final int bytesIn;
  final int bytesOut;
}

/// One live sync conversation with one peer.
///
/// The session is symmetric: both ends announce what they already have, both
/// push their deltas, both ask for attachments they are missing, and then the
/// connection stays open so the next local message reaches the peer in
/// milliseconds instead of waiting for the next polling round.
///
/// Ordering guarantees come from HLCs alone:
///  * a peer pushes every row whose HLC is greater than the cursor it was told
///    the other side has,
///  * the receiver only advances its cursor after the batch is committed,
///  * if the process dies mid-batch the next session simply re-sends from the
///    last committed cursor (at-least-once; the merge is idempotent).
class SyncSession {
  SyncSession({
    required this.channel,
    required this.db,
    required this.blobs,
    required this.crypto,
    required this.selfDeviceId,
    required this.onRemoteHlc,
    this.onStats,
    this.onItemApplied,
  });

  final SecureChannel channel;
  final VaultDb db;
  final BlobStore blobs;
  final VaultCrypto crypto;
  final String selfDeviceId;
  final void Function(Hlc hlc) onRemoteHlc;
  final void Function(SyncSessionStats stats)? onStats;
  final void Function(List<TroveItem> items)? onItemApplied;

  String get peerDeviceId => channel.remote.deviceId;

  /// `host:port` the peer can be reached on, from what it told us in the
  /// handshake. Null when the peer is an older build that does not send a port.
  String? _dialBackAddress() {
    final int port = channel.remote.listenPort;
    final String? host = channel.remoteHost;
    if (port <= 0 || host == null || host.isEmpty) {
      return null;
    }
    return '$host:$port';
  }

  bool _closed = false;
  bool _pushing = false;
  bool _pushPending = false;
  String? _peerCursor; // what the peer has received from us
  String _sentCursor = '';
  String _recvCursor = '';
  Timer? _pingTimer;
  DateTime? _lastFrameAt;

  // Incoming attachment state.
  _IncomingBlob? _incoming;
  final Set<String> _requested = <String>{};

  // Outgoing attachment queue.
  final List<String> _blobSendQueue = <String>[];
  bool _sendingBlobs = false;

  int _itemsIn = 0;
  int _itemsOut = 0;
  int _bytesIn = 0;
  int _bytesOut = 0;

  bool get isClosed => _closed;

  /// Run the session until the peer goes away or [close] is called.
  Future<void> run() async {
    final PeerRecord? record = db.peer(peerDeviceId);
    _recvCursor = record?.cursorIn ?? '';
    _sentCursor = record?.cursorOut ?? '';

    db.savePeer(
      deviceId: peerDeviceId,
      name: channel.remote.deviceName,
      platform: channel.remote.platform,
      // Remember where this peer lives so either side can dial back without
      // waiting for the other to reconnect (tether/Wi-Fi addresses change).
      lastAddress: _dialBackAddress(),
    );
    db.touchDevice(peerDeviceId);

    _pingTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_closed) {
        return;
      }
      final DateTime? last = _lastFrameAt;
      if (last != null && DateTime.now().difference(last) > const Duration(seconds: 75)) {
        // Peer stopped answering pings: drop the session; the manager will
        // reconnect on its own schedule.
        unawaited(close());
        return;
      }
      unawaited(channel.send(FrameType.ping, jsonPayload(<String, dynamic>{'t': DateTime.now().millisecondsSinceEpoch})).catchError((Object _) {}));
    });

    try {
      // Announce what we already have. The peer answers with the same, and
      // that is what tells each side where to start pushing from.
      await channel.send(
        FrameType.state,
        jsonPayload(<String, dynamic>{
          'id': selfDeviceId,
          'cursorIn': _recvCursor,
          'cursorOut': _sentCursor,
          'items': db.itemCount,
          'name': db.meta('deviceName') ?? 'Trove',
          'platform': Platform.operatingSystem,
        }),
      );

      while (!_closed) {
        final SyncFrame frame = await channel.next(timeout: const Duration(seconds: 90));
        _lastFrameAt = DateTime.now();
        await _dispatch(frame);
      }
    } on ConnectionClosed {
      // Normal: peer closed, laptop slept, network changed.
    } on TimeoutException {
      // Idle too long.
    } catch (_) {
      // Anything else tears the session down; the manager retries.
    } finally {
      await _finish();
    }
  }

  Future<void> _finish() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _pushing = false;
    final _IncomingBlob? incoming = _incoming;
    _incoming = null;
    if (incoming != null) {
      await incoming.abort();
    }
    try {
      db.savePeer(
        deviceId: peerDeviceId,
        name: channel.remote.deviceName,
        platform: channel.remote.platform,
        cursorIn: _recvCursor,
        cursorOut: _sentCursor,
        lastSyncAt: DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {
      // Vault closed mid-session.
    }
    _report();
  }

  Future<void> _dispatch(SyncFrame frame) async {
    switch (frame.type) {
      case FrameType.state:
        final Map<String, dynamic> json = frame.asJson();
        final String peerCursorIn = (json['cursorIn'] as String?) ?? '';
        // The peer tells us how far it has received OUR changes: anything newer
        // is worth sending.
        _peerCursor = peerCursorIn;
        db.savePeer(
          deviceId: peerDeviceId,
          name: (json['name'] as String?) ?? channel.remote.deviceName,
          platform: (json['platform'] as String?) ?? channel.remote.platform,
          lastSyncAt: DateTime.now().millisecondsSinceEpoch,
        );
        db.touchDevice(peerDeviceId);
        await _requestMissingBlobs();
        unawaited(_pushLoop());
        break;

      case FrameType.syncBatch:
        await _applyBatch(frame.asJson());
        break;

      case FrameType.syncDone:
        _report();
        break;

      case FrameType.wantBlobs:
        final Map<String, dynamic> json = frame.asJson();
        final Object? hashes = json['hashes'];
        if (hashes is List) {
          for (final Object? h in hashes) {
            if (h is String) {
              _blobSendQueue.add(h);
            }
          }
          unawaited(_drainBlobQueue());
        }
        break;

      case FrameType.blobStart:
        await _onBlobStart(frame.asJson());
        break;

      case FrameType.blobChunk:
        await _onBlobChunk(frame.payload);
        break;

      case FrameType.blobEnd:
        await _onBlobEnd(frame.asJson());
        break;

      case FrameType.blobError:
        final Map<String, dynamic> json = frame.asJson();
        _requested.remove(json['hash']);
        break;

      case FrameType.ping:
        await channel.send(FrameType.pong, jsonPayload(<String, dynamic>{'t': DateTime.now().millisecondsSinceEpoch}));
        break;

      case FrameType.pong:
        break;

      case FrameType.bye:
        await close();
        break;

      case FrameType.errorFrame:
        final Map<String, dynamic> json = frame.asJson();
        throw StateError('peer error: ${json['message']}');

      default:
        // Unknown frame: ignore rather than kill the connection. A newer peer
        // may send types we don't understand yet.
        break;
    }
  }

  // ---------------------------------------------------------------------------
  // Outgoing: items
  // ---------------------------------------------------------------------------

  void notifyLocalChange() {
    if (_closed) {
      return;
    }
    if (_pushing) {
      _pushPending = true;
      return;
    }
    unawaited(_pushLoop());
  }

  Future<void> _pushLoop() async {
    if (_closed || _pushing) {
      return;
    }
    final String? peerCursor = _peerCursor;
    if (peerCursor == null) {
      return; // Wait for the peer's STATE.
    }
    _pushing = true;
    try {
      String cursor = _sentCursor.compareTo(peerCursor) > 0 ? _sentCursor : peerCursor;
      bool first = true;
      while (!_closed) {
        final List<TroveItem> items = db.itemsForSync(cursor, limit: Protocol.syncBatchItems);
        final List<Collection> collections = first ? db.collections(includeArchived: true, includeDeleted: true) : const <Collection>[];
        first = false;
        if (items.isEmpty && collections.isEmpty) {
          break;
        }
        final String batchCursor = items.isEmpty ? cursor : items.last.hlc;
        await channel.send(
          FrameType.syncBatch,
          jsonPayload(<String, dynamic>{
            'items': items.map((TroveItem i) => i.toWire()).toList(),
            'cols': collections.map((Collection c) => c.toWire()).toList(),
            'cursor': batchCursor,
          }),
        );
        _itemsOut += items.length;
        cursor = batchCursor;
        _sentCursor = cursor;
        // Commit the outgoing cursor progress so a crash does not resend
        // everything, while still being conservative (peer may not have
        // applied it yet; resends are harmless and idempotent).
        db.updateCursor(deviceId: peerDeviceId, cursorOut: cursor);
        _report();
        if (items.length < Protocol.syncBatchItems) {
          break;
        }
      }
      await channel.send(FrameType.syncDone, jsonPayload(<String, dynamic>{'cursor': _sentCursor}));
    } on ConnectionClosed {
      // Peer vanished; nothing to do.
    } finally {
      _pushing = false;
      if (_pushPending) {
        _pushPending = false;
        if (!_closed) {
          unawaited(_pushLoop());
        }
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Incoming: items
  // ---------------------------------------------------------------------------

  Future<void> _applyBatch(Map<String, dynamic> json) async {
    final Object? rawCols = json['cols'];
    if (rawCols is List) {
      for (final Object? entry in rawCols) {
        if (entry is! Map) {
          continue;
        }
        final Collection incoming = Collection.fromWire(Map<String, dynamic>.from(entry));
        final Collection? existing = db.collection(incoming.id);
        if (existing == null || incoming.hlc.compareTo(existing.hlc) > 0) {
          db.saveCollection(incoming, notify: false);
          final Hlc? h = Hlc.tryDecode(incoming.hlc);
          if (h != null) {
            onRemoteHlc(h);
          }
        }
      }
    }

    final Object? rawItems = json['items'];
    final List<TroveItem> applied = <TroveItem>[];
    final List<String> wants = <String>[];
    if (rawItems is List) {
      for (final Object? entry in rawItems) {
        if (entry is! Map) {
          continue;
        }
        final TroveItem incoming = TroveItem.fromWire(Map<String, dynamic>.from(entry));
        final Hlc? hlc = Hlc.tryDecode(incoming.hlc);
        if (hlc != null) {
          onRemoteHlc(hlc);
        }
        final TroveItem? existing = db.item(incoming.id);
        if (existing != null && incoming.hlc.compareTo(existing.hlc) <= 0) {
          // Local row is newer: another device already produced a later edit.
          continue;
        }
        final List<Attachment> resolved = <Attachment>[];
        for (final Attachment att in incoming.attachments) {
          final bool have = _haveHashLocal(att.hash, existing);
          final AttachmentStatus status = have ? AttachmentStatus.ready : AttachmentStatus.missing;
          if (!have && !_requested.contains(att.hash)) {
            wants.add(att.hash);
          }
          resolved.add(att.copyWith(status: status));
        }
        final TroveItem merged = incoming.copyWith(attachments: resolved);
        db.saveItem(merged, notify: false);
        applied.add(merged);
        _itemsIn++;
      }
    }

    final String batchCursor = (json['cursor'] as String?) ?? '';
    if (batchCursor.isNotEmpty && batchCursor.compareTo(_recvCursor) > 0) {
      _recvCursor = batchCursor;
      db.updateCursor(deviceId: peerDeviceId, cursorIn: _recvCursor);
    }
    // Everything up to the peer's push watermark now exists on both sides, so
    // our own outgoing watermark can advance to it too. Without this the peer
    // would keep receiving its own rows back on every reconnect (harmless but
    // a pointless round trip per row, and it made the two sides ping-pong).
    if (batchCursor.isNotEmpty && batchCursor.compareTo(_sentCursor) > 0) {
      _sentCursor = batchCursor;
      db.updateCursor(deviceId: peerDeviceId, cursorOut: _sentCursor);
    }

    if (wants.isNotEmpty) {
      _requested.addAll(wants);
      await channel.send(FrameType.wantBlobs, jsonPayload(<String, dynamic>{'hashes': wants}));
    }
    if (applied.isNotEmpty) {
      onItemApplied?.call(applied);
    }
    _report();
    notifyLocalChange();
  }

  bool _haveHashLocal(String hash, TroveItem? existing) {
    if (existing != null) {
      for (final Attachment att in existing.attachments) {
        if (att.hash == hash && att.status == AttachmentStatus.ready) {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _requestMissingBlobs() async {
    final List<Attachment> missing = db.missingAttachments(limit: 64);
    final List<String> wants = <String>[];
    for (final Attachment att in missing) {
      if (_requested.contains(att.hash)) {
        continue;
      }
      if (await _blobExists(att.hash)) {
        db.markHashReady(att.hash);
        continue;
      }
      wants.add(att.hash);
      _requested.add(att.hash);
    }
    if (wants.isNotEmpty) {
      await channel.send(FrameType.wantBlobs, jsonPayload(<String, dynamic>{'hashes': wants}));
    }
  }

  Future<bool> _blobExists(String hash) async {
    try {
      final File file = blobs.fileFor(hash);
      return await file.exists();
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // Outgoing: attachments
  // ---------------------------------------------------------------------------

  Future<void> _drainBlobQueue() async {
    if (_sendingBlobs) {
      return;
    }
    _sendingBlobs = true;
    try {
      while (_blobSendQueue.isNotEmpty && !_closed) {
        final String hash = _blobSendQueue.removeAt(0);
        await _sendBlob(hash);
      }
    } catch (_) {
      // Connection died mid-file; the receiver will re-request next session.
    } finally {
      _sendingBlobs = false;
    }
  }

  Future<void> _sendBlob(String hash) async {
    final File file = blobs.fileFor(hash);
    if (!await file.exists()) {
      await channel.send(FrameType.blobError, jsonPayload(<String, dynamic>{'hash': hash, 'reason': 'not here'}));
      return;
    }
    final int size = await file.length();
    await channel.send(FrameType.blobStart, jsonPayload(<String, dynamic>{'hash': hash, 'size': size}));

    final Uint8List hashBytes = Uint8List.fromList(ascii.encode(hash));
    final RandomAccessFile raf = await file.open();
    int index = 0;
    try {
      while (!_closed) {
        final Uint8List buffer = Uint8List(chunkSize);
        final int read = await raf.readInto(buffer);
        if (read == 0) {
          break;
        }
        final Uint8List payload = Uint8List(1 + hashBytes.length + 4 + 4 + read);
        final ByteData header = ByteData.sublistView(payload);
        int offset = 0;
        payload[offset++] = hashBytes.length;
        payload.setRange(offset, offset + hashBytes.length, hashBytes);
        offset += hashBytes.length;
        header.setUint32(offset, index, Endian.big);
        offset += 4;
        header.setUint32(offset, read, Endian.big);
        offset += 4;
        payload.setRange(offset, offset + read, buffer);
        // Raw frame: the bytes are already AEAD sealed by the attachment
        // cipher, keyed to this exact fingerprint. A second seal would only
        // burn CPU on multi-gigabyte photos and videos.
        await channel.sendRaw(FrameType.blobChunk, payload);
        _bytesOut += read;
        index++;
        _report();
      }
    } finally {
      await raf.close();
    }
    await channel.send(FrameType.blobEnd, jsonPayload(<String, dynamic>{'hash': hash, 'chunks': index}));
  }

  // ---------------------------------------------------------------------------
  // Incoming: attachments
  // ---------------------------------------------------------------------------

  Future<void> _onBlobStart(Map<String, dynamic> json) async {
    final String hash = (json['hash'] as String?) ?? '';
    final int size = (json['size'] as num?)?.toInt() ?? 0;
    final _IncomingBlob? previous = _incoming;
    if (previous != null) {
      await previous.abort();
    }
    if (hash.isEmpty || size <= 0) {
      return;
    }
    final File temp = await blobs.newIncomingTempFile(hash);
    final RandomAccessFile raf = await temp.open(mode: FileMode.write);
    _incoming = _IncomingBlob(hash: hash, expectedSize: size, temp: temp, raf: raf);
  }

  Future<void> _onBlobChunk(Uint8List payload) async {
    final _IncomingBlob? incoming = _incoming;
    if (incoming == null) {
      return;
    }
    if (payload.isEmpty) {
      return;
    }
    final int hashLen = payload[0];
    if (payload.length < 1 + hashLen + 8) {
      await incoming.abort();
      _incoming = null;
      return;
    }
    final String hash = ascii.decode(Uint8List.sublistView(payload, 1, 1 + hashLen), allowInvalid: true);
    if (hash != incoming.hash) {
      // Out of band / protocol violation.
      await incoming.abort();
      _incoming = null;
      return;
    }
    final ByteData header = ByteData.sublistView(payload);
    final int index = header.getUint32(1 + hashLen, Endian.big);
    final int length = header.getUint32(1 + hashLen + 4, Endian.big);
    final int dataStart = 1 + hashLen + 8;
    if (length < 0 || dataStart + length > payload.length) {
      await incoming.abort();
      _incoming = null;
      return;
    }
    if (index != incoming.receivedChunks) {
      // Chunks must arrive in order; anything else means we lost sync.
      await incoming.abort();
      _incoming = null;
      return;
    }
    await incoming.raf.writeFrom(Uint8List.sublistView(payload, dataStart, dataStart + length));
    incoming.receivedChunks++;
    incoming.receivedBytes += length;
    _bytesIn += length;
    _report();
  }

  Future<void> _onBlobEnd(Map<String, dynamic> json) async {
    final _IncomingBlob? incoming = _incoming;
    _incoming = null;
    if (incoming == null) {
      return;
    }
    final String hash = (json['hash'] as String?) ?? '';
    if (hash != incoming.hash || incoming.receivedBytes != incoming.expectedSize) {
      await incoming.abort();
      return;
    }
    await incoming.raf.flush();
    await incoming.raf.close();
    try {
      await blobs.installRawBlob(incoming.temp, incoming.hash);
      db.markHashReady(incoming.hash);
      _requested.remove(incoming.hash);
    } catch (_) {
      await incoming.abort();
    }
    _report();
    notifyLocalChange();
  }

  void _report() {
    onStats?.call(SyncSessionStats(itemsIn: _itemsIn, itemsOut: _itemsOut, bytesIn: _bytesIn, bytesOut: _bytesOut));
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _pingTimer?.cancel();
    try {
      await channel.send(FrameType.bye, jsonPayload(<String, dynamic>{})).timeout(const Duration(seconds: 2));
    } catch (_) {}
    await channel.close();
  }
}

class _IncomingBlob {
  _IncomingBlob({required this.hash, required this.expectedSize, required this.temp, required this.raf});

  final String hash;
  final int expectedSize;
  final File temp;
  final RandomAccessFile raf;
  int receivedChunks = 0;
  int receivedBytes = 0;

  Future<void> abort() async {
    try {
      await raf.close();
    } catch (_) {}
    try {
      await temp.delete();
    } catch (_) {}
  }
}
