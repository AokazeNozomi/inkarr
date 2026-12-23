import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

const List<String> _reservedInternalDomains = <String>[
  'localhost',
  'local',
  'internal',
  'home.arpa',
];

final RegExp _allowedHostLabelPattern = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
);

bool _isReservedOrSingleLabelDomain(String domain) {
  var normalized = domain.trim().toLowerCase();
  while (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.isEmpty) {
    return true;
  }
  for (final reserved in _reservedInternalDomains) {
    if (normalized == reserved || normalized.endsWith('.$reserved')) {
      return true;
    }
  }
  return normalized.split('.').length < 2;
}

bool _isValidPublicDomainName(String domain) {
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
  if (!labels.every(_allowedHostLabelPattern.hasMatch)) {
    return false;
  }
  return !_isReservedOrSingleLabelDomain(domain);
}

/// Validates that [rawUrl] is a strictly formed public HTTP(S) URL whose host
/// is either a globally routable IP literal or a multi-label non-reserved
/// domain name.
///
/// Rejects single-label hostnames and reserved internal domains (`localhost`,
/// `local`, `internal`, `home.arpa`, and any subdomain thereof).
Uri? validateStrictPublicHttpUrl(String rawUrl, {bool httpsOnly = false}) {
  final validated = validatePublicHttpUrl(rawUrl, httpsOnly: httpsOnly);
  if (validated == null) {
    return null;
  }
  final ipAddress = parseIpAddress(validated.host);
  if (ipAddress != null) {
    return isPublicIpAddress(ipAddress) ? validated : null;
  }
  if (_isReservedOrSingleLabelDomain(validated.host)) {
    return null;
  }
  return validated;
}

/// Canonicalizes a host allowlist (trimmed, lowercase, trailing dot removed,
/// deduplicated, sorted), rejecting single-label hostnames, reserved internal
/// domains, bare `*`, malformed wildcards, and non-public IP literals.
List<String> canonicalizeAllowedHosts(Iterable<String> rawHosts) {
  final unique = <String>{};
  for (final rawHost in rawHosts) {
    var normalized = rawHost.trim().toLowerCase();
    while (normalized.endsWith('.')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.isEmpty) {
      continue;
    }
    if (normalized == '*') {
      throw const ValidationError(
        'Bare wildcard "*" is forbidden in allowedHosts.',
      );
    }
    if (normalized.startsWith('*.')) {
      final baseDomain = normalized.substring(2);
      if (baseDomain.isEmpty ||
          baseDomain.contains('*') ||
          parseIpAddress(baseDomain) != null ||
          !_isValidPublicDomainName(baseDomain)) {
        throw ValidationError('Invalid wildcard host entry: "$rawHost".');
      }
      unique.add('*.$baseDomain');
      continue;
    }
    if (normalized.contains('*')) {
      throw ValidationError('Invalid wildcard host entry: "$rawHost".');
    }
    final ipAddress = parseIpAddress(normalized);
    if (ipAddress != null) {
      if (!isPublicIpAddress(ipAddress)) {
        throw ValidationError(
          'Non-public IP literal is forbidden in allowedHosts: "$rawHost".',
        );
      }
      unique.add(ipAddress.address.toLowerCase());
      continue;
    }
    if (!_isValidPublicDomainName(normalized)) {
      throw ValidationError(
        'Disallowed host entry in allowedHosts: "$rawHost".',
      );
    }
    unique.add(normalized);
  }
  final sorted = unique.toList(growable: false)..sort();
  return List<String>.unmodifiable(sorted);
}

/// Supported external manga/comics extension ecosystems loaded via `unisource`
/// inside `inkarr-runner`.
enum ExtensionEcosystem {
  aidoku('aidoku', '.aix'),
  paperback('paperback', '.zip'),
  mangayomi('mangayomi', '.js'),
  tachi('tachi', '.apk');

  const ExtensionEcosystem(this.wireValue, this.artifactExtension);

  final String wireValue;
  final String artifactExtension;

