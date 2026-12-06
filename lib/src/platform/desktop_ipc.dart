import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dart:typed_data';

/// Desktop single-instance support.
///
/// Opening Trove twice must not produce two windows editing one vault, and the
/// `trove` CLI needs a way to tell the running window "show yourself" or "open
/// quick capture now". Both are the same mechanism: a loopback IPC server that
/// the first instance owns; later launches connect, send one command, and exit.
class DesktopIpc {
  DesktopIpc({this.onCommand});

  final void Function(String command, Map<String, dynamic> args)? onCommand;

  static const String _socketName = 'trove-ipc.sock';

  final List<Socket> _clients = <Socket>[];
  ServerSocket? _server;
  String? _unixPath;

  bool get isPrimary => _server != null;

  /// Try to become the primary instance.
  ///
  /// Returns false when another instance owns the endpoint; in that case the
  /// caller should forward its arguments with [sendToPrimary] and exit.
  Future<bool> tryBecomePrimary() async {
    if (Platform.isWindows) {
      try {
        _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, _ipcPort());
        _server!.listen(_handle);
        return true;
      } catch (_) {
        return false;
      }
    }
    final String dir = _runtimeDir();
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {}
    final String path = '$dir/$_socketName';
    _unixPath = path;
    try {
      final ServerSocket socket = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
      );
      _server = socket;
      socket.listen(_handle);
      return true;
    } catch (_) {
      // Stale socket from a crash: remove and retry once.
      try {
        final File stale = File(path);
        if (await stale.exists()) {
          await stale.delete();
        }
        final ServerSocket socket = await ServerSocket.bind(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
        );
        _server = socket;
        socket.listen(_handle);
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  void _handle(Socket socket) {
    _clients.add(socket);
    final BytesBuilder buffer = BytesBuilder(copy: false);
    socket.listen(
      (Uint8List data) {
        buffer.add(data);
        if (buffer.length > 1 << 20) {
          socket.destroy();
        }
      },
      onDone: () {
        _clients.remove(socket);
        try {
          final String raw = utf8.decode(buffer.takeBytes());
          if (raw.trim().isEmpty) {
            return;
          }
          final Object? decoded = jsonDecode(raw.trim());
          if (decoded is Map) {
            final String command = (decoded['cmd'] as String?) ?? 'show';
            final Object? args = decoded['args'];
            onCommand?.call(command, args is Map ? Map<String, dynamic>.from(args) : <String, dynamic>{});
          }
        } catch (_) {}
        try {
          socket.destroy();
        } catch (_) {}
        _closeClients();
      },
      onError: (Object _) {
        _clients.remove(socket);
      },
      cancelOnError: false,
    );
  }

  void _closeClients() {
    for (final Socket client in List<Socket>.of(_clients)) {
      try {
        client.flush();
        client.destroy();
      } catch (_) {}
    }
    _clients.clear();
  }

  /// Send a command to the running instance. Returns false when nothing is
  /// listening (i.e. we are the first instance).
  static Future<bool> sendToPrimary(String command, [Map<String, dynamic> args = const <String, dynamic>{}]) async {
    final String payload = jsonEncode(<String, dynamic>{'cmd': command, 'args': args});
    try {
      if (Platform.isWindows) {
        final Socket socket = await Socket.connect(InternetAddress.loopbackIPv4, _ipcPort(), timeout: const Duration(milliseconds: 600));
        socket.add(utf8.encode(payload));
        await socket.flush();
        await socket.close();
        return true;
      }
      final String path = '${_runtimeDir()}/$_socketName';
      final Socket socket = await Socket.connect(
        InternetAddress(path, type: InternetAddressType.unix),
        0,
        timeout: const Duration(milliseconds: 600),
      );
      socket.add(utf8.encode(payload));
      await socket.flush();
      await socket.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> dispose() async {
    _closeClients();
    await _server?.close();
    _server = null;
    final String? path = _unixPath;
    if (path != null) {
      try {
        final File file = File(path);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  static int _ipcPort() {
    final String? override = Platform.environment['TROVE_IPC_PORT'];
    final int? parsed = override == null ? null : int.tryParse(override);
    return parsed ?? 45899;
  }

  static String _runtimeDir() {
    final String? xdg = Platform.environment['XDG_RUNTIME_DIR'];
    if (xdg != null && xdg.isNotEmpty) {
      return xdg;
    }
    return Directory.systemTemp.path;
  }
}
