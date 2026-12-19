import 'dart:async';

/// Each write reports its own failure without blocking later progress.
class ProgressWrites {
  Future<void> _tail = Future.value();

  Future<void> get done => _tail;

  Future<void> enqueue(Future<void> Function() write) {
    final pending = _tail.then((_) => write());
    _tail = pending.catchError((Object _) {});
    return pending;
  }
}
