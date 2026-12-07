import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'core/app_settings.dart';
import 'core/db.dart';
import 'core/engine.dart';
import 'core/ids.dart';
import 'core/notifier.dart';
import 'core/pairing.dart';
import 'core/paths.dart';
import 'core/secrets.dart';
import 'platform/native.dart';
import 'ui/thumb_cache.dart';

/// What the UI needs to know at any moment.
class AppState {
  const AppState({this.engine, this.loading = true, this.error});

  final VaultEngine? engine;
  final bool loading;
  final String? error;

  bool get ready => engine != null;
}

/// Owns the vault for the whole app: opens it, keeps sync running, applies
/// settings, and bridges Android's platform services.
///
/// The UI talks to this class only; it never opens a database itself.
class TroveController extends ChangeNotifier {
  TroveController();

  final TroveNotifier<AppState> state = TroveNotifier<AppState>(const AppState());
  final StreamController<SharedPayload> _shares = StreamController<SharedPayload>.broadcast();

  late TrovePaths paths;
  late AppSettings settings;
  late SecretStore secrets;
  ThumbCache? _thumbs;

  StreamSubscription<void>? _settingsSub;
  StreamSubscription<SharedPayload>? _shareSub;
  StreamSubscription<void>? _engineChangesSub;
  bool _disposed = false;
  bool _backgroundSyncOn = false;
  String? _selectedCollectionId;

  VaultEngine? get engine => state.value.engine;
  AppState get appState => state.value;
  ThumbCache get thumbs => _thumbs ??= ThumbCache(engine!.blobs);
  bool get isAndroid => Platform.isAndroid;

  String get platformLabel {
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    if (Platform.isMacOS) return 'macos';
    return 'unknown';
  }

  String get selectedCollectionId => _selectedCollectionId ?? engine?.defaultCollection?.id ?? '';

  Stream<SharedPayload> get incomingShares => _shares.stream;

  /// Load settings and try to open an existing vault.
  ///
  /// The overrides exist so widget tests can render the real screens against a
  /// throwaway vault without a platform channel or the user's data.
  Future<void> boot({
    TrovePaths? pathsOverride,
    SecretStore? secretsOverride,
    AppSettings? settingsOverride,
  }) async {
    try {
      String? androidDir;
      if (Platform.isAndroid) {
        final Directory dir = await getApplicationSupportDirectory();
        androidDir = dir.path;
      }
      paths = pathsOverride ?? await TrovePaths.resolve(androidDataDir: androidDir);
      await paths.ensure();
      settings = settingsOverride ?? await AppSettings.load(paths.settingsFile);
      secrets = secretsOverride ?? await _buildSecretStore();
      _settingsSub = null;
      settings.revision.addListener(_onSettingsChanged);
      final VaultEngine? restored = await _openExisting();
      _wireAndroid();
      // NOTE: take the result directly. Reading `engine` here would read the
      // state that has not been assigned yet, which silently left a restored
      // vault stuck on the onboarding screen.
      state.value = AppState(engine: restored, loading: false);
      notifyListeners();
      return;
    } catch (e, st) {
      state.value = AppState(loading: false, error: '$e');
      await _logBootIssue('boot failed: $e\n$st');
      notifyListeners();
    }
  }

