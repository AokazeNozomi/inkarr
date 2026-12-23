import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import 'host_policy.dart';

const Set<String> _crossOriginSensitiveHeaders = <String>{
  'authorization',
  'proxy-authorization',
  'cookie',
  'x-api-key',
};

const Set<String> _managedRequestHeaders = <String>{
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
};

/// Result returned by [OutboundHttpExecutor.execute].
@immutable
final class OutboundHttpResult {
  const OutboundHttpResult({
    required this.statusCode,
    required this.finalUrl,
    required this.headers,
    required this.bodyBytes,
  });

  final int statusCode;
  final String finalUrl;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}

@immutable
final class _StoredCookie {
  const _StoredCookie({required this.value, required this.secure});

  final String value;
  final bool secure;
}

/// Host-scoped in-memory cookie jar isolated to a single extension instance.
final class ExtensionCookieJar {
  static const int maxHosts = 64;
  static const int maxCookiesPerHost = 64;
  static const int maxCookieValueBytes = 4096;

  final Map<String, Map<String, _StoredCookie>> _cookiesByHost =
      <String, Map<String, _StoredCookie>>{};

  /// Returns a `Cookie` header value for [host], or `null` when empty.
  String? headerForHost(String host, {bool isHttps = false}) {
    final normalizedHost = host.trim().toLowerCase();
    final cookies = _cookiesByHost[normalizedHost];
    if (cookies == null || cookies.isEmpty) {
      return null;
    }
    final pairs = <String>[];
    for (final entry in cookies.entries) {
      if (entry.value.secure && !isHttps) {
        continue;
      }
      pairs.add('${entry.key}=${entry.value.value}');
    }
    if (pairs.isEmpty) {
      return null;
    }
    return pairs.join('; ');
  }

  /// Stores cookies from `Set-Cookie` headers strictly under [host].
  void recordSetCookies(String host, Iterable<String> setCookieValues) {
    final normalizedHost = host.trim().toLowerCase();
    if (normalizedHost.isEmpty || containsControlCharacters(normalizedHost)) {
      return;
    }
    for (final rawHeader in setCookieValues) {
      if (containsControlCharacters(rawHeader)) {
        continue;
      }
      final segments = rawHeader.split(';');
      final pair = segments.first.trim();
      final equalsIndex = pair.indexOf('=');
      if (equalsIndex <= 0) {
        continue;
      }
      final name = pair.substring(0, equalsIndex).trim();
      final value = pair.substring(equalsIndex + 1).trim();
      final lowerName = name.toLowerCase();
      if (name.isEmpty ||
          name.contains(' ') ||
          name.contains('\t') ||
          name.contains(';') ||
          containsControlCharacters(name) ||
          containsControlCharacters(value) ||
          lowerName == 'expires' ||
          lowerName == 'max-age' ||
          lowerName == 'domain' ||
          lowerName == 'path' ||
          lowerName == 'samesite' ||
          lowerName == 'secure' ||
          lowerName == 'httponly' ||
          value.length > maxCookieValueBytes) {
        continue;
      }
      var isSecure = false;
      for (var index = 1; index < segments.length; index++) {
        if (segments[index].trim().toLowerCase() == 'secure') {
          isSecure = true;
          break;
        }
      }
      final stored = _StoredCookie(value: value, secure: isSecure);
      final hostCookies = _cookiesByHost[normalizedHost];
      if (hostCookies == null) {
        if (_cookiesByHost.length >= maxHosts) {
          _cookiesByHost.remove(_cookiesByHost.keys.first);
        }
        _cookiesByHost[normalizedHost] = <String, _StoredCookie>{name: stored};
        continue;
      }
      if (!hostCookies.containsKey(name) &&
          hostCookies.length >= maxCookiesPerHost) {
        hostCookies.remove(hostCookies.keys.first);
      }
      hostCookies[name] = stored;
    }
  }

  /// Removes all cookies stored for this extension.
  void clear() {
    _cookiesByHost.clear();
  }
}

