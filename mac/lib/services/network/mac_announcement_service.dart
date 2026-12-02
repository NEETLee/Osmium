import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/osmium_constants.dart';
import '../signaling/local_proxy_policy.dart';
import '../signaling/signaling_client.dart';

class MacAnnouncementService {
  static const _prefsKey = 'osmium_dismissed_announcement_ids';
  static const _maxStoredIds = 100;

  static Uri _endpointFromSignaling(String signalingUrl) {
    final normalized = SignalingClient.normalizeServerUrl(signalingUrl);
    final httpBase = normalized.startsWith('wss://')
        ? 'https://${normalized.substring(6)}'
        : normalized.startsWith('ws://')
        ? 'http://${normalized.substring(5)}'
        : OsmiumConstants.defaultApiBaseUrl;
    return Uri.parse(httpBase).replace(path: '/api/announcements/active');
  }

  static Future<List<ServerAnnouncement>> fetchActive({
    required String signalingUrl,
    required LocalProxyPolicy proxy,
  }) async {
    final client = proxy.createClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final endpoint = _endpointFromSignaling(signalingUrl);
      final req = await client.getUrl(endpoint).timeout(const Duration(seconds: 8));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      req.headers.set('X-Client-Version', OsmiumConstants.protocolVersion);
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != HttpStatus.ok) return const [];
      final bytes = <int>[];
      await for (final chunk in res) {
        if (bytes.length + chunk.length > 256 * 1024) return const [];
        bytes.addAll(chunk);
      }
      final payload = jsonDecode(utf8.decode(bytes));
      if (payload is! Map || payload['ok'] != true) return const [];
      final data = payload['data'];
      final list = data is Map ? data['announcements'] : null;
      if (list is! List) return const [];
      return list
          .whereType<Map<String, dynamic>>()
          .map(ServerAnnouncement.fromJson)
          .where((a) => a.id.isNotEmpty && a.title.isNotEmpty)
          .toList();
    } finally {
      client.close(force: true);
    }
  }

  static Future<Set<String>> loadDismissedIds() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_prefsKey) ?? const <String>[]).toSet();
  }

  static Future<void> markDismissed(String id) async {
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final list = List<String>.from(prefs.getStringList(_prefsKey) ?? const []);
    if (!list.contains(id)) {
      list.add(id);
      if (list.length > _maxStoredIds) {
        list.removeRange(0, list.length - _maxStoredIds);
      }
      await prefs.setStringList(_prefsKey, list);
    }
  }
}
