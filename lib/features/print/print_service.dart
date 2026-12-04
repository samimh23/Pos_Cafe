import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/db/app_database.dart';
import '../../core/menu/modifiers.dart';
import '../../core/money/money.dart';
import '../../core/loyalty/receipt_code.dart';
import '../../core/money/order_totals.dart';
import '../../core/print/business_info.dart';
import '../../core/print/documents.dart';
import '../../core/print/printers.dart';
import '../../core/print/windows_printer.dart';
import '../../core/sync/outbox_repository.dart';
import '../../core/sync/sync_event_types.dart';
import '../cash/data/cash_repository.dart';
import '../order/data/discounts.dart';
import '../order/data/order_repository.dart' show amountsOf;
import '../../core/i18n/i18n.dart';

/// What was sent where by "Envoyer".
class SendResult {
  /// station → number of items printed there.
  final Map<String, int> printed;
  const SendResult(this.printed);
  int get total => printed.values.fold(0, (a, b) => a + b);

  /// "Envoyé : 2 au bar, 1 en cuisine"
  String get message {
    if (printed.isEmpty) return tr('Rien de nouveau à envoyer.');
    final parts = [
      if (printed['bar'] != null) '${printed['bar']} au bar',
      if (printed['kitchen'] != null) '${printed['kitchen']} en cuisine',
    ];
    return parts.isEmpty ? tr('Envoyé.') : tr('Envoyé : {stations}', {'stations': parts.join(', ')});
  }
}

/// What the order screen can print. On the main POS (or a POS alone) it prints
/// here; on a tablet it asks the main POS, which has the printers.
abstract interface class PrintActions {
  /// Sends the new items of a ticket to the bar / kitchen printers.
  Future<SendResult> sendOrder(String orderId);
  Future<void> printBill(String orderId);
  Future<void> printReceipt(String orderId);

  /// "ANNULÉ" slip at the bar/kitchen for items taken back after "Envoyer":
  /// [items] = (line id, quantity cancelled).
  Future<void> printCancellation(String orderId, {required List<(String, int)> items, required String reason});
}

/// Prints on the printers set on this POS (⋮ → Imprimantes).
class PrintService implements PrintActions {
  PrintService(
    this._db,
    this._outbox, {
    PrinterTransport transport = const AutoPrinterTransport(),
    String? Function()? staffId,
    DateTime Function()? clock,
    ReceiptSigner? loyalty,
  }) : _loyalty = loyalty,
       _transport = transport,
       _staffId = staffId ?? (() => null),
       _now = clock ?? DateTime.now;

  final AppDatabase _db;
  final OutboxRepository _outbox;
  final PrinterTransport _transport;
  final String? Function() _staffId;
  final DateTime Function() _now;
  final ReceiptSigner? _loyalty;

  /// The signed loyalty QR of a paid ticket, when the café's program is on.
  Future<String?> loyaltyUrl(String orderId) async {
    final business = await _business();
    if (_loyalty == null || business == null || !business.loyaltyEnabled) return null;
    final order = await _order(orderId);
    if (order.receiptNumber == null || order.status != 'paid') return null;
    final lines = await _lines(orderId);
    final code = await _loyalty.code(
      orderId: orderId,
      receiptNumber: order.receiptNumber!,
      total: OrderTotals.of(lines.map(amountsOf)).total,
      at: order.closedAt ?? _now(),
    );
    return code == null ? null : ReceiptSigner.url(code);
  }

  Future<PrinterSettings> settings() async => PrinterSettings.decode(await _db.getKv(PrinterSettings.kvKey));
  Future<void> saveSettings(PrinterSettings s) => _db.setKv(PrinterSettings.kvKey, s.encode());
  Future<BusinessInfo?> _business() async => BusinessInfo.decode(await _db.getKv(BusinessInfo.kvKey));

  Future<String?> _staffName() async {
    final id = _staffId();
    if (id == null) return null;
    return (await (_db.select(_db.staffMembers)..where((s) => s.id.equals(id))).getSingleOrNull())?.name;
  }

  PrintLine _line(OrderLineRow l) => PrintLine(
    qty: l.qty,
    name: l.name,
    modifiers: [for (final m in parseChosenModifiers(l.modifiersJson)) m.name],
    total: lineGross(amountsOf(l)),
    discountText:
        l.discountType == null
            ? null
            // Printed: always in French.
            : inFrench(
              () => '${discountLabel(l.discountType, l.discountValue)} (${DiscountReasons.label(l.discountReason)})',
            ),
    discount: lineDiscount(amountsOf(l)),
  );