  /// Parses a wire-format ecosystem identifier, throwing [FormatException] on
  /// unknown values.
  static ExtensionEcosystem fromWireValue(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final ecosystem in ExtensionEcosystem.values) {
      if (ecosystem.wireValue == normalized) {
        return ecosystem;
      }
    }
    throw FormatException('Unknown ExtensionEcosystem: "$raw".');
  }
}

/// TrustGate lifecycle state for an installed extension artifact.
enum ExtensionStatus {
  pendingApproval('pending_approval'),
  approved('approved'),
  digestChanged('digest_changed'),
  disabled('disabled');

  const ExtensionStatus(this.wireValue);

  final String wireValue;

  static ExtensionStatus fromWireValue(String raw) {
    for (final status in ExtensionStatus.values) {
      if (status.wireValue == raw) {
        return status;
      }
    }
    throw FormatException('Unknown ExtensionStatus: "$raw".');
  }
}

/// Persisted single local admin credential record.
@immutable
final class AdminAccount {
  const AdminAccount({
    required this.username,
    required this.passwordHash,
    required this.createdAt,
    required this.updatedAt,
  });

  final String username;
  final String passwordHash;
  final String createdAt;
  final String updatedAt;
}

/// Persisted hashed browser session record.
@immutable
final class AdminSession {
  const AdminSession({
    required this.tokenHash,
    required this.username,
    required this.expiresAt,
    required this.createdAt,
  });

  final String tokenHash;
  final String username;
  final DateTime expiresAt;
  final String createdAt;
}

/// Configured external multi-ecosystem extension repository.
@immutable
final class ExtensionRepository {
  const ExtensionRepository({
    required this.id,
    required this.name,
    required this.ecosystem,
    required this.indexUrl,
    required this.enabled,
    this.lastSyncedAt,
    required this.createdAt,
  });

  final String id;
  final String name;
  final ExtensionEcosystem ecosystem;
  final String indexUrl;
  final bool enabled;
  final String? lastSyncedAt;
  final String createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'ecosystem': ecosystem.wireValue,
    'indexUrl': indexUrl,
    'enabled': enabled,
    if (lastSyncedAt != null) 'lastSyncedAt': lastSyncedAt,
    'createdAt': createdAt,
  };
}

/// Sentinel substituted in serialized API responses for non-empty secret-like
/// per-extension setting values.
const String redactedSettingSentinel = '[REDACTED]';

/// Returns `true` when [key] matches a credential, token, or cookie naming
/// pattern (`secret`, `password`, `apikey`, `api_key`, `token`, `cookie`).
bool isSecretLikeSettingKey(String key) {
  final lower = key.toLowerCase();
  return lower.contains('secret') ||
      lower.contains('password') ||
      lower.contains('apikey') ||
      lower.contains('api_key') ||
      lower.contains('token') ||
      lower.contains('cookie');
}

Map<String, Object?> _redactSecretSettings(Map<String, Object?> settings) {
  if (settings.isEmpty) {
    return settings;
  }
  return <String, Object?>{
    for (final entry in settings.entries)
      entry.key:
          isSecretLikeSettingKey(entry.key) &&
              entry.value != null &&
              (entry.value is! String || (entry.value as String).isNotEmpty)
          ? redactedSettingSentinel
          : entry.value,
  };
}

/// Discovered or installed extension governed by the SHA-256 TrustGate.
@immutable
final class InstalledExtension {
  const InstalledExtension({
    required this.id,
    required this.repoId,
    required this.ecosystem,
    required this.name,
    required this.version,
    required this.downloadUrl,
    required this.sha256,
    this.approvedSha256,
    required this.status,
    required this.languages,
    required this.contentRating,
    this.apiFamily,
    required this.settings,
    this.artifactPath,
    required this.updatedAt,
  });