  /// Append a boot/open failure to `boot.log` next to the vault. Silent
  /// fallbacks are convenient for the user and terrible for debugging; this
  /// keeps the app honest about what went wrong.
  Future<void> _logBootIssue(String message) async {
    try {
      final Directory dir = paths.support;
      await dir.create(recursive: true);
      final File file = File('${dir.path}/boot.log');
      await file.writeAsString(
        '[${DateTime.now().toIso8601String()}] $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  Future<SecretStore> _buildSecretStore() async {
    final String key = identityStorageKey(paths.vaultRoot.path);
    // Android Keystore / Windows DPAPI are authoritative when present.
    if (await Native.platformSecretsAvailable()) {
      final _PlatformSecretStore native = _PlatformSecretStore();
      if (await native.read(key) != null) {
        return native;
      }
      final SecretStore fallback = FileSecretStore(paths.secretDir);
      if (await fallback.read(key) != null) {
        return fallback;
      }
      return native;
    }
    return resolveSecretStore(fallbackDir: paths.secretDir, storageKey: key);
  }

  Future<VaultEngine?> _openExisting() async {
    try {
      if (!await File('${paths.vaultRoot.path}/vault.db').exists()) {
        // No database yet: only open when an identity already exists for a
        // vault that was created but never written to.
        final String? raw = await secrets.read(identityStorageKey(paths.vaultRoot.path));
        if (raw == null) {
          return null;
        }
      }
      final VaultEngine opened = await VaultEngine.open(
        root: paths.vaultRoot,
        secrets: secrets,
        deviceName: settings.deviceName,
        platform: platformLabel,
        createIfMissing: false,
      );
      _attach(opened);
      return opened;
    } on VaultTooNewException catch (e) {
      state.value = AppState(loading: false, error: e.toString());
      await _logBootIssue('vault too new: $e');
      return null;
    } catch (e, st) {
      // Corrupt or mismatched identity: leave the user at the welcome screen
      // rather than replacing data behind their back, but record why.
      await _logBootIssue('open failed: $e\n$st');
      return null;
    }
  }

  /// Create a brand new vault on this device.
  Future<void> createVault({required String deviceName}) async {
    await settings.setDeviceName(deviceName);
    final VaultEngine opened = await VaultEngine.open(
      root: paths.vaultRoot,
      secrets: secrets,
      deviceName: settings.deviceName,
      platform: platformLabel,
      createIfMissing: true,
    );
    await settings.setOnboardingDone(true);
    _attach(opened);
    state.value = AppState(engine: opened, loading: false);
    notifyListeners();
  }

  /// Join a vault from a pairing code / QR payload.
  Future<void> joinVault({required String deviceName, required String payload}) async {
    final PairingPayload? parsed = PairingPayload.tryDecode(payload);
    if (parsed == null) {
      throw const FormatException('That does not look like a Trove pairing code.');
    }
    if (parsed.isExpired) {
      throw const FormatException('This pairing code has expired. Generate a fresh one on the other device.');
    }
    await settings.setDeviceName(deviceName);
    // Write the identity before opening so the engine finds it.
    final VaultIdentity identity = parsed.identityFor(deviceId: _newDeviceId());
    await secrets.write(identityStorageKey(paths.vaultRoot.path), jsonEncode(identity.toJson()));
    // Keep *every* address the other device advertised, not just the first.
    // A laptop usually has several (Wi-Fi, USB tether, Tailscale) on different
    // subnets, and only one of them is reachable from this phone; picking the
    // first one is what made pairing silently fail before.
    final List<String> peers = <String>{
      ...settings.manualPeers,
      for (final String address in parsed.addresses) _endpoint(address, parsed.port),
    }.where((String e) => e.trim().isNotEmpty && !e.startsWith(':')).toList();
    await settings.setManualPeers(peers);
    // Adopt the vault's relay so both devices meet on the same route when the
    // addresses in this code go stale.
    if (parsed.relay != null) {
      await settings.setRelayAddress(parsed.relay!);
      await settings.setRelayTls(parsed.relayTls);
    }
    final VaultEngine opened = await VaultEngine.open(
      root: paths.vaultRoot,
      secrets: secrets,
      deviceName: settings.deviceName,
      platform: platformLabel,
      createIfMissing: false,
    );
    await settings.setOnboardingDone(true);
    _attach(opened);
    state.value = AppState(engine: opened, loading: false);
    notifyListeners();
  }

  /// Normalise an advertised address into `host:port`, leaving an address that
  /// already carries its own port alone (Tailscale names and manual peers do).
  static String _endpoint(String address, int fallbackPort) {
    final String trimmed = address.trim();
    if (trimmed.isEmpty) {
      return '';
    }
    final int colon = trimmed.lastIndexOf(':');
    final bool hasPort = colon > 0 && colon < trimmed.length - 1 && int.tryParse(trimmed.substring(colon + 1)) != null;
    return hasPort ? trimmed : '$trimmed:$fallbackPort';
  }

  String _newDeviceId() => uuidv7();

  Future<PairingPayload> currentPairingPayload() async {
    final VaultEngine? vault = engine;
    if (vault == null) {
      throw StateError('no vault');
    }
    final String? tailscale = await tailscaleHostname();
    return PairingPayload.build(
      identity: vault.identity,
      port: vault.sync?.port ?? settings.listenPort,
      extraAddresses: <String>[
        if (tailscale != null) '$tailscale:${vault.sync?.port ?? settings.listenPort}',
        ...settings.manualPeers,
      ],
      // The route that keeps working after both devices leave this network.
      relay: settings.relayAddress,
      relayTls: settings.relayTls,
    );
  }

  void _attach(VaultEngine opened) {
    _thumbs = ThumbCache(opened.blobs);
    _engineChangesSub?.cancel();
    _engineChangesSub = opened.changes.listen((_) {
      if (!_disposed) {
        notifyListeners();
      }
    });
    final String? remembered = settings.lastCollectionId;
    if (remembered != null && opened.collection(remembered) != null) {
      _selectedCollectionId = remembered;
    } else {
      _selectedCollectionId = opened.defaultCollection?.id;
    }
    opened.syncStatus.addListener(_onSyncStatus);
    unawaited(_startSync());
  }

  Future<void> _startSync() async {
    final VaultEngine? vault = engine;
    if (vault == null) {
      return;
    }
    if (!settings.syncEnabled) {
      return;
    }
    try {
      await vault.startSync(
        lanDiscovery: settings.lanDiscovery,
        listenPort: settings.listenPort,
        manualPeers: settings.manualPeers,
        enabled: true,
        relayEndpoint: settings.relayEndpoint,
        relayPort: settings.relayPort,
        relayTls: settings.relayTls,
      );
      if (Platform.isAndroid) {
        await Native.acquireMulticastLock();
        if (settings.backgroundSync) {
          await _setBackgroundSync(true);
        }
      }
    } catch (_) {}
  }

  Future<void> _setBackgroundSync(bool enabled) async {
    if (!Platform.isAndroid || _backgroundSyncOn == enabled) {
      return;
    }
    _backgroundSyncOn = enabled;
    if (enabled) {
      await Native.startBackgroundSync(
        title: 'Trove is ready',
        body: 'Your notes sync directly with your own devices.',
      );
    } else {
      await Native.stopBackgroundSync();
    }
  }

  void _onSyncStatus() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  void _onSettingsChanged() {
    unawaited(_applySyncSettings());
  }

  Future<void> _applySyncSettings() async {
    final VaultEngine? vault = engine;
    if (vault == null) {
      return;
    }
    final dynamic manager = vault.sync;
    if (manager == null) {
      if (settings.syncEnabled) {
        await _startSync();
      }
      return;
    }
    if (!settings.syncEnabled) {
      await vault.stopSync();
      return;
    }
    await manager.applyConfig(manager.config
      ..enabled = settings.syncEnabled
      ..lanDiscovery = settings.lanDiscovery
      ..manualPeers = settings.manualPeers
      ..listenPort = settings.listenPort
      ..relayEndpoint = settings.relayEndpoint
      ..relayPort = settings.relayPort
      ..relayTls = settings.relayTls);
    if (Platform.isAndroid) {
      await _setBackgroundSync(settings.backgroundSync);
    }
    notifyListeners();
  }

  void _wireAndroid() {
    if (!Platform.isAndroid) {
      return;
    }
    _shareSub?.cancel();
    _shareSub = Native.sharedContent.listen((SharedPayload payload) {
      if (!_shares.isClosed) {
        _shares.add(payload);
      }
    });
    unawaited(Native.takePendingShare().then((SharedPayload? payload) {
      if (payload != null && !_shares.isClosed) {
        _shares.add(payload);
      }
    }));
  }

  void selectCollection(String id) {
    _selectedCollectionId = id;
    unawaited(settings.setLastCollectionId(id));
    notifyListeners();
  }

  Future<void> shutdown() async {
    if (Platform.isAndroid) {
      await Native.releaseMulticastLock();
      await Native.stopBackgroundSync();
      _backgroundSyncOn = false;
    }
    await engine?.close();
  }

  VaultEngine get requireEngine {
    final VaultEngine? vault = engine;
    if (vault == null) {
      throw StateError('Vault not open yet');
    }
    return vault;
  }

  @override
  void dispose() {
    _disposed = true;
    settings.revision.removeListener(_onSettingsChanged);
    _settingsSub?.cancel();
    _shareSub?.cancel();
    _engineChangesSub?.cancel();
    state.dispose();
    _shares.close();
    super.dispose();
  }
}

/// Secret store backed by the platform (Android Keystore / Windows DPAPI).
class _PlatformSecretStore implements SecretStore {
  @override
  String get description => Platform.isAndroid ? 'Android Keystore' : 'Windows DPAPI';

  @override
  Future<String?> read(String key) => Native.secretRead(key);

  @override
  Future<void> write(String key, String value) => Native.secretWrite(key, value);

  @override
  Future<void> delete(String key) => Native.secretDelete(key);
}