import 'dart:convert';

import '../db/app_database.dart';

/// Discount reason saved on a line lowered by a happy hour (no manager needed: the owner set it).
const happyHourReason = 'happy_hour';

/// A happy hour from the owner app, ready to check.
class HappyHourRule {
  final String id, name;
  final Set<int> days;
  final int startMinute, endMinute, discountBp;

  /// Empty = the whole menu.
  final Set<String> categoryIds;

  const HappyHourRule({
    required this.id,
    required this.name,
    required this.days,
    required this.startMinute,
    required this.endMinute,
    required this.discountBp,
    this.categoryIds = const {},
  });

  factory HappyHourRule.fromRow(HappyHourRow r) => HappyHourRule(
    id: r.id,
    name: r.name,
    days: {for (final d in jsonDecode(r.daysJson) as List) d as int},
    startMinute: r.startMinute,
    endMinute: r.endMinute,
    discountBp: r.discountBp,
    categoryIds: {for (final c in jsonDecode(r.categoryIdsJson) as List) c as String},
  );

  /// Running at [now] (the POS clock, set to café time) for a product of [categoryId]?
  bool appliesTo(String categoryId, DateTime now) {
    final minute = now.hour * 60 + now.minute;
    return days.contains(now.weekday) &&
        minute >= startMinute &&
        minute < endMinute &&
        (categoryIds.isEmpty || categoryIds.contains(categoryId));
  }

  /// "-20 %".
  String get label {
    final pct =
        discountBp % 100 == 0 ? '${discountBp ~/ 100}' : (discountBp / 100).toStringAsFixed(1).replaceAll('.', ',');
    return '-$pct %';
  }
}

/// The best happy hour running now for that category (two at once: the bigger discount wins).
HappyHourRule? bestHappyHour(Iterable<HappyHourRule> rules, String categoryId, DateTime now) {
  HappyHourRule? best;
  for (final r in rules) {
    if (r.appliesTo(categoryId, now) && (best == null || r.discountBp > best.discountBp)) best = r;
  }
  return best;
}
