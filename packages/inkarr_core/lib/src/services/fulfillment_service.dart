import 'dart:math';

import 'package:uniseerr_dlsite/uniseerr_dlsite.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../clients/anilist_client.dart';
import '../clients/komga_notifier.dart';
import '../clients/runner_rpc_client.dart';
import '../clients/webhook_dispatcher.dart';
import '../pipeline/cbz_packager.dart';
import '../pipeline/metadata_hydrator.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'cover_cache_service.dart';
import 'extension_service.dart';

/// Core Fulfillment Protocol v1 orchestrator for manga, comics, and doujinshi
/// catalog discovery, Prowlarr release search, requests, library browsing, and
/// explicit metadata hydration actions.
final class FulfillmentService {
  const FulfillmentService({
    required this.database,
    required this.extensionService,
    required this.runnerClient,
    required this.dlsiteClient,
    required this.aniListClient,
    required this.coverCacheService,
    required this.prowlarrClient,
    required this.cbzPackager,
    required this.metadataHydrator,
    required this.komgaNotifier,
    required this.webhookDispatcher,
    this.anilistEnabled = true,
  });

  /// Standard Newznab Books/Comics categories for manga and doujinshi.
  static const List<int> mangaIndexerCategories = <int>[7000, 7030];
  static final Random _random = Random.secure();
  static final RegExp _workCodePattern = RegExp(
    r'^(?:RJ|BJ|VJ)\d{6,8}$',
    caseSensitive: false,
  );

  final InkarrDatabase database;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final DLsiteClient dlsiteClient;
  final AniListClient aniListClient;
  final CoverCacheService coverCacheService;
  final ProwlarrClient? prowlarrClient;
  final CbzPackager cbzPackager;
  final MetadataHydrator metadataHydrator;
  final KomgaNotifier komgaNotifier;
  final WebhookDispatcher webhookDispatcher;
  final bool anilistEnabled;

  /// Returns Inkarr's Fulfillment Protocol v1 system status, capabilities, and
  /// active providers.
  FulfillmentSystemStatus getSystemStatus() {
    final approvedExtensions = extensionService.listExtensions(
      status: ExtensionStatus.approved,
    );
    final capabilities = <String>[
      'catalog',
      'requests',
      'library',
      'dlsite_session',
      'hydrate',
      if (prowlarrClient != null) 'releases',
      if (approvedExtensions.isNotEmpty) 'extensions',
    ];
    final providers = <FulfillmentProviderInfo>[
      const FulfillmentProviderInfo(
        id: 'dlsite',
        name: 'DLsite (Official Retail)',
        enabled: true,
        ecosystem: 'retail',
      ),
      if (anilistEnabled)
        const FulfillmentProviderInfo(
          id: 'anilist',
          name: 'AniList (Metadata)',
          enabled: true,
          ecosystem: 'metadata',
        ),
      for (final extension in approvedExtensions)
        FulfillmentProviderInfo(
          id: extension.id,
          name: extension.name,
          enabled: extension.isApprovedAndMatched,
          ecosystem: extension.ecosystem.wireValue,
        ),
    ];
    return FulfillmentSystemStatus(
      appName: 'Inkarr',
      version: '0.1.0',
      mediaType: 'manga',
      capabilities: capabilities,
      providers: providers,
    );
  }

