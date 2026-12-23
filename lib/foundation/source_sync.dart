/// Coalesce bursts of source state writes without delaying manual backups.
class SourceSyncSchedule {
  Duration? _firstChange;
  Duration? _lastStart;

  Duration changed(Duration now) {
    final first = _firstChange ??= now;
    final quiet = now + const Duration(seconds: 10);
    final limit = first + const Duration(minutes: 1);
    var due = quiet < limit ? quiet : limit;
    final last = _lastStart;
    if (last != null) {
      final earliest = last + const Duration(minutes: 5);
      if (due < earliest) due = earliest;
    }
    return due > now ? due - now : Duration.zero;
  }

  void backupStarted(Duration now) {
    _firstChange = null;
    _lastStart = now;
  }
}
