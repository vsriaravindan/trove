import 'dart:convert';
import 'dart:io';

import 'package:trove/src/core/app_settings.dart';
import 'package:trove/src/core/engine.dart';
import 'package:trove/src/core/models.dart';
import 'package:trove/src/core/paths.dart';
import 'package:trove/src/core/secrets.dart';
import 'package:trove/src/platform/desktop_ipc.dart';

/// `trove` — the command line half of the app.
///
/// Exists so capturing a thought never requires opening a window: bind
/// `trove add` (or `trove capture`) to a desktop keybinding and the text goes
/// straight into the vault. The GUI notices within a second because it watches
/// the database file.
///
///     trove add "remember to call the dentist"
///     echo "piped text" | trove add
///     trove add --file photo.jpg report.pdf
///     trove capture            # open the quick-capture strip
///     trove show               # focus the main window
///     trove list               # recent items
///     trove search rent        # full text search
///     trove device             # this device + paired peers
///     trove sync               # ask a running instance to sync now
Future<int> main(List<String> args) async {
  if (args.isEmpty || args.contains('-h') || args.contains('--help')) {
    _usage();
    return 0;
  }

  final String command = args.first;
  final List<String> rest = args.sublist(1);

  switch (command) {
    case 'init':
      return _init(rest);
    case 'add':
      return _add(rest);
    case 'capture':
      return _forward('capture');
    case 'show':
    case 'open':
      return _forward('show');
    case 'sync':
      return _forward('sync');
    case 'list':
      return _list(rest);
    case 'search':
      return _search(rest);
    case 'device':
      return _device();
    default:
      stderr.writeln('Unknown command: $command');
      _usage();
      return 64;
  }
}

void _usage() {
  stdout.writeln('''
Trove — private notes, photos and files, synced between your own devices.

  trove init [--name <name>] Create the vault from the terminal (usually done in the app)
  trove add [text...]        Add text (reads stdin when no text is given)
  trove add --file <path>…   Add one or more files
  trove add --to <name>      Target a collection by name (default: last used)
  trove capture              Open the quick-capture strip in the running window
  trove show                 Focus the running window (or start it)
  trove sync                 Ask the running instance to sync immediately
  trove list [n]             Show the most recent items
  trove search <query>       Full-text search
  trove device               Show this device and paired peers
  trove --help               This text
''');
}

Future<TrovePaths> _paths() async {
  final TrovePaths paths = await TrovePaths.resolve();
  await paths.ensure();
  return paths;
}

Future<SecretStore> _secrets(TrovePaths paths) =>
    resolveSecretStore(fallbackDir: paths.secretDir, storageKey: identityStorageKey(paths.vaultRoot.path));

Future<VaultEngine?> _openEngine({required bool quiet}) async {
  final TrovePaths paths = await _paths();
  final AppSettings settings = await AppSettings.load(paths.settingsFile);
  final SecretStore secrets = await _secrets(paths);
  final String? identity = await secrets.read(identityStorageKey(paths.vaultRoot.path));
  if (identity == null) {
    if (!quiet) {
      stderr.writeln('No vault on this device yet. Open Trove and create one first.');
    }
    return null;
  }
  return VaultEngine.open(
    root: paths.vaultRoot,
    secrets: secrets,
    deviceName: settings.deviceName,
    platform: Platform.operatingSystem,
    createIfMissing: false,
  );
}

/// Create the vault without opening the GUI. Handy on a headless box, and it is
/// how the CLI and the app agree on where the vault lives.
Future<int> _init(List<String> args) async {
  String name = Platform.localHostname;
  for (int i = 0; i < args.length; i++) {
    if ((args[i] == '--name' || args[i] == '-n') && i + 1 < args.length) {
      name = args[i + 1];
    }
  }
  final TrovePaths paths = await _paths();
  final AppSettings settings = await AppSettings.load(paths.settingsFile);
  final SecretStore secrets = await _secrets(paths);
  final String? existing = await secrets.read(identityStorageKey(paths.vaultRoot.path));
  if (existing != null) {
    stderr.writeln('A vault already exists on this device (${paths.vaultRoot.path}).');
    return 73;
  }
  if (name.trim().isNotEmpty) {
    await settings.setDeviceName(name.trim());
  }
  final VaultEngine engine = await VaultEngine.open(
    root: paths.vaultRoot,
    secrets: secrets,
    deviceName: settings.deviceName,
    platform: Platform.operatingSystem,
    createIfMissing: true,
  );
  final Collection? collection = engine.defaultCollection;
  stdout.writeln('Vault created at ${paths.vaultRoot.path}');
  stdout.writeln('device: ${engine.deviceName} (${engine.deviceId})');
  stdout.writeln('collection: ${collection?.name ?? '-'}');
  stdout.writeln('key storage: ${engine.secrets.description}');
  await engine.close();
  return 0;
}

