import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cafe/core/i18n/ar.dart';
import 'package:pos_cafe/core/i18n/i18n.dart';

/// Every text of the POS screens has its Arabic version, with the same {placeholders}.
void main() {
  tearDown(() => I18n.current = AppLanguage.fr);

  String unescape(String s) => s.replaceAll(r"\'", "'").replaceAll(r'\n', '\n');

  test('every tr(…) text has an Arabic translation with the same placeholders', () {
    final call = RegExp(r"""\btr\(\s*'((?:[^'\\n]|\.)*)'""");
    final missing = <String>{};
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart') || f.path.endsWith('.g.dart') || f.path.endsWith('ar.dart')) continue;
      for (final m in call.allMatches(f.readAsStringSync())) {
        final key = unescape(m.group(1)!);
        final ar = arabic[key];
        if (ar == null) {
          missing.add('${f.path}: $key');
          continue;
        }
        final vars = RegExp(r'\{(\w+)\}');
        expect(
          vars.allMatches(ar).map((v) => v.group(1)).toSet(),
          vars.allMatches(key).map((v) => v.group(1)).toSet(),
          reason: 'placeholders of "$key"',
        );
      }
    }
    expect(missing, isEmpty, reason: 'texts without Arabic');
  });

  test('tr: French by default, Arabic when chosen, placeholders filled, unknown text kept', () {
    expect(tr('Encaisser {amount}', {'amount': '3.500 DT'}), 'Encaisser 3.500 DT');
    I18n.current = AppLanguage.ar;
    expect(tr('Encaisser {amount}', {'amount': '3.500 DT'}), 'تحصيل 3.500 DT');
    expect(tr('Texte inconnu'), 'Texte inconnu');
    // Printed documents stay in French.
    expect(inFrench(() => tr('Offert')), 'Offert');
    expect(tr('Offert'), 'مجاني');
  });
}
