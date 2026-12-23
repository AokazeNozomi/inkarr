import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../config/inkarr_config.dart';
import '../storage/inkarr_database.dart';

/// Origin of an authenticated request identity.
enum AuthPrincipalKind { session, externalProxy, apiKey }

/// Authenticated caller identity attached to protected requests.
@immutable
final class AuthPrincipal {
  const AuthPrincipal({required this.username, required this.kind});

  final String username;
  final AuthPrincipalKind kind;
}

/// Login/setup result containing the authenticated principal and cookie header.
@immutable
final class AuthSessionResult {
  const AuthSessionResult({
    required this.principal,
    required this.setCookieHeader,
    required this.expiresAt,
  });

  final AuthPrincipal principal;
  final String setCookieHeader;
  final DateTime expiresAt;
}

/// Handles single-admin local authentication, fail-closed reverse-proxy SSO,
/// constant-time `X-Api-Key` verification, and login rate limiting.
final class AuthService {
  AuthService({
    required this.config,
    required this.database,
    PasswordHasher? passwordHasher,
    BoundedRateLimiter? rateLimiter,
    this.sessionDuration = const Duration(days: 7),
    this.directHostResolver,
    DateTime Function()? clock,
  }) : _passwordHasher = passwordHasher ?? Argon2FfiHasher(),
       _rateLimiter =
           rateLimiter ??
           BoundedRateLimiter(
             maxRequests: 10,
             window: const Duration(minutes: 1),
             normalizeIpKeys: true,
             clock: clock,
           ),
       _clock = clock ?? DateTime.now;

  static const String sessionCookieName = 'inkarr_session';
  static const int minimumPasswordLength = 10;
  static const Set<String> _forbiddenQueryKeyNames = <String>{
    'apikey',
    'api_key',
    'x-api-key',
  };
  static final Random _random = Random.secure();

  final InkarrConfig config;
  final InkarrDatabase database;
  final PasswordHasher _passwordHasher;
  final BoundedRateLimiter _rateLimiter;
  final Duration sessionDuration;
  final String? Function(shelf.Request request)? directHostResolver;
  final DateTime Function() _clock;

  /// Returns `true` when running in `local` mode and no admin account exists.
  bool get isSetupRequired =>
      config.authMode == AuthMode.local &&
      database.auth.getAdminAccount() == null;

  /// Returns authentication state without throwing on unauthenticated requests.
  Map<String, Object?> describeStatus(shelf.Request request) {
    AuthPrincipal? principal;
    try {
      principal = authenticate(request);
    } on UnauthorizedError {
      principal = null;
    }
    return <String, Object?>{
      'authMode': config.authMode.wireValue,
      'setupRequired': isSetupRequired,
      'authenticated': principal != null,
      if (principal != null) 'username': principal.username,
      if (principal != null) 'authKind': principal.kind.name,
    };
  }

  /// Creates the single local admin account and returns a fresh session.
  Future<AuthSessionResult> setupAdmin({
    required shelf.Request request,
    required String username,
    required String password,
  }) async {
    if (config.authMode != AuthMode.local) {
      throw const ForbiddenError(
        'Local admin setup is disabled in external authentication mode.',
      );
    }
    _rateLimiter.check(_resolveClientIp(request));
    final trimmedUsername = username.trim();
    if (trimmedUsername.isEmpty || trimmedUsername.length > 64) {
      throw const ValidationError(
        'Username must be between 1 and 64 characters.',
      );
    }
    if (password.length < minimumPasswordLength) {
      throw const ValidationError(
        'Password must be at least $minimumPasswordLength characters long.',
      );
    }
    if (database.auth.getAdminAccount() != null) {
      throw const ConflictError('Admin account has already been configured.');
    }

    final passwordHash = await _passwordHasher.hash(password);
    database.auth.createAdminAccount(
      username: trimmedUsername,
      passwordHash: passwordHash,
    );
    return _issueSession(request, trimmedUsername);
  }

