import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Minimal Open Graph link preview fetcher.
///
/// Deliberately small and private: no external service, no tracking pixel, no
/// JavaScript. It does one GET with a short timeout, caps the body it reads,
/// and only trusts `og:*` / `<title>` tags. Failure is silent — the message is
/// still saved with its URL.
class LinkPreview {
  const LinkPreview({required this.url, this.title, this.description, this.siteName, this.image});

  final String url;
  final String? title;
  final String? description;
  final String? siteName;

  /// Hosted image URL (not downloaded; the UI shows a placeholder tile).
  final String? image;

  bool get isEmpty => title == null && description == null && image == null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'linkUrl': url,
        if (title != null) 'linkTitle': title,
        if (description != null) 'linkDescription': description,
        if (siteName != null) 'linkSite': siteName,
        if (image != null) 'linkImage': image,
      };
}

Future<LinkPreview?> fetchLinkPreview(String url, {Duration timeout = const Duration(seconds: 6)}) async {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  final http.Client client = http.Client();
  try {
    final http.Request request = http.Request('GET', uri)
      ..headers.addAll(<String, String>{
        'User-Agent': 'Mozilla/5.0 (compatible; Trove/1.0; +https://github.com/trove)',
        'Accept': 'text/html,application/xhtml+xml',
      });
    final http.StreamedResponse response = await client.send(request).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 400) {
      return null;
    }
    final String contentType = response.headers['content-type'] ?? '';
    if (!contentType.contains('text/html') && !contentType.contains('application/xhtml')) {
      return null;
    }
    // Read at most 256 KiB: enough for <head>, cheap on mobile data.
    final Uint8List body = await _readCapped(response.stream, 256 * 1024).timeout(timeout);
    final String html = utf8.decode(body, allowMalformed: true);
    final Map<String, String> meta = <String, String>{};
    final RegExp metaTag = RegExp(r'<meta\s+[^>]*>', caseSensitive: false);
    final RegExp attr = RegExp(r'''(\w+)\s*=\s*("([^"]*)"|'([^']*)')''', caseSensitive: false);
    for (final RegExpMatch tag in metaTag.allMatches(html)) {
      final Map<String, String> attrs = <String, String>{};
      for (final RegExpMatch a in attr.allMatches(tag.group(0)!)) {
        attrs[a.group(1)!.toLowerCase()] = a.group(3) ?? a.group(4) ?? '';
      }
      final String key = (attrs['property'] ?? attrs['name'] ?? '').toLowerCase();
      final String content = attrs['content'] ?? '';
      if (key.isNotEmpty && content.isNotEmpty && !meta.containsKey(key)) {
        meta[key] = _unescape(content);
      }
    }
    String? title = meta['og:title'] ?? meta['twitter:title'];
    if (title == null || title.trim().isEmpty) {
      final RegExpMatch? titleTag = RegExp(r'<title[^>]*>([\s\S]{0,300}?)</title>', caseSensitive: false).firstMatch(html);
      title = titleTag?.group(1) == null ? null : _unescape(titleTag!.group(1)!.trim());
    }
    final String? description = meta['og:description'] ?? meta['twitter:description'] ?? meta['description'];
    final String? image = _absolute(uri, meta['og:image'] ?? meta['twitter:image']);
    if ((title == null || title.isEmpty) && description == null && image == null) {
      return LinkPreview(url: url, siteName: uri.host);
    }
    return LinkPreview(
      url: url,
      title: title?.trim(),
      description: description?.trim(),
      siteName: meta['og:site_name'] ?? uri.host,
      image: image,
    );
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}

Future<Uint8List> _readCapped(Stream<List<int>> stream, int cap) async {
  final BytesBuilder builder = BytesBuilder(copy: false);
  await for (final List<int> chunk in stream) {
    builder.add(chunk);
    if (builder.length >= cap) {
      break;
    }
  }
  return builder.takeBytes();
}

String? _absolute(Uri base, String? maybeRelative) {
  if (maybeRelative == null || maybeRelative.isEmpty) {
    return null;
  }
  final Uri? parsed = Uri.tryParse(maybeRelative);
  if (parsed == null) {
    return null;
  }
  return base.resolveUri(parsed).toString();
}

String _unescape(String raw) {
  return raw
      .replaceAll('&amp;', '&')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&nbsp;', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

/// Best-effort site name for a URL, used before a preview arrives.
String hostLabel(String url) {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) {
    return url;
  }
  final String host = uri.host.startsWith('www.') ? uri.host.substring(4) : uri.host;
  return host;
}

/// Downloads a favicon into a temp file. Used by the link tile; optional.
Future<File?> faviconFor(String url, Directory cacheDir, {Duration timeout = const Duration(seconds: 5)}) async {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null) {
    return null;
  }
  final String key = url.hashCode.toRadixString(16);
  final File cached = File('${cacheDir.path}/fav-$key.ico');
  if (await cached.exists()) {
    return cached;
  }
  final http.Client client = http.Client();
  try {
    final Uri favicon = uri.resolve('/favicon.ico');
    final http.Response response = await client.get(favicon).timeout(timeout);
    if (response.statusCode != 200 || response.bodyBytes.isEmpty || response.bodyBytes.length > 512 * 1024) {
      return null;
    }
    await cacheDir.create(recursive: true);
    await cached.writeAsBytes(response.bodyBytes, flush: true);
    return cached;
  } catch (_) {
    return null;
  } finally {
    client.close();
  }
}
