import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'host_policy.dart';

/// Returns `true` when [bytes] begin with a ZIP local, empty-archive, or
/// spanned-archive signature.
bool looksLikeZipArchive(Uint8List bytes) {
  if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
    return false;
  }
  final b2 = bytes[2];
  final b3 = bytes[3];
  return (b2 == 0x03 && b3 == 0x04) ||
      (b2 == 0x05 && b3 == 0x06) ||
      (b2 == 0x07 && b3 == 0x08);
}

/// Validates a ZIP central directory before decoding any entry bodies.
///
/// Rejects path traversal (`..`), leading slashes, backslashes, Windows drive
/// prefixes, symlinks, non-regular entries whenever `unixMode != 0` (regardless
/// of `versionMadeBy` OS byte — covering Unix, Darwin, and other POSIX modes),
/// duplicate case-insensitive paths, > [maxEntries] entries, and
/// > [maxUncompressedBytes] cumulative uncompressed bytes.
void preflightZipCentralDirectory(
  Uint8List bytes, {
  required int maxEntries,
  required int maxUncompressedBytes,
  String label = 'artifact',
}) {
  if (bytes.isEmpty) {
    throw ValidationError('Empty $label ZIP archive.');
  }
  try {
    final directory = ZipDirectory();
    final inputStream = InputMemoryStream(bytes);
    final seenPaths = <String>{};
    var entryCount = 0;
    var totalUncompressedBytes = 0;

    for (final header in directory.headers(
      inputStream,
      verify: true,
      files: false,
    )) {
      final rawName = header.filename;
      final unixMode = header.externalFileAttributes >> 16;
      if (isUnixSymlinkMode(unixMode)) {
        throw ForbiddenError(
          'Blocked symlink entry in $label archive: $rawName',
        );
      }
      if (unixMode != 0 && isUnsupportedUnixFileMode(unixMode)) {
        throw ForbiddenError(
          'Blocked non-regular entry in $label archive: $rawName',
        );
      }

      entryCount += 1;
      if (entryCount > maxEntries) {
        throw ValidationError(
          '$label archive exceeds maximum entry count ($maxEntries).',
        );
      }

      final normalizedPath = validateStrictRelativePath(
        rawName,
        allowTrailingSlash: true,
      );
      if (!seenPaths.add(normalizedPath.toLowerCase())) {
        throw ValidationError(
          'Duplicate entry path in $label archive: $normalizedPath',
        );
      }

      final isDirectory =
          rawName.endsWith('/') ||
          ((header.versionMadeBy >> 8) == 0 &&
              (header.externalFileAttributes & 0x10) != 0) ||
          (unixMode != 0 && (unixMode & 0xF000) == 0x4000);
      if (isDirectory) {
        continue;
      }

      if (header.uncompressedSize < 0 ||
          header.uncompressedSize >
              maxUncompressedBytes - totalUncompressedBytes) {
        throw ValidationError(
          '$label archive exceeds maximum uncompressed size of $maxUncompressedBytes bytes.',
        );
      }
      totalUncompressedBytes += header.uncompressedSize;
    }

    if (directory.filePosition < 0) {
      throw ValidationError('Invalid $label ZIP archive.');
    }
  } on ArchiveException catch (error) {
    throw ValidationError('Invalid $label ZIP archive: ${error.message}');
  }
}

/// Finding emitted by [JvmArtifactStaticScanner] when a forbidden JVM/DEX API
/// reference is detected inside an archive entry.
@immutable
final class JvmStaticScanFinding {
  const JvmStaticScanFinding({required this.entryPath, required this.token});

  final String entryPath;
  final String token;

  @override
  String toString() => 'Forbidden API "$token" in "$entryPath"';
}

/// Static deny-list scanner inspecting `.class` and `.dex` entries inside JVM
/// JAR/APK archives before staging or opening.
final class JvmArtifactStaticScanner {
  const JvmArtifactStaticScanner({
    this.maxEntries = defaultMaxEntries,
    this.maxUncompressedBytes = defaultMaxUncompressedBytes,
  });

  static const int defaultMaxEntries = 4096;
  static const int defaultMaxUncompressedBytes = 128 * 1024 * 1024;

  static const List<String> forbiddenApiTokens = <String>[
    'java/lang/ProcessBuilder',
    'java/lang/Runtime',
    'java/nio/file/',
    'java/net/Socket',
    'java/net/ServerSocket',
    'java/lang/reflect/Method',
  ];

  static final RegExp _forbiddenExecPattern = RegExp(
    r'(?<![A-Za-z0-9_])exec(?![A-Za-z0-9_])',
  );

