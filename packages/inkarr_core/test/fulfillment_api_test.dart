import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_core/inkarr_core.dart';
import 'package:path/path.dart' as path;
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final List<int> _jpegBytes = <int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
];

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('inkarr_api_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('Fulfillment v1 routes, Prowlarr [7000, 7030], KomgaNotifier, DLsite session, sandbox CSP, and OpenAPI parity', () async {
    final prowlarrQueries = <Uri>[];
    final komgaCalls = <String>[];
    final mangaDir = Directory(
      path.join(tempDir.path, 'data', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data', 'doujinshi'),
    );
    final sourceDir = Directory(path.join(tempDir.path, 'source'));
    await sourceDir.create(recursive: true);
    await File(path.join(sourceDir.path, '0001.jpg')).writeAsBytes(_jpegBytes);

    final db = InkarrDatabase.inMemory();
    final openApiPath = path.normalize(
      path.join(
        Directory.current.path,
        '..',
        '..',
        'docs',
        'api',
        'openapi.yaml',
      ),
    );
    final openApiYaml = await File(openApiPath).readAsString();

    final staticDir = Directory(path.join(tempDir.path, 'static'));
    final swaggerDir = Directory(path.join(staticDir.path, 'swagger-ui'));
    await swaggerDir.create(recursive: true);
    await File(path.join(swaggerDir.path, 'swagger-ui.css'))
        .writeAsString('.swagger-ui { color: black; }');
    await File(path.join(swaggerDir.path, 'swagger-ui-bundle.js'))
        .writeAsString('window.SwaggerUIBundle = function() {};');
    await File(path.join(swaggerDir.path, 'secret.txt'))
        .writeAsString('not-allowlisted');

    final config = InkarrConfig(
      configDir: path.join(tempDir.path, 'config'),
      dataDir: path.join(tempDir.path, 'data'),
      mangaDir: mangaDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'inkarr-api-key-test',
      prowlarrUrl: 'http://prowlarr.local:9696',
      prowlarrApiKey: 'prowlarr-key',
      komgaUrl: 'http://komga.local:25600',
      komgaApiKey: 'komga-key',
      komgaLibraryId: 'komga-lib-1',
      staticDir: staticDir.path,
    );

    final app = InkarrApp.create(
      config: config,
      database: db,
      openApiSpecPath: openApiPath,
      prowlarrHttpClient: MockClient((http.Request request) async {
        prowlarrQueries.add(request.url);
        return http.Response(
          jsonEncode(<Map<String, Object?>>[
            <String, Object?>{
              'guid': 'nzb-manga-1',
              'indexerId': 2,
              'indexer': 'MangaIndexer',
              'title': '[RJ01234567] Test Doujin CBZ',
              'size': 250000000,
              'protocol': 'usenet',
            },
          ]),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }),
      komgaHttpClient: MockClient((http.Request request) async {
        komgaCalls.add('${request.method} ${request.url.path}');
        expect(request.headers['x-api-key'], 'komga-key');
        return http.Response('', 202);
      }),
      coverHttpClient: MockClient((http.Request request) async {
        return http.Response.bytes(_jpegBytes, 200);
      }),
      aniListHttpClient: MockClient((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'Media': <String, Object?>{
                'id': 777,
                'isAdult': false,
                'siteUrl': 'https://anilist.co/manga/777',
                'countryOfOrigin': 'JP',
                'title': const <String, Object?>{'english': 'Hydrated Manga'},
                'genres': const <String>['Fantasy'],
              },
            },
          }),
          200,
        );
      }),
    );
    addTearDown(app.close);

    // Seed one packaged CBZ work in library.
    await app.cbzPackager.packageDirectory(
      CbzPackageRequest(
        providerId: 'dlsite',
        externalId: 'RJ01234567',
        title: 'Test Doujin',
        authors: const <String>['Author A'],
        isAdult: true,
        isOneshot: true,
        sourceDirectory: sourceDir,
      ),
    );

    const authHeaders = <String, String>{'x-api-key': 'inkarr-api-key-test'};

    // OpenAPI 3.1 route & tag coverage gate.
    final report = verifyOpenApiRouteCoverage(
      openApiYamlOrJson: openApiYaml,
      registeredRoutes: app.registeredRoutes,
    );
    expect(
      report.isValid,
      isTrue,
      reason:
          'missingInSpec=${report.missingInSpec}, '
          'extraInSpec=${report.extraInSpec}, '
          'untagged=${report.untaggedOperations}',
    );

    // Healthz is public; /api-docs requires authentication.
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/healthz')),
      )).statusCode,
      200,
    );
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/api-docs')),
      )).statusCode,
      401,
    );
    final docsResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api-docs'),
        headers: authHeaders,
      ),
    );
    expect(docsResponse.statusCode, 200);
    expect(await docsResponse.readAsString(), isNot(contains('https://')));
    expect(
      docsResponse.headers['content-security-policy'],
      contains("script-src 'self'"),
    );

    final initScript = await (await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api-docs/swagger-init.js'),
        headers: authHeaders,
      ),
    )).readAsString();
    expect(initScript, contains('validatorUrl: null'));
    expect(initScript, contains('persistAuthorization: false'));

    // /swagger-ui/* requires auth, serves only the allowlist, and blocks fallback.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/swagger-ui.css'),
        ),
      )).statusCode,
      401,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/swagger-ui-bundle.js'),
        ),
      )).statusCode,
      401,
    );
    expect(
      (await app.handler(
        shelf.Request('GET', Uri.parse('http://localhost:8092/swagger-ui')),
      )).statusCode,
      404,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/Swagger-UI/swagger-ui-bundle.js'),
        ),
      )).statusCode,
      404,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/API/v1/system/status'),
        ),
      )).statusCode,
      404,
    );
    final swaggerCss = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/swagger-ui/swagger-ui.css'),
        headers: authHeaders,
      ),
    );
    expect(swaggerCss.statusCode, 200);
    expect(swaggerCss.headers['content-type'], 'text/css; charset=utf-8');
    expect(swaggerCss.headers['cache-control'], 'no-store');
    expect(swaggerCss.headers['x-content-type-options'], 'nosniff');
    final swaggerJs = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/swagger-ui/swagger-ui-bundle.js'),
        headers: authHeaders,
      ),
    );
    expect(swaggerJs.statusCode, 200);
    expect(
      swaggerJs.headers['content-type'],
      'application/javascript; charset=utf-8',
    );
    expect(swaggerJs.headers['cache-control'], 'no-store');
    expect(swaggerJs.headers['x-content-type-options'], 'nosniff');
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/swagger-ui/secret.txt'),
          headers: authHeaders,
        ),
      )).statusCode,
      404,
    );

    // System status advertises manga mediaType & capabilities.
    final statusJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    expect(statusJson['mediaType'], 'manga');
    expect(
      statusJson['capabilities'],
      containsAll(<String>[
        'catalog',
        'requests',
        'library',
        'dlsite_session',
        'hydrate',
        'releases',
      ]),
    );

    // Cover endpoint preserves strict sandbox CSP and rejects raw URLs.
    expect(
      (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse(
            'http://localhost:8092/api/v1/catalog/cover/https%3A%2F%2Fevil.example%2Fa.jpg',
          ),
          headers: authHeaders,
        ),
      )).statusCode,
      400,
    );
    final coverToken = app.coverCacheService.registerCover(
      providerId: 'dlsite',
      url: 'https://img.dlsite.jp/sample.jpg',
      useRunner: false,
    );
    final okCover = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/catalog/cover/$coverToken'),
        headers: authHeaders,
      ),
    );
    expect(okCover.statusCode, 200);
    expect(okCover.headers['content-type'], 'image/jpeg');
    expect(
      okCover.headers['content-security-policy'],
      "default-src 'none'; sandbox",
    );

    // Releases search sends Newznab Books/Comics categories [7000, 7030].
    final releasesResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/releases/search?query=RJ01234567',
        ),
        headers: authHeaders,
      ),
    );
    expect(releasesResponse.statusCode, 200);
    expect(prowlarrQueries.single.queryParametersAll['categories'], <String>[
      '7000',
      '7030',
    ]);

    // Requests create (202), status poll, idempotent cancel, and 409 on terminal.
    final createResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse('http://localhost:8092/api/v1/requests'),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'externalId': 'RJ01234567',
          'title': 'Test Doujin',
          'requestedBy': 'uniseerr',
        }),
      ),
    );
    expect(createResponse.statusCode, 202);
    final requestId =
        (jsonDecode(await createResponse.readAsString())
                as Map<String, Object?>)['remoteRequestId']
            as String;

    final statusPoll = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse(
          'http://localhost:8092/api/v1/requests/status?ids=$requestId',
        ),
        headers: authHeaders,
      ),
    );
    expect(statusPoll.statusCode, 200);
    final polledItems =
        (jsonDecode(await statusPoll.readAsString())
                as Map<String, Object?>)['items']
            as List<Object?>;
    expect(polledItems, hasLength(1));

    expect(
      (await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8092/api/v1/requests/$requestId'),
          headers: authHeaders,
        ),
      )).statusCode,
      200,
    );
    // Idempotent repeat cancel returns 200.
    expect(
      (await app.handler(
        shelf.Request(
          'DELETE',
          Uri.parse('http://localhost:8092/api/v1/requests/$requestId'),
          headers: authHeaders,
        ),
      )).statusCode,
      200,
    );

    final now = DateTime.now().toUtc().toIso8601String();
    for (final terminalStatus in const <String>['completed', 'failed']) {
      final terminalId = 'req_$terminalStatus';
      db.requests.insert(
        FulfillmentRequestRecord(
          remoteRequestId: terminalId,
          providerId: 'dlsite',
          externalId: 'RJ01234567',
          title: 'Terminal',
          requestedBy: 'uniseerr',
          status: terminalStatus,
          progressPercent: terminalStatus == 'completed' ? 100 : 0,
          stage: terminalStatus,
          isAdult: false,
          createdAt: now,
          updatedAt: now,
        ),
      );
      expect(
        (await app.handler(
          shelf.Request(
            'DELETE',
            Uri.parse('http://localhost:8092/api/v1/requests/$terminalId'),
            headers: authHeaders,
          ),
        )).statusCode,
        409,
      );
    }

    // Library item exposes hasComicInfo and format capabilitiesState flags.
    final libraryItemJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/library/RJ01234567'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    final capabilitiesState =
        libraryItemJson['capabilitiesState'] as Map<String, Object?>;
    expect(capabilitiesState['hasComicInfo'], isTrue);
    expect(capabilitiesState['format'], 'cbz');

    // Library action: hydrate via AniList & reinject_comicinfo & rescan.
    final hydrateResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/RJ01234567/actions/hydrate',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{'anilistId': 777}),
      ),
    );
    expect(hydrateResponse.statusCode, 200);
    final hydrateJson = jsonDecode(
      await hydrateResponse.readAsString(),
    ) as Map<String, Object?>;
    expect(hydrateJson['ok'], isTrue);
    expect((hydrateJson['data'] as Map<String, Object?>)['source'], 'anilist');
    expect(await app.komgaNotifier.flushNow(), isTrue);
    expect(komgaCalls, contains('POST /api/v1/libraries/komga-lib-1/scan'));

    final reinjectResponse = await app.handler(
      shelf.Request(
        'POST',
        Uri.parse(
          'http://localhost:8092/api/v1/library/RJ01234567/actions/reinject_comicinfo',
        ),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: '{}',
      ),
    );
    expect(reinjectResponse.statusCode, 200);

    // DLsite session endpoints (both /dlsite/session and /dlsite-session alias).
    final putSession = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse('http://localhost:8092/api/v1/users/7/dlsite/session'),
        headers: <String, String>{
          ...authHeaders,
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'cookies': '__DLsite_SID=abc123; adultchecked=1',
        }),
      ),
    );
    expect(putSession.statusCode, 200);
    final getSession = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/users/7/dlsite/session'),
        headers: authHeaders,
      ),
    );
    expect(getSession.statusCode, 200);
    expect(await getSession.readAsString(), isNot(contains('abc123')));

    final deleteAlias = await app.handler(
      shelf.Request(
        'DELETE',
        Uri.parse('http://localhost:8092/api/v1/users/7/dlsite-session'),
        headers: authHeaders,
      ),
    );
    expect(deleteAlias.statusCode, 200);
    expect(
      (jsonDecode(await deleteAlias.readAsString())
          as Map<String, Object?>)['configured'],
      isFalse,
    );
  });

  test('KomgaNotifier supports HTTP Basic auth and redacts password', () async {
    String? seenAuth;
    final redactor = SecretRedactor();
    final notifier = KomgaNotifier(
      baseUrl: 'http://komga.local:25600',
      apiKey: null,
      username: 'reader',
      password: 'super-secret-komga-pass',
      libraryId: 'lib-basic',
      httpClient: MockClient((http.Request request) async {
        seenAuth = request.headers['authorization'];
        return http.Response('', 202);
      }),
      redactor: redactor,
    );
    addTearDown(notifier.dispose);

    expect(notifier.isConfigured, isTrue);
    expect(await notifier.flushNow(), isTrue);
    expect(seenAuth, startsWith('Basic '));
    expect(
      redactor.redactString('leak=$seenAuth raw=super-secret-komga-pass'),
      isNot(contains('super-secret-komga-pass')),
    );
  });

  test('disabling ANILIST_ENABLED omits provider and returns 503 for AniList calls', () async {
    final mangaDir = Directory(
      path.join(tempDir.path, 'data_no_anilist', 'media', 'manga'),
    );
    final doujinshiDir = Directory(
      path.join(tempDir.path, 'data_no_anilist', 'doujinshi'),
    );
    final sourceDir = Directory(path.join(tempDir.path, 'source_no_anilist'));
    await sourceDir.create(recursive: true);
    await File(path.join(sourceDir.path, '0001.jpg')).writeAsBytes(_jpegBytes);

    final config = InkarrConfig(
      configDir: path.join(tempDir.path, 'config_no_anilist'),
      dataDir: path.join(tempDir.path, 'data_no_anilist'),
      mangaDir: mangaDir.path,
      doujinshiDir: doujinshiDir.path,
      apiKey: 'inkarr-api-key-test',
      anilistEnabled: false,
    );
    final app = InkarrApp.create(
      config: config,
      database: InkarrDatabase.inMemory(),
    );
    addTearDown(app.close);

    await app.cbzPackager.packageDirectory(
      CbzPackageRequest(
        providerId: 'dlsite',
        externalId: 'RJ01234567',
        title: 'Test Doujin',
        isAdult: true,
        isOneshot: true,
        sourceDirectory: sourceDir,
      ),
    );

    const authHeaders = <String, String>{'x-api-key': 'inkarr-api-key-test'};
    final statusJson = jsonDecode(
      await (await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: authHeaders,
        ),
      )).readAsString(),
    ) as Map<String, Object?>;
    final providerIds = (statusJson['providers'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .map((provider) => provider['id'])
        .toList();
    expect(providerIds, isNot(contains('anilist')));

    for (final uri in <String>[
      'http://localhost:8092/api/v1/catalog/browse?providerId=anilist&query=test',
      'http://localhost:8092/api/v1/catalog/search?providerId=anilist&query=test',
      'http://localhost:8092/api/v1/catalog/anilist/777',
    ]) {
      expect(
        (await app.handler(
          shelf.Request('GET', Uri.parse(uri), headers: authHeaders),
        )).statusCode,
        503,
        reason: 'uri=$uri',
      );
    }

    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse(
            'http://localhost:8092/api/v1/library/RJ01234567/actions/hydrate',
          ),
          headers: <String, String>{
            ...authHeaders,
            'content-type': 'application/json',
          },
          body: jsonEncode(const <String, Object?>{'anilistId': 777}),
        ),
      )).statusCode,
      503,
    );
  });
}
