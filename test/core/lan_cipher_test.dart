import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cafe/core/lan/lan_auth.dart';

void main() {
  const order = '{"action":"add_product","productId":"p1","tableId":"table-4","staffId":"staff-ahmed"}';
  final ctx = LanContext.request('/hub/command', 'tab-1', 1764000000000);

  test('a sealed message reads back only with the same café key and the same context', () async {
    final sealed = await LanCipher('cafe-key').seal(order, context: ctx);
    expect(sealed, startsWith('k1.'));
    // Nothing of the order is visible on the Wi-Fi.
    for (final word in ['add_product', 'table-4', 'staff-ahmed', 'p1']) {
      expect(sealed.contains(word), isFalse, reason: word);
    }
    expect(await LanCipher('cafe-key').open(sealed, context: ctx), order);

    // Another café's key, or the same message used somewhere else: refused.
    await expectLater(LanCipher('other-cafe').open(sealed, context: ctx), throwsA(isA<LanCipherException>()));
    for (final other in [
      LanContext.response('/hub/command', 'tab-1', 1764000000000), // an answer passed off as a command
      LanContext.request('/hub/command', 'tab-2', 1764000000000), // another tablet
      LanContext.request('/hub/command', 'tab-1', 1764000000001), // another moment
    ]) {
      await expectLater(LanCipher('cafe-key').open(sealed, context: other), throwsA(isA<LanCipherException>()));
    }
  });

  test('a changed message is refused; plain text is refused; the same order never looks the same twice', () async {
    final cipher = LanCipher('cafe-key');
    final sealed = await cipher.seal(order, context: ctx);
    final i = sealed.length ~/ 2;
    final tampered = sealed.replaceRange(i, i + 1, sealed[i] == 'A' ? 'B' : 'A');
    await expectLater(cipher.open(tampered, context: ctx), throwsA(isA<LanCipherException>()));
    await expectLater(cipher.open(order, context: ctx), throwsA(isA<LanCipherException>()));
    expect(await cipher.seal(order, context: ctx), isNot(sealed)); // random nonce each time
  });
}
