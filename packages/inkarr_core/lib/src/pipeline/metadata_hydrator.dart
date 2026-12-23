import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/anilist_client.dart';
import '../clients/komga_notifier.dart';
import '../clients/runner_rpc_client.dart';
import '../services/extension_service.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'cbz_packager.dart';
import 'comicinfo_builder.dart';

/// Result returned after hydrating a promoted work's metadata and re-injecting
/// `ComicInfo.xml`.
@immutable
final class HydrationResult {
  const HydrationResult({
    required this.workRecord,
    required this.updatedCbzFiles,
    required this.source,
    required this.sourceExternalId,
  });

  final MangaWorkRecord workRecord;
  final List<String> updatedCbzFiles;
  final String source;
  final String sourceExternalId;
}

/// Hydrates promoted CBZ metadata via AniList GraphQL or an explicit,
/// administrator-approved user extension (`targetProviderId` +
/// `targetExternalId`), atomically re-injecting `ComicInfo.xml` and scheduling
/// a debounced Komga library scan.
///
/// Contains zero built-in gray-area scrapers.
final class MetadataHydrator {
  const MetadataHydrator({
    required this.database,
    required this.cbzPackager,
    required this.aniListClient,
    required this.extensionService,
    required this.runnerClient,
    required this.komgaNotifier,
  });

  final InkarrDatabase database;
  final CbzPackager cbzPackager;
  final AniListClient aniListClient;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final KomgaNotifier komgaNotifier;

  /// Hydrates [externalId] from the clean read-only AniList GraphQL API using
  /// either an explicit [anilistId] or a title search ([query] defaulting to
  /// the work's stored title).
  Future<HydrationResult> hydrateFromAniList({
    required String externalId,
    int? anilistId,
    String? query,
  }) async {
    final existing = database.works.findByExternalId(externalId);
    if (existing == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }

    final AniListMangaMetadata? metadata;
    if (anilistId != null) {
      metadata = await aniListClient.fetchMangaById(anilistId);
    } else {
      final matches = await aniListClient.searchManga(
        query: (query?.trim().isNotEmpty ?? false)
            ? query!.trim()
            : existing.title,
        limit: 1,
      );
      metadata = matches.isEmpty ? null : matches.first;
    }
    if (metadata == null) {
      throw const NotFoundError('No matching AniList manga entry was found.');
    }

    final mergedCanonical = <String, String>{
      ...existing.canonicalIds,
      'anilist': '${metadata.id}',
    };
    final updated = existing.copyWith(
      canonicalIds: mergedCanonical,
      title: metadata.title,
      authors: metadata.authors.isNotEmpty
          ? metadata.authors
          : existing.authors,
      artists: metadata.artists.isNotEmpty
          ? metadata.artists
          : existing.artists,
      tags: metadata.tags.isNotEmpty ? metadata.tags : existing.tags,
      language: metadata.inferredLanguageIso ?? existing.language,
      isAdult: existing.isAdult || metadata.isAdult,
      hydratedSource: 'anilist',
      hydratedExternalId: '${metadata.id}',
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );

    final updatedPaths = await _rewriteComicInfoAcrossWork(
      work: updated,
      summary: metadata.description,
      webUrl: metadata.siteUrl,
      year: metadata.startYear,
    );
    database.works.upsert(updated);
    komgaNotifier.scheduleScan();
    return HydrationResult(
      workRecord: updated,
      updatedCbzFiles: updatedPaths,
      source: 'anilist',
      sourceExternalId: '${metadata.id}',
    );
  }

