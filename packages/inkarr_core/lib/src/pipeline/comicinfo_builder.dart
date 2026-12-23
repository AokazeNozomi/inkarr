import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';
import 'package:xml/xml.dart';

/// Maximum entry count allowed during CBZ preflight inspection.
const int defaultMaxCbzFiles = 5000;

/// Maximum cumulative uncompressed byte quota allowed during CBZ preflight
/// inspection (`8 GiB`).
const int defaultMaxCbzUncompressedBytes = 8 * 1024 * 1024 * 1024;

/// Maximum size accepted when reading an embedded `ComicInfo.xml` (`2 MiB`).
const int maxComicInfoBytes = 2 * 1024 * 1024;

const String comicInfoEntryName = 'ComicInfo.xml';

final RegExp _windowsDrivePrefix = RegExp(r'^[A-Za-z]:');
final Random _random = Random.secure();

/// Immutable metadata model serialized to ComicRack `ComicInfo.xml`.
@immutable
final class ComicInfoMetadata {
  const ComicInfoMetadata({
    required this.title,
    this.series,
    this.summary,
    this.writers = const <String>[],
    this.pencillers = const <String>[],
    this.tags = const <String>[],
    this.languageIso,
    this.pageCount,
    this.web,
    this.isManga = true,
    this.isAdult = false,
    this.number,
    this.volume,
    this.year,
    this.canonicalIds = const <String, String>{},
    this.notes,
  });

  final String title;
  final String? series;
  final String? summary;
  final List<String> writers;
  final List<String> pencillers;
  final List<String> tags;
  final String? languageIso;
  final int? pageCount;
  final String? web;
  final bool isManga;
  final bool isAdult;
  final String? number;
  final int? volume;
  final int? year;
  final Map<String, String> canonicalIds;
  final String? notes;
}

/// Pure XML builder and parser for `ComicInfo.xml` using `package:xml`.
final class ComicInfoBuilder {
  const ComicInfoBuilder._();

  /// Builds a formatted UTF-8 XML document string with proper XML escaping and
  /// control-character stripping.
  static String buildXml(ComicInfoMetadata metadata) {
    final builder = XmlBuilder();
    builder
      ..processing('xml', 'version="1.0" encoding="utf-8"')
      ..element(
        'ComicInfo',
        nest: () {
          void writeElement(String tag, String? rawValue) {
            final sanitized = _stripInvalidXmlChars(rawValue)?.trim();
            if (sanitized != null && sanitized.isNotEmpty) {
              builder.element(tag, nest: sanitized);
            }
          }

          writeElement('Title', metadata.title);
          writeElement('Series', metadata.series ?? metadata.title);
          writeElement('Number', metadata.number);
          if (metadata.volume != null) {
            writeElement('Volume', '${metadata.volume}');
          }
          writeElement('Summary', metadata.summary);
          if (metadata.year != null) {
            writeElement('Year', '${metadata.year}');
          }
          writeElement('Writer', _joinNonEmpty(metadata.writers));
          writeElement('Penciller', _joinNonEmpty(metadata.pencillers));
          writeElement('Tags', _joinNonEmpty(metadata.tags));
          writeElement('LanguageISO', metadata.languageIso);
          if (metadata.pageCount != null && metadata.pageCount! >= 0) {
            writeElement('PageCount', '${metadata.pageCount}');
          }
          writeElement('Web', metadata.web);
          builder.element('Manga', nest: metadata.isManga ? 'Yes' : 'No');
          if (metadata.isAdult) {
            builder.element('AgeRating', nest: 'Adults Only 18+');
          }
          final formattedNotes = _formatNotes(
            canonicalIds: metadata.canonicalIds,
            explicitNotes: metadata.notes,
          );
          writeElement('Notes', formattedNotes);
        },
      );
    return builder.buildDocument().toXmlString(
      pretty: true,
      preserveWhitespace: (XmlNode node) =>
          node is XmlElement &&
          (node.name.local == 'Summary' || node.name.local == 'Notes'),
    );
  }

