import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../storage/inkarr_models.dart';
import 'internal_http_client.dart';

/// Extension entry parsed from a multi-ecosystem repository index by
/// `inkarr-runner`.
@immutable
final class RunnerCatalogEntry {
  const RunnerCatalogEntry({
    required this.id,
    required this.ecosystem,
    required this.name,
    required this.version,
    required this.downloadUrl,
    this.sha256 = '',
    this.languages = const <String>[],
    this.contentRating = 'unknown',
    this.apiFamily,
  });

  factory RunnerCatalogEntry.fromJson(
    Map<String, Object?> json, {
    required ExtensionEcosystem defaultEcosystem,
  }) {
    final id = json['id'];
    final name = json['name'];
    final version = json['version'];
    final downloadUrl = json['downloadUrl'] ?? json['download_url'];
    if (id is! String ||
        name is! String ||
        version is! String ||
        downloadUrl is! String) {
      throw const FormatException(
        'Catalog entry requires id, name, version, and downloadUrl strings.',
      );
    }
    final rawEcosystem = json['ecosystem'];
    final ecosystem = rawEcosystem is String && rawEcosystem.trim().isNotEmpty
        ? ExtensionEcosystem.fromWireValue(rawEcosystem)
        : defaultEcosystem;
    final rawSha = json['sha256'];
    final rawLanguages = json['languages'];
    final languages = rawLanguages is List
        ? rawLanguages.whereType<String>().toList(growable: false)
        : const <String>[];
    final rawRating = json['contentRating'] ?? json['content_rating'];
    final rawApiFamily = json['apiFamily'] ?? json['api_family'];
    return RunnerCatalogEntry(
      id: id.trim(),
      ecosystem: ecosystem,
      name: name.trim(),
      version: version.trim(),
      downloadUrl: downloadUrl.trim(),
      sha256: rawSha is String ? rawSha.trim().toLowerCase() : '',
      languages: languages,
      contentRating: rawRating is String && rawRating.trim().isNotEmpty
          ? rawRating.trim()
          : 'unknown',
      apiFamily: rawApiFamily is String && rawApiFamily.trim().isNotEmpty
          ? rawApiFamily.trim()
          : null,
    );
  }

  final String id;
  final ExtensionEcosystem ecosystem;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final List<String> languages;
  final String contentRating;
  final String? apiFamily;
}

/// Chapter descriptor returned by `inkarr-runner` for a manga item.
@immutable
final class RunnerChapterEntry {
  const RunnerChapterEntry({
    required this.chapterId,
    required this.sourceOrder,
    this.title,
    this.chapterNumber,
    this.volumeNumber,
    this.language,
    this.scanlators = const <String>[],
    this.url,
    this.context = const <String, Object?>{},
  });

  factory RunnerChapterEntry.fromJson(Map<String, Object?> json) {
    final chapterId = json['chapterId'] ?? json['unitId'] ?? json['id'];
    if (chapterId is! String || chapterId.trim().isEmpty) {
      throw const FormatException('Chapter entry requires chapterId string.');
    }
    final rawOrder = json['sourceOrder'] ?? json['order'];
    final rawNumber = json['chapterNumber'] ?? json['unitNumber'];
    final rawVolume = json['volumeNumber'];
    final rawScanlators = json['scanlators'] ?? json['creators'];
    final rawContext = json['context'];
    return RunnerChapterEntry(
      chapterId: chapterId.trim(),
      sourceOrder: rawOrder is num ? rawOrder.toInt() : 0,
      title: json['title'] is String ? json['title'] as String : null,
      chapterNumber: rawNumber is num ? rawNumber.toDouble() : null,
      volumeNumber: rawVolume is num ? rawVolume.toDouble() : null,
      language: json['language'] is String ? json['language'] as String : null,
      scanlators: rawScanlators is List
          ? rawScanlators.whereType<String>().toList(growable: false)
          : const <String>[],
      url: json['url'] is String ? json['url'] as String : null,
      context: rawContext is Map
          ? Map<String, Object?>.unmodifiable(_stringKeyMap(rawContext))
          : const <String, Object?>{},
    );
  }

