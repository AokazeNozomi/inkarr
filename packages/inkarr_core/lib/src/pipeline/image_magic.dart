import 'package:meta/meta.dart';

/// Verified raster image format detected purely from magic bytes.
@immutable
final class DetectedRasterImage {
  const DetectedRasterImage({required this.mimeType, required this.extension});

  final String mimeType;
  final String extension;
}

/// Inspects file header magic bytes and returns the matching raster image
/// metadata for JPEG, PNG, WebP, GIF, or BMP, or `null` for any other payload
/// (including SVG, HTML, PDF, XML, and plain text).
DetectedRasterImage? detectRasterImage(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return const DetectedRasterImage(mimeType: 'image/jpeg', extension: '.jpg');
  }
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A) {
    return const DetectedRasterImage(mimeType: 'image/png', extension: '.png');
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x45 && // E
      bytes[10] == 0x42 && // B
      bytes[11] == 0x50) {
    // P
    return const DetectedRasterImage(
      mimeType: 'image/webp',
      extension: '.webp',
    );
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38 && // 8
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    // a
    return const DetectedRasterImage(mimeType: 'image/gif', extension: '.gif');
  }
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return const DetectedRasterImage(mimeType: 'image/bmp', extension: '.bmp');
  }
  return null;
}

/// Set of lowercase raster image extensions accepted inside CBZ archives.
const Set<String> rasterImageExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.webp',
  '.gif',
  '.bmp',
};
