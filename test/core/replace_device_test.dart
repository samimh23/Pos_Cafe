import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cafe/core/backup/backup_service.dart';
import 'package:pos_cafe/core/db/app_database.dart';
import 'package:pos_cafe/core/device/device_repository.dart';
import 'package:pos_cafe/core/device/secret_store.dart';
import 'package:pos_cafe/core/sync/outbox_repository.dart';

import '../fakes.dart';

/// A POS breaks: its backups bring back the tickets not sent yet, and the replacement
/// code gives the new POS its place (same number, counters continue).
void main() {
  late Directory tmp;
  late AppDatabase oldPos;
  late AppDatabase newPos;
  late FakePosApi api;
  var clock = DateTime(2026, 12, 3, 9, 0, 0);

  // The old POS and the new one: two separate in-memory databases, on purpose.
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kahwti-backup-test');
    oldPos = AppDatabase(NativeDatabase.memory());
    newPos = AppDatabase(NativeDatabase.memory());
    api = FakePosApi();
    clock = DateTime(2026, 12, 3, 9, 0, 0);
  });
  tearDown(() async {
    await oldPos.close();
    await newPos.close();
    await tmp.delete(recursive: true);
  });

  BackupService backups(AppDatabase db, {int keep = 24}) => BackupService(db, () async => tmp, clock: () => clock, keep: keep);

  /// The old POS: paired as T1, 41 receipts printed, one ticket paid offline (2 events not sent).
  Future<void> oldPosDay() async {
    await oldPos.setKv(
      'device_identity',
      jsonEncode({'deviceId': 'dev-old', 'deviceCode': 'T1', 'role': 'hub', 'tenantId': 'tenant-1', 'branchId': 'branch-1', 'name': 'Comptoir'}),
    );
    await oldPos.setKv('receipt_seq', '41');
    await oldPos.setKv('last_seq', '120');
    await oldPos.into(oldPos.orders).insert(
      OrdersCompanion.insert(id: 'o-offline', openedAt: DateTime.utc(2026, 12, 3, 8), status: const Value('paid'), receiptNumber: const Value('T1-000041'), total: const Value(3900)),
    );
    final outbox = OutboxRepository(oldPos);
    // last_seq is 120: these are events 121 and 122, never sent.
    await outbox.record(type: 'order.opened', entityId: 'o-offline', payload: {});
    await outbox.record(type: 'order.closed', entityId: 'o-offline', payload: {'receiptNumber': 'T1-000041'});
  }

  test('backups: a consistent copy, listed newest first with what is inside, old ones removed', () async {
    await oldPosDay();
    final service = backups(oldPos, keep: 2);
    for (final h in [9, 10, 11]) {
      clock = DateTime(2026, 12, 3, h, 30);
      await service.backupNow();
    }
    final list = await service.list();
    expect(list.map((b) => b.createdAt.hour), [11, 10]);
    expect(list.first.deviceCode, 'T1');
    expect(list.first.deviceName, 'Comptoir');
    expect(list.first.pendingEvents, 2);
    expect(list.first.orders, 1);
  });

  test('restore on a new POS, then the replacement code: unsent tickets go out, counters continue', () async {
    await oldPosDay();
    final file = await backups(oldPos).backupNow();

    // New POS, not paired: restore the backup.
    final info = await backups(newPos).restore(file);
    expect(info.pendingEvents, 2);
    expect((await newPos.select(newPos.orders).get()).single.receiptNumber, 'T1-000041');

    // The server got events up to 120 and receipts up to 40 before the old POS broke.
    api.replaceCodes['REPL-ACE1'] = (deviceId: 'dev-old', deviceCode: 'T1', lastSeq: 120, lastReceiptSeq: 40);
    final secrets = MemorySecretStore();
    final repo = DeviceRepository(newPos, secrets, api);
    final identity = await repo.pair(code: 'REPL-ACE1', name: 'Nouveau PC');

    expect(identity.deviceId, 'dev-old');
    expect(identity.deviceCode, 'T1');
    expect(identity.name, 'Nouveau PC');
    expect(secrets.values[SecretKeys.deviceToken], 'secret-token-replaced');
    // The backup's counters are ahead of the server's: kept. Its 2 events are still to send.
    expect(await newPos.getKv('receipt_seq'), '41');
    expect(await newPos.getKv('last_seq'), '122');
    final pending = await OutboxRepository(newPos).pending();
    expect(pending.map((e) => e.deviceSeq), [121, 122]);
    expect(repo.lastRestore?.pendingEvents, 2);

    // The next event follows them.
    final next = await OutboxRepository(newPos).record(type: 'order.opened', entityId: 'o-next', payload: {});
    expect(next.deviceSeq, 123);
  });

  test('no backup: the counters continue after the server, and open tickets and drawers come back', () async {
    api.replaceCodes['REPL-ACE2'] = (deviceId: 'dev-old', deviceCode: 'T1', lastSeq: 300, lastReceiptSeq: 87);
    api.restoreData = {
      'openOrders': [
        {
          'id': 'o-table4',
          'type': 'table',
          'openedAt': '2026-12-03T09:15:00.000Z',
          'tableId': 'table-4',
          'tableName': 'T4',
          'lines': [
            {
              'id': 'l1',
              'productId': 'p1',
              'name': 'Cappuccino',
              'unitPrice': 3500,
              'modifiersPrice': 0,
              'modifiers': [],
              'qty': 2,
              'vatRateBp': 1900,
              'voided': false,
              'discountType': null,
              'discountValue': 0,
              'discountReason': null,
              'discountApprovedBy': null,
            },
          ],
          'payments': [
            {'id': 'pay1', 'method': 'card', 'amount': 3500, 'tendered': 3500, 'changeGiven': 0, 'createdAt': '2026-12-03T09:40:00.000Z'},
          ],
        },
      ],
      'openCashSessions': [
        {
          'id': 's1',
          'drawerId': 'dev-old',
          'openedAt': '2026-12-03T07:00:00.000Z',
          'openedBy': 'staff-ahmed',
          'openingFloat': 50000,
          'movements': [
            {'id': 'm1', 'type': 'out', 'amount': 5000, 'reason': 'Pain', 'staffId': 'staff-ahmed', 'createdAt': '2026-12-03T08:00:00.000Z'},
          ],
        },
      ],
    };
    final repo = DeviceRepository(newPos, MemorySecretStore(), api);
    await repo.pair(code: 'REPL-ACE2', name: 'Nouveau PC');

    expect(await newPos.getKv('last_seq'), '300');
    expect(await newPos.getKv('receipt_seq'), '87');
    final next = await OutboxRepository(newPos).record(type: 'order.opened', entityId: 'x', payload: {});
    expect(next.deviceSeq, 301);

    final order = (await newPos.select(newPos.orders).get()).single;
    expect((order.id, order.status, order.tableLabel, order.tableId), ('o-table4', 'open', 'T4', 'table-4'));
    final line = (await newPos.select(newPos.orderLines).get()).single;
    expect((line.name, line.qty), ('Cappuccino', 2));
    expect(line.sentAt, isNotNull, reason: 'already made at the bar: not printed again');
    expect((await newPos.select(newPos.payments).get()).single.amount, 3500);
    final session = (await newPos.select(newPos.cashSessions).get()).single;
    expect((session.status, session.openingFloat), ('open', 50000));
    expect((await newPos.select(newPos.cashMovements).get()).single.reason, 'Pain');
    expect(repo.lastRestore?.openOrders, 1);
    expect(repo.lastRestore?.openCashSessions, 1);

    // Pairing again with the same data does not duplicate anything.
    api.replaceCodes['REPL-ACE3'] = (deviceId: 'dev-old', deviceCode: 'T1', lastSeq: 301, lastReceiptSeq: 87);
    await repo.pair(code: 'REPL-ACE3', name: 'Nouveau PC');
    expect(await newPos.select(newPos.orders).get(), hasLength(1));
    expect(repo.lastRestore?.openOrders, 0);
  });

  test("a backup of ANOTHER POS: its unsent events are kept aside, never sent as this one", () async {
    await oldPosDay();
    final file = await backups(oldPos).backupNow();
    await backups(newPos).restore(file);

    api.replaceCodes['REPL-ACE4'] = (deviceId: 'dev-other', deviceCode: 'T2', lastSeq: 10, lastReceiptSeq: 5);
    final repo = DeviceRepository(newPos, MemorySecretStore(), api);
    await repo.pair(code: 'REPL-ACE4', name: 'Tablette');

    expect(await OutboxRepository(newPos).pending(), isEmpty);
    expect(repo.lastRestore?.setAside, 2);
  });

  test('a new device (not a replacement) restores nothing', () async {
    final repo = DeviceRepository(newPos, MemorySecretStore(), api);
    await repo.pair(code: 'ABCD-EFGH', name: 'Caisse');
    expect(repo.lastRestore, isNull);
    expect(await newPos.getKv('receipt_seq'), isNull);
  });
}
