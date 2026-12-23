import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_core/inkarr_core.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('inkarr_trust_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('enforces pending_approval -> approved -> digest_changed TrustGate with purge across ecosystems', () async {
    expect(ExtensionService.defaultMaxArtifactBytes, 32 * 1024 * 1024);
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = Uint8List.fromList(utf8.encode('aidoku-wasm-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final bundleV2 = Uint8List.fromList(utf8.encode('aidoku-wasm-v2'));
    final shaV2 = sha256.convert(bundleV2).toString();

    var activeVersion = 1;
    var serveCorrupted = false;

    final extensionHttp = MockClient((http.Request request) async {
      if (serveCorrupted) {
        return http.Response('tampered', 200);
      }
      return http.Response.bytes(activeVersion == 1 ? bundleV1 : bundleV2, 200);
    });

    final stagedCalls = <String>[];
    final deletedCalls = <String>[];
    final runnerHttp = MockClient((http.Request request) async {
      if (request.method == 'POST' &&
          request.url.path == '/rpc/v1/catalogs/fetch') {
        final sha = activeVersion == 1 ? shaV1 : shaV2;
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'sample-manga',
                'ecosystem': 'aidoku',
                'name': 'Sample Manga',
                'version': '$activeVersion.0.0',
                'downloadUrl': './sample-v$activeVersion.aix',
                'sha256': sha,
                'languages': const <String>['en', 'ja'],
                'contentRating': 'safe',
                'apiFamily': 'aidoku-v1',
              },
            ],
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path == '/rpc/v1/artifacts/stage') {
        final payload = jsonDecode(request.body) as Map<String, Object?>;
        stagedCalls.add(payload['expectedSha256'] as String);
        return http.Response(
          jsonEncode(<String, Object?>{
            'stagedId': 'staged-${stagedCalls.length}',
            'sha256': payload['expectedSha256'],
            'sizeBytes': bundleV1.length,
          }),
          200,
        );
      }
      if (request.method == 'DELETE' &&
          request.url.path.startsWith('/rpc/v1/artifacts/')) {
        deletedCalls.add(request.url.path);
        return http.Response('', 204);
      }
      return http.Response('unexpected', 404);
    });

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret-token',
      httpClient: runnerHttp,
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: runnerClient,
      publicHttpClient: extensionHttp,
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'Community Aidoku',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/repo/index.json',
    );
    final syncedV1 = await service.syncRepository(repo.id);
    expect(syncedV1.single.status, ExtensionStatus.pendingApproval);
    expect(syncedV1.single.ecosystem, ExtensionEcosystem.aidoku);
    expect(
      syncedV1.single.downloadUrl,
      'https://repo.example.com/repo/sample-v1.aix',
    );

    serveCorrupted = true;
    await expectLater(
      service.installExtension('sample-manga'),
      throwsA(isA<ConflictError>()),
    );
    serveCorrupted = false;

    final installedV1 = await service.installExtension('sample-manga');
    final v1FilePath = installedV1.artifactPath!;
    expect(await File(v1FilePath).exists(), isTrue);

    await expectLater(
      service.ensureApprovedAndStage('sample-manga'),
      throwsA(isA<ForbiddenError>()),
    );

    await expectLater(
      service.approveExtension('sample-manga', expectedSha256: shaV2),
      throwsA(isA<ConflictError>()),
    );

    final approvedV1 = await service.approveExtension(
      'sample-manga',
      expectedSha256: shaV1,
    );
    expect(approvedV1.status, ExtensionStatus.approved);
    expect(await service.ensureApprovedAndStage('sample-manga'), 'staged-1');

    // Digest change transitions to digest_changed and purges old artifact.
    activeVersion = 2;
    final syncedV2 = await service.syncRepository(repo.id);
    expect(syncedV2.single.status, ExtensionStatus.digestChanged);
    expect(syncedV2.single.artifactPath, isNull);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-1'));
    expect(await File(v1FilePath).exists(), isFalse);
    await expectLater(
      service.ensureApprovedAndStage('sample-manga'),
      throwsA(isA<ForbiddenError>()),
    );

    final installedV2 = await service.installExtension('sample-manga');
    final v2FilePath = installedV2.artifactPath!;
    await service.approveExtension('sample-manga', expectedSha256: shaV2);
    expect(await service.ensureApprovedAndStage('sample-manga'), 'staged-2');

    // Disabling unstages from runner.
    final disabled = await service.disableExtension('sample-manga');
    expect(disabled.status, ExtensionStatus.disabled);
    expect(deletedCalls, contains('/rpc/v1/artifacts/staged-2'));

    // Repository deletion removes on-disk artifact.
    expect(await File(v2FilePath).exists(), isTrue);
    await service.deleteRepository(repo.id);
    expect(await File(v2FilePath).exists(), isFalse);
  });

  test('blocks cross-repo overwrites, on-disk TOCTOU tampering, and reserved hosts', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final goodBundle = Uint8List.fromList(utf8.encode('good-paperback-bundle'));
    final goodSha = sha256.convert(goodBundle).toString();

    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        final body = jsonDecode(request.body) as Map<String, Object?>;
        final indexUrl = body['repositoryUrl'] as String;
        if (indexUrl.contains('repo2')) {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'pb-ext',
                  'ecosystem': 'paperback',
                  'name': 'Hijack Attempt',
                  'version': '9.9.9',
                  'downloadUrl': 'https://evil.example.com/hijack.zip',
                  'sha256': goodSha,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'extensions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'pb-ext',
                'ecosystem': 'paperback',
                'name': 'Paperback Ext',
                'version': '1.0.0',
                'downloadUrl': 'https://repo.example.com/pb.zip',
                'sha256': goodSha,
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: Directory('${tempDir.path}/extensions'),
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(goodBundle, 200),
      ),
    );
    addTearDown(service.close);

    for (final host in const <String>[
      'localhost',
      'prowlarr',
      'router.local',
      'svc.internal',
      'gw.home.arpa',
      '127.0.0.1',
    ]) {
      expect(
        () => service.addRepository(
          name: 'Bad',
          ecosystem: ExtensionEcosystem.tachi,
          indexUrl: 'https://$host/index.json',
        ),
        throwsA(isA<ValidationError>()),
      );
    }

    final repo1 = service.addRepository(
      name: 'Primary',
      ecosystem: ExtensionEcosystem.paperback,
      indexUrl: 'https://repo.example.com/repo1.json',
    );
    final repo2 = service.addRepository(
      name: 'Secondary',
      ecosystem: ExtensionEcosystem.paperback,
      indexUrl: 'https://other.example.com/repo2.json',
    );

    await service.syncRepository(repo1.id);
    final installed = await service.installExtension('pb-ext');

    await expectLater(
      service.syncRepository(repo2.id),
      throwsA(isA<ConflictError>()),
    );

    // Tamper on disk before approveExtension -> TOCTOU caught and transitions to digest_changed.
    await File(installed.artifactPath!).writeAsBytes(<int>[9, 9, 9]);
    await expectLater(
      service.approveExtension('pb-ext', expectedSha256: goodSha),
      throwsA(isA<ConflictError>()),
    );
    expect(
      db.extensions.getExtension('pb-ext')!.status,
      ExtensionStatus.digestChanged,
    );
  });

  test('withStagedExtension re-stages once after runner restart 404 and approve route enforces expectedSha256', () async {
    final db = InkarrDatabase.inMemory();
    final bundle = Uint8List.fromList(utf8.encode('mangayomi-js-source'));
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/config/extensions');
    await extDir.create(recursive: true);
    final artifactFile = File('${extDir.path}/my-ext.js');
    await artifactFile.writeAsBytes(bundle);

    db.extensions.upsertDiscoveredExtension(
      id: 'my-ext',
      repoId: 'repo-1',
      ecosystem: ExtensionEcosystem.mangayomi,
      name: 'Mangayomi Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/my-ext.js',
      sha256: sha,
      languages: const <String>['en'],
      contentRating: 'safe',
    );
    db.extensions.setInstalledArtifact(
      id: 'my-ext',
      artifactPath: artifactFile.path,
    );

    var stageCount = 0;
    final usedStagedIds = <String>[];
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config',
        dataDir: '${tempDir.path}/data',
        mangaDir: '${tempDir.path}/data/media/manga',
        doujinshiDir: '${tempDir.path}/data/doujinshi',
        apiKey: 'test-api-key',
        runnerUrl: 'http://runner.internal:8093',
        runnerToken: 'runner-secret',
      ),
      database: db,
      runnerHttpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-$stageCount',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final stagedId = body['stagedId'] as String;
          usedStagedIds.add(stagedId);
          if (stagedId == 'staged-1') {
            return http.Response('{"error":"missing"}', 404);
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'my-ext',
                  'externalId': 'm-1',
                  'title': 'Recovered Manga',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(app.close);

    // Missing expectedSha256 -> 400, wrong -> 409, matching -> 200.
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: const <String, String>{
            'x-api-key': 'test-api-key',
            'content-type': 'application/json',
          },
          body: '{}',
        ),
      )).statusCode,
      400,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: const <String, String>{
            'x-api-key': 'test-api-key',
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'expectedSha256': '0' * 64}),
        ),
      )).statusCode,
      409,
    );
    expect(
      (await app.handler(
        shelf.Request(
          'POST',
          Uri.parse('http://localhost:8092/api/v1/extensions/my-ext/approve'),
          headers: const <String, String>{
            'x-api-key': 'test-api-key',
            'content-type': 'application/json',
          },
          body: jsonEncode(<String, Object?>{'expectedSha256': sha}),
        ),
      )).statusCode,
      200,
    );

    final items = await app.extensionService.withStagedExtension(
      'my-ext',
      (stagedId) => app.runnerClient.browse(stagedId: stagedId),
    );
    expect(stageCount, 2);
    expect(usedStagedIds, <String>['staged-1', 'staged-2']);
    expect(items.single.title, 'Recovered Manga');
  });

  test('re-fetches catalog before staging and after runner restart 404 for mangayomi extension', () async {
    final db = InkarrDatabase.inMemory();
    final bundle = Uint8List.fromList(utf8.encode('mangayomi-js-restart'));
    final sha = sha256.convert(bundle).toString();
    final extDir = Directory('${tempDir.path}/config_my/extensions');
    await extDir.create(recursive: true);
    final artifactFile = File('${extDir.path}/my-restart.js');
    await artifactFile.writeAsBytes(bundle);

    db.extensions.upsertRepository(
      ExtensionRepository(
        id: 'repo-my',
        name: 'Mangayomi Repo',
        ecosystem: ExtensionEcosystem.mangayomi,
        indexUrl: 'https://repo.example.com/mangayomi/index.json',
        enabled: true,
        createdAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    db.extensions.upsertDiscoveredExtension(
      id: 'my-restart',
      repoId: 'repo-my',
      ecosystem: ExtensionEcosystem.mangayomi,
      name: 'Mangayomi Restart Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/mangayomi/my-restart.js',
      sha256: sha,
      languages: const <String>['en'],
      contentRating: 'safe',
    );
    db.extensions.setInstalledArtifact(
      id: 'my-restart',
      artifactPath: artifactFile.path,
    );
    db.extensions.approveExtension('my-restart', sha);

    final events = <String>[];
    var stageCount = 0;
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          expect(body['ecosystem'], 'mangayomi');
          expect(
            body['repositoryUrl'],
            'https://repo.example.com/mangayomi/index.json',
          );
          events.add('catalog:fetch');
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'my-restart',
                  'ecosystem': 'mangayomi',
                  'name': 'Mangayomi Restart Ext',
                  'version': '1.0.0',
                  'downloadUrl':
                      'https://repo.example.com/mangayomi/my-restart.js',
                  'sha256': sha,
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/artifacts/stage') {
          stageCount += 1;
          events.add('stage:$stageCount');
          return http.Response(
            jsonEncode(<String, Object?>{
              'stagedId': 'staged-$stageCount',
              'sha256': sha,
              'sizeBytes': bundle.length,
            }),
            200,
          );
        }
        if (request.url.path == '/rpc/v1/sessions/browse') {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final stagedId = body['stagedId'] as String;
          events.add('browse:$stagedId');
          if (stagedId == 'staged-1') {
            return http.Response('{"error":"missing"}', 404);
          }
          return http.Response(
            jsonEncode(const <String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'providerId': 'my-restart',
                  'externalId': 'm-42',
                  'title': 'Catalog Repopulated Manga',
                  'creators': <String>[],
                  'tags': <String>[],
                  'contentRating': 'safe',
                  'metrics': <String, Object?>{},
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient((_) async => http.Response('', 200)),
    );
    addTearDown(service.close);

    final items = await service.withStagedExtension(
      'my-restart',
      (stagedId) => runnerClient.browse(stagedId: stagedId),
    );
    expect(items.single.title, 'Catalog Repopulated Manga');
    expect(events, <String>[
      'catalog:fetch',
      'stage:1',
      'browse:staged-1',
      'catalog:fetch',
      'stage:2',
      'browse:staged-2',
    ]);
  });

  test('masks secret-like per-extension settings, preserves on redacted/partial updates, and registers with SecretRedactor', () async {
    final db = InkarrDatabase.inMemory();
    db.extensions.upsertDiscoveredExtension(
      id: 'secret-ext',
      repoId: 'repo-secret',
      ecosystem: ExtensionEcosystem.aidoku,
      name: 'Secret Ext',
      version: '1.0.0',
      downloadUrl: 'https://repo.example.com/secret.aix',
      sha256: 'a' * 64,
      languages: const <String>['en'],
      contentRating: 'safe',
    );
    // Pre-existing stored secret should be registered during app startup.
    db.extensions.updateSettings('secret-ext', const <String, Object?>{
      'baseUrl': 'https://source.example.com',
      'authCookie': 'preexisting-cookie-value-999',
    });

    final redactor = SecretRedactor();
    final app = InkarrApp.create(
      config: InkarrConfig(
        configDir: '${tempDir.path}/config_secret',
        dataDir: '${tempDir.path}/data_secret',
        mangaDir: '${tempDir.path}/data_secret/media/manga',
        doujinshiDir: '${tempDir.path}/data_secret/doujinshi',
        apiKey: 'test-api-key',
      ),
      database: db,
      redactor: redactor,
    );
    addTearDown(app.close);

    expect(isSecretLikeSettingKey('sitePassword'), isTrue);
    expect(isSecretLikeSettingKey('api_key'), isTrue);
    expect(isSecretLikeSettingKey('apiKey'), isTrue);
    expect(isSecretLikeSettingKey('sessionToken'), isTrue);
    expect(isSecretLikeSettingKey('authCookie'), isTrue);
    expect(isSecretLikeSettingKey('clientSecret'), isTrue);
    expect(isSecretLikeSettingKey('baseUrl'), isFalse);

    expect(
      redactor.redactString('leak=preexisting-cookie-value-999'),
      isNot(contains('preexisting-cookie-value-999')),
    );

    final putResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8092/api/v1/extensions/secret-ext/settings',
        ),
        headers: const <String, String>{
          'x-api-key': 'test-api-key',
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'password': 'super-secret-ext-password',
          'emptyToken': '',
        }),
      ),
    );
    expect(putResponse.statusCode, 200);
    final putBody = await putResponse.readAsString();
    expect(putBody, isNot(contains('super-secret-ext-password')));
    expect(putBody, isNot(contains('preexisting-cookie-value-999')));
    expect(
      redactor.redactString('leak=super-secret-ext-password'),
      isNot(contains('super-secret-ext-password')),
    );

    final listResponse = await app.handler(
      shelf.Request(
        'GET',
        Uri.parse('http://localhost:8092/api/v1/extensions'),
        headers: const <String, String>{'x-api-key': 'test-api-key'},
      ),
    );
    expect(listResponse.statusCode, 200);
    final listBody = await listResponse.readAsString();
    expect(listBody, isNot(contains('super-secret-ext-password')));
    expect(listBody, isNot(contains('preexisting-cookie-value-999')));
    final listJson = jsonDecode(listBody) as Map<String, Object?>;
    final settingsJson =
        ((listJson['items'] as List<Object?>).single
                as Map<String, Object?>)['settings']
            as Map<String, Object?>;
    expect(settingsJson['baseUrl'], 'https://source.example.com');
    expect(settingsJson['authCookie'], redactedSettingSentinel);
    expect(settingsJson['password'], redactedSettingSentinel);
    expect(settingsJson['emptyToken'], '');

    // Echoing redacted sentinel + partial update preserves stored secrets.
    final updateResponse = await app.handler(
      shelf.Request(
        'PUT',
        Uri.parse(
          'http://localhost:8092/api/v1/extensions/secret-ext/settings',
        ),
        headers: const <String, String>{
          'x-api-key': 'test-api-key',
          'content-type': 'application/json',
        },
        body: jsonEncode(const <String, Object?>{
          'baseUrl': 'https://updated.example.com',
          'password': redactedSettingSentinel,
        }),
      ),
    );
    expect(updateResponse.statusCode, 200);
    final stored = db.extensions.getExtension('secret-ext')!;
    expect(stored.settings['baseUrl'], 'https://updated.example.com');
    expect(stored.settings['password'], 'super-secret-ext-password');
    expect(stored.settings['authCookie'], 'preexisting-cookie-value-999');
  });

  test('version change on stable downloadUrl without catalog sha256 triggers digestChanged and clears artifact', () async {
    final db = InkarrDatabase.inMemory();
    addTearDown(db.close);

    final bundleV1 = Uint8List.fromList(utf8.encode('stable-url-v1'));
    final shaV1 = sha256.convert(bundleV1).toString();
    final extDir = Directory('${tempDir.path}/stable_url_ext');
    await extDir.create(recursive: true);

    var currentVersion = '1.0.0';
    final runnerClient = RunnerRpcClient(
      baseUrl: 'http://runner.internal:8093',
      token: 'runner-secret',
      httpClient: MockClient((http.Request request) async {
        if (request.url.path == '/rpc/v1/catalogs/fetch') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'extensions': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'stable-ext',
                  'ecosystem': 'aidoku',
                  'name': 'Stable URL Ext',
                  'version': currentVersion,
                  'downloadUrl': 'https://repo.example.com/latest.aix',
                  'sha256': '',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('unexpected', 404);
      }),
    );
    addTearDown(runnerClient.close);

    final service = ExtensionService(
      database: db,
      extensionsDirectory: extDir,
      runnerClient: runnerClient,
      publicHttpClient: MockClient(
        (_) async => http.Response.bytes(bundleV1, 200),
      ),
    );
    addTearDown(service.close);

    final repo = service.addRepository(
      name: 'No Digest Repo',
      ecosystem: ExtensionEcosystem.aidoku,
      indexUrl: 'https://repo.example.com/index.json',
    );
    await service.syncRepository(repo.id);
    final installed = await service.installExtension('stable-ext');
    final artifactPath = installed.artifactPath!;
    expect(await File(artifactPath).exists(), isTrue);
    final approved = await service.approveExtension(
      'stable-ext',
      expectedSha256: shaV1,
    );
    expect(approved.status, ExtensionStatus.approved);

    // Same version & same stable URL without digest stays approved.
    final resyncSame = await service.syncRepository(repo.id);
    expect(resyncSame.single.status, ExtensionStatus.approved);
    expect(resyncSame.single.sha256, shaV1);
    expect(resyncSame.single.artifactPath, artifactPath);

    // Version bump on the same stable URL without digest forces re-approval.
    currentVersion = '1.1.0';
    final resyncBump = await service.syncRepository(repo.id);
    expect(resyncBump.single.status, ExtensionStatus.digestChanged);
    expect(resyncBump.single.sha256, isEmpty);
    expect(resyncBump.single.artifactPath, isNull);
    expect(await File(artifactPath).exists(), isFalse);
    await expectLater(
      service.ensureApprovedAndStage('stable-ext'),
      throwsA(isA<ForbiddenError>()),
    );
  });
}
