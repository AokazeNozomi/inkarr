import 'package:shelf/shelf.dart' as shelf;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

import '../services/extension_service.dart';
import '../storage/inkarr_database.dart';
import '../storage/inkarr_models.dart';
import 'http_json.dart';
import 'route_registry.dart';

/// Registers multi-ecosystem extension repository, SHA-256 TrustGate, and
/// non-secret app settings routes.
void registerExtensionAndSettingsRoutes({
  required RouteRegistry registry,
  required InkarrDatabase database,
  required ExtensionService extensionService,
}) {
  registry.addProtected('GET', '/api/v1/extensions/repos', (
    shelf.Request request,
  ) {
    final repos = extensionService.listRepositories();
    return jsonResponse(200, <String, Object?>{
      'items': repos.map((repo) => repo.toJson()).toList(growable: false),
    });
  });

  registry.addProtected('POST', '/api/v1/extensions/repos', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final name = body['name'];
    final indexUrl = body['indexUrl'];
    final rawEcosystem = body['ecosystem'];
    if (name is! String || indexUrl is! String || rawEcosystem is! String) {
      throw const ValidationError(
        'Fields "name", "ecosystem", and "indexUrl" are required.',
      );
    }
    final ExtensionEcosystem ecosystem;
    try {
      ecosystem = ExtensionEcosystem.fromWireValue(rawEcosystem);
    } on FormatException catch (error) {
      throw ValidationError(error.message);
    }
    final repo = extensionService.addRepository(
      name: name,
      ecosystem: ecosystem,
      indexUrl: indexUrl,
      id: body['id'] is String ? body['id'] as String : null,
    );
    return jsonResponse(201, repo.toJson());
  });

  registry.addProtected1('DELETE', '/api/v1/extensions/repos/<repoId>', (
    shelf.Request request,
    String repoId,
  ) async {
    await extensionService.deleteRepository(Uri.decodeComponent(repoId));
    return jsonResponse(200, const <String, Object?>{'ok': true});
  });

  registry.addProtected1('POST', '/api/v1/extensions/repos/<repoId>/sync', (
    shelf.Request request,
    String repoId,
  ) async {
    final extensions = await extensionService.syncRepository(
      Uri.decodeComponent(repoId),
    );
    return jsonResponse(200, <String, Object?>{
      'items': extensions
          .map((extension) => extension.toJson())
          .toList(growable: false),
    });
  });

  registry.addProtected('GET', '/api/v1/extensions', (shelf.Request request) {
    final extensions = extensionService.listExtensions();
    return jsonResponse(200, <String, Object?>{
      'items': extensions
          .map((extension) => extension.toJson())
          .toList(growable: false),
    });
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/install', (
    shelf.Request request,
    String extensionId,
  ) async {
    final extension = await extensionService.installExtension(
      Uri.decodeComponent(extensionId),
    );
    return jsonResponse(200, extension.toJson());
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/approve', (
    shelf.Request request,
    String extensionId,
  ) async {
    final body = await readJsonObject(request);
    final expectedSha256 = body['expectedSha256'];
    if (expectedSha256 is! String || expectedSha256.trim().isEmpty) {
      throw const ValidationError('Field "expectedSha256" is required.');
    }
    final extension = await extensionService.approveExtension(
      Uri.decodeComponent(extensionId),
      expectedSha256: expectedSha256,
    );
    return jsonResponse(200, extension.toJson());
  });

  registry.addProtected1('POST', '/api/v1/extensions/<extensionId>/disable', (
    shelf.Request request,
    String extensionId,
  ) async {
    final extension = await extensionService.disableExtension(
      Uri.decodeComponent(extensionId),
    );
    return jsonResponse(200, extension.toJson());
  });

  registry.addProtected1('PUT', '/api/v1/extensions/<extensionId>/settings', (
    shelf.Request request,
    String extensionId,
  ) async {
    final body = await readJsonObject(request);
    final extension = extensionService.updateSettings(
      Uri.decodeComponent(extensionId),
      body,
    );
    return jsonResponse(200, extension.toJson());
  });

  // Non-secret persisted settings
  registry.addProtected('GET', '/api/v1/settings', (shelf.Request request) {
    return jsonResponse(200, <String, Object?>{
      'settings': database.settings.getAll(),
    });
  });

  registry.addProtected('PUT', '/api/v1/settings', (
    shelf.Request request,
  ) async {
    final body = await readJsonObject(request);
    final rawSettings = body['settings'] is Map
        ? body['settings'] as Map
        : body;
    final updates = <String, String>{};
    for (final entry in rawSettings.entries) {
      if (entry.key is! String) {
        continue;
      }
      final key = (entry.key as String).trim();
      if (key.isEmpty || key.length > 100) {
        throw ValidationError('Invalid setting key "$key".');
      }
      if (isSecretLikeSettingKey(key)) {
        throw ValidationError(
          'Credential setting "$key" must be configured via environment variables.',
        );
      }
      updates[key] = '${entry.value ?? ''}';
    }
    database.settings.setMany(updates);
    return jsonResponse(200, <String, Object?>{
      'settings': database.settings.getAll(),
    });
  });
}
