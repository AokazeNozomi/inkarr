import 'dart:convert';
import 'dart:io';

import 'package:inkarr_core/inkarr_core.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

final class _FakePasswordHasher implements PasswordHasher {
  @override
  Future<String> hash(String password) async =>
      'fake:${sha256Hex('salt:$password')}';

  @override
  Future<bool> verify(String password, String encodedHash) async =>
      constantTimeEqualsString(
        encodedHash,
        'fake:${sha256Hex('salt:$password')}',
      );

  @override
  Future<bool> verifyWithDummyTiming({
    required String password,
    required String? storedHash,
  }) async {
    if (storedHash == null || storedHash.isEmpty) {
      return false;
    }
    return verify(password, storedHash);
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('inkarr_auth_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  InkarrConfig buildConfig({
    AuthMode authMode = AuthMode.local,
    String? trustedProxies,
    String? publicBaseUrl,
    String? apiKey = 'test-master-api-key-123456',
  }) {
    return InkarrConfig(
      configDir: '${tempDir.path}/config',
      dataDir: '${tempDir.path}/data',
      mangaDir: '${tempDir.path}/data/media/manga',
      doujinshiDir: '${tempDir.path}/data/doujinshi',
      authMode: authMode,
      trustedProxies: trustedProxies,
      publicBaseUrl: publicBaseUrl,
      apiKey: apiKey,
      runnerToken: 'secret-runner-token-xyz',
      komgaApiKey: 'secret-komga-key',
      komgaUsername: 'komga-admin',
      komgaPassword: 'secret-komga-password',
      prowlarrApiKey: 'secret-prowlarr-key',
      sabnzbdApiKey: 'secret-sabnzbd-key',
      qbittorrentPassword: 'secret-qb-password',
      webhookSecret: 'secret-webhook-hmac',
    );
  }

  shelf.Request jsonRequest(
    String method,
    String pathAndQuery, {
    Map<String, Object?>? body,
    Map<String, String> headers = const <String, String>{},
  }) {
    return shelf.Request(
      method,
      Uri.parse('http://localhost:8092$pathAndQuery'),
      headers: <String, String>{
        'origin': 'http://localhost:8092',
        'content-type': 'application/json',
        ...headers,
      },
      body: body == null ? null : jsonEncode(body),
    );
  }

