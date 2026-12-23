import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final RegExp _digitsOnly = RegExp(r'^\d+$');
final RegExp _whitespacePattern = RegExp(r'\s');

/// Minimal HTTP helper for internal homelab services (runner, Komga, webhook
/// targets) built on `NoRedirectHttpClient`.
final class InternalHttpClient {
  InternalHttpClient({
    required String baseUrl,
    required this.serviceName,
    http.Client? httpClient,
    SecretRedactor? redactor,
    Duration timeout = const Duration(seconds: 30),
    int maxResponseBytes = defaultMaxResponseBytes,
  }) : baseUri = _normalizeBaseUri(baseUrl),
       httpClient =
           httpClient ??
           NoRedirectHttpClient(
             maxResponseBytes: maxResponseBytes,
             timeout: timeout,
           ),
       _ownsClient = httpClient == null,
       redactor = redactor ?? SecretRedactor();

  static const int defaultMaxResponseBytes = 10 * 1024 * 1024;

  final Uri baseUri;
  final String serviceName;
  final http.Client httpClient;
  final bool _ownsClient;
  final SecretRedactor redactor;

  /// Resolves [apiPath] relative to [baseUri]'s path prefix.
  Uri buildUri(String apiPath, {Map<String, Object>? queryParameters}) {
    final basePath = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return baseUri.replace(
      path: '$basePath$apiPath',
      queryParameters: queryParameters == null || queryParameters.isEmpty
          ? null
          : queryParameters,
    );
  }

  /// Joins [baseUri]'s path segments with raw [segments] encoded once each.
  Uri buildUriWithSegments(
    List<String> segments, {
    Map<String, Object?>? queryParameters,
  }) {
    for (final segment in segments) {
      if (segment.isEmpty ||
          segment == '.' ||
          segment == '..' ||
          _containsControlCharacters(segment)) {
        throw ValidationError('Invalid path segment for $serviceName request.');
      }
    }
    final normalizedSegments = <String>[
      ...baseUri.pathSegments.where((segment) => segment.isNotEmpty),
      ...segments,
    ];
    final encodedPath = normalizedSegments.isEmpty
        ? '/'
        : '/${normalizedSegments.map(Uri.encodeComponent).join('/')}';
    Map<String, Object>? filteredQuery;
    if (queryParameters != null && queryParameters.isNotEmpty) {
      final nonNullEntries = <String, Object>{
        for (final entry in queryParameters.entries)
          if (entry.value != null) entry.key: entry.value!,
      };
      if (nonNullEntries.isNotEmpty) {
        filteredQuery = nonNullEntries;
      }
    }
    return baseUri.replace(path: encodedPath, queryParameters: filteredQuery);
  }

  /// Sends [request], converting transport failures into redacted [UpstreamError].
  Future<http.Response> send(http.BaseRequest request) async {
    try {
      final streamed = await httpClient.send(request);
      return await http.Response.fromStream(streamed);
    } on DomainError {
      rethrow;
    } catch (error) {
      throw UpstreamError(
        '$serviceName request failed: ${redactor.redactString(error.toString())}',
      );
    }
  }

  /// Builds a redacted HTTP error summary string.
  String formatHttpErrorMessage(int statusCode, String rawBody) {
    final safeBody = redactor.redactString(rawBody).trim();
    return safeBody.isEmpty
        ? 'HTTP $statusCode from $serviceName.'
        : 'HTTP $statusCode from $serviceName: $safeBody';
  }

  void close() {
    if (_ownsClient) {
      httpClient.close();
    }
  }

  static Uri _normalizeBaseUri(String rawBaseUrl) {
    if (rawBaseUrl.isEmpty ||
        _containsControlCharacters(rawBaseUrl) ||
        rawBaseUrl.contains(r'\')) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL.',
      );
    }
    final trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty || _whitespacePattern.hasMatch(trimmed)) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL without whitespace.',
      );
    }
    final schemeSeparator = trimmed.indexOf('://');
    if (schemeSeparator < 0) {
      throw ArgumentError.value(rawBaseUrl, 'baseUrl', 'Missing URL scheme.');
    }
    final authorityStart = schemeSeparator + 3;
    var authorityEnd = trimmed.length;
    for (final delimiter in const <String>['/', '?', '#']) {
      final index = trimmed.indexOf(delimiter, authorityStart);
      if (index >= 0 && index < authorityEnd) {
        authorityEnd = index;
      }
    }
    final authority = trimmed.substring(authorityStart, authorityEnd);
    if (authority.isEmpty ||
        authority.contains('@') ||
        !_hasValidOptionalPort(authority)) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must not contain userinfo or malformed ports.',
      );
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null ||
        !parsed.hasScheme ||
        !parsed.hasAuthority ||
        parsed.userInfo.isNotEmpty ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      throw ArgumentError.value(
        rawBaseUrl,
        'baseUrl',
        'Must be a valid http:// or https:// URL.',
      );
    }
    return parsed;
  }

  static bool _hasValidOptionalPort(String authority) {
    if (authority.startsWith('[')) {
      final closeBracket = authority.indexOf(']');
      if (closeBracket < 0) {
        return false;
      }
      final remainder = authority.substring(closeBracket + 1);
      if (remainder.isEmpty) {
        return true;
      }
      return remainder.startsWith(':') && _isValidPort(remainder.substring(1));
    }
    final colonIndex = authority.indexOf(':');
    if (colonIndex < 0) {
      return true;
    }
    if (authority.indexOf(':', colonIndex + 1) >= 0) {
      return false;
    }
    return _isValidPort(authority.substring(colonIndex + 1));
  }

  static bool _isValidPort(String raw) {
    if (raw.isEmpty || !_digitsOnly.hasMatch(raw)) {
      return false;
    }
    final port = int.tryParse(raw);
    return port != null && port >= 1 && port <= 65535;
  }

  static bool _containsControlCharacters(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit == 0x7F) {
        return true;
      }
    }
    return false;
  }
}
