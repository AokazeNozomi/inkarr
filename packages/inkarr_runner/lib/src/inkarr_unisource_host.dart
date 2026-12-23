import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';
import 'package:unisource/aidoku.dart';
import 'package:unisource/mangayomi.dart';
import 'package:unisource/paperback.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart';
import 'package:unisource_runner/unisource_runner.dart';

import 'artifact_stage_store.dart';
import 'host_policy.dart';
import 'jvm_artifact_static_scanner.dart';

final RegExp _fingerprintHexPattern = RegExp(r'^[0-9a-f]{64}$');

/// Builds the canonical trust key [Uri] used for staged artifacts without an
/// external repository URL.
Uri stagedArtifactTrustKey(String ecosystem, String artifactId) =>
    Uri(scheme: ecosystem, pathSegments: <String>[artifactId]);

/// Fail-closed [UnisourceTrustGate] pinning exact lowercase SHA-256 digests
/// (artifact digests or repository signing-key fingerprints) per
/// `(ecosystem, trustKey)` and verifying them in constant time.
final class DigestPinnedTrustGate implements UnisourceTrustGate {
  DigestPinnedTrustGate();

  final Map<String, Set<String>> _approvedByScope = <String, Set<String>>{};

  /// Approves [fingerprint] for `(ecosystem, trustKey)`.
  void approve(String ecosystem, Uri trustKey, String fingerprint) {
    final normalized = _normalizeFingerprint(fingerprint);
    if (normalized == null) {
      throw const ValidationError(
        'Trust fingerprint must be a 64-character hexadecimal SHA-256 digest.',
      );
    }
    final scopeKey = _scopeKey(ecosystem, trustKey);
    (_approvedByScope[scopeKey] ??= <String>{}).add(normalized);
  }

  /// Revokes approval for [fingerprint] (or all approvals for the scope if
  /// [fingerprint] is omitted).
  void revoke(String ecosystem, Uri trustKey, [String? fingerprint]) {
    final scopeKey = _scopeKey(ecosystem, trustKey);
    if (fingerprint == null) {
      _approvedByScope.remove(scopeKey);
      return;
    }
    final normalized = _normalizeFingerprint(fingerprint);
    if (normalized == null) {
      return;
    }
    final approved = _approvedByScope[scopeKey];
    approved?.remove(normalized);
    if (approved != null && approved.isEmpty) {
      _approvedByScope.remove(scopeKey);
    }
  }

  /// Clears all approved fingerprints.
  void clear() {
    _approvedByScope.clear();
  }

  @override
  Future<TrustFailure?> check(
    String ecosystem,
    Uri trustKey,
    String fingerprint,
  ) async {
    final candidate = _normalizeFingerprint(fingerprint);
    if (candidate == null) {
      return const TrustFailure(
        TrustFailureReason.refused,
        'Fingerprint is not a valid 64-character hexadecimal SHA-256 digest.',
      );
    }
    final approved = _approvedByScope[_scopeKey(ecosystem, trustKey)];
    if (approved == null || approved.isEmpty) {
      return TrustFailure(
        TrustFailureReason.firstSeen,
        'No trust approval recorded for $ecosystem at $trustKey.',
      );
    }
    var matched = false;
    for (final pinned in approved) {
      if (constantTimeEqualsString(candidate, pinned)) {
        matched = true;
      }
    }
    if (!matched) {
      return TrustFailure(
        TrustFailureReason.changed,
        'Fingerprint mismatch for $ecosystem at $trustKey.',
      );
    }
    return null;
  }

  static String _scopeKey(String ecosystem, Uri trustKey) =>
      '${ecosystem.trim().toLowerCase()}|$trustKey';

  static String? _normalizeFingerprint(String raw) {
    final trimmed = raw.trim().toLowerCase();
    final shaMarkerIndex = trimmed.lastIndexOf(':sha256:');
    final candidate = shaMarkerIndex >= 0
        ? trimmed.substring(shaMarkerIndex + ':sha256:'.length)
        : trimmed.replaceAll(':', '');
    return _fingerprintHexPattern.hasMatch(candidate) ? candidate : null;
  }
}

