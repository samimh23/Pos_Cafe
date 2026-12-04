import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'i18n.dart';

/// "العربية" / "Français": switches the POS screens to the other language.
class LanguageButton extends ConsumerWidget {
  const LanguageButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final other = ref.watch(languageProvider) == AppLanguage.fr ? AppLanguage.ar : AppLanguage.fr;
    return TextButton.icon(
      key: const Key('language-switch'),
      onPressed: () => ref.read(languageProvider.notifier).set(other),
      icon: const Icon(Icons.translate),
      label: Text(other.label),
    );
  }
}