/// Executes outbound HTTP requests with strict `allowedHosts` validation,
/// DNS-pinned public egress, manual redirect re-validation, cross-origin
/// header stripping, optional Japanese proxy routing with DNS checks on both
/// proxy hops and targets, and streaming byte caps.
final class OutboundHttpExecutor {
  OutboundHttpExecutor({
    this.jpProxyUri,
    this.maxRedirects = defaultMaxRedirects,
    this.timeout = defaultTimeout,
    http.Client? directClient,
    http.Client? proxyClient,
    DnsLookup? dnsLookup,
    SocketConnector? socketConnector,
    SecretRedactor? redactor,
  }) : _ownsDirectClient = directClient == null,
       _ownsProxyClient = proxyClient == null,
       _dnsLookup = dnsLookup ?? InternetAddress.lookup,
       _directClient =
           directClient ??
           PublicHttpClient(
             maxRedirects: 0,
             timeout: timeout,
             maxResponseBytes: defaultDirectClientCeilingBytes,
             dnsLookup: dnsLookup,
             socketConnector: socketConnector,
           ),
       _proxyClient =
           proxyClient ??
           _buildProxyClient(
             jpProxyUri,
             timeout,
             dnsLookup ?? InternetAddress.lookup,
             socketConnector,
           ) {
    if (maxRedirects < 0) {
      throw ArgumentError.value(maxRedirects, 'maxRedirects', 'Must be >= 0.');
    }
    if (jpProxyUri != null) {
      redactor?.registerUrl(jpProxyUri.toString());
    }
  }

  static const int defaultMaxRedirects = 5;
  static const Duration defaultTimeout = Duration(seconds: 30);
  static const int defaultDirectClientCeilingBytes = 512 * 1024 * 1024;

  final Uri? jpProxyUri;
  final int maxRedirects;
  final Duration timeout;

  final bool _ownsDirectClient;
  final bool _ownsProxyClient;
  final http.Client _directClient;
  final http.Client? _proxyClient;
  final DnsLookup _dnsLookup;
  bool _closed = false;

  static http.Client? _buildProxyClient(
    Uri? proxyUri,
    Duration timeout,
    DnsLookup dnsLookup,
    SocketConnector? socketConnector,
  ) {
    if (proxyUri == null) {
      return null;
    }
    return _ConfiguredProxyHttpClient(
      proxyUri: proxyUri,
      timeout: timeout,
      dnsLookup: dnsLookup,
      socketConnector: socketConnector,
    );
  }

  /// Executes an outbound request under [allowedHosts] and [jpProxyPolicy].
  Future<OutboundHttpResult> execute({
    required String url,
    String method = 'GET',
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
    required List<String> allowedHosts,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    ExtensionCookieJar? cookieJar,
  }) async {
    if (_closed) {
      throw StateError('OutboundHttpExecutor has already been closed.');
    }
    if (maxBytes <= 0) {
      throw const ValidationError('maxBytes must be positive.');
    }

    final normalizedHosts = normalizeAllowedHosts(allowedHosts);
    var currentUri = validateAllowedPublicHttpUrl(
      url,
      allowedHosts: normalizedHosts,
    );
    var currentMethod = method.trim().toUpperCase();
    var currentBody = bodyBytes;
    final currentHeaders = _copyAllowedRequestHeaders(headers);
    final deadline = DateTime.now().add(timeout);

    var redirectCount = 0;
    var crossedOrigin = false;

    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound request timed out.');
      }

      final requestHeaders = Map<String, String>.from(currentHeaders);
      if (!crossedOrigin &&
          cookieJar != null &&
          !_hasHeader(requestHeaders, 'cookie')) {
        final storedCookies = cookieJar.headerForHost(
          currentUri.host,
          isHttps: currentUri.scheme.toLowerCase() == 'https',
        );
        if (storedCookies != null && storedCookies.isNotEmpty) {
          requestHeaders['cookie'] = storedCookies;
        }
      }

      final hopResult = await _sendHopWithPolicy(
        uri: currentUri,
        method: currentMethod,
        headers: requestHeaders,
        bodyBytes: currentBody,
        jpProxyPolicy: jpProxyPolicy,
        maxBytes: maxBytes,
        deadline: deadline,
      );

      if (cookieJar != null && hopResult.setCookieHeaders.isNotEmpty) {
        cookieJar.recordSetCookies(currentUri.host, hopResult.setCookieHeaders);
      }

      final location = hopResult.headers['location'];
      if (isHttpRedirectStatus(hopResult.statusCode) &&
          location != null &&
          location.isNotEmpty) {
        redirectCount += 1;
        if (redirectCount > maxRedirects) {
          throw const UpstreamError('Too many redirects.');
        }

        final Uri resolvedTarget;
        try {
          resolvedTarget = currentUri.resolve(location);
        } on FormatException {
          throw const ForbiddenError('Redirect location is malformed.');
        }

        final nextUri = validateAllowedPublicHttpUrl(
          resolvedTarget.toString(),
          allowedHosts: normalizedHosts,
        );

        final currentOrigin = canonicalOrigin(currentUri);
        final nextOrigin = canonicalOrigin(nextUri);
        if (currentOrigin == null ||
            nextOrigin == null ||
            currentOrigin != nextOrigin) {
          crossedOrigin = true;
          currentHeaders.removeWhere(
            (key, _) =>
                _crossOriginSensitiveHeaders.contains(key.toLowerCase()),
          );
        }

        if ((hopResult.statusCode == HttpStatus.movedPermanently ||
                hopResult.statusCode == HttpStatus.found ||
                hopResult.statusCode == HttpStatus.seeOther) &&
            currentMethod != 'GET' &&
            currentMethod != 'HEAD') {
          currentMethod = 'GET';
          currentBody = null;
          currentHeaders.removeWhere((key, _) {
            final lower = key.toLowerCase();
            return lower == 'content-type' ||
                lower == 'content-length' ||
                lower == 'content-encoding';
          });
        }

        currentUri = nextUri;
        continue;
      }

