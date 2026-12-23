import 'dart:async';
import 'dart:io';

import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final RegExp _hostLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);
final RegExp _whitespacePattern = RegExp(r'\s');
final RegExp _safeIdentifierPattern = RegExp(
  r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$',
);
final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
const List<String> _reservedInternalDomains = <String>[
  'localhost',
  'local',
  'internal',
  'home.arpa',
];

/// Returns `true` when [value] contains any ASCII control character.
bool containsControlCharacters(String value) {
  for (var index = 0; index < value.length; index++) {
    final codeUnit = value.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      return true;
    }
  }
  return false;
}

/// Returns `true` when [domain] is single-label or matches a reserved internal
/// domain (`localhost`, `.local`, `.internal`, `.home.arpa`).
bool isReservedOrSingleLabelDomain(String domain) {
  final normalized = domain.endsWith('.')
      ? domain.substring(0, domain.length - 1).toLowerCase()
      : domain.toLowerCase();
  if (normalized.isEmpty) {
    return true;
  }
  for (final reserved in _reservedInternalDomains) {
    if (normalized == reserved || normalized.endsWith('.$reserved')) {
      return true;
    }
  }
  return !normalized.contains('.');
}

/// Validates and normalizes an extension or media request host allowlist.
///
/// Rejects empty lists, blank entries, bare `*` wildcards, malformed wildcard
/// patterns, trailing/leading dots, control characters, whitespace, path
/// separators, single-label names, reserved internal domains, and non-public
/// IP literals. Preserves exact hosts and `*.example.com` subdomain patterns.
List<String> normalizeAllowedHosts(List<String> rawHosts) {
  if (rawHosts.isEmpty) {
    throw const ValidationError('allowedHosts must not be empty.');
  }

  final normalized = <String>[];
  final seen = <String>{};
  for (final rawHost in rawHosts) {
    final candidate = _normalizeAllowedHostEntry(rawHost);
    if (seen.add(candidate)) {
      normalized.add(candidate);
    }
  }
  return List<String>.unmodifiable(normalized);
}

