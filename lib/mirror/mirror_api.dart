import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/client_version.dart';

import '../data/jammer_zones.dart';
import 'mirror_capabilities.dart';
import 'mirror_models.dart';

/// Публичный ключ из `/full`: 32 байта в hex («ab12…», 64 символа); иначе null.
List<int>? parsePublicKey(Object? v) {
  if (v is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(v)) return null;
  return [
    for (var i = 0; i < 64; i += 2) int.parse(v.substring(i, i + 2), radix: 16),
  ];
}

class MirrorApiException implements Exception {
  MirrorApiException(this.message, {this.status});
  final String message;

  /// HTTP-код, если сервер ответил ошибкой.
  final int? status;
  @override
  String toString() => message;
}

/// REST API зеркала. Перенос 1:1 из iOS (MirrorAPI.swift).
class MirrorApi {
  MirrorApi(
    this.baseUrl, {
    http.Client? client,
    this.fallbackBaseUrl,
    this.preferFallback = false,
  }) : _client = client ?? VersionedClient();

  final Uri baseUrl;

  /// Резервный домен из capabilities (`sse_url`), когда основной недоступен.
  Uri? fallbackBaseUrl;

  /// Использовать ли сразу [fallbackBaseUrl] (например, когда активен SSE).
  bool preferFallback;

  final http.Client _client;

  /// Активный базовый адрес для запросов к API.
  Uri get activeBaseUrl =>
      preferFallback && fallbackBaseUrl != null ? fallbackBaseUrl! : baseUrl;

  static const timeout = Duration(seconds: 20);

  Future<List<MirrorNode>> nodes({DateTime? updatedSince}) async {
    final j = await _get('api/nodes', {
      if (updatedSince != null)
        'updated_since': updatedSince.toUtc().toIso8601String(),
    });
    final list = j is Map ? j['nodes'] : null;
    return [
      for (final n in (list is List ? list : const [])) ?MirrorNode.tryParse(n),
    ];
  }

  /// Зоны глушилок; null — сервер их не отдаёт (старая версия).
  Future<JammerZones?> jammerZones() async =>
      JammerZones.fromJson(await _get('api/jammer-zones'));

  /// Полная карточка ноды (отсюда — публичный ключ, когда сервер начнёт его отдавать).
  Future<MirrorNode?> node(String id) async =>
      MirrorNode.tryParse(await _get('api/nodes/$id'));

  /// Публичный ключ ноды из `/full`. Нет ноды — 404 (исключение).
  Future<List<int>?> nodePublicKey(String id) async {
    final raw = await _get('api/nodes/$id/full');
    if (raw is! Map<String, dynamic>) return null;
    return parsePublicKey(raw['public_key']);
  }

  Future<List<MirrorMessage>> chatHistory({
    required int beforeId,
    int limit = 100,
  }) async => parseMirrorMessages(
    await _get('api/chat/history', {
      'before_id': '$beforeId',
      'limit': '$limit',
    }),
  );

  Future<void> reportMessage(int id, String reason) async {
    final url = activeBaseUrl.replace(path: '/api/chat/messages/$id/report');
    final response = await _client
        .post(
          url,
          headers: {'Content-Type': 'application/json'},
          body: utf8.encode(jsonEncode({'reason': reason})),
        )
        .timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MirrorApiException(
        'HTTP ${response.statusCode}',
        status: response.statusCode,
      );
    }
  }

  /// Лёгкий запрос ради ответа о версии: сервер отказал по WebSocket
  /// (4426) — текст плашки берём из HTTP-ответа 426 (его ловит
  /// VersionedClient).
  Future<void> checkVersion() => _get('api/avatar-frames');

  /// Что умеет экземпляр. Старое зеркало без этой ручки — ничего (404).
  Future<({MirrorCapabilities capabilities, String? responseJson})>
  capabilities() async {
    try {
      final response = await _get('api/v1/capabilities');
      return (
        capabilities: MirrorCapabilities.parse(response),
        responseJson: const JsonEncoder.withIndent('  ').convert(response),
      );
    } on MirrorApiException catch (e) {
      if (e.status == 404) {
        return (capabilities: MirrorCapabilities.none, responseJson: null);
      }
      rethrow;
    }
  }

  /// Проверка адреса перед включением: отвечает ли сервер как зеркало.
  Future<int> probe() async => (await nodes()).length;

  Future<Object?> _get(String path, [Map<String, String>? query]) async {
    final fallback = fallbackBaseUrl;
    final primary = preferFallback && fallback != null ? fallback : baseUrl;
    final secondary = preferFallback && fallback != null ? baseUrl : fallback;
    try {
      return await _getFrom(primary, path, query);
    } on MirrorApiException catch (e) {
      // Переключаемся на резервный домен только при обрыве/таймауте,
      // а не когда сервер ответил HTTP-ошибкой (404, 426, 503).
      if (e.status == null && secondary != null && secondary != primary) {
        preferFallback = secondary == fallback;
        return _getFrom(secondary, path, query);
      }
      rethrow;
    }
  }

  Future<Object?> _getFrom(
    Uri base,
    String path, [
    Map<String, String>? query,
  ]) async {
    final url = base.replace(
      path: '/$path',
      queryParameters: query?.isEmpty ?? true ? null : query,
    );
    final http.Response r;
    try {
      r = await _client.get(url).timeout(timeout);
    } on TimeoutException {
      throw MirrorApiException('сервер не ответил за ${timeout.inSeconds} с');
    } catch (e) {
      throw MirrorApiException('нет связи с сервером: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw MirrorApiException(
        'сервер ответил ${r.statusCode} на /$path',
        status: r.statusCode,
      );
    }
    try {
      return jsonDecode(utf8.decode(r.bodyBytes));
    } on FormatException {
      throw MirrorApiException('ответ не похож на API зеркала (не JSON)');
    }
  }

  void close() => _client.close();
}