  /// Hydrates [externalId] from an explicit already-approved user extension
  /// identified by [targetProviderId] and [targetExternalId].
  Future<HydrationResult> hydrateFromTargetSource({
    required String externalId,
    required String targetProviderId,
    required String targetExternalId,
  }) async {
    final existing = database.works.findByExternalId(externalId);
    if (existing == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final normalizedProvider = targetProviderId.trim();
    final normalizedTargetId = targetExternalId.trim();
    if (normalizedProvider.isEmpty || normalizedTargetId.isEmpty) {
      throw const ValidationError(
        'Both "targetProviderId" and "targetExternalId" must be non-empty.',
      );
    }

    final extension = database.extensions.getExtension(normalizedProvider);
    if (extension == null) {
      throw NotFoundError('Provider "$normalizedProvider" was not found.');
    }
    if (!extension.isApprovedAndMatched) {
      throw ForbiddenError(
        'Extension "$normalizedProvider" is not approved for execution.',
      );
    }

    final item = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getItem(
        stagedId: stagedId,
        externalId: normalizedTargetId,
        settings: extension.settings,
      ),
    );
    final detail = item.detail;
    final mergedCanonical = <String, String>{
      ...existing.canonicalIds,
      normalizedProvider: normalizedTargetId,
    };
    final updated = existing.copyWith(
      canonicalIds: mergedCanonical,
      title: detail.title.trim().isNotEmpty ? detail.title : existing.title,
      subtitle: detail.subtitle ?? existing.subtitle,
      authors: detail.creators.isNotEmpty ? detail.creators : existing.authors,
      tags: detail.tags.isNotEmpty ? detail.tags : existing.tags,
      language: detail.language ?? existing.language,
      isAdult: existing.isAdult || _isAdultRating(detail.contentRating),
      hydratedSource: normalizedProvider,
      hydratedExternalId: normalizedTargetId,
      updatedAt: DateTime.now().toUtc().toIso8601String(),
    );

    final updatedPaths = await _rewriteComicInfoAcrossWork(
      work: updated,
      summary: detail.description,
      webUrl: validateStrictPublicHttpUrl(detail.canonicalUrl ?? '')
          ?.toString(),
    );
    database.works.upsert(updated);
    komgaNotifier.scheduleScan();
    return HydrationResult(
      workRecord: updated,
      updatedCbzFiles: updatedPaths,
      source: normalizedProvider,
      sourceExternalId: normalizedTargetId,
    );
  }

  /// Rebuilds and atomically re-injects `ComicInfo.xml` for [externalId] from
  /// its current persisted database record.
  Future<HydrationResult> reinjectComicInfo(String externalId) async {
    final existing = database.works.findByExternalId(externalId);
    if (existing == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    final updatedPaths = await _rewriteComicInfoAcrossWork(work: existing);
    komgaNotifier.scheduleScan();
    return HydrationResult(
      workRecord: existing,
      updatedCbzFiles: updatedPaths,
      source: existing.hydratedSource ?? existing.providerId,
      sourceExternalId: existing.hydratedExternalId ?? existing.externalId,
    );
  }

  Future<List<String>> _rewriteComicInfoAcrossWork({
    required MangaWorkRecord work,
    String? summary,
    String? webUrl,
    int? year,
  }) async {
    final cbzFiles = await cbzPackager.resolveWorkCbzFiles(work);
    if (cbzFiles.isEmpty) {
      throw NotFoundError(
        'No CBZ files were found for library work "${work.externalId}".',
      );
    }
    final updatedFileNames = <String>[];
    for (final cbzFile in cbzFiles) {
      final inspection = await inspectCbzFile(cbzFile);
      final existingInfo = inspection.comicInfo;
      final metadata = ComicInfoMetadata(
        title: cbzFiles.length == 1
            ? work.title
            : (existingInfo?.title ??
                  path.basenameWithoutExtension(cbzFile.path)),
        series: work.title,
        summary: summary ?? existingInfo?.summary,
        writers: work.authors,
        pencillers: work.artists,
        tags: work.tags,
        languageIso: work.language ?? existingInfo?.languageIso,
        pageCount: inspection.imagePageCount,
        web: webUrl ?? existingInfo?.web,
        isManga: true,
        isAdult: work.isAdult,
        number: existingInfo?.number,
        volume: existingInfo?.volume,
        year: year ?? existingInfo?.year,
        canonicalIds: <String, String>{
          work.providerId: work.externalId,
          ...work.canonicalIds,
        },
      );
      await injectComicInfoIntoCbz(cbzFile, metadata);
      updatedFileNames.add(path.basename(cbzFile.path));
    }
    return updatedFileNames;
  }

  static bool _isAdultRating(String rating) {
    final normalized = rating.trim().toLowerCase();
    return normalized == 'nsfw' ||
        normalized == 'explicit' ||
        normalized == 'erotica' ||
        normalized == 'adult' ||
        normalized == '18+' ||
        normalized == 'r18';
  }
}