String _normalizeAllowedHostEntry(String rawEntry) {
  var entry = rawEntry.trim().toLowerCase();
  if (entry.isEmpty || _whitespacePattern.hasMatch(entry)) {
    throw ValidationError('Invalid allowedHosts entry: "$rawEntry".');
  }
  if (containsControlCharacters(entry) ||
      entry.contains('/') ||
      entry.contains(r'\') ||
      entry.contains('@') ||
      entry.contains(':')) {
    throw ValidationError('Invalid allowedHosts entry: "$rawEntry".');
  }
  if (entry.endsWith('.')) {
    entry = entry.substring(0, entry.length - 1);
  }
  if (entry.isEmpty || entry == '*') {
    throw ValidationError('Bare wildcard "*" is forbidden in allowedHosts.');
  }

  if (entry.startsWith('*.')) {
    final baseDomain = entry.substring(2);
    if (baseDomain.isEmpty ||
        baseDomain.contains('*') ||
        !_isValidDomainName(baseDomain) ||
        parseIpAddress(baseDomain) != null) {
      throw ValidationError('Invalid wildcard host pattern: "$rawEntry".');
    }
    return '*.$baseDomain';
  }

  if (entry.contains('*')) {
    throw ValidationError('Invalid wildcard host pattern: "$rawEntry".');
  }

  final ipAddress = parseIpAddress(entry);
  if (ipAddress != null) {
    if (!isPublicIpAddress(ipAddress)) {
      throw ValidationError(
        'Non-public IP literal is forbidden in allowedHosts: "$rawEntry".',
      );
    }
    return ipAddress.address.toLowerCase();
  }
  if (!_isValidDomainName(entry)) {
    throw ValidationError('Invalid host entry in allowedHosts: "$rawEntry".');
  }
  return entry;
}

/// Returns `true` when [host] is explicitly allowed by [allowedHosts].
///
/// Supports exact matches and `*.example.com` subdomain wildcards. Never
/// matches bare `*`, never matches sibling suffix spoofs like `notexample.com`,
/// and never matches IP literals against wildcard patterns.
bool hostAllowed(String host, List<String> allowedHosts) {
  if (allowedHosts.isEmpty) {
    return false;
  }

  var normalizedHost = host.trim().toLowerCase();
  if (normalizedHost.isEmpty ||
      containsControlCharacters(normalizedHost) ||
      _whitespacePattern.hasMatch(normalizedHost)) {
    return false;
  }
  if (normalizedHost.startsWith('[') && normalizedHost.endsWith(']')) {
    normalizedHost = normalizedHost.substring(1, normalizedHost.length - 1);
  }
  if (normalizedHost.endsWith('.')) {
    normalizedHost = normalizedHost.substring(0, normalizedHost.length - 1);
  }
  if (normalizedHost.isEmpty) {
    return false;
  }

  final hostIp = parseIpAddress(normalizedHost);
  if (hostIp != null) {
    final canonicalIp = hostIp.address.toLowerCase();
    return allowedHosts.any((rawEntry) {
      final entry = rawEntry.trim().toLowerCase();
      if (entry.isEmpty || entry == '*' || entry.startsWith('*.')) {
        return false;
      }
      final entryIp = parseIpAddress(entry);
      return entryIp != null && entryIp.address.toLowerCase() == canonicalIp;
    });
  }

  for (final rawEntry in allowedHosts) {
    var entry = rawEntry.trim().toLowerCase();
    if (entry.endsWith('.')) {
      entry = entry.substring(0, entry.length - 1);
    }
    if (entry.isEmpty || entry == '*') {
      continue;
    }
    if (entry.startsWith('*.')) {
      final suffixDomain = entry.substring(2);
      if (suffixDomain.isEmpty ||
          suffixDomain.contains('*') ||
          parseIpAddress(suffixDomain) != null) {
        continue;
      }
      if (normalizedHost.endsWith('.$suffixDomain') &&
          normalizedHost.length > suffixDomain.length + 1) {
        return true;
      }
      continue;
    }
    if (entry.contains('*')) {
      continue;
    }
    if (normalizedHost == entry) {
      return true;
    }
  }
  return false;
}

/// Validates [rawUrl] against public HTTP(S) policy, rejecting single-label
/// hostnames, reserved internal domains, and non-public IP literals.
Uri validatePublicHttpUrlWithDomainPolicy(String rawUrl) {
  final parsed = validatePublicHttpUrl(rawUrl);
  if (parsed == null) {
    throw const ForbiddenError(
      'Request URL is blocked by outbound public URL policy.',
    );
  }
  if (parseIpAddress(parsed.host) == null &&
      !_isValidDomainName(parsed.host.toLowerCase())) {
    throw ForbiddenError(
      'Host "${parsed.host}" is blocked by internal domain policy.',
    );
  }
  return parsed;
}

/// Validates [rawUrl] against both public HTTP(S) domain policy and
/// [allowedHosts].
Uri validateAllowedPublicHttpUrl(
  String rawUrl, {
  required List<String> allowedHosts,
}) {
  if (allowedHosts.isEmpty) {
    throw const ForbiddenError('Outbound request blocked: empty allowedHosts.');
  }
  final parsed = validatePublicHttpUrlWithDomainPolicy(rawUrl);
  if (!hostAllowed(parsed.host, allowedHosts)) {
    throw ForbiddenError(
      'Host "${parsed.host}" is not permitted by allowedHosts.',
    );
  }
  return parsed;
}

/// Resolves [host] via DNS (or parses an IP literal) and fails closed if any
/// resulting address is non-public or if [host] is single-label or reserved.
///
/// Returns the verified list of resolved [InternetAddress] instances.
Future<List<InternetAddress>> assertPublicHostResolution(
  String host, {
  DnsLookup? dnsLookup,
  Duration timeout = const Duration(seconds: 10),
  String label = 'Outbound host',
}) async {
  var normalized = host.trim();
  if (normalized.isEmpty ||
      containsControlCharacters(normalized) ||
      _whitespacePattern.hasMatch(normalized)) {
    throw ForbiddenError('$label "$host" is invalid.');
  }
  if (normalized.startsWith('[') && normalized.endsWith(']')) {
    normalized = normalized.substring(1, normalized.length - 1);
  }
  final literalAddress = parseIpAddress(normalized);
  if (literalAddress != null) {
    if (!isPublicIpAddress(literalAddress)) {
      throw ForbiddenError('$label "$host" is blocked: non-public IP address.');
    }
    return <InternetAddress>[unwrapIpv4MappedAddress(literalAddress)];
  }
  if (isReservedOrSingleLabelDomain(normalized)) {
    throw ForbiddenError(
      '$label "$host" is blocked by internal domain policy.',
    );
  }

  final resolver = dnsLookup ?? InternetAddress.lookup;
  final List<InternetAddress> addresses;
  try {
    addresses = await resolver(normalized).timeout(timeout);
  } on TimeoutException {
    throw const UpstreamError('Outbound DNS lookup timed out.');
  } on SocketException catch (error) {
    throw ForbiddenError(
      'DNS resolution failed for "$normalized": ${error.message}',
    );
  }
  if (addresses.isEmpty) {
    throw ForbiddenError('DNS resolution returned no addresses for "$host".');
  }
  final unwrapped = <InternetAddress>[];
  for (final address in addresses) {
    if (!isPublicIpAddress(address)) {
      throw ForbiddenError(
        '$label "$host" resolved to a non-public IP address.',
      );
    }
    unwrapped.add(unwrapIpv4MappedAddress(address));
  }
  return unwrapped;
}

/// Validates an identifier used for staged artifacts or extension metadata.
String validateSafeIdentifier(String rawId, {required String fieldName}) {
  final value = rawId.trim();
  if (!_safeIdentifierPattern.hasMatch(value) || value.contains('..')) {
    throw ValidationError('Invalid $fieldName: "$rawId".');
  }
  return value;
}

/// Validates a relative path inside an archive or staged tree.
///
/// Rejects empty paths, null bytes, control characters, backslashes, leading
/// `/`, Windows drive prefixes, `..` traversal segments, `.` segments, and
/// empty interior segments.
String validateStrictRelativePath(
  String rawPath, {
  bool allowTrailingSlash = false,
}) {
  if (rawPath.isEmpty || containsControlCharacters(rawPath)) {
    throw ForbiddenError('Invalid relative path: "$rawPath".');
  }
  if (rawPath.contains(r'\')) {
    throw ForbiddenError('Backslashes are forbidden in path: "$rawPath".');
  }
  if (rawPath.startsWith('/') || _windowsDrivePrefix.hasMatch(rawPath)) {
    throw ForbiddenError('Absolute paths are forbidden: "$rawPath".');
  }

  var candidate = rawPath;
  if (allowTrailingSlash && candidate.endsWith('/')) {
    candidate = candidate.substring(0, candidate.length - 1);
    if (candidate.isEmpty) {
      throw ForbiddenError('Invalid empty relative path: "$rawPath".');
    }
  }

  final segments = candidate.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ForbiddenError('Unsafe path segment in: "$rawPath".');
    }
  }
  return candidate;
}

