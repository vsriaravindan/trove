import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../app_controller.dart';
import '../../core/db.dart';
import '../../core/media.dart';
import '../../core/models.dart';
import '../../platform/native.dart';
import '../../ui/widgets/common.dart';
import '../pairing/pairing_view.dart';

/// Everything that is not the conversation itself.
class SettingsView extends StatefulWidget {
  const SettingsView({super.key, required this.controller});

  final TroveController controller;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  Map<String, int> _storage = <String, int>{};
  int _vaultBytes = 0;
  bool _busy = false;

  TroveController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  Future<void> _loadStats() async {
    final engine = controller.engine;
    if (engine == null) {
      return;
    }
    final Map<String, int> storage = engine.storageStats();
    final int bytes = await engine.vaultSizeBytes();
    if (!mounted) {
      return;
    }
    setState(() {
      _storage = storage;
      _vaultBytes = bytes;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 40),
        children: <Widget>[
          // ---------------------------------------------------------------- device
          const SectionLabel('This device'),
          TroveCard(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.badge_outlined),
                  title: const Text('Device name'),
                  subtitle: Text(controller.settings.deviceName),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _renameDevice,
                ),
                ListTile(
                  leading: Icon(Icons.devices_other_rounded, color: scheme.onSurfaceVariant),
                  title: const Text('This device shares a vault with'),
                  subtitle: Text(_peerSummary()),
                ),
              ],
            ),
          ),

          // ------------------------------------------------------------------ sync
          const SectionLabel('Sync'),
          TroveCard(
            child: Column(
              children: <Widget>[
                SwitchListTile(
                  value: controller.settings.syncEnabled,
                  onChanged: (bool value) async {
                    await controller.settings.setSyncEnabled(value);
                    setState(() {});
                  },
                  title: const Text('Sync with my other devices'),
                  subtitle: const Text('Direct device-to-device. Nothing goes through a server.'),
                  secondary: const Icon(Icons.sync_rounded),
                ),
                SwitchListTile(
                  value: controller.settings.lanDiscovery,
                  onChanged: (bool value) async {
                    await controller.settings.setLanDiscovery(value);
                    setState(() {});
                  },
                  title: const Text('Find devices on this Wi-Fi'),
                  subtitle: const Text('Encrypted UDP beacons on the local network.'),
                  secondary: const Icon(Icons.wifi_tethering_rounded),
                ),
                if (Platform.isAndroid)
                  SwitchListTile(
                    value: controller.settings.backgroundSync,
                    onChanged: (bool value) async {
                      await controller.settings.setBackgroundSync(value);
                      setState(() {});
                    },
                    title: const Text('Keep syncing in the background'),
                    subtitle: const Text('Shows a quiet notification while the app is closed.'),
                    secondary: const Icon(Icons.battery_saver_outlined),
                  ),
                ListTile(
                  leading: const Icon(Icons.dns_outlined),
                  title: const Text('Listening port'),
                  subtitle: Text('${controller.engine?.sync?.port ?? controller.settings.listenPort} · TCP on this device'),
                  trailing: const Icon(Icons.info_outline_rounded, size: 18),
                ),
                ListTile(
                  leading: const Icon(Icons.cloud_outlined),
                  title: const Text('Relay address'),
                  subtitle: Text(
                    controller.settings.relayAddress == null
                        ? 'Off · add a relay to sync across different networks'
                        : '${controller.settings.relayAddress} · forwards sealed bytes only',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _editRelayAddress,
                ),
                if (controller.settings.relayAddress != null)
                  SwitchListTile(
                    value: controller.settings.relayTls,
                    onChanged: (bool value) async {
                      await controller.settings.setRelayTls(value);
                      setState(() {});
                    },
                    title: const Text('Use TLS for relay'),
                    subtitle: const Text('Needed behind an HTTPS reverse proxy. Contents are sealed either way.'),
                    secondary: const Icon(Icons.lock_outline_rounded),
                  ),
              ],
            ),
          ),

          // ----------------------------------------------------------------- peers
          SectionLabel('Paired devices', trailing: TextButton.icon(
            onPressed: () => openPairing(context, controller),
            icon: const Icon(Icons.add_link_rounded, size: 16),
            label: const Text('Pair'),
          )),
          _peersList(scheme, text),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
            child: Text(
              'Can’t see a device? Both devices must run Trove at the same time, be on the same Wi-Fi, or be on the same Tailscale network. Add a Tailscale name or IP below if they are apart.',
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
            ),
          ),
          const SizedBox(height: 10),
          TroveCard(
            child: ListTile(
              leading: const Icon(Icons.add_rounded),
              title: const Text('Add device address'),
              subtitle: Text(controller.settings.manualPeers.isEmpty
                  ? 'e.g. phone.tailnet-abc.ts.net:45872'
                  : controller.settings.manualPeers.join(', ')),
              onTap: _addManualPeer,
            ),
          ),

          // ------------------------------------------------------------- appearance
          const SectionLabel('Appearance'),
          TroveCard(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.brightness_6_outlined),
                  title: const Text('Theme'),
                  trailing: SegmentedButton<String>(
                    showSelectedIcon: false,
                    segments: const <ButtonSegment<String>>[
                      ButtonSegment<String>(value: 'system', label: Text('Auto')),
                      ButtonSegment<String>(value: 'light', label: Text('Light')),
                      ButtonSegment<String>(value: 'dark', label: Text('Dark')),
                    ],
                    selected: <String>{controller.settings.themeMode},
                    onSelectionChanged: (Set<String> value) async {
                      await controller.settings.setThemeMode(value.first);
                      setState(() {});
                    },
                  ),
                ),
              ],
            ),
          ),

          // ---------------------------------------------------------------- storage
          const SectionLabel('Storage'),
          TroveCard(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.sd_storage_outlined),
                  title: const Text('Vault size'),
                  subtitle: Text(_storageSummary()),
                ),
                ListTile(
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('Remove unreferenced files'),
                  subtitle: const Text('Deletes attachment bytes nothing points to any more.'),
                  onTap: _busy ? null : _cleanOrphans,
                  trailing: _busy ? const _TileSpinner() : null,
                ),
                ListTile(
                  leading: const Icon(Icons.backup_outlined),
                  title: const Text('Export a backup'),
                  subtitle: Text(_lastBackupLabel()),
                  onTap: _busy ? null : _exportBackup,
                  trailing: _busy ? const _TileSpinner() : null,
                ),
              ],
            ),
          ),

          // --------------------------------------------------------------- security
          const SectionLabel('Privacy'),
          TroveCard(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.fingerprint_rounded),
                  title: const Text('Vault fingerprint'),
                  subtitle: SelectableText(
                    controller.engine?.crypto.displayFingerprint ?? '—',
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12, letterSpacing: 1),
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    onPressed: () async {
                      await Native.copyToClipboard(controller.engine?.crypto.displayFingerprint ?? '');
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Fingerprint copied')));
                      }
                    },
                  ),
                ),
                const ListTile(
                  leading: Icon(Icons.enhanced_encryption_outlined),
                  title: Text('How this vault is protected'),
                  subtitle: Text(
                    'Messages live in a local database (protect the disk with full-disk encryption). '
                    'Files are sealed with a key derived from your vault key. Transfers are end-to-end encrypted '
                    'between devices — no server exists to read them.',
                  ),
                ),
              ],
            ),
          ),

          // ------------------------------------------------------------------ about
          const SectionLabel('About'),
          TroveCard(
            child: Column(
              children: <Widget>[
                const ListTile(
                  leading: TroveMark(size: 26),
                  title: Text('Trove'),
                  subtitle: Text('Version 1.0.0 · local-first, serverless'),
                ),
                ListTile(
                  leading: const Icon(Icons.info_outline_rounded),
                  title: const Text('Where data is stored'),
                  subtitle: Text(controller.paths.vaultRoot.path, style: const TextStyle(fontSize: 11.5)),
                ),
                ListTile(
                  leading: const Icon(Icons.key_rounded),
                  title: const Text('Vault key storage'),
                  subtitle: Text(controller.secrets.description),
                ),
                const ListTile(
                  leading: Icon(Icons.person_outline_rounded),
                  title: Text('Built by'),
                  subtitle: Text('Sri Aravindan'),
                ),
                const ListTile(
                  leading: Icon(Icons.code_rounded),
                  title: Text('Source'),
                  subtitle: Text('github.com/vsriaravindan/trove', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _peerSummary() {
    final int count = controller.engine?.peers().length ?? 0;
    if (count == 0) {
      return 'Only this device so far';
    }
    return count == 1 ? '1 other device' : '$count other devices';
  }

  String _storageSummary() {
    final List<String> parts = <String>[];
    for (final MapEntry<String, int> entry in <String, int>{'photos': 0, 'videos': 0, 'audio': 0, 'files': 0}.entries) {
      final int bytes = _storage[entry.key] ?? 0;
      if (bytes > 0) {
        parts.add('${humanBytes(bytes)} ${entry.key}');
      }
    }
    final int messages = _storage['messages'] ?? 0;
    final String detail = parts.isEmpty ? 'no attachments yet' : parts.join(' · ');
    return '${humanBytes(_vaultBytes)} total · $messages messages · $detail';
  }

  String _lastBackupLabel() {
    final int? last = controller.settings.lastBackupAt;
    if (last == null) {
      return 'Plain database + encrypted files in one zip';
    }
    return 'Last export ${friendlyTime(DateTime.fromMillisecondsSinceEpoch(last))}';
  }

  Widget _peersList(ColorScheme scheme, TextTheme text) {
    final List<PeerStatus> peers = controller.engine?.syncStatus.value.peers ?? const <PeerStatus>[];
    if (peers.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.6)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('No other devices yet', style: text.titleSmall),
              const SizedBox(height: 4),
              Text(
                'Pair your phone or another computer to get your notes everywhere. It takes one QR scan.',
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  FilledButton.icon(
                    onPressed: () => openPairing(context, controller),
                    icon: const Icon(Icons.qr_code_rounded, size: 18),
                    label: const Text('Pair a device'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: () async {
                      await controller.engine?.sync?.syncNow();
                      await _loadStats();
                    },
                    child: const Text('Look for devices'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    return TroveCard(
      child: Column(
        children: <Widget>[
          for (final PeerStatus peer in peers)
            ListTile(
              leading: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      peer.platform == 'android' ? Icons.smartphone_rounded : Icons.computer_rounded,
                      size: 19,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  Positioned(right: -2, bottom: -2, child: StatusDot(connected: peer.connected, size: 10)),
                ],
              ),
              title: Text(peer.name),
              subtitle: Text(_peerSubtitle(peer)),
              trailing: IconButton(
                tooltip: 'Forget this device',
                icon: const Icon(Icons.link_off_rounded, size: 18),
                onPressed: () => _forgetPeer(peer),
              ),
            ),
          ListTile(
            leading: const Icon(Icons.sync_rounded),
            title: const Text('Sync now'),
            onTap: () async {
              await controller.engine?.sync?.syncNow();
              await _loadStats();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Sync requested')));
              }
            },
          ),
        ],
      ),
    );
  }

  String _peerSubtitle(PeerStatus peer) {
    final List<String> parts = <String>[];
    parts.add(peer.connected ? 'Connected' : 'Offline');
    if (peer.address != null && peer.connected) {
      parts.add(peer.address!);
    }
    final DateTime? last = peer.lastSyncAt;
    if (last != null) {
      parts.add('last sync ${friendlyTime(last)}');
    }
    if (peer.itemsIn + peer.itemsOut > 0) {
      parts.add('${peer.itemsIn + peer.itemsOut} changes');
    }
    return parts.join(' · ');
  }

  Future<void> _forgetPeer(PeerStatus peer) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text('Forget ${peer.name}?'),
        content: const Text(
          'That device keeps its own copy of what it already has, but it will not receive anything new unless you pair it again. To revoke access completely, create a new vault.',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Forget')),
        ],
      ),
    );
    if (confirmed == true) {
      await controller.engine?.sync?.disconnect(peer.deviceId);
      controller.engine?.db.deletePeer(peer.deviceId);
      setState(() {});
    }
  }

  Future<void> _renameDevice() async {
    final TextEditingController field = TextEditingController(text: controller.settings.deviceName);
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Device name'),
        content: TextField(controller: field, autofocus: true),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(field.text), child: const Text('Save')),
        ],
      ),
    );
    field.dispose();
    if (name != null && name.trim().isNotEmpty) {
      await controller.settings.setDeviceName(name.trim());
      setState(() {});
    }
  }

  Future<void> _addManualPeer() async {
    final TextEditingController field = TextEditingController(text: controller.settings.manualPeers.join('\n'));
    final String? value = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Device addresses'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'One per line. A hostname or IP, optionally with a port (default 45872). Use this for Tailscale names.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: field,
              minLines: 3,
              maxLines: 6,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              decoration: const InputDecoration(hintText: 'phone.tailnet-abc.ts.net:45872'),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(field.text), child: const Text('Save')),
        ],
      ),
    );
    field.dispose();
    if (value != null) {
      final List<String> peers = value
          .split('\n')
          .map((String e) => e.trim())
          .where((String e) => e.isNotEmpty)
          .toList();
      await controller.settings.setManualPeers(peers);
      setState(() {});
    }
  }

  Future<void> _editRelayAddress() async {
    final TextEditingController field = TextEditingController(text: controller.settings.relayAddress ?? '');
    final String? value = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Relay address'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'A relay passes already-encrypted bytes between your devices when they are not on the same network. '
              'It cannot read anything. Leave empty to turn the relay off.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: field,
              autofocus: true,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              decoration: const InputDecoration(hintText: 'relay.example.com:45872'),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.of(context).pop(field.text), child: const Text('Save')),
        ],
      ),
    );
    field.dispose();
    if (value == null) {
      return;
    }
    await controller.settings.setRelayAddress(value);
    setState(() {});
  }

  Future<void> _cleanOrphans() async {
    final engine = controller.engine;
    if (engine == null) {
      return;
    }
    setState(() => _busy = true);
    final int removed = await engine.cleanOrphanBlobs();
    await _loadStats();
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(removed == 0 ? 'Nothing to clean up' : 'Removed $removed unused file${removed == 1 ? '' : 's'}')),
    );
  }

  Future<void> _exportBackup() async {
    final engine = controller.engine;
    if (engine == null) {
      return;
    }
    try {
      final DateTime now = DateTime.now();
      final String stamp = '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      final FileSaveLocation? location = await getSaveLocation(suggestedName: 'trove-backup-$stamp.zip');
      if (location == null) {
        return;
      }
      setState(() => _busy = true);
      final File target = File(location.path.endsWith('.zip') ? location.path : '${location.path}.zip');
      await engine.exportBackup(target);
      await controller.settings.setLastBackupAt(DateTime.now().millisecondsSinceEpoch);
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Backup written to ${p.basename(target.path)}')),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Export failed: $e')));
      }
    }
  }
}

/// Route helper used from the collections rail and menu.
Future<void> openSettings(BuildContext context, TroveController controller) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (BuildContext context) => SettingsView(controller: controller),
    ),
  );
}

/// Exposed for the database import path later; keeps the dependency explicit.
const int troveSchemaVersion = VaultDb.schemaVersion;

/// Shown while a long maintenance action runs, so the row cannot be tapped
/// twice and the user can see that something is happening.
class _TileSpinner extends StatelessWidget {
  const _TileSpinner();

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      width: 18,
      height: 18,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
  }
}
