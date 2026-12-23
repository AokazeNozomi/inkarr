import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

/// Authentication mode governing browser access to Inkarr.
enum AuthMode {
  local('local'),
  external('external');

  const AuthMode(this.wireValue);

  final String wireValue;

  /// Parses an `AUTH_MODE` value, throwing [FormatException] for unknown modes.
  static AuthMode parse(String raw) {
    final normalized = raw.trim().toLowerCase();
    for (final mode in AuthMode.values) {
      if (mode.wireValue == normalized) {
        return mode;
      }
    }
    throw FormatException(
      'Invalid AUTH_MODE "$raw". Expected "local" or "external".',
    );
  }
}

/// Immutable runtime configuration loaded from environment variables.
@immutable
final class InkarrConfig {
  InkarrConfig({
    this.port = 8092,
    this.bindHost = '0.0.0.0',
    this.configDir = '/config',
    this.dataDir = '/data',
    this.mangaDir = '/data/media/manga',
    this.doujinshiDir = '/data/doujinshi',
    this.authMode = AuthMode.local,
    this.publicBaseUrl,
    this.trustedProxies,
    this.apiKey,
    this.runnerUrl,
    this.runnerToken,
    this.komgaUrl,
    this.komgaApiKey,
    this.komgaUsername,
    this.komgaPassword,
    this.komgaLibraryId,
    this.prowlarrUrl,
    this.prowlarrApiKey,
    this.sabnzbdUrl,
    this.sabnzbdApiKey,
    this.qbittorrentUrl,
    this.qbittorrentUsername,
    this.qbittorrentPassword,
    this.remotePathMappingsJson,
    this.webhookUrl,
    this.webhookSecret,
    this.webhookInstanceId = 'inkarr',
    this.staticDir,
    this.anilistEnabled = true,
  }) : trustedProxyPolicy = TrustedProxyPolicy.parse(trustedProxies),
       remotePathMappings = List<RemotePathMapping>.unmodifiable(
         _parseRemotePathMappings(remotePathMappingsJson),
       ) {
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'Must be between 1 and 65535.');
    }
    if (bindHost.trim().isEmpty) {
      throw ArgumentError.value(bindHost, 'bindHost', 'Must not be empty.');
    }
    if (configDir.trim().isEmpty) {
      throw ArgumentError.value(configDir, 'configDir', 'Must not be empty.');
    }
    if (dataDir.trim().isEmpty) {
      throw ArgumentError.value(dataDir, 'dataDir', 'Must not be empty.');
    }
    if (mangaDir.trim().isEmpty) {
      throw ArgumentError.value(mangaDir, 'mangaDir', 'Must not be empty.');
    }
    if (doujinshiDir.trim().isEmpty) {
      throw ArgumentError.value(
        doujinshiDir,
        'doujinshiDir',
        'Must not be empty.',
      );
    }
  }

  /// Loads configuration from [environment] (defaults to `Platform.environment`).
  factory InkarrConfig.fromEnvironment([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final rawPort = _nonEmpty(env['PORT']);
    final port = rawPort == null ? 8092 : int.tryParse(rawPort);
    if (port == null) {
      throw FormatException('Invalid PORT value "$rawPort".');
    }
    final rawAuthMode = _nonEmpty(env['AUTH_MODE']);
    return InkarrConfig(
      port: port,
      bindHost: _nonEmpty(env['BIND_HOST']) ?? '0.0.0.0',
      configDir: _nonEmpty(env['CONFIG_DIR']) ?? '/config',
      dataDir: _nonEmpty(env['DATA_DIR']) ?? '/data',
      mangaDir: _nonEmpty(env['MANGA_DIR']) ?? '/data/media/manga',
      doujinshiDir: _nonEmpty(env['DOUJINSHI_DIR']) ?? '/data/doujinshi',
      authMode: rawAuthMode == null
          ? AuthMode.local
          : AuthMode.parse(rawAuthMode),
      publicBaseUrl: _nonEmpty(env['PUBLIC_BASE_URL']),
      trustedProxies: _nonEmpty(env['TRUSTED_PROXIES']),
      apiKey: _nonEmpty(env['API_KEY']),
      runnerUrl: _nonEmpty(env['RUNNER_URL']),
      runnerToken: _nonEmpty(env['RUNNER_TOKEN']),
      komgaUrl: _nonEmpty(env['KOMGA_URL']),
      komgaApiKey: _nonEmpty(env['KOMGA_API_KEY']),
      komgaUsername: _nonEmpty(env['KOMGA_USERNAME']),
      komgaPassword: _nonEmpty(env['KOMGA_PASSWORD']),
      komgaLibraryId: _nonEmpty(env['KOMGA_LIBRARY_ID']),
      prowlarrUrl: _nonEmpty(env['PROWLARR_URL']),
      prowlarrApiKey: _nonEmpty(env['PROWLARR_API_KEY']),
      sabnzbdUrl: _nonEmpty(env['SABNZBD_URL']),
      sabnzbdApiKey: _nonEmpty(env['SABNZBD_API_KEY']),
      qbittorrentUrl: _nonEmpty(env['QBITTORRENT_URL']),
      qbittorrentUsername: _nonEmpty(env['QBITTORRENT_USERNAME']),
      qbittorrentPassword: _nonEmpty(env['QBITTORRENT_PASSWORD']),
      remotePathMappingsJson: _nonEmpty(env['REMOTE_PATH_MAPPINGS_JSON']),
      webhookUrl: _nonEmpty(env['WEBHOOK_URL']),
      webhookSecret: _nonEmpty(env['WEBHOOK_SECRET']),
      webhookInstanceId: _nonEmpty(env['WEBHOOK_INSTANCE_ID']) ?? 'inkarr',
      staticDir: _nonEmpty(env['STATIC_DIR']),
      anilistEnabled: _parseBool(env['ANILIST_ENABLED'], defaultValue: true),
    );
  }

  final int port;
  final String bindHost;
  final String configDir;
  final String dataDir;
  final String mangaDir;
  final String doujinshiDir;
  final AuthMode authMode;
  final String? publicBaseUrl;
  final String? trustedProxies;
  final TrustedProxyPolicy trustedProxyPolicy;
  final String? apiKey;
  final String? runnerUrl;
  final String? runnerToken;
  final String? komgaUrl;
  final String? komgaApiKey;
  final String? komgaUsername;
  final String? komgaPassword;
  final String? komgaLibraryId;
  final String? prowlarrUrl;
  final String? prowlarrApiKey;
  final String? sabnzbdUrl;
  final String? sabnzbdApiKey;
  final String? qbittorrentUrl;
  final String? qbittorrentUsername;
  final String? qbittorrentPassword;
  final String? remotePathMappingsJson;
  final List<RemotePathMapping> remotePathMappings;
  final String? webhookUrl;
  final String? webhookSecret;
  final String webhookInstanceId;
  final String? staticDir;
  final bool anilistEnabled;

  String get databasePath => path.join(configDir, 'Inkarr.db');
  String get extensionsDirectory => path.join(configDir, 'extensions');
  String get coversDirectory => path.join(configDir, 'covers');
  String get dlsiteCookiesDirectory => path.join(configDir, 'dlsite_cookies');
  String get stagingDirectory => path.join(mangaDir, '.staging');

  bool get hasValidTrustedProxyPolicy =>
      trustedProxyPolicy.isConfigured &&
      trustedProxyPolicy.invalidEntries.isEmpty &&
      trustedProxyPolicy.networks.isNotEmpty;

  /// Registers every configured credential value with [redactor].
  void registerSecrets(SecretRedactor redactor) {
    redactor
      ..register(apiKey)
      ..register(runnerToken)
      ..register(komgaApiKey)
      ..register(komgaPassword)
      ..register(prowlarrApiKey)
      ..register(sabnzbdApiKey)
      ..register(qbittorrentPassword)
      ..register(webhookSecret);
  }

  /// Returns a safe summary containing only non-secret URLs/paths and boolean
  /// flags indicating which credentials and integrations are configured.
  Map<String, Object?> toRedactedSummary() => <String, Object?>{
    'port': port,
    'bindHost': bindHost,
    'configDir': configDir,
    'dataDir': dataDir,
    'mangaDir': mangaDir,
    'doujinshiDir': doujinshiDir,
    'authMode': authMode.wireValue,
    'publicBaseUrl': publicBaseUrl,
    'trustedProxiesConfigured': trustedProxyPolicy.isConfigured,
    'trustedProxiesValid': hasValidTrustedProxyPolicy,
    'apiKeyConfigured': _isSet(apiKey),
    'runnerUrl': runnerUrl,
    'runnerTokenConfigured': _isSet(runnerToken),
    'komgaUrl': komgaUrl,
    'komgaApiKeyConfigured': _isSet(komgaApiKey),
    'komgaUsernameConfigured': _isSet(komgaUsername),
    'komgaPasswordConfigured': _isSet(komgaPassword),
    'komgaLibraryId': komgaLibraryId,
    'prowlarrUrl': prowlarrUrl,
    'prowlarrApiKeyConfigured': _isSet(prowlarrApiKey),
    'sabnzbdUrl': sabnzbdUrl,
    'sabnzbdApiKeyConfigured': _isSet(sabnzbdApiKey),
    'qbittorrentUrl': qbittorrentUrl,
    'qbittorrentUsernameConfigured': _isSet(qbittorrentUsername),
    'qbittorrentPasswordConfigured': _isSet(qbittorrentPassword),
    'remotePathMappingsCount': remotePathMappings.length,
    'webhookUrl': webhookUrl,
    'webhookSecretConfigured': _isSet(webhookSecret),
    'webhookInstanceId': webhookInstanceId,
    'staticDirConfigured': _isSet(staticDir),
    'anilistEnabled': anilistEnabled,
  };

  static bool _parseBool(String? raw, {required bool defaultValue}) {
    final trimmed = _nonEmpty(raw);
    if (trimmed == null) {
      return defaultValue;
    }
    switch (trimmed.toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
        return true;
      case 'false':
      case '0':
      case 'no':
        return false;
      default:
        throw FormatException(
          'Invalid ANILIST_ENABLED value "$trimmed". Expected a boolean.',
        );
    }
  }

  static String? _nonEmpty(String? raw) {
    if (raw == null) {
      return null;
    }
    final trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static bool _isSet(String? value) => value != null && value.isNotEmpty;

  static List<RemotePathMapping> _parseRemotePathMappings(String? rawJson) {
    if (rawJson == null || rawJson.trim().isEmpty) {
      return const <RemotePathMapping>[];
    }
    final decoded = jsonDecode(rawJson);
    if (decoded is! List) {
      throw const FormatException(
        'REMOTE_PATH_MAPPINGS_JSON must be a JSON array.',
      );
    }
    final result = <RemotePathMapping>[];
    for (final entry in decoded) {
      if (entry is! Map) {
        throw const FormatException(
          'Each entry in REMOTE_PATH_MAPPINGS_JSON must be an object.',
        );
      }
      result.add(
        RemotePathMapping.fromJson(<String, Object?>{
          for (final item in entry.entries)
            if (item.key is String) item.key as String: item.value,
        }),
      );
    }
    return result;
  }
}