      return OutboundHttpResult(
        statusCode: hopResult.statusCode,
        finalUrl: currentUri.toString(),
        headers: hopResult.headers,
        bodyBytes: hopResult.bodyBytes,
      );
    }
  }

  Future<_HopResponse> _sendHopWithPolicy({
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bodyBytes,
    required JpProxyPolicy jpProxyPolicy,
    required int maxBytes,
    required DateTime deadline,
  }) async {
    Duration remainingBudget() {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw const UpstreamError('Outbound request timed out.');
      }
      return remaining;
    }

    switch (jpProxyPolicy) {
      case JpProxyPolicy.never:
        return _sendSingleHop(
          client: _directClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          remaining: remainingBudget(),
        );
      case JpProxyPolicy.always:
        final proxyClient = _proxyClient;
        if (proxyClient == null) {
          throw const ServiceUnavailableError(
            'JP proxy routing is required by policy "always", but JP_PROXY_URL is not configured.',
          );
        }
        await _assertPublicProxyHops(uri, remainingBudget);
        return _sendSingleHop(
          client: proxyClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          remaining: remainingBudget(),
        );
      case JpProxyPolicy.fallback403451:
        final directResult = await _sendSingleHop(
          client: _directClient,
          uri: uri,
          method: method,
          headers: headers,
          bodyBytes: bodyBytes,
          maxBytes: maxBytes,
          remaining: remainingBudget(),
        );
        if ((directResult.statusCode == HttpStatus.forbidden ||
                directResult.statusCode ==
                    HttpStatus.unavailableForLegalReasons) &&
            _proxyClient != null) {
          await _assertPublicProxyHops(uri, remainingBudget);
          return _sendSingleHop(
            client: _proxyClient,
            uri: uri,
            method: method,
            headers: headers,
            bodyBytes: bodyBytes,
            maxBytes: maxBytes,
            remaining: remainingBudget(),
          );
        }
        return directResult;
    }
  }

  Future<void> _assertPublicProxyHops(
    Uri targetUri,
    Duration Function() remainingBudget,
  ) async {
    final proxyUri = jpProxyUri;
    if (proxyUri != null) {
      await assertPublicHostResolution(
        proxyUri.host,
        dnsLookup: _dnsLookup,
        timeout: remainingBudget(),
        label: 'JP_PROXY_URL host',
      );
    }
    await assertPublicHostResolution(
      targetUri.host,
      dnsLookup: _dnsLookup,
      timeout: remainingBudget(),
      label: 'Outbound target host',
    );
  }

  Future<_HopResponse> _sendSingleHop({
    required http.Client client,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bodyBytes,
    required int maxBytes,
    required Duration remaining,
  }) async {
    final request = http.Request(method, uri)..followRedirects = false;
    request.headers.addAll(headers);
    if (bodyBytes != null && bodyBytes.isNotEmpty) {
      request.bodyBytes = bodyBytes;
    }

    final http.StreamedResponse response;
    try {
      response = await client.send(request).timeout(remaining);
    } on TimeoutException {
      throw const UpstreamError('Outbound request timed out.');
    } on SocketException catch (error) {
      throw UpstreamError('Outbound connection failed: ${error.message}');
    } on HttpException catch (error) {
      throw UpstreamError('Outbound HTTP error: ${error.message}');
    }

    final declaredLength = response.contentLength;
    if (declaredLength != null && declaredLength > maxBytes) {
      await _drainStreamQuietly(response.stream);
      throw UpstreamError(
        'Response exceeded maximum allowed size of $maxBytes bytes.',
      );
    }

    final body = await _readBoundedBytes(
      response.stream,
      maxBytes: maxBytes,
      deadline: DateTime.now().add(remaining),
    );
    final normalizedHeaders = <String, String>{};
    for (final entry in response.headers.entries) {
      normalizedHeaders[entry.key.toLowerCase()] = entry.value;
    }

    final setCookieValues = _extractSetCookieHeaders(response);
    return _HopResponse(
      statusCode: response.statusCode,
      headers: normalizedHeaders,
      setCookieHeaders: setCookieValues,
      bodyBytes: body,
    );
  }

  Future<Uint8List> _readBoundedBytes(
    http.ByteStream stream, {
    required int maxBytes,
    required DateTime deadline,
  }) async {
    final builder = BytesBuilder(copy: false);
    var totalBytes = 0;
    final iterator = StreamIterator<List<int>>(stream);
    try {
      while (true) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          throw const UpstreamError('Outbound response timed out.');
        }
        final bool hasNext;
        try {
          hasNext = await iterator.moveNext().timeout(remaining);
        } on TimeoutException {
          throw const UpstreamError('Outbound response timed out.');
        }
        if (!hasNext) {
          break;
        }
        final chunk = iterator.current;
        totalBytes += chunk.length;
        if (totalBytes > maxBytes) {
          throw UpstreamError(
            'Response exceeded maximum allowed size of $maxBytes bytes.',
          );
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      await iterator.cancel();
    }
  }

  Future<void> _drainStreamQuietly(http.ByteStream stream) async {
    try {
      await stream
          .listen((_) {}, onError: (Object _) {}, cancelOnError: true)
          .cancel();
    } on Object {
      // Ignore drain errors on oversized responses.
    }
  }

  Map<String, String> _copyAllowedRequestHeaders(Map<String, String> headers) {
    final sanitized = sanitizeHttpHeaders(headers);
    final result = <String, String>{};
    for (final entry in sanitized.entries) {
      if (_managedRequestHeaders.contains(entry.key.toLowerCase())) {
        continue;
      }
      result[entry.key] = entry.value;
    }
    return result;
  }

  bool _hasHeader(Map<String, String> headers, String targetLowerName) {
    for (final key in headers.keys) {
      if (key.toLowerCase() == targetLowerName) {
        return true;
      }
    }
    return false;
  }

  List<String> _extractSetCookieHeaders(http.StreamedResponse response) {
    if (response is _MultiHeaderStreamedResponse) {
      return response.rawHeaders['set-cookie'] ?? const <String>[];
    }
    final splitValues = response.headersSplitValues['set-cookie'];
    if (splitValues != null && splitValues.isNotEmpty) {
      return splitValues;
    }
    final raw = response.headers['set-cookie'];
    if (raw == null || raw.isEmpty) {
      return const <String>[];
    }
    return <String>[raw];
  }

  /// Releases owned HTTP clients. Idempotent.
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    if (_ownsDirectClient) {
      _directClient.close();
    }
    if (_ownsProxyClient) {
      _proxyClient?.close();
    }
  }
}