  /// Verifies credentials against the single local admin account with rate
  /// limiting and dummy-timing protection.
  Future<AuthSessionResult> login({
    required shelf.Request request,
    required String username,
    required String password,
  }) async {
    if (config.authMode != AuthMode.local) {
      throw const ForbiddenError(
        'Local password login is disabled in external authentication mode.',
      );
    }
    _rateLimiter.check(_resolveClientIp(request));

    final account = database.auth.getAdminAccount();
    final trimmedUsername = username.trim();
    final usernameMatches =
        account != null &&
        constantTimeEqualsString(account.username, trimmedUsername);
    final passwordValid = await _passwordHasher.verifyWithDummyTiming(
      password: password,
      storedHash: usernameMatches ? account.passwordHash : null,
    );
    if (!usernameMatches || !passwordValid) {
      throw const UnauthorizedError('Invalid username or password.');
    }
    return _issueSession(request, account.username);
  }

  /// Deletes the active session token (if present) and returns an expired
  /// `Set-Cookie` header.
  String logout(shelf.Request request) {
    final token = _extractCookie(request, sessionCookieName);
    if (token != null && token.isNotEmpty) {
      database.auth.deleteSession(sha256Hex(token));
    }
    return _buildCookieHeader(
      value: '',
      maxAgeSeconds: 0,
      secure: _isSecureRequest(request),
    );
  }

  /// Authenticates [request] and throws [UnauthorizedError] when invalid.
  ///
  /// Enforces all security contracts:
  /// - Query-string API keys are explicitly rejected with `401`.
  /// - Presence of `X-Api-Key` or `Authorization: Bearer` NEVER falls back to
  ///   cookie or proxy authentication if invalid.
  /// - `AUTH_MODE=external` fails closed if `TRUSTED_PROXIES` is empty/invalid,
  ///   if the direct peer is untrusted, or if `Remote-User` is missing or
  ///   ambiguous.
  AuthPrincipal authenticate(shelf.Request request) {
    for (final key in request.requestedUri.queryParameters.keys) {
      if (_forbiddenQueryKeyNames.contains(key.trim().toLowerCase())) {
        throw const UnauthorizedError(
          'API keys must not be supplied in query parameters.',
        );
      }
    }

    final presentedApiKey = _extractMachineAuthToken(request);
    if (presentedApiKey != null) {
      final configuredApiKey = config.apiKey;
      if (configuredApiKey == null ||
          configuredApiKey.isEmpty ||
          !constantTimeEqualsString(configuredApiKey, presentedApiKey)) {
        throw const UnauthorizedError('Invalid API key.');
      }
      return const AuthPrincipal(
        username: 'api-key',
        kind: AuthPrincipalKind.apiKey,
      );
    }

    if (config.authMode == AuthMode.external) {
      return _authenticateExternalProxy(request);
    }

    final sessionToken = _extractCookie(request, sessionCookieName);
    if (sessionToken == null || sessionToken.isEmpty) {
      throw const UnauthorizedError('Authentication required.');
    }
    final session = database.auth.findActiveSession(
      sha256Hex(sessionToken),
      now: _clock(),
    );
    if (session == null) {
      throw const UnauthorizedError('Session is invalid or expired.');
    }
    return AuthPrincipal(
      username: session.username,
      kind: AuthPrincipalKind.session,
    );
  }

  AuthPrincipal _authenticateExternalProxy(shelf.Request request) {
    if (!config.hasValidTrustedProxyPolicy) {
      throw const UnauthorizedError(
        'External authentication requires a valid TRUSTED_PROXIES policy.',
      );
    }
    final directHost = _resolveDirectHost(request);
    if (!config.trustedProxyPolicy.isTrusted(directHost)) {
      throw const UnauthorizedError(
        'Request did not originate from a trusted reverse proxy.',
      );
    }
    final remoteUserValues = request.headersAll['remote-user'];
    if (remoteUserValues == null || remoteUserValues.length != 1) {
      throw const UnauthorizedError(
        'Missing or ambiguous Remote-User header from trusted reverse proxy.',
      );
    }
    final rawRemoteUser = remoteUserValues.single;
    if (rawRemoteUser.contains(',') ||
        _containsControlCharacters(rawRemoteUser)) {
      throw const UnauthorizedError(
        'Invalid Remote-User header from trusted reverse proxy.',
      );
    }
    final remoteUser = rawRemoteUser.trim();
    if (remoteUser.isEmpty) {
      throw const UnauthorizedError(
        'Missing Remote-User header from trusted reverse proxy.',
      );
    }
    return AuthPrincipal(
      username: remoteUser,
      kind: AuthPrincipalKind.externalProxy,
    );
  }

