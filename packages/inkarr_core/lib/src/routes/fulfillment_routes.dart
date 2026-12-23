import 'dart:convert';

import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../pipeline/cbz_packager.dart';
import '../services/cover_cache_service.dart';
import '../services/dlsite_user_service.dart';
import '../services/fulfillment_service.dart';
import '../storage/inkarr_database.dart';
import 'http_json.dart';
import 'route_registry.dart';

/// Registers Fulfillment Protocol v1 catalog, release, request, queue, library,
/// hydration, and per-user DLsite session routes.
void registerFulfillmentRoutes({
  required RouteRegistry registry,
  required InkarrDatabase database,
  required FulfillmentService fulfillmentService,
  required CoverCacheService coverCacheService,
  required DlsiteUserService dlsiteUserService,
  required CbzPackager cbzPackager,
}) {
  // Catalog & opaque cover proxy (static routes precede <providerId>/<externalId>)
  registry.addProtected('GET', '/api/v1/catalog/browse', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final items = await fulfillmentService.browseCatalog(
      providerId: query['providerId'],
      query: query['query'],
      mode: query['mode'] ?? query['sort'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/catalog/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final items = await fulfillmentService.searchCatalog(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      cursor: query['cursor'],
      page: int.tryParse(query['page'] ?? '') ?? 1,
      limit: int.tryParse(query['limit'] ?? '') ?? 24,
    );
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/catalog/cover', (
    shelf.Request request,
  ) async {
    final ref = request.requestedUri.queryParameters['ref'] ?? '';
    final cover = await coverCacheService.fetchCover(ref);
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, String>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': "default-src 'none'; sandbox",
        'cache-control': 'private, max-age=3600',
      },
    );
  });

  registry.addProtected1('GET', '/api/v1/catalog/cover/<ref>', (
    shelf.Request request,
    String ref,
  ) async {
    final cover = await coverCacheService.fetchCover(ref);
    return shelf.Response.ok(
      cover.bytes,
      headers: <String, String>{
        'content-type': cover.contentType,
        'x-content-type-options': 'nosniff',
        'content-security-policy': "default-src 'none'; sandbox",
        'cache-control': 'private, max-age=3600',
      },
    );
  });

  registry.addProtected2('GET', '/api/v1/catalog/<providerId>/<externalId>', (
    shelf.Request request,
    String providerId,
    String externalId,
  ) async {
    final detail = await fulfillmentService.getCatalogItem(
      providerId: Uri.decodeComponent(providerId),
      externalId: Uri.decodeComponent(externalId),
    );
    return jsonResponse(200, detail.toJson());
  });

  // Releases (Prowlarr Books/Comics categories: 7000, 7030)
  registry.addProtected('GET', '/api/v1/releases/search', (
    shelf.Request request,
  ) async {
    final query = request.requestedUri.queryParameters;
    final candidates = await fulfillmentService.searchReleases(
      query: query['query'] ?? '',
      providerId: query['providerId'],
      externalId: query['externalId'],
    );
    return jsonResponse(200, <String, Object?>{
      'items': candidates
          .map((candidate) => candidate.toJson())
          .toList(growable: false),
    });
  });

  // Requests & persistent SQLite queue
  registry.addProtected('POST', '/api/v1/requests', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final FulfillmentRequestPayload payload;
    try {
      payload = FulfillmentRequestPayload.fromJson(body);
    } on FormatException catch (error) {
      throw ValidationError('Invalid request payload: ${error.message}');
    }
    final status = await fulfillmentService.createRequest(payload);
    return jsonResponse(202, status.toJson());
  });

  registry.addProtected('GET', '/api/v1/requests', (shelf.Request request) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/requests/status', (
    shelf.Request request,
  ) {
    final ids = readListQueryParameter(request, 'ids');
    final items = fulfillmentService.getRequestsStatus(ids);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected1('DELETE', '/api/v1/requests/<id>', (
    shelf.Request request,
    String id,
  ) {
    final status = fulfillmentService.cancelRequest(Uri.decodeComponent(id));
    return jsonResponse(200, status.toJson());
  });

  registry.addProtected1('POST', '/api/v1/requests/<id>/cancel', (
    shelf.Request request,
    String id,
  ) {
    final status = fulfillmentService.cancelRequest(Uri.decodeComponent(id));
    return jsonResponse(200, status.toJson());
  });

  registry.addProtected('GET', '/api/v1/queue', (shelf.Request request) {
    final limit =
        int.tryParse(request.requestedUri.queryParameters['limit'] ?? '') ??
        100;
    final jobs = database.jobs.listRecent(limit: limit.clamp(1, 500));
    return jsonResponse(200, <String, Object?>{
      'items': jobs.map((job) => job.toJson()).toList(growable: false),
    });
  });

  // Library & hydration actions (static routes precede parameterized routes)
  registry.addProtected('GET', '/api/v1/library', (shelf.Request request) {
    final query = request.requestedUri.queryParameters;
    final page = int.tryParse(query['page'] ?? '') ?? 1;
    final limit = int.tryParse(query['limit'] ?? '') ?? 50;
    final items = fulfillmentService.listLibrary(page: page, limit: limit);
    return jsonResponse(200, <String, Object?>{
      'items': items.map((item) => item.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('POST', '/api/v1/library/scan', (
    shelf.Request request,
  ) async {
    final scannedCount = await cbzPackager.scanLibrary();
    return jsonResponse(200, <String, Object?>{
      'ok': true,
      'scannedWorks': scannedCount,
    });
  });

  registry.addProtected1('GET', '/api/v1/library/<externalId>', (
    shelf.Request request,
    String externalId,
  ) {
    final item = fulfillmentService.getLibraryItem(
      Uri.decodeComponent(externalId),
    );
    return jsonResponse(200, item.toJson());
  });

  registry.addProtected1('POST', '/api/v1/library/<externalId>/actions', (
    shelf.Request request,
    String externalId,
  ) async {
    final body = await readJsonObject(request);
    final FulfillmentActionRequest actionRequest;
    try {
      actionRequest = FulfillmentActionRequest.fromJson(body);
    } on FormatException catch (error) {
      throw ValidationError('Invalid action payload: ${error.message}');
    }
    final result = await fulfillmentService.runLibraryAction(
      externalId: Uri.decodeComponent(externalId),
      action: actionRequest.action,
      parameters: actionRequest.parameters,
    );
    return jsonResponse(200, result.toJson());
  });

  registry.addProtected2(
    'POST',
    '/api/v1/library/<externalId>/actions/<action>',
    (shelf.Request request, String externalId, String action) async {
      final body = await readJsonObject(request, allowEmpty: true);
      final parameters = body['parameters'] is Map
          ? <String, Object?>{
              for (final entry in (body['parameters'] as Map).entries)
                if (entry.key is String) entry.key as String: entry.value,
            }
          : body;
      final result = await fulfillmentService.runLibraryAction(
        externalId: Uri.decodeComponent(externalId),
        action: Uri.decodeComponent(action),
        parameters: parameters,
      );
      return jsonResponse(200, result.toJson());
    },
  );

  // Per-user DLsite sessions & purchased doujinshi/manga
  Future<shelf.Response> handlePutDlsiteSession(
    shelf.Request request,
    String rawUserId,
  ) async {
    final userId = parsePositiveInt(rawUserId, 'userId');
    final body = await readJsonObject(request);
    final rawCookies = _extractCookiePayloadString(body);
    final count = await dlsiteUserService.saveSessionFromRaw(
      userId: userId,
      rawCookies: rawCookies,
    );
    return jsonResponse(200, <String, Object?>{
      'userId': userId,
      'configured': true,
      'cookieCount': count,
    });
  }

  Future<shelf.Response> handleDeleteDlsiteSession(
    shelf.Request request,
    String rawUserId,
  ) async {
    final userId = parsePositiveInt(rawUserId, 'userId');
    await dlsiteUserService.clearSession(userId);
    return jsonResponse(200, <String, Object?>{
      'userId': userId,
      'configured': false,
      'cookieCount': 0,
    });
  }

  registry.addProtected1('GET', '/api/v1/users/<userId>/dlsite/session', (
    shelf.Request request,
    String userId,
  ) async {
    final parsedId = parsePositiveInt(userId, 'userId');
    return jsonResponse(
      200,
      await dlsiteUserService.getSessionStatus(parsedId),
    );
  });

  registry.addProtected1(
    'PUT',
    '/api/v1/users/<userId>/dlsite/session',
    handlePutDlsiteSession,
  );
  registry.addProtected1(
    'DELETE',
    '/api/v1/users/<userId>/dlsite/session',
    handleDeleteDlsiteSession,
  );
  registry.addProtected1(
    'PUT',
    '/api/v1/users/<userId>/dlsite-session',
    handlePutDlsiteSession,
  );
  registry.addProtected1(
    'DELETE',
    '/api/v1/users/<userId>/dlsite-session',
    handleDeleteDlsiteSession,
  );

  registry.addProtected1('GET', '/api/v1/users/<userId>/dlsite/purchases', (
    shelf.Request request,
    String userId,
  ) async {
    final parsedId = parsePositiveInt(userId, 'userId');
    final query = request.requestedUri.queryParameters['query'];
    final purchases = await dlsiteUserService.listPurchasedDoujinshi(
      userId: parsedId,
      query: query,
    );
    return jsonResponse(200, <String, Object?>{
      'items': purchases.map((work) => work.toJson()).toList(growable: false),
    });
  });
}

String _extractCookiePayloadString(Map<String, Object?> body) {
  final raw = body['cookies'] ?? body['cookieHeader'] ?? body['rawCookies'];
  if (raw is String && raw.trim().isNotEmpty) {
    return raw;
  }
  if (raw is List) {
    return _jsonEncodeCookies(raw);
  }
  throw const ValidationError(
    'Expected non-empty "cookies" string or array in DLsite session payload.',
  );
}

String _jsonEncodeCookies(List<Object?> raw) {
  final sanitized = <Map<String, Object?>>[];
  for (final item in raw) {
    if (item is! Map) {
      continue;
    }
    final name = item['name'];
    final value = item['value'];
    final domain = item['domain'] ?? 'dlsite.com';
    if (name is! String || value is! String || domain is! String) {
      continue;
    }
    sanitized.add(<String, Object?>{
      'name': name,
      'value': value,
      'domain': domain,
      'path': item['path'] is String ? item['path'] as String : '/',
      'secure': item['secure'] is bool ? item['secure'] as bool : true,
      'httpOnly': item['httpOnly'] is bool ? item['httpOnly'] as bool : false,
    });
  }
  return jsonEncode(sanitized);
}