  /// Parses an existing `ComicInfo.xml` document into [ComicInfoMetadata].
  static ComicInfoMetadata? parseXml(String xmlContent) {
    final XmlDocument document;
    try {
      document = XmlDocument.parse(xmlContent);
    } on XmlException {
      return null;
    }
    final root = document.rootElement;
    if (root.name.local != 'ComicInfo') {
      return null;
    }
    String? readText(String tag) {
      final element = root.getElement(tag);
      final text = element?.innerText.trim();
      return (text == null || text.isEmpty) ? null : text;
    }

    List<String> readCsv(String tag) {
      final raw = readText(tag);
      if (raw == null) {
        return const <String>[];
      }
      return raw
          .split(',')
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty)
          .toList(growable: false);
    }

    final title = readText('Title') ?? readText('Series');
    if (title == null) {
      return null;
    }
    final ageRating = readText('AgeRating')?.toLowerCase() ?? '';
    final isAdult =
        ageRating.contains('18+') ||
        ageRating.contains('adults only') ||
        ageRating == 'x';
    final mangaFlag = readText('Manga')?.toLowerCase();
    final notes = readText('Notes');
    final canonicalIds = parseCanonicalIdsFromNotes(notes);

    return ComicInfoMetadata(
      title: title,
      series: readText('Series'),
      summary: readText('Summary'),
      writers: readCsv('Writer'),
      pencillers: readCsv('Penciller'),
      tags: readCsv('Tags'),
      languageIso: readText('LanguageISO'),
      pageCount: int.tryParse(readText('PageCount') ?? ''),
      web: readText('Web'),
      isManga: mangaFlag != 'no',
      isAdult: isAdult,
      number: readText('Number'),
      volume: int.tryParse(readText('Volume') ?? ''),
      year: int.tryParse(readText('Year') ?? ''),
      canonicalIds: canonicalIds,
      notes: notes,
    );
  }

  /// Extracts canonical identifier pairs such as `AniList:12345` or
  /// `DLsite:RJ01234567` from a `ComicInfo.xml` `Notes` field.
  static Map<String, String> parseCanonicalIdsFromNotes(String? notes) {
    if (notes == null || notes.trim().isEmpty) {
      return const <String, String>{};
    }
    final result = <String, String>{};
    final pattern = RegExp(r'([A-Za-z][A-Za-z0-9._-]{1,39}):([A-Za-z0-9._-]+)');
    for (final match in pattern.allMatches(notes)) {
      final rawKey = match.group(1)!.toLowerCase();
      final value = match.group(2)!;
      if (rawKey == 'http' || rawKey == 'https') {
        continue;
      }
      result[rawKey] = value;
    }
    return result;
  }

  static String? _formatNotes({
    required Map<String, String> canonicalIds,
    String? explicitNotes,
  }) {
    final parts = <String>[];
    final sortedKeys = canonicalIds.keys.toList()..sort();
    for (final key in sortedKeys) {
      final value = canonicalIds[key]?.trim();
      if (value == null || value.isEmpty) {
        continue;
      }
      final label = _displayProviderLabel(key);
      parts.add('$label:$value');
    }
    final cleanedExplicit = _stripInvalidXmlChars(explicitNotes)?.trim();
    if (cleanedExplicit != null && cleanedExplicit.isNotEmpty) {
      parts.add(cleanedExplicit);
    }
    if (parts.isEmpty) {
      return null;
    }
    return parts.join('; ');
  }

  static String _displayProviderLabel(String providerKey) =>
      switch (providerKey.trim().toLowerCase()) {
        'anilist' => 'AniList',
        'dlsite' => 'DLsite',
        'mal' || 'myanimelist' => 'MAL',
        'mangadex' => 'MangaDex',
        'mu' || 'mangaupdates' => 'MangaUpdates',
        _ => providerKey.trim(),
      };

  static String? _joinNonEmpty(List<String> values) {
    final cleaned = values
        .map((item) => _stripInvalidXmlChars(item)?.trim() ?? '')
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
    if (cleaned.isEmpty) {
      return null;
    }
    return cleaned.join(', ');
  }

  static String? _stripInvalidXmlChars(String? raw) {
    if (raw == null) {
      return null;
    }
    final buffer = StringBuffer();
    for (final rune in raw.runes) {
      final allowed =
          rune == 0x09 ||
          rune == 0x0A ||
          rune == 0x0D ||
          (rune >= 0x20 && rune <= 0xD7FF) ||
          (rune >= 0xE000 && rune <= 0xFFFD) ||
          (rune >= 0x10000 && rune <= 0x10FFFF);
      if (allowed) {
        buffer.writeCharCode(rune);
      }
    }
    return buffer.toString();
  }
}