/// Validates a single filename with no directory separators or traversal.
String validateStrictFilename(String rawFilename) {
  final validated = validateStrictRelativePath(rawFilename);
  if (validated.contains('/')) {
    throw ForbiddenError(
      'Filename must not contain separators: "$rawFilename".',
    );
  }
  return validated;
}

/// Validates an optional outbound HTTP(S) proxy URI configured via
/// `JP_PROXY_URL`. Rejects non-HTTP(S) schemes, control characters,
/// single-label/reserved internal hostnames, and non-public IP literals.
Uri validateProxyUri(String rawProxyUrl) {
  final parsed = Uri.tryParse(rawProxyUrl.trim());
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
    throw const ValidationError('JP_PROXY_URL must be a valid HTTP(S) URL.');
  }
  final scheme = parsed.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    throw const ValidationError('JP_PROXY_URL must use http or https scheme.');
  }
  if (containsControlCharacters(rawProxyUrl)) {
    throw const ValidationError(
      'JP_PROXY_URL must not contain control characters.',
    );
  }
  final literalIp = parseIpAddress(parsed.host);
  if (literalIp != null) {
    if (!isPublicIpAddress(literalIp)) {
      throw const ForbiddenError(
        'JP_PROXY_URL must not target a non-public IP address.',
      );
    }
  } else if (!_isValidDomainName(
    parsed.host.endsWith('.')
        ? parsed.host.substring(0, parsed.host.length - 1).toLowerCase()
        : parsed.host.toLowerCase(),
  )) {
    throw ForbiddenError(
      'JP_PROXY_URL host "${parsed.host}" is blocked by internal domain policy.',
    );
  }
  return parsed;
}

