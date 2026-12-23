import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

/// Read-only manga metadata returned by the public AniList GraphQL API.
@immutable
final class AniListMangaMetadata {
  const AniListMangaMetadata({
    required this.id,
    required this.title,
    this.englishTitle,
    this.romajiTitle,
    this.nativeTitle,
    this.description,
    this.authors = const <String>[],
    this.artists = const <String>[],
    this.tags = const <String>[],
    required this.isAdult,
    this.coverImageUrl,
    this.siteUrl,
    this.countryOfOrigin,
    this.chapters,
    this.volumes,
    this.startYear,
  });

  factory AniListMangaMetadata.fromGraphQl(Map<String, Object?> media) {
    final id = media['id'];
    if (id is! num) {
      throw const FormatException('AniList media entry is missing numeric id.');
    }
    final titleMap = media['title'] is Map
        ? media['title'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final english = _cleanString(titleMap['english']);
    final romaji = _cleanString(titleMap['romaji']);
    final native = _cleanString(titleMap['native']);
    final primaryTitle = english ?? romaji ?? native;
    if (primaryTitle == null) {
      throw const FormatException('AniList media entry is missing title.');
    }

    final authors = <String>{};
    final artists = <String>{};
    final staff = media['staff'];
    if (staff is Map && staff['edges'] is List) {
      for (final edge in staff['edges'] as List<Object?>) {
        if (edge is! Map) {
          continue;
        }
        final role = (_cleanString(edge['role']) ?? '').toLowerCase();
        final node = edge['node'];
        if (node is! Map) {
          continue;
        }
        final nameMap = node['name'] is Map
            ? node['name'] as Map<Object?, Object?>
            : const <Object?, Object?>{};
        final name = _cleanString(nameMap['full']);
        if (name == null) {
          continue;
        }
        if (role.contains('art') || role.contains('illust')) {
          artists.add(name);
        }
        if (role.contains('story') ||
            role.contains('author') ||
            role.contains('original creator') ||
            role.isEmpty) {
          authors.add(name);
        }
      }
    }

    final tags = <String>{};
    if (media['genres'] is List) {
      for (final genre in media['genres'] as List<Object?>) {
        final cleaned = _cleanString(genre);
        if (cleaned != null) {
          tags.add(cleaned);
        }
      }
    }
    if (media['tags'] is List) {
      for (final rawTag in media['tags'] as List<Object?>) {
        if (rawTag is Map) {
          final name = _cleanString(rawTag['name']);
          if (name != null) {
            tags.add(name);
          }
        }
      }
    }

    final coverMap = media['coverImage'] is Map
        ? media['coverImage'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final coverUrl =
        _cleanString(coverMap['extraLarge']) ?? _cleanString(coverMap['large']);
    final startDateMap = media['startDate'] is Map
        ? media['startDate'] as Map<Object?, Object?>
        : const <Object?, Object?>{};
    final startYear = startDateMap['year'] is num
        ? (startDateMap['year'] as num).toInt()
        : null;

    return AniListMangaMetadata(
      id: id.toInt(),
      title: primaryTitle,
      englishTitle: english,
      romajiTitle: romaji,
      nativeTitle: native,
      description: _stripHtmlTags(_cleanString(media['description'])),
      authors: authors.toList(growable: false),
      artists: artists.toList(growable: false),
      tags: tags.toList(growable: false),
      isAdult: media['isAdult'] == true,
      coverImageUrl: coverUrl,
      siteUrl: _cleanString(media['siteUrl']),
      countryOfOrigin: _cleanString(media['countryOfOrigin']),
      chapters: media['chapters'] is num
          ? (media['chapters'] as num).toInt()
          : null,
      volumes: media['volumes'] is num
          ? (media['volumes'] as num).toInt()
          : null,
      startYear: startYear,
    );
  }

  final int id;
  final String title;
  final String? englishTitle;
  final String? romajiTitle;
  final String? nativeTitle;
  final String? description;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final bool isAdult;
  final String? coverImageUrl;
  final String? siteUrl;
  final String? countryOfOrigin;
  final int? chapters;
  final int? volumes;
  final int? startYear;

  /// Maps AniList `countryOfOrigin` (`JP`, `KR`, `CN`, `TW`) to ISO 639-1.
  String? get inferredLanguageIso => switch (countryOfOrigin?.toUpperCase()) {
    'JP' => 'ja',
    'KR' => 'ko',
    'CN' || 'TW' => 'zh',
    _ => null,
  };
}

/// Clean read-only AniList GraphQL client for manga search and metadata
/// hydration. Uses [PublicHttpClient] pinned strictly to `graphql.anilist.co`.
final class AniListClient {
  AniListClient({http.Client? httpClient})
    : _httpClient =
          httpClient ??
          PublicHttpClient(
            httpsOnly: true,
            allowedHosts: const <String>{'graphql.anilist.co'},
            maxResponseBytes: 4 * 1024 * 1024,
          ),
      _ownsHttpClient = httpClient == null;

  static final Uri endpointUri = Uri.parse('https://graphql.anilist.co');

  static const String _mediaFields = '''
    id
    isAdult
    siteUrl
    countryOfOrigin
    chapters
    volumes
    description(asHtml: false)
    genres
    startDate { year }
    title { romaji english native }
    coverImage { large extraLarge }
    tags { name }
    staff(perPage: 10) {
      edges {
        role
        node { name { full } }
      }
    }
  ''';

  static const String _searchQuery =
      '''
    query SearchManga(\$search: String!, \$page: Int!, \$perPage: Int!) {
      Page(page: \$page, perPage: \$perPage) {
        media(type: MANGA, search: \$search, sort: SEARCH_MATCH) {
          $_mediaFields
        }
      }
    }
  ''';

  static const String _byIdQuery =
      '''
    query MangaById(\$id: Int!) {
      Media(id: \$id, type: MANGA) {
        $_mediaFields
      }
    }
  ''';

  final http.Client _httpClient;
  final bool _ownsHttpClient;

  /// Searches AniList manga entries matching [query].
  Future<List<AniListMangaMetadata>> searchManga({
    required String query,
    int page = 1,
    int limit = 20,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('AniList search query must not be empty.');
    }
    final data = await _executeGraphQl(_searchQuery, <String, Object?>{
      'search': trimmed,
      'page': page < 1 ? 1 : page,
      'perPage': limit.clamp(1, 50),
    });
    final pageMap = data['Page'];
    if (pageMap is! Map || pageMap['media'] is! List) {
      return const <AniListMangaMetadata>[];
    }
    final results = <AniListMangaMetadata>[];
    for (final rawMedia in pageMap['media'] as List<Object?>) {
      if (rawMedia is Map) {
        results.add(AniListMangaMetadata.fromGraphQl(_stringKeyMap(rawMedia)));
      }
    }
    return results;
  }

  /// Fetches a single AniList manga entry by numeric [id], or `null` if not
  /// found.
  Future<AniListMangaMetadata?> fetchMangaById(int id) async {
    if (id <= 0) {
      throw const ValidationError('AniList ID must be a positive integer.');
    }
    final data = await _executeGraphQl(_byIdQuery, <String, Object?>{'id': id});
    final rawMedia = data['Media'];
    if (rawMedia is! Map) {
      return null;
    }
    return AniListMangaMetadata.fromGraphQl(_stringKeyMap(rawMedia));
  }

  Future<Map<String, Object?>> _executeGraphQl(
    String query,
    Map<String, Object?> variables,
  ) async {
    final http.Response response;
    try {
      response = await _httpClient.post(
        endpointUri,
        headers: const <String, String>{
          'content-type': 'application/json; charset=utf-8',
          'accept': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'query': query,
          'variables': variables,
        }),
      );
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError('AniList GraphQL request failed: $error');
    }
    if (response.statusCode == 404) {
      return const <String, Object?>{};
    }
    if (response.statusCode == 429) {
      throw const RateLimitError('AniList API rate limit exceeded.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'AniList GraphQL returned HTTP ${response.statusCode}.',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const UpstreamError('AniList GraphQL returned invalid JSON.');
    }
    if (decoded is! Map) {
      throw const UpstreamError('Unexpected AniList GraphQL response shape.');
    }
    final errors = decoded['errors'];
    if (errors is List && errors.isNotEmpty) {
      final firstMessage = errors.first is Map
          ? (errors.first as Map)['message']?.toString() ?? 'Unknown error'
          : errors.first.toString();
      if (firstMessage.toLowerCase().contains('not found')) {
        return const <String, Object?>{};
      }
      throw UpstreamError('AniList GraphQL error: $firstMessage');
    }
    final data = decoded['data'];
    if (data is! Map) {
      return const <String, Object?>{};
    }
    return _stringKeyMap(data);
  }

  void close() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }
}

String? _cleanString(Object? raw) {
  if (raw is! String) {
    return null;
  }
  final trimmed = raw.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _stripHtmlTags(String? raw) {
  if (raw == null) {
    return null;
  }
  final withoutTags = raw
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .trim();
  return withoutTags.isEmpty ? null : withoutTags;
}

Map<String, Object?> _stringKeyMap(Map<Object?, Object?> raw) =>
    <String, Object?>{
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