  Future<OrderRow> _order(String id) async {
    final o = await (_db.select(_db.orders)..where((o) => o.id.equals(id))).getSingleOrNull();
    if (o == null) throw PrintException(tr('Ticket introuvable.'));
    return o;
  }

  Future<List<OrderLineRow>> _lines(String orderId) =>
      (_db.select(_db.orderLines)
            ..where((l) => l.orderId.equals(orderId) & l.voided.equals(false))
            ..orderBy([(l) => OrderingTerm.asc(l.createdAt)]))
          .get();

  Future<PrinterConfig> _receiptPrinter() async {
    final p = (await settings()).receipt;
    if (p == null) throw PrintException(tr('Aucune imprimante de tickets. Configurez-la : ⋮ → Imprimantes.'));
    return p;
  }

  // ── Bar / kitchen ────────────────────────────────────────

  /// New items (not sent yet) → one ticket per station. A station whose printer
  /// fails keeps its items unsent, so "Envoyer" can be tapped again.
  @override
  Future<SendResult> sendOrder(String orderId) async {
    final order = await _order(orderId);
    final s = await settings();
    final unsent = (await _lines(orderId)).where((l) => l.sentAt == null).toList();
    final printed = <String, int>{};
    final staff = await _staffName();
    final now = _now();
    final failures = <String>[];

    for (final station in ['bar', 'kitchen', 'none']) {
      final group =
          unsent
              .where(
                (l) => (l.station == station) || (station == 'none' && l.station != 'bar' && l.station != 'kitchen'),
              )
              .toList();
      if (group.isEmpty) continue;
      if (station != 'none') {
        final printer = s.forStation(station);
        if (printer == null) {
          throw PrintException(tr('Aucune imprimante pour le bar ou la cuisine. Configurez-la : ⋮ → Imprimantes.'));
        }
        try {
          await _transport.send(
            printer,
            stationDocument(
              width: printer.width,
              station: station,
              at: now,
              table: order.tableLabel,
              staff: staff,
              lines: [for (final l in group) _line(l)],
            ),
          );
          printed[station] = group.fold(0, (sum, l) => sum + l.qty);
        } on PrintException catch (e) {
          failures.add(e.message);
          continue; // stays unsent
        }
      }
      // Items with no station (e.g. a croissant from the counter) are just marked as sent.
      final ids = [for (final l in group) l.id];
      await _db.transaction(() async {
        await (_db.update(_db.orderLines)..where((l) => l.id.isIn(ids))).write(OrderLinesCompanion(sentAt: Value(now)));
        await _outbox.record(
          staffId: _staffId(),
          type: EventTypes.orderSent,
          entityId: orderId,
          payload: {'station': station, 'lineIds': ids},
        );
      });
    }
    if (failures.isNotEmpty) throw PrintException(failures.join('\n'));
    return SendResult(printed);
  }

  @override
  Future<void> printCancellation(String orderId, {required List<(String, int)> items, required String reason}) async {
    final order = await _order(orderId);
    final s = await settings();
    final staff = await _staffName();
    final all = await (_db.select(_db.orderLines)..where((l) => l.orderId.equals(orderId))).get();
    final byId = {for (final l in all) l.id: l};
    for (final station in ['bar', 'kitchen']) {
      final group = [
        for (final (id, qty) in items)
          if (byId[id]?.station == station && byId[id]?.sentAt != null) (byId[id]!, qty),
      ];
      if (group.isEmpty) continue;
      final printer = s.forStation(station);
      if (printer == null) throw PrintException(tr('Aucune imprimante pour le bar ou la cuisine.'));
      await _transport.send(
        printer,
        stationDocument(
          width: printer.width,
          station: station,
          at: _now(),
          table: order.tableLabel,
          staff: staff,
          cancelledBecause: inFrench(() => CancelReasons.label(reason)),
          lines: [
            for (final (l, qty) in group)
              PrintLine(
                qty: qty,
                name: l.name,
                modifiers: [for (final m in parseChosenModifiers(l.modifiersJson)) m.name],
                total: Money.zero,
              ),
          ],
        ),
      );
    }
  }

  // ── Customer documents ───────────────────────────────────

