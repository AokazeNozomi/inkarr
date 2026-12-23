import 'dart:async';
import 'dart:io';

import 'package:inkarr_core/inkarr_core.dart';
import 'package:logging/logging.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:uniseerr_foundation/uniseerr_foundation.dart';

Future<void> main() async {
  Logger.root.level = Level.INFO;
  final logger = Logger('inkarr.server');
  final redactor = SecretRedactor();
  Logger.root.onRecord.listen((record) {
    final message = redactor.redactString(record.message);
    final errorSuffix = record.error == null
        ? ''
        : ' (${redactor.redactString(record.error.toString())})';
    stderr.writeln(
      '${record.time.toUtc().toIso8601String()} '
      '[${record.level.name}] ${record.loggerName}: $message$errorSuffix',
    );
  });

  final config = InkarrConfig.fromEnvironment();
  config.registerSecrets(redactor);
  if (config.authMode == AuthMode.external &&
      !config.hasValidTrustedProxyPolicy) {
    logger.warning(
      'AUTH_MODE=external is active without a valid TRUSTED_PROXIES CIDR list; '
      'all browser requests will fail closed with 401 until configured.',
    );
  }

  await Directory(config.configDir).create(recursive: true);
  await Directory(config.mangaDir).create(recursive: true);
  await Directory(config.doujinshiDir).create(recursive: true);

  final app = InkarrApp.create(
    config: config,
    redactor: redactor,
    logger: logger,
  );
  app.jobWorker.start();

  final server = await shelf_io.serve(
    app.handler,
    config.bindHost,
    config.port,
  );
  logger.info(
    'Inkarr listening on http://${server.address.host}:${server.port} '
    '(authMode=${config.authMode.wireValue})',
  );

  final shutdownCompleter = Completer<void>();
  StreamSubscription<ProcessSignal>? sigintSub;
  StreamSubscription<ProcessSignal>? sigtermSub;

  Future<void> triggerShutdown(ProcessSignal signal) async {
    if (shutdownCompleter.isCompleted) {
      return;
    }
    logger.info('Received ${signal.name}; shutting down gracefully...');
    shutdownCompleter.complete();
  }

  sigintSub = ProcessSignal.sigint.watch().listen((signal) {
    unawaited(triggerShutdown(signal));
  });
  if (!Platform.isWindows) {
    sigtermSub = ProcessSignal.sigterm.watch().listen((signal) {
      unawaited(triggerShutdown(signal));
    });
  }

  await shutdownCompleter.future;
  await sigintSub.cancel();
  await sigtermSub?.cancel();
  await server.close();
  await app.close();
  logger.info('Inkarr shutdown complete.');
}
