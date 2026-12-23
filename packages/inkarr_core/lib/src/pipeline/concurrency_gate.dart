import 'dart:async';
import 'dart:collection';

/// Bounded asynchronous semaphore limiting concurrent execution of heavy jobs
/// such as downloads or CBZ packaging.
final class ConcurrencyGate {
  ConcurrencyGate(this.maxConcurrency) {
    if (maxConcurrency <= 0) {
      throw ArgumentError.value(
        maxConcurrency,
        'maxConcurrency',
        'Must be > 0.',
      );
    }
  }

  final int maxConcurrency;
  int _activeCount = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  /// Number of permits currently held.
  int get activeCount => _activeCount;

  /// Number of callers waiting for a permit.
  int get waitingCount => _waiters.length;

  /// Runs [action] while holding one permit from this gate.
  Future<T> run<T>(Future<T> Function() action) async {
    await _acquire();
    try {
      return await action();
    } finally {
      _release();
    }
  }

  Future<void> _acquire() {
    if (_activeCount < maxConcurrency) {
      _activeCount += 1;
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.addLast(completer);
    return completer.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _activeCount -= 1;
    }
  }
}
