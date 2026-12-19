import 'dart:async';

import 'package:venera/foundation/progress_writes.dart';

void check(bool ok, String name) {
  if (!ok) throw StateError(name);
  print('PASS $name');
}

Future<void> main() async {
  final queue = ProgressWrites();
  final gate = Completer<void>();
  final writes = <int>[];
  final first = queue.enqueue(() async {
    await gate.future;
    writes.add(1);
    throw StateError('test failed write');
  });
  final second = queue.enqueue(() async => writes.add(2));
  await Future<void>.delayed(Duration.zero);
  check(writes.isEmpty, 'later writes wait for the active write');
  gate.complete();
  var failed = false;
  try {
    await first;
  } on StateError {
    failed = true;
  }
  await queue.done;
  await second;
  check(
    failed && writes.join(',') == '1,2',
    'a failed write is reported and the next write still completes',
  );
}