final class _HopResponse {
  const _HopResponse({
    required this.statusCode,
    required this.headers,
    required this.setCookieHeaders,
    required this.bodyBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<String> setCookieHeaders;
  final Uint8List bodyBytes;
}

final class _MultiHeaderStreamedResponse extends http.StreamedResponse {
  _MultiHeaderStreamedResponse(
    super.stream,
    super.statusCode, {
    required this.rawHeaders,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.persistentConnection,
    super.reasonPhrase,
  });

  final Map<String, List<String>> rawHeaders;
}

/// Non-redirecting HTTP client routing traffic through an operator-configured
/// HTTP(S) proxy with DNS pinning on the proxy hop itself.
final class _ConfiguredProxyHttpClient extends http.BaseClient {
  _ConfiguredProxyHttpClient({
    required Uri proxyUri,
    required this.timeout,
    required this._dnsLookup,
    SocketConnector? socketConnector,
  }) : _proxyUri = proxyUri,
       _socketConnector =
           socketConnector ??
           ((address, port, {timeout}) =>
               Socket.connect(address, port, timeout: timeout)),
       _httpClient = HttpClient() {
    final authority = formatProxyAuthority(proxyUri);
    _httpClient
      ..autoUncompress = true
      ..connectionTimeout = timeout
      ..idleTimeout = Duration.zero
      ..userAgent = null;
    _httpClient.findProxy = (_) => 'PROXY $authority';
    _httpClient.connectionFactory = _createPinnedProxyConnection;

    if (proxyUri.userInfo.isNotEmpty) {
      final separatorIndex = proxyUri.userInfo.indexOf(':');
      final username = separatorIndex >= 0
          ? Uri.decodeComponent(proxyUri.userInfo.substring(0, separatorIndex))
          : Uri.decodeComponent(proxyUri.userInfo);
      final password = separatorIndex >= 0
          ? Uri.decodeComponent(proxyUri.userInfo.substring(separatorIndex + 1))
          : '';
      final port = proxyUri.hasPort
          ? proxyUri.port
          : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
      _httpClient.addProxyCredentials(
        proxyUri.host,
        port,
        '',
        HttpClientBasicCredentials(username, password),
      );
    }
  }

  final Uri _proxyUri;
  final Duration timeout;
  final DnsLookup _dnsLookup;
  final SocketConnector _socketConnector;
  final HttpClient _httpClient;
  bool _closed = false;

  Future<ConnectionTask<Socket>> _createPinnedProxyConnection(
    Uri url,
    String? proxyHost,
    int? proxyPort,
  ) async {
    final targetHost = (proxyHost != null && proxyHost.isNotEmpty)
        ? proxyHost
        : _proxyUri.host;
    final defaultProxyPort = _proxyUri.hasPort
        ? _proxyUri.port
        : (_proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
    final targetPort = proxyPort ?? defaultProxyPort;

    final resolved = await assertPublicHostResolution(
      targetHost,
      dnsLookup: _dnsLookup,
      timeout: timeout,
      label: 'JP_PROXY_URL host',
    );
    final pinnedAddress = resolved.first;

    var cancelled = false;
    Socket? activeSocket;

    Future<Socket> connect() async {
      final rawSocket = await _socketConnector(
        pinnedAddress,
        targetPort,
        timeout: timeout,
      );
      if (cancelled) {
        rawSocket.destroy();
        throw const SocketException('Proxy connection cancelled.');
      }
      activeSocket = rawSocket;
      if (_proxyUri.scheme.toLowerCase() == 'https') {
        final SecureSocket secureSocket;
        try {
          secureSocket = await SecureSocket.secure(
            rawSocket,
            host: targetHost,
          ).timeout(timeout);
        } catch (_) {
          rawSocket.destroy();
          rethrow;
        }
        if (cancelled) {
          secureSocket.destroy();
          throw const SocketException('Proxy connection cancelled.');
        }
        activeSocket = secureSocket;
        return secureSocket;
      }
      return rawSocket;
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      activeSocket?.destroy();
    });
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) {
      throw StateError('Proxy HTTP client has already been closed.');
    }

    final deadline = DateTime.now().add(timeout);
    final openRemaining = deadline.difference(DateTime.now());
    if (openRemaining <= Duration.zero) {
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final HttpClientRequest ioRequest;
    try {
      ioRequest = await _httpClient
          .openUrl(request.method, request.url)
          .timeout(openRemaining);
    } on TimeoutException {
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    try {
      ioRequest.followRedirects = false;
      ioRequest.persistentConnection = false;
      ioRequest.headers.clear();
      ioRequest.headers.host = request.url.host;
      ioRequest.headers.port = request.url.port;
      for (final entry in request.headers.entries) {
        if (_managedRequestHeaders.contains(entry.key.toLowerCase())) {
          continue;
        }
        ioRequest.headers.set(entry.key, entry.value);
      }
      final bodyBytes = await request.finalize().toBytes();
      if (bodyBytes.isNotEmpty) {
        ioRequest.contentLength = bodyBytes.length;
        ioRequest.add(bodyBytes);
      } else {
        ioRequest.contentLength = 0;
      }
    } catch (_) {
      ioRequest.done.ignore();
      ioRequest.abort();
      rethrow;
    }

    final closeRemaining = deadline.difference(DateTime.now());
    if (closeRemaining <= Duration.zero) {
      ioRequest.done.ignore();
      ioRequest.abort();
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final HttpClientResponse ioResponse;
    try {
      ioResponse = await ioRequest.close().timeout(closeRemaining);
    } on TimeoutException {
      ioRequest.done.ignore();
      ioRequest.abort();
      throw const UpstreamError('Outbound proxy request timed out.');
    }

    final headers = <String, String>{};
    final rawHeaders = <String, List<String>>{};
    ioResponse.headers.forEach((name, values) {
      final lowerName = name.toLowerCase();
      headers[lowerName] = values.join(', ');
      rawHeaders[lowerName] = List<String>.unmodifiable(values);
    });

    final declaredLength = ioResponse.contentLength >= 0
        ? ioResponse.contentLength
        : null;
    return _MultiHeaderStreamedResponse(
      ioResponse,
      ioResponse.statusCode,
      rawHeaders: rawHeaders,
      contentLength: declaredLength,
      request: request,
      headers: headers,
      isRedirect: ioResponse.isRedirect,
      persistentConnection: false,
      reasonPhrase: ioResponse.reasonPhrase,
    );
  }

  @override
  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _httpClient.close(force: true);
  }
}
