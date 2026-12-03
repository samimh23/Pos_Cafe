import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../api/pos_api.dart';
import '../config.dart';
import '../db/app_database.dart';
import '../providers.dart';

/// Product photos on this POS: downloaded once after a sync, then shown offline.
/// A photo id never changes content, so a file named by its id is never stale.
class ProductImages {
  ProductImages(this._db, this._api, this._dir);

  final AppDatabase _db;
  final PosApi _api;
  final Future<Directory> Function() _dir;

  static Future<Directory> defaultDirectory() async {
    final support = await getApplicationSupportDirectory();
    final sep = Platform.pathSeparator;
    final profile = AppConfig.profile.isDefault ? '' : '$sep${AppConfig.profile.databaseName}';
    return Directory('${support.path}${sep}product_images$profile');
  }

  Future<String> folder() async => (await _dir()).path;

  Future<File> fileFor(String id) async => File('${(await _dir()).path}${Platform.pathSeparator}$id');

  /// Ids of the photos already here.
  Future<Set<String>> cached() async {
    final dir = await _dir();
    if (!await dir.exists()) return {};
    return {
      await for (final e in dir.list())
        if (e is File) e.uri.pathSegments.last,
    };
  }

  /// Downloads the photos the menu uses and doesn't have yet; deletes the ones no longer used.
  /// Returns the ids now available. A failed download is retried at the next sync.
  Future<Set<String>> refresh() async {
    final dir = await _dir();
    await dir.create(recursive: true);
    final wanted = {
      for (final p in await (_db.select(_db.products)..where((t) => t.imageId.isNotNull())).get()) p.imageId!,
    };
    final have = await cached();
    for (final id in wanted.difference(have)) {
      try {
        final bytes = await _api.image(id);
        if (bytes.isEmpty) continue;
        // Written under a temporary name first: a half-written photo is never shown.
        final tmp = File('${dir.path}${Platform.pathSeparator}$id.part');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename((await fileFor(id)).path);
      } on ApiException catch (e) {
        debugPrint('Photo $id not downloaded: ${e.message}');
      }
    }
    for (final id in have.difference(wanted)) {
      try {
        await (await fileFor(id)).delete();
      } on FileSystemException {
        // In use or already gone: removed next time.
      }
    }
    return cached();
  }
}

/// Where photos are kept (a temporary folder in tests).
final productImagesDirProvider = Provider<Future<Directory> Function()>((ref) => ProductImages.defaultDirectory);

final productImagesProvider = Provider<ProductImages>(
  (ref) => ProductImages(ref.watch(databaseProvider), ref.watch(posApiProvider), ref.watch(productImagesDirProvider)),
);

/// Folder of the photos and which ones are here; the product buttons watch it.
class ProductImagesState {
  final String? folder;
  final Set<String> ids;
  const ProductImagesState({this.folder, this.ids = const {}});

  String? pathOf(String? id) =>
      id == null || folder == null || !ids.contains(id) ? null : '$folder${Platform.pathSeparator}$id';
}

class ProductImagesController extends Notifier<ProductImagesState> {
  @override
  ProductImagesState build() {
    Future.microtask(_load);
    return const ProductImagesState();
  }

  Future<void> _load() async {
    try {
      final images = ref.read(productImagesProvider);
      final folder = await images.folder();
      final ids = await images.cached();
      if (ref.mounted) state = ProductImagesState(folder: folder, ids: ids);
    } catch (e) {
      // No folder (tests, locked disk…): the buttons show names only.
      debugPrint('Photos unavailable: $e');
    }
  }

  /// After each sync.
  Future<void> refresh() async {
    final images = ref.read(productImagesProvider);
    final ids = await images.refresh();
    final folder = state.folder ?? await images.folder();
    if (ref.mounted) state = ProductImagesState(folder: folder, ids: ids);
  }
}

final productImagesControllerProvider = NotifierProvider<ProductImagesController, ProductImagesState>(
  ProductImagesController.new,
);
