import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'crypto.dart';

/// Content-addressed, encrypted store for attachment bytes.
///
/// Layout:
/// ```
/// <vault>/blobs/ab/abcdef...tblob     sealed, chunked
/// <vault>/cache/thumbs/<hash>.jpg     derived JPEG thumbnail (plaintext)
/// <vault>/cache/tmp/...               scratch space
/// ```
///
/// A blob is keyed by its fingerprint, which means the same photo in two
/// collections costs one copy of the bytes (locally and in sync). Files become
/// visible only after they are fully written and renamed atomically, so a crash
/// never leaves a half-blob that a reader could mistake for valid data.
class BlobStore {
  BlobStore({required Directory vaultDir, required VaultCrypto crypto})
      : _vaultDir = vaultDir,
        _crypto = crypto {
    _blobRoot = Directory('${vaultDir.path}/blobs');
    _thumbRoot = Directory('${vaultDir.path}/cache/thumbs');
    _tmpRoot = Directory('${vaultDir.path}/cache/tmp');
  }

  final Directory _vaultDir;
  final VaultCrypto _crypto;
  late final Directory _blobRoot;
  late final Directory _thumbRoot;
  late final Directory _tmpRoot;

  Directory get vaultDir => _vaultDir;
  Directory get blobRoot => _blobRoot;
  Directory get thumbDir => _thumbRoot;

  Future<void> init() async {
    await _blobRoot.create(recursive: true);
    await _thumbRoot.create(recursive: true);
    await _tmpRoot.create(recursive: true);
    await _sweepTmp();
  }

