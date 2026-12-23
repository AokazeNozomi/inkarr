import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Specification for a single raw ZIP entry in [buildCustomZip].
final class RawZipEntry {
  const RawZipEntry({
    required this.name,
    required this.data,
    this.versionMadeBy = (3 << 8) | 20,
    this.externalFileAttributes = 0x81A4 << 16,
    this.declaredUncompressedSizeOverride,
    this.compress = true,
  });

  final String name;
  final Uint8List data;
  final int versionMadeBy;
  final int externalFileAttributes;
  final int? declaredUncompressedSizeOverride;
  final bool compress;
}

/// Builds a minimal valid `.aix`-shaped ZIP archive for testing.
Uint8List buildSampleAixZip({
  String id = 'example.manga',
  List<RawZipEntry> extraEntries = const <RawZipEntry>[],
}) {
  return buildCustomZip(<RawZipEntry>[
    RawZipEntry(
      name: 'Payload/source.json',
      data: Uint8List.fromList(
        utf8.encode(jsonEncode(<String, Object?>{'id': id, 'version': 1})),
      ),
    ),
    RawZipEntry(
      name: 'Payload/main.wasm',
      data: Uint8List.fromList(const <int>[0x00, 0x61, 0x73, 0x6D, 1, 0, 0, 0]),
    ),
    ...extraEntries,
  ]);
}

/// Builds a minimal ZIP archive directly so tests can craft symlinks, FIFOs,
/// Darwin POSIX modes, traversal paths, duplicates, and spoofed sizes.
Uint8List buildCustomZip(List<RawZipEntry> entries) {
  final out = BytesBuilder(copy: false);
  final centralDirectory = BytesBuilder(copy: false);

  for (final entry in entries) {
    final nameBytes = utf8.encode(entry.name);
    final rawData = entry.data;
    final compressedData = entry.compress
        ? Uint8List.fromList(ZLibEncoder().encode(rawData).sublist(2))
        : rawData;
    final payload = entry.compress
        ? Uint8List.sublistView(compressedData, 0, compressedData.length - 4)
        : rawData;
    final compressionMethod = entry.compress ? 8 : 0;
    final crc = getCrc32(rawData);
    final localOffset = out.length;
    final declaredUncompressed =
        entry.declaredUncompressedSizeOverride ?? rawData.length;

    out
      ..add(_uint32Le(0x04034B50))
      ..add(_uint16Le(20))
      ..add(_uint16Le(0x0800))
      ..add(_uint16Le(compressionMethod))
      ..add(_uint16Le(0))
      ..add(_uint16Le(0))
      ..add(_uint32Le(crc))
      ..add(_uint32Le(payload.length))
      ..add(_uint32Le(rawData.length))
      ..add(_uint16Le(nameBytes.length))
      ..add(_uint16Le(0))
      ..add(nameBytes)
      ..add(payload);

    centralDirectory
      ..add(_uint32Le(0x02014B50))
      ..add(_uint16Le(entry.versionMadeBy))
      ..add(_uint16Le(20))
      ..add(_uint16Le(0x0800))
      ..add(_uint16Le(compressionMethod))
      ..add(_uint16Le(0))
      ..add(_uint16Le(0))
      ..add(_uint32Le(crc))
      ..add(_uint32Le(payload.length))
      ..add(_uint32Le(declaredUncompressed))
      ..add(_uint16Le(nameBytes.length))
      ..add(_uint16Le(0))
      ..add(_uint16Le(0))
      ..add(_uint16Le(0))
      ..add(_uint16Le(0))
      ..add(_uint32Le(entry.externalFileAttributes))
      ..add(_uint32Le(localOffset))
      ..add(nameBytes);
  }

  final centralDirectoryBytes = centralDirectory.takeBytes();
  final centralDirectoryOffset = out.length;
  out.add(centralDirectoryBytes);

  out
    ..add(_uint32Le(0x06054B50))
    ..add(_uint16Le(0))
    ..add(_uint16Le(0))
    ..add(_uint16Le(entries.length))
    ..add(_uint16Le(entries.length))
    ..add(_uint32Le(centralDirectoryBytes.length))
    ..add(_uint32Le(centralDirectoryOffset))
    ..add(_uint16Le(0));

  return out.takeBytes();
}

Uint8List _uint16Le(int value) =>
    Uint8List.fromList(<int>[value & 0xFF, (value >> 8) & 0xFF]);

Uint8List _uint32Le(int value) => Uint8List.fromList(<int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
]);
