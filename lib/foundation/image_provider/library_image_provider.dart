import 'dart:async' show Future;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera/network/nas.dart';
import 'base_image_provider.dart';
import 'library_image_provider.dart' as image_provider;

enum LibraryImageKind { seriesThumbnail, bookThumbnail, page }

/// Loads a thumbnail or page from the configured Komga / bridge server.
class LibraryImageProvider
    extends BaseImageProvider<image_provider.LibraryImageProvider> {
  const LibraryImageProvider.seriesThumbnail(this.id)
    : kind = LibraryImageKind.seriesThumbnail,
      pageNumber = 0;

  const LibraryImageProvider.bookThumbnail(this.id)
    : kind = LibraryImageKind.bookThumbnail,
      pageNumber = 0;

  const LibraryImageProvider.page(this.id, this.pageNumber)
    : kind = LibraryImageKind.page;

  final LibraryImageKind kind;
  final String id;
  final int pageNumber;

  @override
  String get key => '${Nas.current?.url ?? ''}|${kind.name}|$id|$pageNumber';

  @override
  Future<LibraryImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    final server = Nas.current;
    if (server == null) throw '请先配置下载服务器';
    switch (kind) {
      case LibraryImageKind.seriesThumbnail:
        return server.seriesThumbnail(id);
      case LibraryImageKind.bookThumbnail:
        return server.bookThumbnail(id);
      case LibraryImageKind.page:
        return server.bookPage(id, pageNumber);
    }
  }
}