/// Mandatory host-side SHA-256 [UnisourceTrustGate] wrapper around
/// [AidokuUnisourceLoader].
///
/// Computes `sha256(bytes)` and checks [trust] BEFORE delegating to
/// `inner.openArtifact`, failing closed on untrusted or altered digests.
final class TrustedAidokuLoader extends UnisourceLoader {
  TrustedAidokuLoader({
    required this.inner,
    required this.trust,
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final UnisourceLoader inner;
  final UnisourceTrustGate trust;

  @override
  String get ecosystem => 'aidoku';

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) =>
      inner.fetchCatalogs(repositoryUrls, onWarning: onWarning, cancel: cancel);

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) => inner.downloadArtifact(entry, cancel: cancel);

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    final digest = sha256.convert(bytes).toString().toLowerCase();
    final trustKey = _trustKeyFor(entry);
    final refused = await trust.check(ecosystem, trustKey, digest);
    if (refused != null) {
      return SourceFailed<List<UnisourceSession>>(refused);
    }
    return inner.openArtifact(entry, bytes, settings, cancel: cancel);
  }

  static Uri _trustKeyFor(UnisourceCatalogEntry entry) {
    final repoUrl = entry.repositoryUrl;
    if (repoUrl != null && repoUrl.isNotEmpty) {
      final parsed = Uri.tryParse(repoUrl);
      if (parsed != null && parsed.hasScheme && parsed.host.isNotEmpty) {
        return parsed;
      }
    }
    return stagedArtifactTrustKey('aidoku', entry.id);
  }
}

/// Gatekeeper wrapping [TachiUnisourceLoader] that fails closed with
/// [ForbiddenError] when `ALLOW_JVM_EXTENSIONS` is disabled and enforces
/// [JvmArtifactStaticScanner] before opening any JVM/DEX artifact when enabled.
final class GatedTachiLoader extends UnisourceLoader {
  GatedTachiLoader({
    required this.inner,
    required this.allowJvmExtensions,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.resolveDownloadUrl,
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final UnisourceLoader inner;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final String? Function(UnisourceCatalogEntry entry)? resolveDownloadUrl;

  @override
  String get ecosystem => tachiEcosystem;

  void _ensureEnabled() {
    if (!allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
  }

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    _ensureEnabled();
    final entries = await inner.fetchCatalogs(
      repositoryUrls,
      onWarning: onWarning,
      cancel: cancel,
    );
    final resolver = resolveDownloadUrl;
    if (resolver == null) {
      return entries;
    }
    return entries
        .map((entry) => _attachDownloadUrl(entry, resolver))
        .toList(growable: false);
  }

  static UnisourceCatalogEntry _attachDownloadUrl(
    UnisourceCatalogEntry entry,
    String? Function(UnisourceCatalogEntry entry) resolver,
  ) {
    final existing = _nonEmptyString(entry.extra['downloadUrl']);
    if (existing != null) {
      return entry;
    }
    final resolved = _nonEmptyString(resolver(entry));
    if (resolved == null) {
      return entry;
    }
    return UnisourceCatalogEntry(
      id: entry.id,
      name: entry.name,
      ecosystem: entry.ecosystem,
      version: entry.version,
      cacheKey: entry.cacheKey,
      languages: entry.languages,
      contentKinds: entry.contentKinds,
      contentRating: entry.contentRating,
      iconUrl: entry.iconUrl,
      repositoryUrl: entry.repositoryUrl,
      apiFamily: entry.apiFamily,
      sourceIds: entry.sourceIds,
      extra: <String, Object?>{...entry.extra, 'downloadUrl': resolved},
    );
  }

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) {
    _ensureEnabled();
    return inner.downloadArtifact(entry, cancel: cancel);
  }

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) {
    _ensureEnabled();
    jvmScanner.assertSafe(bytes);
    return inner.openArtifact(entry, bytes, settings, cancel: cancel);
  }
}