  final String chapterId;
  final int sourceOrder;
  final String? title;
  final double? chapterNumber;
  final double? volumeNumber;
  final String? language;
  final List<String> scanlators;
  final String? url;
  final Map<String, Object?> context;
}

/// Item metadata and ordered chapter list returned by `inkarr-runner`.
@immutable
final class RunnerMangaDetail {
  const RunnerMangaDetail({
    required this.detail,
    this.chapters = const <RunnerChapterEntry>[],
    this.context = const <String, Object?>{},
  });

  factory RunnerMangaDetail.fromJson(Map<String, Object?> json) {
    final rawDetail = json['detail'] is Map
        ? _stringKeyMap(json['detail'] as Map)
        : json;
    final rawChapters = json['chapters'] ?? json['units'];
    final chapters = <RunnerChapterEntry>[];
    if (rawChapters is List) {
      for (final rawChapter in rawChapters) {
        if (rawChapter is Map) {
          chapters.add(RunnerChapterEntry.fromJson(_stringKeyMap(rawChapter)));
        }
      }
    }
    final rawContext = json['context'] ?? json['itemContext'];
    return RunnerMangaDetail(
      detail: FulfillmentCatalogDetail.fromJson(rawDetail),
      chapters: List<RunnerChapterEntry>.unmodifiable(chapters),
      context: rawContext is Map
          ? Map<String, Object?>.unmodifiable(_stringKeyMap(rawContext))
          : const <String, Object?>{},
    );
  }

  final FulfillmentCatalogDetail detail;
  final List<RunnerChapterEntry> chapters;
  final Map<String, Object?> context;
}

/// Single manga page returned by `inkarr-runner`'s `getPages` RPC endpoint.
@immutable
final class RunnerPageEntry {
  const RunnerPageEntry({
    required this.index,
    this.imageUrl,
    this.base64Data,
    this.text,
    this.headers = const <String, String>{},
  });

  factory RunnerPageEntry.fromJson(Map<String, Object?> json) {
    final rawIndex = json['index'];
    final rawHeaders = json['headers'];
    final rawImageUrl = json['url'] ?? json['imageUrl'];
    return RunnerPageEntry(
      index: rawIndex is num ? rawIndex.toInt() : 0,
      imageUrl: rawImageUrl is String ? rawImageUrl : null,
      base64Data: json['base64Data'] is String
          ? json['base64Data'] as String
          : null,
      text: json['text'] is String ? json['text'] as String : null,
      headers: <String, String>{
        if (rawHeaders is Map)
          for (final entry in rawHeaders.entries)
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
      },
    );
  }

  final int index;
  final String? imageUrl;
  final String? base64Data;
  final String? text;
  final Map<String, String> headers;
}

