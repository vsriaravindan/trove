import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Thin bridge to the parts of the host OS that Dart cannot reach directly.
///
/// On Android it talks to a small Kotlin class (keystore wrapping, Wi-Fi
/// multicast lock, foreground sync service, share intents, file opening). On
/// Linux and Windows the same Dart API is implemented with processes, so the
/// rest of the app never branches on platform.
class Native {
  const Native._();

  static const MethodChannel _channel = MethodChannel('app.trove/native');
  static const EventChannel _shareChannel = EventChannel('app.trove/share');

  static bool get isAndroid => Platform.isAndroid;
  static bool get isDesktop => Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  /// Payload shared into the app from another app (Android only).
  static Stream<SharedPayload>? _shareStream;

  static Stream<SharedPayload> get sharedContent {
    if (!isAndroid) {
      return const Stream<SharedPayload>.empty();
    }
    return _shareStream ??= _shareChannel
        .receiveBroadcastStream()
        .map((Object? event) => SharedPayload.fromMap(event))
        .where((SharedPayload payload) => payload.isEmpty == false);
  }

  /// Content that arrived while the app was cold-starting (before the UI had a
  /// chance to subscribe to the stream).
  static Future<SharedPayload?> takePendingShare() async {
    if (!isAndroid) {
      return null;
    }
    try {
      final Object? result = await _channel.invokeMethod<Object?>('takePendingShare');
      if (result == null) {
        return null;
      }
      final SharedPayload payload = SharedPayload.fromMap(result);
      return payload.isEmpty ? null : payload;
    } catch (_) {
      return null;
    }
  }

  /// Ask for POST_NOTIFICATIONS (Android 13+) if not granted yet.
  static Future<bool> ensureNotificationPermission() async {
    if (!isAndroid) {
      return true;
    }
    try {
      return await _channel.invokeMethod<bool>('ensureNotificationPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// System notification. On desktop this uses notify-send when available and
  /// silently does nothing otherwise: the app is meant to be opened, not nagged.
  static Future<void> notify({required String title, required String body, int id = 1}) async {
    if (isAndroid) {
      try {
        await _channel.invokeMethod<void>('notify', <String, Object?>{'id': id, 'title': title, 'body': body});
      } catch (_) {}
      return;
    }
    if (Platform.isLinux) {
      try {
        await Process.run('notify-send', <String>['-a', 'Trove', title, body]);
      } catch (_) {}
    }
  }

  /// Android: keep the sync socket alive while the app is in the background.
  static Future<void> startBackgroundSync({required String title, required String body}) async {
    if (!isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('startForegroundSync', <String, Object?>{'title': title, 'body': body});
    } catch (_) {}
  }

  static Future<void> stopBackgroundSync() async {
    if (!isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('stopForegroundSync');
    } catch (_) {}
  }

  /// Wi-Fi multicast lock: broadcast/multicast UDP is dropped on Android without
  /// it, which would silently break LAN discovery.
  static Future<void> acquireMulticastLock() async {
    if (!isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('acquireMulticastLock');
    } catch (_) {}
  }

  static Future<void> releaseMulticastLock() async {
    if (!isAndroid) {
      return;
    }
    try {
      await _channel.invokeMethod<void>('releaseMulticastLock');
    } catch (_) {}
  }

  /// Open a file with whatever the OS considers the right app.
  static Future<bool> openExternal(File file) async {
    if (isAndroid) {
      try {
        return await _channel.invokeMethod<bool>('openFile', <String, Object?>{
              'path': file.path,
              'mime': _mimeForPath(file.path),
            }) ??
            false;
      } catch (_) {
        return false;
      }
    }
    try {
      if (Platform.isLinux) {
        final ProcessResult result = await Process.run('xdg-open', <String>[file.path]);
        return result.exitCode == 0;
      }
      if (Platform.isWindows) {
        await Process.run('cmd', <String>['/c', 'start', '', file.path]);
        return true;
      }
      if (Platform.isMacOS) {
        await Process.run('open', <String>[file.path]);
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Copy text to the system clipboard (used from dialogs/menus).
  static Future<void> copyToClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }

  static String _mimeForPath(String path) {
    final String lower = path.toLowerCase();
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.m4a')) return 'audio/mp4';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.txt')) return 'text/plain';
    return 'application/octet-stream';
  }

  // --- voice notes (Android) -------------------------------------------------

  /// Begin recording a voice note. The Kotlin side uses MediaRecorder at
  /// 44.1 kHz mono AAC — small files, good enough for speech, no plugin.
  static Future<void> startVoiceRecording() async {
    if (!isAndroid) {
      throw UnsupportedError('Voice notes are recorded on Android; drop an audio file anywhere else.');
    }
    await _channel.invokeMethod<void>('startVoiceRecording');
  }

  /// Stop recording. With [send] false the take is discarded.
  /// Returns `{path, durationMs}` when a file was kept.
  static Future<Map<String, dynamic>?> stopVoiceRecording({required bool send}) async {
    if (!isAndroid) {
      return null;
    }
    final Map<Object?, Object?>? raw = await _channel.invokeMethod<Map<Object?, Object?>>(
      'stopVoiceRecording',
      <String, Object?>{'send': send},
    );
    if (raw == null) {
      return null;
    }
    return raw.map((Object? k, Object? v) => MapEntry<String, dynamic>('$k', v));
  }

  // --- secret storage --------------------------------------------------------

  /// Ask the platform to store a secret (Android Keystore-backed
  /// SharedPreferences, or DPAPI on Windows). Returns false when the platform
  /// has no such facility and the caller should fall back to a file.
  static Future<bool> platformSecretsAvailable() async {
    if (!isAndroid && !Platform.isWindows) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('secretsAvailable') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<String?> secretRead(String key) async {
    try {
      return await _channel.invokeMethod<String>('secretRead', <String, Object?>{'key': key});
    } catch (_) {
      return null;
    }
  }

  static Future<void> secretWrite(String key, String value) async {
    try {
      await _channel.invokeMethod<void>('secretWrite', <String, Object?>{'key': key, 'value': value});
    } catch (_) {}
  }

  static Future<void> secretDelete(String key) async {
    try {
      await _channel.invokeMethod<void>('secretDelete', <String, Object?>{'key': key});
    } catch (_) {}
  }

  /// Bring this window to the front (desktop single-instance "open" behaviour).
  static Future<void> bringToFront() async {
    if (!isAndroid) {
      try {
        await _channel.invokeMethod<void>('bringToFront');
      } catch (_) {}
    }
  }
}

/// One shared item coming from Android's share sheet.
class SharedPayload {
  const SharedPayload({this.text, this.files = const <String>[], this.mime, this.intentId});

  final String? text;
  final List<String> files;
  final String? mime;
  final String? intentId;

  bool get isEmpty => (text == null || text!.trim().isEmpty) && files.isEmpty;

  static SharedPayload fromMap(Object? raw) {
    if (raw is! Map) {
      return const SharedPayload();
    }
    final Object? files = raw['files'];
    return SharedPayload(
      text: raw['text'] as String?,
      mime: raw['mime'] as String?,
      intentId: raw['intentId'] as String?,
      files: files is List ? files.map((Object? e) => '$e').toList() : const <String>[],
    );
  }
}
