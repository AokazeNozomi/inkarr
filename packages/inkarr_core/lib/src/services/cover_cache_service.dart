import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/runner_rpc_client.dart';
import '../pipeline/image_magic.dart';

@immutable
final class _CoverSourceDescriptor {
  const _CoverSourceDescriptor({
    required this.url,
    required this.allowedHosts,
    required this.useRunner,
  });

  final String url;
  final List<String> allowedHosts;
  final bool useRunner;
}

/// Cached raster cover image response.
@immutable
final class CachedCoverImage {
  const CachedCoverImage({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;
}

/// Maps opaque 64-hex SHA-256 cover tokens to magic-byte-verified raster
/// images cached under `<CONFIG_DIR>/covers`.
///
/// Never accepts raw upstream URLs in [fetchCover], eliminating open SSRF proxy
/// surfaces on the catalog cover endpoint.
final class CoverCacheService {
  CoverCacheService({
    required this.coversDirectory,
    required this.runnerClient,
    http.Client? publicHttpClient,
    this.maxCoverBytes = 10 * 1024 * 1024,
  }) : _publicHttpClient =
           publicHttpClient ??
           PublicHttpClient(
             httpsOnly: true,
             allowedHosts: defaultAllowedDirectHosts,
             maxResponseBytes: 10 * 1024 * 1024,
           ),
       _ownsHttpClient = publicHttpClient == null;

  static const Set<String> defaultAllowedDirectHosts = <String>{
    'dlsite.com',
    'dlsite.jp',
    'anilist.co',
  };

  static final RegExp _tokenPattern = RegExp(r'^[0-9a-f]{64}$');
  static const List<String> _cachedExtensions = <String>[
    '.jpg',
    '.png',
    '.webp',
    '.gif',
    '.bmp',
  ];

  final Directory coversDirectory;
  final RunnerRpcClient runnerClient;
  final http.Client _publicHttpClient;
  final bool _ownsHttpClient;
  final int maxCoverBytes;

  final TtlCache<String, _CoverSourceDescriptor> _descriptors =
      TtlCache<String, _CoverSourceDescriptor>(
        maxEntries: 5000,
        defaultTtl: const Duration(hours: 6),
      );

  /// Registers an upstream cover URL and returns an opaque 64-hex token.
  String registerCover({
    required String providerId,
    required String url,
    List<String> allowedHosts = const <String>[],
    bool useRunner = false,
  }) {
    final token = sha256Hex('$providerId|$url');
    _descriptors.set(
      token,
      _CoverSourceDescriptor(
        url: url,
        allowedHosts: List<String>.unmodifiable(allowedHosts),
        useRunner: useRunner,
      ),
    );
    return token;
  }

  /// Resolves an opaque 64-hex cover [token] from disk cache or upstream.
  Future<CachedCoverImage> fetchCover(String token) async {
    final normalizedToken = token.trim().toLowerCase();
    if (!_tokenPattern.hasMatch(normalizedToken)) {
      throw const ValidationError(
        'Cover reference must be an opaque 64-character hex token.',
      );
    }

    final cached = await _readFromDisk(normalizedToken);
    if (cached != null) {
      return cached;
    }

    final descriptor = _descriptors.get(normalizedToken);
    if (descriptor == null) {
      throw const NotFoundError('Cover reference was not found or expired.');
    }

    final Uint8List rawBytes;
    if (descriptor.useRunner) {
      final response = await runnerClient.fetchMedia(
        RunnerFetchMediaRequest(
          url: descriptor.url,
          allowedHosts: descriptor.allowedHosts,
          maxBytes: maxCoverBytes,
          requireRasterImage: true,
        ),
      );
      rawBytes = base64Decode(response.base64Bytes);
    } else {
      final validatedUri = validatePublicHttpUrl(
        descriptor.url,
        httpsOnly: true,
        allowedHosts: defaultAllowedDirectHosts,
      );
      if (validatedUri == null) {
        throw const ForbiddenError(
          'Cover URL is not allowed for direct server fetch.',
        );
      }
      final response = await _publicHttpClient.get(validatedUri);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw UpstreamError(
          'Failed to fetch cover image (HTTP ${response.statusCode}).',
        );
      }
      rawBytes = response.bodyBytes;
    }

    if (rawBytes.length > maxCoverBytes) {
      throw const UpstreamError('Cover image exceeded maximum size limit.');
    }
    final detected = detectRasterImage(rawBytes);
    if (detected == null) {
      throw const UpstreamError('Upstream cover is not a valid raster image.');
    }

    await coversDirectory.create(recursive: true);
    final destination = File(
      resolvePathWithinRoot(
        coversDirectory,
        '$normalizedToken${detected.extension}',
      ),
    );
    await atomicWriteFile(destination, rawBytes, posixMode: containerFileMode);
    return CachedCoverImage(bytes: rawBytes, contentType: detected.mimeType);
  }

  Future<CachedCoverImage?> _readFromDisk(String token) async {
    if (!await coversDirectory.exists()) {
      return null;
    }
    for (final extension in _cachedExtensions) {
      final file = File(
        resolvePathWithinRoot(coversDirectory, '$token$extension'),
      );
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        final detected = detectRasterImage(bytes);
        if (detected != null) {
          return CachedCoverImage(bytes: bytes, contentType: detected.mimeType);
        }
      }
    }
    return null;
  }

  void close() {
    if (_ownsHttpClient) {
      _publicHttpClient.close();
    }
  }
}
