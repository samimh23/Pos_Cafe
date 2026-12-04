import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../config.dart';
import '../db/app_database.dart';
import '../providers.dart';
import '../i18n/i18n.dart';

/// One backup file and what is inside.
class BackupInfo {
  final File file;
  final DateTime createdAt;

  /// The POS it comes from (null if it was not paired yet).
  final String? deviceCode, deviceName;

  /// Operations not sent to the server yet when the backup was made.
  final int pendingEvents;
  final int orders;
  const BackupInfo({
    required this.file,
    required this.createdAt,
    this.deviceCode,
    this.deviceName,
    this.pendingEvents = 0,
    this.orders = 0,
  });
}

class BackupException implements Exception {
  final String message;
  const BackupException(this.message);
  @override
  String toString() => message;
}

/// Copies of the POS database on this computer, so a ticket never exists in one place only:
/// if the POS breaks before the internet comes back, the tickets not sent yet are in the backup.
///
/// Every 30 minutes the whole database is copied (SQLite `VACUUM INTO`: a consistent copy
/// while the app keeps working) to Documents\Kahwti\sauvegardes. The last [keep] are kept.
/// On a new POS, the pairing screen restores one before entering the replacement code.
class BackupService {
  BackupService(this._db, this._dir, {DateTime Function()? clock, this.keep = 24}) : _clock = clock ?? DateTime.now;

  final AppDatabase _db;
  final Future<Directory> Function() _dir;
  final DateTime Function() _clock;
  final int keep;

  static final _name = RegExp(r'^kahwti-(\d{8})-(\d{6})\.sqlite$');

  /// Documents\Kahwti\sauvegardes (a sub-folder per POS profile on a test PC).
  static Future<Directory> defaultDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    final sep = Platform.pathSeparator;
    final profile = AppConfig.profile.isDefault ? '' : '$sep${AppConfig.profile.databaseName}';
    return Directory('${docs.path}${sep}Kahwti${sep}sauvegardes$profile');
  }

  Future<String> folder() async => (await _dir()).path;

  Future<File> backupNow() async {
    final dir = await _dir();
    await dir.create(recursive: true);
    final t = _clock();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}';
    final file = File('${dir.path}${Platform.pathSeparator}kahwti-$stamp.sqlite');
    if (await file.exists()) await file.delete();
    await _db.customStatement('VACUUM INTO ?', [file.path]);
    await _prune(dir);
    return file;
  }

  /// Newest first.
  Future<List<BackupInfo>> list() async {
    final dir = await _dir();
    if (!await dir.exists()) return [];
    final files = await dir.list().where((e) => e is File && _name.hasMatch(_baseName(e.path))).cast<File>().toList();
    files.sort((a, b) => _baseName(b.path).compareTo(_baseName(a.path)));
    final out = <BackupInfo>[];
    for (final f in files) {
      try {
        out.add(await _inspect(f));
      } catch (_) {
        // Unreadable file (copied half-way…): not offered.
      }
    }
    return out;
  }

  /// Replaces this POS's data with the backup's. Only on a POS that is not paired yet
  /// (the pairing screen): then the replacement code gives it the old POS's place.
  Future<BackupInfo> restore(File file) async {
    final info = await _inspect(file);
    await _attached(file, () async {
      final version = (await _db.customSelect('PRAGMA bak.user_version').getSingle()).data.values.first as int;
      if (version != _db.schemaVersion) {
        throw BackupException(
          tr('Cette sauvegarde vient d’une autre version de l’application. Mettez les deux à jour.'),
        );
      }
      await _db.transaction(() async {
        for (final table in _db.allTables) {
          final name = table.actualTableName;
          final mine = await _columns('main', name);
          final theirs = (await _columns('bak', name)).toSet();
          final cols = mine.where(theirs.contains).map((c) => '"$c"').join(', ');
          await _db.customStatement('DELETE FROM main."$name"');
          if (cols.isNotEmpty) {
            await _db.customStatement('INSERT INTO main."$name" ($cols) SELECT $cols FROM bak."$name"');
          }
        }
      });
    });
    // Every screen reading the database refreshes.
    _db.markTablesUpdated(_db.allTables);
    return info;
  }

  Future<BackupInfo> _inspect(File file) async {
    final m = _name.firstMatch(_baseName(file.path))!;
    final d = m.group(1)!, h = m.group(2)!;
    final createdAt = DateTime(
      int.parse(d.substring(0, 4)),
      int.parse(d.substring(4, 6)),
      int.parse(d.substring(6, 8)),
      int.parse(h.substring(0, 2)),
      int.parse(h.substring(2, 4)),
      int.parse(h.substring(4, 6)),
    );
    return _attached(file, () async {
      final identity =
          await _db.customSelect("SELECT value FROM bak.kv_entries WHERE key = 'device_identity'").getSingleOrNull();
      final id = identity == null ? null : jsonDecode(identity.read<String>('value')) as Map<String, dynamic>;
      final pending =
          await _db.customSelect('SELECT count(*) AS n FROM bak.outbox_events WHERE rejected_code IS NULL').getSingle();
      final orders = await _db.customSelect('SELECT count(*) AS n FROM bak.orders').getSingle();
      return BackupInfo(
        file: file,
        createdAt: createdAt,
        deviceCode: id?['deviceCode'] as String?,
        deviceName: id?['name'] as String?,
        pendingEvents: pending.read<int>('n'),
        orders: orders.read<int>('n'),
      );
    });
  }

  Future<List<String>> _columns(String schema, String table) async =>
      (await _db.customSelect('PRAGMA $schema.table_info("$table")').get()).map((r) => r.read<String>('name')).toList();

  /// ATTACH can't happen inside a transaction; always detached after.
  Future<T> _attached<T>(File file, Future<T> Function() body) async {
    await _db.customStatement('ATTACH DATABASE ? AS bak', [file.path]);
    try {
      return await body();
    } finally {
      await _db.customStatement('DETACH DATABASE bak');
    }
  }

  Future<void> _prune(Directory dir) async {
    final files = await dir.list().where((e) => e is File && _name.hasMatch(_baseName(e.path))).cast<File>().toList();
    files.sort((a, b) => _baseName(b.path).compareTo(_baseName(a.path)));
    for (final old in files.skip(keep)) {
      await old.delete();
    }
  }

  static String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;
}

final backupServiceProvider = Provider<BackupService>(
  (ref) => BackupService(ref.watch(databaseProvider), BackupService.defaultDirectory),
);

/// While the POS is paired: a backup 1 minute after start, then every 30 minutes.
final backupSchedulerProvider = Provider<void>((ref) {
  if (ref.watch(deviceIdentityProvider).value == null) return;
  final service = ref.watch(backupServiceProvider);
  Future<void> run() async {
    try {
      await service.backupNow();
    } catch (e) {
      // Disk full, folder not writable…: the POS keeps working; the next try may succeed.
      debugPrint('Backup failed: $e');
    }
  }

  final first = Timer(const Duration(minutes: 1), run);
  final every = Timer.periodic(const Duration(minutes: 30), (_) => run());
  ref.onDispose(() {
    first.cancel();
    every.cancel();
  });
});