/// Validates and streams existing entries of [cbzFile] into a sibling temporary
/// archive with a refreshed `ComicInfo.xml`, then atomically replaces [cbzFile]
/// with container-compatible `0664` permissions.
///
/// Never buffers the entire CBZ archive into memory.
Future<File> injectComicInfoIntoCbz(
  File cbzFile,
  ComicInfoMetadata metadata, {
  int maxFiles = defaultMaxCbzFiles,
  int maxUncompressedBytes = defaultMaxCbzUncompressedBytes,
}) async {
  _rejectSymlinkPath(cbzFile);
  if (!await cbzFile.exists()) {
    throw NotFoundError('CBZ file "${cbzFile.path}" was not found.');
  }

  final xmlBytes = utf8.encode(ComicInfoBuilder.buildXml(metadata));
  final parent = cbzFile.parent;
  await parent.create(recursive: true);
  applyContainerPermissions(parent.path, isDirectory: true);

  final tempName = '.${path.basename(cbzFile.path)}.${_randomHexToken()}.tmp';
  final tempFile = File(path.join(parent.path, tempName));
  var tempCreated = false;
  InputFileStream? inputStream;
  OutputFileStream? outputStream;

  try {
    inputStream = InputFileStream(cbzFile.path);
    _preflightZipEntries(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    );

    await tempFile.create(exclusive: true);
    tempCreated = true;
    outputStream = OutputFileStream(tempFile.path);
    final encoder = ZipEncoder(streamed: true);
    encoder.startEncode(outputStream);

    final directory = ZipDirectory();
    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: true,
    )) {
      final normalizedPath = _validateStrictZipEntryPath(header.filename);
      if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
        continue;
      }
      final zipFile = header.file;
      if (zipFile == null) {
        continue;
      }
      final isDirectory = _isDirectoryHeader(header);
      if (isDirectory) {
        final dirEntry = ArchiveFile.directory('$normalizedPath/');
        encoder.add(dirEntry, autoClose: false);
        continue;
      }
      final entry = ArchiveFile.file(
        normalizedPath,
        zipFile.uncompressedSize,
        zipFile,
      );
      entry.compression = zipFile.compressionMethod;
      entry.crc32 = zipFile.crc32;
      final unixMode = header.externalFileAttributes >> 16;
      if (unixMode != 0) {
        entry.mode = unixMode;
      }
      encoder.add(entry, autoClose: false);
    }

    final comicInfoEntry = ArchiveFile.bytes(comicInfoEntryName, xmlBytes)
      ..compression = CompressionType.deflate;
    encoder.add(comicInfoEntry);
    encoder.endEncode();

    await outputStream.close();
    outputStream = null;
    await inputStream.close();
    inputStream = null;

    applyContainerPermissions(tempFile.path, mode: containerFileMode);
    final promoted = await tempFile.rename(cbzFile.path);
    applyContainerPermissions(promoted.path, mode: containerFileMode);
    return promoted;
  } catch (error) {
    if (outputStream != null) {
      try {
        await outputStream.close();
      } on Object {
        // Best-effort close before deleting staging file.
      }
    }
    if (inputStream != null) {
      try {
        await inputStream.close();
      } on Object {
        // Best-effort close.
      }
    }
    if (tempCreated && await tempFile.exists()) {
      try {
        await tempFile.delete();
      } on FileSystemException {
        // Best-effort cleanup of temp file.
      }
    }
    if (error is DomainError) {
      rethrow;
    }
    if (error is ArchiveException) {
      throw ValidationError('Invalid CBZ archive: ${error.message}');
    }
    rethrow;
  }
}

