import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkarr_core/inkarr_core.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:uniseerr_dlsite/uniseerr_dlsite.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';
import 'package:xml/xml.dart';

final Uint8List _jpegBytes = Uint8List.fromList(<int>[
  0xFF,
  0xD8,
  0xFF,
  0xE0,
  0x00,
  0x10,
  0x4A,
  0x46,
  0x49,
  0x46,
  0x00,
  0x01,
]);

final Uint8List _pngBytes = Uint8List.fromList(<int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
]);

Uint8List _patchZipCentralDirectoryEntry(
  Uint8List zipBytes, {
  required String entryName,
  required int versionMadeBy,
  required int externalFileAttributes,
}) {
  final patched = Uint8List.fromList(zipBytes);
  final data = ByteData.sublistView(patched);
  var offset = 0;
  while (offset + 46 <= patched.length) {
    if (data.getUint32(offset, Endian.little) == 0x02014B50) {
      final nameLength = data.getUint16(offset + 28, Endian.little);
      final extraLength = data.getUint16(offset + 30, Endian.little);
      final commentLength = data.getUint16(offset + 32, Endian.little);
      final nameStart = offset + 46;
      final nameEnd = nameStart + nameLength;
      if (nameEnd <= patched.length) {
        final name = utf8.decode(patched.sublist(nameStart, nameEnd));
        if (name == entryName) {
          data
            ..setUint16(offset + 4, versionMadeBy, Endian.little)
            ..setUint32(offset + 38, externalFileAttributes, Endian.little);
          return patched;
        }
      }
      offset = nameEnd + extraLength + commentLength;
      continue;
    }
    offset += 1;
  }
  throw StateError('Entry "$entryName" not found in ZIP central directory.');
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('inkarr_pack_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('ComicInfoBuilder & streaming CBZ injection', () {
    test('escapes XML special characters and sets Manga/AgeRating/Notes', () {
      final xml = ComicInfoBuilder.buildXml(
        const ComicInfoMetadata(
          title: 'Tom & Jerry <Vol. 1> "Special"',
          series: "Creator's Anthology",
          summary: 'A & B < C\x00clean',
          writers: <String>['Alice & Co'],
          pencillers: <String>['Bob <Artist>'],
          tags: <String>['comedy', 'slice of life'],
          languageIso: 'ja',
          pageCount: 24,
          web: 'https://anilist.co/manga/12345',
          isManga: true,
          isAdult: true,
          canonicalIds: <String, String>{
            'anilist': '12345',
            'dlsite': 'RJ01234567',
          },
        ),
      );
      final parsedDoc = XmlDocument.parse(xml);
      final root = parsedDoc.rootElement;
      expect(
        root.getElement('Title')!.innerText,
        'Tom & Jerry <Vol. 1> "Special"',
      );
      expect(root.getElement('Series')!.innerText, "Creator's Anthology");
      expect(root.getElement('Summary')!.innerText, 'A & B < Cclean');
      expect(root.getElement('Manga')!.innerText, 'Yes');
      expect(root.getElement('AgeRating')!.innerText, 'Adults Only 18+');
      expect(root.getElement('Notes')!.innerText, contains('AniList:12345'));
      expect(
        root.getElement('Notes')!.innerText,
        contains('DLsite:RJ01234567'),
      );
      expect(root.getElement('PageCount')!.innerText, '24');
    });

    test(
      'injectComicInfoIntoCbz replaces existing ComicInfo.xml atomically',
      () async {
        final cbzFile = File(path.join(tempDir.path, 'sample.cbz'));
        final archive = Archive()
          ..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes))
          ..addFile(ArchiveFile.bytes('0002.png', _pngBytes))
          ..addFile(
            ArchiveFile.string(
              'ComicInfo.xml',
              '<ComicInfo><Title>Old Title</Title></ComicInfo>',
            ),
          );
        await cbzFile.writeAsBytes(ZipEncoder().encodeBytes(archive));

        await injectComicInfoIntoCbz(
          cbzFile,
          const ComicInfoMetadata(
            title: 'New Title',
            series: 'New Series',
            pageCount: 2,
            isManga: true,
            isAdult: false,
            canonicalIds: <String, String>{'anilist': '999'},
          ),
        );

        final decoded = ZipDecoder().decodeBytes(await cbzFile.readAsBytes());
        final names = decoded.files.map((file) => file.name).toList();
        expect(
          names.where((name) => name.toLowerCase() == 'comicinfo.xml'),
          hasLength(1),
        );
        expect(names, containsAll(<String>['0001.jpg', '0002.png']));

        final summary = await inspectCbzFile(cbzFile);
        expect(summary.imagePageCount, 2);
        expect(summary.comicInfo?.title, 'New Title');
        expect(summary.comicInfo?.canonicalIds['anilist'], '999');
      },
    );

    test('injectComicInfoIntoCbz rejects traversal, symlinks, non-regular entries, and file count quota', () async {
      // Traversal entry
      final traversalFile = File(path.join(tempDir.path, 'traversal.cbz'));
      final traversalArchive = Archive()
        ..addFile(ArchiveFile.bytes('../evil.jpg', _jpegBytes));
      await traversalFile.writeAsBytes(
        ZipEncoder().encodeBytes(traversalArchive),
      );
      await expectLater(
        injectComicInfoIntoCbz(
          traversalFile,
          const ComicInfoMetadata(title: 'Bad'),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // Symlink entry
      final symlinkFile = File(path.join(tempDir.path, 'symlink.cbz'));
      final rawZip = Uint8List.fromList(
        ZipEncoder().encodeBytes(
          Archive()..addFile(ArchiveFile.bytes('link.jpg', _jpegBytes)),
        ),
      );
      await symlinkFile.writeAsBytes(
        _patchZipCentralDirectoryEntry(
          rawZip,
          entryName: 'link.jpg',
          versionMadeBy: (3 << 8) | 20,
          externalFileAttributes: 0xA1FF << 16,
        ),
      );
      await expectLater(
        injectComicInfoIntoCbz(
          symlinkFile,
          const ComicInfoMetadata(title: 'Bad'),
        ),
        throwsA(isA<ForbiddenError>()),
      );

      // FIFO non-regular entry
      final fifoFile = File(path.join(tempDir.path, 'fifo.cbz'));
      await fifoFile.writeAsBytes(
        _patchZipCentralDirectoryEntry(
          rawZip,
          entryName: 'link.jpg',
          versionMadeBy: (19 << 8) | 20,
          externalFileAttributes: 0x11B6 << 16,
        ),
      );
      await expectLater(
        injectComicInfoIntoCbz(fifoFile, const ComicInfoMetadata(title: 'Bad')),
        throwsA(isA<ForbiddenError>()),
      );

      // File count quota
      final quotaFile = File(path.join(tempDir.path, 'quota.cbz'));
      final manyArchive = Archive()
        ..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes))
        ..addFile(ArchiveFile.bytes('0002.jpg', _jpegBytes))
        ..addFile(ArchiveFile.bytes('0003.jpg', _jpegBytes));
      await quotaFile.writeAsBytes(ZipEncoder().encodeBytes(manyArchive));
      await expectLater(
        injectComicInfoIntoCbz(
          quotaFile,
          const ComicInfoMetadata(title: 'Too many'),
          maxFiles: 2,
        ),
        throwsA(isA<ValidationError>()),
      );
    });
  });

  group('CbzPackager & MetadataHydrator', () {
    test('validates raster magic bytes, packages deterministically, scans library, and hydrates via AniList & explicit target extension', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);

      final mangaDir = Directory(
        path.join(tempDir.path, 'data', 'media', 'manga'),
      );
      final doujinshiDir = Directory(
        path.join(tempDir.path, 'data', 'doujinshi'),
      );
      final sourceDir = Directory(path.join(tempDir.path, 'source'));
      await sourceDir.create(recursive: true);

      // Natural sort: page2 before page10.
      await File(path.join(sourceDir.path, 'page10.png'))
          .writeAsBytes(_pngBytes);
      await File(path.join(sourceDir.path, 'page2.jpg'))
          .writeAsBytes(_jpegBytes);

      final komgaCalls = <String>[];
      final komgaNotifier = KomgaNotifier(
        baseUrl: 'http://komga.internal:25600',
        apiKey: 'komga-secret-key',
        libraryId: 'lib-1',
        debounceDuration: const Duration(milliseconds: 20),
        httpClient: MockClient((http.Request request) async {
          komgaCalls.add('${request.method} ${request.url.path}');
          expect(request.headers['x-api-key'], 'komga-secret-key');
          return http.Response('', 202);
        }),
      );
      addTearDown(komgaNotifier.dispose);

      final packager = CbzPackager(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
        database: db,
        komgaNotifier: komgaNotifier,
      );

      final packed = await packager.packageDirectory(
        CbzPackageRequest(
          providerId: 'dlsite',
          externalId: 'RJ01234567',
          title: 'My Doujin [RJ01234567]',
          authors: const <String>['Circle A'],
          isAdult: true,
          isOneshot: true,
          sourceDirectory: sourceDir,
        ),
      );
      expect(packed.pageCount, 2);
      expect(await packed.cbzFile.exists(), isTrue);
      expect(packed.cbzFile.path, startsWith(doujinshiDir.path));

      final decodedCbz = ZipDecoder().decodeBytes(
        await packed.cbzFile.readAsBytes(),
      );
      final entryNames = decodedCbz.files.map((file) => file.name).toList();
      expect(entryNames, <String>['0001.jpg', '0002.png', 'ComicInfo.xml']);

      // Rejects disguised HTML or SVG masquerading as raster images.
      final badDir = Directory(path.join(tempDir.path, 'bad_source'));
      await badDir.create(recursive: true);
      await File(path.join(badDir.path, '0001.jpg'))
          .writeAsString('<html>evil</html>');
      await expectLater(
        packager.packageDirectory(
          CbzPackageRequest(
            providerId: 'dlsite',
            externalId: 'RJ99999999',
            title: 'Bad',
            isAdult: false,
            isOneshot: true,
            sourceDirectory: badDir,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      final svgDir = Directory(path.join(tempDir.path, 'svg_source'));
      await svgDir.create(recursive: true);
      await File(path.join(svgDir.path, 'page.svg'))
          .writeAsString('<svg></svg>');
      await expectLater(
        packager.packageDirectory(
          CbzPackageRequest(
            providerId: 'dlsite',
            externalId: 'RJ88888888',
            title: 'Svg',
            isAdult: false,
            isOneshot: true,
            sourceDirectory: svgDir,
          ),
        ),
        throwsA(isA<ValidationError>()),
      );

      // Fresh DB scanLibrary indexes existing CBZ filenames (-ID and [RJxxxxxx]).
      final scanDb = InkarrDatabase.inMemory();
      addTearDown(scanDb.close);
      final scanner = CbzPackager(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
        database: scanDb,
        komgaNotifier: komgaNotifier,
      );
      final scanned = await scanner.scanLibrary();
      expect(scanned, 1);
      expect(scanDb.works.findByExternalId('RJ01234567'), isNotNull);

      // Hydrate via AniList GraphQL.
      final aniListClient = AniListClient(
        httpClient: MockClient((http.Request request) async {
          expect(request.url.host, 'graphql.anilist.co');
          return http.Response(
            jsonEncode(<String, Object?>{
              'data': <String, Object?>{
                'Media': <String, Object?>{
                  'id': 4242,
                  'isAdult': false,
                  'siteUrl': 'https://anilist.co/manga/4242',
                  'countryOfOrigin': 'JP',
                  'description': 'Line 1<br>Line 2',
                  'genres': const <String>['Action'],
                  'startDate': const <String, Object?>{'year': 2024},
                  'title': const <String, Object?>{
                    'english': 'Hydrated Title',
                    'romaji': 'Hydrated Romaji',
                  },
                  'tags': const <Map<String, Object?>>[
                    <String, Object?>{'name': 'Comedy'},
                  ],
                  'staff': const <String, Object?>{
                    'edges': <Map<String, Object?>>[
                      <String, Object?>{
                        'role': 'Story & Art',
                        'node': <String, Object?>{
                          'name': <String, Object?>{'full': 'Mangaka Sensei'},
                        },
                      },
                    ],
                  },
                },
              },
            }),
            200,
          );
        }),
      );
      addTearDown(aniListClient.close);

      final extDir = Directory(path.join(tempDir.path, 'config', 'extensions'));
      await extDir.create(recursive: true);
      final extArtifact = File(path.join(extDir.path, 'target-ext.aix'));
      await extArtifact.writeAsBytes(<int>[1, 2, 3, 4]);
      final extSha = sha256.convert(<int>[1, 2, 3, 4]).toString();

      db.extensions.upsertDiscoveredExtension(
        id: 'target-ext',
        repoId: 'repo-1',
        ecosystem: ExtensionEcosystem.aidoku,
        name: 'Target Source',
        version: '1.0.0',
        downloadUrl: 'https://repo.example.com/target.aix',
        sha256: extSha,
        languages: const <String>['en'],
        contentRating: 'safe',
      );
      db.extensions.setInstalledArtifact(
        id: 'target-ext',
        artifactPath: extArtifact.path,
      );
      db.extensions.approveExtension('target-ext', extSha);

      final runnerClient = RunnerRpcClient(
        baseUrl: 'http://runner.internal:8093',
        token: 'runner-secret',
        httpClient: MockClient((http.Request request) async {
          if (request.url.path == '/rpc/v1/artifacts/stage') {
            return http.Response(
              jsonEncode(<String, Object?>{
                'stagedId': 'st-1',
                'sha256': extSha,
                'sizeBytes': 4,
              }),
              200,
            );
          }
          if (request.url.path == '/rpc/v1/sessions/item') {
            return http.Response(
              jsonEncode(const <String, Object?>{
                'detail': <String, Object?>{
                  'providerId': 'target-ext',
                  'externalId': 'ext-99',
                  'canonicalUrl': 'https://source.example.com/ext-99',
                  'title': 'Target Hydrated Title',
                  'creators': <String>['Target Author'],
                  'tags': <String>['verified'],
                  'contentRating': 'nsfw',
                  'description': 'From user extension',
                  'metrics': <String, Object?>{},
                },
                'chapters': <Object?>[],
              }),
              200,
            );
          }
          return http.Response('not found', 404);
        }),
      );
      addTearDown(runnerClient.close);

      final extensionService = ExtensionService(
        database: db,
        extensionsDirectory: extDir,
        runnerClient: runnerClient,
        publicHttpClient: MockClient((_) async => http.Response('{}', 200)),
      );
      addTearDown(extensionService.close);

      final hydrator = MetadataHydrator(
        database: db,
        cbzPackager: packager,
        aniListClient: aniListClient,
        extensionService: extensionService,
        runnerClient: runnerClient,
        komgaNotifier: komgaNotifier,
      );

      final aniResult = await hydrator.hydrateFromAniList(
        externalId: 'RJ01234567',
        anilistId: 4242,
      );
      expect(aniResult.workRecord.title, 'Hydrated Title');
      expect(aniResult.workRecord.canonicalIds['anilist'], '4242');
      final afterAni = await inspectCbzFile(packed.cbzFile);
      expect(afterAni.comicInfo?.title, 'Hydrated Title');
      expect(afterAni.comicInfo?.summary, 'Line 1\nLine 2');
      expect(afterAni.comicInfo?.canonicalIds['anilist'], '4242');

      final targetResult = await hydrator.hydrateFromTargetSource(
        externalId: 'RJ01234567',
        targetProviderId: 'target-ext',
        targetExternalId: 'ext-99',
      );
      expect(targetResult.workRecord.hydratedSource, 'target-ext');
      expect(targetResult.workRecord.hydratedExternalId, 'ext-99');
      expect(targetResult.workRecord.canonicalIds['target-ext'], 'ext-99');
      final afterTarget = await inspectCbzFile(packed.cbzFile);
      expect(afterTarget.comicInfo?.title, 'Target Hydrated Title');
      expect(afterTarget.comicInfo?.tags, contains('verified'));

      expect(await komgaNotifier.flushNow(), isTrue);
      expect(komgaCalls, contains('POST /api/v1/libraries/lib-1/scan'));
    });

    test('re-packaging a non-oneshot chapter recounts disk CBZs without double counting', () async {
      final db = InkarrDatabase.inMemory();
      addTearDown(db.close);
      final mangaDir = Directory(
        path.join(tempDir.path, 'series_data', 'media', 'manga'),
      );
      final doujinshiDir = Directory(
        path.join(tempDir.path, 'series_data', 'doujinshi'),
      );
      final ch1Dir = Directory(path.join(tempDir.path, 'ch1'));
      final ch2Dir = Directory(path.join(tempDir.path, 'ch2'));
      await ch1Dir.create(recursive: true);
      await ch2Dir.create(recursive: true);
      await File(path.join(ch1Dir.path, '0001.jpg')).writeAsBytes(_jpegBytes);
      await File(path.join(ch1Dir.path, '0002.png')).writeAsBytes(_pngBytes);
      await File(path.join(ch2Dir.path, '0001.jpg')).writeAsBytes(_jpegBytes);

      final packager = CbzPackager(
        mangaDirectory: mangaDir,
        doujinshiDirectory: doujinshiDir,
        database: db,
        komgaNotifier: KomgaNotifier(baseUrl: null, apiKey: null),
      );

      final first = await packager.packageDirectory(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(first.workRecord.chapterCount, 1);
      expect(first.workRecord.pageCount, 2);

      // Re-package Chapter 1: counts stay 1 chapter, 2 pages.
      final redownload = await packager.packageDirectory(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(redownload.workRecord.chapterCount, 1);
      expect(redownload.workRecord.pageCount, 2);

      // Add Chapter 2: counts become 2 chapters, 3 pages.
      final second = await packager.packageDirectory(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 2',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch2Dir,
        ),
      );
      expect(second.workRecord.chapterCount, 2);
      expect(second.workRecord.pageCount, 3);

      // Replace Chapter 1 with 1 page: recounts to 2 chapters, 2 pages.
      await File(path.join(ch1Dir.path, '0002.png')).delete();
      final replaced = await packager.packageDirectory(
        CbzPackageRequest(
          providerId: 'reader-ext',
          externalId: 'series-recount',
          title: 'Recount Series',
          series: 'Recount Series',
          chapterLabel: 'Chapter 1',
          isAdult: false,
          isOneshot: false,
          sourceDirectory: ch1Dir,
        ),
      );
      expect(replaced.workRecord.chapterCount, 2);
      expect(replaced.workRecord.pageCount, 2);
    });
  });

  group(
    'JobWorker cumulative archive quotas & RemotePathMapper symlink rejection',
    () {
      test('enforces cumulative multi-archive file count quotas and extracts into numbered subdirs', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);
        final dataDir = Directory(path.join(tempDir.path, 'data'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final archive1 = File(path.join(tempDir.path, 'vol1.zip'));
        final archive2 = File(path.join(tempDir.path, 'vol2.zip'));
        await archive1.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()
              ..addFile(ArchiveFile.bytes('01.jpg', _jpegBytes))
              ..addFile(ArchiveFile.bytes('02.jpg', _jpegBytes)),
          ),
        );
        await archive2.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()
              ..addFile(ArchiveFile.bytes('01.png', _pngBytes))
              ..addFile(ArchiveFile.bytes('02.png', _pngBytes)),
          ),
        );

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final packager = CbzPackager(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
          database: db,
          komgaNotifier: komga,
        );
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final worker = JobWorker(
          database: db,
          dataDirectory: dataDir,
          extensionService: ExtensionService(
            database: db,
            extensionsDirectory: Directory(path.join(tempDir.path, 'ext')),
            runnerClient: runnerClient,
          ),
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(path.join(tempDir.path, 'cookies')),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: packager,
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
          archiveQuotas: const ArchiveQuotas(maxFiles: 3),
        );

        final extractRoot = Directory(path.join(tempDir.path, 'extract'));
        await extractRoot.create(recursive: true);
        await expectLater(
          worker.extractArchivesWithQuotas(
            <File>[archive1, archive2],
            extractRoot,
            deleteSourceArchives: false,
          ),
          throwsA(isA<Object>()),
        );
        expect(
          await Directory(path.join(extractRoot.path, '000_vol1')).exists(),
          isTrue,
        );
      });

      test(
        'rejects symlink segments before RemotePathMapper resolution',
        () async {
          final db = InkarrDatabase.inMemory();
          addTearDown(db.close);
          final dataDir = Directory(path.join(tempDir.path, 'data'));
          final downloadsDir = Directory(path.join(dataDir.path, 'downloads'));
          await downloadsDir.create(recursive: true);
          final targetDir = Directory(path.join(downloadsDir.path, 'real'));
          await targetDir.create(recursive: true);
          final linkPath = path.join(downloadsDir.path, 'sym');
          try {
            await Link(linkPath).create(targetDir.path);
          } on FileSystemException {
            // Skip symlink assertion if Windows environment lacks symlink privilege.
            return;
          }

          final komga = KomgaNotifier(baseUrl: null, apiKey: null);
          final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
          final worker = JobWorker(
            database: db,
            dataDirectory: dataDir,
            extensionService: ExtensionService(
              database: db,
              extensionsDirectory: Directory(path.join(tempDir.path, 'ext')),
              runnerClient: runnerClient,
            ),
            runnerClient: runnerClient,
            dlsiteUserService: DlsiteUserService(
              cookiesDirectory: Directory(path.join(tempDir.path, 'cookies')),
              dlsiteClient: DLsiteClient(
                httpClient: MockClient((_) async => http.Response('{}', 200)),
              ),
              secretRedactor: SecretRedactor(),
            ),
            cbzPackager: CbzPackager(
              mangaDirectory: Directory(
                path.join(dataDir.path, 'media', 'manga'),
              ),
              doujinshiDirectory: Directory(
                path.join(dataDir.path, 'doujinshi'),
              ),
              database: db,
              komgaNotifier: komga,
            ),
            komgaNotifier: komga,
            webhookDispatcher: WebhookDispatcher(
              webhookUrl: null,
              webhookSecret: null,
              instanceId: 'inkarr',
            ),
            remotePathMapper: RemotePathMapper(
              mappings: const <RemotePathMapping>[
                RemotePathMapping(
                  host: 'sabnzbd',
                  remotePrefix: '/downloads',
                  localPrefix: 'downloads',
                ),
              ],
              allowedLocalRoot: dataDir,
            ),
          );

          expect(
            () => worker.mapRemoteStoragePath('sabnzbd', '/downloads/sym/work'),
            throwsA(isA<Object>()),
          );
        },
      );

      test('recovers interrupted jobs, reschedules in place, and packages inline base64 + fetchMedia pages', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);

        final retryable = db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{'remoteRequestId': 'r1'},
          maxAttempts: 3,
        );
        db.jobs.claimNextDue();
        final exhausted = db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{'remoteRequestId': 'r2'},
          maxAttempts: 1,
        );
        db.jobs.claimNextDue();
        final recovered = db.jobs.recoverInterruptedJobs();
        expect(recovered, 2);
        final jobsAfterRecover = db.jobs.listRecent();
        expect(
          jobsAfterRecover.firstWhere((job) => job.id == retryable.id).status,
          'pending',
        );
        expect(
          jobsAfterRecover.firstWhere((job) => job.id == exhausted.id).status,
          'failed',
        );

        db.jobs.rescheduleWithPayload(
          retryable.id,
          payload: const <String, Object?>{
            'remoteRequestId': 'r1',
            'pollCount': 4,
          },
          nextRunAt: DateTime.now().toUtc().add(const Duration(minutes: 5)),
        );
        final rescheduled = db.jobs.listRecent().firstWhere(
          (job) => job.id == retryable.id,
        );
        expect(rescheduled.attempts, 0);
        expect(rescheduled.payload['pollCount'], 4);

        final dataDir = Directory(path.join(tempDir.path, 'data_ext'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final extDir = Directory(path.join(tempDir.path, 'ext_dir'));
        await extDir.create(recursive: true);
        final artifactFile = File(path.join(extDir.path, 'reader.aix'));
        await artifactFile.writeAsBytes(<int>[4, 5, 6]);
        final extSha = sha256.convert(<int>[4, 5, 6]).toString();

        final extDb = InkarrDatabase.inMemory();
        addTearDown(extDb.close);
        extDb.extensions.upsertDiscoveredExtension(
          id: 'reader-ext',
          repoId: 'repo-1',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Reader Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/reader.aix',
          sha256: extSha,
          languages: const <String>['en'],
          contentRating: 'safe',
        );
        extDb.extensions.setInstalledArtifact(
          id: 'reader-ext',
          artifactPath: artifactFile.path,
        );
        extDb.extensions.approveExtension('reader-ext', extSha);

        Map<String, Object?>? capturedPagesPayload;
        final runnerClient = RunnerRpcClient(
          baseUrl: 'http://runner.internal:8093',
          token: 'runner-secret',
          httpClient: MockClient((http.Request request) async {
            switch (request.url.path) {
              case '/rpc/v1/artifacts/stage':
                return http.Response(
                  jsonEncode(<String, Object?>{
                    'stagedId': 'st-pages',
                    'sha256': extSha,
                    'sizeBytes': 3,
                  }),
                  200,
                );
              case '/rpc/v1/sessions/item':
                return http.Response(
                  jsonEncode(const <String, Object?>{
                    'detail': <String, Object?>{
                      'providerId': 'reader-ext',
                      'externalId': 'series-1',
                      'title': 'Two Page Series',
                      'creators': <String>['Artist One'],
                      'tags': <String>['drama'],
                      'contentRating': 'safe',
                      'metrics': <String, Object?>{},
                    },
                    'context': <String, Object?>{'itemToken': 'tok-item'},
                    'chapters': <Map<String, Object?>>[
                      <String, Object?>{
                        'chapterId': 'ch-1',
                        'sourceOrder': 1,
                        'title': 'Chapter 1',
                        'chapterNumber': 1,
                        'url': 'https://source.example.com/series-1/ch-1',
                        'context': <String, Object?>{'chapterToken': 'tok-ch'},
                      },
                    ],
                  }),
                  200,
                );
              case '/rpc/v1/sessions/pages':
                capturedPagesPayload =
                    jsonDecode(request.body) as Map<String, Object?>;
                return http.Response(
                  jsonEncode(<String, Object?>{
                    'pages': <Map<String, Object?>>[
                      <String, Object?>{
                        'index': 0,
                        'base64Data': base64Encode(_jpegBytes),
                      },
                      <String, Object?>{
                        'index': 1,
                        'imageUrl': 'https://cdn.example.com/page2.png',
                      },
                    ],
                  }),
                  200,
                );
              case '/rpc/v1/media/fetch':
                return http.Response(
                  jsonEncode(<String, Object?>{
                    'contentType': 'image/png',
                    'sizeBytes': _pngBytes.length,
                    'base64Bytes': base64Encode(_pngBytes),
                  }),
                  200,
                );
              default:
                return http.Response('unexpected', 404);
            }
          }),
        );
        addTearDown(runnerClient.close);

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final packager = CbzPackager(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
          database: extDb,
          komgaNotifier: komga,
        );
        final worker = JobWorker(
          database: extDb,
          dataDirectory: dataDir,
          extensionService: ExtensionService(
            database: extDb,
            extensionsDirectory: extDir,
            runnerClient: runnerClient,
          ),
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(path.join(tempDir.path, 'cookies_ext')),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: packager,
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
        );

        final now = DateTime.now().toUtc().toIso8601String();
        extDb.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_pages',
            providerId: 'reader-ext',
            externalId: 'series-1',
            title: 'Two Page Series',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        extDb.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_pages',
            'request': <String, Object?>{
              'providerId': 'reader-ext',
              'externalId': 'series-1',
              'title': 'Two Page Series',
              'requestedBy': 'tester',
            },
          },
        );

        expect(await worker.processNextAvailable(), isTrue);
        expect(capturedPagesPayload?['chapterTitle'], 'Chapter 1');
        expect(
          capturedPagesPayload?['chapterUrl'],
          'https://source.example.com/series-1/ch-1',
        );
        expect(capturedPagesPayload?['itemContext'], <String, Object?>{
          'itemToken': 'tok-item',
        });
        expect(capturedPagesPayload?['chapterContext'], <String, Object?>{
          'chapterToken': 'tok-ch',
        });
        final completed = extDb.requests.findById('req_pages')!;
        expect(completed.status, 'completed');
        final work = extDb.works.findByKey('reader-ext', 'series-1')!;
        expect(work.pageCount, 2);
        final cbzFiles = await packager.resolveWorkCbzFiles(work);
        expect(cbzFiles, hasLength(1));
        final inspected = await inspectCbzFile(cbzFiles.single);
        expect(inspected.imagePageCount, 2);
        expect(inspected.comicInfo?.title, 'Two Page Series');
      });

      test('rejects downloaded CBZ containing spoofed HTML/SVG image and routes valid series CBZ to mangaDir', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);
        final dataDir = Directory(path.join(tempDir.path, 'cbz_dl_data'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final downloadsDir = Directory(path.join(dataDir.path, 'downloads'));
        await downloadsDir.create(recursive: true);

        final spoofedCbz = File(path.join(downloadsDir.path, 'spoofed.cbz'));
        await spoofedCbz.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(
              ArchiveFile.string(
                '0001.jpg',
                '<html><script>alert(1)</script></html>',
              ),
            ),
          ),
        );
        final validCbz = File(path.join(downloadsDir.path, 'valid_series.cbz'));
        await validCbz.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes)),
          ),
        );

        final sabClient = SabnzbdClient(
          baseUrl: 'http://sabnzbd.local:8080',
          apiKey: 'sab-key',
          httpClient: MockClient((http.Request request) async {
            return http.Response(
              jsonEncode(<String, Object?>{
                'history': <String, Object?>{
                  'slots': <Map<String, Object?>>[
                    <String, Object?>{
                      'nzo_id': 'nzo-spoof',
                      'name': 'Spoofed Release',
                      'category': 'manga',
                      'status': 'Completed',
                      'storage': 'downloads/spoofed.cbz',
                    },
                    <String, Object?>{
                      'nzo_id': 'nzo-valid',
                      'name': 'Valid Series Release',
                      'category': 'manga',
                      'status': 'Completed',
                      'storage': 'downloads/valid_series.cbz',
                    },
                  ],
                },
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }),
        );
        addTearDown(sabClient.close);

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final worker = JobWorker(
          database: db,
          dataDirectory: dataDir,
          extensionService: ExtensionService(
            database: db,
            extensionsDirectory: Directory(path.join(tempDir.path, 'ext_cbz')),
            runnerClient: runnerClient,
          ),
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(path.join(tempDir.path, 'cookies_cbz')),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: CbzPackager(
            mangaDirectory: mangaDir,
            doujinshiDirectory: doujinshiDir,
            database: db,
            komgaNotifier: komga,
          ),
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
          sabnzbdClient: sabClient,
        );

        final now = DateTime.now().toUtc().toIso8601String();
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_spoof',
            providerId: 'local',
            externalId: 'SPOOF-1',
            title: 'Spoofed Release',
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final spoofJob = db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_spoof',
            'downloadId': 'nzo-spoof',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'SPOOF-1',
              'title': 'Spoofed Release',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_spoof')!.status, 'failed');
        expect(
          db.jobs
              .listRecent()
              .firstWhere((job) => job.id == spoofJob.id)
              .status,
          'failed',
        );
        expect(await doujinshiDir.exists(), isFalse);
        expect(await mangaDir.exists(), isFalse);

        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_valid_series',
            providerId: 'local',
            externalId: 'SERIES-1',
            title: 'Valid Series',
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_valid_series',
            'downloadId': 'nzo-valid',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'SERIES-1',
              'title': 'Valid Series',
              'requestedBy': 'tester',
              'options': <String, Object?>{'isOneshot': false},
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_valid_series')!.status, 'completed');
        final work = db.works.findByKey('local', 'SERIES-1')!;
        expect(work.relativePath, startsWith('manga/'));
        expect(await doujinshiDir.exists(), isFalse);
      });

      test('does not overwrite cancelled jobs in repository or after mid-execution cancel', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);

        final queuedJob = db.jobs.enqueue(
          jobType: 'import_directory',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_cancel_repo',
          },
        );
        db.jobs.cancelForRequest('req_cancel_repo');
        db.jobs.markCompleted(queuedJob.id);
        expect(
          db.jobs
              .listRecent()
              .firstWhere((job) => job.id == queuedJob.id)
              .status,
          'cancelled',
        );
        db.jobs.markFailed(queuedJob.id, 'boom');
        expect(
          db.jobs
              .listRecent()
              .firstWhere((job) => job.id == queuedJob.id)
              .status,
          'cancelled',
        );
        db.jobs.reschedule(
          id: queuedJob.id,
          nextRunAt: DateTime.now().toUtc().add(const Duration(minutes: 1)),
          error: 'retry-should-not-resurrect',
        );
        expect(
          db.jobs
              .listRecent()
              .firstWhere((job) => job.id == queuedJob.id)
              .status,
          'cancelled',
        );
        db.jobs.rescheduleWithPayload(
          queuedJob.id,
          payload: const <String, Object?>{
            'remoteRequestId': 'req_cancel_repo',
            'resurrected': true,
          },
          nextRunAt: DateTime.now().toUtc().add(const Duration(minutes: 1)),
        );
        final stillCancelled = db.jobs.listRecent().firstWhere(
          (job) => job.id == queuedJob.id,
        );
        expect(stillCancelled.status, 'cancelled');
        expect(stillCancelled.payload['resurrected'], isNull);

        final dataDir = Directory(path.join(tempDir.path, 'cancel_data'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final extDir = Directory(path.join(tempDir.path, 'cancel_ext'));
        await extDir.create(recursive: true);
        final artifact = File(path.join(extDir.path, 'cancel.aix'));
        await artifact.writeAsBytes(<int>[7, 8, 9]);
        final sha = sha256.convert(<int>[7, 8, 9]).toString();

        db.extensions.upsertDiscoveredExtension(
          id: 'cancel-ext',
          repoId: 'repo-1',
          ecosystem: ExtensionEcosystem.aidoku,
          name: 'Cancel Ext',
          version: '1.0.0',
          downloadUrl: 'https://repo.example.com/cancel.aix',
          sha256: sha,
          languages: const <String>['en'],
          contentRating: 'safe',
        );
        db.extensions.setInstalledArtifact(
          id: 'cancel-ext',
          artifactPath: artifact.path,
        );
        db.extensions.approveExtension('cancel-ext', sha);

        final runnerClient = RunnerRpcClient(
          baseUrl: 'http://runner.internal:8093',
          token: 'runner-secret',
          httpClient: MockClient((http.Request request) async {
            if (request.url.path == '/rpc/v1/artifacts/stage') {
              return http.Response(
                jsonEncode(<String, Object?>{
                  'stagedId': 'st-cancel',
                  'sha256': sha,
                  'sizeBytes': 3,
                }),
                200,
              );
            }
            if (request.url.path == '/rpc/v1/sessions/item') {
              db.requests.updateProgress(
                remoteRequestId: 'req_mid_cancel',
                status: 'cancelled',
                progressPercent: 10,
                stage: 'cancelled',
              );
              return http.Response(
                jsonEncode(const <String, Object?>{
                  'detail': <String, Object?>{
                    'providerId': 'cancel-ext',
                    'externalId': 'm-cancel',
                    'title': 'Cancelled Work',
                    'creators': <String>[],
                    'tags': <String>[],
                    'contentRating': 'safe',
                    'metrics': <String, Object?>{},
                  },
                  'chapters': <Object?>[],
                }),
                200,
              );
            }
            return http.Response('unexpected', 404);
          }),
        );
        addTearDown(runnerClient.close);

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final worker = JobWorker(
          database: db,
          dataDirectory: dataDir,
          extensionService: ExtensionService(
            database: db,
            extensionsDirectory: extDir,
            runnerClient: runnerClient,
          ),
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(
              path.join(tempDir.path, 'cookies_cancel'),
            ),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: CbzPackager(
            mangaDirectory: mangaDir,
            doujinshiDirectory: doujinshiDir,
            database: db,
            komgaNotifier: komga,
          ),
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
        );

        final now = DateTime.now().toUtc().toIso8601String();
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_mid_cancel',
            providerId: 'cancel-ext',
            externalId: 'm-cancel',
            title: 'Cancelled Work',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        final midCancelJob = db.jobs.enqueue(
          jobType: 'fulfill_request',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_mid_cancel',
            'request': <String, Object?>{
              'providerId': 'cancel-ext',
              'externalId': 'm-cancel',
              'title': 'Cancelled Work',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_mid_cancel')!.status, 'cancelled');
        expect(
          db.jobs
              .listRecent()
              .firstWhere((job) => job.id == midCancelJob.id)
              .status,
          isNot('completed'),
        );
      });

      test('triggers non-fatal AniList auto-hydration by default and honors explicit false opt-out', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);

        final dataDir = Directory(path.join(tempDir.path, 'auto_hydrate_data'));
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final srcOk = Directory(path.join(dataDir.path, 'src_ok'));
        final srcFail = Directory(path.join(dataDir.path, 'src_fail'));
        final srcOptOut = Directory(path.join(dataDir.path, 'src_opt_out'));
        await srcOk.create(recursive: true);
        await srcFail.create(recursive: true);
        await srcOptOut.create(recursive: true);
        await File(path.join(srcOk.path, '0001.jpg')).writeAsBytes(_jpegBytes);
        await File(path.join(srcFail.path, '0001.jpg'))
            .writeAsBytes(_jpegBytes);
        await File(path.join(srcOptOut.path, '0001.jpg'))
            .writeAsBytes(_jpegBytes);

        var failAniList = false;
        var aniListCalls = 0;
        final aniListClient = AniListClient(
          httpClient: MockClient((http.Request request) async {
            aniListCalls += 1;
            if (failAniList) {
              return http.Response('upstream error', 500);
            }
            return http.Response(
              jsonEncode(<String, Object?>{
                'data': <String, Object?>{
                  'Page': <String, Object?>{
                    'media': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 555,
                        'isAdult': false,
                        'siteUrl': 'https://anilist.co/manga/555',
                        'countryOfOrigin': 'JP',
                        'title': const <String, Object?>{
                          'english': 'Auto Hydrated Title',
                        },
                        'genres': const <String>['Sci-Fi'],
                      },
                    ],
                  },
                },
              }),
              200,
            );
          }),
        );
        addTearDown(aniListClient.close);

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final extensionService = ExtensionService(
          database: db,
          extensionsDirectory: Directory(path.join(tempDir.path, 'ext_auto')),
          runnerClient: runnerClient,
        );
        addTearDown(extensionService.close);
        final packager = CbzPackager(
          mangaDirectory: mangaDir,
          doujinshiDirectory: doujinshiDir,
          database: db,
          komgaNotifier: komga,
        );
        final hydrator = MetadataHydrator(
          database: db,
          cbzPackager: packager,
          aniListClient: aniListClient,
          extensionService: extensionService,
          runnerClient: runnerClient,
          komgaNotifier: komga,
        );
        final worker = JobWorker(
          database: db,
          dataDirectory: dataDir,
          extensionService: extensionService,
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(path.join(tempDir.path, 'cookies_ah')),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: packager,
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
          metadataHydrator: hydrator,
          anilistEnabled: true,
        );

        final now = DateTime.now().toUtc().toIso8601String();
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_auto_ok',
            providerId: 'local',
            externalId: 'AUTO-1',
            title: 'Raw Title',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_auto_ok',
            'sourcePath': 'src_ok',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'AUTO-1',
              'title': 'Raw Title',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_auto_ok')!.status, 'completed');
        final hydratedWork = db.works.findByKey('local', 'AUTO-1')!;
        expect(hydratedWork.title, 'Auto Hydrated Title');
        expect(hydratedWork.canonicalIds['anilist'], '555');

        failAniList = true;
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_auto_fail',
            providerId: 'local',
            externalId: 'AUTO-2',
            title: 'Survives Failure',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_auto_fail',
            'sourcePath': 'src_fail',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'AUTO-2',
              'title': 'Survives Failure',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        final failedHydrateReq = db.requests.findById('req_auto_fail')!;
        expect(failedHydrateReq.status, 'completed');
        expect(
          failedHydrateReq.message,
          contains('AniList auto-hydration skipped'),
        );

        final callsBeforeOptOut = aniListCalls;
        db.settings.setMany(const <String, String>{
          'autoHydrateAniList': 'false',
        });
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_auto_opt_out',
            providerId: 'local',
            externalId: 'AUTO-3',
            title: 'Opted Out Title',
            requestedBy: 'tester',
            status: 'queued',
            progressPercent: 0,
            stage: 'queued',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'import_directory',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_auto_opt_out',
            'sourcePath': 'src_opt_out',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'AUTO-3',
              'title': 'Opted Out Title',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_auto_opt_out')!.status, 'completed');
        expect(aniListCalls, callsBeforeOptOut);
        expect(db.works.findByKey('local', 'AUTO-3')!.title, 'Opted Out Title');
      });

      test('extracts volume archives even when cover.jpg sits in the same download directory', () async {
        final db = InkarrDatabase.inMemory();
        addTearDown(db.close);
        final dataDir = Directory(
          path.join(tempDir.path, 'cover_and_vols_data'),
        );
        final mangaDir = Directory(path.join(dataDir.path, 'media', 'manga'));
        final doujinshiDir = Directory(path.join(dataDir.path, 'doujinshi'));
        final releaseDir = Directory(
          path.join(dataDir.path, 'downloads', 'MultiVolumeRelease'),
        );
        await releaseDir.create(recursive: true);

        await File(path.join(releaseDir.path, 'cover.jpg'))
            .writeAsBytes(_jpegBytes);
        await File(path.join(releaseDir.path, 'Vol01.cbz')).writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()
              ..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes))
              ..addFile(ArchiveFile.bytes('0002.png', _pngBytes)),
          ),
        );
        await File(path.join(releaseDir.path, 'Vol02.cbz')).writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(ArchiveFile.bytes('0001.jpg', _jpegBytes)),
          ),
        );

        final sabClient = SabnzbdClient(
          baseUrl: 'http://sabnzbd.local:8080',
          apiKey: 'sab-key',
          httpClient: MockClient((http.Request request) async {
            return http.Response(
              jsonEncode(<String, Object?>{
                'history': <String, Object?>{
                  'slots': <Map<String, Object?>>[
                    <String, Object?>{
                      'nzo_id': 'nzo-multivol',
                      'name': 'Multi Volume Release',
                      'category': 'manga',
                      'status': 'Completed',
                      'storage': 'downloads/MultiVolumeRelease',
                    },
                  ],
                },
              }),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }),
        );
        addTearDown(sabClient.close);

        final komga = KomgaNotifier(baseUrl: null, apiKey: null);
        final runnerClient = RunnerRpcClient(baseUrl: null, token: null);
        final worker = JobWorker(
          database: db,
          dataDirectory: dataDir,
          extensionService: ExtensionService(
            database: db,
            extensionsDirectory: Directory(path.join(tempDir.path, 'ext_mv')),
            runnerClient: runnerClient,
          ),
          runnerClient: runnerClient,
          dlsiteUserService: DlsiteUserService(
            cookiesDirectory: Directory(path.join(tempDir.path, 'cookies_mv')),
            dlsiteClient: DLsiteClient(
              httpClient: MockClient((_) async => http.Response('{}', 200)),
            ),
            secretRedactor: SecretRedactor(),
          ),
          cbzPackager: CbzPackager(
            mangaDirectory: mangaDir,
            doujinshiDirectory: doujinshiDir,
            database: db,
            komgaNotifier: komga,
          ),
          komgaNotifier: komga,
          webhookDispatcher: WebhookDispatcher(
            webhookUrl: null,
            webhookSecret: null,
            instanceId: 'inkarr',
          ),
          sabnzbdClient: sabClient,
        );

        final now = DateTime.now().toUtc().toIso8601String();
        db.requests.insert(
          FulfillmentRequestRecord(
            remoteRequestId: 'req_multivol',
            providerId: 'local',
            externalId: 'MULTIVOL-1',
            title: 'Multi Volume Release',
            requestedBy: 'tester',
            status: 'downloading',
            progressPercent: 50,
            stage: 'downloading',
            isAdult: false,
            createdAt: now,
            updatedAt: now,
          ),
        );
        db.jobs.enqueue(
          jobType: 'poll_download',
          payload: const <String, Object?>{
            'remoteRequestId': 'req_multivol',
            'downloadId': 'nzo-multivol',
            'request': <String, Object?>{
              'providerId': 'local',
              'externalId': 'MULTIVOL-1',
              'title': 'Multi Volume Release',
              'requestedBy': 'tester',
            },
          },
        );
        expect(await worker.processNextAvailable(), isTrue);
        expect(db.requests.findById('req_multivol')!.status, 'completed');
        final work = db.works.findByKey('local', 'MULTIVOL-1')!;
        expect(work.pageCount, 3);
      });
    },
  );
}