/// Callback resolving a live [UnisourceSession] for a staged artifact ID.
typedef SessionResolver = Future<UnisourceSession> Function(
  String stagedId,
  Map<String, Object?> settings,
);

/// Wraps a [PublicHttpClient] so single-label and reserved internal hostnames
/// (`localhost`, `.local`, `.internal`, `.home.arpa`) are rejected before any
/// DNS lookup is issued.
final class _StrictDomainPublicHttpClient extends http.BaseClient {
  _StrictDomainPublicHttpClient(this._inner, {required this._ownsInner});

  final PublicHttpClient _inner;
  final bool _ownsInner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    validatePublicHttpUrlWithDomainPolicy(request.url.toString());
    return _inner.send(request);
  }

  @override
  void close() {
    if (_ownsInner) {
      _inner.close();
    }
  }
}

/// Bounded index of exact APK/JAR download URLs parsed from Tachi `index.json`
/// responses so [GatedTachiLoader] and catalog serialization emit accurate
/// `downloadUrl` values instead of `null`.
final class _TachiArtifactUrlIndex {
  static const int maxEntries = 2048;

  final Map<String, String> _byExactKey = <String, String>{};
  final Map<String, String> _byPackageAndKind = <String, String>{};

  void recordIndexBytes(Uri indexUri, Uint8List bytes) {
    if (indexUri.pathSegments.isEmpty ||
        indexUri.pathSegments.last != 'index.json') {
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return;
    }
    final repositoryBase = tachiRepositoryBase(indexUri);
    final syntheticRepository = TachiRepository(
      baseUrl: repositoryBase,
      name: 'index',
      signingKeyFingerprint: '0' * 64,
    );
    final List<TachiPackageListing> listings;
    try {
      listings = parseTachiIndex(syntheticRepository, decoded);
    } on TachiCatalogException {
      return;
    }
    final baseKey = repositoryBase.toString();
    for (final listing in listings) {
      final jarUrl = listing.jarUrl?.toString();
      if (jarUrl != null && jarUrl.isNotEmpty) {
        _put(
          _byExactKey,
          '$baseKey|${listing.packageId}|${listing.versionCode}|${TachiArtifactKind.jar.name}',
          jarUrl,
        );
        _put(
          _byPackageAndKind,
          '$baseKey|${listing.packageId}|${TachiArtifactKind.jar.name}',
          jarUrl,
        );
      }
      final apkUrl = listing.apkUrl?.toString();
      if (apkUrl != null && apkUrl.isNotEmpty) {
        _put(
          _byExactKey,
          '$baseKey|${listing.packageId}|${listing.versionCode}|${TachiArtifactKind.apk.name}',
          apkUrl,
        );
        _put(
          _byPackageAndKind,
          '$baseKey|${listing.packageId}|${TachiArtifactKind.apk.name}',
          apkUrl,
        );
      }
    }
  }

  String? lookup(UnisourceCatalogEntry entry) {
    final repositoryUrl = entry.repositoryUrl;
    if (repositoryUrl == null || repositoryUrl.isEmpty) {
      return null;
    }
    final parsedRepository = Uri.tryParse(repositoryUrl);
    if (parsedRepository == null) {
      return null;
    }
    final baseKey = tachiRepositoryBase(parsedRepository).toString();
    final kind = (entry.extra['artifactKind'] as String?) ?? entry.apiFamily;
    if (kind == null || kind.isEmpty) {
      return null;
    }
    final versionCode = entry.extra['versionCode'];
    if (versionCode != null) {
      final exact = _byExactKey['$baseKey|${entry.id}|$versionCode|$kind'];
      if (exact != null) {
        return exact;
      }
    }
    return _byPackageAndKind['$baseKey|${entry.id}|$kind'];
  }

  static void _put(Map<String, String> target, String key, String value) {
    target.remove(key);
    while (target.length >= maxEntries) {
      target.remove(target.keys.first);
    }
    target[key] = value;
  }
}

