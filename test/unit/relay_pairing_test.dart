import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:trove/src/core/ids.dart';
import 'package:trove/src/core/pairing.dart';
import 'package:trove/src/core/secrets.dart';
import 'package:trove/src/sync/manager.dart';

/// Relay milestone: the pairing code carries a route, and the dial order keeps
/// the relay as a fallback rather than a default.

String sampleVaultId() => base64UrlNoPad(List<int>.generate(16, (int i) => i));
String sampleVaultKey() => base64UrlNoPad(List<int>.generate(32, (int i) => 200 - i));

/// A v1 payload as an older build wrote it: no relay keys at all.
String legacyV1Payload({String? relayOverride}) {
  final Map<String, dynamic> json = <String, dynamic>{
    'v': 1,
    'i': sampleVaultId(),
    'k': sampleVaultKey(),
    'n': 'Old Laptop',
    'p': 45872,
    'a': <String>['192.168.1.10'],
    'e': DateTime.now().add(const Duration(minutes: 10)).millisecondsSinceEpoch,
    if (relayOverride != null) 'r': relayOverride,
  };
  final String body = base64Url.encode(utf8.encode(jsonEncode(json)));
  return 'TROVE1:${body.replaceAll('=', '')}';
}

PairingPayload roundTrip(PairingPayload payload) {
  final PairingPayload? parsed = PairingPayload.tryDecode(payload.encode());
  expect(parsed, isNotNull, reason: 'a freshly encoded payload must parse');
  return parsed!;
}

