import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/backup/backup_service.dart';
import '../../../core/config.dart';
import '../../../core/i18n/language_button.dart';
import '../view_model/pairing_view_model.dart';
import '../../../core/i18n/i18n.dart';

/// First screen of a new POS: link it to a café with the code from the owner app.
class PairingScreen extends ConsumerStatefulWidget {
  const PairingScreen({super.key});

  @override
  ConsumerState<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends ConsumerState<PairingScreen> {
  final _code = TextEditingController();
  final _name = TextEditingController(text: tr('Caisse principale'));

  @override
  void dispose() {
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  void _submit() => ref.read(pairingViewModelProvider.notifier).pair(code: _code.text, name: _name.text);

  Future<void> _chooseBackup() async {
    final vm = ref.read(pairingViewModelProvider.notifier);
    final backups = await vm.backups();
    final folder = await vm.backupFolder();
    if (!mounted) return;
    final chosen = await showDialog<BackupInfo>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text(tr('Restaurer une sauvegarde')),
            content: SizedBox(
              width: 480,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${tr('Copiez les sauvegardes de l’ancienne caisse (clé USB…) dans ce dossier, puis choisissez la plus récente :')}\n$folder',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  if (backups.isEmpty)
                    Text(tr('Aucune sauvegarde trouvée dans ce dossier.'))
                  else
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final b in backups)
                            ListTile(
                              key: Key(
                                'backup-${_two(b.createdAt.day)}${_two(b.createdAt.hour)}${_two(b.createdAt.minute)}',
                              ),
                              leading: const Icon(Icons.save_alt),
                              title: Text(
                                '${_two(b.createdAt.day)}/${_two(b.createdAt.month)}/${b.createdAt.year} · '
                                '${_two(b.createdAt.hour)}:${_two(b.createdAt.minute)}',
                              ),
                              subtitle: Text(
                                [
                                  if (b.deviceCode != null) '${b.deviceCode} · ${b.deviceName}',
                                  tr('{n} ticket(s)', {'n': b.orders}),
                                  tr('{n} opération(s) non envoyée(s)', {'n': b.pendingEvents}),
                                ].join(' — '),
                              ),
                              onTap: () => Navigator.pop(context, b),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Annuler')))],
          ),
    );
    if (chosen != null) await vm.restoreBackup(chosen);
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(pairingViewModelProvider);
    final text = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(actions: const [LanguageButton(), SizedBox(width: 8)]),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Icon(Icons.point_of_sale, size: 64),
                const SizedBox(height: 16),
                Text(tr('Associer cette caisse'), style: text.headlineMedium, textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(
                  tr('Entrez le code affiché dans l\'application du propriétaire.'),
                  style: text.bodyMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                TextField(
                  key: const Key('pairing-code'),
                  controller: _code,
                  textCapitalization: TextCapitalization.characters,
                  decoration: InputDecoration(labelText: tr('Code (ex: K7Q2-M9XD)'), border: OutlineInputBorder()),
                  onSubmitted: (_) => _submit(),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('pairing-name'),
                  controller: _name,
                  decoration: InputDecoration(labelText: tr('Nom de la caisse'), border: OutlineInputBorder()),
                  onSubmitted: (_) => _submit(),
                ),
                if (state.restored != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    state.restored!,
                    key: const Key('pairing-restored'),
                    style: TextStyle(color: Theme.of(context).colorScheme.primary),
                  ),
                ],
                if (state.error != null) ...[
                  const SizedBox(height: 12),
                  Text(state.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
                const SizedBox(height: 20),
                SizedBox(
                  height: 52,
                  child: FilledButton(
                    key: const Key('pairing-submit'),
                    onPressed: state.submitting ? null : _submit,
                    child:
                        state.submitting
                            ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                            : Text(tr('Associer')),
                  ),
                ),
                const SizedBox(height: 8),
                TextButton.icon(
                  key: const Key('pairing-restore'),
                  onPressed: state.submitting ? null : _chooseBackup,
                  icon: const Icon(Icons.restore),
                  label: Text(tr('Remplacer une caisse cassée : restaurer une sauvegarde')),
                ),
                const SizedBox(height: 8),
                Text(
                  tr('Serveur : {url}', {'url': AppConfig.apiUrl}),
                  style: text.bodySmall,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
