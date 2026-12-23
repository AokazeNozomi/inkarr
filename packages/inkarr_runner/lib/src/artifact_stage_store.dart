import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'host_policy.dart';
import 'jvm_artifact_static_scanner.dart';

final RegExp _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');

/// Verified artifact loaded from [ArtifactStageStore].
@immutable
final class StagedArtifact {
  const StagedArtifact({
    required this.stagedId,
    required this.ecosystem,
    required this.artifactId,
    required this.sha256,
    required this.bytes,
  });

  final String stagedId;
  final String ecosystem;
  final String artifactId;
  final String sha256;
  final Uint8List bytes;
}

/// Ephemeral on-disk store for SHA-256-verified multi-ecosystem extension
/// artifacts (`.aix` WASM, Paperback/Mangayomi JS, and gated Tachi JAR/APK).
final class ArtifactStageStore {
  ArtifactStageStore({
    required this.stageDirectory,
    this.allowJvmExtensions = false,
    this.jvmScanner = const JvmArtifactStaticScanner(),
    this.maxStagedArtifacts = defaultMaxStagedArtifacts,
    this.maxArtifactBytes = defaultMaxArtifactBytes,
    this.maxZipEntries = JvmArtifactStaticScanner.defaultMaxEntries,
    this.maxZipUncompressedBytes =
        JvmArtifactStaticScanner.defaultMaxUncompressedBytes,
  }) {
    if (maxStagedArtifacts <= 0) {
      throw ArgumentError.value(
        maxStagedArtifacts,
        'maxStagedArtifacts',
        'Must be > 0.',
      );
    }
    if (maxArtifactBytes <= 0) {
      throw ArgumentError.value(
        maxArtifactBytes,
        'maxArtifactBytes',
        'Must be > 0.',
      );
    }
    if (maxZipEntries <= 0) {
      throw ArgumentError.value(maxZipEntries, 'maxZipEntries', 'Must be > 0.');
    }
    if (maxZipUncompressedBytes <= 0) {
      throw ArgumentError.value(
        maxZipUncompressedBytes,
        'maxZipUncompressedBytes',
        'Must be > 0.',
      );
    }
  }

  static const int defaultMaxStagedArtifacts = 64;
  static const int defaultMaxArtifactBytes = 32 * 1024 * 1024;
  static const String _artifactSuffix = '.bin';
  static const String _metadataSuffix = '.meta.json';

  final Directory stageDirectory;
  final bool allowJvmExtensions;
  final JvmArtifactStaticScanner jvmScanner;
  final int maxStagedArtifacts;
  final int maxArtifactBytes;
  final int maxZipEntries;
  final int maxZipUncompressedBytes;

  /// Verifies integrity, ZIP safety, and JVM policy before atomically
  /// persisting [request] with `0600` permissions.
  Future<StageArtifactResponse> stage(StageArtifactRequest request) async {
    final ecosystem = validateSafeIdentifier(
      request.ecosystem,
      fieldName: 'ecosystem',
    ).toLowerCase();
    final artifactId = validateSafeIdentifier(
      request.artifactId,
      fieldName: 'artifactId',
    );
    final expectedSha256 = request.expectedSha256.trim().toLowerCase();
    if (!_sha256HexPattern.hasMatch(expectedSha256)) {
      throw const ValidationError(
        'expectedSha256 must be a 64-character hexadecimal SHA-256 digest.',
      );
    }
    if (ecosystem == 'tachi' && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }

    final bytes = _decodeBoundedBase64(request.base64Bytes);
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();
    if (!constantTimeEqualsString(actualSha256, expectedSha256)) {
      throw const ForbiddenError('Artifact SHA-256 verification failed.');
    }

    _validateArtifactPayload(ecosystem, bytes);

    final stagedId = _deriveStagedId(ecosystem, artifactId, actualSha256);
    await stageDirectory.create(recursive: true);

    final destinationFile = _resolveFile(stagedId, _artifactSuffix);
    final metadataFile = _resolveFile(stagedId, _metadataSuffix);
    final alreadyExists =
        FileSystemEntity.typeSync(destinationFile.path, followLinks: false) ==
        FileSystemEntityType.file;
    if (!alreadyExists) {
      final currentIds = await listStagedIds();
      if (currentIds.length >= maxStagedArtifacts) {
        throw ConflictError(
          'Artifact stage store reached maximum capacity ($maxStagedArtifacts).',
        );
      }
    }

    final metadataJson = jsonEncode(<String, Object?>{
      'stagedId': stagedId,
      'ecosystem': ecosystem,
      'artifactId': artifactId,
      'sha256': actualSha256,
      'sizeBytes': bytes.length,
    });
    await atomicWriteFile(destinationFile, bytes, posixMode: privateFileMode);
    await atomicWriteFile(
      metadataFile,
      utf8.encode(metadataJson),
      posixMode: privateFileMode,
    );

    return StageArtifactResponse(
      stagedId: stagedId,
      sha256: actualSha256,
      sizeBytes: bytes.length,
    );
  }

