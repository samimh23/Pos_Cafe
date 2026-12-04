import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cafe/app/app.dart';
import 'package:pos_cafe/core/db/app_database.dart';
import 'package:pos_cafe/core/device/secret_store.dart';
import 'package:pos_cafe/core/i18n/i18n.dart';
import 'package:pos_cafe/core/providers.dart';

import '../fakes.dart';

/// A server who reads Arabic: one tap and the whole POS is in Arabic, right to left,
/// and it stays in Arabic after a restart.
void main() {
  tearDown(() => I18n.current = AppLanguage.fr);

  testWidgets('switch to Arabic: texts, right-to-left, saved on the device', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final db = AppDatabase(DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    addTearDown(() => tester.runAsync(db.close));

    Future<void> start() async {
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          overrides: [
            databaseProvider.overrideWithValue(db),
            secretStoreProvider.overrideWithValue(MemorySecretStore()),
            posApiProvider.overrideWithValue(FakePosApi()),
          ],
          child: const PosCafeApp(),
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await start();
    expect(find.text('Associer cette caisse'), findsOneWidget);
    expect(Directionality.of(tester.element(find.text('Associer'))), TextDirection.ltr);

    await tester.tap(find.byKey(const Key('language-switch')));
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('ربط هذا الصندوق'), findsOneWidget);
    expect(find.text('Associer cette caisse'), findsNothing);
    expect(Directionality.of(tester.element(find.text('ربط'))), TextDirection.rtl);
    // The button now offers French back.
    expect(find.text('Français'), findsOneWidget);
    expect(await tester.runAsync(() => db.getKv('language')), 'ar');

    // Restart: still in Arabic.
    I18n.current = AppLanguage.fr;
    await start();
    expect(find.text('ربط هذا الصندوق'), findsOneWidget);
  });
}