  group('InkarrConfig redaction', () {
    test('toRedactedSummary never exposes configured secrets', () {
      final config = buildConfig();
      final summary = jsonEncode(config.toRedactedSummary());
      expect(summary, isNot(contains('test-master-api-key-123456')));
      expect(summary, isNot(contains('secret-runner-token-xyz')));
      expect(summary, isNot(contains('secret-komga-key')));
      expect(summary, isNot(contains('secret-komga-password')));
      expect(summary, isNot(contains('secret-prowlarr-key')));
      expect(summary, isNot(contains('secret-sabnzbd-key')));
      expect(summary, isNot(contains('secret-qb-password')));
      expect(summary, isNot(contains('secret-webhook-hmac')));
      expect(config.toRedactedSummary()['apiKeyConfigured'], isTrue);
      expect(config.toRedactedSummary()['komgaApiKeyConfigured'], isTrue);
      expect(config.toRedactedSummary()['komgaPasswordConfigured'], isTrue);
      expect(config.toRedactedSummary()['anilistEnabled'], isTrue);
      expect(config.port, 8092);

      final envDisabled = InkarrConfig.fromEnvironment(const <String, String>{
        'ANILIST_ENABLED': 'false',
      });
      expect(envDisabled.anilistEnabled, isFalse);
      expect(envDisabled.toRedactedSummary()['anilistEnabled'], isFalse);
      expect(
        () => InkarrConfig.fromEnvironment(const <String, String>{
          'ANILIST_ENABLED': 'maybe',
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('registerSecrets registers all credentials with SecretRedactor', () {
      final redactor = SecretRedactor();
      buildConfig().registerSecrets(redactor);
      final redacted = redactor.redactString(
        'k1=test-master-api-key-123456 k2=secret-komga-key '
        'k3=secret-komga-password k4=secret-runner-token-xyz',
      );
      expect(redacted, isNot(contains('test-master-api-key-123456')));
      expect(redacted, isNot(contains('secret-komga-key')));
      expect(redacted, isNot(contains('secret-komga-password')));
      expect(redacted, isNot(contains('secret-runner-token-xyz')));
    });
  });

  group('Local auth lifecycle', () {
    test('setup, login, protected access, and logout', () async {
      final app = InkarrApp.create(
        config: buildConfig(),
        database: InkarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
      );
      addTearDown(app.close);

      final initialStatus = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/auth/status'),
        ),
      );
      expect(initialStatus.statusCode, 200);
      final statusJson = jsonDecode(
        await initialStatus.readAsString(),
      ) as Map<String, Object?>;
      expect(statusJson['setupRequired'], isTrue);
      expect(statusJson['authenticated'], isFalse);

      final setupResponse = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/setup',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'correct horse battery staple',
          },
        ),
      );
      expect(setupResponse.statusCode, 201);
      final setCookie = setupResponse.headers['set-cookie']!;
      expect(setCookie, contains('inkarr_session='));
      expect(setCookie, contains('HttpOnly'));
      expect(setCookie, contains('SameSite=Lax'));
      final cookiePair = setCookie.split(';').first;

      final duplicateSetup = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/setup',
          body: const <String, Object?>{
            'username': 'other',
            'password': 'another long password',
          },
        ),
      );
      expect(duplicateSetup.statusCode, 409);

      final protectedOk = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(protectedOk.statusCode, 200);

      final logoutResponse = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/logout',
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(logoutResponse.statusCode, 200);

      final afterLogout = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: <String, String>{'cookie': cookiePair},
        ),
      );
      expect(afterLogout.statusCode, 401);