  @override
  Future<void> printBill(String orderId) async {
    final printer = await _receiptPrinter();
    final order = await _order(orderId);
    final lines = await _lines(orderId);
    final paid = (await (_db.select(_db.payments)..where((p) => p.orderId.equals(orderId))).get()).fold(
      Money.zero,
      (sum, p) => sum + Money(p.amount),
    );
    await _transport.send(
      printer,
      billDocument(
        width: printer.width,
        business: await _business(),
        at: _now(),
        table: order.tableLabel,
        staff: await _staffName(),
        lines: [for (final l in lines) _line(l)],
        total: OrderTotals.of(lines.map(amountsOf)).total,
        paid: paid,
      ),
    );
  }

  @override
  Future<void> printReceipt(String orderId) async {
    final printer = await _receiptPrinter();
    final order = await _order(orderId);
    if (order.receiptNumber == null) throw PrintException(tr('Ce ticket n’est pas encore payé.'));
    final lines = await _lines(orderId);
    final totals = OrderTotals.of(lines.map(amountsOf));
    final payments = await (_db.select(_db.payments)..where((p) => p.orderId.equals(orderId))).get();
    final loyaltyUrl = await this.loyaltyUrl(orderId);
    await _transport.send(
      printer,
      receiptDocument(
        loyaltyUrl: loyaltyUrl,
        width: printer.width,
        business: await _business(),
        receiptNumber: order.receiptNumber!,
        at: order.closedAt ?? _now(),
        table: order.tableLabel,
        staff: await _staffName(),
        lines: [for (final l in lines) _line(l)],
        total: totals.total,
        vat: totals.vat,
        payments: [
          for (final p in payments)
            PrintPayment(
              method: p.method,
              amount: Money(p.amount),
              tendered: Money(p.tendered),
              change: Money(p.changeGiven),
            ),
        ],
      ),
    );
  }

  /// The refund slip of a refunded ticket.
  Future<void> printRefund(String orderId) async {
    final printer = await _receiptPrinter();
    final order = await _order(orderId);
    if (order.status != 'refunded') throw PrintException(tr('Ce ticket n’a pas été remboursé.'));
    final lines = await _lines(orderId);
    final refunds =
        await (_db.select(_db.payments)
          ..where((p) => p.orderId.equals(orderId) & p.amount.isSmallerThanValue(0))).get();
    final event =
        await (_db.select(_db.outboxEvents)
              ..where((e) => e.entityId.equals(orderId) & e.type.equals(EventTypes.orderRefunded))
              ..limit(1))
            .getSingleOrNull();
    final reason =
        event == null ? '' : inFrench(() => CancelReasons.label(jsonDecode(event.payloadJson)['reason'] as String?));
    final names = {for (final s in await _db.select(_db.staffMembers).get()) s.id: s.name};
    await _transport.send(
      printer,
      refundDocument(
        width: printer.width,
        business: await _business(),
        receiptNumber: order.receiptNumber ?? '',
        at: order.refundedAt ?? _now(),
        staff: names[event?.staffId] ?? await _staffName(),
        approvedBy: names[event?.approvedBy],
        reason: reason,
        lines: [for (final l in lines) _line(l)],
        refunds: [
          for (final r in refunds)
            PrintPayment(method: r.method, amount: Money(-r.amount), tendered: Money.zero, change: Money.zero),
        ],
      ),
    );
  }

  // ── Cash and test ────────────────────────────────────────

  Future<void> printCashReport(CashClosing c, {required String drawer}) async {
    final printer = await _receiptPrinter();
    final s = c.summary;
    await _transport.send(
      printer,
      cashReportDocument(
        width: printer.width,
        business: await _business(),
        drawer: drawer,
        openedAt: s.openedAt,
        openedBy: s.openedBy,
        closedAt: c.closedAt,
        closedBy: c.closedBy,
        openingFloat: s.openingFloat,
        cashSales: s.cashSales,
        cashIn: s.cashIn,
        cashOut: s.cashOut,
        expected: s.expectedCash,
        counted: c.counted,
        cardSales: s.cardSales,
        tickets: s.ticketCount,
        discounts: s.discounts,
        refunds: s.refunds,
        note: c.note,
      ),
    );
  }

  Future<void> printTest(PrinterConfig printer) =>
      _transport.send(printer, testDocument(width: printer.width, label: printer.label));
}