  final String id;
  final String repoId;
  final ExtensionEcosystem ecosystem;
  final String name;
  final String version;
  final String downloadUrl;
  final String sha256;
  final String? approvedSha256;
  final ExtensionStatus status;
  final List<String> languages;
  final String contentRating;
  final String? apiFamily;
  final Map<String, Object?> settings;
  final String? artifactPath;
  final String updatedAt;

  /// Returns `true` only when approved with a non-empty digest matching the
  /// current manifest digest.
  bool get isApprovedAndMatched =>
      status == ExtensionStatus.approved &&
      approvedSha256 != null &&
      approvedSha256!.isNotEmpty &&
      approvedSha256 == sha256;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'repoId': repoId,
    'ecosystem': ecosystem.wireValue,
    'name': name,
    'version': version,
    'downloadUrl': downloadUrl,
    'sha256': sha256,
    if (approvedSha256 != null) 'approvedSha256': approvedSha256,
    'status': status.wireValue,
    'languages': languages,
    'contentRating': contentRating,
    if (apiFamily != null) 'apiFamily': apiFamily,
    'settings': _redactSecretSettings(settings),
    'installed': artifactPath != null && artifactPath!.isNotEmpty,
    'updatedAt': updatedAt,
  };
}

/// Promoted manga, comic, or doujinshi library record.
@immutable
final class MangaWorkRecord {
  const MangaWorkRecord({
    required this.externalId,
    required this.providerId,
    required this.canonicalIds,
    required this.title,
    this.subtitle,
    required this.authors,
    required this.artists,
    required this.tags,
    this.language,
    required this.isAdult,
    required this.relativePath,
    required this.pageCount,
    required this.chapterCount,
    this.komgaBookId,
    this.komgaSeriesId,
    this.hydratedSource,
    this.hydratedExternalId,
    required this.updatedAt,
  });

  final String externalId;
  final String providerId;
  final Map<String, String> canonicalIds;
  final String title;
  final String? subtitle;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final String? language;
  final bool isAdult;
  final String relativePath;
  final int pageCount;
  final int chapterCount;
  final String? komgaBookId;
  final String? komgaSeriesId;
  final String? hydratedSource;
  final String? hydratedExternalId;
  final String updatedAt;

