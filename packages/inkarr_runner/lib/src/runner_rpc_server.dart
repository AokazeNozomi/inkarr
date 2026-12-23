import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';
import 'package:unisource_api/unisource_api.dart';

import 'artifact_stage_store.dart';
import 'host_policy.dart';
import 'inkarr_unisource_host.dart';
import 'runner_media_fetcher.dart';

/// Authenticated HTTP server exposing Inkarr Runner RPC v1 over `shelf`.
final class RunnerRpcServer {
  RunnerRpcServer({
    required String runnerToken,
    required this.stageStore,
    required this.unisourceHost,
    required this.mediaFetcher,
    SecretRedactor? redactor,
    this._logger,
  }) : _runnerToken = runnerToken,
       _redactor = redactor ?? unisourceHost.redactor {
    if (runnerToken.isEmpty) {
      throw ArgumentError.value(
        runnerToken,
        'runnerToken',
        'Must not be empty.',
      );
    }
    _redactor.register(runnerToken);
    _handler = _buildHandler();
  }

  static const String tokenHeaderName = 'x-runner-token';
  static const int maxStageRequestBodyBytes = 48 * 1024 * 1024;
  static const int maxDefaultRequestBodyBytes = 1024 * 1024;

  final String _runnerToken;
  final ArtifactStageStore stageStore;
  final InkarrUnisourceHost unisourceHost;
  final RunnerMediaFetcher mediaFetcher;
  final SecretRedactor _redactor;
  final Logger? _logger;

  late final shelf.Handler _handler;
  HttpServer? _server;

  /// Shelf handler for in-process testing or custom server mounting.
  shelf.Handler get handler => _handler;

  /// Binds and starts the HTTP server on [bindHost]:[port].
  Future<HttpServer> start({
    required String bindHost,
    required int port,
  }) async {
    if (_server != null) {
      throw StateError('RunnerRpcServer is already running.');
    }
    final server = await shelf_io.serve(_handler, bindHost, port);
    server.autoCompress = true;
    _server = server;
    return server;
  }