  /// Browses catalog items via the selected provider (`dlsite`, `anilist`, or
  /// an approved user extension).
  Future<List<FulfillmentCatalogItem>> browseCatalog({
    String? providerId,
    String? query,
    String? mode,
    String? cursor,
    int page = 1,
    int limit = 24,
  }) async {
    final effectiveProvider = providerId?.trim();
    if (effectiveProvider == null ||
        effectiveProvider.isEmpty ||
        effectiveProvider == 'dlsite') {
      if (query != null && _workCodePattern.hasMatch(query.trim())) {
        final metadata = await dlsiteClient.fetchPublicMetadata(query.trim());
        if (metadata == null) {
          return const <FulfillmentCatalogItem>[];
        }
        return <FulfillmentCatalogItem>[_mapDlsiteSummary(metadata)];
      }
      return const <FulfillmentCatalogItem>[];
    }

    if (effectiveProvider == 'anilist') {
      _requireAniListEnabled();
      final searchText = query?.trim() ?? '';
      if (searchText.isEmpty) {
        return const <FulfillmentCatalogItem>[];
      }
      final results = await aniListClient.searchManga(
        query: searchText,
        page: page,
        limit: limit,
      );
      return results.map(_mapAniListSummary).toList(growable: false);
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final items = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.browse(
        stagedId: stagedId,
        mode: mode,
        query: query,
        cursor: cursor,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return items
        .map((item) => _rewriteItemCover(extension, item))
        .toList(growable: false);
  }

  /// Searches catalog items across the selected provider.
  Future<List<FulfillmentCatalogItem>> searchCatalog({
    required String query,
    String? providerId,
    String? cursor,
    int page = 1,
    int limit = 24,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) {
      throw const ValidationError('Search query must not be empty.');
    }
    final effectiveProvider = providerId?.trim();
    if (effectiveProvider == null ||
        effectiveProvider.isEmpty ||
        effectiveProvider == 'dlsite') {
      if (_workCodePattern.hasMatch(trimmedQuery)) {
        final metadata = await dlsiteClient.fetchPublicMetadata(trimmedQuery);
        if (metadata == null) {
          return const <FulfillmentCatalogItem>[];
        }
        return <FulfillmentCatalogItem>[_mapDlsiteSummary(metadata)];
      }
      return const <FulfillmentCatalogItem>[];
    }

    if (effectiveProvider == 'anilist') {
      _requireAniListEnabled();
      final results = await aniListClient.searchManga(
        query: trimmedQuery,
        page: page,
        limit: limit,
      );
      return results.map(_mapAniListSummary).toList(growable: false);
    }

    final extension = _requireApprovedExtension(effectiveProvider);
    final items = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.search(
        stagedId: stagedId,
        query: trimmedQuery,
        cursor: cursor,
        page: page,
        limit: limit,
        settings: extension.settings,
      ),
    );
    return items
        .map((item) => _rewriteItemCover(extension, item))
        .toList(growable: false);
  }

  /// Fetches full catalog metadata detail for one item.
  Future<FulfillmentCatalogDetail> getCatalogItem({
    required String providerId,
    required String externalId,
  }) async {
    if (providerId == 'dlsite') {
      final metadata = await dlsiteClient.fetchPublicMetadata(externalId);
      if (metadata == null) {
        throw NotFoundError('DLsite work "$externalId" was not found.');
      }
      return _mapDlsiteDetail(metadata);
    }

    if (providerId == 'anilist') {
      _requireAniListEnabled();
      final id = int.tryParse(externalId.trim());
      if (id == null || id <= 0) {
        throw const ValidationError('AniList externalId must be a numeric ID.');
      }
      final metadata = await aniListClient.fetchMangaById(id);
      if (metadata == null) {
        throw NotFoundError('AniList manga "$externalId" was not found.');
      }
      return _mapAniListDetail(metadata);
    }

    final extension = _requireApprovedExtension(providerId);
    final item = await extensionService.withStagedExtension(
      extension.id,
      (stagedId) => runnerClient.getItem(
        stagedId: stagedId,
        externalId: externalId,
        settings: extension.settings,
      ),
    );
    return _rewriteDetailCover(extension, item.detail);
  }

  /// Searches Prowlarr using Books/Comics categories (`7000`, `7030`).
  Future<List<FulfillmentReleaseCandidate>> searchReleases({
    required String query,
    String? providerId,
    String? externalId,
  }) async {
    final client = prowlarrClient;
    if (client == null) {
      throw const ServiceUnavailableError('Prowlarr is not configured.');
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      throw const ValidationError('Release search query must not be empty.');
    }
    return client.search(query: trimmed, categories: mangaIndexerCategories);
  }

  /// Persists a fulfillment request and enqueues a background job, returning
  /// the initial queued status snapshot for HTTP `202 Accepted`.
  Future<FulfillmentJobStatus> createRequest(
    FulfillmentRequestPayload payload,
  ) async {
    if (payload.externalId.trim().isEmpty || payload.title.trim().isEmpty) {
      throw const ValidationError(
        'Request requires non-empty externalId and title.',
      );
    }
    final providerId = (payload.providerId?.trim().isNotEmpty ?? false)
        ? payload.providerId!.trim()
        : 'dlsite';
    final now = DateTime.now().toUtc().toIso8601String();
    final remoteRequestId = _generateRequestId();
    final isAdult = payload.options['isAdult'] == true;

    final record = FulfillmentRequestRecord(
      remoteRequestId: remoteRequestId,
      uniseerrRequestId: payload.uniseerrRequestId,
      providerId: providerId,
      externalId: payload.externalId.trim(),
      title: payload.title.trim(),
      requestedBy: payload.requestedBy.trim(),
      requestedByUserId: payload.requestedByUserId,
      status: 'queued',
      progressPercent: 0,
      stage: 'queued',
      message: 'Request queued for fulfillment.',
      isAdult: isAdult,
      createdAt: now,
      updatedAt: now,
    );
    database.requests.insert(record);
    database.jobs.enqueue(
      jobType: 'fulfill_request',
      payload: <String, Object?>{
        'remoteRequestId': remoteRequestId,
        'request': payload.toJson(),
      },
    );

    final status = record.toJobStatus();
    await webhookDispatcher.dispatch(
      FulfillmentWebhookEvent(
        instanceId: webhookDispatcher.instanceId,
        remoteRequestId: remoteRequestId,
        uniseerrRequestId: record.uniseerrRequestId,
        status: status.status,
        progressPercent: status.progressPercent,
        stage: status.stage,
        isAdult: record.isAdult,
      ),
    );
    return status;
  }

  /// Returns fulfillment statuses for [ids] (or recent requests when empty).
  List<FulfillmentJobStatus> getRequestsStatus(List<String> ids) {
    final records = ids.isEmpty
        ? database.requests.listRecent()
        : database.requests.listByIds(ids);
    return records
        .map((record) => record.toJobStatus())
        .toList(growable: false);
  }

  /// Cancels an active fulfillment request idempotently. Returns `409 Conflict`
  /// when the request is already in a terminal `completed` or `failed` state.
  FulfillmentJobStatus cancelRequest(String remoteRequestId) {
    final existing = database.requests.findById(remoteRequestId);
    if (existing == null) {
      throw NotFoundError('Request "$remoteRequestId" was not found.');
    }
    if (existing.status == 'cancelled') {
      return existing.toJobStatus();
    }
    if (existing.status == 'completed' || existing.status == 'failed') {
      throw ConflictError(
        'Cannot cancel request "${existing.remoteRequestId}" '
        'because it is already ${existing.status}.',
      );
    }
    database.jobs.cancelForRequest(remoteRequestId);
    final updated = database.requests.updateProgress(
      remoteRequestId: remoteRequestId,
      status: 'cancelled',
      progressPercent: existing.progressPercent,
      stage: 'cancelled',
      message: 'Request cancelled by caller.',
    );
    return updated!.toJobStatus();
  }

  /// Lists promoted library items.
  List<FulfillmentLibraryItem> listLibrary({int page = 1, int limit = 50}) {
    final safePage = page < 1 ? 1 : page;
    final safeLimit = limit.clamp(1, 200);
    final offset = (safePage - 1) * safeLimit;
    return database.works
        .list(limit: safeLimit, offset: offset)
        .map((work) => work.toFulfillmentLibraryItem())
        .toList(growable: false);
  }

  /// Returns a single promoted library item.
  FulfillmentLibraryItem getLibraryItem(String externalId) {
    final work = database.works.findByExternalId(externalId);
    if (work == null) {
      throw NotFoundError('Library work "$externalId" was not found.');
    }
    return work.toFulfillmentLibraryItem();
  }

  /// Executes a post-promotion library action (`hydrate`, `rescan`, or
  /// `reinject_comicinfo`).
  Future<FulfillmentActionResult> runLibraryAction({
    required String externalId,
    required String action,
    Map<String, Object?> parameters = const <String, Object?>{},
  }) async {
    final normalizedAction = action.trim().toLowerCase();
    switch (normalizedAction) {
      case 'rescan':
        final scannedCount = await cbzPackager.scanLibrary();
        komgaNotifier.scheduleScan();
        return FulfillmentActionResult(
          ok: true,
          message: 'Library scan completed.',
          data: <String, Object?>{'scannedWorks': scannedCount},
        );

      case 'hydrate':
        final targetProviderId = parameters['targetProviderId'];
        final targetExternalId = parameters['targetExternalId'];
        if (targetProviderId is String &&
            targetProviderId.trim().isNotEmpty &&
            targetProviderId.trim().toLowerCase() != 'anilist') {
          if (targetExternalId is! String || targetExternalId.trim().isEmpty) {
            throw const ValidationError(
              'Parameter "targetExternalId" is required when hydrating from a target source extension.',
            );
          }
          final result = await metadataHydrator.hydrateFromTargetSource(
            externalId: externalId,
            targetProviderId: targetProviderId,
            targetExternalId: targetExternalId,
          );
          return FulfillmentActionResult(
            ok: true,
            message: 'Metadata hydrated from "${result.source}".',
            data: <String, Object?>{
              'source': result.source,
              'sourceExternalId': result.sourceExternalId,
              'updatedCbzFiles': result.updatedCbzFiles,
              'canonicalIds': result.workRecord.canonicalIds,
            },
          );
        }
        _requireAniListEnabled();
        final rawAnilistId = parameters['anilistId'] ?? targetExternalId;
        final anilistId = rawAnilistId is num
            ? rawAnilistId.toInt()
            : (rawAnilistId is String
                  ? int.tryParse(rawAnilistId.trim())
                  : null);
        final query = parameters['query'] is String
            ? parameters['query'] as String
            : null;
        final result = await metadataHydrator.hydrateFromAniList(
          externalId: externalId,
          anilistId: anilistId,
          query: query,
        );
        return FulfillmentActionResult(
          ok: true,
          message: 'Metadata hydrated from AniList.',
          data: <String, Object?>{
            'source': result.source,
            'sourceExternalId': result.sourceExternalId,
            'updatedCbzFiles': result.updatedCbzFiles,
            'canonicalIds': result.workRecord.canonicalIds,
          },
        );

      case 'reinject_comicinfo':
        final result = await metadataHydrator.reinjectComicInfo(externalId);
        return FulfillmentActionResult(
          ok: true,
          message: 'ComicInfo.xml re-injected.',
          data: <String, Object?>{'updatedCbzFiles': result.updatedCbzFiles},
        );

      default:
        throw ValidationError('Unsupported library action "$action".');
    }
  }

  void _requireAniListEnabled() {
    if (!anilistEnabled) {
      throw const ServiceUnavailableError('AniList integration is disabled.');
    }
  }

  InstalledExtension _requireApprovedExtension(String providerId) {
    final extension = database.extensions.getExtension(providerId);
    if (extension == null) {
      throw NotFoundError('Provider "$providerId" was not found.');
    }
    if (!extension.isApprovedAndMatched) {
      throw ForbiddenError(
        'Extension "$providerId" is not approved for execution.',
      );
    }
    return extension;
  }

  FulfillmentCatalogItem _mapDlsiteSummary(DLsiteWorkMetadata metadata) {
    final coverRef = metadata.coverUrl != null
        ? coverCacheService.registerCover(
            providerId: 'dlsite',
            url: metadata.coverUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogItem(
      providerId: 'dlsite',
      externalId: metadata.workCode,
      canonicalUrl: metadata.productUrl,
      title: metadata.title,
      subtitle: metadata.circle,
      creators: metadata.illustrators,
      tags: metadata.tags,
      language: 'ja',
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
    );
  }

  FulfillmentCatalogDetail _mapDlsiteDetail(DLsiteWorkMetadata metadata) {
    final coverRef = metadata.coverUrl != null
        ? coverCacheService.registerCover(
            providerId: 'dlsite',
            url: metadata.coverUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogDetail(
      providerId: 'dlsite',
      externalId: metadata.workCode,
      canonicalUrl: metadata.productUrl,
      title: metadata.title,
      subtitle: metadata.circle,
      creators: metadata.illustrators,
      tags: metadata.tags,
      language: 'ja',
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
      description: metadata.description,
      releaseDate: metadata.releaseDate,
    );
  }

  FulfillmentCatalogItem _mapAniListSummary(AniListMangaMetadata metadata) {
    final coverRef = metadata.coverImageUrl != null
        ? coverCacheService.registerCover(
            providerId: 'anilist',
            url: metadata.coverImageUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogItem(
      providerId: 'anilist',
      externalId: '${metadata.id}',
      canonicalUrl: metadata.siteUrl,
      title: metadata.title,
      subtitle: metadata.nativeTitle ?? metadata.romajiTitle,
      creators: metadata.authors,
      tags: metadata.tags,
      language: metadata.inferredLanguageIso,
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
    );
  }

  FulfillmentCatalogDetail _mapAniListDetail(AniListMangaMetadata metadata) {
    final coverRef = metadata.coverImageUrl != null
        ? coverCacheService.registerCover(
            providerId: 'anilist',
            url: metadata.coverImageUrl!,
            useRunner: false,
          )
        : null;
    return FulfillmentCatalogDetail(
      providerId: 'anilist',
      externalId: '${metadata.id}',
      canonicalUrl: metadata.siteUrl,
      title: metadata.title,
      subtitle: metadata.nativeTitle ?? metadata.romajiTitle,
      creators: metadata.authors,
      tags: metadata.tags,
      language: metadata.inferredLanguageIso,
      contentRating: metadata.isAdult ? 'nsfw' : 'safe',
      coverRef: coverRef,
      description: metadata.description,
      unitCount: metadata.chapters,
      releaseDate: metadata.startYear?.toString(),
    );
  }

  FulfillmentCatalogItem _rewriteItemCover(
    InstalledExtension extension,
    FulfillmentCatalogItem item,
  ) {
    final safeCanonicalUrl = _sanitizeCanonicalUrl(item.canonicalUrl);
    final coverToken = _registerSafeExtensionImage(extension, item.coverRef);
    return FulfillmentCatalogItem(
      providerId: extension.id,
      externalId: item.externalId,
      canonicalUrl: safeCanonicalUrl,
      title: item.title,
      subtitle: item.subtitle,
      creators: item.creators,
      tags: item.tags,
      language: item.language,
      contentRating: item.contentRating,
      coverRef: coverToken,
      metrics: item.metrics,
    );
  }

  FulfillmentCatalogDetail _rewriteDetailCover(
    InstalledExtension extension,
    FulfillmentCatalogDetail detail,
  ) {
    final safeCanonicalUrl = _sanitizeCanonicalUrl(detail.canonicalUrl);
    final coverToken = _registerSafeExtensionImage(extension, detail.coverRef);
    final safePreviewRefs = <String>[];
    for (final rawPreview in detail.previewRefs) {
      final token = _registerSafeExtensionImage(extension, rawPreview);
      if (token != null) {
        safePreviewRefs.add(token);
      }
    }
    return FulfillmentCatalogDetail(
      providerId: extension.id,
      externalId: detail.externalId,
      canonicalUrl: safeCanonicalUrl,
      title: detail.title,
      subtitle: detail.subtitle,
      creators: detail.creators,
      tags: detail.tags,
      language: detail.language,
      contentRating: detail.contentRating,
      coverRef: coverToken,
      metrics: detail.metrics,
      description: detail.description,
      previewRefs: safePreviewRefs,
      unitCount: detail.unitCount,
      releaseDate: detail.releaseDate,
    );
  }

  String? _sanitizeCanonicalUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return null;
    }
    return validateStrictPublicHttpUrl(rawUrl)?.toString();
  }

  String? _registerSafeExtensionImage(
    InstalledExtension extension,
    String? rawUrl,
  ) {
    if (rawUrl == null || rawUrl.trim().isEmpty) {
      return null;
    }
    final validated = validateStrictPublicHttpUrl(rawUrl);
    if (validated == null) {
      return null;
    }
    return coverCacheService.registerCover(
      providerId: extension.id,
      url: validated.toString(),
      allowedHosts: <String>[validated.host],
      useRunner: true,
    );
  }

  static String _generateRequestId() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return 'req_${bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join()}';
  }
}
