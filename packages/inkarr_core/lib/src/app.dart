import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_static/shelf_static.dart';
import 'package:uniseerr_dlsite/uniseerr_dlsite.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'clients/anilist_client.dart';
import 'clients/komga_notifier.dart';
import 'clients/runner_rpc_client.dart';
import 'clients/webhook_dispatcher.dart';
import 'config/inkarr_config.dart';
import 'pipeline/cbz_packager.dart';
import 'pipeline/metadata_hydrator.dart';
import 'routes/auth_routes.dart';
import 'routes/extension_settings_routes.dart';
import 'routes/fulfillment_routes.dart';
import 'routes/route_registry.dart';
import 'routes/system_docs_routes.dart';
import 'services/auth_service.dart';
import 'services/cover_cache_service.dart';
import 'services/dlsite_user_service.dart';
import 'services/extension_service.dart';
import 'services/fulfillment_service.dart';
import 'services/job_worker.dart';
import 'storage/inkarr_database.dart';

/// Assembled Inkarr core application wiring persistence, security middleware,
/// services, background worker, routers, and optional static SPA hosting.
final class InkarrApp {
  InkarrApp._({
    required this.config,
    required this.database,
    required this.redactor,
    required this.authService,
    required this.extensionService,
    required this.runnerClient,
    required this.aniListClient,
    required this.dlsiteUserService,
    required this.coverCacheService,
    required this.cbzPackager,
    required this.metadataHydrator,
    required this.komgaNotifier,
    required this.webhookDispatcher,
    required this.prowlarrClient,
    required this.sabnzbdClient,
    required this.qbittorrentClient,
    required this.fulfillmentService,
    required this.jobWorker,
    required this.registeredRoutes,
    required this.handler,
    required this._ownedHttpClients,
  });

