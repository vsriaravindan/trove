import 'dart:convert';
import 'dart:io';

import 'notifier.dart';

/// Per-device, unsynced preferences. Kept in a plain JSON file: nothing secret
/// lives here (the vault key is in the OS keychain / keystore).
class AppSettings {
  AppSettings._(this._file, this._data);

  final File _file;
  final Map<String, dynamic> _data;

  /// Bumped on every save so widgets can rebuild.
  final TroveNotifier<int> revision = TroveNotifier<int>(0);

  static Future<AppSettings> load(File file) async {
    Map<String, dynamic> data = <String, dynamic>{};
    try {
      if (await file.exists()) {
        final Object? decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          data = Map<String, dynamic>.from(decoded);
        }
      }
    } catch (_) {
      data = <String, dynamic>{};
    }
    return AppSettings._(file, data);
  }

  Map<String, dynamic> get raw => Map<String, dynamic>.unmodifiable(_data);

  T? _get<T>(String key) {
    final Object? value = _data[key];
    if (value is T) {
      return value;
    }
    if (T == double && value is num) {
      return value.toDouble() as T;
    }
    if (T == int && value is num) {
      return value.toInt() as T;
    }
    return null;
  }

  Future<void> _set(String key, Object? value) async {
    if (value == null) {
      _data.remove(key);
    } else {
      _data[key] = value;
    }
    await save();
  }

  Future<void> save() async {
    try {
      await _file.parent.create(recursive: true);
      await _file.writeAsString(const JsonEncoder.withIndent('  ').convert(_data), flush: true);
    } catch (_) {}
    revision.value = revision.value + 1;
  }

  // --- identity / vault -------------------------------------------------------

  String? get vaultPath => _get<String>('vaultPath');
  Future<void> setVaultPath(String? value) => _set('vaultPath', value);

  String get deviceName => _get<String>('deviceName') ?? 'Trove';
  Future<void> setDeviceName(String value) => _set('deviceName', value.trim().isEmpty ? 'Trove' : value.trim());

  bool get onboardingDone => _get<bool>('onboardingDone') ?? false;
  Future<void> setOnboardingDone(bool value) => _set('onboardingDone', value);

  // --- appearance -------------------------------------------------------------

  String get themeMode => _get<String>('themeMode') ?? 'system'; // system | dark | light
  Future<void> setThemeMode(String value) => _set('themeMode', value);

  bool get useOmarchyTheme => _get<bool>('useOmarchyTheme') ?? true;
  Future<void> setUseOmarchyTheme(bool value) => _set('useOmarchyTheme', value);

  bool get compactMode => _get<bool>('compactMode') ?? false;
  Future<void> setCompactMode(bool value) => _set('compactMode', value);

  // --- sync -------------------------------------------------------------------

  bool get syncEnabled => _get<bool>('syncEnabled') ?? true;
  Future<void> setSyncEnabled(bool value) => _set('syncEnabled', value);

  bool get lanDiscovery => _get<bool>('lanDiscovery') ?? true;
  Future<void> setLanDiscovery(bool value) => _set('lanDiscovery', value);

  bool get backgroundSync => _get<bool>('backgroundSync') ?? true;
  Future<void> setBackgroundSync(bool value) => _set('backgroundSync', value);

  int get listenPort => _get<int>('listenPort') ?? 45872;
  Future<void> setListenPort(int value) => _set('listenPort', value);

  List<String> get manualPeers => (_get<List<dynamic>>('manualPeers') ?? const <dynamic>[]).map((Object? e) => '$e').toList();
  Future<void> setManualPeers(List<String> value) => _set('manualPeers', value);

  /// Relay host. Empty means no relay: sync stays LAN/Tailscale only.
  String get relayEndpoint => (_get<String>('relayEndpoint') ?? '').trim();
  int get relayPort => _get<int>('relayPort') ?? 45872;
  bool get relayTls => _get<bool>('relayTls') ?? false;

  /// `host:port` for the relay, or null when relay use is off.
  String? get relayAddress {
    final String host = relayEndpoint;
    if (host.isEmpty) {
      return null;
    }
    return host.contains(':') ? host : '$host:$relayPort';
  }

  /// Accept what a user actually types: `relay.example.com`,
  /// `relay.example.com:45872`, or a pasted `https://relay.example.com/`.
  /// An empty string turns the relay off.
  Future<void> setRelayAddress(String raw) async {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) {
      _data.remove('relayEndpoint');
      _data.remove('relayPort');
      await save();
      return;
    }
    String value = trimmed.replaceFirst(RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://'), '');
    value = value.split('/').first.trim();
    int port = relayPort;
    final int colon = value.lastIndexOf(':');
    if (colon > 0 && colon < value.length - 1) {
      final int? parsed = int.tryParse(value.substring(colon + 1));
      if (parsed != null && parsed > 0 && parsed < 65536) {
        port = parsed;
        value = value.substring(0, colon);
      }
    }
    if (value.isEmpty) {
      return;
    }
    _data['relayEndpoint'] = value;
    _data['relayPort'] = port;
    await save();
  }

  Future<void> setRelayTls(bool value) => _set('relayTls', value);

  // --- capture / desktop ------------------------------------------------------

  String? get lastCollectionId => _get<String>('lastCollectionId');
  Future<void> setLastCollectionId(String? value) => _set('lastCollectionId', value);

  bool get closeToBackground => _get<bool>('closeToBackground') ?? true;
  Future<void> setCloseToBackground(bool value) => _set('closeToBackground', value);

  bool get quickCaptureOnTop => _get<bool>('quickCaptureOnTop') ?? true;
  Future<void> setQuickCaptureOnTop(bool value) => _set('quickCaptureOnTop', value);

  bool get fetchLinkPreviews => _get<bool>('fetchLinkPreviews') ?? true;
  Future<void> setFetchLinkPreviews(bool value) => _set('fetchLinkPreviews', value);

  bool get notificationsEnabled => _get<bool>('notificationsEnabled') ?? true;
  Future<void> setNotificationsEnabled(bool value) => _set('notificationsEnabled', value);

  // --- security ---------------------------------------------------------------

  bool get lockEnabled => _get<bool>('lockEnabled') ?? false;
  Future<void> setLockEnabled(bool value) => _set('lockEnabled', value);

  String? get lockHash => _get<String>('lockHash');
  Future<void> setLockHash(String? value) => _set('lockHash', value);

  bool get hideContentInNotifications => _get<bool>('hideContentInNotifications') ?? false;
  Future<void> setHideContentInNotifications(bool value) => _set('hideContentInNotifications', value);

  // --- misc -------------------------------------------------------------------

  int? get lastBackupAt => _get<int>('lastBackupAt');
  Future<void> setLastBackupAt(int value) => _set('lastBackupAt', value);

  bool get forwardReady => _get<bool>('forwardReady') ?? false;

  Map<String, dynamic> toJson() => _data;
}
