import 'dart:convert';
import 'dart:typed_data';

import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'host_policy.dart';
import 'outbound_http_executor.dart';

/// Detects canonical raster image MIME type strictly from leading magic bytes.
///
/// Supports JPEG, PNG, WebP, GIF (`GIF87a`/`GIF89a`), and BMP. Returns `null`
/// for SVG, HTML, XML, PDF, and any unrecognized payload.
String? detectRasterImageContentType(Uint8List bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return 'image/jpeg';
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
    return 'image/png';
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
    return 'image/webp';
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38 && // 8
      (bytes[4] == 0x37 || bytes[4] == 0x39) && // 7 or 9
      bytes[5] == 0x61) {
    // a
    return 'image/gif';
  }
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return 'image/bmp';
  }
  return null;
}

/// Executes bounded authenticated remote page and cover fetches under strict
/// `allowedHosts`, public egress, DNS-checked Japanese proxy hops, and
/// magic-byte raster image verification.
final class RunnerMediaFetcher {
  const RunnerMediaFetcher({
    required this.httpExecutor,
    this.maxAllowedBytes = defaultMaxAllowedBytes,
  });

  /// Maximum allowed payload size per page or cover fetch (64 MiB).
  static const int defaultMaxAllowedBytes = 64 * 1024 * 1024;

  final OutboundHttpExecutor httpExecutor;
  final int maxAllowedBytes;

  /// Fetches remote media bytes specified by [request].
  Future<RunnerFetchMediaResponse> fetch(
    RunnerFetchMediaRequest request,
  ) async {
    if (request.maxBytes <= 0 || request.maxBytes > maxAllowedBytes) {
      throw ValidationError('maxBytes must be between 1 and $maxAllowedBytes.');
    }
    if (request.allowedHosts.isEmpty) {
      throw const ForbiddenError(
        'Media fetch blocked: allowedHosts must not be empty.',
      );
    }
    final normalizedHosts = normalizeAllowedHosts(request.allowedHosts);

    final result = await httpExecutor.execute(
      url: request.url,
      method: 'GET',
      headers: request.headers,
      allowedHosts: normalizedHosts,
      jpProxyPolicy: request.jpProxyPolicy,
      maxBytes: request.maxBytes,
    );
    if (result.statusCode < 200 || result.statusCode >= 300) {
      throw UpstreamError(
        'Media fetch failed with upstream HTTP ${result.statusCode}.',
      );
    }

    final String contentType;
    if (request.requireRasterImage) {
      final detected = detectRasterImageContentType(result.bodyBytes);
      if (detected == null) {
        throw const UnsupportedMediaTypeError(
          'Fetched media is not a supported raster image.',
        );
      }
      contentType = detected;
    } else {
      contentType = _sanitizeContentType(result.headers['content-type']);
    }

    return RunnerFetchMediaResponse(
      contentType: contentType,
      sizeBytes: result.bodyBytes.length,
      base64Bytes: base64Encode(result.bodyBytes),
    );
  }

  static String _sanitizeContentType(String? rawContentType) {
    if (rawContentType == null || rawContentType.trim().isEmpty) {
      return 'application/octet-stream';
    }
    final candidate = rawContentType.split(';').first.trim().toLowerCase();
    if (candidate.isEmpty || containsControlCharacters(candidate)) {
      return 'application/octet-stream';
    }
    return candidate;
  }
}
