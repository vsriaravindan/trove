import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Cryptographically secure RNG helpers.
///
/// Everything security-relevant in Trove goes through here so there is exactly
/// one place to audit.
final Random _secure = Random.secure();

/// 32 random bytes.
Uint8List randomBytes(int length) {
  final Uint8List out = Uint8List(length);
  for (int i = 0; i < length; i++) {
    out[i] = _secure.nextInt(256);
  }
  return out;
}

int randomInt(int max) => max <= 0 ? 0 : _secure.nextInt(max);

/// A 32-byte secret rendered as URL-safe base64 without padding.
String base64UrlNoPad(List<int> bytes) {
  final String s = _b64.encode(bytes);
  return s.replaceAll('=', '').replaceAll('+', '-').replaceAll('/', '_');
}

/// Decode URL-safe base64 with or without padding.
Uint8List base64UrlDecode(String input) {
  String s = input.replaceAll('-', '+').replaceAll('_', '/');
  while (s.length % 4 != 0) {
    s += '=';
  }
  return Uint8List.fromList(_b64.decode(s));
}

const Base64Codec _b64 = Base64Codec();

/// UUID v7: 48 bit big-endian millisecond timestamp, then random.
///
/// Time ordered ids mean `ORDER BY id` is a sane insertion order, they index
/// well in SQLite (B-tree friendly, no page splits), and they let us derive a
/// stable creation time even if a clock was adjusted afterwards.
String uuidv7({DateTime? at, Uint8List? random}) {
  final int ms = (at ?? DateTime.now()).millisecondsSinceEpoch;
  final Uint8List rnd = random ?? randomBytes(10);
  final Uint8List b = Uint8List(16);

  b[0] = (ms >> 40) & 0xFF;
  b[1] = (ms >> 32) & 0xFF;
  b[2] = (ms >> 24) & 0xFF;
  b[3] = (ms >> 16) & 0xFF;
  b[4] = (ms >> 8) & 0xFF;
  b[5] = ms & 0xFF;
  // version 7
  b[6] = 0x70 | (rnd[0] & 0x0F);
  b[7] = rnd[1];
  // variant 10xxxxxx
  b[8] = 0x80 | (rnd[2] & 0x3F);
  b[9] = rnd[3];
  b[10] = rnd[4];
  b[11] = rnd[5];
  b[12] = rnd[6];
  b[13] = rnd[7];
  b[14] = rnd[8];
  b[15] = rnd[9];
  return formatUuid(b);
}

const String _hex = '0123456789abcdef';

String formatUuid(Uint8List b) {
  final StringBuffer sb = StringBuffer();
  for (int i = 0; i < 16; i++) {
    if (i == 4 || i == 6 || i == 8 || i == 10) {
      sb.write('-');
    }
    sb.write(_hex[(b[i] >> 4) & 0x0F]);
    sb.write(_hex[b[i] & 0x0F]);
  }
  return sb.toString();
}

/// Lowercase hex, the canonical text form for hashes in Trove.
String toHex(List<int> bytes) {
  final StringBuffer sb = StringBuffer();
  for (final int byte in bytes) {
    sb.write(_hex[(byte >> 4) & 0x0F]);
    sb.write(_hex[byte & 0x0F]);
  }
  return sb.toString();
}

Uint8List fromHex(String hex) {
  if (hex.length.isOdd) {
    throw ArgumentError('odd length hex string');
  }
  final Uint8List out = Uint8List(hex.length ~/ 2);
  for (int i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Short, human friendly id used for message bookmarks/logs.
String shortId([int length = 8]) => toHex(randomBytes(length ~/ 2 + 1)).substring(0, length);

/// Extract the millisecond timestamp encoded in a UUID v7, or null.
DateTime? uuidv7Time(String uuid) {
  final String clean = uuid.replaceAll('-', '');
  if (clean.length < 12) {
    return null;
  }
  final int ms = int.tryParse(clean.substring(0, 12), radix: 16) ?? 0;
  if (ms <= 0) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(ms);
}

/// Build a UUID-shaped id from deterministic bytes (e.g. SHA-256 of a name).
///
/// Used for objects that must exist with the *same* id on every device before
/// any sync happened — namely the default collection. If each device invented
/// its own id, the first sync would show two "Notes to Self" collections.
String uuidFromDigest(List<int> digest) {
  final Uint8List b = Uint8List(16);
  for (int i = 0; i < 16; i++) {
    b[i] = digest[i];
  }
  b[6] = 0x80 | (b[6] & 0x0F); // version 8 (custom/derived)
  b[8] = 0x80 | (b[8] & 0x3F); // RFC 4122 variant
  return formatUuid(b);
}
