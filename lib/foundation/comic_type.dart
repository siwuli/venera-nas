import 'package:venera/foundation/comic_source/comic_source.dart';

class ComicType {
  final int value;

  const ComicType(this.value);

  @override
  bool operator ==(Object other) => other is ComicType && other.value == value;

  @override
  int get hashCode => value.hashCode;

  String get sourceKey {
    if (this == local) {
      return "local";
    } else if (this == nasLibrary) {
      return "nas_library";
    } else {
      return comicSource!.key;
    }
  }

  ComicSource? get comicSource {
    if (this == local || this == nasLibrary) {
      return null;
    } else {
      return ComicSource.fromIntKey(value);
    }
  }

  static const local = ComicType(0);

  /// Built-in source backed by the configured NAS / Komga library.
  static const nasLibrary = ComicType(-1);

  factory ComicType.fromKey(String key) {
    if (key == "local") {
      return local;
    } else if (key == "nas_library") {
      return nasLibrary;
    } else {
      return ComicType(key.hashCode);
    }
  }
}
