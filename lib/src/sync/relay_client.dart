import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A relayed connection: a write sink plus a readable stream.
///
/// A Dart [Socket] permits exactly one listener for its whole life, and the
/// relay handshake has to read from it. So the handshake owns that listener and
/// exposes the stream onwards — writing still goes straight to the socket.
class RelayConnection {
  RelayConnection._(this._sink, this._incoming, this.preloaded, this.isClient);

  /// True when the relay made this side the client (second to arrive), false
  /// when it made this side the server (was waiting). Pass the inverse of this
  /// to `SecureChannel.overSocket(asClient: ...)`.
  final bool isClient;

  final Socket _sink;
  final Stream<List<int>> _incoming;

  /// Bytes received after the relay's status byte, before the caller listened.
  /// Consumers must process these before [incoming].
  final Uint8List preloaded;

  void add(List<int> data) => _sink.add(data);
  Future<void> flush() => _sink.flush();

  /// The live byte stream from the relay.
  Stream<List<int>> get incoming => _incoming;

  Future<void> close() async {
    try {
      await _sink.close();
    } catch (_) {
      // already gone
    }
  }

  void destroy() => _sink.destroy();

  String get remoteHost => _sink.remoteAddress.address;
  int get remotePort => _sink.remotePort;
}

/// Client side of Trove's blind relay.
///
/// The relay only forwards opaque bytes. The X25519 handshake and the AEAD frame
/// channel live above it and are unchanged, so a relayed session is exactly as
/// private as a direct one: the relay operator sees ciphertext only.
///
/// Wire (client → relay, before anything else):
///   [u8 'T'][u8 proto 1][u16 tagLen big-endian][tag bytes]
/// The relay answers with one status byte, then the connection is transparent.
class RelayClient {
  RelayClient._();

  static const int _magic = 0x54; // 'T'
  static const int _protoVersion = 1;
  static const int statusRejected = 0x00;
  static const int statusWaiting = 0x01;
  static const int statusPaired = 0x02;

  /// Role the relay assigns: the peer that was waiting accepts (server), the
  /// peer that arrived second dials (client). The relay is the only side that
  /// knows the order, so both ends cannot disagree.
  static const int roleServer = 0x00;
  static const int roleClient = 0x01;

  /// Opens a relayed connection, blocking until another device of the same vault
  /// joins the tag.
  static Future<RelayConnection> connect({
    required String host,
    required int port,
    required String vaultTag,
    Duration timeout = const Duration(seconds: 60),
    bool useTls = false,
    bool allowUntrustedCertificates = false,
  }) async {
    final Uint8List tag = Uint8List.fromList(utf8.encode(vaultTag));
    if (tag.isEmpty || tag.length > 64) {
      throw ArgumentError('vault tag must be 1..64 bytes, got ${tag.length}');
    }

    final Socket socket = useTls
        ? await SecureSocket.connect(
            host,
            port,
            timeout: timeout,
            onBadCertificate:
                allowUntrustedCertificates ? (X509Certificate _) => true : null,
          )
        : await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);

    final _Handshake handshake = _Handshake(socket, timeout);
    try {
      socket.add(<int>[
        _magic,
        _protoVersion,
        tag.length >> 8,
        tag.length & 0xff,
        ...tag,
      ]);
      await socket.flush();

      final int first = await handshake.byte();
      if (first == statusRejected) {
        throw RelayException('relay rejected this device (bad tag or at capacity)');
      }
      // First peer on a tag is told WAITING, then PAIRED. The second peer is
      // told PAIRED immediately, so do not demand WAITING from it.
      if (first != statusPaired) {
        if (first != statusWaiting) {
          throw RelayException(
              'unexpected relay status 0x${first.toRadixString(16)}');
        }
        final int second = await handshake.byte();
        if (second != statusPaired) {
          throw RelayException(
              'relay did not pair us (status 0x${second.toRadixString(16)})');
        }
      }
      final int role = await handshake.byte();
      if (role != roleClient && role != roleServer) {
        throw RelayException('relay sent no role byte (got 0x${role.toRadixString(16)})');
      }
      return handshake.finish(socket, isClient: role == roleClient);
    } catch (_) {
      handshake.abandon();
      socket.destroy();
      rethrow;
    }
  }
}

class RelayException implements Exception {
  RelayException(this.message);
  final String message;
  @override
  String toString() => 'RelayException: $message';
}

/// Owns the socket's single subscription: buffers bytes for the status reads,
/// then hands everything onward as [RelayConnection.incoming].
class _Handshake {
  _Handshake(Stream<List<int>> socket, Duration timeout) : _timeout = timeout {
    _sub = socket.listen(
      (List<int> chunk) {
        _pending.add(chunk);
        _controller.add(Uint8List.fromList(chunk));
        _wake();
      },
      onError: (Object e) {
        _error = e;
        _controller.addError(e);
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
      cancelOnError: false,
    );
  }

  final StreamController<List<int>> _controller =
      StreamController<List<int>>.broadcast();
  final BytesBuilder _pending = BytesBuilder(copy: true);
  final Duration _timeout;
  late final StreamSubscription<List<int>> _sub;
  bool _done = false;
  Object? _error;
  void Function()? _wake_;

  void _wake() {
    final void Function()? w = _wake_;
    _wake_ = null;
    if (w != null) {
      w();
    }
  }

  Future<Uint8List> take(int n) async {
    final DateTime deadline = DateTime.now().add(_timeout);
    while (_pending.length < n) {
      if (_error != null) {
        throw RelayException('socket error during relay handshake: $_error');
      }
      if (_done) {
        throw RelayException('relay closed during handshake');
      }
      final Duration left = deadline.difference(DateTime.now());
      if (left.isNegative) {
        throw RelayException('timed out waiting for the relay to pair this device');
      }
      final Completer<void> c = Completer<void>();
      _wake_ = () {
        if (!c.isCompleted) {
          c.complete();
        }
      };
      try {
        await c.future.timeout(left, onTimeout: () {});
      } finally {
        _wake_ = null;
      }
    }
    final Uint8List all = _pending.takeBytes();
    if (all.length > n) {
      _pending.add(Uint8List.sublistView(all, n));
    }
    return Uint8List.fromList(Uint8List.sublistView(all, 0, n));
  }

  Future<int> byte() async => (await take(1))[0];

  /// Hand over the live stream. Any bytes received beyond the status reads are
  /// already queued on the controller, and [RelayConnection.preloaded] carries
  /// the ones still sitting in the handshake buffer.
  RelayConnection finish(Socket socket, {required bool isClient}) {
    final Uint8List leftover = _pending.takeBytes();
    return RelayConnection._(socket, _controller.stream, leftover, isClient);
  }

  void abandon() {
    _sub.cancel();
    _controller.close();
  }
}
