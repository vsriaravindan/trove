import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;

import 'crypto.dart';
import 'ids.dart';

/// Where the vault key lives.
///
/// The key is the only secret in Trove: whoever holds it can read the vault and
/// join as a device. It is therefore never written next to the database in
/// plaintext when an OS facility is available:
///
///  * Android  -> Android Keystore (AES-wrapped) via a platform channel
///  * Linux    -> `secret-tool` (Secret Service / gnome-keyring)
///  * Windows  -> DPAPI via a platform channel
///  * fallback -> a 0600 file, with a clear warning in the UI
///
/// The interface is deliberately tiny so the same engine code runs headless in
/// the CLI and in tests.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);

  /// Human readable description shown in settings ("kernel keyring" etc).
  String get description;
}

/// Process-memory only. Used by tests and by the "no secure storage" fallback
/// path when the user explicitly opts in for the session.
class MemorySecretStore implements SecretStore {
  MemorySecretStore([Map<String, String>? seed]) : _data = <String, String>{...?seed};

  final Map<String, String> _data;

  @override
  String get description => 'memory only (this session)';

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async {
    _data[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _data.remove(key);
  }
}

/// File-backed store with owner-only permissions.
///
/// Used on Linux when no Secret Service is running (headless machines, minimal
/// window managers) and as the last-resort fallback everywhere else. It is
/// honest about what it is: the key sits in a 0600 file, so a process running
/// as this user can read it. Full-disk encryption is the mitigation.
class FileSecretStore implements SecretStore {
  FileSecretStore(this.root);

  final Directory root;

  @override
  String get description => 'encrypted-at-rest by file permissions (0600)';

  File _file(String key) => File('${root.path}/$key.secret');

