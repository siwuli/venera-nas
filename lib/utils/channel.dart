import 'dart:async';
import 'dart:collection';

/// A bounded FIFO. Once closed, buffered items can still be drained.
class Channel<T> {
  Channel(this.size) {
    if (size < 1) throw ArgumentError.value(size, 'size');
  }

  final int size;
  final _queue = Queue<T>();
  final _readers = Queue<Completer<T?>>();
  final _writers = Queue<(T, Completer<void>)>();
  bool _closed = false;

  int get currentSize => _queue.length;
  bool get isClosed => _closed;

  Future<void> push(T item) async {
    if (_closed) return;
    if (_readers.isNotEmpty) {
      _readers.removeFirst().complete(item);
    } else if (_queue.length < size) {
      _queue.addLast(item);
    } else {
      final ready = Completer<void>();
      _writers.addLast((item, ready));
      await ready.future;
    }
  }

  Future<T?> pop() async {
    if (_queue.isEmpty) {
      if (_closed) return null;
      final reader = Completer<T?>();
      _readers.addLast(reader);
      return reader.future;
    }
    final item = _queue.removeFirst();
    if (_writers.isNotEmpty) {
      // Reserve the one free slot before another producer can take it.
      final (next, ready) = _writers.removeFirst();
      _queue.addLast(next);
      ready.complete();
    }
    return item;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    while (_readers.isNotEmpty) {
      _readers.removeFirst().complete(null);
    }
    while (_writers.isNotEmpty) {
      _writers.removeFirst().$2.complete();
    }
  }
}
