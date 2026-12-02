import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/osmium_constants.dart';
import '../signaling/signaling_client.dart';

class MobileAnnouncementService {
  static const _prefsKey = 'osmium_dismissed_announcement_ids';
  static const _maxStoredIds = 100;

  static final _client = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 6),
      receiveTimeout: const Duration(seconds: 6),
      followRedirects: false,
      headers: const {'X-Client-Version': OsmiumConstants.protocolVersion},
    ),
  );

  static String _apiBaseFromSignaling(String signalingUrl) {
    final normalized = SignalingClient.normalizeServerUrl(signalingUrl);
    if (normalized.startsWith('wss://')) {
      return 'https://${normalized.substring(6)}';
    }
    if (normalized.startsWith('ws://')) {
      return 'http://${normalized.substring(5)}';
    }
    return OsmiumConstants.defaultApiBaseUrl;
  }

  static Future<List<ServerAnnouncement>> fetchActive({
    String? signalingUrl,
  }) async {
    final baseUrl = (signalingUrl != null && signalingUrl.trim().isNotEmpty)
        ? _apiBaseFromSignaling(signalingUrl)
        : OsmiumConstants.defaultApiBaseUrl;
    final response = await _client.get<Map<String, dynamic>>(
      '$baseUrl/api/announcements/active',
      options: Options(
        headers: const {'X-Client-Version': OsmiumConstants.protocolVersion},
      ),
    );
    final payload = response.data;
    final data = payload?['data'];
    final list = data is Map<String, dynamic> ? data['announcements'] : null;
    if (payload?['ok'] != true || list is! List) return const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map(ServerAnnouncement.fromJson)
        .where((a) => a.id.isNotEmpty && a.title.isNotEmpty)
        .toList();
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