  /// Constructs a wired [InkarrApp] with optional test doubles for every
  /// external boundary (`http.Client`, [PasswordHasher], [BoundedRateLimiter],
  /// `directHostResolver`, and OpenAPI YAML).
  factory InkarrApp.create({
    required InkarrConfig config,
    InkarrDatabase? database,
    SecretRedactor? redactor,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? rateLimiter,
    http.Client? dlsiteHttpClient,
    http.Client? aniListHttpClient,
    http.Client? extensionHttpClient,
    http.Client? coverHttpClient,
    http.Client? runnerHttpClient,
    http.Client? komgaHttpClient,
    http.Client? prowlarrHttpClient,
    http.Client? sabnzbdHttpClient,
    http.Client? qbittorrentHttpClient,
    http.Client? webhookHttpClient,
    String? Function(shelf.Request request)? directHostResolver,
    String? openApiYamlOverride,
    String? openApiSpecPath,
    Logger? logger,
    DateTime Function()? clock,
  }) {
    final effectiveRedactor = redactor ?? SecretRedactor();
    config.registerSecrets(effectiveRedactor);
    final effectiveLogger = logger ?? Logger('inkarr');
    final effectiveDatabase =
        database ?? InkarrDatabase.open(config.databasePath);
    final ownedHttpClients = <http.Client>[];

    final mangaDirectory = Directory(config.mangaDir);
    final doujinshiDirectory = Directory(config.doujinshiDir);
    final dataDirectory = Directory(config.dataDir);
    final extensionsDirectory = Directory(config.extensionsDirectory);
    final coversDirectory = Directory(config.coversDirectory);
    final dlsiteCookiesDirectory = Directory(config.dlsiteCookiesDirectory);

    final effectiveDlsiteHttp =
        dlsiteHttpClient ?? PublicHttpClient(httpsOnly: true);
    if (dlsiteHttpClient == null) {
      ownedHttpClients.add(effectiveDlsiteHttp);
    }

    final dlsiteClient = DLsiteClient(
      httpClient: effectiveDlsiteHttp,
      secretRedactor: effectiveRedactor,
      clock: clock,
    );

    final aniListClient = AniListClient(httpClient: aniListHttpClient);

    final runnerClient = RunnerRpcClient(
      baseUrl: config.runnerUrl,
      token: config.runnerToken,
      httpClient: runnerHttpClient,
      redactor: effectiveRedactor,
    );

    final komgaNotifier = KomgaNotifier(
      baseUrl: config.komgaUrl,
      apiKey: config.komgaApiKey,
      username: config.komgaUsername,
      password: config.komgaPassword,
      libraryId: config.komgaLibraryId,
      httpClient: komgaHttpClient,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
    );

    final webhookDispatcher = WebhookDispatcher(
      webhookUrl: config.webhookUrl,
      webhookSecret: config.webhookSecret,
      instanceId: config.webhookInstanceId,
      httpClient: webhookHttpClient,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
      clock: clock,
    );

    final prowlarrClient =
        config.prowlarrUrl != null && config.prowlarrApiKey != null
        ? ProwlarrClient(
            baseUrl: config.prowlarrUrl!,
            apiKey: config.prowlarrApiKey!,
            httpClient: prowlarrHttpClient,
            redactor: effectiveRedactor,
          )
        : null;

    final sabnzbdClient =
        config.sabnzbdUrl != null && config.sabnzbdApiKey != null
        ? SabnzbdClient(
            baseUrl: config.sabnzbdUrl!,
            apiKey: config.sabnzbdApiKey!,
            httpClient: sabnzbdHttpClient,
            redactor: effectiveRedactor,
          )
        : null;

    final qbittorrentClient =
        config.qbittorrentUrl != null &&
            config.qbittorrentUsername != null &&
            config.qbittorrentPassword != null
        ? QbittorrentClient(
            baseUrl: config.qbittorrentUrl!,
            username: config.qbittorrentUsername!,
            password: config.qbittorrentPassword!,
            httpClient: qbittorrentHttpClient,
            redactor: effectiveRedactor,
          )
        : null;

    final remotePathMapper = config.remotePathMappings.isNotEmpty
        ? RemotePathMapper(
            mappings: config.remotePathMappings,
            allowedLocalRoot: dataDirectory,
          )
        : null;

    final authService = AuthService(
      config: config,
      database: effectiveDatabase,
      passwordHasher: passwordHasher,
      rateLimiter: rateLimiter,
      directHostResolver: directHostResolver,
      clock: clock,
    );

    final extensionService = ExtensionService(
      database: effectiveDatabase,
      extensionsDirectory: extensionsDirectory,
      runnerClient: runnerClient,
      publicHttpClient: extensionHttpClient,
      secretRedactor: effectiveRedactor,
    );

    final coverCacheService = CoverCacheService(
      coversDirectory: coversDirectory,
      runnerClient: runnerClient,
      publicHttpClient: coverHttpClient,
    );

    final dlsiteUserService = DlsiteUserService(
      cookiesDirectory: dlsiteCookiesDirectory,
      dlsiteClient: dlsiteClient,
      secretRedactor: effectiveRedactor,
    );

    final cbzPackager = CbzPackager(
      mangaDirectory: mangaDirectory,
      doujinshiDirectory: doujinshiDirectory,
      database: effectiveDatabase,
      komgaNotifier: komgaNotifier,
      logger: effectiveLogger,
    );

    final metadataHydrator = MetadataHydrator(
      database: effectiveDatabase,
      cbzPackager: cbzPackager,
      aniListClient: aniListClient,
      extensionService: extensionService,
      runnerClient: runnerClient,
      komgaNotifier: komgaNotifier,
    );

    final fulfillmentService = FulfillmentService(
      database: effectiveDatabase,
      extensionService: extensionService,
      runnerClient: runnerClient,
      dlsiteClient: dlsiteClient,
      aniListClient: aniListClient,
      coverCacheService: coverCacheService,
      prowlarrClient: prowlarrClient,
      cbzPackager: cbzPackager,
      metadataHydrator: metadataHydrator,
      komgaNotifier: komgaNotifier,
      webhookDispatcher: webhookDispatcher,
      anilistEnabled: config.anilistEnabled,
    );

    final jobWorker = JobWorker(
      database: effectiveDatabase,
      dataDirectory: dataDirectory,
      extensionService: extensionService,
      runnerClient: runnerClient,
      dlsiteUserService: dlsiteUserService,
      cbzPackager: cbzPackager,
      komgaNotifier: komgaNotifier,
      webhookDispatcher: webhookDispatcher,
      metadataHydrator: metadataHydrator,
      anilistEnabled: config.anilistEnabled,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      remotePathMapper: remotePathMapper,
      redactor: effectiveRedactor,
      logger: effectiveLogger,
    );

    final router = Router(
      notFoundHandler: _buildFallbackHandler(config.staticDir),
    );
    final registry = RouteRegistry(router: router, authService: authService);

    registerSystemDocsRoutes(
      registry: registry,
      config: config,
      fulfillmentService: fulfillmentService,
      openApiYamlOverride: openApiYamlOverride,
      openApiSpecPath: openApiSpecPath,
    );
    registerAuthRoutes(registry, authService);
    registerFulfillmentRoutes(
      registry: registry,
      database: effectiveDatabase,
      fulfillmentService: fulfillmentService,
      coverCacheService: coverCacheService,
      dlsiteUserService: dlsiteUserService,
      cbzPackager: cbzPackager,
    );
    registerExtensionAndSettingsRoutes(
      registry: registry,
      database: effectiveDatabase,
      extensionService: extensionService,
    );

    final handler = const shelf.Pipeline()
        .addMiddleware(
          domainErrorMiddleware(
            redactor: effectiveRedactor,
            logger: effectiveLogger,
          ),
        )
        .addMiddleware(_securityHeadersPreservingSandboxMiddleware())
        .addMiddleware(
          sameOriginCsrfMiddleware(
            proxyPolicy: config.trustedProxyPolicy,
            publicBaseUrl: config.publicBaseUrl,
            directHostResolver: directHostResolver,
            redactor: effectiveRedactor,
          ),
        )
        .addHandler(router.call);

    return InkarrApp._(
      config: config,
      database: effectiveDatabase,
      redactor: effectiveRedactor,
      authService: authService,
      extensionService: extensionService,
      runnerClient: runnerClient,
      aniListClient: aniListClient,
      dlsiteUserService: dlsiteUserService,
      coverCacheService: coverCacheService,
      cbzPackager: cbzPackager,
      metadataHydrator: metadataHydrator,
      komgaNotifier: komgaNotifier,
      webhookDispatcher: webhookDispatcher,
      prowlarrClient: prowlarrClient,
      sabnzbdClient: sabnzbdClient,
      qbittorrentClient: qbittorrentClient,
      fulfillmentService: fulfillmentService,
      jobWorker: jobWorker,
      registeredRoutes: registry.routes,
      handler: handler,
      ownedHttpClients: ownedHttpClients,
    );
  }

