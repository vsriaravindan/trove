import 'dart:convert';
import 'dart:typed_data';

/// Wire protocol constants and frame types.
///
/// Trove speaks a small request/response protocol over TCP. Everything after
/// the handshake is sealed with ChaCha20-Poly1305 in both directions, so a
/// frame's type is not visible to anyone on the network either. Frames are
/// length prefixed:
///
/// ```
/// sealed frame:  [u32 big-endian length][ciphertext]
/// plaintext:     [u8 type][payload...]
/// ```
///
/// Control payloads are JSON (small, easy to debug, plenty fast at our
/// volumes); attachment chunks carry raw bytes to keep file transfer cheap.
class Protocol {
  static const int version = 1;

  /// TCP port the vault sync server listens on.
  static const int defaultPort = 45872;

  /// UDP port used for same-LAN discovery beacons.
  static const int discoveryPort = 45871;

  /// Hard cap on a single frame (attachment chunks are 512 KiB).
  static const int maxFrameBytes = 16 * 1024 * 1024;

  /// Batch size when streaming item deltas.
  static const int syncBatchItems = 200;
}

/// Frame type codes.
class FrameType {
  // Handshake (sent in the clear, before any session keys exist).
  static const int hello = 1;
  static const int helloAck = 2;
  static const int auth = 3;
  static const int authOk = 4;

  // Session.
  static const int state = 10; // peer info, cursors, counts
  static const int syncRequest = 11; // "send me everything newer than X"
  static const int syncBatch = 12; // items + collections
  static const int syncDone = 13;
  static const int wantBlobs = 20; // hashes I am missing
  static const int haveBlobs = 21; // hashes I already have (stop sending)
  static const int blobStart = 22;
  static const int blobChunk = 23;
  static const int blobEnd = 24;
  static const int blobError = 25;
  static const int ping = 30;
  static const int pong = 31;
  static const int errorFrame = 40;
  static const int bye = 41;
}

class SyncFrame {
  const SyncFrame(this.type, this.payload);

  final int type;
  final Uint8List payload;

  bool get isJson => type != FrameType.blobChunk;

  Map<String, dynamic> asJson() {
    if (payload.isEmpty) {
      return <String, dynamic>{};
    }
    final Object? decoded = jsonDecode(utf8.decode(payload));
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    return <String, dynamic>{'value': decoded};
  }

  @override
  String toString() => 'SyncFrame($type, ${payload.length}B)';
}

Uint8List jsonPayload(Map<String, dynamic> data) => Uint8List.fromList(utf8.encode(jsonEncode(data)));

/// Raised when the peer closes the socket or the connection breaks.
class ConnectionClosed implements Exception {
  ConnectionClosed([this.message = 'connection closed']);
  final String message;
  @override
  String toString() => 'ConnectionClosed($message)';
}

/// Raised when the handshake fails: wrong vault, wrong version, self-connect,
/// or a peer that cannot prove it holds the vault key.
class HandshakeException implements Exception {
  HandshakeException(this.message);
  final String message;
  @override
  String toString() => 'HandshakeException($message)';
}

/// Identity we announce during the handshake.
class LocalHello {
  const LocalHello({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.vaultTag,
    this.listenPort = 0,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final String vaultTag;

  /// Port this device accepts sync connections on, so the peer can dial back
  /// later even after the outbound socket is gone.
  final int listenPort;

  Map<String, dynamic> toJson(String ephemeralPublic, String nonce) => <String, dynamic>{
        'v': Protocol.version,
        'id': deviceId,
        'name': deviceName,
        'os': platform,
        'tag': vaultTag,
        'p': listenPort,
        'eph': ephemeralPublic,
        'nonce': nonce,
      };
}

/// What we learned about the peer during the handshake.
class RemoteHello {
  const RemoteHello({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.ephemeral,
    required this.nonce,
    this.listenPort = 0,
  });

  final String deviceId;
  final String deviceName;
  final String platform;
  final String ephemeral;
  final String nonce;

  /// Port the peer listens on, or 0 when it is an older build that omits it.
  final int listenPort;
}