/// Wraps any [TachiHostRuntime] so fetched `index.json` responses populate
/// [_TachiArtifactUrlIndex] with exact resolved JAR/APK URLs.
final class _CapturingTachiHostRuntime implements TachiHostRuntime {
  _CapturingTachiHostRuntime(this._inner, this._artifactUrls);

  final TachiHostRuntime _inner;
  final _TachiArtifactUrlIndex _artifactUrls;

  @override
  TachiFetch get fetch => (Uri uri) async {
    final bytes = await _inner.fetch(uri);
    _artifactUrls.recordIndexBytes(uri, bytes);
    return bytes;
  };

  @override
  TachiArtifactPolicy get policy => _inner.policy;

  @override
  SourceOutcome<TachiRuntime> runtime() => _inner.runtime();
}

/// Default [TachiHostRuntime] that supports SSRF-hardened catalog fetching
/// with signing-key pinning while reporting runtime unavailable when no JVM
/// worker process is configured on this host.
final class _CatalogOnlyTachiHostRuntime implements TachiHostRuntime {
  _CatalogOnlyTachiHostRuntime(this._client);

  final http.Client _client;

  @override
  TachiFetch get fetch => (Uri uri) async {
    validatePublicHttpUrlWithDomainPolicy(uri.toString());
    final response = await _client.get(uri);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Tachi catalog request to $uri failed with HTTP ${response.statusCode}.',
      );
    }
    return response.bodyBytes;
  };

  @override
  TachiArtifactPolicy get policy => const TachiArtifactPolicy();

  @override
  SourceOutcome<TachiRuntime> runtime() => const SourceFailed<TachiRuntime>(
    RuntimeUnavailableFailure(
      'Tachi JVM worker runtime is not configured on this runner.',
    ),
  );
}

/// Multi-ecosystem [UnisourceRegistry] host wiring Aidoku (WASM), Paperback
/// (QuickJS), Mangayomi (JS/manga), and gated Tachi/Mihon (JVM) with
/// SSRF-hardened `PublicHttpClient`, ephemeral artifact cache, fail-closed
/// trust gates, and optional JVM static scanning.
final class InkarrUnisourceHost {
  InkarrUnisourceHost({
    required Directory cacheRootDirectory,
    PublicHttpClient? publicClient,
    UnisourceTrustGate? trustGate,
    this.allowJvmExtensions = false,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.stageStore,
    TachiHostRuntime? tachiHostRuntime,
    SecretRedactor? redactor,
    this._sessionResolver,
  }) : redactor = redactor ?? SecretRedactor(),
       publicClient = _StrictDomainPublicHttpClient(
         publicClient ??
             PublicHttpClient(
               maxRedirects: 0,
               timeout: defaultHttpTimeout,
               maxResponseBytes: defaultMaxResponseBytes,
             ),
         ownsInner: publicClient == null,
       ),
       trustGate = trustGate ?? DigestPinnedTrustGate(),
       ephemeralCache = ArtifactCache(
         Directory(path.join(cacheRootDirectory.path, 'unisource-artifacts')),
       ) {
    final byteCache = FileArtifactByteCache(
      Directory(path.join(cacheRootDirectory.path, 'unisource-byte-cache')),
    );

    final rawAidokuLoader = AidokuUnisourceLoader(
      client: this.publicClient,
      providerFactory: () =>
          AidokuSourceProvider(httpClient: this.publicClient),
      cache: byteCache,
    );
    final aidokuLoader = TrustedAidokuLoader(
      inner: rawAidokuLoader,
      trust: this.trustGate,
      cache: byteCache,
    );

    final paperbackLoader = PaperbackUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      cache: byteCache,
    );

    final mangayomiLoader = MangayomiUnisourceLoader(
      client: this.publicClient,
      siteClient: this.publicClient,
      artifacts: ephemeralCache,
      trust: this.trustGate,
      itemTypes: const <MangayomiItemType>[MangayomiItemType.manga],
      cache: byteCache,
    );

