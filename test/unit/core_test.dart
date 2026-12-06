import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:trove/src/core/crypto.dart';
import 'package:trove/src/core/hlc.dart';
import 'package:trove/src/core/ids.dart';
import 'package:trove/src/core/media.dart';

void main() {
  group('HLC', () {
    test('encodes to a lexicographically sortable string', () {
      final List<Hlc> values = <Hlc>[
        const Hlc(1750000000000, 0, 'aaaa1111'),
        const Hlc(1750000000000, 1, 'aaaa1111'),
        const Hlc(1750000000001, 0, 'aaaa1111'),
        const Hlc(1750000000001, 0, 'bbbb2222'),
      ];
      final List<String> encoded = values.map((Hlc h) => h.encode()).toList();
      final List<String> sorted = List<String>.of(encoded)..sort();
      expect(sorted, equals(encoded));
      for (final Hlc h in values) {
        expect(Hlc.decode(h.encode()).compareTo(h), isZero);
      }
    });

    test('local writes are strictly monotonic even when the clock stalls', () {
      final HlcClock clock = HlcClock('aaaa1111');
      Hlc previous = clock.now();
      for (int i = 0; i < 500; i++) {
        final Hlc next = clock.now();
        expect(next.compareTo(previous), greaterThan(0));
        previous = next;
      }
    });

    test('observing a remote timestamp pushes the next local write after it', () {
      final HlcClock clock = HlcClock('aaaa1111');
      final Hlc remote = Hlc(DateTime.now().millisecondsSinceEpoch + 60000, 0, 'cccc3333');
      clock.observe(remote);
      expect(clock.now().compareTo(remote), greaterThan(0));
    });

    test('a wildly future clock is clamped, not trusted forever', () {
      final HlcClock clock = HlcClock('aaaa1111');
      final int now = DateTime.now().millisecondsSinceEpoch;
      clock.observe(Hlc(now + 10 * 24 * 60 * 60 * 1000, 0, 'dddd4444'));
      expect(clock.last.wall, lessThanOrEqualTo(now + Hlc.maxDriftMs));
    });
  });

  group('ids', () {
    test('uuidv7 sorts with time', () {
      final String early = uuidv7(at: DateTime.fromMillisecondsSinceEpoch(1700000000000));
      final String late = uuidv7(at: DateTime.fromMillisecondsSinceEpoch(1800000000000));
      expect(early.compareTo(late), lessThan(0));
      expect(uuidv7Time(early)!.millisecondsSinceEpoch, 1700000000000);
    });

    test('uuidFromDigest is deterministic and shaped like a uuid', () {
      final List<int> digest = List<int>.generate(32, (int i) => i);
      final String a = uuidFromDigest(digest);
      final String b = uuidFromDigest(digest);
      expect(a, equals(b));
      expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$').hasMatch(a), isTrue);
    });
  });

  group('crypto', () {
    late VaultCrypto crypto;

    setUp(() {
      crypto = VaultCrypto(
        vaultId: Uint8List.fromList(randomBytes(16)),
        vaultKey: Uint8List.fromList(randomBytes(32)),
      );
    });

    test('AEAD round trip and tamper detection', () async {
      final Uint8List key = await hkdfDerive(ikm: randomBytes(32), salt: randomBytes(16), info: 'test');
      final Uint8List nonce = counterNonce(1);
      final Uint8List sealed = await aeadSeal(key: key, nonce: nonce, plain: utf8.encode('secret note'), aad: <int>[1, 2, 3]);
      final Uint8List opened = await aeadOpen(key: key, nonce: nonce, sealed: sealed, aad: <int>[1, 2, 3]);
      expect(utf8.decode(opened), 'secret note');

      // Flipping any byte must fail authentication.
      final Uint8List tampered = Uint8List.fromList(sealed);
      tampered[3] ^= 0xFF;
      await expectLater(
        aeadOpen(key: key, nonce: nonce, sealed: tampered, aad: <int>[1, 2, 3]),
        throwsA(anything),
      );
      // Wrong AAD must fail too.
      await expectLater(
        aeadOpen(key: key, nonce: nonce, sealed: sealed, aad: <int>[9, 9]),
        throwsA(anything),
      );
    });

    test('blob sealing round trips and is deterministic for the same content', () async {
      final Uint8List content = Uint8List.fromList(List<int>.generate(700000, (int i) => i % 251));
      final File source = File('${Directory.systemTemp.path}/trove-blob-${DateTime.now().microsecondsSinceEpoch}.bin');
      await source.writeAsBytes(content);
      try {
        final String fingerprint = await fingerprintFile(source);
        final BlobCipher cipher = await crypto.blobCipher(fingerprint);
        final File sealed = File('${source.path}.tblob');
        await sealFileToBlob(source: source, target: sealed, cipher: cipher);

        final BlobCipher again = await crypto.blobCipher(fingerprint);
        final Uint8List opened = await decryptBlobBytes(sealed, again);
        expect(opened, equals(content));

        // Same fingerprint again returns the same key material (convergent).
        expect(cipher.key, equals(again.key));
        await sealed.delete();
      } finally {
        await source.delete();
      }
    });

    test('fingerprints are stable and content dependent', () async {
      final File a = File('${Directory.systemTemp.path}/fp-a-${DateTime.now().microsecondsSinceEpoch}.bin');
      final File b = File('${Directory.systemTemp.path}/fp-b-${DateTime.now().microsecondsSinceEpoch}.bin');
      await a.writeAsBytes(List<int>.filled(1000, 7));
      await b.writeAsBytes(List<int>.filled(1000, 8));
      try {
        final String fa = await fingerprintFile(a);
        final String fa2 = await fingerprintFile(a);
        final String fb = await fingerprintFile(b);
        expect(fa, equals(fa2));
        expect(fa, isNot(equals(fb)));
      } finally {
        await a.delete();
        await b.delete();
      }
    });

    test('display fingerprint is stable and short', () {
      expect(crypto.displayFingerprint, crypto.displayFingerprint);
      expect(crypto.displayFingerprint.split(' '), hasLength(8));
    });
  });

  group('media helpers', () {
    test('detects links in text', () {
      expect(firstUrl('check https://example.com/x?y=1 now'), 'https://example.com/x?y=1');
      expect(firstUrl('(see https://example.com/a).'), 'https://example.com/a');
      expect(firstUrl('no link here'), isNull);
    });

    test('guesses mime types from name and magic bytes', () {
      expect(guessMimeType('photo.jpg', null), 'image/jpeg');
      expect(guessMimeType('clip.mp4', null), 'video/mp4');
      expect(guessMimeType('unknown', Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47])), 'image/png');
      expect(guessMimeType('unknown', null), 'application/octet-stream');
    });

    test('human sizes and friendly times', () {
      expect(humanBytes(512), '512 B');
      expect(humanBytes(1536), '1.5 KB');
      expect(humanDuration(const Duration(seconds: 3723)), '1:02:03');
      final DateTime now = DateTime(2026, 3, 12, 15, 30);
      expect(friendlyTime(DateTime(2026, 3, 12, 9, 5), now: now), '09:05');
      expect(friendlyTime(DateTime(2026, 3, 11, 9, 5), now: now), 'Yesterday');
    });

    test('snippet flattens whitespace and truncates', () {
      expect(snippet('  hello\n\n  world  '), 'hello world');
      expect(snippet('x' * 200).endsWith('…'), isTrue);
    });

    test('probes an image and produces a bounded thumbnail', () {
      // 1x1 PNG.
      final Uint8List png = Uint8List.fromList(<int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
      ]);
      final ImageProbe probe = probeImageSync(png);
      expect(probe.width, 1);
      expect(probe.height, 1);
      expect(probe.thumbJpeg, isNotNull);
    });

    test('random helper stays in range', () {
      final Random rng = Random(1);
      for (int i = 0; i < 100; i++) {
        final int v = randomInt(5);
        expect(v, inInclusiveRange(0, 4));
      }
      expect(rng, isNotNull);
    });
  });
}
