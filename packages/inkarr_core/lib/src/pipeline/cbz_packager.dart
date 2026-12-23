import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/komga_notifier.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'comicinfo_builder.dart';
import 'image_magic.dart';

/// Input describing a single CBZ packaging job from a directory of pages.
@immutable
final class CbzPackageRequest {
  const CbzPackageRequest({
    required this.providerId,
    required this.externalId,
    required this.title,
    this.subtitle,
    this.series,
    this.chapterLabel,
    this.chapterNumber,
    this.volumeNumber,
    this.canonicalIds = const <String, String>{},
    this.authors = const <String>[],
    this.artists = const <String>[],
    this.tags = const <String>[],
    this.language,
    this.summary,
    this.webUrl,
    this.year,
    required this.isAdult,
    required this.isOneshot,
    required this.sourceDirectory,
  });

  final String providerId;
  final String externalId;
  final String title;
  final String? subtitle;
  final String? series;
  final String? chapterLabel;
  final String? chapterNumber;
  final int? volumeNumber;
  final Map<String, String> canonicalIds;
  final List<String> authors;
  final List<String> artists;
  final List<String> tags;
  final String? language;
  final String? summary;
  final String? webUrl;
  final int? year;
  final bool isAdult;
  final bool isOneshot;
  final Directory sourceDirectory;
}

/// Result emitted after atomically promoting a packaged `.cbz` file.
@immutable
final class CbzPackageResult {
  const CbzPackageResult({
    required this.workRecord,
    required this.cbzFile,
    required this.pageCount,
    this.warnings = const <String>[],
  });

  final MangaWorkRecord workRecord;
  final File cbzFile;
  final int pageCount;
  final List<String> warnings;
}

/// Packages magic-byte-verified raster page sets into deterministic `.cbz`
/// archives with embedded `ComicInfo.xml`, promotes them atomically with
/// container-compatible `0664`/`0775` permissions, and indexes existing CBZs.
final class CbzPackager {
  CbzPackager({
    required this.mangaDirectory,
    required this.doujinshiDirectory,
    required this.database,
    required this.komgaNotifier,
    Logger? logger,
  }) : _logger = logger ?? Logger('inkarr.packager');

  static const Set<String> _rejectedMarkupExtensions = <String>{
    '.html',
    '.htm',
    '.xhtml',
    '.svg',
    '.svgz',
    '.js',
    '.mjs',
  };
  static final RegExp _idFilenamePattern = RegExp(
    r'\s-ID\s+([A-Za-z0-9._-]+)$',
    caseSensitive: false,
  );
  static final RegExp _rjBracketPattern = RegExp(
    r'\[((?:RJ|BJ|VJ)\d{6,8})\]',
    caseSensitive: false,
  );
  static final RegExp _rjAnyPattern = RegExp(
    r'(?<![A-Za-z0-9])((?:RJ|BJ|VJ)\d{6,8})(?![A-Za-z0-9])',
    caseSensitive: false,
  );
  static final RegExp _numberChunkPattern = RegExp(r'(\d+|\D+)');
  static final Random _random = Random.secure();

  final Directory mangaDirectory;
  final Directory doujinshiDirectory;
  final InkarrDatabase database;
  final KomgaNotifier komgaNotifier;
  final Logger _logger;

