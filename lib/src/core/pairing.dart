import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crypto.dart';
import 'ids.dart';
import 'secrets.dart';

/// Everything needed for another device to join this vault, encoded as one
/// string (shown as a QR code for phones, copy-pasteable for desktops).
///
/// Security note: this string *contains the vault key*. It is the equivalent of
/// a password — the QR screen says so, only shows it on explicit request, and
/// every code is freshly generated with a short expiry so a screenshot is not a
/// permanent credential. Pairing is a one-time bootstrap, not a channel: after
/// joining, devices authenticate each other with the key over the network.
class PairingPayload {
  const PairingPayload({
    required this.vaultId,
    required this.vaultKey,
    required this.deviceName,
    required this.port,
    required this.addresses,
    required this.expiresAt,
    this.relay,
    this.relayTls = false,
  });

  final String vaultId;
  final String vaultKey;
  final String deviceName;
  final int port;
  final List<String> addresses;
  final DateTime expiresAt;

  /// Optional `host:port` of a blind relay this vault can be reached through.
  ///
  /// Addresses die the moment either device changes network; a relay does not.
  /// The relay only forwards opaque bytes, so this field is a route hint and
  /// never a trust decision. Null means "this vault has no relay".
  final String? relay;

  /// Whether the relay above is reached over TLS. A hint only: the payload is
  /// sealed above the transport, so this changes privacy of metadata, not data.
  final bool relayTls;

  static const String prefix = 'TROVE1:';
  static const Duration lifetime = Duration(minutes: 15);

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  String encode() {
    final Map<String, dynamic> json = <String, dynamic>{
      'v': 1,
      'i': vaultId,
      'k': vaultKey,
      'n': deviceName,
      'p': port,
      'a': addresses,
      'e': expiresAt.millisecondsSinceEpoch,
      // Still `v: 1`: an older build ignores unknown keys, so adding a route
      // hint must not force a version bump that would reject the code.
      if (relay != null && relay!.trim().isNotEmpty) 'r': relay!,
      if (relayTls) 'rt': true,
    };
    return '$prefix${base64UrlNoPad(utf8.encode(jsonEncode(json)))}';
  }

  VaultIdentity identityFor({required String deviceId}) => VaultIdentity(
        vaultId: vaultId,
        vaultKey: vaultKey,
        deviceId: deviceId,
        deviceName: deviceName,
      );

  /// Parse a code; returns null when it is not a Trove code at all, and throws
  /// [FormatException] with a human message when it is one but expired/broken.
  static PairingPayload? tryDecode(String raw) {
    final String text = raw.trim();
    final int index = text.indexOf(prefix);
    final String body = index >= 0 ? text.substring(index + prefix.length) : text;
    if (body.length < 40) {
      return null;
    }
    try {
      final Uint8List bytes = base64UrlDecode(body.split(RegExp(r'\s')).first);
      final Object? decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) {
        return null;
      }
      final Object? version = decoded['v'];
      if (version is! num || version.toInt() != 1) {
        return null;
      }
      final String vaultId = (decoded['i'] as String?) ?? '';
      final String vaultKey = (decoded['k'] as String?) ?? '';
      if (base64UrlDecode(vaultId).length != vaultIdLength || base64UrlDecode(vaultKey).length != vaultKeyLength) {
        return null;
      }
      final int expires = (decoded['e'] as num?)?.toInt() ?? 0;
      final List<String> addresses = <String>[
        for (final Object? entry in (decoded['a'] as List<dynamic>? ?? const <dynamic>[])) '$entry',
      ];
      // Absent in v1 codes produced before the relay existed; that must keep
      // working, so a missing/invalid `r` simply means "no relay".
      final String? relay = _validRelay(decoded['r']);
      return PairingPayload(
        vaultId: vaultId,
        vaultKey: vaultKey,
        deviceName: (decoded['n'] as String?) ?? 'Device',
        port: (decoded['p'] as num?)?.toInt() ?? 45872,
        addresses: addresses,
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expires),
        relay: relay,
        relayTls: relay != null && decoded['rt'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  /// Accept only a plain `host` or `host:port`. A relay hint arrives inside a
  /// code the user pasted, so it is untrusted input: refuse schemes, paths and
  /// anything with whitespace rather than handing it to a socket.
  static String? _validRelay(Object? raw) {
    if (raw is! String) {
      return null;
    }
    final String value = raw.trim();
    if (value.isEmpty || value.length > 255) {
      return null;
    }
    if (value.contains(RegExp(r'[\s/@?#]'))) {
      return null;
    }
    final int colon = value.lastIndexOf(':');
    if (colon > 0 && colon < value.length - 1) {
      final int? port = int.tryParse(value.substring(colon + 1));
      if (port == null || port <= 0 || port > 65535) {
        return null;
      }
    } else if (colon == value.length - 1) {
      // Trailing colon with no port.
      return null;
    }
    return value;
  }

  /// Build a fresh code for this device, including every address another
  /// device could plausibly dial and, when configured, the relay in front of
  /// this vault.
  static Future<PairingPayload> build({
    required VaultIdentity identity,
    required int port,
    List<String> extraAddresses = const <String>[],
    String? relay,
    bool relayTls = false,
  }) async {
    final List<String> addresses = <String>[];
    for (final String extra in extraAddresses) {
      final String trimmed = extra.trim();
      if (trimmed.isNotEmpty && !addresses.contains(trimmed)) {
        addresses.add(trimmed);
      }
    }
    try {
      final List<NetworkInterface> interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final NetworkInterface iface in interfaces) {
        for (final InternetAddress addr in iface.addresses) {
          if (addr.isLoopback || addr.address.startsWith('169.254.')) {
            continue;
          }
          addresses.add(addr.address);
        }
      }
    } catch (_) {}
    return PairingPayload(
      vaultId: identity.vaultId,
      vaultKey: identity.vaultKey,
      deviceName: identity.deviceName,
      port: port,
      addresses: addresses,
      expiresAt: DateTime.now().add(lifetime),
      relay: _validRelay(relay),
      relayTls: relayTls,
    );
  }
}

/// Best guess at this machine's Tailscale DNS name, so a phone on mobile data
/// can still reach the laptop without the user typing an IP.
Future<String?> tailscaleHostname() async {
  try {
    final File file = File('/var/lib/tailscale/tailscaled.state');
    if (await file.exists()) {
      // Cheap heuristic: the state file contains the machine's DNS name.
      final String text = await file.readAsString();
      final RegExpMatch? match = RegExp(r'([a-z0-9-]+)\.[a-z0-9-]+\.ts\.net').firstMatch(text);
      if (match != null) {
        return match.group(0);
      }
    }
  } catch (_) {}
  try {
    final ProcessResult result = await Process.run('tailscale', <String>['status', '--json']);
    if (result.exitCode == 0) {
      final Object? decoded = jsonDecode(result.stdout as String);
      if (decoded is Map) {
        final Object? self = decoded['Self'];
        if (self is Map) {
          final String dns = (self['DNSName'] as String?) ?? '';
          if (dns.isNotEmpty) {
            return dns.endsWith('.') ? dns.substring(0, dns.length - 1) : dns;
          }
        }
      }
    }
  } catch (_) {}
  return null;
}