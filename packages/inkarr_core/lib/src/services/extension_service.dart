import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/runner_rpc_client.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';

/// Manages multi-ecosystem (`aidoku`, `paperback`, `mangayomi`, `tachi`)
/// extension repositories, artifact downloads, the SQLite SHA-256 TrustGate,
/// and staging into `inkarr-runner`.
final class ExtensionService {
  ExtensionService({
    required this.database,
    required this.extensionsDirectory,
    required this.runnerClient,
    http.Client? publicHttpClient,
    SecretRedactor? secretRedactor,
    this.httpsOnly = true,
    this.maxArtifactBytes = defaultMaxArtifactBytes,
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: httpsOnly,
             maxResponseBytes: maxArtifactBytes,
             maxRedirects: 0,
           ),
       _ownsHttpClient = publicHttpClient == null,
       _secretRedactor = secretRedactor ?? SecretRedactor() {
    registerStoredSecrets();
  }

  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');
  static final RegExp _safeIdPattern = RegExp(r'^[A-Za-z0-9._-]{1,120}$');

  final InkarrDatabase database;
  final Directory extensionsDirectory;
  final RunnerRpcClient runnerClient;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final SecretRedactor _secretRedactor;
  final bool httpsOnly;
  final int maxArtifactBytes;

  /// Cached mapping from `extensionId@sha256` to staged runner artifact ID.
  final Map<String, String> _stagedIds = <String, String>{};

  /// Registers all existing non-empty secret-like per-extension setting values
  /// with the injected [SecretRedactor].
  void registerStoredSecrets() {
    for (final extension in database.extensions.listExtensions()) {
      _registerExtensionSecrets(extension);
    }
  }

  List<ExtensionRepository> listRepositories() =>
      database.extensions.listRepositories();

  /// Registers a new multi-ecosystem extension repository index URL (validated
  /// strictly as a public HTTP(S) URL).
  ExtensionRepository addRepository({
    required String name,
    required ExtensionEcosystem ecosystem,
    required String indexUrl,
    String? id,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty || trimmedName.length > 120) {
      throw const ValidationError(
        'Repository name must be between 1 and 120 characters.',
      );
    }
    final validatedUri = validateStrictPublicHttpUrl(
      indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ValidationError(
        'Repository indexUrl must be a valid public HTTPS URL.',
      );
    }
    final repoId =
        (id != null && id.trim().isNotEmpty ? id.trim() : null) ??
        sha256Hex('${ecosystem.wireValue}|$validatedUri').substring(0, 16);
    _validateIdentifier(repoId, 'repository id');

    final repository = ExtensionRepository(
      id: repoId,
      name: trimmedName,
      ecosystem: ecosystem,
      indexUrl: validatedUri.toString(),
      enabled: true,
      createdAt: DateTime.now().toUtc().toIso8601String(),
    );
    database.extensions.upsertRepository(repository);
    return repository;
  }

  Future<void> deleteRepository(String repoId) async {
    final existing = database.extensions.getRepository(repoId);
    if (existing == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final extensions = database.extensions
        .listExtensions()
        .where((extension) => extension.repoId == repoId)
        .toList(growable: false);
    for (final extension in extensions) {
      await _unstageExtensionArtifacts(extension);
      _deleteArtifactFileQuietly(extension.artifactPath);
    }
    database.extensions.deleteRepository(repoId);
  }

  /// Syncs repository catalog metadata through `runnerClient.fetchCatalog` and
  /// enforces TrustGate transitions (`pending_approval` for new entries;
  /// `digest_changed` + artifact purge when digest, download URL, ecosystem, or
  /// API family changes).
  Future<List<InstalledExtension>> syncRepository(String repoId) async {
    final repository = database.extensions.getRepository(repoId);
    if (repository == null) {
      throw NotFoundError('Extension repository "$repoId" was not found.');
    }
    final validatedUri = validateStrictPublicHttpUrl(
      repository.indexUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedUri == null) {
      throw const ForbiddenError(
        'Repository indexUrl failed outbound URL policy.',
      );
    }

    final catalogEntries = await runnerClient.fetchCatalog(
      ecosystem: repository.ecosystem,
      indexUrl: validatedUri.toString(),
    );

    final updated = <InstalledExtension>[];
    for (final entry in catalogEntries) {
      _validateIdentifier(entry.id, 'extension id');
      final normalizedSha = entry.sha256.trim().toLowerCase();
      if (normalizedSha.isNotEmpty &&
          !_sha256HexPattern.hasMatch(normalizedSha)) {
        throw ValidationError(
          'Extension "${entry.id}" declares an invalid SHA-256 digest.',
        );
      }
      final resolvedDownloadUrl = _resolveAndValidateDownloadUrl(
        baseUri: validatedUri,
        rawDownloadUrl: entry.downloadUrl,
        extensionId: entry.id,
      );

      final prior = database.extensions.getExtension(entry.id);
      final saved = database.extensions.upsertDiscoveredExtension(
        id: entry.id,
        repoId: repoId,
        ecosystem: entry.ecosystem,
        name: entry.name,
        version: entry.version,
        downloadUrl: resolvedDownloadUrl.toString(),
        sha256: normalizedSha,
        languages: entry.languages,
        contentRating: entry.contentRating,
        apiFamily: entry.apiFamily,
      );
      if (prior != null &&
          (saved.status == ExtensionStatus.digestChanged ||
              (prior.artifactPath != null && saved.artifactPath == null))) {
        await _unstageExtensionArtifacts(prior);
        _deleteArtifactFileQuietly(prior.artifactPath);
      }
      updated.add(saved);
    }

    database.extensions.markRepositorySynced(repoId);
    return updated;
  }

  List<InstalledExtension> listExtensions({ExtensionStatus? status}) {
    final extensions = database.extensions.listExtensions(status: status);
    for (final extension in extensions) {
      _registerExtensionSecrets(extension);
    }
    return extensions;
  }

  /// Downloads an extension artifact (`.aix`, `.zip`, `.js`, or `.apk`) via
  /// `PublicHttpClient`, verifies SHA-256 when declared by the repository, and
  /// writes it with `0600` permissions while keeping it unapproved until an
  /// administrator approves its exact SHA-256 digest.
  Future<InstalledExtension> installExtension(String extensionId) async {
    final extension = _requireExtension(extensionId);
    final validatedDownload = validateStrictPublicHttpUrl(
      extension.downloadUrl,
      httpsOnly: httpsOnly,
    );
    if (validatedDownload == null) {
      throw const ForbiddenError(
        'Extension downloadUrl failed outbound URL policy.',
      );
    }

    final response = await _publicHttpClient.get(validatedDownload);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw UpstreamError(
        'Failed to download extension "$extensionId" (HTTP ${response.statusCode}).',
      );
    }
    final bytes = response.bodyBytes;
    if (bytes.isEmpty) {
      throw ValidationError('Downloaded extension "$extensionId" is empty.');
    }
    if (bytes.length > maxArtifactBytes) {
      throw ValidationError(
        'Downloaded extension "$extensionId" exceeds size limit ($maxArtifactBytes bytes).',
      );
    }
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (extension.sha256.isNotEmpty &&
        !constantTimeEqualsString(actualSha, extension.sha256)) {
      throw ConflictError(
        'Downloaded extension "$extensionId" SHA-256 mismatch; refusing install.',
      );
    }

    await extensionsDirectory.create(recursive: true);
    final safeFileName = sanitizeFilename(
      '${extension.id}-${actualSha.substring(0, 12)}'
      '${extension.ecosystem.artifactExtension}',
      fallback: 'extension${extension.ecosystem.artifactExtension}',
    );
    final targetFile = File(
      resolvePathWithinRoot(extensionsDirectory, safeFileName),
    );
    await atomicWriteFile(targetFile, bytes, posixMode: privateFileMode);
    final previousArtifactPath = extension.artifactPath;
    database.extensions.setInstalledArtifact(
      id: extensionId,
      artifactPath: targetFile.path,
      sha256: actualSha,
    );
    if (previousArtifactPath != null &&
        previousArtifactPath.isNotEmpty &&
        path.normalize(previousArtifactPath) !=
            path.normalize(targetFile.path)) {
      _deleteArtifactFileQuietly(previousArtifactPath);
    }
    return _requireExtension(extensionId);
  }

  /// Explicitly approves an installed extension after constant-time verifying
  /// [expectedSha256] against both the database digest and on-disk bytes.
  Future<InstalledExtension> approveExtension(
    String extensionId, {
    required String expectedSha256,
  }) async {
    final normalizedExpected = expectedSha256.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(normalizedExpected)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hex SHA-256 digest.',
      );
    }
    final extension = _requireExtension(extensionId);
    if (extension.sha256.isEmpty) {
      throw ConflictError(
        'Extension "$extensionId" has no installed digest to approve.',
      );
    }
    if (!constantTimeEqualsString(normalizedExpected, extension.sha256)) {
      throw ConflictError(
        'Extension "$extensionId" expectedSha256 does not match the current manifest digest.',
      );
    }
    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, extension.sha256) ||
        !constantTimeEqualsString(actualSha, normalizedExpected)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      database.extensions.clearArtifactPath(extensionId);
      throw ConflictError(
        'Extension "$extensionId" artifact digest changed on disk; cannot approve.',
      );
    }
    database.extensions.approveExtension(extensionId, actualSha);
    return _requireExtension(extensionId);
  }

  /// Disables an extension and removes any staged artifact from the runner.
  Future<InstalledExtension> disableExtension(String extensionId) async {
    final extension = _requireExtension(extensionId);
    database.extensions.setStatus(extensionId, ExtensionStatus.disabled);
    await _unstageExtensionArtifacts(extension);
    return _requireExtension(extensionId);
  }

  InstalledExtension updateSettings(
    String extensionId,
    Map<String, Object?> rawUpdates,
  ) {
    final existing = _requireExtension(extensionId);
    final merged = Map<String, Object?>.from(existing.settings);
    for (final entry in rawUpdates.entries) {
      if (isSecretLikeSettingKey(entry.key) &&
          entry.value == redactedSettingSentinel) {
        continue;
      }
      merged[entry.key] = entry.value;
      if (isSecretLikeSettingKey(entry.key) && entry.value is String) {
        final secretValue = entry.value as String;
        if (secretValue.isNotEmpty) {
          _secretRedactor.register(secretValue);
        }
      }
    }
    database.extensions.updateSettings(extensionId, merged);
    return _requireExtension(extensionId);
  }

  /// Enforces the SHA-256 TrustGate and ensures the approved artifact is staged
  /// in `inkarr-runner`, returning the staged artifact ID.
  Future<String> ensureApprovedAndStage(String extensionId) async {
    final extension = _requireExtension(extensionId);
    if (extension.status == ExtensionStatus.pendingApproval) {
      throw ForbiddenError(
        'Extension "$extensionId" is pending administrator approval.',
      );
    }
    if (extension.status == ExtensionStatus.digestChanged) {
      throw ForbiddenError(
        'Extension "$extensionId" digest changed and requires re-approval.',
      );
    }
    if (extension.status == ExtensionStatus.disabled) {
      throw ForbiddenError('Extension "$extensionId" is disabled.');
    }
    final approvedSha = extension.approvedSha256;
    if (approvedSha == null ||
        !constantTimeEqualsString(approvedSha, extension.sha256)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      throw ForbiddenError(
        'Extension "$extensionId" approved digest does not match manifest.',
      );
    }

    final bytes = await _readVerifiedArtifactBytes(extension);
    final actualSha = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha, approvedSha)) {
      database.extensions.setStatus(extensionId, ExtensionStatus.digestChanged);
      database.extensions.clearArtifactPath(extensionId);
      await _unstageQuietly(extensionId, approvedSha);
      throw ForbiddenError(
        'Extension "$extensionId" artifact bytes no longer match approved SHA-256.',
      );
    }

    final cacheKey = '$extensionId@$approvedSha';
    final cachedStagedId = _stagedIds[cacheKey];
    if (cachedStagedId != null) {
      return cachedStagedId;
    }

    if (extension.ecosystem == ExtensionEcosystem.paperback ||
        extension.ecosystem == ExtensionEcosystem.mangayomi) {
      final repository = database.extensions.getRepository(extension.repoId);
      if (repository != null) {
        final validatedIndexUrl = validateStrictPublicHttpUrl(
          repository.indexUrl,
          httpsOnly: httpsOnly,
        );
        if (validatedIndexUrl == null) {
          throw const ForbiddenError(
            'Repository indexUrl failed outbound URL policy.',
          );
        }
        await runnerClient.fetchCatalog(
          ecosystem: extension.ecosystem,
          indexUrl: validatedIndexUrl.toString(),
        );
      }
    }

    final staged = await runnerClient.stageArtifact(
      StageArtifactRequest(
        ecosystem: extension.ecosystem.wireValue,
        artifactId: extensionId,
        expectedSha256: approvedSha,
        base64Bytes: base64Encode(bytes),
      ),
    );
    _stagedIds[cacheKey] = staged.stagedId;
    return staged.stagedId;
  }

  /// Evicts any cached staged runner artifact ID for [extensionId].
  void invalidateStagedExtension(String extensionId) {
    final prefix = '$extensionId@';
    _stagedIds.removeWhere((key, _) => key.startsWith(prefix));
  }

  /// Executes [action] with a verified, staged artifact ID for [extensionId].
  ///
  /// If `inkarr-runner` returns [NotFoundError] (for example after a runner
  /// restart drops in-memory staged artifacts), invalidates the cached staged
  /// ID, re-verifies and re-stages the artifact once, and retries [action] once.
  Future<T> withStagedExtension<T>(
    String extensionId,
    Future<T> Function(String stagedId) action,
  ) async {
    final stagedId = await ensureApprovedAndStage(extensionId);
    try {
      return await action(stagedId);
    } on NotFoundError {
      invalidateStagedExtension(extensionId);
      final restagedId = await ensureApprovedAndStage(extensionId);
      return action(restagedId);
    }
  }

  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }

  InstalledExtension _requireExtension(String extensionId) {
    final extension = database.extensions.getExtension(extensionId);
    if (extension == null) {
      throw NotFoundError('Extension "$extensionId" was not found.');
    }
    _registerExtensionSecrets(extension);
    return extension;
  }

  void _registerExtensionSecrets(InstalledExtension extension) {
    for (final entry in extension.settings.entries) {
      if (isSecretLikeSettingKey(entry.key) && entry.value is String) {
        final secretValue = entry.value as String;
        if (secretValue.isNotEmpty) {
          _secretRedactor.register(secretValue);
        }
      }
    }
  }

  Future<Uint8List> _readVerifiedArtifactBytes(
    InstalledExtension extension,
  ) async {
    final artifactPath = extension.artifactPath;
    if (artifactPath == null || artifactPath.isEmpty) {
      throw ConflictError(
        'Extension "${extension.id}" artifact is not installed yet.',
      );
    }
    final entityType = FileSystemEntity.typeSync(
      artifactPath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.link) {
      throw ConflictError(
        'Extension "${extension.id}" artifact path must not be a symlink.',
      );
    }
    final artifactFile = File(artifactPath);
    if (entityType != FileSystemEntityType.file ||
        !await artifactFile.exists()) {
      throw ConflictError(
        'Extension "${extension.id}" artifact file is missing on disk.',
      );
    }
    final canonicalRoot = _canonicalizeRoot(extensionsDirectory);
    final canonicalArtifactPath = path.normalize(
      artifactFile.resolveSymbolicLinksSync(),
    );
    final relativeArtifactPath = path.relative(
      canonicalArtifactPath,
      from: path.normalize(canonicalRoot.path),
    );
    final resolvedPath = resolvePathWithinRoot(
      canonicalRoot,
      relativeArtifactPath,
    );
    return File(resolvedPath).readAsBytes();
  }

  Uri _resolveAndValidateDownloadUrl({
    required Uri baseUri,
    required String rawDownloadUrl,
    required String extensionId,
  }) {
    if (rawDownloadUrl.isEmpty ||
        _containsControlCharacters(rawDownloadUrl) ||
        rawDownloadUrl.contains(r'\')) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    final trimmed = rawDownloadUrl.trim();
    if (trimmed.isEmpty) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    final Uri resolved;
    try {
      resolved = baseUri.resolve(trimmed);
    } on FormatException {
      throw ValidationError(
        'Extension "$extensionId" declares a malformed downloadUrl.',
      );
    }
    final validated = validateStrictPublicHttpUrl(
      resolved.toString(),
      httpsOnly: httpsOnly,
    );
    if (validated == null) {
      throw ValidationError(
        'Extension "$extensionId" declares a disallowed downloadUrl.',
      );
    }
    return validated;
  }

  Future<void> _unstageExtensionArtifacts(InstalledExtension extension) async {
    await _unstageQuietly(extension.id, extension.sha256);
    final approvedSha = extension.approvedSha256;
    if (approvedSha != null && approvedSha != extension.sha256) {
      await _unstageQuietly(extension.id, approvedSha);
    }
  }

  Future<void> _unstageQuietly(String extensionId, String sha256Hex) async {
    if (sha256Hex.isEmpty) {
      return;
    }
    final cacheKey = '$extensionId@$sha256Hex';
    final stagedId = _stagedIds.remove(cacheKey);
    if (stagedId != null && runnerClient.isConfigured) {
      try {
        await runnerClient.deleteArtifact(stagedId);
      } on DomainError {
        // Best-effort cleanup of stale runner artifact.
      }
    }
  }

  void _deleteArtifactFileQuietly(String? artifactPath) {
    if (artifactPath == null || artifactPath.isEmpty) {
      return;
    }
    try {
      final entityType = FileSystemEntity.typeSync(
        artifactPath,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        return;
      }
      final canonicalRoot = _canonicalizeRoot(extensionsDirectory);
      final file = File(artifactPath);
      final canonicalArtifactPath = path.normalize(
        file.resolveSymbolicLinksSync(),
      );
      final relativePath = path.relative(
        canonicalArtifactPath,
        from: path.normalize(canonicalRoot.path),
      );
      final resolved = resolvePathWithinRoot(canonicalRoot, relativePath);
      File(resolved).deleteSync();
    } on DomainError {
      // Refuse to delete anything outside extensionsDirectory.
    } on FileSystemException {
      // Best-effort cleanup of stale artifact file.
    }
  }

  static Directory _canonicalizeRoot(Directory directory) {
    if (directory.existsSync()) {
      return Directory(directory.resolveSymbolicLinksSync());
    }
    return directory.absolute;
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

  static void _validateIdentifier(String value, String label) {
    if (!_safeIdPattern.hasMatch(value)) {
      throw ValidationError('Invalid $label "$value".');
    }
  }
}
