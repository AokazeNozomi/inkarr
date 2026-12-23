import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_runner/inkarr_runner.dart';
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'test_zip_builder.dart';

void main() {
  late Directory tempDirectory;

  setUp(() async {
    tempDirectory = await Directory.systemTemp.createTemp('inkarr_stage_');
  });

  tearDown(() async {
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  group('host policy and SSRF checks', () {
    test('normalizes exact hosts and subdomain wildcards', () {
      final normalized = normalizeAllowedHosts(const <String>[
        ' Manga.Example.COM. ',
        '*.CDN.example.com',
        'manga.example.com',
      ]);
      expect(
        normalized,
        equals(const <String>['manga.example.com', '*.cdn.example.com']),
      );
      expect(hostAllowed('manga.example.com', normalized), isTrue);
      expect(hostAllowed('img1.cdn.example.com', normalized), isTrue);
      expect(hostAllowed('cdn.example.com', normalized), isFalse);
      expect(hostAllowed('evilcdn.example.com', normalized), isFalse);
    });

    test(
      'rejects single-label, reserved domains, wildcards, and non-public IPs',
      () {
        expect(
          () => normalizeAllowedHosts(const <String>[]),
          throwsA(isA<ValidationError>()),
        );
        for (final bad in const <String>[
          '*',
          '*.',
          '*.93.184.216.34',
          'localhost',
          'sub.localhost',
          'nas.local',
          'service.internal',
          'router.home.arpa',
          'intranet',
          'komga',
          '*.local',
          '*.internal',
          '*.home.arpa',
          '127.0.0.1',
          '169.254.169.254',
          '10.0.0.1',
          '172.16.0.1',
          '192.168.1.1',
          '100.64.0.1',
          '0.0.0.0',
          '::1',
          'fc00::1',
          'fe80::1',
        ]) {
          expect(
            () => normalizeAllowedHosts(<String>[bad]),
            throwsA(isA<ValidationError>()),
            reason: 'Expected "$bad" to be rejected',
          );
          expect(
            () =>
                validatePublicHttpUrlWithDomainPolicy('http://$bad/repo.json'),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected URL for "$bad" to be blocked',
          );
        }
        expect(
          normalizeAllowedHosts(const <String>['93.184.216.34']),
          equals(const <String>['93.184.216.34']),
        );
      },
    );

    test(
      'DNS-checks JP_PROXY_URL hop and target before proxy connection',
      () async {
        expect(
          () => validateProxyUri('http://127.0.0.1:8888'),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => validateProxyUri('http://proxy.internal:8888'),
          throwsA(isA<ForbiddenError>()),
        );
        expect(
          () => validateProxyUri('http://gluetun:8888'),
          throwsA(isA<ForbiddenError>()),
        );

        var proxyCalled = false;
        final executorWithBadProxyDns = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('http://proxy.example.com:8888'),
          directClient: MockClient((_) async => http.Response('blocked', 403)),
          proxyClient: MockClient((_) async {
            proxyCalled = true;
            return http.Response('ok', 200);
          }),
          dnsLookup: (host) async {
            if (host == 'proxy.example.com') {
              return <InternetAddress>[InternetAddress('10.0.0.5')];
            }
            return <InternetAddress>[InternetAddress('93.184.216.34')];
          },
        );
        addTearDown(executorWithBadProxyDns.close);

        await expectLater(
          executorWithBadProxyDns.execute(
            url: 'https://img.example.com/page.png',
            allowedHosts: const <String>['img.example.com'],
            jpProxyPolicy: JpProxyPolicy.fallback403451,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        expect(proxyCalled, isFalse);

        final executorWithBadTargetDns = OutboundHttpExecutor(
          jpProxyUri: Uri.parse('http://proxy.example.com:8888'),
          proxyClient: MockClient((_) async {
            proxyCalled = true;
            return http.Response('ok', 200);
          }),
          dnsLookup: (host) async {
            if (host == 'proxy.example.com') {
              return <InternetAddress>[InternetAddress('93.184.216.34')];
            }
            return <InternetAddress>[InternetAddress('127.0.0.1')];
          },
        );
        addTearDown(executorWithBadTargetDns.close);

        await expectLater(
          executorWithBadTargetDns.execute(
            url: 'https://img.example.com/page.png',
            allowedHosts: const <String>['img.example.com'],
            jpProxyPolicy: JpProxyPolicy.always,
            maxBytes: 1024,
          ),
          throwsA(isA<ForbiddenError>()),
        );
        expect(proxyCalled, isFalse);
      },
    );
  });

  group('ArtifactStageStore', () {
    test(
      'stages, verifies SHA-256, reloads, lists, and deletes artifact',
      () async {
        final store = ArtifactStageStore(stageDirectory: tempDirectory);
        final bytes = buildSampleAixZip(id: 'demo.reader');
        final digest = sha256.convert(bytes).toString();

        final response = await store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'demo.reader',
            expectedSha256: digest.toUpperCase(),
            base64Bytes: base64Encode(bytes),
          ),
        );
        expect(response.sha256, equals(digest));
        expect(response.sizeBytes, equals(bytes.length));
        expect(
          await store.listStagedIds(),
          equals(<String>[response.stagedId]),
        );

        final loaded = await store.loadArtifact(response.stagedId);
        expect(loaded.ecosystem, equals('aidoku'));
        expect(loaded.artifactId, equals('demo.reader'));
        expect(loaded.sha256, equals(digest));
        expect(loaded.bytes, equals(bytes));

        await store.delete(response.stagedId);
        expect(await store.listStagedIds(), isEmpty);
        await expectLater(
          store.loadArtifact(response.stagedId),
          throwsA(isA<NotFoundError>()),
        );
      },
    );

    test('rejects SHA-256 mismatch without persisting', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip();

      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'demo.reader',
            expectedSha256: '0' * 64,
            base64Bytes: base64Encode(bytes),
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(await store.listStagedIds(), isEmpty);
    });

    test('enforces maxStagedArtifacts capacity (64 default) and idempotent restage', () async {
      expect(ArtifactStageStore.defaultMaxStagedArtifacts, equals(64));
      expect(
        ArtifactStageStore.defaultMaxArtifactBytes,
        equals(32 * 1024 * 1024),
      );

      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        maxStagedArtifacts: 1,
      );
      final first = buildSampleAixZip(id: 'ext.one');
      final second = buildSampleAixZip(id: 'ext.two');
      final firstDigest = sha256.convert(first).toString();

      await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'ext.one',
          expectedSha256: firstDigest,
          base64Bytes: base64Encode(first),
        ),
      );
      await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'ext.one',
          expectedSha256: firstDigest,
          base64Bytes: base64Encode(first),
        ),
      );
      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'aidoku',
            artifactId: 'ext.two',
            expectedSha256: sha256.convert(second).toString(),
            base64Bytes: base64Encode(second),
          ),
        ),
        throwsA(isA<ConflictError>()),
      );
    });

    test(
      'rejects ZIP traversal, symlinks, FIFOs, and Darwin non-regular unixMode',
      () async {
        final store = ArtifactStageStore(stageDirectory: tempDirectory);

        final traversal = buildSampleAixZip(
          extraEntries: <RawZipEntry>[
            RawZipEntry(
              name: 'Payload/../escape.wasm',
              data: Uint8List.fromList(utf8.encode('bad')),
            ),
          ],
        );
        await expectLater(
          store.stage(
            StageArtifactRequest(
              ecosystem: 'aidoku',
              artifactId: 'bad.traversal',
              expectedSha256: sha256.convert(traversal).toString(),
              base64Bytes: base64Encode(traversal),
            ),
          ),
          throwsA(isA<ForbiddenError>()),
        );

        for (final osId in const <int>[3, 19]) {
          final symlink = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/link',
                data: Uint8List.fromList(utf8.encode('/etc/passwd')),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0xA1FF << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'aidoku',
                artifactId: 'bad.symlink.$osId',
                expectedSha256: sha256.convert(symlink).toString(),
                base64Bytes: base64Encode(symlink),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected symlink with OS id $osId to be rejected',
          );

          final fifo = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/pipe',
                data: Uint8List(0),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0x1180 << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'aidoku',
                artifactId: 'bad.fifo.$osId',
                expectedSha256: sha256.convert(fifo).toString(),
                base64Bytes: base64Encode(fifo),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected FIFO with OS id $osId to be rejected',
          );

          final socketMode = buildSampleAixZip(
            extraEntries: <RawZipEntry>[
              RawZipEntry(
                name: 'Payload/sock',
                data: Uint8List(0),
                versionMadeBy: (osId << 8) | 20,
                externalFileAttributes: 0xC1FF << 16,
              ),
            ],
          );
          await expectLater(
            store.stage(
              StageArtifactRequest(
                ecosystem: 'paperback',
                artifactId: 'bad.socket.$osId',
                expectedSha256: sha256.convert(socketMode).toString(),
                base64Bytes: base64Encode(socketMode),
              ),
            ),
            throwsA(isA<ForbiddenError>()),
            reason: 'Expected socket mode with OS id $osId to be rejected',
          );
        }

        expect(await store.listStagedIds(), isEmpty);
      },
    );

    test('rejects traversal stagedId on load and delete', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      await expectLater(
        store.loadArtifact('../escape'),
        throwsA(isA<ValidationError>()),
      );
      await expectLater(
        store.delete('../escape'),
        throwsA(isA<ValidationError>()),
      );
    });

    test('fails closed when .meta.json sidecar is missing on load', () async {
      final store = ArtifactStageStore(stageDirectory: tempDirectory);
      final bytes = buildSampleAixZip(id: 'demo.missing-meta');
      final digest = sha256.convert(bytes).toString();
      final response = await store.stage(
        StageArtifactRequest(
          ecosystem: 'aidoku',
          artifactId: 'demo.missing-meta',
          expectedSha256: digest,
          base64Bytes: base64Encode(bytes),
        ),
      );

      final metadataFile = File(
        '${tempDirectory.path}${Platform.pathSeparator}${response.stagedId}.meta.json',
      );
      expect(await metadataFile.exists(), isTrue);
      await metadataFile.delete();

      await expectLater(
        store.loadArtifact(response.stagedId),
        throwsA(
          isA<ValidationError>().having(
            (error) => error.message,
            'message',
            'Staged artifact metadata for "${response.stagedId}" is missing.',
          ),
        ),
      );
    });
  });

  group('Tachi gating and JvmArtifactStaticScanner', () {
    test('fails closed when ALLOW_JVM_EXTENSIONS is false', () async {
      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: false,
      );
      final cleanJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/CleanSource.class',
          data: Uint8List.fromList(utf8.encode('java/lang/Object')),
        ),
      ]);
      await expectLater(
        store.stage(
          StageArtifactRequest(
            ecosystem: 'tachi',
            artifactId: 'com.example.clean',
            expectedSha256: sha256.convert(cleanJar).toString(),
            base64Bytes: base64Encode(cleanJar),
          ),
        ),
        throwsA(isA<ForbiddenError>()),
      );
      expect(await store.listStagedIds(), isEmpty);
    });

    test('blocks forbidden JVM/DEX APIs and permits benign bytecode', () async {
      final store = ArtifactStageStore(
        stageDirectory: tempDirectory,
        allowJvmExtensions: true,
      );

      for (final entryCase in const <(String, String)>[
        ('classes/Evil.class', 'java/lang/ProcessBuilder'),
        ('classes/Evil.class', 'java/lang/Runtime'),
        ('classes.dex', 'Runtime.exec("id")'),
        ('classes/Evil.class', 'java/nio/file/Files'),
        ('classes.dex', 'Ljava/net/Socket;'),
        ('classes/Evil.class', 'java/net/ServerSocket'),
        ('classes.dex', 'java/lang/reflect/Method'),
      ]) {
        final (entryName, payload) = entryCase;
        final jar = buildCustomZip(<RawZipEntry>[
          RawZipEntry(
            name: entryName,
            data: Uint8List.fromList(utf8.encode(payload)),
          ),
        ]);
        await expectLater(
          store.stage(
            StageArtifactRequest(
              ecosystem: 'tachi',
              artifactId: 'evil.ext',
              expectedSha256: sha256.convert(jar).toString(),
              base64Bytes: base64Encode(jar),
            ),
          ),
          throwsA(isA<ForbiddenError>()),
          reason: 'Expected "$payload" in "$entryName" to be rejected',
        );
      }

      final benignJar = buildCustomZip(<RawZipEntry>[
        RawZipEntry(
          name: 'com/example/SafeManga.class',
          data: Uint8List.fromList(
            utf8.encode('java/lang/Object execute executor execution'),
          ),
        ),
      ]);
      final response = await store.stage(
        StageArtifactRequest(
          ecosystem: 'tachi',
          artifactId: 'com.example.safe',
          expectedSha256: sha256.convert(benignJar).toString(),
          base64Bytes: base64Encode(benignJar),
        ),
      );
      expect(response.stagedId, contains('tachi_com.example.safe_'));
    });
  });
}
