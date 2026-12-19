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

/// Coalesce page turns but let chapter changes and app suspension flush now.
class PendingProgress {
  PendingProgress({this.delay = const Duration(seconds: 1)});
  final Duration delay;
  Timer? _timer;
  void Function()? _pending;

  void schedule(void Function() write) {
    _timer?.cancel();
    _pending = write;
    _timer = Timer(delay, flush);
  }

  void flush() {
    _timer?.cancel();
    _timer = null;
    final write = _pending;
    _pending = null;
    write?.call();
  }
}