  /// Stops accepting requests and closes the underlying HTTP server.
  Future<void> close({bool force = false}) async {
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: force);
    }
  }

  shelf.Handler _buildHandler() {
    final router = Router()
      ..get('/healthz', _handleHealth)
      ..post('/rpc/v1/artifacts/stage', _handleStageArtifact)
      ..delete('/rpc/v1/artifacts/<stagedId>', _handleDeleteArtifact)
      ..post('/rpc/v1/catalogs/fetch', _handleFetchCatalog)
      ..post('/rpc/v1/sessions/browse', _handleBrowse)
      ..post('/rpc/v1/sessions/search', _handleSearch)
      ..post('/rpc/v1/sessions/item', _handleItem)
      ..post('/rpc/v1/sessions/pages', _handlePages)
      ..post('/rpc/v1/media/fetch', _handleFetchMedia);

    return const shelf.Pipeline()
        .addMiddleware(
          securityHeadersMiddleware(
            isNoStorePath: (Uri uri) => uri.path.startsWith('/rpc/'),
          ),
        )
        .addMiddleware(
          domainErrorMiddleware(redactor: _redactor, logger: _logger),
        )
        .addMiddleware(_requireRunnerTokenMiddleware())
        .addHandler(router.call);
  }

  shelf.Middleware _requireRunnerTokenMiddleware() {
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        final isHealthCheck =
            request.method.toUpperCase() == 'GET' &&
            request.url.path == 'healthz' &&
            request.requestedUri.path == '/healthz';
        if (isHealthCheck) {
          return innerHandler(request);
        }

        final providedToken = request.headers[tokenHeaderName];
        if (providedToken == null ||
            providedToken.isEmpty ||
            !constantTimeEqualsString(providedToken, _runnerToken)) {
          throw const UnauthorizedError('Missing or invalid X-Runner-Token.');
        }

        return innerHandler(request);
      };
    };
  }

  Future<shelf.Response> _handleHealth(shelf.Request request) async {
    return _jsonResponse(<String, Object?>{
      'status': 'ok',
      'ecosystems': unisourceHost.ecosystems,
      'allowJvmExtensions': unisourceHost.allowJvmExtensions,
    });
  }

  Future<shelf.Response> _handleStageArtifact(shelf.Request request) async {
    final json = await _readJsonBody(
      request,
      maxBytes: maxStageRequestBodyBytes,
    );
    final StageArtifactRequest stageRequest;
    try {
      stageRequest = StageArtifactRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final response = await stageStore.stage(stageRequest);
    unisourceHost.recordStagedApproval(
      response.stagedId,
      stageRequest,
      response.sha256,
    );
    return _jsonResponse(response.toJson());
  }

  Future<shelf.Response> _handleDeleteArtifact(
    shelf.Request request,
    String stagedId,
  ) async {
    await stageStore.delete(stagedId);
    await unisourceHost.closeSession(stagedId);
    unisourceHost.revokeStagedApproval(stagedId);
    return _jsonResponse(<String, Object?>{
      'deleted': true,
      'stagedId': stagedId,
    });
  }

  Future<shelf.Response> _handleFetchCatalog(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final ecosystem = _requireString(json, 'ecosystem');
    final repositoryUrl = _requireString(json, 'repositoryUrl');
    final entries = await unisourceHost.fetchCatalog(
      ecosystem: ecosystem,
      repositoryUrl: repositoryUrl,
    );
    return _jsonResponse(<String, Object?>{'entries': entries});
  }

  Future<shelf.Response> _handleBrowse(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final rawMode = _optionalString(json, 'mode') ?? 'popular';
    final mode = _parseBrowseMode(rawMode);
    final listingId = _optionalString(json, 'listingId');
    final cursor = _resolveCursor(json);
    final filters = _parseFilterValues(json['filters']);
    final settings = _optionalObjectMap(json, 'settings');

    final session = await unisourceHost.resolveSession(
      stagedId,
      settings: settings,
    );
    final outcome = await session.browse(
      BrowseRequest(
        mode: mode,
        listingId: listingId,
        cursor: cursor,
        filters: filters,
      ),
    );
    return _jsonResponse(_serializeCatalogPage(_unwrapOutcome(outcome)));
  }

  Future<shelf.Response> _handleSearch(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final query = _requireString(json, 'query');
    final cursor = _resolveCursor(json);
    final filters = _parseFilterValues(json['filters']);
    final settings = _optionalObjectMap(json, 'settings');

    final session = await unisourceHost.resolveSession(
      stagedId,
      settings: settings,
    );
    final outcome = await session.search(
      SearchRequest(query: query, cursor: cursor, filters: filters),
    );
    return _jsonResponse(_serializeCatalogPage(_unwrapOutcome(outcome)));
  }

  Future<shelf.Response> _handleItem(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final externalId = _requireString(json, 'externalId');
    final context = _optionalObjectMap(json, 'context');
    final settings = _optionalObjectMap(json, 'settings');

    final session = await unisourceHost.resolveSession(
      stagedId,
      settings: settings,
    );
    final itemRef = ItemRef(
      source: session.identity,
      itemId: externalId,
      settingsRevision: session.settingsRevision,
      contentKind: _primaryContentKind(session),
      context: context,
    );
    final snapshot = _unwrapOutcome(await session.fetchItem(itemRef));
    final metadata = snapshot.metadata;
    final detail = FulfillmentCatalogDetail(
      providerId: snapshot.ref.source.sourceId,
      externalId: snapshot.ref.itemId,
      canonicalUrl: metadata.url,
      title: metadata.title,
      creators: _mergeCreators(metadata.authors, metadata.artists),
      tags: metadata.tags,
      language: session.language,
      contentRating: metadata.contentRating.name,
      coverRef: metadata.coverUrl,
      description: metadata.description,
      unitCount: snapshot.units.length,
    );

    final chapters = snapshot.units
        .map(
          (unit) => <String, Object?>{
            'chapterId': unit.unitId,
            'sourceOrder': unit.sourceOrder,
            if (unit.title != null) 'title': unit.title,
            if (unit.unitNumber != null) 'chapterNumber': unit.unitNumber,
            if (unit.volumeNumber != null) 'volumeNumber': unit.volumeNumber,
            'scanlators': unit.creators,
            if (unit.language != null) 'language': unit.language,
            if (unit.dateUploaded != null)
              'dateUploaded': unit.dateUploaded!.toUtc().toIso8601String(),
            if (unit.url != null) 'url': unit.url,
            'context': unit.context,
          },
        )
        .toList(growable: false);

    return _jsonResponse(<String, Object?>{
      'detail': detail.toJson(),
      'chapters': chapters,
      if (snapshot.ref.context.isNotEmpty) 'context': snapshot.ref.context,
    });
  }

  Future<shelf.Response> _handlePages(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final stagedId = _requireString(json, 'stagedId');
    final externalId = _requireString(json, 'externalId');
    final chapterId = _requireString(json, 'chapterId');
    final chapterTitle = _optionalString(json, 'chapterTitle');
    final chapterUrl = _optionalString(json, 'chapterUrl');
    final itemContext = _optionalObjectMap(json, 'itemContext');
    final chapterContext = _optionalObjectMap(json, 'chapterContext');
    final settings = _optionalObjectMap(json, 'settings');

    final session = await unisourceHost.resolveSession(
      stagedId,
      settings: settings,
    );
    final itemRef = ItemRef(
      source: session.identity,
      itemId: externalId,
      settingsRevision: session.settingsRevision,
      contentKind: _primaryContentKind(session),
      context: itemContext,
    );
    final unit = ContentUnit(
      unitId: chapterId,
      sourceOrder: 0,
      title: chapterTitle,
      url: chapterUrl,
      context: chapterContext,
    );
    final content = _unwrapOutcome(
      await session.fetchUnitContent(itemRef, unit),
    );
    if (content is! PageListContent) {
      throw const UnsupportedMediaTypeError(
        'Selected unit content is not an image page list.',
      );
    }

    final pages = content.pages
        .map(
          (page) => <String, Object?>{
            'index': page.index,
            if (page.imageUrl != null) 'url': page.imageUrl,
            if (page.base64Data != null) 'base64Data': page.base64Data,
            'headers': page.headers,
          },
        )
        .toList(growable: false);

    return _jsonResponse(<String, Object?>{
      'pages': pages,
      if (content.warnings.isNotEmpty) 'warnings': content.warnings,
    });
  }

  Future<shelf.Response> _handleFetchMedia(shelf.Request request) async {
    final json = await _readJsonBody(request);
    final RunnerFetchMediaRequest fetchRequest;
    try {
      fetchRequest = RunnerFetchMediaRequest.fromJson(json);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final response = await mediaFetcher.fetch(fetchRequest);
    return _jsonResponse(response.toJson());
  }

  Future<Map<String, Object?>> _readJsonBody(
    shelf.Request request, {
    int maxBytes = maxDefaultRequestBodyBytes,
  }) async {
    final contentType = request.headers['content-type'];
    final mediaType = contentType?.split(';').first.trim().toLowerCase();
    if (mediaType != 'application/json') {
      throw const UnsupportedMediaTypeError(
        'Expected Content-Type: application/json.',
      );
    }

    final declaredLength = request.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      throw ValidationError(
        'Request body exceeds maximum allowed size of $maxBytes bytes.',
      );
    }

    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    await for (final chunk in request.read()) {
      totalBytes += chunk.length;
      if (totalBytes > maxBytes) {
        throw ValidationError(
          'Request body exceeds maximum allowed size of $maxBytes bytes.',
        );
      }
      builder.add(chunk);
    }

    final String rawText;
    try {
      rawText = utf8.decode(builder.takeBytes(), allowMalformed: false);
    } on FormatException {
      throw const ValidationError('Request body must be valid UTF-8.');
    }
    if (rawText.trim().isEmpty) {
      throw const ValidationError('Request body must be a JSON object.');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(rawText);
    } on FormatException {
      throw const ValidationError('Request body contains invalid JSON.');
    }
    try {
      return requireStringKeyMap(decoded, 'body');
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }

  shelf.Response _jsonResponse(
    Map<String, Object?> payload, {
    int statusCode = HttpStatus.ok,
  }) {
    return shelf.Response(
      statusCode,
      body: jsonEncode(payload),
      headers: const <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  static Map<String, Object?> _serializeCatalogPage(SearchPage page) {
    final items = page.hits
        .map(
          (hit) => FulfillmentCatalogItem(
            providerId: hit.ref.source.sourceId,
            externalId: hit.ref.mangaId,
            canonicalUrl: hit.ref.context['url'] as String?,
            title: hit.title,
            creators: hit.authors,
            contentRating: ContentRatingLevel.unknown.name,
            coverRef: hit.coverUrl,
          ).toJson(),
        )
        .toList(growable: false);
    return <String, Object?>{
      'items': items,
      'hasMore': page.nextCursor != null,
      if (page.nextCursor != null) 'nextCursor': page.nextCursor,
      if (page.warnings.isNotEmpty) 'warnings': page.warnings,
    };
  }

  static T _unwrapOutcome<T>(SourceOutcome<T> outcome) => switch (outcome) {
    SourceSuccess<T>(:final T value) => value,
    SourceFailed<T>(:final SourceFailure failure) =>
      throw mapSourceFailureToDomainError(failure),
  };

  static ContentKind _primaryContentKind(UnisourceSession session) =>
      session.contentKinds.isEmpty
      ? ContentKind.manga
      : session.contentKinds.first;

  static List<String> _mergeCreators(
    List<String> authors,
    List<String> artists,
  ) {
    final merged = <String>[];
    final seen = <String>{};
    for (final creator in <String>[...authors, ...artists]) {
      if (seen.add(creator)) {
        merged.add(creator);
      }
    }
    return merged;
  }

  static BrowseMode _parseBrowseMode(String rawMode) {
    for (final mode in BrowseMode.values) {
      if (mode.name == rawMode) {
        return mode;
      }
    }
    throw ValidationError('Invalid browse mode: "$rawMode".');
  }

  static String? _resolveCursor(Map<String, Object?> json) {
    final explicitCursor = _optionalString(json, 'cursor');
    if (explicitCursor != null && explicitCursor.isNotEmpty) {
      return explicitCursor;
    }
    final page = _optionalInt(json, 'page');
    if (page == null) {
      return null;
    }
    if (page < 1) {
      throw const ValidationError('Field "page" must be >= 1.');
    }
    return '$page';
  }

  static List<FilterValue> _parseFilterValues(Object? raw) {
    if (raw == null) {
      return const <FilterValue>[];
    }
    if (raw is Map && raw.isEmpty) {
      return const <FilterValue>[];
    }
    if (raw is! List) {
      throw const ValidationError(
        'Field "filters" must be a list of filter objects.',
      );
    }
    final parsed = <FilterValue>[];
    for (final item in raw) {
      try {
        final map = requireStringKeyMap(item, 'filters');
        parsed.add(FilterValue.fromJson(map));
      } on Object catch (error) {
        throw ValidationError('Invalid filter entry: $error');
      }
    }
    return parsed;
  }

  static String _requireString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  static String? _optionalString(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! String) {
      throw ValidationError('Field "$key" must be a string.');
    }
    return value;
  }

  static int? _optionalInt(Map<String, Object?> json, String key) {
    final value = json[key];
    if (value == null) {
      return null;
    }
    if (value is! int) {
      throw ValidationError('Field "$key" must be an integer.');
    }
    return value;
  }

  static Map<String, Object?> _optionalObjectMap(
    Map<String, Object?> json,
    String key,
  ) {
    final value = json[key];
    if (value == null) {
      return const <String, Object?>{};
    }
    try {
      return requireStringKeyMap(value, key);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
  }
}
