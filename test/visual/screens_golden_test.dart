import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:trove/src/app.dart';
import 'package:trove/src/app_controller.dart';
import 'package:trove/src/core/app_settings.dart';
import 'package:trove/src/core/models.dart';
import 'package:trove/src/core/paths.dart';
import 'package:trove/src/core/secrets.dart';
import 'package:trove/src/features/chat/chat_view.dart';
import 'package:trove/src/features/collections/collections_view.dart';
import 'package:trove/src/features/onboarding/onboarding_view.dart';
import 'package:trove/src/features/pairing/pairing_view.dart';
import 'package:trove/src/features/settings/settings_view.dart';
import 'package:trove/src/ui/theme.dart';

/// Golden screenshots of the real screens, rendered against a throwaway vault.
///
/// Two purposes: they are the visual QA loop (run with `--update-goldens` and
/// look at the PNGs), and they catch accidental layout regressions later.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late TroveController controller;

  setUpAll(() async {
    // The real font has to be loaded explicitly, otherwise tests render boxes.
    final FontLoader loader = FontLoader('Inter');
    loader.addFont(rootBundle.load('assets/fonts/Inter-Variable.ttf'));
    await loader.load();
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('trove-golden-');
    final TrovePaths paths = TrovePaths(
      vaultRoot: Directory('${tmp.path}/vault'),
      support: tmp,
    );
    await paths.ensure();
    final AppSettings settings = await AppSettings.load(paths.settingsFile);
    await settings.setSyncEnabled(false);
    await settings.setThemeMode('dark');
    controller = TroveController();
    await controller.boot(
      pathsOverride: paths,
      secretsOverride: MemorySecretStore(),
      settingsOverride: settings,
    );
  });

  tearDown(() async {
    try {
      await controller.shutdown();
    } catch (_) {}
    controller.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  /// Seed a vault that looks like a real person's: notes, a photo, a link, tags.
  Future<void> seed() async {
    await controller.createVault(deviceName: 'Sri’s laptop');
    final engine = controller.requireEngine;
    final String id = engine.defaultCollection!.id;
    await engine.addText(
      collectionId: id,
      text: 'Welcome to Trove. This is your private space — no account, no server, no feed.',
    );
    await engine.addText(
      collectionId: id,
      text: 'Everything here syncs straight to my other devices over Wi-Fi or Tailscale.',
    );
    final File photo = File('assets/icon/trove-512.png');
    if (await photo.exists()) {
      await engine.addFiles(collectionId: id, files: <File>[photo], caption: 'The icon, on my phone too');
    }
    await engine.addText(
      collectionId: id,
      text: 'Scooter: 500/day near Calangute. Fish thali at Anand — ₹180.',
      tags: <String>['travel', 'goa'],
    );
    await engine.createCollection(name: 'Links to read', emoji: '🔗');
    await engine.createCollection(name: 'When I go to Goa', emoji: '🌊');
    await engine.createCollection(name: 'Receipts', emoji: '🧾');
  }

  Widget host(Widget child, {Size size = const Size(1280, 820)}) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: TroveTheme.dark(),
      home: TroveScope(controller: controller, child: child),
    );
  }

  Future<void> setSurface(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('onboarding screen', (WidgetTester tester) async {
    await setSurface(tester, const Size(1280, 820));
    await tester.pumpWidget(host(OnboardingView(controller: controller)));
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/01_onboarding.png'));
  });

  testWidgets('collections list', (WidgetTester tester) async {
    await setSurface(tester, const Size(430, 860));
    await seed();
    await tester.pumpWidget(host(CollectionsView(
      controller: controller,
      onOpenCollection: (_) {},
    )));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/02_collections.png'));
  });

  testWidgets('chat thread', (WidgetTester tester) async {
    await setSurface(tester, const Size(430, 860));
    await seed();
    final String id = controller.requireEngine.defaultCollection!.id;
    await tester.pumpWidget(host(ChatView(controller: controller, collectionId: id)));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 400));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/03_chat.png'));
  });

  testWidgets('desktop two pane', (WidgetTester tester) async {
    await setSurface(tester, const Size(1440, 900));
    await seed();
    final String id = controller.requireEngine.defaultCollection!.id;
    controller.selectCollection(id);
    await tester.pumpWidget(host(Row(
      children: <Widget>[
        SizedBox(
          width: 330,
          child: CollectionsView(
            controller: controller,
            embedded: true,
            selectedId: id,
            onOpenCollection: (_) {},
          ),
        ),
        Expanded(child: ChatView(controller: controller, collectionId: id, embedded: true)),
      ],
    )));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 400));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/04_desktop.png'));
  });

  testWidgets('settings screen', (WidgetTester tester) async {
    await setSurface(tester, const Size(430, 900));
    await seed();
    await tester.pumpWidget(host(SettingsView(controller: controller)));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 300));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/05_settings.png'));
  });

  testWidgets('pairing screen with qr', (WidgetTester tester) async {
    await setSurface(tester, const Size(430, 900));
    await seed();
    await tester.pumpWidget(host(PairingView(controller: controller)));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 300));
    final Finder reveal = find.text('Reveal pairing code');
    if (reveal.evaluate().isNotEmpty) {
      await tester.tap(reveal);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 300));
    }
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/06_pairing.png'));
  });

  test('controller can seed and read back items', () async {
    await seed();
    final List<TroveItem> items = controller.requireEngine.itemsInCollection(
      controller.requireEngine.defaultCollection!.id,
      limit: 50,
    );
    expect(items, hasLength(4));
    final List<TroveItem> found = controller.requireEngine.search('Calangute');
    expect(found, hasLength(1));
    expect(jsonEncode(found.first.meta), contains('goa'));
  });
}