  final InkarrConfig config;
  final InkarrDatabase database;
  final SecretRedactor redactor;
  final AuthService authService;
  final ExtensionService extensionService;
  final RunnerRpcClient runnerClient;
  final AniListClient aniListClient;
  final DlsiteUserService dlsiteUserService;
  final CoverCacheService coverCacheService;
  final CbzPackager cbzPackager;
  final MetadataHydrator metadataHydrator;
  final KomgaNotifier komgaNotifier;
  final WebhookDispatcher webhookDispatcher;
  final ProwlarrClient? prowlarrClient;
  final SabnzbdClient? sabnzbdClient;
  final QbittorrentClient? qbittorrentClient;
  final FulfillmentService fulfillmentService;
  final JobWorker jobWorker;
  final List<RegisteredRoute> registeredRoutes;
  final shelf.Handler handler;
  final List<http.Client> _ownedHttpClients;

  /// Stops background workers and closes database/HTTP resources.
  Future<void> close() async {
    await jobWorker.stop();
    komgaNotifier.dispose();
    aniListClient.close();
    runnerClient.close();
    webhookDispatcher.close();
    prowlarrClient?.close();
    sabnzbdClient?.close();
    qbittorrentClient?.close();
    extensionService.close();
    coverCacheService.close();
    for (final client in _ownedHttpClients) {
      client.close();
    }
    database.close();
  }

  static shelf.Middleware _securityHeadersPreservingSandboxMiddleware() {
    final baseline = securityHeadersMiddleware();
    return (shelf.Handler innerHandler) {
      return (shelf.Request request) async {
        String? strictPolicy;
        Future<shelf.Response> wrappedInner(shelf.Request innerRequest) async {
          final response = await innerHandler(innerRequest);
          final existingPolicy = response.headers['content-security-policy'];
          if (existingPolicy != null) {
            final lowerPolicy = existingPolicy.toLowerCase();
            if (lowerPolicy.contains('sandbox') ||
                lowerPolicy.contains("default-src 'none'")) {
              strictPolicy = existingPolicy;
            }
          }
          return response;
        }

        final response = await baseline(wrappedInner)(request);
        if (strictPolicy != null) {
          return response.change(
            headers: <String, Object>{'content-security-policy': strictPolicy!},
          );
        }
        return response;
      };
    };
  }

  static shelf.Handler _buildFallbackHandler(String? staticDir) {
    if (staticDir == null || staticDir.trim().isEmpty) {
      return (shelf.Request request) =>
          const NotFoundError('Route not found.').toShelfResponse();
    }
    final directory = Directory(staticDir);
    if (!directory.existsSync()) {
      return (shelf.Request request) =>
          const NotFoundError('Route not found.').toShelfResponse();
    }
    final staticHandler = createStaticHandler(
      directory.path,
      defaultDocument: 'index.html',
    );
    final indexFile = File(path.join(directory.path, 'index.html'));
    return (shelf.Request request) async {
      final lowerPath = '/${request.url.path}'.toLowerCase();
      if (lowerPath == '/api' ||
          lowerPath.startsWith('/api/') ||
          lowerPath == '/api-docs' ||
          lowerPath.startsWith('/api-docs/') ||
          lowerPath == '/swagger-ui' ||
          lowerPath.startsWith('/swagger-ui/')) {
        return const NotFoundError('Route not found.').toShelfResponse();
      }
      final response = await staticHandler(request);
      if (response.statusCode != 404 ||
          request.method != 'GET' ||
          !await indexFile.exists()) {
        return response;
      }
      final html = await indexFile.readAsString();
      return shelf.Response.ok(
        html,
        headers: const <String, String>{
          'content-type': 'text/html; charset=utf-8',
        },
      );
    };
  }
}
