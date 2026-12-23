import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_runner/inkarr_runner.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';
import 'package:unisource/tachi.dart';
import 'package:unisource/unisource.dart';

import 'test_zip_builder.dart';

final class _SpyUnisourceLoader extends UnisourceLoader {
  _SpyUnisourceLoader(this.ecosystem, {this.catalogEntries = const []});

  @override
  final String ecosystem;

  final List<UnisourceCatalogEntry> catalogEntries;
  int openArtifactCalls = 0;

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async => catalogEntries;

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async => SourceSuccess<Uint8List>(Uint8List(0));

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    openArtifactCalls += 1;
    return const SourceSuccess<List<UnisourceSession>>(<UnisourceSession>[]);
  }
}

final class _FakeTachiHostRuntime implements TachiHostRuntime {
  _FakeTachiHostRuntime({required this.responsesByUrl});

  final Map<String, Object?> responsesByUrl;

  @override
  TachiArtifactPolicy get policy => const TachiArtifactPolicy();

  int runtimeCalls = 0;

  @override
  TachiFetch get fetch => (Uri uri) async {
    final payload = responsesByUrl[uri.toString()];
    if (payload == null) {
      throw UpstreamError('Unexpected Tachi fetch: $uri');
    }
    return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
  };

  @override
  SourceOutcome<TachiRuntime> runtime() {
    runtimeCalls += 1;
    return const SourceFailed<TachiRuntime>(
      RuntimeUnavailableFailure('fake-tachi-runtime-invoked'),
    );
  }
}

final class _FakePublicHttpClient extends http.BaseClient
    implements PublicHttpClient {
  _FakePublicHttpClient(this._handler);

  final Future<http.Response> Function(http.BaseRequest request) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }

  @override
  Set<String>? get allowedHosts => null;

  @override
  bool get exactHostOnly => false;

  @override
  bool get httpsOnly => false;

  @override
  int get maxRedirects => 0;

  @override
  int get maxResponseBytes => 1024 * 1024;

  @override
  Duration get timeout => const Duration(seconds: 5);
}

final class _FakeUnisourceSession implements UnisourceSession {
  _FakeUnisourceSession({required this.identity, this.browseError});

  @override
  final SourceIdentity identity;

  final Object? browseError;

  @override
  final String displayName = 'Fake Manga Source';

  @override
  final Set<ContentKind> contentKinds = const <ContentKind>{ContentKind.manga};

  @override
  final SourceCapabilities capabilities = SourceCapabilities(
    operations: const <SourceOperation>{
      SourceOperation.browse,
      SourceOperation.search,
      SourceOperation.mangaDetails,
      SourceOperation.chapterList,
      SourceOperation.chapterPages,
    },
    apiFamilies: const <String>{'aidoku-wasm'},
  );

  @override
  final String settingsRevision = 'rev-1';

  @override
  final String? language = 'en';

  bool closed = false;