void main() {
  group('pairing payload', () {
    test('round-trips without a relay', () {
      final PairingPayload payload = PairingPayload(
        vaultId: sampleVaultId(),
        vaultKey: sampleVaultKey(),
        deviceName: 'Laptop',
        port: 45872,
        addresses: <String>['192.168.1.10', '100.64.0.2'],
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      );
      final PairingPayload parsed = roundTrip(payload);
      expect(parsed.relay, isNull);
      expect(parsed.relayTls, isFalse);
      expect(parsed.addresses, <String>['192.168.1.10', '100.64.0.2']);
      expect(parsed.deviceName, 'Laptop');
      expect(parsed.port, 45872);
    });

    test('round-trips with a relay and the TLS hint', () {
      final PairingPayload payload = PairingPayload(
        vaultId: sampleVaultId(),
        vaultKey: sampleVaultKey(),
        deviceName: 'Laptop',
        port: 45872,
        addresses: <String>['192.168.1.10'],
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        relay: 'relay.example.com:45872',
        relayTls: true,
      );
      final PairingPayload parsed = roundTrip(payload);
      expect(parsed.relay, 'relay.example.com:45872');
      expect(parsed.relayTls, isTrue);
    });

    test('a relay hint survives when it carries no explicit port', () {
      final PairingPayload payload = PairingPayload(
        vaultId: sampleVaultId(),
        vaultKey: sampleVaultKey(),
        deviceName: 'Laptop',
        port: 45872,
        addresses: const <String>[],
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        relay: 'relay.example.com',
      );
      expect(roundTrip(payload).relay, 'relay.example.com');
    });

    test('a v1 payload written before the relay existed still parses', () {
      final PairingPayload? parsed = PairingPayload.tryDecode(legacyV1Payload());
      expect(parsed, isNotNull);
      expect(parsed!.vaultId, sampleVaultId());
      expect(parsed.vaultKey, sampleVaultKey());
      expect(parsed.deviceName, 'Old Laptop');
      expect(parsed.port, 45872);
      expect(parsed.addresses, <String>['192.168.1.10']);
      expect(parsed.relay, isNull, reason: 'no relay field means no relay');
      expect(parsed.isExpired, isFalse);
    });

    test('a malformed relay hint is dropped, not passed to a socket', () {
      for (final String bad in <String>[
        'https://relay.example.com',
        'relay.example.com/path',
        'relay.example.com:notaport',
        'relay.example.com:99999',
        'relay .example.com',
        'relay.example.com:',
      ]) {
        final PairingPayload? parsed = PairingPayload.tryDecode(legacyV1Payload(relayOverride: bad));
        expect(parsed, isNotNull, reason: 'the rest of the code is still valid: $bad');
        expect(parsed!.relay, isNull, reason: 'must reject "$bad"');
      }
    });

    test('encode omits the relay key entirely when there is none', () {
      final PairingPayload payload = PairingPayload(
        vaultId: sampleVaultId(),
        vaultKey: sampleVaultKey(),
        deviceName: 'Laptop',
        port: 45872,
        addresses: const <String>[],
        expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      );
      final String body = payload.encode().split('TROVE1:').last;
      final String padded = body.padRight((body.length + 3) ~/ 4 * 4, '=');
      final Map<String, dynamic> json = jsonDecode(utf8.decode(base64Url.decode(padded))) as Map<String, dynamic>;
      expect(json.containsKey('r'), isFalse);
      expect(json.containsKey('rt'), isFalse);
      expect(json['v'], 1, reason: 'adding a route must not bump the version');
    });

    test('build() from a real identity keeps the relay it was given', () async {
      final PairingPayload built = await PairingPayload.build(
        identity: VaultIdentity(
          vaultId: sampleVaultId(),
          vaultKey: sampleVaultKey(),
          deviceId: uuidv7(),
          deviceName: 'Desktop',
        ),
        port: 45872,
        relay: 'relay.example.com:45872',
        relayTls: true,
      );
      final PairingPayload parsed = roundTrip(built);
      expect(parsed.relay, 'relay.example.com:45872');
      expect(parsed.relayTls, isTrue);
    });
  });

  group('candidate ordering', () {
    test('prefers discovery, then lastAddress, then manual, then the relay', () {
      final List<String> ordered = orderCandidates(
        discovered: <String>['192.168.1.20:45872'],
        lastAddress: '192.168.1.99:45872',
        peerManual: <String>['10.0.0.5:45872'],
        userManual: <String>['phone.tailnet.ts.net:45872'],
        relay: 'relay.example.com:45872',
      );
      expect(ordered, <String>[
        '192.168.1.20:45872',
        '192.168.1.99:45872',
        '10.0.0.5:45872',
        'phone.tailnet.ts.net:45872',
        'relay.example.com:45872',
      ]);
    });

    test('drops duplicates so no address is dialled twice in one pass', () {
      final List<String> ordered = orderCandidates(
        discovered: <String>['192.168.1.20:45872'],
        lastAddress: '192.168.1.20:45872',
        userManual: <String>['192.168.1.20:45872'],
      );
      expect(ordered, <String>['192.168.1.20:45872']);
    });

    test('ignores empty entries', () {
      final List<String> ordered = orderCandidates(
        discovered: <String>['', '   '],
        lastAddress: null,
        peerManual: <String>[''],
        userManual: const <String>[],
        relay: '',
      );
      expect(ordered, isEmpty);
    });

    test('a relay-only peer still yields exactly one candidate', () {
      expect(orderCandidates(relay: 'relay.example.com:45872'), <String>['relay.example.com:45872']);
    });
  });

  group('relay config', () {
    test('is off until an endpoint is set', () {
      expect(SyncConfig().relayUsable, isFalse);
      expect(SyncConfig(relayEndpoint: '   ').relayUsable, isFalse);
      expect(SyncConfig(relayEndpoint: 'relay.example.com').relayUsable, isTrue);
    });

    test('a disabled relay is never usable even with an endpoint', () {
      final SyncConfig config = SyncConfig(relayEndpoint: 'relay.example.com', relayEnabled: false);
      expect(config.relayUsable, isFalse);
      expect(config.relayTarget, ('relay.example.com', 45872), reason: 'address is kept for when it is re-enabled');
    });

    test('honours an explicit port and the default otherwise', () {
      expect(SyncConfig(relayEndpoint: 'relay.example.com:5000').relayTarget, ('relay.example.com', 5000));
      expect(SyncConfig(relayEndpoint: 'relay.example.com').relayTarget, ('relay.example.com', 45872));
    });

    test('copy() keeps relay settings', () {
      final SyncConfig config = SyncConfig(
        relayEndpoint: 'relay.example.com:5000',
        relayPort: 5000,
        relayTls: true,
        relayEnabled: false,
      ).copy();
      expect(config.relayEndpoint, 'relay.example.com:5000');
      expect(config.relayPort, 5000);
      expect(config.relayTls, isTrue);
      expect(config.relayEnabled, isFalse);
    });
  });
}
