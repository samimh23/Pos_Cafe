import 'dart:convert';

import 'package:drift/drift.dart';

import '../api/pos_api.dart';
import '../db/app_database.dart';
import '../device/device_repository.dart';
import '../lan/lan_info.dart';
import '../print/business_info.dart';
import 'outbox_repository.dart';

class SyncResult {
  final int pushed;
  final int rejected;
  final int menuChanges;
  const SyncResult({this.pushed = 0, this.rejected = 0, this.menuChanges = 0});
}

/// Moves data between the local DB and the cloud. Never called by the UI directly —
/// the SyncController runs it in the background.
class SyncEngine {
  SyncEngine(this._db, this._api, this._outbox, this._identity);

  final AppDatabase _db;
  final PosApi _api;
  final OutboxRepository _outbox;
  final DeviceIdentity _identity;

  static const _cursorKey = 'pull_cursor';
  static const batchSize = 500;

  Future<SyncResult> syncNow() async {
    final push = await pushPending();
    final menu = await pullMenu();
    await refreshLan();
    return SyncResult(pushed: push.pushed, rejected: push.rejected, menuChanges: menu);
  }

  /// Hub address, LAN key and payment rights, kept locally so the café network
  /// keeps working when the internet is down.
  Future<void> refreshLan() async {
    try {
      final info = LanInfo.fromJson(await _api.lanInfo());
      await _db.setKv(LanInfo.kvKey, info.encode());
      // Receipt header/footer, kept locally so receipts print offline too.
      await _db.setKv(BusinessInfo.kvKey, jsonEncode(await _api.business()));
    } on ApiException catch (e) {
      if (e.isNetwork) rethrow; // offline: the sync status shows it
      // Older backend without the endpoint: keep working on our own.
    }
  }

  /// Sends the outbox in batches until it is empty.
  Future<SyncResult> pushPending() async {
    var pushed = 0, rejected = 0;
    while (true) {
      final batch = await _outbox.pending(limit: batchSize);
      if (batch.isEmpty) break;

      final res = await _api.push([for (final e in batch) _toJson(e)]);
      await _outbox.remove(res.accepted);
      await _outbox.markRejected(res.rejected);
      pushed += res.accepted.length;
      rejected += res.rejected.length;

      if (batch.length < batchSize) break;
    }
    return SyncResult(pushed: pushed, rejected: rejected);
  }

