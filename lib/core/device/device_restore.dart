import 'dart:convert';

import 'package:drift/drift.dart';

import '../api/pos_api.dart';
import '../db/app_database.dart';

/// What came back on a replacement POS.
class RestoreSummary {
  final int openOrders, openCashSessions, pendingEvents;

  /// Events of another device found in a restored backup: kept aside, never sent as this one.
  final int setAside;
  const RestoreSummary({this.openOrders = 0, this.openCashSessions = 0, this.pendingEvents = 0, this.setAside = 0});

  bool get isEmpty => openOrders == 0 && openCashSessions == 0 && pendingEvents == 0 && setAside == 0;
}

/// A broken or lost POS replaced by a new one with the same identity
/// (owner app → Caisses → « Remplacer »). Runs right after pairing:
///
/// 1. the counters continue after the old POS: event numbers (the server would
///    see a gap otherwise) and receipt numbers (no two tickets with the same number);
/// 2. a backup restored from ANOTHER device keeps its unsent events aside;
/// 3. a main POS gets back the tickets and cash drawers still open on the server.
class DeviceRestore {
  DeviceRestore(this._db, this._api);
  final AppDatabase _db;
  final PosApi _api;

  static const lastSeqKey = 'last_seq';
  static const receiptSeqKey = 'receipt_seq';

  Future<RestoreSummary> afterReplacement({
    required String deviceId,
    required bool isHub,
    required RestoreInfo info,
    required String? previousDeviceId,
  }) async {
    var setAside = 0;
    await _db.transaction(() async {
      if (previousDeviceId != null && previousDeviceId != deviceId) {
        setAside = await (_db.update(_db.outboxEvents)..where((t) => t.rejectedCode.isNull())).write(
          const OutboxEventsCompanion(rejectedCode: Value('OTHER_DEVICE_BACKUP')),
        );
      }
      await _atLeast(lastSeqKey, info.lastSeq);
      await _atLeast(receiptSeqKey, info.lastReceiptSeq);
    });
    final pending = await (_db.select(_db.outboxEvents)..where((t) => t.rejectedCode.isNull())).get();

    var orders = 0, sessions = 0;
    if (isHub) {
      try {
        final open = await _api.restore();
        (orders, sessions) = await importOpen(open);
      } on ApiException {
        // Offline: the tickets stay on the server; the owner can still see them there.
      }
    }
    return RestoreSummary(openOrders: orders, openCashSessions: sessions, pendingEvents: pending.length, setAside: setAside);
  }

  Future<void> _atLeast(String key, int value) async {
    final current = int.tryParse(await _db.getKv(key) ?? '') ?? 0;
    if (value > current) await _db.setKv(key, '$value');
  }

  /// Inserts what is not here yet (a restored backup may already have it). Returns (orders, cash sessions) added.
  Future<(int, int)> importOpen(Map<String, dynamic> data) => _db.transaction(() async {
    var orders = 0, sessions = 0;
    for (final o in ((data['openOrders'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
      final openedAt = DateTime.parse(o['openedAt'] as String);
      final orderId = o['id'] as String;
      if (await (_db.select(_db.orders)..where((t) => t.id.equals(orderId))).getSingleOrNull() != null) continue;
      await _db
          .into(_db.orders)
          .insert(
            OrdersCompanion.insert(
              id: o['id'] as String,
              type: Value(o['type'] as String? ?? 'takeaway'),
              tableId: Value(o['tableId'] as String?),
              tableLabel: Value(o['tableName'] as String?),
              openedAt: openedAt,
            ),
          );
      orders++;
      for (final l in ((o['lines'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        await _db
            .into(_db.orderLines)
            .insert(
              OrderLinesCompanion.insert(
                id: l['id'] as String,
                orderId: o['id'] as String,
                productId: l['productId'] as String,
                name: l['name'] as String,
                unitPrice: l['unitPrice'] as int,
                modifiersPrice: Value(l['modifiersPrice'] as int? ?? 0),
                modifiersJson: Value(jsonEncode(l['modifiers'] ?? const [])),
                qty: l['qty'] as int,
                vatRateBp: l['vatRateBp'] as int,
                voided: Value(l['voided'] as bool? ?? false),
                createdAt: openedAt,
                // Already made by the bar/kitchen before the old POS broke: don't print again.
                sentAt: Value(openedAt),
                discountType: Value(l['discountType'] as String?),
                discountValue: Value(l['discountValue'] as int? ?? 0),
                discountReason: Value(l['discountReason'] as String?),
                discountApprovedBy: Value(l['discountApprovedBy'] as String?),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
      for (final p in ((o['payments'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        await _db
            .into(_db.payments)
            .insert(
              PaymentsCompanion.insert(
                id: p['id'] as String,
                orderId: o['id'] as String,
                method: p['method'] as String,
                amount: p['amount'] as int,
                tendered: p['tendered'] as int? ?? 0,
                changeGiven: p['changeGiven'] as int? ?? 0,
                createdAt: DateTime.parse(p['createdAt'] as String),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
    }
    for (final s in ((data['openCashSessions'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
      final sessionId = s['id'] as String;
      if (await (_db.select(_db.cashSessions)..where((t) => t.id.equals(sessionId))).getSingleOrNull() != null) continue;
      await _db
          .into(_db.cashSessions)
          .insert(
            CashSessionsCompanion.insert(
              id: s['id'] as String,
              drawerId: s['drawerId'] as String,
              openedAt: DateTime.parse(s['openedAt'] as String),
              openedBy: Value(s['openedBy'] as String?),
              openingFloat: s['openingFloat'] as int,
            ),
          );
      sessions++;
      for (final m in ((s['movements'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        await _db
            .into(_db.cashMovements)
            .insert(
              CashMovementsCompanion.insert(
                id: m['id'] as String,
                sessionId: s['id'] as String,
                type: m['type'] as String,
                amount: m['amount'] as int,
                reason: m['reason'] as String,
                staffId: Value(m['staffId'] as String?),
                createdAt: DateTime.parse(m['createdAt'] as String),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      }
    }
    return (orders, sessions);
  });
}
