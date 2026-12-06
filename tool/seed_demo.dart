// Developer helper: fills a throwaway vault with realistic content so the UI
// can be reviewed quickly. Not shipped; delete before release if you like.
import 'dart:io';

import 'package:trove/src/core/app_settings.dart';
import 'package:trove/src/core/engine.dart';
import 'package:trove/src/core/models.dart';
import 'package:trove/src/core/paths.dart';
import 'package:trove/src/core/secrets.dart';

Future<void> main() async {
  final TrovePaths paths = await TrovePaths.resolve();
  final AppSettings settings = await AppSettings.load(paths.settingsFile);
  final SecretStore secrets = await resolveSecretStore(fallbackDir: paths.secretDir);
  final VaultEngine engine = await VaultEngine.open(
    root: paths.vaultRoot,
    secrets: secrets,
    deviceName: settings.deviceName,
    platform: Platform.operatingSystem,
    createIfMissing: false,
  );
  final String id = engine.defaultCollection!.id;

  await engine.addText(
    collectionId: id,
    text: 'Welcome to Trove. This is your private space — no account, no server, no feed. Just your notes, and they open instantly.',
  );
  await engine.addText(
    collectionId: id,
    text: 'Everything here syncs directly to my other devices over Wi-Fi or Tailscale. Nothing passes through anyone else\'s computer.',
  );

  final File image = File('/home/sri/Documents/deepseek-harness/default-workspace/monkey_bitcoin.png');
  if (await image.exists()) {
    await engine.addFiles(
      collectionId: id,
      files: <File>[image],
      caption: 'Pasted from my phone this morning',
    );
  }

  await engine.addText(collectionId: id, text: 'https://flutter.dev');
  await engine.addText(
    collectionId: id,
    text: 'Idea: use the “When I go to Goa” collection for bookings, scooter rental and the good fish thali place.',
    tags: <String>['travel', 'ideas'],
  );

  final File file = File('/home/sri/Documents/deepseek-harness/default-workspace/trove/pubspec.yaml');
  if (await file.exists()) {
    await engine.addFiles(collectionId: id, files: <File>[file]);
  }

  final Collection travel = await engine.createCollection(name: 'When I go to Goa', emoji: '🌊');
  await engine.addText(collectionId: travel.id, text: 'Scooter: 500/day near Calangute. Fish thali at Anand — ₹180.');
  final Collection links = await engine.createCollection(name: 'Links to read', emoji: '🔗');
  await engine.addText(collectionId: links.id, text: 'https://news.ycombinator.com');
  await engine.createCollection(name: 'Receipts', emoji: '🧾');

  stdout.writeln('seeded ${engine.itemCount} items across ${engine.collections().length} collections');
  await engine.close();
}