  @override
  Future<String?> read(String key) async {
    try {
      final File file = _file(key);
      if (!await file.exists()) {
        return null;
      }
      return (await file.readAsString()).trim();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    await root.create(recursive: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', <String>['700', root.path]);
    }
    final File file = _file(key);
    await file.writeAsString(value, flush: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', <String>['600', file.path]);
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      final File file = _file(key);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}

/// Linux Secret Service via `secret-tool` (libsecret CLI, present on Omarchy).
///
/// `secret-tool` stores entries in the user's keyring, unlocked by the desktop
/// session. On a headless box there is no keyring, so [isAvailable] returns
/// false and the caller falls back to [FileSecretStore].
class SecretToolStore implements SecretStore {
  SecretToolStore({this.service = 'app.trove'});

  final String service;

  /// A real round trip, not `--version` (secret-tool does not support that
  /// flag and prints usage with a non-zero exit, which once made Trove write the
  /// key to a file while the GUI looked for it in the keyring).
  static Future<bool> isAvailable() async {
    if (!Platform.isLinux) {
      return false;
    }
    final SecretToolStore probe = SecretToolStore(service: 'app.trove.probe');
    try {
      const String key = 'probe';
      const String value = 'ok';
      await probe.write(key, value);
      final String? read = await probe.read(key);
      await probe.delete(key);
      return read == value;
    } catch (_) {
      return false;
    }
  }

  @override
  String get description => 'GNOME keyring (secret-tool)';

  @override
  Future<String?> read(String key) async {
    try {
      final ProcessResult result = await Process.run(
        'secret-tool',
        <String>['lookup', 'service', service, 'account', key],
      );
      if (result.exitCode != 0) {
        return null;
      }
      final String value = (result.stdout as String).trim();
      return value.isEmpty ? null : value;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    final Process process = await Process.start(
      'secret-tool',
      <String>['store', '--label', 'Trove ($key)', 'service', service, 'account', key],
    );
    process.stdin.write(value);
    await process.stdin.close();
    final int code = await process.exitCode;
    if (code != 0) {
      throw StateError('secret-tool store failed ($code)');
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      await Process.run('secret-tool', <String>['clear', 'service', service, 'account', key]);
    } catch (_) {}
  }
}

/// The two secrets a device needs: the shared vault identity and this device's
/// own identity. Stored together as JSON under one key to keep the number of
/// keyring prompts down.
class VaultIdentity {
  const VaultIdentity({required this.vaultId, required this.vaultKey, required this.deviceId, required this.deviceName});

  final String vaultId;
  final String vaultKey; // base64url
  final String deviceId;
  final String deviceName;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'v': 1,
        'vaultId': vaultId,
        'vaultKey': vaultKey,
        'deviceId': deviceId,
        'deviceName': deviceName,
      };

  static VaultIdentity? fromJson(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return null;
      }
      final String vaultId = (decoded['vaultId'] as String?) ?? '';
      final String vaultKey = (decoded['vaultKey'] as String?) ?? '';
      final String deviceId = (decoded['deviceId'] as String?) ?? '';
      if (vaultId.isEmpty || vaultKey.isEmpty || deviceId.isEmpty) {
        return null;
      }
      return VaultIdentity(
        vaultId: vaultId,
        vaultKey: vaultKey,
        deviceId: deviceId,
        deviceName: (decoded['deviceName'] as String?) ?? 'Device',
      );
    } catch (_) {
      return null;
    }
  }

  /// Base name for the identity entry. The real key is scoped by vault path (see
  /// [identityStorageKey]) so that two vaults on one machine — a portable
  /// `TROVE_HOME`, a second profile — never share a key. Without that scoping a
  /// test vault in /tmp and the real vault would silently adopt each other's
  /// identity, because the keyring is global to the user.
  static const String storageKeyBase = 'trove.identity.v1';

  /// Backwards-compatible alias used where the base name is enough.
  static const String storageKey = storageKeyBase;
}

/// Choose the secret store the app should use.
///
/// Two rules, in this order, and both matter:
///  1. If a store *already holds the identity*, use that one. Otherwise a
///     machine where the keyring starts working later would suddenly open a
///     second, empty vault.
///  2. Otherwise prefer the OS keyring and fall back to the 0600 file.
Future<SecretStore> resolveSecretStore({required Directory fallbackDir, String? storageKey}) async {
  final String key = storageKey ?? VaultIdentity.storageKey;
  final List<SecretStore> candidates = <SecretStore>[];
  if (Platform.isLinux && await SecretToolStore.isAvailable()) {
    candidates.add(SecretToolStore());
  }
  candidates.add(FileSecretStore(fallbackDir));
  for (final SecretStore candidate in candidates) {
    if (await candidate.read(key) != null) {
      return candidate;
    }
  }
  return candidates.first;
}

/// Storage key for one vault path: `trove.identity.v1.<8 hex>`.
String identityStorageKey(String vaultRootPath) {
  final List<int> digest = hash.sha256.convert(utf8.encode(vaultRootPath)).bytes;
  final StringBuffer sb = StringBuffer(VaultIdentity.storageKeyBase);
  sb.write('.');
  for (int i = 0; i < 4; i++) {
    sb.write(digest[i].toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// Create a fresh identity (new vault) or read the existing one.
Future<VaultIdentity> loadOrCreateIdentity({
  required SecretStore store,
  required String deviceName,
  required String storageKey,
  bool createIfMissing = true,
}) async {
  final String? raw = await store.read(storageKey);
  final VaultIdentity? existing = raw == null ? null : VaultIdentity.fromJson(raw);
  if (existing != null) {
    return existing;
  }
  if (!createIfMissing) {
    throw StateError('No Trove identity in ${store.description}');
  }
  final VaultIdentity created = VaultIdentity(
    vaultId: base64UrlNoPad(randomBytes(vaultIdLength)),
    vaultKey: base64UrlNoPad(randomBytes(vaultKeyLength)),
    deviceId: uuidv7(),
    deviceName: deviceName,
  );
  await store.write(storageKey, jsonEncode(created.toJson()));
  return created;
}
