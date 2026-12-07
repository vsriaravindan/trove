import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../core/crypto.dart';
import '../core/ids.dart';
import 'protocol.dart';
import 'relay_client.dart';

/// Buffered reader over a socket stream with exact-byte pulls.
///
/// The sync protocol is length-prefixed, so both the handshake and the frame
/// loop need "give me exactly N bytes, awaiting if necessary". This keeps that
/// logic in one place instead of scattering state machines around.
class ByteQueue {
  ByteQueue(Stream<List<int>> stream) {
    _subscription = stream.listen(
      _onData,
      onError: (Object error, StackTrace stack) {
        _error = error;
        _signal();
      },
      onDone: () {
        _done = true;
        _signal();
      },
      cancelOnError: false,
    );
  }

  late final StreamSubscription<List<int>> _subscription;
  final List<Uint8List> _chunks = <Uint8List>[];
  int _length = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;
  bool _cancelled = false;

  int get buffered => _length;

  void _onData(List<int> data) {
    if (data.isEmpty) {
      return;
    }
    _chunks.add(data is Uint8List ? data : Uint8List.fromList(data));
    _length += data.length;
    _signal();
  }

  void _signal() {
    final Completer<void>? waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete();
    }
  }

  /// Await exactly [count] bytes.
  Future<Uint8List> take(int count) async {
    while (_length < count) {
      if (_error != null) {
        throw ConnectionClosed('socket error: $_error');
      }
      if (_done || _cancelled) {
        throw ConnectionClosed('peer closed after $_length of $count bytes');
      }
      final Completer<void> waiter = _waiter ??= Completer<void>();
      await waiter.future;
    }
    final Uint8List out = Uint8List(count);
    int filled = 0;
    while (filled < count) {
      final Uint8List head = _chunks.first;
      final int need = count - filled;
      if (head.length <= need) {
        out.setRange(filled, filled + head.length, head);
        filled += head.length;
        _chunks.removeAt(0);
        _length -= head.length;
      } else {
        out.setRange(filled, filled + need, head);
        _chunks[0] = Uint8List.sublistView(head, need);
        _length -= need;
        filled += need;
      }
    }
    return out;
  }

  Future<void> cancel() async {
    _cancelled = true;
    _signal();
    await _subscription.cancel();
  }
}

/// The part of a `Socket` that [SecureChannel] actually needs.
///
/// Direct connections wrap the socket. A relayed connection has no socket of
/// its own — the relay client hands back a separate reader and writer — so the
/// channel talks to this interface and the handshake stays identical either way.
abstract class ChannelTransport extends Stream<List<int>> {
  void add(List<int> data);
  Future<void> flush();
  void destroy();
  String? get remoteHost;
}

/// A plain TCP socket, dialled or accepted directly.
class SocketTransport extends ChannelTransport {
  SocketTransport(this.socket);

  final Socket socket;

  @override
  void add(List<int> data) => socket.add(data);

  @override
  Future<void> flush() => socket.flush();

  @override
  void destroy() {
    try {
      socket.destroy();
    } catch (_) {}
  }