  AuthSessionResult _issueSession(shelf.Request request, String username) {
    final tokenBytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final token = tokenBytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    final expiresAt = _clock().toUtc().add(sessionDuration);
    database.auth.pruneExpiredSessions(now: _clock());
    database.auth.createSession(
      tokenHash: sha256Hex(token),
      username: username,
      expiresAt: expiresAt,
    );
    final cookieHeader = _buildCookieHeader(
      value: token,
      maxAgeSeconds: sessionDuration.inSeconds,
      secure: _isSecureRequest(request),
    );
    return AuthSessionResult(
      principal: AuthPrincipal(
        username: username,
        kind: AuthPrincipalKind.session,
      ),
      setCookieHeader: cookieHeader,
      expiresAt: expiresAt,
    );
  }

  String _resolveClientIp(shelf.Request request) {
    return extractClientIp(
      directHost: _resolveDirectHost(request),
      forwardedForHeaderLines:
          request.headersAll['x-forwarded-for'] ?? const <String>[],
      policy: config.trustedProxyPolicy,
    );
  }

  String? _resolveDirectHost(shelf.Request request) {
    final customResolver = directHostResolver;
    if (customResolver != null) {
      return customResolver(request);
    }
    final info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) {
      return info.remoteAddress.address;
    }
    return null;
  }

  bool _isSecureRequest(shelf.Request request) {
    if (request.requestedUri.scheme.toLowerCase() == 'https') {
      return true;
    }
    final directHost = _resolveDirectHost(request);
    if (config.trustedProxyPolicy.isTrusted(directHost)) {
      final protocolLines =
          request.headersAll['x-forwarded-proto'] ?? const <String>[];
      final hops = <String>[];
      for (final line in protocolLines) {
        for (final segment in line.split(',')) {
          final trimmed = segment.trim().toLowerCase();
          if (trimmed.isNotEmpty) {
            hops.add(trimmed);
          }
        }
      }
      if (hops.isNotEmpty) {
        return hops.last == 'https';
      }
    }
    return normalizeOrigin(config.publicBaseUrl ?? '')
            ?.startsWith('https://') ==
        true;
  }

  static String? _extractMachineAuthToken(shelf.Request request) {
    final apiKeyHeader = request.headers['x-api-key'];
    if (apiKeyHeader != null) {
      return apiKeyHeader.trim();
    }
    final authorization = request.headers['authorization'];
    if (authorization != null) {
      final trimmed = authorization.trim();
      if (trimmed.length >= 7 &&
          trimmed.substring(0, 7).toLowerCase() == 'bearer ') {
        return trimmed.substring(7).trim();
      }
      if (trimmed.isNotEmpty) {
        return '';
      }
    }
    return null;
  }

  static String? _extractCookie(shelf.Request request, String name) {
    final header = request.headers['cookie'];
    if (header == null || header.isEmpty) {
      return null;
    }
    for (final segment in header.split(';')) {
      final separatorIndex = segment.indexOf('=');
      if (separatorIndex <= 0) {
        continue;
      }
      final cookieName = segment.substring(0, separatorIndex).trim();
      if (cookieName == name) {
        return segment.substring(separatorIndex + 1).trim();
      }
    }
    return null;
  }

  static String _buildCookieHeader({
    required String value,
    required int maxAgeSeconds,
    required bool secure,
  }) {
    final parts = <String>[
      '$sessionCookieName=$value',
      'HttpOnly',
      'SameSite=Lax',
      'Path=/',
      'Max-Age=$maxAgeSeconds',
      if (secure) 'Secure',
    ];
    return parts.join('; ');
  }

  static bool _containsControlCharacters(String value) {
    for (var index = 0; index < value.length; index++) {
      final codeUnit = value.codeUnitAt(index);
      if (codeUnit < 0x20 || codeUnit == 0x7F) {
        return true;
      }
    }
    return false;
  }
}
