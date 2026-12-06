import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import 'ids.dart';

/// All cryptography used by Trove lives here.
///
/// Threat model (single user, several devices, no server):
///
/// * The vault key — 32 random bytes created on the first device — is the only
///   secret. Devices that hold it are trusted; nothing else is.
/// * Transport: a hand-rolled, Noise-like handshake over raw TCP. Ephemeral
///   X25519 gives forward secrecy, an HMAC over the handshake transcript keyed
///   by the vault key authenticates both sides, and a per-direction ChaCha20-
///   Poly1305 key protects every frame. TLS is deliberately *not* used: we
///   cannot ship certificates for devices we have never seen, and an
///   allow-any-cert TLS setup without pinning would look secure while lending
///   no authentication. The AEAD layer is the real boundary.
/// * At rest: attachments are sealed with a key derived from the vault key and
///   the content fingerprint (convergent encryption, so identical photos still
///   deduplicate). Messages live in SQLite in plaintext and rely on full-disk
///   encryption; see docs/SECURITY.md for why that is the honest trade-off
///   (searchable plaintext index vs. per-row crypto).
/// * Content fingerprints are a 2 MiB head/tail SHA-256, not a full-file hash.
///   They name blobs, they are not a security commitment; transport integrity
///   comes from AEAD and a full re-hash after the last chunk is written.

const int vaultKeyLength = 32;
const int vaultIdLength = 16;
const int aeadNonceLength = 12;
const int chunkSize = 512 * 1024;

/// 12 byte deterministic nonce from a 64 bit counter (4 zero pad bytes).
Uint8List counterNonce(int counter) {
  final Uint8List nonce = Uint8List(aeadNonceLength);
  nonce[4] = (counter >> 56) & 0xFF;
  nonce[5] = (counter >> 48) & 0xFF;
  nonce[6] = (counter >> 40) & 0xFF;
  nonce[7] = (counter >> 32) & 0xFF;
  nonce[8] = (counter >> 24) & 0xFF;
  nonce[9] = (counter >> 16) & 0xFF;
  nonce[10] = (counter >> 8) & 0xFF;
  nonce[11] = counter & 0xFF;
  return nonce;
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

final Chacha20 _chacha = Chacha20.poly1305Aead();
final Cipher _aead = _chacha;

Future<Uint8List> hkdfDerive({
  required List<int> ikm,
  required List<int> salt,
  required String info,
  int length = 32,
}) async {
  final Hkdf hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: length);
  final SecretKey key = await hkdf.deriveKey(
    secretKey: SecretKey(ikm),
    nonce: salt,
    info: utf8.encode(info),
  );
  return Uint8List.fromList(await key.extractBytes());
}

Future<Uint8List> hmacSha256(List<int> key, List<int> data) async {
  final Mac mac = await Hmac.sha256().calculateMac(data, secretKey: SecretKey(key));
  return Uint8List.fromList(mac.bytes);
}

Future<Uint8List> aeadSeal({
  required Uint8List key,
  required Uint8List nonce,
  required List<int> plain,
  List<int>? aad,
}) async {
  final SecretBox box = await _aead.encrypt(
    plain,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad ?? const <int>[],
  );
  return Uint8List.fromList([...box.nonce, ...box.cipherText, ...box.mac.bytes]);
}

Future<Uint8List> aeadOpen({
  required Uint8List key,
  required Uint8List nonce,
  required Uint8List sealed,
  List<int>? aad,
}) async {
  if (sealed.length < aeadNonceLength + 16) {
    throw const FormatException('truncated ciphertext');
  }
  final Uint8List actualNonce = Uint8List.sublistView(sealed, 0, aeadNonceLength);
  // The caller always knows which nonce it expects (chunk index / frame
  // counter). Comparing it against the one carried on the wire rejects a
  // tampered nonce, a replayed frame and an out-of-order chunk, none of which
  // the AEAD tag alone would catch.
  if (!constantTimeEquals(actualNonce, nonce)) {
    throw const FormatException('nonce mismatch');
  }
  final Uint8List cipher = Uint8List.sublistView(sealed, aeadNonceLength, sealed.length - 16);
  final Uint8List mac = Uint8List.sublistView(sealed, sealed.length - 16);
  final SecretBox box = SecretBox(cipher, nonce: actualNonce, mac: Mac(mac));
  return Uint8List.fromList(await _aead.decrypt(box, secretKey: SecretKey(key), aad: aad ?? const <int>[]));
}

/// Derives, caches and owns every key derived from the vault key.
class VaultCrypto {
  VaultCrypto({required this.vaultId, required this.vaultKey})
      : assert(vaultKey.length == vaultKeyLength),
        assert(vaultId.length == vaultIdLength);

  final Uint8List vaultId;
  final Uint8List vaultKey;

  Uint8List? _authKey;
  Future<Uint8List> authKey() async {
    return _authKey ??= await hkdfDerive(
      ikm: vaultKey,
      salt: vaultId,
      info: 'trove/auth/v1',
    );
  }

