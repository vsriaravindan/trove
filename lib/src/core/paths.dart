import 'dart:io';

import 'package:path/path.dart' as p;

/// Where Trove keeps its files.
///
/// The GUI and the `trove` CLI must agree on this, otherwise instant-capture
/// from a Hyprland keybinding would write into a different vault than the one
/// the window shows. So the resolution lives here, in Flutter-free code, and the
/// GUI passes in the app-private directory only on Android (where the OS hands
/// out a sandbox path and there is no CLI).
class TrovePaths {
  const TrovePaths({required this.vaultRoot, required this.support});

  /// Directory that holds `vault.db`, `blobs/` and `cache/`.
  final Directory vaultRoot;

  /// Directory for settings and logs.
  final Directory support;

  File get databaseFile => File(p.join(vaultRoot.path, 'vault.db'));
  File get settingsFile => File(p.join(support.path, 'settings.json'));
  File get logFile => File(p.join(support.path, 'trove.log'));
  Directory get secretDir => Directory(p.join(support.path, 'secrets'));

  static const String envOverride = 'TROVE_HOME';

  /// Resolve paths.
  ///
  /// * `TROVE_HOME` wins everywhere (tests, portable installs, CLI overrides).
  /// * Linux follows the XDG base directory spec.
  /// * Windows uses `%LOCALAPPDATA%\Trove`.
  /// * Android passes [androidDataDir] from path_provider.
  static Future<TrovePaths> resolve({String? androidDataDir}) async {
    final String? override = Platform.environment[envOverride];
    if (override != null && override.trim().isNotEmpty) {
      final Directory base = Directory(override.trim());
      return TrovePaths(vaultRoot: Directory(p.join(base.path, 'vault')), support: base);
    }
    if (Platform.isAndroid) {
      final Directory base = Directory(androidDataDir ?? '/data/data/app.trove/files');
      return TrovePaths(vaultRoot: Directory(p.join(base.path, 'vault')), support: base);
    }
    if (Platform.isWindows) {
      final String? localAppData = Platform.environment['LOCALAPPDATA'];
      final String? appData = Platform.environment['APPDATA'];
      final Directory base = Directory(p.join(localAppData ?? appData ?? Directory.current.path, 'Trove'));
      return TrovePaths(vaultRoot: Directory(p.join(base.path, 'vault')), support: base);
    }
    // Linux and other unix: XDG.
    final String? xdgData = Platform.environment['XDG_DATA_HOME'];
    final Directory base = Directory(p.join((xdgData == null || xdgData.isEmpty) ? p.join(_home(), '.local', 'share') : xdgData, 'trove'));
    return TrovePaths(vaultRoot: Directory(p.join(base.path, 'vault')), support: base);
  }

  static String _home() {
    return Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? Directory.current.path;
  }

  Future<void> ensure() async {
    await vaultRoot.create(recursive: true);
    await support.create(recursive: true);
  }
}
