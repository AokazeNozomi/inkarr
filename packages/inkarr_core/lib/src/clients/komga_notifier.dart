import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'internal_http_client.dart';

/// Debounced Komga library scan notifier supporting `X-API-Key` or HTTP Basic
/// authentication (`POST /api/v1/libraries/{id}/scan`).
final class KomgaNotifier {
  KomgaNotifier({
    required String? baseUrl,
    required String? apiKey,
    this.username,
    this.password,
    this.libraryId,
    this.debounceDuration = const Duration(seconds: 5),
    http.Client? httpClient,
    SecretRedactor? redactor,
    Logger? logger,
    Duration timeout = const Duration(seconds: 15),
  }) : _apiKey = apiKey,
       _logger = logger ?? Logger('inkarr.komga'),
       _serviceClient = baseUrl == null || baseUrl.trim().isEmpty
           ? null
           : InternalHttpClient(
               baseUrl: baseUrl,
               serviceName: 'Komga',
               httpClient: httpClient,
               redactor: redactor,
               timeout: timeout,
             ) {
    final effectiveRedactor = _serviceClient?.redactor;
    effectiveRedactor
      ?..register(apiKey)
      ..register(password);
    if (username != null && password != null && password!.isNotEmpty) {
      final basicToken = base64Encode(utf8.encode('$username:$password'));
      effectiveRedactor?.register(basicToken);
    }
  }

  final String? _apiKey;
  final String? username;
  final String? password;
  final String? libraryId;
  final Duration debounceDuration;
  final Logger _logger;
  final InternalHttpClient? _serviceClient;

  Timer? _debounceTimer;
  bool _pendingScan = false;
  bool _disposed = false;

  bool get _hasAuth =>
      (_apiKey != null && _apiKey.isNotEmpty) ||
      (username != null &&
          username!.isNotEmpty &&
          password != null &&
          password!.isNotEmpty);

  /// Returns `true` when Komga URL, library ID, and credentials are set.
  bool get isConfigured =>
      _serviceClient != null &&
      libraryId != null &&
      libraryId!.isNotEmpty &&
      _hasAuth;

  bool get hasPendingScan => _pendingScan;

  /// Schedules a debounced library scan so bulk promotions trigger one scan.
  void scheduleScan() {
    if (!isConfigured || _disposed) {
      return;
    }
    _pendingScan = true;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounceDuration, () {
      unawaited(flushNow());
    });
  }

  /// Sends `POST /api/v1/libraries/{id}/scan` immediately and clears any
  /// pending debounce timer.
  Future<bool> flushNow() async {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    if (!isConfigured || _disposed) {
      _pendingScan = false;
      return false;
    }
    _pendingScan = false;
    final client = _serviceClient!;
    final uri = client.buildUriWithSegments(<String>[
      'api',
      'v1',
      'libraries',
      libraryId!,
      'scan',
    ]);
    final request = http.Request('POST', uri)..headers.addAll(_authHeaders());
    try {
      final response = await client.send(request);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return true;
      }
      _logger.warning(
        client.formatHttpErrorMessage(response.statusCode, response.body),
      );
      return false;
    } on DomainError catch (error) {
      _logger.warning('Komga library scan failed: ${error.message}');
      return false;
    }
  }

  Map<String, String> _authHeaders() {
    if (_apiKey != null && _apiKey.isNotEmpty) {
      return <String, String>{'x-api-key': _apiKey};
    }
    final encoded = base64Encode(utf8.encode('${username!}:${password!}'));
    return <String, String>{'authorization': 'Basic $encoded'};
  }

  void dispose() {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _serviceClient?.close();
  }
}