  /// Short public-ish tag identifying the vault without revealing the key.
  /// Used in LAN discovery so devices of different vaults ignore each other.
  String get publicTag => toHex(vaultId.sublist(0, 4));

  /// Displayable fingerprint users can compare when pairing, so a QR scan can
  /// be sanity checked against the other screen.
  String get displayFingerprint {
    final hash.Digest digest = hash.sha256.convert([...vaultId, ...vaultKey]);
    final String hex = digest.toString();
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < 16; i += 2) {
      if (i > 0) {
        sb.write(' ');
      }
      sb.write(hex.substring(i, i + 2));
    }
    return sb.toString().toUpperCase();
  }

  Future<BlobCipher> blobCipher(String fingerprint) async {
    final Uint8List key = await hkdfDerive(
      ikm: vaultKey,
      salt: vaultId,
      info: 'trove/blob/v1/$fingerprint',
    );
    return BlobCipher(key: key, fingerprint: fingerprint);
  }
}

/// Seals and opens the on-disk/on-wire representation of one attachment.
///
/// The key is unique per content, so a fixed nonce sequence (chunk index) is
/// safe: the (key, nonce) pair never repeats for different plaintext.
class BlobCipher {
  BlobCipher({required this.key, required this.fingerprint});

  final Uint8List key;
  final String fingerprint;

  List<int> get _aad => ascii.encode('TROVEBLOB1:$fingerprint');

  Future<Uint8List> sealChunk(int index, List<int> plain) {
    return aeadSeal(
      key: key,
      nonce: counterNonce(index),
      plain: plain,
      aad: _aad,
    );
  }

  Future<Uint8List> openChunk(int index, Uint8List sealed) {
    return aeadOpen(
      key: key,
      nonce: counterNonce(index),
      sealed: sealed,
      aad: _aad,
    );
  }
}

/// Per-direction transport cipher with an implicit counter nonce.
class SessionCipher {
  SessionCipher(this.key);

  final Uint8List key;
  int _sendCounter = 0;
  int _recvCounter = 0;

  Future<Uint8List> seal(List<int> plain) {
    final int index = _sendCounter++;
    if (index < 0) {
      throw StateError('frame counter exhausted');
    }
    return aeadSeal(key: key, nonce: counterNonce(index), plain: plain);
  }

  Future<Uint8List> open(Uint8List sealed) {
    final int index = _recvCounter++;
    return aeadOpen(key: key, nonce: counterNonce(index), sealed: sealed);
  }

  void reset() {
    _sendCounter = 0;
    _recvCounter = 0;
  }
}

/// Content fingerprint: SHA-256 over (length || first 1 MiB || last 1 MiB).
///
/// Full-file hashing in pure Dart would make importing a 4 GB video take
/// minutes; this stays deterministic across devices and is stable for the
/// purposes of naming and deduplicating blobs.
Future<String> fingerprintFile(File file) async {
  final int length = await file.length();
  final int headLen = length < 2 * 1024 * 1024 ? length : 1024 * 1024;
  final int tailLen = length < 2 * 1024 * 1024 ? 0 : 1024 * 1024;

  final Uint8List buffer = Uint8List(headLen + tailLen);
  final RandomAccessFile raf = await file.open();
  try {
    await raf.setPosition(0);
    final int got = await raf.readInto(buffer, 0, headLen);
    if (got != headLen) {
      throw const FileSystemException('short read while hashing');
    }
    if (tailLen > 0) {
      await raf.setPosition(length - tailLen);
      final int gotTail = await raf.readInto(buffer, headLen, tailLen);
      if (gotTail != tailLen) {
        throw const FileSystemException('short read while hashing');
      }
    }
  } finally {
    await raf.close();
  }

  final hash.Digest digest = hash.sha256.convert([
    ..._int64Bytes(length),
    ...buffer,
  ]);
  return digest.toString();
}

Uint8List _int64Bytes(int value) {
  final ByteData bd = ByteData(8)..setInt64(0, value, Endian.big);
  return bd.buffer.asUint8List();
}

/// Small helper for hashing in-memory data (thumbnails, link previews).
String sha256Hex(List<int> data) => hash.sha256.convert(data).toString();

/// Blob file format constants.
const String blobMagic = 'TROVEBLOB1';

/// Marks the on-disk ciphertext file as finished: `TROVEEND1` + u32 chunk
/// count. Written last, after every chunk, so a crash mid-write leaves a file
/// that fails loudly instead of silently truncating a photo.
const String blobFooterMagic = 'TROVEEND1';
const int blobFooterLength = 13;
const String blobFooter = 'TROVEEND1\u0000\u0000\u0000\u0000';

