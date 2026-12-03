import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cafe/core/api/pos_api.dart';
import 'package:pos_cafe/core/db/app_database.dart';
import 'package:pos_cafe/core/device/device_repository.dart';
import 'package:pos_cafe/core/menu/happy_hours.dart';
import 'package:pos_cafe/core/menu/product_images.dart';
import 'package:pos_cafe/core/money/money.dart';
import 'package:pos_cafe/core/money/order_totals.dart';
import 'package:pos_cafe/core/sync/outbox_repository.dart';
import 'package:pos_cafe/core/sync/sync_engine.dart';
import 'package:pos_cafe/features/order/data/order_repository.dart';

import '../fakes.dart';

/// Happy hours lower the price by themselves at the right time; photos come down once and work offline.
void main() {
  late AppDatabase db;
  late FakePosApi api;
  late OutboxRepository outbox;
  // Wednesday 3 December 2026.
  var clock = DateTime(2026, 12, 2, 15, 30);

  const hot = 'cat-hot', cold = 'cat-cold';
  final express = ProductRow(
    id: 'p-express',
    categoryId: hot,
    name: 'Express',
    price: 1500,
    vatRateBp: 1900,
    station: 'bar',
    modifierGroupsJson: '[]',
    available: true,
    sortOrder: 0,
  );
  final citronnade = ProductRow(
    id: 'p-citron',
    categoryId: cold,
    name: 'Citronnade',
    price: 3000,
    vatRateBp: 1900,
    station: 'bar',
    modifierGroupsJson: '[]',
    available: true,
    sortOrder: 0,
  );

  Map<String, dynamic> rule({
    String id = 'hh1',
    int bp = 2000,
    List<int> days = const [1, 2, 3, 4, 5],
    List<String> cats = const [hot],
    bool active = true,
  }) => {
    'id': id,
    'name': 'Après-midi',
    'days': days,
    'startMinute': 15 * 60,
    'endMinute': 17 * 60,
    'discountBp': bp,
    'categoryIds': cats,
    'active': active,
    'deleted': false,
  };

  Future<void> pull() =>
      SyncEngine(
        db,
        api,
        outbox,
        const DeviceIdentity(
          deviceId: 'dev-1',
          deviceCode: 'T1',
          role: 'hub',
          tenantId: 't',
          branchId: 'b',
          name: 'Caisse',
        ),
      ).pullMenu();

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    api = FakePosApi();
    outbox = OutboxRepository(db);
    clock = DateTime(2026, 12, 2, 15, 30);
    for (final p in [express, citronnade]) {
      await db.into(db.products).insert(p.toCompanion(false));
    }
  });
  tearDown(() => db.close());

  test('rule: right day, start included, end excluded, category or whole menu; the bigger discount wins', () {
    final r = HappyHourRule.fromRow(
      HappyHourRow(
        id: 'h',
        name: 'x',
        daysJson: '[1,3]',
        startMinute: 900,
        endMinute: 1020,
        discountBp: 2000,
        categoryIdsJson: '["$hot"]',
        active: true,
      ),
    );
    expect(r.appliesTo(hot, DateTime(2026, 12, 2, 15, 0)), isTrue); // Wednesday 15:00
    expect(r.appliesTo(hot, DateTime(2026, 12, 2, 16, 59)), isTrue);
    expect(r.appliesTo(hot, DateTime(2026, 12, 2, 17, 0)), isFalse);
    expect(r.appliesTo(hot, DateTime(2026, 12, 1, 15, 30)), isFalse); // Tuesday
    expect(r.appliesTo(cold, DateTime(2026, 12, 2, 15, 30)), isFalse);
    expect(r.label, '-20 %');
    const all = HappyHourRule(id: 'a', name: 'Tout', days: {3}, startMinute: 900, endMinute: 960, discountBp: 1250);
    expect(all.appliesTo(cold, DateTime(2026, 12, 2, 15, 30)), isTrue);
    expect(all.label, '-12,5 %');
    expect(bestHappyHour([r, all], hot, DateTime(2026, 12, 2, 15, 30))?.id, 'h');
    expect(bestHappyHour([r, all], hot, DateTime(2026, 12, 2, 16, 30))?.id, 'h');
    expect(bestHappyHour([r, all], cold, DateTime(2026, 12, 2, 16, 30)), isNull);
  });

  test('pull: live happy hours kept, turned off or deleted ones removed', () async {
    api.happyHours = [rule(), rule(id: 'hh2', cats: [])];
    await pull();
    expect((await db.select(db.happyHours).get()).map((h) => h.id), ['hh1', 'hh2']);
    api.changedHappyHours = [
      rule(active: false),
      {...rule(id: 'hh2'), 'deleted': true},
    ];
    await pull();
    expect(await db.select(db.happyHours).get(), isEmpty);
  });

  test('during a happy hour the line is discounted and the cloud is told; outside, full price', () async {
    api.happyHours = [rule()];
    await pull();
    final orders = OrderRepository(db, outbox, clock: () => clock);

    await orders.addProduct(express);
    await orders.addProduct(express); // same happy-hour line, qty 2
    await orders.addProduct(citronnade); // cold drinks: not in the happy hour
    var lines = await db.select(db.orderLines).get();
    final hh = lines.singleWhere((l) => l.productId == express.id);
    expect(
      (hh.qty, hh.discountType, hh.discountValue, hh.discountReason),
      (2, DiscountType.percent, 2000, happyHourReason),
    );
    expect(lines.singleWhere((l) => l.productId == citronnade.id).discountType, isNull);
    // 2 × 1.500 at -20 % = 2.400, + 3.000.
    expect(OrderTotals.of(lines.map(amountsOf)).total, Money(5400));
    // The tables screen shows the same total.
    expect((await orders.watchOpenTickets().first).single.total, Money(5400));

    final events = await outbox.pending();
    final discounted = events.where((e) => e.type == 'order.item_discounted').toList();
    expect(discounted, hasLength(1));
    final payload = jsonDecode(discounted.single.payloadJson) as Map<String, dynamic>;
    expect(payload, {
      'reason': 'happy_hour',
      'lines': [
        {'lineId': hh.id, 'type': 'percent', 'value': 2000},
      ],
    });
    expect(discounted.single.approvedBy, isNull);

    // "+" on the happy-hour line while it runs: same line.
    await orders.setQty(hh.id, 3);
    expect((await db.select(db.orderLines).get()).where((l) => l.productId == express.id).single.qty, 3);

    // 17:00: the happy hour is over. A new express is at full price, on a new line.
    clock = DateTime(2026, 12, 2, 17, 0);
    await orders.addProduct(express);
    lines = (await db.select(db.orderLines).get()).where((l) => l.productId == express.id).toList();
    expect(lines.map((l) => (l.qty, l.discountReason)), unorderedEquals([(3, happyHourReason), (1, null)]));
    // And "+" on the old happy-hour line now adds a full-price line, the discount doesn't grow.
    await orders.setQty(hh.id, 4);
    expect(
      (await db.select(db.orderLines).get())
          .where((l) => l.productId == express.id && l.discountReason == null)
          .map((l) => l.qty)
          .fold(0, (a, b) => a + b),
      2,
    );
  });

  test('photos: downloaded once after a sync, removed when no longer used, failures retried', () async {
    final dir = await Directory.systemTemp.createTemp('kahwti-photos');
    addTearDown(() => dir.delete(recursive: true));
    final images = ProductImages(db, api, () async => dir);
    await (db.update(db.products)
      ..where((t) => t.id.equals(express.id))).write(const ProductsCompanion(imageId: Value('img-1')));
    await (db.update(db.products)
      ..where((t) => t.id.equals(citronnade.id))).write(const ProductsCompanion(imageId: Value('img-2')));
    api.images = {
      'img-1': Uint8List.fromList([1, 2, 3]),
    }; // img-2 not on the server (yet)

    expect(await images.refresh(), {'img-1'});
    expect(await File('${dir.path}${Platform.pathSeparator}img-1').readAsBytes(), [1, 2, 3]);
    expect(api.imageCalls, 2);

    api.images['img-2'] = Uint8List.fromList([9]);
    expect(await images.refresh(), {'img-1', 'img-2'});
    expect(api.imageCalls, 3, reason: 'img-1 is not downloaded again');

    // The owner removed the express photo.
    await (db.update(db.products)
      ..where((t) => t.id.equals(express.id))).write(const ProductsCompanion(imageId: Value(null)));
    expect(await images.refresh(), {'img-2'});

    // Offline: nothing breaks, nothing lost.
    api.failWith = const ApiException('NETWORK', 'offline');
    await (db.update(db.products)
      ..where((t) => t.id.equals(express.id))).write(const ProductsCompanion(imageId: Value('img-3')));
    expect(await images.refresh(), {'img-2'});
  });
}