bool _isValidDomainName(String domain) {
  if (domain.length > 253 ||
      domain.startsWith('.') ||
      domain.endsWith('.') ||
      domain.contains('..')) {
    return false;
  }
  final labels = domain.split('.');
  if (labels.length < 2) {
    return false;
  }
  if (!labels.every(_hostLabelPattern.hasMatch)) {
    return false;
  }
  return !isReservedOrSingleLabelDomain(domain);
}

/// Returns whether a POSIX [stMode] identifies a symbolic link.
bool isUnixSymlinkMode(int stMode) => (stMode & 0xF000) == 0xA000;

/// Returns whether a POSIX [stMode] identifies a non-regular special file.
bool isUnsupportedUnixFileMode(int stMode) {
  final fileType = stMode & 0xF000;
  return fileType != 0 && fileType != 0x8000 && fileType != 0x4000;
}

/// Formats a `host:port` authority from a validated proxy [Uri].
String formatProxyAuthority(Uri proxyUri) {
  final port = proxyUri.hasPort
      ? proxyUri.port
      : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
  final host = proxyUri.host.contains(':')
      ? '[${proxyUri.host}]'
      : proxyUri.host;
  return '$host:$port';
}

/// Converts a decoded JSON map into a `Map<String, Object?>` recursively,
/// rejecting non-string keys.
Map<String, Object?> requireStringKeyMap(Object? raw, String fieldName) {
  if (raw is! Map) {
    throw FormatException('Expected object for "$fieldName".');
  }
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw FormatException('Expected string key in "$fieldName".');
    }
    result[key] = _normalizeJsonValue(entry.value, '$fieldName.$key');
  }
  return result;
}

Object? _normalizeJsonValue(Object? value, String path) {
  if (value == null || value is bool || value is int || value is String) {
    return value;
  }
  if (value is double) {
    if (value.isFinite &&
        value.truncateToDouble() == value &&
        value >= -9007199254740991.0 &&
        value <= 9007199254740991.0) {
      return value.toInt();
    }
    return value;
  }
  if (value is List) {
    return value
        .map((item) => _normalizeJsonValue(item, path))
        .toList(growable: false);
  }
  if (value is Map) {
    return requireStringKeyMap(value, path);
  }
  throw FormatException('Unsupported non-JSON value at "$path".');
}

/// Converts a header map while rejecting CR/LF/control characters.
Map<String, String> sanitizeHttpHeaders(
  Object? rawHeaders, {
  String fieldName = 'headers',
}) {
  if (rawHeaders == null) {
    return const <String, String>{};
  }
  if (rawHeaders is! Map) {
    throw ValidationError('Expected object for "$fieldName".');
  }
  final result = <String, String>{};
  for (final entry in rawHeaders.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value is! String) {
      throw ValidationError('Header names and values must be strings.');
    }
    final trimmedKey = key.trim();
    if (trimmedKey.isEmpty ||
        containsControlCharacters(trimmedKey) ||
        _whitespacePattern.hasMatch(trimmedKey) ||
        trimmedKey.contains(':')) {
      throw ValidationError('Invalid HTTP header name: "$trimmedKey".');
    }
    if (containsControlCharacters(value)) {
      throw ValidationError(
        'Invalid control character in HTTP header "$trimmedKey".',
      );
    }
    result[trimmedKey] = value;
  }
  return result;
}

/// Returns the canonical lowercase origin or `null` when invalid.
String? canonicalOrigin(Uri uri) => normalizeOrigin(uri.toString());

/// Returns whether [host] is a literal IP address string.
bool isIpLiteral(String host) => parseIpAddress(host) != null;

/// Returns whether [statusCode] is an HTTP redirect status.
bool isHttpRedirectStatus(int statusCode) =>
    statusCode == HttpStatus.movedPermanently ||
    statusCode == HttpStatus.found ||
    statusCode == HttpStatus.seeOther ||
    statusCode == HttpStatus.temporaryRedirect ||
    statusCode == HttpStatus.permanentRedirect;