    final capturingTachiRuntime = _CapturingTachiHostRuntime(
      tachiHostRuntime ?? _CatalogOnlyTachiHostRuntime(this.publicClient),
      _tachiArtifactUrls,
    );
    final rawTachiLoader = TachiUnisourceLoader(
      host: capturingTachiRuntime,
      trust: this.trustGate,
      cache: byteCache,
    );
    final tachiLoader = GatedTachiLoader(
      inner: rawTachiLoader,
      allowJvmExtensions: allowJvmExtensions,
      jvmScanner: jvmScanner,
      resolveDownloadUrl: _tachiArtifactUrls.lookup,
      cache: byteCache,
    );

    registry = UnisourceRegistry(<UnisourceLoader>[
      aidokuLoader,
      paperbackLoader,
      mangayomiLoader,
      tachiLoader,
    ]);
  }

  static const Duration defaultHttpTimeout = Duration(seconds: 30);
  static const int defaultMaxResponseBytes = 64 * 1024 * 1024;
  static const int maxCachedCatalogEntries = 2048;

  final http.Client publicClient;
  final UnisourceTrustGate trustGate;
  final ArtifactCache ephemeralCache;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final ArtifactStageStore? stageStore;
  final SecretRedactor redactor;
  final SessionResolver? _sessionResolver;

  late final UnisourceRegistry registry;
  final _TachiArtifactUrlIndex _tachiArtifactUrls = _TachiArtifactUrlIndex();
  final Map<String, UnisourceCatalogEntry> _catalogEntriesByKey =
      <String, UnisourceCatalogEntry>{};
  final Map<String, UnisourceSession> _sessionsByStagedId =
      <String, UnisourceSession>{};
  final Map<String, String> _sessionSettingsHashByStagedId = <String, String>{};
  final Map<String, (String ecosystem, List<Uri> trustKeys, String sha256)>
  _stagedApprovals =
      <String, (String ecosystem, List<Uri> trustKeys, String sha256)>{};

  /// All registered ecosystem identifiers in declaration order.
  List<String> get ecosystems => List<String>.unmodifiable(registry.ecosystems);

  /// Fails closed if [ecosystem] is unknown or disabled by host policy.
  void ensureEcosystemEnabled(String ecosystem) {
    final normalized = ecosystem.trim().toLowerCase();
    if (!registry.supports(normalized)) {
      throw ValidationError('Unsupported ecosystem: "$ecosystem".');
    }
    if (normalized == tachiEcosystem && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
  }

  /// Registers a pre-opened [UnisourceSession] under [stagedId].
  void registerSession(String stagedId, UnisourceSession session) {
    _sessionsByStagedId[stagedId] = session;
  }

  /// Records trust approval for a staged artifact when the host uses
  /// [DigestPinnedTrustGate]. Never auto-approves Tachi signing keys.
  void recordStagedApproval(
    String stagedId,
    StageArtifactRequest request,
    String actualSha256,
  ) {
    final normalizedEcosystem = request.ecosystem.trim().toLowerCase();
    if (normalizedEcosystem == tachiEcosystem) {
      return;
    }
    final gate = trustGate;
    if (gate is DigestPinnedTrustGate) {
      final artifactId = request.artifactId.trim();
      final trustKeys = <Uri>[
        stagedArtifactTrustKey(normalizedEcosystem, artifactId),
      ];
      final cachedEntry =
          _catalogEntriesByKey[_catalogCacheKey(
            normalizedEcosystem,
            artifactId,
          )];
      var addedRepoTrustKey = false;
      final repoUrl = cachedEntry?.repositoryUrl;
      if (repoUrl != null && repoUrl.isNotEmpty) {
        final parsedRepo = Uri.tryParse(repoUrl);
        if (parsedRepo != null &&
            parsedRepo.hasScheme &&
            parsedRepo.host.isNotEmpty) {
          final fragments = <String>{
            ...cachedEntry!.sourceIds,
            if (cachedEntry.extra['sourceId'] is String)
              cachedEntry.extra['sourceId'] as String,
            artifactId,
          };
          for (final fragment in fragments) {
            if (fragment.isNotEmpty) {
              trustKeys.add(parsedRepo.replace(fragment: fragment));
              addedRepoTrustKey = true;
            }
          }
        }
      }
      if (!addedRepoTrustKey && normalizedEcosystem == 'paperback') {
        trustKeys.add(Uri(fragment: artifactId));
      }
      for (final trustKey in trustKeys) {
        gate.approve(normalizedEcosystem, trustKey, actualSha256);
      }
      _stagedApprovals[stagedId] = (
        normalizedEcosystem,
        trustKeys,
        actualSha256,
      );
    }
  }

  /// Revokes trust approval previously recorded for [stagedId].
  void revokeStagedApproval(String stagedId) {
    final approval = _stagedApprovals.remove(stagedId);
    final gate = trustGate;
    if (approval != null && gate is DigestPinnedTrustGate) {
      final (ecosystem, trustKeys, sha256Digest) = approval;
      for (final trustKey in trustKeys) {
        gate.revoke(ecosystem, trustKey, sha256Digest);
      }
    }
  }

  /// Closes any live session associated with [stagedId] and removes it.
  Future<void> closeSession(String stagedId) async {
    final session = _sessionsByStagedId.remove(stagedId);
    _sessionSettingsHashByStagedId.remove(stagedId);
    if (session != null) {
      await session.close();
    }
  }

  /// Fetches normalized extension catalog listings from [repositoryUrl] for
  /// [ecosystem] under strict public HTTP(S) policy.
  Future<List<Map<String, Object?>>> fetchCatalog({
    required String ecosystem,
    required String repositoryUrl,
    CancellationToken? cancel,
  }) async {
    final normalizedEcosystem = ecosystem.trim().toLowerCase();
    ensureEcosystemEnabled(normalizedEcosystem);
    final validatedUri = validatePublicHttpUrlWithDomainPolicy(repositoryUrl);
    final loader = registry.loaderFor(normalizedEcosystem)!;

    final warnings = <String>[];
    final entries = await loader.fetchCatalogs(
      <String>[validatedUri.toString()],
      onWarning: warnings.add,
      cancel: cancel,
    );
    if (entries.isEmpty && warnings.isNotEmpty) {
      final combined = warnings.join('; ');
      if (combined.contains('was not admitted')) {
        throw ForbiddenError(combined, code: 'trust_denied');
      }
      throw UpstreamError(combined);
    }
    final serialized = entries
        .map(_serializeCatalogEntry)
        .toList(growable: false);
    for (final entry in entries) {
      _cacheCatalogEntry(entry);
    }
    return serialized;
  }

  void _cacheCatalogEntry(UnisourceCatalogEntry entry) {
    final safeId = _safeExternalIdFor(entry);
    final key = _catalogCacheKey(entry.ecosystem, safeId);
    _catalogEntriesByKey.remove(key);
    while (_catalogEntriesByKey.length >= maxCachedCatalogEntries) {
      _catalogEntriesByKey.remove(_catalogEntriesByKey.keys.first);
    }
    _catalogEntriesByKey[key] = entry;
  }

  static String _catalogCacheKey(String ecosystem, String id) =>
      '${ecosystem.trim().toLowerCase()}:$id';

  static String _safeExternalIdFor(UnisourceCatalogEntry entry) {
    try {
      return validateSafeIdentifier(entry.id, fieldName: 'entry.id');
    } on ValidationError {
      final firstSourceId = entry.sourceIds
          .map((sourceId) => sourceId.trim())
          .firstWhere((sourceId) => sourceId.isNotEmpty, orElse: () => '');
      final rawTail = firstSourceId.isNotEmpty
          ? firstSourceId
          : _fragmentOrTail(entry.id);
      var prefix = rawTail
          .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
          .replaceAll(RegExp(r'\.{2,}'), '_')
          .replaceFirst(RegExp(r'^[^A-Za-z0-9]+'), '');
      if (prefix.isEmpty) {
        prefix = 'ext';
      } else if (prefix.length > 96) {
        prefix = prefix.substring(0, 96);
      }
      final digest = sha256
          .convert(utf8.encode(entry.id))
          .toString()
          .substring(0, 12);
      return '${prefix}_$digest';
    }
  }

  static String _fragmentOrTail(String rawId) {
    final hashIndex = rawId.lastIndexOf('#');
    return hashIndex >= 0 ? rawId.substring(hashIndex + 1) : rawId;
  }

  /// Resolves an active [UnisourceSession] for [stagedId].
  Future<UnisourceSession> resolveSession(
    String stagedId, {
    Map<String, Object?> settings = const <String, Object?>{},
  }) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    _registerSecretSettings(settings);
    final settingsHash = _canonicalSettingsHash(settings);
    final existing = _sessionsByStagedId[safeId];
    if (existing != null) {
      final cachedHash = _sessionSettingsHashByStagedId[safeId];
      if (cachedHash == null || cachedHash == settingsHash) {
        return existing;
      }
      _sessionsByStagedId.remove(safeId);
      _sessionSettingsHashByStagedId.remove(safeId);
      await existing.close();
    }
    final resolver = _sessionResolver;
    if (resolver != null) {
      return resolver(safeId, settings);
    }

    final store = stageStore;
    if (store == null) {
      throw NotFoundError('No active session for staged artifact "$safeId".');
    }
    final staged = await store.loadArtifact(safeId);
    ensureEcosystemEnabled(staged.ecosystem);

    final loader = registry.loaderFor(staged.ecosystem)!;
    final cachedEntry = staged.ecosystem == 'aidoku'
        ? null
        : _catalogEntriesByKey[_catalogCacheKey(
            staged.ecosystem,
            staged.artifactId,
          )];
    final entry =
        cachedEntry ??
        UnisourceCatalogEntry(
          id: staged.artifactId,
          name: staged.artifactId,
          ecosystem: staged.ecosystem,
          version: '0',
          cacheKey: '${staged.ecosystem}:${staged.artifactId}:${staged.sha256}',
        );
    final typedSettings = _toSettingsSnapshot(settings);
    final outcome = await loader.openArtifact(
      entry,
      staged.bytes,
      typedSettings,
    );
    switch (outcome) {
      case SourceFailed<List<UnisourceSession>>(:final SourceFailure failure):
        throw mapSourceFailureToDomainError(failure);
      case SourceSuccess<List<UnisourceSession>>(
        :final List<UnisourceSession> value,
      ):
        if (value.isEmpty) {
          throw const UpstreamError(
            'Extension package opened without exposing any sessions.',
          );
        }
        final primary = value.first;
        for (var index = 1; index < value.length; index++) {
          await value[index].close();
        }
        _sessionsByStagedId[safeId] = primary;
        _sessionSettingsHashByStagedId[safeId] = settingsHash;
        return primary;
    }
  }

  /// Releases all hosted sessions and owned HTTP clients.
  Future<void> close() async {
    final sessions = _sessionsByStagedId.values.toList(growable: false);
    _sessionsByStagedId.clear();
    _sessionSettingsHashByStagedId.clear();
    for (final session in sessions) {
      await session.close();
    }
    publicClient.close();
  }

  void _registerSecretSettings(Map<String, Object?> raw) {
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value is! String || value.isEmpty) {
        continue;
      }
      final lowerKey = entry.key.toLowerCase();
      final isSecretKey =
          isSecretLikeSettingKey(entry.key) ||
          lowerKey.contains('apikey') ||
          lowerKey.contains('api_key');
      if (isSecretKey) {
        redactor.register(value);
      }
    }
  }

  static String _canonicalSettingsHash(Map<String, Object?> settings) {
    if (settings.isEmpty) {
      return '';
    }
    final keys = settings.keys.toList(growable: false)..sort();
    final ordered = <String, Object?>{
      for (final key in keys) key: settings[key],
    };
    return sha256.convert(utf8.encode(jsonEncode(ordered))).toString();
  }

  Map<String, Object?> _serializeCatalogEntry(UnisourceCatalogEntry entry) {
    final downloadUrl =
        _nonEmptyString(entry.extra['downloadUrl']) ??
        _nonEmptyString(entry.extra['bundleUrl']) ??
        _nonEmptyString(entry.extra['sourceCodeUrl']) ??
        _nonEmptyString(entry.extra['jarUrl']) ??
        _nonEmptyString(entry.extra['apkUrl']) ??
        (entry.ecosystem == tachiEcosystem
            ? _nonEmptyString(_tachiArtifactUrls.lookup(entry))
            : null);
    if (downloadUrl == null && entry.ecosystem == tachiEcosystem) {
      throw UpstreamError(
        'Tachi catalog entry "${entry.id}" is missing a resolved artifact downloadUrl.',
      );
    }
    return <String, Object?>{
      'id': _safeExternalIdFor(entry),
      'name': entry.name,
      'ecosystem': entry.ecosystem,
      'version': entry.version,
      'downloadUrl': downloadUrl,
      'languages': entry.languages,
      'contentRating': entry.contentRating.name,
      'apiFamily': entry.apiFamily,
      if (entry.iconUrl != null) 'iconUrl': entry.iconUrl,
      if (entry.repositoryUrl != null) 'repositoryUrl': entry.repositoryUrl,
    };
  }

  SettingsSnapshot _toSettingsSnapshot(Map<String, Object?> raw) {
    if (raw.isEmpty) {
      return SettingsSnapshot();
    }
    try {
      final values = <String, Object>{};
      final secrets = <String, String>{};
      for (final entry in raw.entries) {
        final value = entry.value;
        if (value == null) {
          continue;
        }
        final lowerKey = entry.key.toLowerCase();
        final isSecretKey =
            isSecretLikeSettingKey(entry.key) ||
            lowerKey.contains('apikey') ||
            lowerKey.contains('api_key');
        if (isSecretKey && value is String) {
          redactor.register(value);
          secrets[entry.key] = value;
        } else {
          values[entry.key] = value;
        }
      }
      return SettingsSnapshot(
        values: SettingsSnapshot.valuesFromJson(values),
        secrets: secrets,
      );
    } on FormatException catch (error) {
      throw ValidationError('Invalid session settings: ${error.message}');
    }
  }
}

