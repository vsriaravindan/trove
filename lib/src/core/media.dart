import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Result of decoding an image for display metadata + thumbnail.
class ImageProbe {
  const ImageProbe({this.width, this.height, this.thumbJpeg});

  final int? width;
  final int? height;

  /// Small JPEG preview; null when the bytes were not a decodable image.
  final Uint8List? thumbJpeg;
}

/// Decode image bytes, honouring EXIF orientation, and produce a bounded
/// thumbnail. Runs in an isolate on Flutter platforms ([probeImageAsync]) so a
/// 50 MP photo never janks the chat list.
ImageProbe probeImageSync(Uint8List bytes, {int maxDim = 512, int quality = 78}) {
  final img.Image? decoded = img.decodeImage(bytes);
  if (decoded == null) {
    return const ImageProbe();
  }
  final img.Image oriented = img.bakeOrientation(decoded);
  final int width = oriented.width;
  final int height = oriented.height;
  final bool needsResize = width > maxDim || height > maxDim;
  final img.Image small = needsResize
      ? img.copyResize(
          oriented,
          width: width >= height ? maxDim : null,
          height: height > width ? maxDim : null,
          interpolation: img.Interpolation.linear,
          maintainAspect: true,
        )
      : oriented;
  final Uint8List jpeg = Uint8List.fromList(img.encodeJpg(small, quality: quality));
  return ImageProbe(width: width, height: height, thumbJpeg: jpeg);
}

/// Isolate-friendly wrapper: bytes in, bytes out (no closures cross the port).
Future<ImageProbe> probeImageAsync(Uint8List bytes, {int maxDim = 512}) async {
  if (bytes.isEmpty) {
    return const ImageProbe();
  }
  try {
    final List<Object?>? result = await Isolate.run(() {
      final ImageProbe probe = probeImageSync(bytes, maxDim: maxDim);
      return <Object?>[probe.width, probe.height, probe.thumbJpeg];
    });
    if (result == null) {
      return const ImageProbe();
    }
    return ImageProbe(
      width: result[0] as int?,
      height: result[1] as int?,
      thumbJpeg: result[2] as Uint8List?,
    );
  } catch (_) {
    return const ImageProbe();
  }
}