  @override
  String? get remoteHost {
    try {
      return socket.remoteAddress.address;
    } catch (_) {
      return null;
    }
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      socket.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

/// Presents a [RelayConnection] to [SecureChannel] as one duplex transport.
///
/// The relay client separates reading from writing because the socket's single
/// subscription belongs to its handshake reader. This joins them back into the
/// shape the channel expects.
///
/// Bytes are pulled into a buffering controller the moment this is constructed.
/// That is deliberate: [RelayConnection.incoming] is a broadcast stream, so
/// anything that arrived between the relay's status byte and the handshake
/// starting would be dropped if we waited for a listener. A non-broadcast
/// controller holds those bytes until [ByteQueue] subscribes.
class RelayTransport extends ChannelTransport {
  RelayTransport(this._connection) {
    if (_connection.preloaded.isNotEmpty) {
      _buffer.add(_connection.preloaded);
    }
    _subscription = _connection.incoming.listen(
      _buffer.add,
      onError: _buffer.addError,
      onDone: _closeBuffer,
    );
  }

  final RelayConnection _connection;
  final StreamController<List<int>> _buffer = StreamController<List<int>>();
  late final StreamSubscription<List<int>> _subscription;
  bool _destroyed = false;

  void _closeBuffer() {
    if (!_buffer.isClosed) {
      _buffer.close();
    }
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _buffer.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  void add(List<int> data) {
    if (!_destroyed) {
      _connection.add(data);
    }
  }

  @override
  Future<void> flush() => _destroyed ? Future<void>.value() : _connection.flush();

  @override
  void destroy() {
    if (_destroyed) {
      return;
    }
    _destroyed = true;
    _subscription.cancel();
    _closeBuffer();
    _connection.destroy();
  }

  @override
  String? get remoteHost {
    try {
      return _connection.remoteHost;
    } catch (_) {
      return null;
    }
  }
}

/// An authenticated, encrypted connection to one peer.
///
/// Handshake (2 round trips):
///  1. client -> HELLO         {id, name, os, tag, eph, nonce}
///  2. server -> HELLO_ACK     {id, name, os, tag, eph, nonce}
///  3. client -> AUTH          {mac = HMAC(authKey, transcript|"c")}
///  4. server -> AUTH_OK       {mac = HMAC(authKey, transcript|"s")}
///
/// Then both derive:
///   master = HKDF(X25519(clientEph, serverEph), salt = vaultId, info = "trove/session/v1")
///   c2s    = HKDF(master, salt = vaultId, info = "c2s")
///   s2c    = HKDF(master, salt = vaultId, info = "s2c")
///
/// The X25519 exchange gives forward secrecy; the HMAC proves both sides hold
/// the vault key without ever putting it on the wire; the vault tag rejects
/// connections from unrelated vaults early. A man in the middle without the
/// vault key cannot complete step 3 or 4 and cannot read frame 5 onwards.
class SecureChannel {
  SecureChannel._(this._socket, this._queue, this._send, this._receive, this.remote);

  final ChannelTransport _socket;
  final ByteQueue _queue;
  final SessionCipher _send;
  final SessionCipher _receive;

  /// Peer identity, available after a successful handshake.
  final RemoteHello remote;

  /// Address the peer connected from, so we can dial it back next time.
  String? get remoteHost => _socket.remoteHost;

  final Completer<void> _closed = Completer<void>();
  Future<void> _sendChain = Future<void>.value();
  bool _isClosed = false;

  static Future<SecureChannel> connect({
    required String host,
    required int port,
    required VaultCrypto crypto,
    required LocalHello me,
    Duration timeout = const Duration(seconds: 6),
  }) async {
    // The socket's lifetime belongs to SocketTransport, which destroys it.
    // ignore: close_sinks
    final Socket socket = await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    return overSocket(
      transport: SocketTransport(socket),
      crypto: crypto,
      me: me,
      asClient: true,
      timeout: timeout + const Duration(seconds: 4),
    );
  }

  /// Run the handshake over a socket somebody else already opened.
  ///
  /// A relayed connection has no client and no server — the relay pairs two
  /// equal peers — so the role has to be decided outside the transport and
  /// agreed by both ends. Callers pass [asClient] from a rule both devices
  /// evaluate identically (smaller device id is the client). The handshake is
  /// unchanged and still runs end to end; the relay only moves the bytes.
  static Future<SecureChannel> overSocket({
    required ChannelTransport transport,
    required VaultCrypto crypto,
    required LocalHello me,
    required bool asClient,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final ByteQueue queue = ByteQueue(transport);
    try {
      final Future<SecureChannel> handshake = asClient
          ? _asClient(transport, queue, crypto, me)
          : _asServer(transport, queue, crypto, me);
      return await handshake.timeout(
        timeout,
        onTimeout: () {
          transport.destroy();
          throw HandshakeException('handshake timed out');
        },
      );
    } catch (e) {
      transport.destroy();
      await queue.cancel();
      rethrow;
    }
  }

  static Future<SecureChannel> accept({
    required Socket socket,
    required VaultCrypto crypto,
    required LocalHello me,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    socket.setOption(SocketOption.tcpNoDelay, true);
    return overSocket(
      transport: SocketTransport(socket),
      crypto: crypto,
      me: me,
      asClient: false,
      timeout: timeout,
    );
  }

  static Future<SecureChannel> _asClient(ChannelTransport socket, ByteQueue queue, VaultCrypto crypto, LocalHello me) async {
    final X25519 x25519 = X25519();
    final SimpleKeyPair keyPair = await x25519.newKeyPair();
    final SimplePublicKey publicKey = await keyPair.extractPublicKey();
    final String ephPublic = base64UrlNoPad(publicKey.bytes);
    final String nonce = base64UrlNoPad(randomBytes(24));

    await _writePlain(socket, FrameType.hello, me.toJson(ephPublic, nonce));

    final RemoteHello server = await _readHello(queue, expectedTag: me.vaultTag, selfId: me.deviceId);

    final Uint8List shared = await _sharedSecret(x25519, keyPair, server.ephemeral);
    final String transcript = _transcript(
      clientId: me.deviceId,
      serverId: server.deviceId,
      clientEph: ephPublic,
      serverEph: server.ephemeral,
      clientNonce: nonce,
      serverNonce: server.nonce,
    );

    final Uint8List authKey = await crypto.authKey();
    final Uint8List clientMac = await hmacSha256(authKey, utf8.encode('$transcript|c'));
    await _writePlain(socket, FrameType.auth, <String, dynamic>{'mac': base64UrlNoPad(clientMac)});

    final SyncFrame ack = await _readPlain(queue);
    if (ack.type != FrameType.authOk) {
      throw HandshakeException('expected AUTH_OK, got ${ack.type}');
    }
    final String serverMac = (ack.asJson()['mac'] as String?) ?? '';
    final Uint8List expectedServerMac = await hmacSha256(authKey, utf8.encode('$transcript|s'));
    if (!constantTimeEquals(serverMac.isEmpty ? <int>[] : base64UrlDecode(serverMac), expectedServerMac)) {
      throw HandshakeException('server failed authentication');
    }

    final (Uint8List c2s, Uint8List s2c) = await _sessionKeys(shared, crypto, transcript);
    return SecureChannel._(
      socket,
      queue,
      SessionCipher(c2s),
      SessionCipher(s2c),
      server,
    );
  }

  static Future<SecureChannel> _asServer(ChannelTransport socket, ByteQueue queue, VaultCrypto crypto, LocalHello me) async {
    final SyncFrame hello = await _readPlain(queue);
    if (hello.type != FrameType.hello) {
      throw HandshakeException('expected HELLO, got ${hello.type}');
    }
    final Map<String, dynamic> helloJson = hello.asJson();
    final RemoteHello client = _parseHello(helloJson, expectedTag: me.vaultTag, selfId: me.deviceId);

    final X25519 x25519 = X25519();
    final SimpleKeyPair keyPair = await x25519.newKeyPair();
    final SimplePublicKey publicKey = await keyPair.extractPublicKey();
    final String ephPublic = base64UrlNoPad(publicKey.bytes);
    final String nonce = base64UrlNoPad(randomBytes(24));

    await _writePlain(socket, FrameType.helloAck, me.toJson(ephPublic, nonce));

    final SyncFrame auth = await _readPlain(queue);
    if (auth.type != FrameType.auth) {
      throw HandshakeException('expected AUTH, got ${auth.type}');
    }

    final Uint8List shared = await _sharedSecret(x25519, keyPair, client.ephemeral);
    final String transcript = _transcript(
      clientId: client.deviceId,
      serverId: me.deviceId,
      clientEph: client.ephemeral,
      serverEph: ephPublic,
      clientNonce: client.nonce,
      serverNonce: nonce,
    );

    final Uint8List authKey = await crypto.authKey();
    final Uint8List expectedClientMac = await hmacSha256(authKey, utf8.encode('$transcript|c'));
    final String mac = (auth.asJson()['mac'] as String?) ?? '';
    if (!constantTimeEquals(mac.isEmpty ? <int>[] : base64UrlDecode(mac), expectedClientMac)) {
      throw HandshakeException('client failed authentication');
    }

    final Uint8List serverMac = await hmacSha256(authKey, utf8.encode('$transcript|s'));
    await _writePlain(socket, FrameType.authOk, <String, dynamic>{'mac': base64UrlNoPad(serverMac)});

    final (Uint8List c2s, Uint8List s2c) = await _sessionKeys(shared, crypto, transcript);
    return SecureChannel._(
      socket,
      queue,
      SessionCipher(s2c),
      SessionCipher(c2s),
      client,
    );
  }

  static String _transcript({
    required String clientId,
    required String serverId,
    required String clientEph,
    required String serverEph,
    required String clientNonce,
    required String serverNonce,
  }) {
    return <String>['trove/${Protocol.version}', clientId, serverId, clientEph, serverEph, clientNonce, serverNonce].join('|');
  }

  static Future<Uint8List> _sharedSecret(X25519 algorithm, SimpleKeyPair keyPair, String peerEphemeral) async {
    final Uint8List peerBytes = base64UrlDecode(peerEphemeral);
    if (peerBytes.length != 32) {
      throw HandshakeException('bad ephemeral key length');
    }
    final SecretKey shared = await algorithm.sharedSecretKey(
      keyPair: keyPair,
      remotePublicKey: SimplePublicKey(peerBytes, type: KeyPairType.x25519),
    );
    return Uint8List.fromList(await shared.extractBytes());
  }

  static Future<(Uint8List, Uint8List)> _sessionKeys(Uint8List shared, VaultCrypto crypto, String transcript) async {
    final Uint8List master = await hkdfDerive(
      ikm: shared,
      salt: <int>[...crypto.vaultId, ...utf8.encode(transcript)],
      info: 'trove/session/v1',
      length: 32,
    );
    final Uint8List c2s = await hkdfDerive(ikm: master, salt: crypto.vaultId, info: 'c2s', length: 32);
    final Uint8List s2c = await hkdfDerive(ikm: master, salt: crypto.vaultId, info: 's2c', length: 32);
    return (c2s, s2c);
  }

  static RemoteHello _parseHello(Map<String, dynamic> json, {required String expectedTag, required String selfId}) {
    final int version = (json['v'] as num?)?.toInt() ?? 0;
    if (version != Protocol.version) {
      throw HandshakeException('protocol version $version != ${Protocol.version}');
    }
    final String tag = (json['tag'] as String?) ?? '';
    if (tag != expectedTag) {
      throw HandshakeException('different vault');
    }
    final String id = (json['id'] as String?) ?? '';
    if (id.isEmpty) {
      throw HandshakeException('missing device id');
    }
    if (id == selfId) {
      throw HandshakeException('connected to self');
    }
    final String eph = (json['eph'] as String?) ?? '';
    if (eph.isEmpty) {
      throw HandshakeException('missing ephemeral key');
    }
    return RemoteHello(
      deviceId: id,
      deviceName: (json['name'] as String?) ?? 'Device',
      platform: (json['os'] as String?) ?? 'unknown',
      ephemeral: eph,
      nonce: (json['nonce'] as String?) ?? '',
      listenPort: (json['p'] as num?)?.toInt() ?? 0,
    );
  }

  static Future<RemoteHello> _readHello(ByteQueue queue, {required String expectedTag, required String selfId}) async {
    final SyncFrame frame = await _readPlain(queue);
    if (frame.type != FrameType.helloAck) {
      throw HandshakeException('expected HELLO_ACK, got ${frame.type}');
    }
    return _parseHello(frame.asJson(), expectedTag: expectedTag, selfId: selfId);
  }

  static Future<void> _writePlain(ChannelTransport socket, int type, Map<String, dynamic> body) async {
    final Uint8List payload = jsonPayload(body);
    final Uint8List header = Uint8List(4);
    ByteData.sublistView(header).setUint32(0, payload.length + 1, Endian.big);
    socket.add(header);
    socket.add(<int>[type]);
    socket.add(payload);
    await socket.flush();
  }

  static Future<SyncFrame> _readPlain(ByteQueue queue) async {
    final Uint8List header = await queue.take(4);
    final int length = ByteData.sublistView(header).getUint32(0, Endian.big);
    if (length == 0 || length > Protocol.maxFrameBytes) {
      throw HandshakeException('bad frame length $length');
    }
    final Uint8List body = await queue.take(length);
    final int type = body[0];
    return SyncFrame(type, Uint8List.sublistView(body, 1));
  }

  /// Read the next frame.
  ///
  /// Session framing is `[u8 flags][u32 length][body]`. `flags & 1` means the
  /// body is sealed with the session key; otherwise it is a raw frame that is
  /// already authenticated by the attachment cipher (see [sendRaw]).
  Future<SyncFrame> next({Duration timeout = const Duration(seconds: 45)}) async {
    if (_isClosed) {
      throw ConnectionClosed();
    }
    try {
      final Uint8List header = await _queue.take(5).timeout(timeout, onTimeout: () => throw TimeoutException('idle peer'));
      final int flags = header[0];
      final int length = ByteData.sublistView(header, 1).getUint32(0, Endian.big);
      if (length == 0 || length > Protocol.maxFrameBytes) {
        throw ConnectionClosed('bad frame length $length');
      }
      final Uint8List body = await _queue.take(length);
      Uint8List plain;
      if ((flags & 1) == 1) {
        plain = await _receive.open(body);
      } else {
        plain = body;
        // Raw frames are only ever blob chunks. Anything else is a protocol
        // violation (or an attacker trying to downgrade a control frame).
        if (plain.isEmpty || plain[0] != FrameType.blobChunk) {
          throw ConnectionClosed('unexpected raw frame');
        }
      }
      if (plain.isEmpty) {
        throw ConnectionClosed('empty frame');
      }
      return SyncFrame(plain[0], Uint8List.sublistView(plain, 1));
    } on ConnectionClosed {
      rethrow;
    } on TimeoutException {
      rethrow;
    } catch (e) {
      throw ConnectionClosed('read failed: $e');
    }
  }

  /// Send a sealed frame. Serialized: concurrent callers queue up, so frame
  /// order on the wire always matches nonce order.
  Future<void> send(int type, [List<int> payload = const <int>[]]) {
    final Future<void> next = _sendChain.then((_) => _sendNow(type, payload));
    _sendChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _sendNow(int type, List<int> payload) async {
    if (_isClosed) {
      throw ConnectionClosed();
    }
    final Uint8List plain = Uint8List(1 + payload.length)..[0] = type;
    plain.setRange(1, plain.length, payload);
    final Uint8List sealed = await _send.seal(plain);
    await _write(1, sealed);
  }

  /// Write a framed message, converting any socket failure into a clean
  /// [ConnectionClosed]. Peers disappear while we are mid-write all the time
  /// (phone switches network, laptop suspends), and those cases must not become
  /// unhandled exceptions in the sync engine.
  Future<void> _write(int flags, Uint8List body) async {
    try {
      writeFrame(flags, body);
      await _socket.flush();
    } catch (e) {
      await close();
      throw ConnectionClosed('write failed: $e');
    }
  }

  /// Send an unsealed frame (attachment ciphertext, already AEAD protected by
  /// the blob key which is bound to the fingerprint). Saves a second full
  /// encrypt/decrypt pass on multi-gigabyte files.
  Future<void> sendRaw(int type, List<int> payload) {
    final Future<void> next = _sendChain.then((_) async {
      if (_isClosed) {
        throw ConnectionClosed();
      }
      final Uint8List body = Uint8List(1 + payload.length)..[0] = type;
      body.setRange(1, body.length, payload);
      await _write(0, body);
    });
    _sendChain = next.catchError((Object _) {});
    return next;
  }

  void writeFrame(int flags, Uint8List body) {
    final Uint8List header = Uint8List(5);
    header[0] = flags;
    ByteData.sublistView(header, 1).setUint32(0, body.length, Endian.big);
    _socket.add(header);
    _socket.add(body);
  }

  bool get isClosed => _isClosed;

  Future<void> close() async {
    if (_isClosed) {
      return;
    }
    _isClosed = true;
    try {
      _socket.destroy();
    } catch (_) {}
    try {
      await _queue.cancel();
    } catch (_) {}
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }
}