/// Counts entries and optionally reads bounded `ComicInfo.xml` from [cbzFile]
/// using streaming central-directory inspection.
Future<CbzInspectionSummary> inspectCbzFile(
  File cbzFile, {
  int maxFiles = defaultMaxCbzFiles,
  int maxUncompressedBytes = defaultMaxCbzUncompressedBytes,
}) async {
  _rejectSymlinkPath(cbzFile);
  final inputStream = InputFileStream(cbzFile.path);
  try {
    final preflight = _preflightZipEntries(
      inputStream,
      maxFiles: maxFiles,
      maxUncompressedBytes: maxUncompressedBytes,
    );
    ComicInfoMetadata? comicInfo;
    if (preflight.hasComicInfo) {
      final directory = ZipDirectory();
      for (final header in directory.headers(
        inputStream,
        verify: true,
        files: true,
      )) {
        final normalizedPath = _validateStrictZipEntryPath(header.filename);
        if (normalizedPath.toLowerCase() != comicInfoEntryName.toLowerCase()) {
          continue;
        }
        if (header.uncompressedSize > maxComicInfoBytes) {
          throw const ValidationError(
            'Embedded ComicInfo.xml exceeds maximum size limit.',
          );
        }
        final zipFile = header.file;
        if (zipFile != null) {
          final output = _BoundedOutputMemoryStream(maxComicInfoBytes);
          zipFile.decompress(output);
          final xmlText = utf8.decode(
            output.takeBytes(),
            allowMalformed: false,
          );
          comicInfo = ComicInfoBuilder.parseXml(xmlText);
        }
        break;
      }
    }
    return CbzInspectionSummary(
      imagePageCount: preflight.imagePageCount,
      comicInfo: comicInfo,
    );
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid CBZ archive: ${error.message}');
  } on FormatException {
    return const CbzInspectionSummary(imagePageCount: 0);
  } finally {
    await inputStream.close();
  }
}

/// Summary extracted during CBZ inspection.
@immutable
final class CbzInspectionSummary {
  const CbzInspectionSummary({required this.imagePageCount, this.comicInfo});

  final int imagePageCount;
  final ComicInfoMetadata? comicInfo;
}

final class _PreflightResult {
  const _PreflightResult({
    required this.imagePageCount,
    required this.hasComicInfo,
  });

  final int imagePageCount;
  final bool hasComicInfo;
}

const Set<String> _imageExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.gif',
  '.bmp',
};

_PreflightResult _preflightZipEntries(
  InputFileStream inputStream, {
  required int maxFiles,
  required int maxUncompressedBytes,
}) {
  if (inputStream.length <= 0) {
    throw const ValidationError('CBZ archive is empty.');
  }
  final directory = ZipDirectory();
  final seenPaths = <String>{};
  var entryCount = 0;
  var totalUncompressedBytes = 0;
  var imagePageCount = 0;
  var hasComicInfo = false;

  for (final header in directory.headers(
    inputStream,
    verify: true,
    files: false,
  )) {
    if ((header.generalPurposeBitFlag & ZipEncoder.fileEncryptionBit) != 0) {
      throw ForbiddenError(
        'Encrypted entries are forbidden in CBZ archive: ${header.filename}',
      );
    }
    final unixMode = header.externalFileAttributes >> 16;
    final fileType = unixMode & 0xF000;
    if (fileType == 0xA000) {
      throw ForbiddenError(
        'Blocked symlink entry in CBZ archive: ${header.filename}',
      );
    }
    if (unixMode != 0 &&
        fileType != 0 &&
        fileType != 0x8000 &&
        fileType != 0x4000) {
      throw ForbiddenError(
        'Blocked non-regular entry in CBZ archive: ${header.filename}',
      );
    }

    final normalizedPath = _validateStrictZipEntryPath(header.filename);
    if (!seenPaths.add(normalizedPath.toLowerCase())) {
      throw ValidationError(
        'Duplicate entry path in CBZ archive: $normalizedPath',
      );
    }

    entryCount += 1;
    if (entryCount > maxFiles) {
      throw ValidationError(
        'CBZ archive exceeds maximum entry count ($maxFiles).',
      );
    }

    if (_isDirectoryHeader(header)) {
      continue;
    }
    if (header.uncompressedSize < 0 ||
        header.uncompressedSize >
            maxUncompressedBytes - totalUncompressedBytes) {
      throw ValidationError(
        'CBZ archive exceeds maximum uncompressed size ($maxUncompressedBytes bytes).',
      );
    }
    totalUncompressedBytes += header.uncompressedSize;

    if (normalizedPath.toLowerCase() == comicInfoEntryName.toLowerCase()) {
      hasComicInfo = true;
    } else if (_imageExtensions.contains(
      path.extension(normalizedPath).toLowerCase(),
    )) {
      imagePageCount += 1;
    }
  }

  if (directory.filePosition < 0) {
    throw const ValidationError('File is not a valid ZIP/CBZ archive.');
  }

  return _PreflightResult(
    imagePageCount: imagePageCount,
    hasComicInfo: hasComicInfo,
  );
}