  /// Collects, magic-byte validates, naturally sorts, and packages raster pages
  /// from [request.sourceDirectory] into a deterministic `.cbz` archive.
  ///
  /// Throws [ValidationError] if any image or markup file fails magic-byte
  /// raster validation or if no valid raster pages are found.
  Future<CbzPackageResult> packageDirectory(CbzPackageRequest request) async {
    final source = request.sourceDirectory;
    if (!await source.exists()) {
      throw NotFoundError('Source directory "${source.path}" does not exist.');
    }

    final discoveredPages = <_ValidatedPageSource>[];
    final warnings = <String>[];
    await for (final entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      final entityType = FileSystemEntity.typeSync(
        entity.path,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.link) {
        throw const ForbiddenError(
          'Refusing to package symlink inside manga source directory.',
        );
      }
      if (entityType != FileSystemEntityType.file) {
        continue;
      }
      final baseName = path.basename(entity.path);
      if (baseName.startsWith('.')) {
        continue;
      }
      final extension = path.extension(baseName).toLowerCase();
      if (_rejectedMarkupExtensions.contains(extension)) {
        throw ValidationError(
          'Rejected non-raster file "$baseName" in manga source directory.',
        );
      }

      final file = File(entity.path);
      final headerBytes = await _readLeadingBytes(file, 16);
      final detected = detectRasterImage(headerBytes);
      if (detected == null) {
        if (rasterImageExtensions.contains(extension)) {
          throw ValidationError(
            'File "$baseName" claims to be an image but failed raster magic-byte verification.',
          );
        }
        // Ignore harmless sidecar metadata files (e.g. readme.txt, ComicInfo.xml).
        if (extension == '.txt' ||
            extension == '.xml' ||
            extension == '.json' ||
            extension == '.nfo') {
          continue;
        }
        warnings.add('Skipped non-raster file "$baseName".');
        continue;
      }

      final relativePath = path.relative(entity.path, from: source.path);
      discoveredPages.add(
        _ValidatedPageSource(
          file: file,
          relativeKey: relativePath.replaceAll(r'\', '/'),
          extension: detected.extension,
        ),
      );
    }

    if (discoveredPages.isEmpty) {
      throw const ValidationError(
        'Source directory contains no valid raster image pages.',
      );
    }

    discoveredPages.sort(
      (left, right) => _compareNatural(left.relativeKey, right.relativeKey),
    );

    final targetFile = _computeTargetCbzFile(request);
    final parentDir = targetFile.parent;
    await parentDir.create(recursive: true);
    applyContainerPermissions(parentDir.path, isDirectory: true);
    if (request.isOneshot) {
      applyContainerPermissions(doujinshiDirectory.path, isDirectory: true);
    } else {
      applyContainerPermissions(mangaDirectory.path, isDirectory: true);
    }

    final metadata = ComicInfoMetadata(
      title: request.title,
      series: request.series ?? request.title,
      summary: request.summary,
      writers: request.authors,
      pencillers: request.artists,
      tags: request.tags,
      languageIso: request.language,
      pageCount: discoveredPages.length,
      web: request.webUrl,
      isManga: true,
      isAdult: request.isAdult,
      number: request.chapterNumber,
      volume: request.volumeNumber,
      year: request.year,
      canonicalIds: <String, String>{
        request.providerId: request.externalId,
        ...request.canonicalIds,
      },
    );
    final xmlBytes = ComicInfoBuilder.buildXml(metadata);

    final tempName =
        '.${path.basename(targetFile.path)}.${_randomHexToken()}.tmp';
    final tempFile = File(path.join(parentDir.path, tempName));
    var tempCreated = false;
    OutputFileStream? outputStream;
    final width = max(4, discoveredPages.length.toString().length);

    try {
      await tempFile.create(exclusive: true);
      tempCreated = true;
      outputStream = OutputFileStream(tempFile.path);
      final encoder = ZipEncoder(streamed: true)..startEncode(outputStream);

      for (var index = 0; index < discoveredPages.length; index++) {
        final page = discoveredPages[index];
        final entryName =
            '${(index + 1).toString().padLeft(width, '0')}${page.extension}';
        final inputStream = InputFileStream(page.file.path);
        try {
          final archiveFile = ArchiveFile.stream(entryName, inputStream)
            ..compression = CompressionType.none;
          encoder.add(archiveFile);
        } finally {
          await inputStream.close();
        }
      }

      final comicInfoFile = ArchiveFile.string(comicInfoEntryName, xmlBytes)
        ..compression = CompressionType.deflate;
      encoder
        ..add(comicInfoFile)
        ..endEncode();

      await outputStream.close();
      outputStream = null;

      applyContainerPermissions(tempFile.path, mode: containerFileMode);
      final promoted = await tempFile.rename(targetFile.path);
      applyContainerPermissions(promoted.path, mode: containerFileMode);

      final rootDir = request.isOneshot ? doujinshiDirectory : mangaDirectory;
      final relativePrefix = request.isOneshot ? 'doujinshi' : 'manga';
      final innerRelative = path
          .relative(promoted.path, from: rootDir.path)
          .replaceAll(r'\', '/');
      final storedRelative = '$relativePrefix/$innerRelative';

      final existing = database.works.findByKey(
        request.providerId,
        request.externalId,
      );
      var totalPages = discoveredPages.length;
      var totalChapters = 1;
      if (!request.isOneshot) {
        totalPages = 0;
        totalChapters = 0;
        await for (final entity in parentDir.list(
          recursive: false,
          followLinks: false,
        )) {
          final type = FileSystemEntity.typeSync(
            entity.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.file) {
            continue;
          }
          final baseName = path.basename(entity.path);
          if (baseName.startsWith('.') ||
              !baseName.toLowerCase().endsWith('.cbz')) {
            continue;
          }
          if (path.normalize(entity.path) == path.normalize(promoted.path)) {
            totalChapters += 1;
            totalPages += discoveredPages.length;
            continue;
          }
          try {
            final summary = await inspectCbzFile(File(entity.path));
            totalChapters += 1;
            totalPages += summary.imagePageCount;
          } on DomainError catch (error) {
            _logger.warning(
              'Skipping invalid sibling CBZ "${entity.path}": ${error.message}',
            );
          }
        }
      }
      final recordRelativePath = request.isOneshot
          ? storedRelative
          : '$relativePrefix/${path.basename(parentDir.path)}';

      final record = MangaWorkRecord(
        externalId: request.externalId,
        providerId: request.providerId,
        canonicalIds: <String, String>{
          ...?existing?.canonicalIds,
          request.providerId: request.externalId,
          ...request.canonicalIds,
        },
        title: request.title,
        subtitle: request.subtitle ?? existing?.subtitle,
        authors: request.authors.isNotEmpty
            ? request.authors
            : (existing?.authors ?? const <String>[]),
        artists: request.artists.isNotEmpty
            ? request.artists
            : (existing?.artists ?? const <String>[]),
        tags: request.tags.isNotEmpty
            ? request.tags
            : (existing?.tags ?? const <String>[]),
        language: request.language ?? existing?.language,
        isAdult: request.isAdult,
        relativePath: recordRelativePath,
        pageCount: totalPages,
        chapterCount: totalChapters,
        komgaBookId: existing?.komgaBookId,
        komgaSeriesId: existing?.komgaSeriesId,
        hydratedSource: existing?.hydratedSource,
        hydratedExternalId: existing?.hydratedExternalId,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      );
      database.works.upsert(record);
      komgaNotifier.scheduleScan();

      return CbzPackageResult(
        workRecord: record,
        cbzFile: promoted,
        pageCount: discoveredPages.length,
        warnings: warnings,
      );
    } catch (_) {
      if (outputStream != null) {
        try {
          await outputStream.close();
        } on Object {
          // Best-effort close.
        }
      }
      if (tempCreated && await tempFile.exists()) {
        try {
          await tempFile.delete();
        } on FileSystemException {
          // Best-effort cleanup.
        }
      }
      rethrow;
    }
  }

  /// Scans both `DOUJINSHI_DIR` and `MANGA_DIR` for existing `.cbz` archives
  /// (including `-ID <id>.cbz` and `[RJxxxxxx]` patterns) and indexes them into
  /// `manga_works`.
  Future<int> scanLibrary() async {
    var indexedCount = 0;
    indexedCount += await _scanRoot(
      rootDirectory: doujinshiDirectory,
      prefix: 'doujinshi',
      defaultIsAdult: true,
    );
    indexedCount += await _scanRoot(
      rootDirectory: mangaDirectory,
      prefix: 'manga',
      defaultIsAdult: false,
    );
    if (indexedCount > 0) {
      komgaNotifier.scheduleScan();
    }
    return indexedCount;
  }

  /// Resolves the promoted `.cbz` file(s) belonging to [work] safely within
  /// `DOUJINSHI_DIR` or `MANGA_DIR`.
  Future<List<File>> resolveWorkCbzFiles(MangaWorkRecord work) async {
    final relative = work.relativePath.replaceAll(r'\', '/');
    final Directory root;
    final String innerPath;
    if (relative.startsWith('doujinshi/')) {
      root = doujinshiDirectory;
      innerPath = relative.substring('doujinshi/'.length);
    } else if (relative.startsWith('manga/')) {
      root = mangaDirectory;
      innerPath = relative.substring('manga/'.length);
    } else {
      throw ForbiddenError(
        'Unrecognized library root prefix in "${work.relativePath}".',
      );
    }
    final resolved = resolvePathWithinRoot(root, innerPath);
    final entityType = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (entityType == FileSystemEntityType.link) {
      throw const ForbiddenError('Refusing to operate on symlinked work path.');
    }
    if (entityType == FileSystemEntityType.file) {
      return <File>[File(resolved)];
    }
    if (entityType == FileSystemEntityType.directory) {
      final files = <File>[];
      await for (final entity in Directory(
        resolved,
      ).list(recursive: false, followLinks: false)) {
        if (FileSystemEntity.typeSync(entity.path, followLinks: false) ==
                FileSystemEntityType.file &&
            entity.path.toLowerCase().endsWith('.cbz')) {
          files.add(File(entity.path));
        }
      }
      files.sort((left, right) => _compareNatural(left.path, right.path));
      return files;
    }
    throw NotFoundError(
      'Promoted library path "${work.relativePath}" missing.',
    );
  }

  Future<int> _scanRoot({
    required Directory rootDirectory,
    required String prefix,
    required bool defaultIsAdult,
  }) async {
    if (!await rootDirectory.exists()) {
      return 0;
    }
    var count = 0;
    final seriesGroups = <String, List<File>>{};
    await for (final entity in rootDirectory.list(
      recursive: true,
      followLinks: false,
    )) {
      final entityType = FileSystemEntity.typeSync(
        entity.path,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.file) {
        continue;
      }
      final relative = path
          .relative(entity.path, from: rootDirectory.path)
          .replaceAll(r'\', '/');
      if (relative.split('/').any((segment) => segment.startsWith('.'))) {
        continue;
      }
      if (!relative.toLowerCase().endsWith('.cbz')) {
        continue;
      }
      if (prefix == 'manga' && relative.contains('/')) {
        final seriesFolder = relative.split('/').first;
        seriesGroups
            .putIfAbsent(seriesFolder, () => <File>[])
            .add(File(entity.path));
      } else {
        final ok = await _indexSingleCbz(
          cbzFile: File(entity.path),
          storedRelativePath: '$prefix/$relative',
          defaultIsAdult: defaultIsAdult,
        );
        if (ok) {
          count += 1;
        }
      }
    }

    for (final entry in seriesGroups.entries) {
      final ok = await _indexSeriesDirectory(
        seriesFolder: entry.key,
        cbzFiles: entry.value,
        storedRelativePath: '$prefix/${entry.key}',
        defaultIsAdult: defaultIsAdult,
      );
      if (ok) {
        count += 1;
      }
    }
    return count;
  }

  Future<bool> _indexSingleCbz({
    required File cbzFile,
    required String storedRelativePath,
    required bool defaultIsAdult,
  }) async {
    final CbzInspectionSummary summary;
    try {
      summary = await inspectCbzFile(cbzFile);
    } on DomainError catch (error) {
      _logger.warning(
        'Skipping invalid CBZ "${cbzFile.path}": ${error.message}',
      );
      return false;
    }

    final stem = path.basenameWithoutExtension(cbzFile.path);
    final extracted = _parseFilenameIdentity(stem);
    final comicInfo = summary.comicInfo;
    final canonicalIds = <String, String>{
      ...?comicInfo?.canonicalIds,
      if (extracted.rjCode != null) 'dlsite': extracted.rjCode!,
    };
    final providerId = extracted.rjCode != null
        ? 'dlsite'
        : (canonicalIds.isNotEmpty ? canonicalIds.keys.first : 'local');
    final externalId =
        extracted.explicitId ??
        extracted.rjCode ??
        canonicalIds[providerId] ??
        sanitizePathSegment(stem, fallback: 'cbz');
    final title = comicInfo?.title ?? extracted.cleanTitle;

    final existing = database.works.findByKey(providerId, externalId);
    database.works.upsert(
      MangaWorkRecord(
        externalId: externalId,
        providerId: providerId,
        canonicalIds: <String, String>{
          ...?existing?.canonicalIds,
          providerId: externalId,
          ...canonicalIds,
        },
        title: title,
        subtitle: existing?.subtitle,
        authors: comicInfo?.writers ?? existing?.authors ?? const <String>[],
        artists: comicInfo?.pencillers ?? existing?.artists ?? const <String>[],
        tags: comicInfo?.tags ?? existing?.tags ?? const <String>[],
        language: comicInfo?.languageIso ?? existing?.language,
        isAdult: comicInfo?.isAdult ?? existing?.isAdult ?? defaultIsAdult,
        relativePath: storedRelativePath,
        pageCount: summary.imagePageCount,
        chapterCount: 1,
        komgaBookId: existing?.komgaBookId,
        komgaSeriesId: existing?.komgaSeriesId,
        hydratedSource: existing?.hydratedSource,
        hydratedExternalId: existing?.hydratedExternalId,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    return true;
  }

  Future<bool> _indexSeriesDirectory({
    required String seriesFolder,
    required List<File> cbzFiles,
    required String storedRelativePath,
    required bool defaultIsAdult,
  }) async {
    cbzFiles.sort((left, right) => _compareNatural(left.path, right.path));
    var totalPages = 0;
    var validChapters = 0;
    ComicInfoMetadata? primaryInfo;
    for (final file in cbzFiles) {
      try {
        final summary = await inspectCbzFile(file);
        totalPages += summary.imagePageCount;
        validChapters += 1;
        primaryInfo ??= summary.comicInfo;
      } on DomainError catch (error) {
        _logger.warning(
          'Skipping invalid CBZ "${file.path}": ${error.message}',
        );
      }
    }
    if (validChapters == 0) {
      return false;
    }

    final extracted = _parseFilenameIdentity(seriesFolder);
    final canonicalIds = <String, String>{
      ...?primaryInfo?.canonicalIds,
      if (extracted.rjCode != null) 'dlsite': extracted.rjCode!,
    };
    final providerId = extracted.rjCode != null
        ? 'dlsite'
        : (canonicalIds.isNotEmpty ? canonicalIds.keys.first : 'local');
    final externalId =
        extracted.explicitId ??
        extracted.rjCode ??
        canonicalIds[providerId] ??
        sanitizePathSegment(seriesFolder, fallback: 'series');
    final title =
        primaryInfo?.series ?? primaryInfo?.title ?? extracted.cleanTitle;

    final existing = database.works.findByKey(providerId, externalId);
    database.works.upsert(
      MangaWorkRecord(
        externalId: externalId,
        providerId: providerId,
        canonicalIds: <String, String>{
          ...?existing?.canonicalIds,
          providerId: externalId,
          ...canonicalIds,
        },
        title: title,
        subtitle: existing?.subtitle,
        authors: primaryInfo?.writers ?? existing?.authors ?? const <String>[],
        artists:
            primaryInfo?.pencillers ?? existing?.artists ?? const <String>[],
        tags: primaryInfo?.tags ?? existing?.tags ?? const <String>[],
        language: primaryInfo?.languageIso ?? existing?.language,
        isAdult: primaryInfo?.isAdult ?? existing?.isAdult ?? defaultIsAdult,
        relativePath: storedRelativePath,
        pageCount: totalPages,
        chapterCount: validChapters,
        komgaBookId: existing?.komgaBookId,
        komgaSeriesId: existing?.komgaSeriesId,
        hydratedSource: existing?.hydratedSource,
        hydratedExternalId: existing?.hydratedExternalId,
        updatedAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    return true;
  }

  File _computeTargetCbzFile(CbzPackageRequest request) {
    final safeId = sanitizePathSegment(
      request.externalId,
      maxBytes: 64,
      fallback: 'work',
    );
    if (request.isOneshot) {
      final safeTitle = sanitizePathSegment(
        request.title,
        maxBytes: 110,
        fallback: safeId,
      );
      final fileName = sanitizeFilename(
        '$safeTitle -ID $safeId.cbz',
        fallback: '$safeId.cbz',
      );
      return File(resolvePathWithinRoot(doujinshiDirectory, fileName));
    }
    final safeSeries = sanitizePathSegment(
      request.series ?? request.title,
      maxBytes: 110,
      fallback: safeId,
    );
    final chapterName = sanitizeFilename(
      '${request.chapterLabel ?? request.title}.cbz',
      fallback: 'chapter.cbz',
    );
    final resolvedPath = resolvePathWithinRoot(
      mangaDirectory,
      path.posix.join(safeSeries, chapterName),
    );
    return File(resolvedPath);
  }

  static _ParsedFilenameIdentity _parseFilenameIdentity(String stem) {
    var working = stem.trim();
    String? explicitId;
    final idMatch = _idFilenamePattern.firstMatch(working);
    if (idMatch != null) {
      explicitId = idMatch.group(1);
      working = working.substring(0, idMatch.start).trim();
    }
    String? rjCode;
    final bracketMatch = _rjBracketPattern.firstMatch(working);
    if (bracketMatch != null) {
      rjCode = bracketMatch.group(1)!.toUpperCase();
    } else {
      final anyMatch = _rjAnyPattern.firstMatch(working);
      if (anyMatch != null) {
        rjCode = anyMatch.group(1)!.toUpperCase();
      }
    }
    return _ParsedFilenameIdentity(
      cleanTitle: working.isEmpty ? stem.trim() : working,
      explicitId: explicitId,
      rjCode: rjCode,
    );
  }

  static Future<List<int>> _readLeadingBytes(File file, int count) async {
    final raf = await file.open();
    try {
      return await raf.read(count);
    } finally {
      await raf.close();
    }
  }

  static int _compareNatural(String left, String right) {
    final leftMatches = _numberChunkPattern
        .allMatches(left.toLowerCase())
        .map((match) => match.group(0)!)
        .toList(growable: false);
    final rightMatches = _numberChunkPattern
        .allMatches(right.toLowerCase())
        .map((match) => match.group(0)!)
        .toList(growable: false);
    final limit = min(leftMatches.length, rightMatches.length);
    for (var index = 0; index < limit; index++) {
      final leftPart = leftMatches[index];
      final rightPart = rightMatches[index];
      if (leftPart == rightPart) {
        continue;
      }
      final leftNumber = BigInt.tryParse(leftPart);
      final rightNumber = BigInt.tryParse(rightPart);
      if (leftNumber != null && rightNumber != null) {
        final compared = leftNumber.compareTo(rightNumber);
        if (compared != 0) {
          return compared;
        }
      }
      return leftPart.compareTo(rightPart);
    }
    return leftMatches.length.compareTo(rightMatches.length);
  }

  static String _randomHexToken() {
    final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

final class _ValidatedPageSource {
  const _ValidatedPageSource({
    required this.file,
    required this.relativeKey,
    required this.extension,
  });

  final File file;
  final String relativeKey;
  final String extension;
}

final class _ParsedFilenameIdentity {
  const _ParsedFilenameIdentity({
    required this.cleanTitle,
    this.explicitId,
    this.rjCode,
  });

  final String cleanTitle;
  final String? explicitId;
  final String? rjCode;
}