/// Authenticated RPC client targeting the isolated `inkarr-runner` container.
final class RunnerRpcClient {
  RunnerRpcClient({
    required String? baseUrl,
    required String? token,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 60),
    int maxResponseBytes = defaultMaxResponseBytes,
  }) : _token = token,
       _redactor = redactor ?? SecretRedactor(),
       _serviceClient = _buildServiceClient(
         baseUrl: baseUrl,
         httpClient: httpClient,
         redactor: redactor,
         timeout: timeout,
         maxResponseBytes: maxResponseBytes,
       ) {
    _redactor.register(token);
  }

  /// Maximum raw page or media payload expected from `inkarr-runner` (`64 MiB`).
  static const int defaultMaxMediaBytes = 64 * 1024 * 1024;

  /// Computes a safe JSON response cap accommodating base64-encoded media plus
  /// envelope overhead.
  static int responseBudgetForMediaBytes(int maxMediaBytes) =>
      ((maxMediaBytes + 2) ~/ 3) * 4 + 65536;

  /// Default RPC response budget matching [defaultMaxMediaBytes] (`~85.4 MiB`).
  static const int defaultMaxResponseBytes =
      ((defaultMaxMediaBytes + 2) ~/ 3) * 4 + 65536;

  final String? _token;
  final SecretRedactor _redactor;
  final InternalHttpClient? _serviceClient;

  /// Returns `true` when both `RUNNER_URL` and `RUNNER_TOKEN` are configured.
  bool get isConfigured =>
      _serviceClient != null && _token != null && _token.isNotEmpty;

  /// Stages a verified extension artifact inside `inkarr-runner`.
  Future<StageArtifactResponse> stageArtifact(
    StageArtifactRequest request,
  ) async {
    final json = await _postJson(const <String>[
      'rpc',
      'v1',
      'artifacts',
      'stage',
    ], request.toJson());
    return StageArtifactResponse.fromJson(json);
  }

  /// Removes a previously staged artifact from `inkarr-runner`.
  Future<void> deleteArtifact(String stagedId) async {
    final client = _requireClient();
    final response = await client.send(
      http.Request(
        'DELETE',
        client.buildUriWithSegments(<String>[
          'rpc',
          'v1',
          'artifacts',
          stagedId,
        ]),
      )..headers.addAll(_headers()),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapError(client, response.statusCode, response.body);
    }
  }

  /// Fetches and parses a multi-ecosystem extension repository index inside the
  /// isolated runner.
  Future<List<RunnerCatalogEntry>> fetchCatalog({
    required ExtensionEcosystem ecosystem,
    required String indexUrl,
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'catalogs', 'fetch'],
      <String, Object?>{
        'ecosystem': ecosystem.wireValue,
        'repositoryUrl': indexUrl,
      },
    );
    final rawEntries = json['entries'] ?? json['extensions'] ?? json['items'];
    if (rawEntries is! List) {
      throw const UpstreamError(
        'Expected "entries" array in inkarr-runner catalog response.',
      );
    }
    final entries = <RunnerCatalogEntry>[];
    for (final rawEntry in rawEntries) {
      if (rawEntry is! Map) {
        continue;
      }
      try {
        entries.add(
          RunnerCatalogEntry.fromJson(
            _stringKeyMap(rawEntry),
            defaultEcosystem: ecosystem,
          ),
        );
      } on FormatException catch (error) {
        throw ValidationError(
          'Malformed catalog entry from inkarr-runner: ${error.message}',
        );
      }
    }
    return entries;
  }

  /// Calls the runner's browse operation for a staged extension.
  Future<List<FulfillmentCatalogItem>> browse({
    required String stagedId,
    String? mode,
    String? query,
    String? cursor,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'browse'],
      <String, Object?>{
        'stagedId': stagedId,
        if (mode != null && mode.isNotEmpty) 'mode': mode,
        if (query != null && query.isNotEmpty) 'query': query,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
        'page': page,
        'limit': limit,
        'settings': settings,
      },
    );
    return _decodeCatalogItems(json);
  }

  /// Calls the runner's search operation for a staged extension.
  Future<List<FulfillmentCatalogItem>> search({
    required String stagedId,
    required String query,
    String? cursor,
    int page = 1,
    int limit = 24,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'search'],
      <String, Object?>{
        'stagedId': stagedId,
        'query': query,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
        'page': page,
        'limit': limit,
        'settings': settings,
      },
    );
    return _decodeCatalogItems(json);
  }

  /// Fetches full manga metadata and chapter list from a staged extension.
  Future<RunnerMangaDetail> getItem({
    required String stagedId,
    required String externalId,
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'item'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'settings': settings,
      },
    );
    try {
      return RunnerMangaDetail.fromJson(json);
    } on FormatException catch (error) {
      throw UpstreamError(
        'Malformed item response from inkarr-runner: ${error.message}',
      );
    }
  }

  /// Fetches ordered page entries (URL or inline base64 image data) for one
  /// chapter from a staged extension.
  Future<List<RunnerPageEntry>> getPages({
    required String stagedId,
    required String externalId,
    required String chapterId,
    String? chapterTitle,
    String? chapterUrl,
    Map<String, Object?> itemContext = const <String, Object?>{},
    Map<String, Object?> chapterContext = const <String, Object?>{},
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final json = await _postJson(
      const <String>['rpc', 'v1', 'sessions', 'pages'],
      <String, Object?>{
        'stagedId': stagedId,
        'externalId': externalId,
        'chapterId': chapterId,
        'chapterTitle': ?chapterTitle,
        'chapterUrl': ?chapterUrl,
        if (itemContext.isNotEmpty) 'itemContext': itemContext,
        if (chapterContext.isNotEmpty) 'chapterContext': chapterContext,
        'settings': settings,
      },
    );
    final rawPages = json['pages'];
    if (rawPages is! List) {
      throw const UpstreamError(
        'Expected "pages" array in inkarr-runner pages response.',
      );
    }
    final pages = <RunnerPageEntry>[];
    for (final rawPage in rawPages) {
      if (rawPage is! Map) {
        continue;
      }
      pages.add(RunnerPageEntry.fromJson(_stringKeyMap(rawPage)));
    }
    return pages;
  }

  /// Fetches remote image/media bytes through the runner's egress-sandboxed
  /// proxy.
  Future<RunnerFetchMediaResponse> fetchMedia(
    RunnerFetchMediaRequest request,
  ) async {
    final json = await _postJson(const <String>[
      'rpc',
      'v1',
      'media',
      'fetch',
    ], request.toJson());
    return RunnerFetchMediaResponse.fromJson(json);
  }

  void close() => _serviceClient?.close();

  InternalHttpClient _requireClient() {
    final client = _serviceClient;
    if (client == null || _token == null || _token.isEmpty) {
      throw const ServiceUnavailableError(
        'Runner RPC client is not configured.',
      );
    }
    return client;
  }

  Map<String, String> _headers() => <String, String>{
    'x-runner-token': _token!,
    'accept': 'application/json',
  };

  Future<Map<String, Object?>> _postJson(
    List<String> segments,
    Map<String, Object?> body,
  ) async {
    final client = _requireClient();
    final request = http.Request('POST', client.buildUriWithSegments(segments))
      ..headers.addAll(_headers())
      ..headers['content-type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode(body);
    final response = await client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _mapError(client, response.statusCode, response.body);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('inkarr-runner returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError(
        'Expected JSON object response from inkarr-runner.',
      );
    }
    return _stringKeyMap(decoded);
  }

  List<FulfillmentCatalogItem> _decodeCatalogItems(Map<String, Object?> json) {
    final rawItems = json['items'];
    if (rawItems is! List) {
      throw const UpstreamError(
        'Expected "items" array in inkarr-runner catalog response.',
      );
    }
    final items = <FulfillmentCatalogItem>[];
    for (final rawItem in rawItems) {
      if (rawItem is! Map) {
        continue;
      }
      items.add(FulfillmentCatalogItem.fromJson(_stringKeyMap(rawItem)));
    }
    return items;
  }

  DomainError _mapError(
    InternalHttpClient client,
    int statusCode,
    String rawBody,
  ) {
    final message = client.formatHttpErrorMessage(statusCode, rawBody);
    return switch (statusCode) {
      400 => ValidationError(message),
      401 => UnauthorizedError(message),
      403 => ForbiddenError(message),
      404 => NotFoundError(message),
      429 => RateLimitError(message),
      503 => ServiceUnavailableError(message),
      _ => UpstreamError(message),
    };
  }

  static InternalHttpClient? _buildServiceClient({
    required String? baseUrl,
    required http.Client? httpClient,
    required SecretRedactor? redactor,
    required Duration timeout,
    required int maxResponseBytes,
  }) {
    if (baseUrl == null || baseUrl.trim().isEmpty) {
      return null;
    }
    return InternalHttpClient(
      baseUrl: baseUrl,
      serviceName: 'inkarr-runner',
      httpClient: httpClient,
      redactor: redactor,
      timeout: timeout,
      maxResponseBytes: maxResponseBytes,
    );
  }
}

Map<String, Object?> _stringKeyMap(Map<Object?, Object?> raw) =>
    <String, Object?>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