  /// Gets menu changes since the last cursor and saves them locally.
  /// Items the owner deleted come with `deleted: true` and are removed here.
  /// (Past orders keep their own copy of name and price, so they are not affected.)
  Future<int> pullMenu() async {
    final res = await _api.pull(await _db.getKv(_cursorKey));
    bool isDeleted(Map<String, dynamic> row) => row['deleted'] == true;

    await _db.transaction(() async {
      await _db.batch((b) {
        final goneProducts = [
          for (final p in res.products)
            if (isDeleted(p)) p['id'] as String,
        ];
        final goneCategories = [
          for (final c in res.categories)
            if (isDeleted(c)) c['id'] as String,
        ];
        if (goneProducts.isNotEmpty) b.deleteWhere(_db.products, (t) => t.id.isIn(goneProducts));

        // Happy hours: deleted or turned off → removed here (the POS only needs the live ones).
        final goneHours = [
          for (final h in res.happyHours)
            if (isDeleted(h) || h['active'] != true) h['id'] as String,
        ];
        if (goneHours.isNotEmpty) b.deleteWhere(_db.happyHours, (t) => t.id.isIn(goneHours));
        b.insertAllOnConflictUpdate(_db.happyHours, [
          for (final h in res.happyHours)
            if (!isDeleted(h) && h['active'] == true)
              HappyHoursCompanion.insert(
                id: h['id'],
                name: h['name'],
                daysJson: Value(jsonEncode(h['days'] ?? const [])),
                startMinute: h['startMinute'] as int,
                endMinute: h['endMinute'] as int,
                discountBp: h['discountBp'] as int,
                categoryIdsJson: Value(jsonEncode(h['categoryIds'] ?? const [])),
              ),
        ]);
        if (goneCategories.isNotEmpty) b.deleteWhere(_db.categories, (t) => t.id.isIn(goneCategories));

        // Staff: active → upsert, deactivated → remove (can no longer log in here).
        final goneStaff = [
          for (final st in res.staff)
            if (st['active'] != true) st['id'] as String,
        ];
        if (goneStaff.isNotEmpty) b.deleteWhere(_db.staffMembers, (t) => t.id.isIn(goneStaff));
        b.insertAllOnConflictUpdate(_db.staffMembers, [
          for (final st in res.staff)
            if (st['active'] == true)
              StaffMembersCompanion.insert(id: st['id'], name: st['name'], role: st['role'], pinHash: st['pinHash']),
        ]);

        // Rooms and tables: same rules as the menu.
        final goneAreas = [
          for (final a in res.areas)
            if (isDeleted(a)) a['id'] as String,
        ];
        final goneTables = [
          for (final t in res.tables)
            if (isDeleted(t)) t['id'] as String,
        ];
        if (goneTables.isNotEmpty) b.deleteWhere(_db.diningTables, (t) => t.id.isIn(goneTables));
        if (goneAreas.isNotEmpty) b.deleteWhere(_db.floorAreas, (t) => t.id.isIn(goneAreas));
        b.insertAllOnConflictUpdate(_db.floorAreas, [
          for (final a in res.areas)
            if (!isDeleted(a))
              FloorAreasCompanion.insert(id: a['id'], name: a['name'], sortOrder: Value((a['sortOrder'] as int?) ?? 0)),
        ]);
        b.insertAllOnConflictUpdate(_db.diningTables, [
          for (final t in res.tables)
            if (!isDeleted(t))
              DiningTablesCompanion.insert(
                id: t['id'],
                areaId: t['areaId'],
                name: t['name'],
                seats: Value((t['seats'] as int?) ?? 4),
                sortOrder: Value((t['sortOrder'] as int?) ?? 0),
              ),
        ]);

        b.insertAllOnConflictUpdate(_db.categories, [
          for (final c in res.categories)
            if (!isDeleted(c))
              CategoriesCompanion.insert(
                id: c['id'],
                name: c['name'],
                sortOrder: Value(c['sortOrder'] as int),
                color: Value(c['color'] as String?),
              ),
        ]);
        b.insertAllOnConflictUpdate(_db.products, [
          for (final p in res.products)
            if (!isDeleted(p))
              ProductsCompanion.insert(
                id: p['id'],
                categoryId: p['categoryId'],
                name: p['name'],
                price: p['price'] as int,
                vatRateBp: Value(p['vatRateBp'] as int),
                station: Value(p['station'] as String),
                modifierGroupsJson: Value(jsonEncode(p['modifierGroups'] ?? const [])),
                available: Value(p['available'] as bool),
                sortOrder: Value((p['sortOrder'] as int?) ?? 0),
                imageId: Value(p['imageId'] as String?),
              ),
        ]);
      });
      await _db.setKv(_cursorKey, res.cursor);
    });
    return res.categories.length +
        res.products.length +
        res.staff.length +
        res.areas.length +
        res.tables.length +
        res.happyHours.length;
  }

  Map<String, Object?> _toJson(OutboxRow e) => {
    'id': e.id,
    'type': e.type,
    'version': e.version,
    'branchId': _identity.branchId,
    'deviceId': _identity.deviceId,
    'staffId': e.staffId,
    'entityId': e.entityId,
    'deviceSeq': e.deviceSeq,
    'occurredAt': e.occurredAt.toUtc().toIso8601String(),
    'approvedBy': e.approvedBy,
    'payload': jsonDecode(e.payloadJson),
  };
}