bool _isDirectoryHeader(ZipFileHeader header) {
  final unixMode = header.externalFileAttributes >> 16;
  final fileType = unixMode & 0xF000;
  return header.filename.endsWith('/') ||
      ((header.versionMadeBy >> 8) == 0 &&
          (header.externalFileAttributes & 0x10) != 0) ||
      (unixMode != 0 && fileType == 0x4000);
}

String _validateStrictZipEntryPath(String rawPath) {
  if (rawPath.isEmpty || _containsControlCharacters(rawPath)) {
    throw ForbiddenError('Invalid relative path in CBZ archive: "$rawPath".');
  }
  if (rawPath.contains(r'\')) {
    throw ForbiddenError(
      'Backslashes are forbidden in CBZ archive path: "$rawPath".',
    );
  }
  if (rawPath.startsWith('/') || _windowsDrivePrefix.hasMatch(rawPath)) {
    throw ForbiddenError(
      'Absolute paths are forbidden in CBZ archive: "$rawPath".',
    );
  }
  var candidate = rawPath;
  if (candidate.endsWith('/')) {
    candidate = candidate.substring(0, candidate.length - 1);
    if (candidate.isEmpty) {
      throw ForbiddenError('Invalid empty path in CBZ archive: "$rawPath".');
    }
  }
  for (final segment in candidate.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw ForbiddenError('Unsafe path segment in CBZ archive: "$rawPath".');
    }
  }
  return candidate;
}

void _rejectSymlinkPath(File file) {
  if (FileSystemEntity.typeSync(file.parent.path, followLinks: false) ==
          FileSystemEntityType.link ||
      FileSystemEntity.typeSync(file.path, followLinks: false) ==
          FileSystemEntityType.link) {
    throw const ForbiddenError('Refusing to read or write symlinked CBZ path.');
  }
}

bool _containsControlCharacters(String value) {
  for (var index = 0; index < value.length; index++) {
    final codeUnit = value.codeUnitAt(index);
    if (codeUnit < 0x20 || codeUnit == 0x7F) {
      return true;
    }
  }
  return false;
}

String _randomHexToken() {
  final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

final class _BoundedOutputMemoryStream extends OutputStream {
  _BoundedOutputMemoryStream(this.maxBytes)
    : super(byteOrder: ByteOrder.littleEndian);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _written = 0;

  void _reserve(int count) {
    if (count < 0 || count > maxBytes - _written) {
      throw const ValidationError(
        'Embedded ComicInfo.xml exceeds maximum size limit.',
      );
    }
    _written += count;
  }

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  int get length => _written;

  @override
  void clear() {
    _builder.clear();
    _written = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    _builder.addByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _reserve(count);
    if (count == bytes.length) {
      _builder.add(bytes);
    } else {
      _builder.add(bytes.sublist(0, count));
    }
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    final count = end - start;
    _reserve(count);
    _builder.add(Uint8List.sublistView(bytes, start, end));
  }

  @override
  void writeStream(InputStream stream) {
    _reserve(stream.length);
    _builder.add(stream.toUint8List());
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final snapshot = _builder.toBytes();
    return Uint8List.sublistView(snapshot, start, end);
  }
}
