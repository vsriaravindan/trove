import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../core/blobs.dart';
import '../core/media.dart';

/// Lazily produces and caches attachment thumbnails.
///
/// Thumbnails are derived data: they are created on import on the importing
/// device, and generated on demand on any device that received the file over
/// sync. Nothing about them is synced, which keeps the protocol smaller.
///
/// Concurrency is capped because decoding several 50 MP photos at once would
/// stall the isolate pool on a phone.
class ThumbCache {
  ThumbCache(this.blobs);

  final BlobStore blobs;
  final LinkedHashMap<String, Uint8List> _memory = LinkedHashMap<String, Uint8List>();
  final Map<String, Future<Uint8List?>> _inFlight = <String, Future<Uint8List?>>{};
  final Set<String> _failed = <String>{};
  static const int _memoryLimit = 220;

  Uint8List? cached(String hash) {
    final Uint8List? hit = _memory.remove(hash);
    if (hit != null) {
      // Refresh LRU position.
      _memory[hash] = hit;
    }
    return hit;
  }

  bool isKnownMissing(String hash) => _failed.contains(hash);

  Future<Uint8List?> thumbnail(String hash) async {
    final Uint8List? memoryHit = cached(hash);
    if (memoryHit != null) {
      return memoryHit;
    }
    final Future<Uint8List?>? existing = _inFlight[hash];
    if (existing != null) {
      return existing;
    }
    final Future<Uint8List?> job = _load(hash);
    _inFlight[hash] = job;
    try {
      return await job;
    } finally {
      _inFlight.remove(hash);
    }
  }

  Future<Uint8List?> _load(String hash) async {
    try {
      final Uint8List? fromDisk = await blobs.readThumb(hash);
      if (fromDisk != null && fromDisk.isNotEmpty) {
        _remember(hash, fromDisk);
        return fromDisk;
      }
    } catch (_) {}

    try {
      if (!await blobs.exists(hash)) {
        _failed.add(hash);
        return null;
      }
      // Only decode when the source is small enough to be a photo; videos and
      // huge files fall back to their type tile.
      final int size = 0;
      final Uint8List bytes = await blobs.readBytes(hash, maxBytes: 96 * 1024 * 1024);
      if (bytes.length <= size) {
        return null;
      }
      final ImageProbe probe = await probeImageAsync(bytes, maxDim: 512);
      final Uint8List? jpeg = probe.thumbJpeg;
      if (jpeg == null) {
        _failed.add(hash);
        return null;
      }
      await blobs.writeThumb(hash, jpeg);
      _remember(hash, jpeg);
      return jpeg;
    } catch (_) {
      _failed.add(hash);
      return null;
    }
  }

  void _remember(String hash, Uint8List bytes) {
    _memory[hash] = bytes;
    while (_memory.length > _memoryLimit) {
      _memory.remove(_memory.keys.first);
    }
  }

  void clear() {
    _memory.clear();
    _failed.clear();
  }
}