  @override
  Future<SourceOutcome<SearchPage>> browse(
    BrowseRequest request, {
    CancellationToken? cancel,
  }) async {
    final error = browseError;
    if (error != null) {
      throw error;
    }
    return SourceSuccess<SearchPage>(
      SearchPage(
        hits: <SearchHit>[
          SearchHit(
            ref: NativeMangaRef(
              source: identity,
              mangaId: 'manga-1',
              settingsRevision: settingsRevision,
              context: const <String, Object?>{
                'url': 'https://source.example.com/manga-1',
              },
            ),
            title: 'Sample Work',
            coverUrl: 'https://cdn.example.com/cover.png',
            authors: const <String>['Author One'],
          ),
        ],
        nextCursor: '2',
      ),
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> search(
    SearchRequest request, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<SearchPage>(
      SearchPage(
        hits: <SearchHit>[
          SearchHit(
            ref: NativeMangaRef(
              source: identity,
              mangaId: 'manga-search',
              settingsRevision: settingsRevision,
            ),
            title: 'Found: ${request.query}',
            authors: const <String>['Creator'],
          ),
        ],
      ),
    );
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({
    CancellationToken? cancel,
  }) async => const SourceSuccess<List<CatalogListing>>(<CatalogListing>[]);

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({
    CancellationToken? cancel,
  }) async => const SourceSuccess<List<SourceFilterDescriptor>>(
    <SourceFilterDescriptor>[],
  );

  @override
  Future<SourceOutcome<ItemSnapshot>> fetchItem(
    ItemRef ref, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<ItemSnapshot>(
      ItemSnapshot(
        ref: ref,
        metadata: const ItemMetadata(
          title: 'Sample Work',
          authors: <String>['Author One'],
          artists: <String>['Artist One', 'Author One'],
          description: 'Description text',
          tags: <String>['sci-fi'],
          contentRating: ContentRatingLevel.safe,
          url: 'https://source.example.com/manga-1',
          coverUrl: 'https://cdn.example.com/cover.png',
        ),
        units: <ContentUnit>[
          ContentUnit(
            unitId: 'ch-1',
            sourceOrder: 0,
            title: 'Chapter 1',
            unitNumber: 1,
            volumeNumber: 1,
            creators: const <String>['Group A'],
            language: 'en',
            dateUploaded: DateTime.utc(2026, 1, 2),
            url: 'https://source.example.com/manga-1/ch-1',
          ),
        ],
      ),
    );
  }

  @override
  Future<SourceOutcome<UnitContent>> fetchUnitContent(
    ItemRef item,
    ContentUnit unit, {
    CancellationToken? cancel,
  }) async {
    return SourceSuccess<UnitContent>(
      PageListContent(
        pages: <ChapterPage>[
          const ChapterPage(
            index: 0,
            imageUrl: 'https://cdn.example.com/page-0.png',
            headers: <String, String>{'referer': 'https://source.example.com'},
          ),
          ChapterPage(
            index: 1,
            base64Data: base64Encode(const <int>[0x89, 0x50, 0x4E, 0x47]),
          ),
        ],
      ),
    );
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  const runnerToken = 'super-secret-runner-token-xyz';
  late Directory tempDirectory;

  setUp(() async {
    tempDirectory = await Directory.systemTemp.createTemp('inkarr_rpc_');
  });

  tearDown(() async {
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  group('TrustedAidokuLoader and GatedTachiLoader', () {
    test(
      'blocks untrusted and changed SHA-256 digests before openArtifact',
      () async {
        final spy = _SpyUnisourceLoader('aidoku');
        final gate = DigestPinnedTrustGate();
        final loader = TrustedAidokuLoader(inner: spy, trust: gate);

        final originalBytes = buildSampleAixZip(id: 'example.aidoku');
        final alteredBytes = buildSampleAixZip(id: 'example.tampered');
        final repoUri = Uri.parse('https://repo.example.com/index.min.json');
        final entry = UnisourceCatalogEntry(
          id: 'example.aidoku',
          name: 'Example',
          ecosystem: 'aidoku',
          version: 'v1',
          cacheKey: 'aidoku:example.aidoku:1',
          repositoryUrl: repoUri.toString(),
        );

        final firstSeen = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(firstSeen.failureOrNull, isA<TrustFailure>());
        expect(
          (firstSeen.failureOrNull! as TrustFailure).reason,
          equals(TrustFailureReason.firstSeen),
        );
        expect(spy.openArtifactCalls, equals(0));

        final originalDigest = sha256.convert(originalBytes).toString();
        gate.approve('aidoku', repoUri, originalDigest);

        final changed = await loader.openArtifact(
          entry,
          alteredBytes,
          SettingsSnapshot(),
        );
        expect(changed.failureOrNull, isA<TrustFailure>());
        expect(
          (changed.failureOrNull! as TrustFailure).reason,
          equals(TrustFailureReason.changed),
        );
        expect(spy.openArtifactCalls, equals(0));

        final approved = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(approved.isSuccess, isTrue);
        expect(spy.openArtifactCalls, equals(1));

        gate.revoke('aidoku', repoUri, originalDigest);
        final revoked = await loader.openArtifact(
          entry,
          originalBytes,
          SettingsSnapshot(),
        );
        expect(revoked.failureOrNull, isA<TrustFailure>());
        expect(spy.openArtifactCalls, equals(1));
      },
    );

    test(
      'GatedTachiLoader fails closed when disabled and scans when enabled',
      () async {
        final spy = _SpyUnisourceLoader('tachi');
        final disabledLoader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: false,
        );
        final entry = UnisourceCatalogEntry(
          id: 'com.example.ext',
          name: 'Example',
          ecosystem: 'tachi',
          version: 'v1.0',
          cacheKey: 'tachi:com.example.ext:1:jar',
        );
        final evilJar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: 'com/example/Bad.class',
            data: Uint8List.fromList(utf8.encode('java/lang/ProcessBuilder')),
          ),
        ]);

        expect(
          () => disabledLoader.fetchCatalogs(const <String>[
            'https://repo.example.com',
          ]),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => disabledLoader.openArtifact(entry, evilJar, SettingsSnapshot()),
          throwsA(isA<ForbiddenError>()),
        );
        expect(spy.openArtifactCalls, equals(0));

        final enabledLoader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: true,
        );
        expect(
          () => enabledLoader.openArtifact(entry, evilJar, SettingsSnapshot()),
          throwsA(isA<ForbiddenError>()),
        );
        expect(spy.openArtifactCalls, equals(0));
      },
    );

    test(
      'GatedTachiLoader attaches resolved downloadUrl when missing',
      () async {
        final rawEntry = UnisourceCatalogEntry(
          id: 'com.example.ext',
          name: 'Example',
          ecosystem: 'tachi',
          version: 'v1.0.0',
          cacheKey: 'tachi:com.example.ext:1:jar',
          repositoryUrl: 'https://repo.example.com/repo',
          apiFamily: 'jar',
          extra: const <String, Object?>{
            'versionCode': 1,
            'artifactKind': 'jar',
          },
        );
        final spy = _SpyUnisourceLoader(
          'tachi',
          catalogEntries: <UnisourceCatalogEntry>[rawEntry],
        );
        final loader = GatedTachiLoader(
          inner: spy,
          allowJvmExtensions: true,
          resolveDownloadUrl: (entry) =>
              'https://repo.example.com/repo/jar/${entry.id}-v1.0.0.jar',
        );
        final entries = await loader.fetchCatalogs(const <String>[
          'https://repo.example.com/repo',
        ]);
        expect(
          entries.single.extra['downloadUrl'],
          equals(
            'https://repo.example.com/repo/jar/com.example.ext-v1.0.0.jar',
          ),
        );
      },
    );
  });

  group('InkarrUnisourceHost security and multi-ecosystem resolution', () {
    test(
      'publicClient blocks internal and single-label hosts before DNS lookup',
      () async {
        final dnsLookups = <String>[];
        final innerClient = PublicHttpClient(
          maxRedirects: 0,
          dnsLookup: (host) async {
            dnsLookups.add(host);
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          },
        );
        addTearDown(innerClient.close);

        final host = InkarrUnisourceHost(
          cacheRootDirectory: tempDirectory,
          publicClient: innerClient,
        );
        addTearDown(host.close);

        for (final blockedUrl in const <String>[
          'http://prowlarr/api',
          'https://svc.internal/x',
          'https://router.local/y',
          'http://localhost/status',
          'https://nas.home.arpa/feed',
        ]) {
          await expectLater(
            host.publicClient.get(Uri.parse(blockedUrl)),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected $blockedUrl to be blocked pre-DNS',
          );
        }
        expect(dnsLookups, isEmpty);
      },
    );

    test(
      'emits exact Tachi downloadUrl and resolves cached tachi descriptor',
      () async {
        final fingerprint = 'a' * 64;
        const repoBase = 'https://repo.example.com/repo';
        final tachiRuntime = _FakeTachiHostRuntime(
          responsesByUrl: <String, Object?>{
            '$repoBase/repo.json': <String, Object?>{
              'meta': <String, Object?>{
                'name': 'Demo Repo',
                'signingKeyFingerprint': fingerprint,
              },
            },
            '$repoBase/index.json': <Object?>[
              <String, Object?>{
                'packageName': 'com.example.jar',
                'name': 'Jar Source',
                'versionName': '1.2.3',
                'versionCode': '12',
                'extensionLib': '1.6',
                'resources': <String, Object?>{
                  'jarUrl': 'jar/demo-v1.2.3.jar',
                  'apkUrl': 'apk/demo-v1.2.3.apk',
                },
                'sources': <Object?>[
                  <String, Object?>{
                    'id': '1001',
                    'name': 'Jar Source',
                    'language': 'en',
                  },
                ],
              },
              <String, Object?>{
                'packageName': 'com.example.apk',
                'name': 'Apk Source',
                'versionName': '2.0.0',
                'versionCode': '20',
                'extensionLib': '1.6',
                'resources': <String, Object?>{'apkUrl': 'apk/only-v2.0.0.apk'},
                'sources': <Object?>[
                  <String, Object?>{
                    'id': '1002',
                    'name': 'Apk Source',
                    'language': 'en',
                  },
                ],
              },
            ],
          },
        );
        final trustGate = DigestPinnedTrustGate()
          ..approve('tachi', Uri.parse(repoBase), fingerprint);
        final stageStore = ArtifactStageStore(
          stageDirectory: tempDirectory,
          allowJvmExtensions: true,
        );
        final host = InkarrUnisourceHost(
          cacheRootDirectory: tempDirectory,
          trustGate: trustGate,
          allowJvmExtensions: true,
          stageStore: stageStore,
          tachiHostRuntime: tachiRuntime,
        );
        addTearDown(host.close);

        final entries = await host.fetchCatalog(
          ecosystem: 'tachi',
          repositoryUrl: '$repoBase/index.json',
        );
        expect(entries, hasLength(2));
        expect(
          entries[0]['downloadUrl'],
          equals('$repoBase/jar/demo-v1.2.3.jar'),
        );
        expect(entries[0]['apiFamily'], equals('jar'));
        expect(
          entries[1]['downloadUrl'],
          equals('$repoBase/apk/only-v2.0.0.apk'),
        );
        expect(entries[1]['apiFamily'], equals('apk'));

        final cleanJar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: 'com/example/Safe.class',
            data: Uint8List.fromList(utf8.encode('java/lang/Object')),
          ),
        ]);
        final staged = await stageStore.stage(
          StageArtifactRequest(
            ecosystem: 'tachi',
            artifactId: 'com.example.jar',
            expectedSha256: sha256.convert(cleanJar).toString(),
            base64Bytes: base64Encode(cleanJar),
          ),
        );

        await expectLater(
          host.resolveSession(staged.stagedId),
          throwsA(
            isA<ServiceUnavailableError>().having(
              (error) => error.message,
              'message',
              'fake-tachi-runtime-invoked',
            ),
          ),
        );
        expect(tachiRuntime.runtimeCalls, equals(1));
      },
    );