String? _nonEmptyString(Object? value) {
  if (value is String && value.isNotEmpty) {
    return value;
  }
  return null;
}

/// Maps a typed [SourceFailure] from `unisource_api` to an HTTP [DomainError].
DomainError mapSourceFailureToDomainError(
  SourceFailure failure,
) => switch (failure) {
  TrustFailure() => ForbiddenError(failure.message, code: 'trust_denied'),
  ArtifactIncompatibleFailure() => ValidationError(
    failure.message,
    code: failure.code,
  ),
  UnsupportedApiFailure() => UnsupportedMediaTypeError(
    failure.message,
    code: failure.code,
  ),
  CapabilityUnavailableFailure() => UnsupportedMediaTypeError(
    failure.message,
    code: failure.code,
  ),
  StaleReferenceFailure() => ConflictError(failure.message, code: failure.code),
  InteractionRequiredFailure() => ForbiddenError(
    failure.message,
    code: failure.code,
  ),
  RuntimeUnavailableFailure() => ServiceUnavailableError(
    failure.message,
    code: failure.code,
  ),
  WorkerRestartedFailure() => ServiceUnavailableError(
    failure.message,
    code: failure.code,
  ),
  TimeoutFailure() => UpstreamError(failure.message, code: failure.code),
  CancelledFailure() => UpstreamError(failure.message, code: failure.code),
  ProtocolViolationFailure() => UpstreamError(
    failure.message,
    code: failure.code,
  ),
  SourceErrorFailure() => UpstreamError(failure.message, code: failure.code),
};
