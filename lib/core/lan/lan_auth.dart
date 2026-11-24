import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Requests between POS on the café Wi-Fi are signed with the café's LAN key
/// (HMAC-SHA256), so another phone on the same Wi-Fi can't send orders or payments.
///
/// Signed text: METHOD \n PATH \n DEVICE_ID \n TIMESTAMP_MS \n SHA256(BODY) (hex)
class LanSigner {
  LanSigner(this._lanKey);
  final String _lanKey;

  /// Tablets' clocks can be off a little; requests also carry a unique id, so a
  /// replayed request is ignored anyway.
  static const maxClockSkew = Duration(minutes: 10);

  Future<String> sign({
    required String method,
    required String path,
    required String deviceId,
    required int timestampMs,
    String body = '',
  }) async {
    final bodyHash = await Sha256().hash(utf8.encode(body));
    final text = '$method\n$path\n$deviceId\n$timestampMs\n${_hex(bodyHash.bytes)}';
    final mac = await Hmac.sha256().calculateMac(utf8.encode(text), secretKey: SecretKey(utf8.encode(_lanKey)));
    return base64Url.encode(mac.bytes).replaceAll('=', '');
  }

  Future<bool> verify({
    required String method,
    required String path,
    required String deviceId,
    required int timestampMs,
    required String signature,
    required DateTime now,
    String body = '',
  }) async {
    final skew = now.millisecondsSinceEpoch - timestampMs;
    if (skew.abs() > maxClockSkew.inMilliseconds) return false;
    final expected = await sign(method: method, path: path, deviceId: deviceId, timestampMs: timestampMs, body: body);
    return _constantTimeEquals(expected, signature);
  }

  static String _hex(List<int> bytes) => [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// Header names and the port of the Hub.
abstract final class HubProtocol {
  static const port = 7700;
  static const deviceHeader = 'x-kahwti-device';
  static const timestampHeader = 'x-kahwti-ts';
  static const signatureHeader = 'x-kahwti-sig';
}

/// Encrypts what tablets and the main POS say to each other on the café Wi-Fi
/// (AES-256-GCM, the cipher of HTTPS). Someone else on the Wi-Fi can't read orders,
/// tables or staff names, and can't change a message without it being refused.
///
/// The key is derived from the café's LAN key (HKDF-SHA256), which only POS paired
/// to this café receive from the cloud. Each message is bound to a [context]
/// (direction, endpoint, tablet, time): a captured message can't be replayed
/// elsewhere — e.g. an answer can't be passed off as a command.
///
/// Sealed text: "k1." + base64url(nonce 12 bytes | ciphertext | tag 16 bytes).
class LanCipher {
  LanCipher(String lanKey) : _key = _keys.putIfAbsent(lanKey, () => _derive(lanKey));

  static const prefix = 'k1.';
  static final _algo = AesGcm.with256bits();
  static final _keys = <String, Future<SecretKey>>{};
  final Future<SecretKey> _key;

  static Future<SecretKey> _derive(String lanKey) => Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: SecretKey(utf8.encode(lanKey)),
    nonce: utf8.encode('kahwti-lan'),
    info: utf8.encode('aes-256-gcm v1'),
  );

  static bool isSealed(String text) => text.startsWith(prefix);

  Future<String> seal(String plain, {required String context}) async {
    final box = await _algo.encrypt(
      utf8.encode(plain),
      secretKey: await _key,
      nonce: _algo.newNonce(), // random 96-bit nonce per message
      aad: utf8.encode(context),
    );
    return '$prefix${base64Url.encode(box.concatenation()).replaceAll('=', '')}';
  }

  /// The plain text, or [LanCipherException] if it isn't sealed with this café's key
  /// for this exact [context] (or was changed on the way).
  Future<String> open(String sealed, {required String context}) async {
    if (!isSealed(sealed)) throw const LanCipherException('message non chiffré');
    try {
      final data = base64Url.decode(base64Url.normalize(sealed.substring(prefix.length)));
      final box = SecretBox.fromConcatenation(data, nonceLength: 12, macLength: 16);
      return utf8.decode(await _algo.decrypt(box, secretKey: await _key, aad: utf8.encode(context)));
    } on LanCipherException {
      rethrow;
    } catch (_) {
      throw const LanCipherException('message illisible ou modifié');
    }
  }
}

class LanCipherException implements Exception {
  const LanCipherException(this.message);
  final String message;
  @override
  String toString() => 'LanCipherException: $message';
}

/// What each sealed message is bound to (both sides build the same text).
abstract final class LanContext {
  static String request(String path, String deviceId, int ts) => 'req|$path|$deviceId|$ts';
  static String response(String path, String deviceId, int ts) => 'res|$path|$deviceId|$ts';
  static String live(String deviceId) => 'live|$deviceId';
}