  Future<void> _sweepTmp() async {
    try {
      final DateTime cutoff = DateTime.now().subtract(const Duration(hours: 6));
      await for (final FileSystemEntity entity in _tmpRoot.list()) {
        if (entity is! File) {
          continue;
        }
        try {
          final FileStat stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  File fileFor(String hash) {
    final String prefix = hash.length >= 2 ? hash.substring(0, 2) : '00';
    return File('${_blobRoot.path}/$prefix/$hash.tblob');
  }

  static String _safeHash(String hash) {
    // Fingerprints are lowercase hex; refuse anything else so a corrupted or
    // hostile row can never escape the blob directory (path traversal).
    if (!RegExp(r'^[0-9a-f]{16,128}$').hasMatch(hash)) {
      throw ArgumentError('bad blob hash: $hash');
    }
    return hash;
  }

  Future<bool> exists(String hash) async {
    if (!RegExp(r'^[0-9a-f]{16,128}$').hasMatch(hash)) {
      return false;
    }
    return fileFor(hash).exists();
  }

  Future<int> onDiskSize(String hash) async {
    try {
      return await fileFor(hash).length();
    } catch (_) {
      return 0;
    }
  }

  /// Encrypt [source] into the store. Returns the on-disk size.
  Future<void> putFile(
    File source,
    String hash, {
    void Function(double fraction)? onProgress,
  }) async {
    _safeHash(hash);
    final File target = fileFor(hash);
    if (await target.exists()) {
      return;
    }
    await target.parent.create(recursive: true);
    final File tmp = File('${_tmpRoot.path}/$hash-${DateTime.now().microsecondsSinceEpoch}.part');
    final BlobCipher cipher = await _crypto.blobCipher(hash);
    try {
      await sealFileToBlob(source: source, target: tmp, cipher: cipher, onProgress: onProgress);
      await tmp.rename(target.path);
    } catch (e) {
      try {
        if (await tmp.exists()) {
          await tmp.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  /// Encrypt already-in-memory bytes (thumbnails, small shared files).
  Future<void> putBytes(List<int> bytes, String hash, {void Function(double fraction)? onProgress}) async {
    _safeHash(hash);
    final File target = fileFor(hash);
    if (await target.exists()) {
      return;
    }
    await target.parent.create(recursive: true);
    final File tmp = File('${_tmpRoot.path}/$hash-${DateTime.now().microsecondsSinceEpoch}.part');
    final BlobCipher cipher = await _crypto.blobCipher(hash);
    final BlobWriter writer = await BlobWriter.open(tmp, cipher);
    try {
      for (int offset = 0; offset < bytes.length; offset += chunkSize) {
        final int end = (offset + chunkSize > bytes.length) ? bytes.length : offset + chunkSize;
        await writer.addChunk(Uint8List.sublistView(Uint8List.fromList(bytes), offset, end));
        onProgress?.call(bytes.isEmpty ? 1 : end / bytes.length);
      }
      await writer.finish();
      await tmp.rename(target.path);
    } catch (e) {
      await writer.abort();
      rethrow;
    }
  }

  Stream<Uint8List> openRead(String hash) async* {
    _safeHash(hash);
    final BlobCipher cipher = await _crypto.blobCipher(hash);
    yield* decryptBlobStream(fileFor(hash), cipher);
  }

  Future<Uint8List> readBytes(String hash, {int maxBytes = 512 * 1024 * 1024}) async {
    _safeHash(hash);
    final File file = fileFor(hash);
    if (!await file.exists()) {
      throw FileSystemException('blob not present', file.path);
    }
    final BlobCipher cipher = await _crypto.blobCipher(hash);
    return decryptBlobBytes(file, cipher, maxBytes: maxBytes);
  }

  /// Decrypt a blob to a throwaway plaintext file (used to hand a file to the
  /// desktop's native video player, which cannot read our sealed format).
  Future<File> extractToTemp(String hash, {String? fileName}) async {
    final Uint8List bytes = await readBytes(hash);
    final String safeName = (fileName ?? 'file').replaceAll(RegExp(r'[^\w.\- ]'), '_');
    final Directory dir = Directory('${_tmpRoot.path}/open-${DateTime.now().microsecondsSinceEpoch}');
    await dir.create(recursive: true);
    final File out = File('${dir.path}/$safeName');
    await out.writeAsBytes(bytes, flush: true);
    return out;
  }

  /// Allocate a scratch file for an incoming transfer.
  Future<File> newIncomingTempFile(String hash) async {
    _safeHash(hash);
    await _tmpRoot.create(recursive: true);
    return File('${_tmpRoot.path}/in-$hash-${DateTime.now().microsecondsSinceEpoch}.part');
  }

  /// Publish a fully transferred raw blob (ciphertext copied verbatim from a
  /// peer) at its final content-addressed path.
  Future<void> installRawBlob(File temp, String hash) async {
    _safeHash(hash);
    final File target = fileFor(hash);
    await target.parent.create(recursive: true);
    if (await target.exists()) {
      try {
        await temp.delete();
      } catch (_) {}
      return;
    }
    await temp.rename(target.path);
  }

  Future<void> delete(String hash) async {
    try {
      final File file = fileFor(hash);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
    await deleteThumb(hash);
  }

  // ---------------------------------------------------------------------------
  // Derived thumbnails (cache only — never synced, regenerated on demand)
  // ---------------------------------------------------------------------------

  File thumbFile(String hash) => File('${_thumbRoot.path}/$hash.jpg');

  Future<Uint8List?> readThumb(String hash) async {
    try {
      final File file = thumbFile(hash);
      if (await file.exists()) {
        return await file.readAsBytes();
      }
    } catch (_) {}
    return null;
  }

  Future<void> writeThumb(String hash, Uint8List jpeg) async {
    try {
      await _thumbRoot.create(recursive: true);
      await thumbFile(hash).writeAsBytes(jpeg, flush: true);
    } catch (_) {}
  }

  Future<void> deleteThumb(String hash) async {
    try {
      final File file = thumbFile(hash);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// All fingerprints currently stored, for garbage collection.
  Future<List<String>> listHashes() async {
    final List<String> out = <String>[];
    try {
      await for (final FileSystemEntity entity in _blobRoot.list(recursive: true)) {
        if (entity is File && entity.path.endsWith('.tblob')) {
          final String name = entity.uri.pathSegments.last;
          out.add(name.substring(0, name.length - '.tblob'.length));
        }
      }
    } catch (_) {}
    return out;
  }

  Future<int> totalSize() async {
    int total = 0;
    try {
      await for (final FileSystemEntity entity in _blobRoot.list(recursive: true)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  /// Delete every cached thumbnail (safe: they are regenerated).
  Future<void> clearThumbs() async {
    try {
      await for (final FileSystemEntity entity in _thumbRoot.list()) {
        if (entity is File) {
          await entity.delete();
        }
      }
    } catch (_) {}
  }
}
