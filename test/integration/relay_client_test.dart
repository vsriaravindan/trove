import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:trove/src/sync/relay_client.dart';

/// End-to-end check of the Dart relay client against the real Python relay.
///
/// Proves the two speak the same protocol, that two peers pair, that bytes
/// survive both directions with no handshake residue, and that a wrong tag is
/// isolated.
Future<void> main() async {
  final Process relay = await Process.start(
    'python3',
    <String>['relay.py', '--port', '45999', '--max-lifetime', '60'],
    workingDirectory: 'relay',
  );
  relay.stdout.transform(utf8.decoder).listen((String l) => stdout.write('  relay| $l'));
  relay.stderr.transform(utf8.decoder).listen((String l) => stderr.write('  relay! $l'));
  await Future<void>.delayed(const Duration(seconds: 2));

  final List<bool> results = <bool>[];
  bool check(bool cond, String label) {
    results.add(cond);
    stdout.writeln('${cond ? 'PASS' : 'FAIL'}  $label');
    return cond;
  }

  /// Concatenate preloaded bytes with the live stream, then read exactly [n].
  Future<Uint8List> readExactly(RelayConnection c, int n) async {
    final BytesBuilder buf = BytesBuilder(copy: true)..add(c.preloaded);
    final Completer<Uint8List> done = Completer<Uint8List>();
    late StreamSubscription<List<int>> sub;
    sub = c.incoming.listen((List<int> chunk) {
      buf.add(chunk);
      if (buf.length >= n && !done.isCompleted) {
        done.complete(buf.takeBytes());
        sub.cancel();
      }
    });
    if (buf.length >= n) {
      final Uint8List out = buf.takeBytes();
      sub.cancel();
      return out;
    }
    return done.future.timeout(const Duration(seconds: 10));
  }

  try {
    const String tag = 'a1b2c3d4';

    final Future<RelayConnection> aFuture = RelayClient.connect(
      host: '127.0.0.1',
      port: 45999,
      vaultTag: tag,
      timeout: const Duration(seconds: 20),
    );
    await Future<void>.delayed(const Duration(milliseconds: 600));

    final Future<RelayConnection> bFuture = RelayClient.connect(
      host: '127.0.0.1',
      port: 45999,
      vaultTag: tag,
      timeout: const Duration(seconds: 20),
    );

    final List<RelayConnection> peers =
        await Future.wait<RelayConnection>(<Future<RelayConnection>>[aFuture, bFuture])
            .timeout(const Duration(seconds: 30));
    final RelayConnection a = peers[0];
    final RelayConnection b = peers[1];
    check(true, 'both peers paired through the relay');

    final Uint8List fromA = Uint8List.fromList(utf8.encode('A' * 64));
    final Uint8List fromB = Uint8List.fromList(utf8.encode('B' * 64));

    final Future<Uint8List> bSeenFuture = readExactly(b, 64);
    a.add(fromA);
    await a.flush();
    final Uint8List bSeen = await bSeenFuture;
    check(bSeen.length == 64 && bSeen.every((int x) => x == 0x41),
        'A -> B arrives clean (all 64 bytes 0x41, no handshake residue)');

    final Future<Uint8List> aSeenFuture = readExactly(a, 64);
    b.add(fromB);
    await b.flush();
    final Uint8List aSeen = await aSeenFuture;
    check(aSeen.length == 64 && aSeen.every((int x) => x == 0x42),
        'B -> A arrives clean (all 64 bytes 0x42, no handshake residue)');

    bool isolated = false;
    try {
      final RelayConnection stray = await RelayClient.connect(
        host: '127.0.0.1',
        port: 45999,
        vaultTag: 'ffffffff',
        timeout: const Duration(seconds: 3),
      );
      stray.destroy();
    } on RelayException {
      isolated = true;
    } on TimeoutException {
      isolated = true;
    }
    check(isolated, 'a different vault tag does not join the pair');

    a.destroy();
    b.destroy();
  } finally {
    relay.kill();
    await relay.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
  }

  final int passed = results.where((bool r) => r).length;
  stdout.writeln('\n$passed/${results.length} relay-client checks passed');
  exitCode = passed == results.length ? 0 : 1;
}