  final int maxEntries;
  final int maxUncompressedBytes;

  /// Scans all `.class` and `.dex` entries of a JAR/APK ZIP archive and
  /// returns any forbidden API findings found.
  List<JvmStaticScanFinding> scanZipBytes(Uint8List bytes) {
    preflightZipCentralDirectory(
      bytes,
      maxEntries: maxEntries,
      maxUncompressedBytes: maxUncompressedBytes,
      label: 'JVM artifact',
    );

    final findings = <JvmStaticScanFinding>[];
    var remainingBytes = maxUncompressedBytes;

    try {
      final archive = ZipDecoder().decodeStream(
        InputMemoryStream(bytes),
        verify: true,
      );
      for (final entry in archive.files) {
        if (entry.isSymbolicLink ||
            entry.isHardLink ||
            isUnixSymlinkMode(entry.mode)) {
          throw ForbiddenError(
            'Blocked link entry in JVM artifact archive: ${entry.name}',
          );
        }
        final unixMode = entry.mode;
        if (unixMode != 0 && isUnsupportedUnixFileMode(unixMode)) {
          throw ForbiddenError(
            'Blocked non-regular entry in JVM artifact archive: ${entry.name}',
          );
        }
        final normalizedPath = validateStrictRelativePath(
          entry.name,
          allowTrailingSlash: true,
        );
        if (entry.isDirectory || entry.name.endsWith('/')) {
          continue;
        }

        final output = _BoundedMemoryOutputStream(
          remainingBytes: remainingBytes,
          errorMessage:
              'JVM artifact decompressed content exceeds allowed byte quota.',
        );
        entry.writeContent(output);
        final entryBytes = output.takeBytes();
        remainingBytes -= entryBytes.length;

        final lowerPath = normalizedPath.toLowerCase();
        if (!lowerPath.endsWith('.class') && !lowerPath.endsWith('.dex')) {
          continue;
        }

        final content = String.fromCharCodes(entryBytes);
        for (final token in forbiddenApiTokens) {
          if (content.contains(token)) {
            findings.add(
              JvmStaticScanFinding(entryPath: normalizedPath, token: token),
            );
          }
        }
        if (_forbiddenExecPattern.hasMatch(content)) {
          findings.add(
            JvmStaticScanFinding(entryPath: normalizedPath, token: 'exec'),
          );
        }
      }
    } on ArchiveException catch (error) {
      throw ValidationError(
        'Invalid JVM artifact ZIP archive: ${error.message}',
      );
    }

    return List<JvmStaticScanFinding>.unmodifiable(findings);
  }

  /// Preflights and scans [bytes], throwing [ForbiddenError] if any forbidden
  /// JVM/DEX API token is detected.
  void assertSafe(Uint8List bytes) {
    final findings = scanZipBytes(bytes);
    if (findings.isNotEmpty) {
      final first = findings.first;
      throw ForbiddenError(
        'JVM artifact blocked by static deny-list: ${first.token} in ${first.entryPath}.',
      );
    }
  }
}

final class _BoundedMemoryOutputStream extends OutputStream {
  _BoundedMemoryOutputStream({
    required this.remainingBytes,
    required this.errorMessage,
  }) : super(byteOrder: ByteOrder.littleEndian);

  final int remainingBytes;
  final String errorMessage;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _bytesWritten = 0;

  void _reserve(int count) {
    if (count < 0 || count > remainingBytes - _bytesWritten) {
      throw ValidationError(errorMessage);
    }
    _bytesWritten += count;
  }

  Uint8List takeBytes() => _buffer.takeBytes();

  @override
  int get length => _bytesWritten;

  @override
  void clear() {
    _buffer.clear();
    _bytesWritten = 0;
  }

  @override
  void flush() {}

  @override
  void writeByte(int value) {
    _reserve(1);
    _buffer.addByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final count = length ?? bytes.length;
    _reserve(count);
    if (count == bytes.length) {
      _buffer.add(bytes);
    } else {
      _buffer.add(bytes.sublist(0, count));
    }
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    final count = end - start;
    _reserve(count);
    _buffer.add(Uint8List.sublistView(bytes, start, end));
  }

  @override
  void writeStream(InputStream stream) {
    _reserve(stream.length);
    _buffer.add(stream.toUint8List());
  }

  @override
  Uint8List subset(int start, [int? end]) {
    final snapshot = _buffer.toBytes();
    return Uint8List.sublistView(snapshot, start, end);
  }
}