      final badLogin = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'wrong-password-12345',
          },
        ),
      );
      expect(badLogin.statusCode, 401);

      final goodLogin = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'correct horse battery staple',
          },
        ),
      );
      expect(goodLogin.statusCode, 200);
    });

    test('rate limits repeated login attempts with 429', () async {
      final app = InkarrApp.create(
        config: buildConfig(),
        database: InkarrDatabase.inMemory(),
        passwordHasher: _FakePasswordHasher(),
        rateLimiter: BoundedRateLimiter(
          maxRequests: 2,
          window: const Duration(minutes: 1),
          normalizeIpKeys: true,
        ),
        directHostResolver: (_) => '198.51.100.10',
      );
      addTearDown(app.close);

      for (var i = 0; i < 2; i++) {
        final response = await app.handler(
          jsonRequest(
            'POST',
            '/api/v1/auth/login',
            body: const <String, Object?>{
              'username': 'admin',
              'password': 'wrong-password',
            },
          ),
        );
        expect(response.statusCode, 401);
      }

      final limited = await app.handler(
        jsonRequest(
          'POST',
          '/api/v1/auth/login',
          body: const <String, Object?>{
            'username': 'admin',
            'password': 'wrong-password',
          },
        ),
      );
      expect(limited.statusCode, 429);
    });
  });

  group('External proxy auth fail-closed invariants', () {
    test(
      'rejects invalid or empty TRUSTED_PROXIES and untrusted peers',
      () async {
        for (final badPolicy in <String?>[null, '10.0.0.0/8, not-a-cidr']) {
          final app = InkarrApp.create(
            config: buildConfig(
              authMode: AuthMode.external,
              trustedProxies: badPolicy,
            ),
            database: InkarrDatabase.inMemory(),
            directHostResolver: (_) => '10.0.0.5',
          );
          addTearDown(app.close);

          final response = await app.handler(
            shelf.Request(
              'GET',
              Uri.parse('http://localhost:8092/api/v1/system/status'),
              headers: const <String, String>{'remote-user': 'alice'},
            ),
          );
          expect(response.statusCode, 401);
        }

        final untrusted = InkarrApp.create(
          config: buildConfig(
            authMode: AuthMode.external,
            trustedProxies: '10.0.0.0/24',
          ),
          database: InkarrDatabase.inMemory(),
          directHostResolver: (_) => '192.168.1.50',
        );
        addTearDown(untrusted.close);

        final rejected = await untrusted.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8092/api/v1/system/status'),
            headers: const <String, String>{'remote-user': 'alice'},
          ),
        );
        expect(rejected.statusCode, 401);
      },
    );

    test('enforces strict single-valued Remote-User header', () async {
      final app = InkarrApp.create(
        config: buildConfig(
          authMode: AuthMode.external,
          trustedProxies: '10.0.0.0/24',
        ),
        database: InkarrDatabase.inMemory(),
        directHostResolver: (_) => '10.0.0.12',
      );
      addTearDown(app.close);

      final ok = await app.handler(
        shelf.Request(
          'GET',
          Uri.parse('http://localhost:8092/api/v1/system/status'),
          headers: const <String, String>{'remote-user': 'alice'},
        ),
      );
      expect(ok.statusCode, 200);

      for (final badHeaders in <Map<String, Object>>[
        const <String, Object>{},
        const <String, Object>{'x-forwarded-user': 'alice'},
        const <String, Object>{'remote-user': 'alice, bob'},
        const <String, Object>{'remote-user': '   '},
        const <String, Object>{
          'remote-user': <String>['alice', 'bob'],
        },
        const <String, Object>{'remote-user': 'alice\x00bob'},
      ]) {
        final rejected = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8092/api/v1/system/status'),
            headers: badHeaders,
          ),
        );
        expect(rejected.statusCode, 401, reason: 'headers=$badHeaders');
      }
    });
  });

  group('API key, PUBLIC_BASE_URL cookies, CSRF, and Content-Type', () {
    test(
      'rejects query-string key and invalid X-Api-Key without cookie fallback',
      () async {
        final app = InkarrApp.create(
          config: buildConfig(publicBaseUrl: 'https://inkarr.example.com'),
          database: InkarrDatabase.inMemory(),
          passwordHasher: _FakePasswordHasher(),
        );
        addTearDown(app.close);

        final setup = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8092/api/v1/auth/setup'),
            headers: const <String, String>{
              'origin': 'https://inkarr.example.com',
              'content-type': 'application/json',
            },
            body: jsonEncode(const <String, Object?>{
              'username': 'admin',
              'password': 'very strong password 123',
            }),
          ),
        );
        expect(setup.statusCode, 201);
        expect(setup.headers['set-cookie'], contains('Secure'));
        final cookiePair = setup.headers['set-cookie']!.split(';').first;

        final queryKey = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse(
              'http://localhost:8092/api/v1/system/status?api_key=test-master-api-key-123456',
            ),
          ),
        );
        expect(queryKey.statusCode, 401);

        final invalidHeaderWithCookie = await app.handler(
          shelf.Request(
            'GET',
            Uri.parse('http://localhost:8092/api/v1/system/status'),
            headers: <String, String>{
              'x-api-key': 'wrong-key',
              'cookie': cookiePair,
            },
          ),
        );
        expect(invalidHeaderWithCookie.statusCode, 401);

        final crossSite = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8092/api/v1/auth/login'),
            headers: const <String, String>{
              'origin': 'https://evil.example',
              'content-type': 'application/json',
            },
            body: '{}',
          ),
        );
        expect(crossSite.statusCode, 403);

        final nonJson = await app.handler(
          shelf.Request(
            'POST',
            Uri.parse('http://localhost:8092/api/v1/requests'),
            headers: const <String, String>{
              'x-api-key': 'test-master-api-key-123456',
              'content-type': 'text/plain',
            },
            body: '{}',
          ),
        );
        expect(nonJson.statusCode, 415);
      },
    );
  });
}
