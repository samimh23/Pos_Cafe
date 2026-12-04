import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';
import 'ar.dart';

/// Languages of the POS screens. Receipts, bills and kitchen tickets stay in French
/// (legal documents): they are built inside [inFrench].
enum AppLanguage {
  fr('Français'),
  ar('العربية');

  const AppLanguage(this.label);
  final String label;

  Locale get locale => Locale(name);
  bool get isRtl => this == AppLanguage.ar;
}

abstract final class I18n {
  /// Set by [languageProvider]; read by [tr] anywhere (screens, messages, errors).
  static AppLanguage current = AppLanguage.fr;
}

/// The text in the POS language. [fr] is the French text, also the dictionary key;
/// `{name}` in it is replaced by [vars]['name']. Unknown text stays in French.
String tr(String fr, [Map<String, Object?> vars = const {}]) {
  var s = I18n.current == AppLanguage.ar ? (arabic[fr] ?? fr) : fr;
  vars.forEach((k, v) => s = s.replaceAll('{$k}', '$v'));
  return s;
}

/// Runs [build] with French texts (printed documents).
T inFrench<T>(T Function() build) {
  final before = I18n.current;
  I18n.current = AppLanguage.fr;
  try {
    return build();
  } finally {
    I18n.current = before;
  }
}

/// The language chosen on this POS (saved on the device, kept by backups).
class LanguageController extends Notifier<AppLanguage> {
  static const key = 'language';

  @override
  AppLanguage build() {
    Future.microtask(_load);
    return I18n.current;
  }

  Future<void> _load() async {
    final saved = await ref.read(databaseProvider).getKv(key);
    final lang = AppLanguage.values.where((l) => l.name == saved).firstOrNull;
    if (lang != null && ref.mounted) _apply(lang);
  }

  Future<void> set(AppLanguage lang) async {
    await ref.read(databaseProvider).setKv(key, lang.name);
    _apply(lang);
  }

  void _apply(AppLanguage lang) {
    I18n.current = lang;
    state = lang;
  }
}

final languageProvider = NotifierProvider<LanguageController, AppLanguage>(LanguageController.new);