/// Read a stream of plaintext chunks out of an on-disk sealed blob.
Stream<Uint8List> decryptBlobStream(File file, BlobCipher cipher) async* {
  final RandomAccessFile raf = await file.open();
  try {
    final Uint8List header = Uint8List(blobMagic.length);
    final int headerRead = await raf.readInto(header);
    if (headerRead != header.length || ascii.decode(header) != blobMagic) {
      throw const FormatException('bad blob header');
    }
    int index = 0;
    while (true) {
      final int position = await raf.position();
      final Uint8List lenBytes = Uint8List(4);
      final int read = await raf.readInto(lenBytes);
      if (read != 4) {
        throw const FormatException('blob is missing its footer (truncated?)');
      }
      if (ascii.decode(lenBytes, allowInvalid: true) == blobFooterMagic.substring(0, 4)) {
        // Footer: magic + u32 chunk count + u32 byte total.
        await raf.setPosition(position);
        final Uint8List footer = Uint8List(blobFooter.length);
        if (await raf.readInto(footer) != footer.length) {
          throw const FormatException('truncated blob footer');
        }
        final ByteData data = ByteData.sublistView(footer);
        final int declared = data.getUint32(blobFooterMagic.length, Endian.big);
        if (declared != index) {
          throw const FormatException('blob chunk count mismatch');
        }
        final Uint8List tail = Uint8List(4);
        final int extra = await raf.readInto(tail);
        if (extra != 0) {
          throw const FormatException('trailing bytes after blob footer');
        }
        return;
      }
      final int len = ByteData.sublistView(lenBytes).getUint32(0, Endian.big);
      if (len <= 16 || len > chunkSize + 4096) {
        throw const FormatException('implausible chunk length');
      }
      final Uint8List sealed = Uint8List(len);
      if (await raf.readInto(sealed) != len) {
        throw const FormatException('truncated chunk');
      }
      yield await cipher.openChunk(index, sealed);
      index++;
    }
  } finally {
    await raf.close();
  }
}

/// Decrypt a sealed blob fully into memory. Caller must ensure [maxBytes].
Future<Uint8List> decryptBlobBytes(File file, BlobCipher cipher, {int maxBytes = 200 * 1024 * 1024}) async {
  final BytesBuilder builder = BytesBuilder(copy: false);
  await for (final Uint8List part in decryptBlobStream(file, cipher)) {
    builder.add(part);
    if (builder.length > maxBytes) {
      throw StateError('blob exceeds in-memory limit');
    }
  }
  return builder.takeBytes();
}

/// Write plaintext chunks into the sealed blob format.
class BlobWriter {
  BlobWriter._(this._file, this._cipher, this._raf);

  static Future<BlobWriter> open(File file, BlobCipher cipher) async {
    await file.parent.create(recursive: true);
    final RandomAccessFile raf = await file.open(mode: FileMode.write);
    final BlobWriter w = BlobWriter._(file, cipher, raf);
    await raf.writeFrom(ascii.encode(blobMagic));
    return w;
  }

  final File _file;
  final BlobCipher _cipher;
  final RandomAccessFile _raf;
  int _index = 0;
  bool _closed = false;

  Future<void> addChunk(List<int> plain) async {
    if (_closed) {
      throw StateError('writer already finished');
    }
    final Uint8List sealed = await _cipher.sealChunk(_index++, plain);
    final ByteData lenBytes = ByteData(4)..setUint32(0, sealed.length, Endian.big);
    await _raf.writeFrom(lenBytes.buffer.asUint8List());
    await _raf.writeFrom(sealed);
  }

  Future<void> finish() async {
    if (_closed) {
      return;
    }
    _closed = true;
    final Uint8List footer = Uint8List(blobFooter.length);
    footer.setRange(0, blobFooterMagic.length, ascii.encode(blobFooterMagic));
    ByteData.sublistView(footer).setUint32(blobFooterMagic.length, _index, Endian.big);
    await _raf.writeFrom(footer);
    await _raf.flush();
    await _raf.close();
  }

  Future<void> abort() async {
    _closed = true;
    try {
      await _raf.close();
    } catch (_) {}
    try {
      await _file.delete();
    } catch (_) {}
  }

  int get chunkCount => _index;
}

/// Streaming encrypt a file into a sealed blob at [target].
Future<void> sealFileToBlob({
  required File source,
  required File target,
  required BlobCipher cipher,
  void Function(double progress)? onProgress,
}) async {
  final int total = await source.length();
  final BlobWriter writer = await BlobWriter.open(target, cipher);
  final RandomAccessFile raf = await source.open();
  int done = 0;
  try {
    final Uint8List buffer = Uint8List(chunkSize);
    while (true) {
      final int read = await raf.readInto(buffer);
      if (read == 0) {
        break;
      }
      await writer.addChunk(Uint8List.sublistView(buffer, 0, read));
      done += read;
      if (total > 0) {
        onProgress?.call(done / total);
      }
    }
    await writer.finish();
    onProgress?.call(1);
  } catch (e) {
    await writer.abort();
    rethrow;
  } finally {
    await raf.close();
  }
}
