import 'dart:async';
import 'dart:io';

import 'package:inkarr_runner/inkarr_runner.dart';
import 'package:logging/logging.dart';
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

Future<void> main() async {
  Logger.root.level = Level.INFO;
  final redactor = SecretRedactor();
  final logger = Logger('inkarr_runner');
  Logger.root.onRecord.listen((record) {
    final safeMessage = redactor.redactString(record.message);
    stderr.writeln(
      '${record.time.toUtc().toIso8601String()} '
      '[${record.level.name}] ${record.loggerName}: $safeMessage',
    );
  });

  final environment = Platform.environment;
  final runnerToken = environment['RUNNER_TOKEN']?.trim() ?? '';
  if (runnerToken.isEmpty) {
    stderr.writeln('ERROR: RUNNER_TOKEN environment variable is required.');
    exitCode = 1;
    return;
  }
  redactor.register(runnerToken);

  final bindHost = _nonEmptyOrDefault(
    environment['RUNNER_BIND_HOST'],
    '0.0.0.0',
  );
  final portText = _nonEmptyOrDefault(environment['RUNNER_PORT'], '8093');
  final port = int.tryParse(portText);
  if (port == null || port < 1 || port > 65535) {
    stderr.writeln('ERROR: RUNNER_PORT must be a valid TCP port (1-65535).');
    exitCode = 1;
    return;
  }

  final allowJvmExtensions = _parseStrictBool(
    environment['ALLOW_JVM_EXTENSIONS'],
    defaultValue: false,
  );
  if (allowJvmExtensions == null) {
    stderr.writeln(
      'ERROR: ALLOW_JVM_EXTENSIONS must be "true", "false", "1", or "0".',
    );
    exitCode = 1;
    return;
  }

  final stageDirectoryPath = _nonEmptyOrDefault(
    environment['RUNNER_STAGE_DIR'],
    '/tmp/inkarr-runner',
  );

  final rawJpProxyUrl = environment['JP_PROXY_URL']?.trim();
  Uri? jpProxyUri;
  if (rawJpProxyUrl != null && rawJpProxyUrl.isNotEmpty) {
    redactor.registerUrl(rawJpProxyUrl);
    try {
      jpProxyUri = validateProxyUri(rawJpProxyUrl);
    } on DomainError catch (error) {
      stderr.writeln('ERROR: ${redactor.redactString(error.message)}');
      exitCode = 1;
      return;
    }
  }

  final stageDirectory = Directory(stageDirectoryPath);
  final httpExecutor = OutboundHttpExecutor(
    jpProxyUri: jpProxyUri,
    redactor: redactor,
  );
  final stageStore = ArtifactStageStore(
    stageDirectory: stageDirectory,
    allowJvmExtensions: allowJvmExtensions,
  );
  final trustGate = DigestPinnedTrustGate();
  final unisourceHost = InkarrUnisourceHost(
    cacheRootDirectory: stageDirectory,
    trustGate: trustGate,
    allowJvmExtensions: allowJvmExtensions,
    stageStore: stageStore,
    redactor: redactor,
  );
  final mediaFetcher = RunnerMediaFetcher(httpExecutor: httpExecutor);
  final rpcServer = RunnerRpcServer(
    runnerToken: runnerToken,
    stageStore: stageStore,
    unisourceHost: unisourceHost,
    mediaFetcher: mediaFetcher,
    redactor: redactor,
    logger: logger,
  );

  final server = await rpcServer.start(bindHost: bindHost, port: port);
  logger.info(
    'inkarr_runner listening on ${server.address.host}:${server.port} '
    '(ecosystems: ${unisourceHost.ecosystems.join(', ')}, '
    'allowJvmExtensions: $allowJvmExtensions)',
  );

  final shutdownCompleter = Completer<void>();
  final subscriptions = <StreamSubscription<ProcessSignal>>[];

  void requestShutdown(ProcessSignal signal) {
    if (!shutdownCompleter.isCompleted) {
      logger.info('Received ${signal.toString()}, shutting down.');
      shutdownCompleter.complete();
    }
  }

  subscriptions.add(ProcessSignal.sigint.watch().listen(requestShutdown));
  if (!Platform.isWindows) {
    subscriptions.add(ProcessSignal.sigterm.watch().listen(requestShutdown));
  }

  await shutdownCompleter.future;

  for (final subscription in subscriptions) {
    await subscription.cancel();
  }
  await rpcServer.close();
  await unisourceHost.close();
  httpExecutor.close();
}

String _nonEmptyOrDefault(String? rawValue, String fallback) {
  final trimmed = rawValue?.trim();
  return (trimmed == null || trimmed.isEmpty) ? fallback : trimmed;
}

bool? _parseStrictBool(String? rawValue, {required bool defaultValue}) {
  final normalized = rawValue?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) {
    return defaultValue;
  }
  return switch (normalized) {
    'true' || '1' => true,
    'false' || '0' => false,
    _ => null,
  };
}
