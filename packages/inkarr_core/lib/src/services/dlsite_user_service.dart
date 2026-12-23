import 'dart:io';

import 'package:uniseerr_dlsite/uniseerr_dlsite.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

/// Manages isolated per-user `0600` DLsite cookie stores, purchased
/// Doujinshi/Manga library listing, and standard unencrypted archive downloads
/// (zero viewer tile descrambling).
final class DlsiteUserService {
  const DlsiteUserService({
    required this.cookiesDirectory,
    required this.dlsiteClient,
    required this.secretRedactor,
    this.maxArchiveBytes = 8 * 1024 * 1024 * 1024,
  });

  final Directory cookiesDirectory;
  final DLsiteClient dlsiteClient;
  final SecretRedactor secretRedactor;
  final int maxArchiveBytes;

  /// Returns non-secret status metadata for [userId]'s DLsite session.
  Future<Map<String, Object?>> getSessionStatus(int userId) async {
    final store = _storeForUser(userId);
    final cookies = await store.load();
    return <String, Object?>{
      'userId': userId,
      'configured': cookies.isNotEmpty,
      'cookieCount': cookies.length,
    };
  }

  /// Parses, filters to `*.dlsite.com`, registers secrets for redaction, and
  /// atomically persists [userId]'s session cookies with `0600` mode.
  Future<int> saveSessionFromRaw({
    required int userId,
    required String rawCookies,
  }) async {
    final parsed = parseCookieHeaderOrNetscapeOrJson(rawCookies);
    if (parsed.isEmpty) {
      throw const ValidationError(
        'No valid non-expired dlsite.com cookies were found in the payload.',
      );
    }
    final store = _storeForUser(userId);
    store.registerWithRedactor(secretRedactor, parsed);
    await store.save(parsed);
    return parsed.length;
  }

  /// Deletes [userId]'s stored DLsite session file.
  Future<void> clearSession(int userId) async {
    await _storeForUser(userId).clear();
  }

  /// Lists purchased Doujinshi/Manga titles for [userId].
  Future<List<DLsitePurchasedWork>> listPurchasedDoujinshi({
    required int userId,
    String? query,
  }) async {
    final cookies = await _requireCookies(userId);
    return dlsiteClient.listPurchasedWorks(
      cookies: cookies,
      category: DLsiteMediaCategory.doujinshi,
      query: query,
    );
  }

  /// Resolves a standard download plan (master archive volumes or unencrypted
  /// Play `ziptree.json` entries) for [workCode] and downloads it into
  /// [destinationDirectory].
  Future<List<File>> downloadPurchasedWork({
    required int userId,
    required String workCode,
    required Directory destinationDirectory,
  }) async {
    final normalizedCode = DLsiteClient.normalizeWorkCode(workCode);
    final cookies = await _requireCookies(userId);
    final plan = await dlsiteClient.resolveDownloadPlan(
      workCode: normalizedCode,
      cookies: cookies,
    );
    await destinationDirectory.create(recursive: true);

    final downloaded = <File>[];
    switch (plan) {
      case DLsiteArchiveDownloadPlan(:final volumes):
        for (final volume in volumes) {
          final safeName = sanitizeFilename(
            volume.filename,
            fallback: '${normalizedCode}_part${volume.partNumber}.zip',
          );
          final destination = File(
            resolvePathWithinRoot(destinationDirectory, safeName),
          );
          await dlsiteClient.downloadFileToPath(
            url: volume.url,
            destination: destination,
            cookies: cookies,
            maxBytes: maxArchiveBytes,
          );
          downloaded.add(destination);
        }
      case DLsiteZipTreeDownloadPlan(:final files, :final signedCookies):
        final combinedCookies = <DLsiteCookie>[...cookies, ...signedCookies];
        for (final entry in files) {
          final validatedRelative = ArchiveExtractor.validateEntryPath(
            entry.relativePath,
          );
          final destination = File(
            resolvePathWithinRoot(destinationDirectory, validatedRelative),
          );
          await destination.parent.create(recursive: true);
          await dlsiteClient.downloadFileToPath(
            url: entry.downloadUrl,
            destination: destination,
            cookies: combinedCookies,
            maxBytes: maxArchiveBytes,
          );
          downloaded.add(destination);
        }
    }
    return downloaded;
  }

  Future<List<DLsiteCookie>> _requireCookies(int userId) async {
    final store = _storeForUser(userId);
    final cookies = await store.load();
    if (cookies.isEmpty) {
      throw UnauthorizedError(
        'No DLsite session is configured for user $userId.',
      );
    }
    store.registerWithRedactor(secretRedactor, cookies);
    return cookies;
  }

  DLsiteCookieStore _storeForUser(int userId) {
    if (userId <= 0) {
      throw const ValidationError('User ID must be a positive integer.');
    }
    final resolvedPath = resolvePathWithinRoot(
      cookiesDirectory,
      'user_$userId.json',
    );
    return DLsiteCookieStore(File(resolvedPath));
  }
}