  /// Loads and re-verifies a previously staged artifact from disk.
  Future<StagedArtifact> loadArtifact(String stagedId) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final artifactFile = _resolveFile(safeId, _artifactSuffix);
    if (!await artifactFile.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    final length = await artifactFile.length();
    if (length > maxArtifactBytes) {
      throw ValidationError(
        'Staged artifact "$safeId" exceeds maximum size limit.',
      );
    }

    final bytes = await artifactFile.readAsBytes();
    final actualSha256 = sha256.convert(bytes).toString().toLowerCase();

    final metadataFile = _resolveFile(safeId, _metadataSuffix);
    if (!await metadataFile.exists()) {
      throw ValidationError(
        'Staged artifact metadata for "$safeId" is missing.',
      );
    }
    final rawMeta = await metadataFile.readAsString();
    final Object? decoded;
    try {
      decoded = jsonDecode(rawMeta);
    } on FormatException {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    final Map<String, Object?> meta;
    try {
      meta = requireStringKeyMap(decoded, 'metadata');
    } on FormatException {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    final recordedEcosystem = meta['ecosystem'];
    final recordedArtifactId = meta['artifactId'];
    final recordedSha256 = meta['sha256'];
    if (recordedEcosystem is! String ||
        recordedArtifactId is! String ||
        recordedSha256 is! String) {
      throw ValidationError('Corrupt metadata for staged artifact "$safeId".');
    }
    if (!constantTimeEqualsString(
      actualSha256,
      recordedSha256.trim().toLowerCase(),
    )) {
      throw const ForbiddenError(
        'Staged artifact failed SHA-256 re-verification.',
      );
    }
    final ecosystem = validateSafeIdentifier(
      recordedEcosystem,
      fieldName: 'ecosystem',
    ).toLowerCase();
    final artifactId = validateSafeIdentifier(
      recordedArtifactId,
      fieldName: 'artifactId',
    );

    if (ecosystem == 'tachi' && !allowJvmExtensions) {
      throw const ForbiddenError(
        'Tachi/Mihon JVM extensions are disabled (ALLOW_JVM_EXTENSIONS=false).',
      );
    }
    _validateArtifactPayload(ecosystem, bytes);

    return StagedArtifact(
      stagedId: safeId,
      ecosystem: ecosystem,
      artifactId: artifactId,
      sha256: actualSha256,
      bytes: bytes,
    );
  }

  /// Deletes a staged artifact and its metadata sidecar from disk.
  Future<void> delete(String stagedId) async {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final artifactFile = _resolveFile(safeId, _artifactSuffix);
    if (!await artifactFile.exists()) {
      throw NotFoundError('Staged artifact "$safeId" was not found.');
    }
    await artifactFile.delete();

    final metadataFile = _resolveFile(safeId, _metadataSuffix);
    if (await metadataFile.exists()) {
      await metadataFile.delete();
    }
  }

  /// Lists all currently staged artifact identifiers in sorted order.
  Future<List<String>> listStagedIds() async {
    if (!await stageDirectory.exists()) {
      return const <String>[];
    }
    final ids = <String>[];
    await for (final entity in stageDirectory.list(
      recursive: false,
      followLinks: false,
    )) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        continue;
      }
      final name = path.basename(entity.path);
      if (!name.endsWith(_artifactSuffix) || name.startsWith('.')) {
        continue;
      }
      final stem = name.substring(0, name.length - _artifactSuffix.length);
      if (stem.isNotEmpty) {
        ids.add(stem);
      }
    }
    ids.sort();
    return List<String>.unmodifiable(ids);
  }

  void _validateArtifactPayload(String ecosystem, Uint8List bytes) {
    if (ecosystem == 'tachi') {
      jvmScanner.assertSafe(bytes);
      return;
    }
    if (ecosystem == 'aidoku' || looksLikeZipArchive(bytes)) {
      preflightZipCentralDirectory(
        bytes,
        maxEntries: maxZipEntries,
        maxUncompressedBytes: maxZipUncompressedBytes,
        label: ecosystem,
      );
    }
  }

  Uint8List _decodeBoundedBase64(String rawBase64) {
    final compact = rawBase64.trim();
    if (compact.isEmpty) {
      throw const ValidationError('Artifact base64Bytes must not be empty.');
    }
    final maxBase64Length = ((maxArtifactBytes + 2) ~/ 3) * 4 + 16;
    if (compact.length > maxBase64Length) {
      throw ValidationError(
        'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
      );
    }
    final Uint8List decoded;
    try {
      decoded = base64Decode(compact);
    } on FormatException {
      throw const ValidationError('Artifact base64Bytes is not valid base64.');
    }
    if (decoded.isEmpty) {
      throw const ValidationError('Artifact payload is empty.');
    }
    if (decoded.length > maxArtifactBytes) {
      throw ValidationError(
        'Artifact exceeds maximum allowed size of $maxArtifactBytes bytes.',
      );
    }
    return decoded;
  }

  File _resolveFile(String stagedId, String suffix) {
    final safeId = validateSafeIdentifier(stagedId, fieldName: 'stagedId');
    final resolvedPath = resolvePathWithinRoot(
      stageDirectory,
      '$safeId$suffix',
    );
    return File(resolvedPath);
  }

  String _deriveStagedId(
    String ecosystem,
    String artifactId,
    String sha256HexDigest,
  ) {
    final digestPrefix = sha256HexDigest.substring(0, 12);
    final maxPrefixLength = 128 - digestPrefix.length - 1;
    final rawPrefix = '${ecosystem}_$artifactId';
    final safePrefix = rawPrefix.length <= maxPrefixLength
        ? rawPrefix
        : rawPrefix.substring(0, maxPrefixLength);
    final candidate = '${safePrefix}_$digestPrefix';
    return validateSafeIdentifier(candidate, fieldName: 'stagedId');
  }
}
