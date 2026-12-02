import 'dart:convert';
import 'dart:io';

import '../../core/constants/osmium_constants.dart';
import '../signaling/local_proxy_policy.dart';

class MacUpdate {
  const MacUpdate(this.version, this.notes, this.download);

  final String version;
  final String notes;
  final Uri? download;

  static MacUpdate? fromManifest(Object? manifest, String installed) {
    if (manifest is! Map || manifest['ok'] != true) {
      throw const FormatException('Invalid update response');
    }
    final data = manifest['data'];
    if (data == null) return null;
    if (data is! Map || data['version'] is! String) {
      throw const FormatException('Missing update version');
    }
    final version = data['version'] as String;
    List<int> parts(String value) {
      final match = RegExp(
        r'^([0-9]+)\.([0-9]+)\.([0-9]+)(?:\.([0-9]+))?$',
      ).firstMatch(value);
      if (match == null) throw const FormatException('Invalid update version');
      return [
        int.parse(match[1]!),
        int.parse(match[2]!),
        int.parse(match[3]!),
        int.parse(match[4] ?? '0'),
      ];
    }

    final latest = parts(version);
    final current = parts(installed);
    var comparison = 0;
    for (var i = 0; i < latest.length && comparison == 0; i++) {
      comparison = latest[i].compareTo(current[i]);
    }
    if (comparison <= 0) return null;
    final downloads = data['downloads'];
    final raw = downloads is Map
        ? downloads['dmg'] ?? downloads['installer']
        : null;
    final uri = raw is String ? Uri.tryParse(raw) : null;
    return MacUpdate(
      version,
      data['notes'] is String ? data['notes'] as String : '',
      uri != null &&
              uri.scheme == 'https' &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty
          ? uri
          : null,
    );
  }

  static Future<MacUpdate?> check(
    String installed,
    LocalProxyPolicy proxy, {
    String? baseUrl,
  }) async {
    final client = proxy.createClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      return await _check(
        client,
        installed,
        baseUrl: baseUrl,
      ).timeout(const Duration(seconds: 8));
    } finally {
      client.close(force: true);
    }
  }

  static Future<MacUpdate?> _check(
    HttpClient client,
    String installed, {
    String? baseUrl,
  }) async {
    var effectiveBase = (baseUrl ?? OsmiumConstants.defaultApiBaseUrl).trim();
    while (effectiveBase.endsWith('/')) {
      effectiveBase = effectiveBase.substring(0, effectiveBase.length - 1);
    }
    if (effectiveBase.isEmpty) {
      effectiveBase = OsmiumConstants.defaultApiBaseUrl;
    }
    final endpoint = Uri.parse(effectiveBase).replace(
      path: '/api/update',
      queryParameters: const {'platform': 'macos', 'lang': 'zh-CN'},
    );
    final request = await client.getUrl(endpoint);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    request.headers.set('X-Client-Version', OsmiumConstants.protocolVersion);
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw const HttpException('Update check failed');
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 128 * 1024) {
        throw const FormatException('Update response is too large');
      }
      bytes.addAll(chunk);
    }
    return fromManifest(jsonDecode(utf8.decode(bytes)), installed);
  }
}