  MangaWorkRecord copyWith({
    Map<String, String>? canonicalIds,
    String? title,
    String? subtitle,
    List<String>? authors,
    List<String>? artists,
    List<String>? tags,
    String? language,
    bool? isAdult,
    String? relativePath,
    int? pageCount,
    int? chapterCount,
    String? komgaBookId,
    String? komgaSeriesId,
    String? hydratedSource,
    String? hydratedExternalId,
    String? updatedAt,
  }) => MangaWorkRecord(
    externalId: externalId,
    providerId: providerId,
    canonicalIds: canonicalIds ?? this.canonicalIds,
    title: title ?? this.title,
    subtitle: subtitle ?? this.subtitle,
    authors: authors ?? this.authors,
    artists: artists ?? this.artists,
    tags: tags ?? this.tags,
    language: language ?? this.language,
    isAdult: isAdult ?? this.isAdult,
    relativePath: relativePath ?? this.relativePath,
    pageCount: pageCount ?? this.pageCount,
    chapterCount: chapterCount ?? this.chapterCount,
    komgaBookId: komgaBookId ?? this.komgaBookId,
    komgaSeriesId: komgaSeriesId ?? this.komgaSeriesId,
    hydratedSource: hydratedSource ?? this.hydratedSource,
    hydratedExternalId: hydratedExternalId ?? this.hydratedExternalId,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  /// Converts this record to the Fulfillment Protocol v1 library DTO.
  FulfillmentLibraryItem toFulfillmentLibraryItem({
    Map<String, Object?> extraCapabilitiesState = const <String, Object?>{},
  }) {
    final mergedCanonicalIds = <String, String>{
      providerId: externalId,
      ...canonicalIds,
    };
    final mediaServerHint = komgaSeriesId != null && komgaSeriesId!.isNotEmpty
        ? 'komga:series:$komgaSeriesId'
        : (komgaBookId != null && komgaBookId!.isNotEmpty
              ? 'komga:book:$komgaBookId'
              : 'komga');
    return FulfillmentLibraryItem(
      externalId: externalId,
      providerId: providerId,
      canonicalIds: mergedCanonicalIds,
      title: title,
      subtitle: subtitle,
      isAdult: isAdult,
      mediaServerHint: mediaServerHint,
      capabilitiesState: <String, Object?>{
        'hasComicInfo': true,
        'format': 'cbz',
        'authors': authors,
        'artists': artists,
        'tags': tags,
        if (language != null) 'language': language,
        'relativePath': relativePath,
        'pageCount': pageCount,
        'chapterCount': chapterCount,
        if (komgaBookId != null) 'komgaBookId': komgaBookId,
        if (komgaSeriesId != null) 'komgaSeriesId': komgaSeriesId,
        if (hydratedSource != null) 'hydratedSource': hydratedSource,
        if (hydratedExternalId != null)
          'hydratedExternalId': hydratedExternalId,
        ...extraCapabilitiesState,
      },
      updatedAt: updatedAt,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'externalId': externalId,
    'providerId': providerId,
    'canonicalIds': canonicalIds,
    'title': title,
    if (subtitle != null) 'subtitle': subtitle,
    'authors': authors,
    'artists': artists,
    'tags': tags,
    if (language != null) 'language': language,
    'isAdult': isAdult,
    'relativePath': relativePath,
    'pageCount': pageCount,
    'chapterCount': chapterCount,
    if (komgaBookId != null) 'komgaBookId': komgaBookId,
    if (komgaSeriesId != null) 'komgaSeriesId': komgaSeriesId,
    if (hydratedSource != null) 'hydratedSource': hydratedSource,
    if (hydratedExternalId != null) 'hydratedExternalId': hydratedExternalId,
    'updatedAt': updatedAt,
  };
}

/// Persisted Fulfillment Protocol v1 request record.
@immutable
final class FulfillmentRequestRecord {
  const FulfillmentRequestRecord({
    required this.remoteRequestId,
    this.uniseerrRequestId,
    required this.providerId,
    required this.externalId,
    required this.title,
    required this.requestedBy,
    this.requestedByUserId,
    required this.status,
    required this.progressPercent,
    required this.stage,
    this.message,
    this.error,
    this.libraryExternalId,
    this.downloadClient,
    this.downloadId,
    required this.isAdult,
    required this.createdAt,
    required this.updatedAt,
  });

  final String remoteRequestId;
  final int? uniseerrRequestId;
  final String providerId;
  final String externalId;
  final String title;
  final String requestedBy;
  final int? requestedByUserId;
  final String status;
  final double progressPercent;
  final String stage;
  final String? message;
  final String? error;
  final String? libraryExternalId;
  final String? downloadClient;
  final String? downloadId;
  final bool isAdult;
  final String createdAt;
  final String updatedAt;

  FulfillmentJobStatus toJobStatus() => FulfillmentJobStatus(
    remoteRequestId: remoteRequestId,
    status: status,
    progressPercent: progressPercent,
    stage: stage,
    message: message,
    error: error,
    libraryExternalId: libraryExternalId,
    updatedAt: updatedAt,
  );
}

/// Persistent background job queue row.
@immutable
final class JobRecord {
  const JobRecord({
    required this.id,
    required this.jobType,
    required this.payload,
    required this.status,
    required this.attempts,
    required this.maxAttempts,
    required this.nextRunAt,
    this.lastError,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String jobType;
  final Map<String, Object?> payload;
  final String status;
  final int attempts;
  final int maxAttempts;
  final DateTime nextRunAt;
  final String? lastError;
  final String createdAt;
  final String updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'jobType': jobType,
    'payload': payload,
    'status': status,
    'attempts': attempts,
    'maxAttempts': maxAttempts,
    'nextRunAt': nextRunAt.toUtc().toIso8601String(),
    if (lastError != null) 'lastError': lastError,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };
}