/// Best-effort MIME from extension, then magic bytes. Deliberately small: we
/// only need enough to pick a viewer and to label a tile.
String guessMimeType(String? fileName, Uint8List? head) {
  final String name = (fileName ?? '').toLowerCase();
  final int dot = name.lastIndexOf('.');
  final String ext = dot >= 0 ? name.substring(dot + 1) : '';

  const Map<String, String> byExt = <String, String>{
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'bmp': 'image/bmp',
    'heic': 'image/heic',
    'heif': 'image/heif',
    'avif': 'image/avif',
    'svg': 'image/svg+xml',
    'mp4': 'video/mp4',
    'm4v': 'video/mp4',
    'mov': 'video/quicktime',
    'mkv': 'video/x-matroska',
    'webm': 'video/webm',
    'avi': 'video/x-msvideo',
    '3gp': 'video/3gpp',
    'mp3': 'audio/mpeg',
    'm4a': 'audio/mp4',
    'aac': 'audio/aac',
    'ogg': 'audio/ogg',
    'opus': 'audio/opus',
    'wav': 'audio/wav',
    'flac': 'audio/flac',
    'amr': 'audio/amr',
    'pdf': 'application/pdf',
    'zip': 'application/zip',
    '7z': 'application/x-7z-compressed',
    'rar': 'application/vnd.rar',
    'tar': 'application/x-tar',
    'gz': 'application/gzip',
    'txt': 'text/plain',
    'md': 'text/markdown',
    'json': 'application/json',
    'csv': 'text/csv',
    'apk': 'application/vnd.android.package-archive',
    'epub': 'application/epub+zip',
    'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls': 'application/vnd.ms-excel',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt': 'application/vnd.ms-powerpoint',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  };
  if (byExt.containsKey(ext)) {
    return byExt[ext]!;
  }
  if (head != null && head.length >= 4) {
    if (head[0] == 0xFF && head[1] == 0xD8) {
      return 'image/jpeg';
    }
    if (head[0] == 0x89 && head[1] == 0x50 && head[2] == 0x4E && head[3] == 0x47) {
      return 'image/png';
    }
    if (head[0] == 0x47 && head[1] == 0x49 && head[2] == 0x46) {
      return 'image/gif';
    }
    if (head[0] == 0x25 && head[1] == 0x50 && head[2] == 0x44 && head[3] == 0x46) {
      return 'application/pdf';
    }
    if (head[0] == 0x50 && head[1] == 0x4B) {
      return 'application/zip';
    }
  }
  return 'application/octet-stream';
}

/// Read just the first bytes of a file for magic detection.
Future<Uint8List> readHead(File file, {int bytes = 16}) async {
  try {
    final RandomAccessFile raf = await file.open();
    try {
      final Uint8List buffer = Uint8List(bytes);
      final int read = await raf.readInto(buffer);
      return Uint8List.sublistView(buffer, 0, read);
    } finally {
      await raf.close();
    }
  } catch (_) {
    return Uint8List(0);
  }
}

/// First http(s) URL in a piece of text, used to turn a pasted link into a rich
/// link message.
String? firstUrl(String text) {
  final RegExp re = RegExp(r'https?://[^\s<>"' + "'" + r']+', caseSensitive: false);
  final RegExpMatch? match = re.firstMatch(text.trim());
  if (match == null) {
    return null;
  }
  String url = match.group(0)!;
  while (url.isNotEmpty && '.,);]}!?'.contains(url[url.length - 1])) {
    url = url.substring(0, url.length - 1);
  }
  return url.isEmpty ? null : url;
}

/// A single-line snippet of text for previews and notifications.
String snippet(String? text, {int max = 90}) {
  final String flat = (text ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= max) {
    return flat;
  }
  return '${flat.substring(0, max).trimRight()}…';
}

/// Human readable byte size.
String humanBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  const List<String> units = <String>['KB', 'MB', 'GB', 'TB'];
  double value = bytes / 1024;
  int unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final String formatted = value >= 10 ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
  return '$formatted ${units[unit]}';
}

/// Human readable duration, e.g. 0:07, 3:42, 1:02:03.
String humanDuration(Duration duration) {
  final int totalSeconds = duration.inSeconds.abs();
  final int hours = totalSeconds ~/ 3600;
  final int minutes = (totalSeconds % 3600) ~/ 60;
  final int seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Relative timestamp like a messaging app: 14:32, Yesterday, 12 Mar.
String friendlyTime(DateTime when, {DateTime? now}) {
  final DateTime current = now ?? DateTime.now();
  final DateTime local = when.toLocal();
  final DateTime today = DateTime(current.year, current.month, current.day);
  final DateTime thatDay = DateTime(local.year, local.month, local.day);
  final int diffDays = today.difference(thatDay).inDays;

  final String hhmm = '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  if (diffDays == 0) {
    return hhmm;
  }
  if (diffDays == 1) {
    return 'Yesterday';
  }
  if (diffDays < 7) {
    const List<String> weekdays = <String>['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return weekdays[local.weekday - 1];
  }
  const List<String> months = <String>['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  if (local.year == current.year) {
    return '${local.day} ${months[local.month - 1]}';
  }
  return '${local.day} ${months[local.month - 1]} ${local.year}';
}

/// Parse a UTC ISO-ish timestamp string safely.
DateTime? parseTime(Object? value) {
  if (value is int) {
    return DateTime.fromMillisecondsSinceEpoch(value);
  }
  if (value is String) {
    return DateTime.tryParse(value);
  }
  return null;
}

/// Tiny helper used by tests and the link previewer to keep JSON compact.
String compactJson(Object? value) => jsonEncode(value);
