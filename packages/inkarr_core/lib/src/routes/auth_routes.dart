import 'dart:convert';

import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../services/auth_service.dart';
import 'http_json.dart';
import 'route_registry.dart';

/// Registers local admin setup/login/logout and authentication status routes.
void registerAuthRoutes(RouteRegistry registry, AuthService authService) {
  registry.addPublic('GET', '/api/v1/auth/status', (shelf.Request request) {
    return jsonResponse(200, authService.describeStatus(request));
  });

  registry.addPublic('POST', '/api/v1/auth/setup', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final username = body['username'];
    final password = body['password'];
    if (username is! String || password is! String) {
      throw const ValidationError(
        'Both "username" and "password" are required.',
      );
    }
    final result = await authService.setupAdmin(
      request: request,
      username: username,
      password: password,
    );
    return shelf.Response(
      201,
      body: jsonEncode(<String, Object?>{
        'authenticated': true,
        'username': result.principal.username,
        'expiresAt': result.expiresAt.toUtc().toIso8601String(),
      }),
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
        'set-cookie': result.setCookieHeader,
      },
    );
  });

  registry.addPublic('POST', '/api/v1/auth/login', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final username = body['username'];
    final password = body['password'];
    if (username is! String || password is! String) {
      throw const ValidationError(
        'Both "username" and "password" are required.',
      );
    }
    final result = await authService.login(
      request: request,
      username: username,
      password: password,
    );
    return shelf.Response(
      200,
      body: jsonEncode(<String, Object?>{
        'authenticated': true,
        'username': result.principal.username,
        'expiresAt': result.expiresAt.toUtc().toIso8601String(),
      }),
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
        'set-cookie': result.setCookieHeader,
      },
    );
  });

  registry.addProtected('POST', '/api/v1/auth/logout', (shelf.Request request) {
    final expiredCookie = authService.logout(request);
    return shelf.Response(
      200,
      body: jsonEncode(const <String, Object?>{'authenticated': false}),
      headers: <String, String>{
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
        'set-cookie': expiredCookie,
      },
    );
  });
}