Future<int> _add(List<String> args) async {
  final List<String> files = <String>[];
  final List<String> words = <String>[];
  String? collectionName;
  for (int i = 0; i < args.length; i++) {
    final String arg = args[i];
    if (arg == '--file' || arg == '-f') {
      i++;
      if (i < args.length) {
        files.add(args[i]);
      }
    } else if (arg == '--to' || arg == '-t') {
      i++;
      if (i < args.length) {
        collectionName = args[i];
      }
    } else {
      words.add(arg);
    }
  }

  String text = words.join(' ').trim();
  if (text.isEmpty && files.isEmpty) {
    if (stdin.hasTerminal) {
      stderr.writeln('Nothing to add. Pass text, --file, or pipe something in.');
      return 64;
    }
    text = await stdin.transform(utf8.decoder).join();
    text = text.trim();
  }
  if (text.isEmpty && files.isEmpty) {
    stderr.writeln('Nothing to add.');
    return 64;
  }

  final VaultEngine? engine = await _openEngine(quiet: false);
  if (engine == null) {
    return 75;
  }
  try {
    final List<Collection> collections = engine.collections();
    Collection? target;
    if (collectionName != null) {
      for (final Collection c in collections) {
        if (c.name.toLowerCase() == collectionName.toLowerCase()) {
          target = c;
          break;
        }
      }
      if (target == null) {
        target = await engine.createCollection(name: collectionName, emoji: '📥');
      }
    } else {
      final TrovePaths paths = await _paths();
      final AppSettings settings = await AppSettings.load(paths.settingsFile);
      final String? lastId = settings.lastCollectionId;
      for (final Collection c in collections) {
        if (c.id == lastId) {
          target = c;
          break;
        }
      }
      target ??= engine.defaultCollection ?? (collections.isEmpty ? null : collections.first);
    }
    if (target == null) {
      stderr.writeln('This vault has no collection to write into.');
      return 75;
    }

    if (files.isNotEmpty) {
      final List<File> existing = <File>[];
      for (final String path in files) {
        final File file = File(path);
        if (!await file.exists()) {
          stderr.writeln('No such file: $path');
          return 66;
        }
        existing.add(file);
      }
      final TroveItem item = await engine.addFiles(
        collectionId: target.id,
        files: existing,
        caption: text.isEmpty ? null : text,
      );
      stdout.writeln('Added ${item.attachments.length} file(s) to ${target.name}');
    } else {
      final TroveItem item = await engine.addText(collectionId: target.id, text: text);
      stdout.writeln('Saved to ${target.name} (${item.kind.name})');
    }
    return 0;
  } finally {
    await engine.close();
  }
}

Future<int> _forward(String command) async {
  final bool sent = await DesktopIpc.sendToPrimary(command);
  if (sent) {
    return 0;
  }
  // Nothing running: start the GUI, which will pick up the intent itself.
  final TrovePaths paths = await _paths();
  final List<String> candidates = <String>[
    Platform.environment['TROVE_BIN'] ?? '',
    '${Platform.environment['HOME'] ?? ''}/.local/bin/trove-gui',
    '/usr/bin/trove',
  ];
  for (final String candidate in candidates) {
    if (candidate.isEmpty) {
      continue;
    }
    final File binary = File(candidate);
    if (await binary.exists()) {
      final Process process = await Process.start(
        candidate,
        <String>[if (command == 'capture') '--capture'],
        environment: <String, String>{'TROVE_HOME': paths.support.path},
        mode: ProcessStartMode.detached,
      );
      stdout.writeln('Started Trove (pid ${process.pid})');
      return 0;
    }
  }
  stderr.writeln('Trove is not running and the GUI binary was not found.');
  return 69;
}

Future<int> _list(List<String> args) async {
  final int limit = int.tryParse(args.isEmpty ? '' : args.first) ?? 12;
  final VaultEngine? engine = await _openEngine(quiet: false);
  if (engine == null) {
    return 75;
  }
  try {
    final Map<String, TroveItem> last = engine.lastItemPerCollection();
    for (final Collection collection in engine.collections()) {
      final TroveItem? item = last[collection.id];
      stdout.writeln('${collection.emoji ?? '📁'} ${collection.name}');
      stdout.writeln('   ${item?.previewText ?? 'empty'}');
    }
    stdout.writeln('');
    final List<TroveItem> recent = engine.recentItems(limit: limit);
    if (recent.isEmpty) {
      stdout.writeln('No messages yet.');
    }
    for (final TroveItem item in recent.take(limit)) {
      stdout.writeln('• ${item.previewText}');
    }
    return 0;
  } finally {
    await engine.close();
  }
}

Future<int> _search(List<String> args) async {
  final String query = args.join(' ').trim();
  if (query.isEmpty) {
    stderr.writeln('Usage: trove search <query>');
    return 64;
  }
  final VaultEngine? engine = await _openEngine(quiet: false);
  if (engine == null) {
    return 75;
  }
  try {
    final List<TroveItem> results = engine.search(query, limit: 40);
    if (results.isEmpty) {
      stdout.writeln('No matches.');
      return 1;
    }
    for (final TroveItem item in results) {
      final Collection? collection = engine.collection(item.collectionId);
      stdout.writeln('[${collection?.name ?? '?'}] ${item.previewText}');
    }
    return 0;
  } finally {
    await engine.close();
  }
}

Future<int> _device() async {
  final VaultEngine? engine = await _openEngine(quiet: false);
  if (engine == null) {
    return 75;
  }
  try {
    stdout.writeln('vault:  ${engine.vaultId}');
    stdout.writeln('device: ${engine.deviceName} (${engine.deviceId})');
    stdout.writeln('items:  ${engine.itemCount}');
    stdout.writeln('key:    ${engine.secrets.description}');
    final List<dynamic> peers = engine.peers();
    if (peers.isEmpty) {
      stdout.writeln('peers:  none yet');
    } else {
      for (final dynamic peer in peers) {
        stdout.writeln('peer:   ${peer.name} (${peer.platform}) last sync ${peer.lastSyncAt}');
      }
    }
    return 0;
  } finally {
    await engine.close();
  }
}