    test('resolveSession invokes paperback and mangayomi loaders instead of hard 503', () async {
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final pbBytes = Uint8List.fromList(utf8.encode('console.log("hi");'));
      final pbStaged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'paperback',
          artifactId: 'demo.paperback',
          expectedSha256: sha256.convert(pbBytes).toString(),
          base64Bytes: base64Encode(pbBytes),
        ),
      );
      await expectLater(
        host.resolveSession(pbStaged.stagedId),
        throwsA(isA<ValidationError>()),
      );

      final myBytes = Uint8List.fromList(
        utf8.encode('class DefaultExtension {}'),
      );
      final myStaged = await stageStore.stage(
        StageArtifactRequest(
          ecosystem: 'mangayomi',
          artifactId: 'demo.mangayomi',
          expectedSha256: sha256.convert(myBytes).toString(),
          base64Bytes: base64Encode(myBytes),
        ),
      );
      await expectLater(
        host.resolveSession(myStaged.stagedId),
        throwsA(isA<UnsupportedMediaTypeError>()),
      );
    });

    test('H1: derives safe external IDs for Paperback repo#sourceId entries and resolves back', () async {
      const repoBase = 'https://repo.example.com/pb/';
      const sourceId = 'MangaDex';
      const originalId = '$repoBase#$sourceId';
      final versioningJson = jsonEncode(<String, Object?>{
        'builtWith': <String, Object?>{'types': '1.0.0-alpha.47'},
        'sources': <Object?>[
          <String, Object?>{
            'id': sourceId,
            'name': 'MangaDex',
            'version': '1.0.0',
            'contentRating': 'SAFE',
            'language': 'en',
          },
        ],
      });
      final fakeClient = _FakePublicHttpClient((request) async {
        expect(request.url.toString(), equals('${repoBase}versioning.json'));
        return http.Response(
          versioningJson,
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });
      final trustGate = DigestPinnedTrustGate();
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: fakeClient,
        trustGate: trustGate,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final entries = await host.fetchCatalog(
        ecosystem: 'paperback',
        repositoryUrl: repoBase,
      );
      expect(entries, hasLength(1));
      final safeId = entries.single['id']! as String;
      expect(safeId, isNot(equals(originalId)));
      expect(validateSafeIdentifier(safeId, fieldName: 'id'), equals(safeId));
      final expectedSuffix = sha256
          .convert(utf8.encode(originalId))
          .toString()
          .substring(0, 12);
      expect(safeId, equals('${sourceId}_$expectedSuffix'));

      final pbBytes = Uint8List.fromList(utf8.encode('var source = {};'));
      final digest = sha256.convert(pbBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'paperback',
        artifactId: safeId,
        expectedSha256: digest,
        base64Bytes: base64Encode(pbBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      expect(
        await trustGate.check('paperback', Uri.parse(originalId), digest),
        isNull,
      );

      // Resolving the session must find the original cached entry (passing
      // trust & admission checks rather than failing with trust_denied or
      // missing bundle metadata).
      try {
        final session = await host.resolveSession(staged.stagedId);
        await session.close();
      } on DomainError catch (error) {
        expect(error.code, isNot(equals('trust_denied')));
      }

      host.revokeStagedApproval(staged.stagedId);
      expect(
        await trustGate.check('paperback', Uri.parse(originalId), digest),
        isA<TrustFailure>(),
      );
    });

    test('H1: sanitizes non-alphanumeric, .., and overly long sourceIds deterministically', () async {
      const repoBase = 'https://repo.example.com/pb/';
      final longSourceId = 'a' * 120;
      final versioningJson = jsonEncode(<String, Object?>{
        'builtWith': <String, Object?>{'types': '1.0.0-alpha.47'},
        'sources': <Object?>[
          <String, Object?>{'id': '___..bad!id', 'version': '1.0.0'},
          <String, Object?>{'id': '!!!', 'version': '1.0.0'},
          <String, Object?>{'id': longSourceId, 'version': '1.0.0'},
        ],
      });
      final fakeClient = _FakePublicHttpClient(
        (_) async => http.Response(versioningJson, 200),
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        publicClient: fakeClient,
      );
      addTearDown(host.close);

      final entries = await host.fetchCatalog(
        ecosystem: 'paperback',
        repositoryUrl: repoBase,
      );
      expect(entries, hasLength(3));
      for (final entry in entries) {
        final safeId = entry['id']! as String;
        expect(validateSafeIdentifier(safeId, fieldName: 'id'), equals(safeId));
        expect(safeId.length, lessThanOrEqualTo(128));
      }
      final fallbackId = entries[1]['id']! as String;
      expect(fallbackId, startsWith('ext_'));
      final longId = entries[2]['id']! as String;
      expect(longId.length, equals(96 + 1 + 12));
    });

    test('H2: recordStagedApproval approves and revokes fallback Paperback fragment trust key', () async {
      final trustGate = DigestPinnedTrustGate();
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        trustGate: trustGate,
        allowJvmExtensions: false,
        stageStore: stageStore,
      );
      addTearDown(host.close);

      final pbBytes = Uint8List.fromList(utf8.encode('var source = {};'));
      final digest = sha256.convert(pbBytes).toString();
      final stageRequest = StageArtifactRequest(
        ecosystem: 'paperback',
        artifactId: 'fallback.paperback',
        expectedSha256: digest,
        base64Bytes: base64Encode(pbBytes),
      );
      final staged = await stageStore.stage(stageRequest);
      host.recordStagedApproval(staged.stagedId, stageRequest, staged.sha256);

      final fallbackKey = Uri(fragment: 'fallback.paperback');
      expect(await trustGate.check('paperback', fallbackKey, digest), isNull);

      host.revokeStagedApproval(staged.stagedId);
      expect(
        await trustGate.check('paperback', fallbackKey, digest),
        isA<TrustFailure>(),
      );
    });
  });

  group('RunnerRpcServer', () {
    Future<shelf.Response> sendRequest(
      RunnerRpcServer server, {
      required String method,
      required String path,
      String? token = runnerToken,
      String? contentType = 'application/json',
      Object? body,
    }) {
      final headers = <String, String>{
        'x-runner-token': ?token,
        'content-type': ?contentType,
      };
      final rawBody = body == null
          ? null
          : (body is String ? body : jsonEncode(body));
      final request = shelf.Request(
        method,
        Uri.parse('http://runner.internal$path'),
        headers: headers,
        body: rawBody,
      );
      return Future<shelf.Response>.value(server.handler(request));
    }

    (
      RunnerRpcServer,
      InkarrUnisourceHost,
      ArtifactStageStore,
      OutboundHttpExecutor,
    )
    buildServer({
      bool allowJvmExtensions = false,
      http.Client? directClient,
      http.Client? proxyClient,
      DnsLookup? dnsLookup,
    }) {
      final httpExecutor = OutboundHttpExecutor(
        directClient: directClient,
        proxyClient: proxyClient,
        dnsLookup: dnsLookup,
      );
      final stageStore = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: allowJvmExtensions,
      );
      final host = InkarrUnisourceHost(
        cacheRootDirectory: tempDirectory,
        allowJvmExtensions: allowJvmExtensions,
        stageStore: stageStore,
      );
      final mediaFetcher = RunnerMediaFetcher(httpExecutor: httpExecutor);
      final server = RunnerRpcServer(
        runnerToken: runnerToken,
        stageStore: stageStore,
        unisourceHost: host,
        mediaFetcher: mediaFetcher,
      );
      return (server, host, stageStore, httpExecutor);
    }

    test(
      'serves unauthenticated /healthz with ecosystems and JVM flag',
      () async {
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final response = await sendRequest(
          server,
          method: 'GET',
          path: '/healthz',
          token: null,
          contentType: null,
        );
        expect(response.statusCode, equals(200));
        expect(response.headers['x-content-type-options'], equals('nosniff'));
        expect(response.headers['x-frame-options'], equals('DENY'));

        final payload =
            jsonDecode(await response.readAsString()) as Map<String, Object?>;
        expect(payload['status'], equals('ok'));
        expect(payload['allowJvmExtensions'], isFalse);
        expect(
          payload['ecosystems'],
          equals(<String>['aidoku', 'paperback', 'mangayomi', 'tachi']),
        );
      },
    );

    test(
      'enforces X-Runner-Token auth (401) and JSON Content-Type (415)',
      () async {
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        for (final path in const <String>[
          '/rpc/v1/artifacts/stage',
          '/rpc/v1/catalogs/fetch',
          '/rpc/v1/sessions/browse',
          '/rpc/v1/sessions/search',
          '/rpc/v1/sessions/item',
          '/rpc/v1/sessions/pages',
          '/rpc/v1/media/fetch',
        ]) {
          final missing = await sendRequest(
            server,
            method: 'POST',
            path: path,
            token: null,
            body: const <String, Object?>{},
          );
          expect(
            missing.statusCode,
            equals(401),
            reason: 'Missing token on $path',
          );

          final wrong = await sendRequest(
            server,
            method: 'POST',
            path: path,
            token: 'wrong-token',
            body: const <String, Object?>{},
          );
          expect(wrong.statusCode, equals(401), reason: 'Wrong token on $path');

          final wrongBodyText = await wrong.readAsString();
          expect(wrongBodyText, isNot(contains(runnerToken)));
        }

        final nonJson = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          contentType: 'text/plain',
          body: '{}',
        );
        expect(nonJson.statusCode, equals(415));
      },
    );

    test('stages, runs session browse/search/item/pages with base64Data, and deletes', () async {
      final (server, host, _, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final aixBytes = buildSampleAixZip(id: 'demo.manga');
      final digest = sha256.convert(aixBytes).toString();
      final stageResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/artifacts/stage',
        body: StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.manga',
          expectedSha256: digest,
          base64Bytes: base64Encode(aixBytes),
        ).toJson(),
      );
      expect(stageResponse.statusCode, equals(200));
      final staged = StageArtifactResponse.fromJson(
        jsonDecode(await stageResponse.readAsString()) as Map<String, Object?>,
      );

      final fakeSession = _FakeUnisourceSession(
        identity: SourceIdentity(
          ecosystem: 'aidoku',
          packageId: 'demo.manga',
          sourceId: 'demo.manga',
          artifact: ArtifactBinding(sha256: digest, kind: 'aix', version: '1'),
        ),
      );
      host.registerSession(staged.stagedId, fakeSession);

      final browseResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/browse',
        body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
      );
      expect(browseResponse.statusCode, equals(200));
      final browseJson = jsonDecode(
        await browseResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(browseJson['hasMore'], isTrue);
      expect(browseJson['nextCursor'], equals('2'));
      final browseItems = browseJson['items']! as List<Object?>;
      final firstItem = FulfillmentCatalogItem.fromJson(
        browseItems.first! as Map<String, Object?>,
      );
      expect(firstItem.externalId, equals('manga-1'));
      expect(firstItem.title, equals('Sample Work'));

      final searchResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/search',
        body: <String, Object?>{'stagedId': staged.stagedId, 'query': 'dune'},
      );
      expect(searchResponse.statusCode, equals(200));
      final searchJson = jsonDecode(
        await searchResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(searchJson['hasMore'], isFalse);
      final searchItems = searchJson['items']! as List<Object?>;
      expect(
        FulfillmentCatalogItem.fromJson(
          searchItems.first! as Map<String, Object?>,
        ).title,
        equals('Found: dune'),
      );

      final itemResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/item',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
        },
      );
      expect(itemResponse.statusCode, equals(200));
      final itemJson =
          jsonDecode(await itemResponse.readAsString()) as Map<String, Object?>;
      expect(itemJson.containsKey('context'), isFalse);
      final detail = FulfillmentCatalogDetail.fromJson(
        itemJson['detail']! as Map<String, Object?>,
      );
      expect(detail.creators, equals(<String>['Author One', 'Artist One']));
      expect(detail.unitCount, equals(1));
      final chapters = itemJson['chapters']! as List<Object?>;
      expect(
        (chapters.first! as Map<String, Object?>)['chapterId'],
        equals('ch-1'),
      );

      final itemWithContextResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/item',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
          'context': <String, Object?>{'slug': 'sample-work', 'page': 1},
        },
      );
      expect(itemWithContextResponse.statusCode, equals(200));
      final itemWithContextJson = jsonDecode(
        await itemWithContextResponse.readAsString(),
      ) as Map<String, Object?>;
      expect(
        itemWithContextJson['context'],
        equals(<String, Object?>{'slug': 'sample-work', 'page': 1}),
      );

      final pagesResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/sessions/pages',
        body: <String, Object?>{
          'stagedId': staged.stagedId,
          'externalId': 'manga-1',
          'chapterId': 'ch-1',
        },
      );
      expect(pagesResponse.statusCode, equals(200));
      final pagesJson = jsonDecode(
        await pagesResponse.readAsString(),
      ) as Map<String, Object?>;
      final pages = pagesJson['pages']! as List<Object?>;
      expect(pages, hasLength(2));
      final page0 = pages[0]! as Map<String, Object?>;
      expect(page0['url'], equals('https://cdn.example.com/page-0.png'));
      expect(
        page0['headers'],
        equals(<String, Object?>{'referer': 'https://source.example.com'}),
      );
      final page1 = pages[1]! as Map<String, Object?>;
      expect(
        base64Decode(page1['base64Data']! as String),
        equals(<int>[0x89, 0x50, 0x4E, 0x47]),
      );

      final deleteResponse = await sendRequest(
        server,
        method: 'DELETE',
        path: '/rpc/v1/artifacts/${staged.stagedId}',
        contentType: null,
      );
      expect(deleteResponse.statusCode, equals(200));
      expect(fakeSession.closed, isTrue);
    });

    test('rejects disabled tachi and internal repository URLs on /rpc/v1/catalogs/fetch', () async {
      final (server, host, _, executor) = buildServer();
      addTearDown(() async {
        await host.close();
        executor.close();
      });

      final tachiResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/catalogs/fetch',
        body: const <String, Object?>{
          'ecosystem': 'tachi',
          'repositoryUrl': 'https://repo.example.com/index.json',
        },
      );
      expect(tachiResponse.statusCode, equals(403));

      final ssrfResponse = await sendRequest(
        server,
        method: 'POST',
        path: '/rpc/v1/catalogs/fetch',
        body: const <String, Object?>{
          'ecosystem': 'aidoku',
          'repositoryUrl': 'http://127.0.0.1:8080/index.min.json',
        },
      );
      expect(ssrfResponse.statusCode, equals(403));
    });

    test(
      'fetches valid raster media and rejects SVG, HTML, and loopback URLs',
      () async {
        final pngBytes = Uint8List.fromList(const <int>[
          0x89,
          0x50,
          0x4E,
          0x47,
          0x0D,
          0x0A,
          0x1A,
          0x0A,
          0x00,
        ]);
        var requestIndex = 0;
        final responses = <http.Response>[
          http.Response.bytes(
            pngBytes,
            200,
            headers: const <String, String>{'content-type': 'text/plain'},
          ),
          http.Response.bytes(
            utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"></svg>'),
            200,
            headers: const <String, String>{'content-type': 'image/png'},
          ),
          http.Response.bytes(
            utf8.encode('<!DOCTYPE html><html><body>oops</body></html>'),
            200,
            headers: const <String, String>{'content-type': 'image/jpeg'},
          ),
        ];
        final (server, host, _, executor) = buildServer(
          directClient: MockClient((_) async => responses[requestIndex++]),
        );
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final okResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/page.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(okResponse.statusCode, equals(200));
        final fetched = RunnerFetchMediaResponse.fromJson(
          jsonDecode(await okResponse.readAsString()) as Map<String, Object?>,
        );
        expect(fetched.contentType, equals('image/png'));
        expect(base64Decode(fetched.base64Bytes), equals(pngBytes));

        final svgResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/evil.svg',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(svgResponse.statusCode, equals(415));

        final htmlResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'https://img.cdn.example.com/login.html',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(htmlResponse.statusCode, equals(415));

        final loopbackResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/media/fetch',
          body: const RunnerFetchMediaRequest(
            url: 'http://127.0.0.1:8080/secret.png',
            allowedHosts: <String>['*.cdn.example.com'],
            maxBytes: 4096,
            requireRasterImage: true,
          ).toJson(),
        );
        expect(loopbackResponse.statusCode, equals(403));

        expect(
          RunnerMediaFetcher.defaultMaxAllowedBytes,
          equals(64 * 1024 * 1024),
        );
      },
    );

    test(
      'M1: redacts secret-like extension settings from RPC error responses',
      () async {
        const extSecret = 'ext-auth-token-super-secret-987654';
        final (server, host, _, executor) = buildServer();
        addTearDown(() async {
          await host.close();
          executor.close();
        });

        final aixBytes = buildSampleAixZip(id: 'secret.manga');
        final digest = sha256.convert(aixBytes).toString();
        final stageResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/artifacts/stage',
          body: StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'secret.manga',
            expectedSha256: digest,
            base64Bytes: base64Encode(aixBytes),
          ).toJson(),
        );
        expect(stageResponse.statusCode, equals(200));
        final staged = StageArtifactResponse.fromJson(
          jsonDecode(await stageResponse.readAsString())
              as Map<String, Object?>,
        );

        // Trigger resolveSession -> _toSettingsSnapshot so the secret setting
        // is registered with InkarrUnisourceHost.redactor (shared by
        // RunnerRpcServer).
        await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          body: <String, Object?>{
            'stagedId': staged.stagedId,
            'settings': <String, Object?>{'authToken': extSecret},
          },
        );
        expect(
          host.redactor.redactString('leaked $extSecret'),
          equals('leaked ${SecretRedactor.replacement}'),
        );

        final leakingSession = _FakeUnisourceSession(
          identity: SourceIdentity(
            ecosystem: 'aidoku',
            packageId: 'secret.manga',
            sourceId: 'secret.manga',
            artifact: ArtifactBinding(
              sha256: digest,
              kind: 'aix',
              version: '1',
            ),
          ),
          browseError: const UpstreamError('Upstream echoed $extSecret'),
        );
        host.registerSession(staged.stagedId, leakingSession);

        final errorResponse = await sendRequest(
          server,
          method: 'POST',
          path: '/rpc/v1/sessions/browse',
          body: <String, Object?>{'stagedId': staged.stagedId, 'page': 1},
        );
        expect(errorResponse.statusCode, equals(502));
        final bodyText = await errorResponse.readAsString();
        expect(bodyText, isNot(contains(extSecret)));
        expect(bodyText, contains(SecretRedactor.replacement));
      },
    );
  });
}
