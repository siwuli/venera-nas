import 'chapter_preflight.dart';
import 'library_models.dart';

/// Download state belongs to a live destination. A cached series may still
/// be useful for opening history, but it cannot establish file presence.
class DownloadInventory {
  final Set<int> saved;
  final List<LibraryBook> readable;

  const DownloadInventory(this.saved, this.readable);

  static Future<DownloadInventory> inspect({
    required List<String> episodes,
    required List<LibraryBook> liveBooks,
    ChapterPreflight? destination,
  }) async {
    final byIndex = <int, LibraryBook>{};
    final ambiguous = <int>{};
    for (final book in liveBooks) {
      final index = book.number - 1;
      if (index < 0 || index >= episodes.length) continue;
      if (byIndex.containsKey(index)) ambiguous.add(index);
      byIndex[index] = book;
    }
    byIndex.removeWhere((i, _) => ambiguous.contains(i));
    if (destination == null) {
      return DownloadInventory(byIndex.keys.toSet(), liveBooks);
    }

    // Never count queued or partially staged pages. A successful empty
    // snapshot is authoritative. A failed check must propagate to the UI.
    final states = await destination.snapshot();
    final saved = {
      for (final (i, ep) in episodes.indexed)
        if (states[ep] == 'done') i,
    };
    final readable = [
      for (final entry in byIndex.entries)
        if (saved.contains(entry.key)) entry.value,
    ];
    return DownloadInventory(saved, readable);
  }
}
