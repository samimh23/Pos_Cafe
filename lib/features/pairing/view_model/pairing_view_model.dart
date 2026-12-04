import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/api/pos_api.dart';
import '../../../core/backup/backup_service.dart';
import '../../../core/providers.dart';
import '../../../core/i18n/i18n.dart';

class PairingState {
  final bool submitting;
  final String? error;

  /// After « Restaurer une sauvegarde »: what came back (shown until the code is entered).
  final String? restored;
  const PairingState({this.submitting = false, this.error, this.restored});
}

/// ViewModel of the pairing screen. No widgets here.
class PairingViewModel extends Notifier<PairingState> {
  @override
  PairingState build() => const PairingState();

  Future<void> pair({required String code, required String name}) async {
    if (code.trim().isEmpty || name.trim().isEmpty) {
      state = PairingState(error: tr('Entrez le code et un nom pour cette caisse.'));
      return;
    }
    state = const PairingState(submitting: true);
    try {
      await ref.read(deviceRepositoryProvider).pair(code: code.trim(), name: name.trim());
      ref.invalidate(deviceIdentityProvider); // the app switches to the POS screen
      if (ref.mounted) state = const PairingState();
    } on ApiException catch (e) {
      if (ref.mounted) state = PairingState(error: messageFor(e));
    }
  }

  /// Backups found on this computer, newest first.
  Future<List<BackupInfo>> backups() => ref.read(backupServiceProvider).list();

  Future<String> backupFolder() => ref.read(backupServiceProvider).folder();

  /// A new POS replacing a broken one: first its data (tickets not sent yet), then the replacement code.
  Future<void> restoreBackup(BackupInfo backup) async {
    state = const PairingState(submitting: true);
    try {
      final info = await ref.read(backupServiceProvider).restore(backup.file);
      final from =
          info.deviceCode == null
              ? tr('la sauvegarde')
              : tr('la sauvegarde de {device}', {'device': '${info.deviceCode} · ${info.deviceName}'});
      if (ref.mounted) {
        state = PairingState(
          restored: tr(
            'Données de {from} restaurées ({orders} ticket(s), {pending} opération(s) à envoyer). Entrez maintenant le code « Remplacer » donné dans l’espace gestion → Caisses.',
            {'from': from, 'orders': info.orders, 'pending': info.pendingEvents},
          ),
        );
      }
    } on BackupException catch (e) {
      if (ref.mounted) state = PairingState(error: e.message);
    } catch (e) {
      if (ref.mounted) state = PairingState(error: tr('Impossible de lire cette sauvegarde ({error}).', {'error': e}));
    }
  }

  static String messageFor(ApiException e) => switch (e.code) {
    'PAIRING_CODE_INVALID' => tr('Code invalide, déjà utilisé ou expiré. Demandez un nouveau code.'),
    'VALIDATION_ERROR' => tr('Le code ou le nom n\'est pas valide.'),
    'NETWORK' => tr('Serveur injoignable. Vérifiez la connexion internet.'),
    _ => tr('Erreur : {error}', {'error': e.message}),
  };
}

final pairingViewModelProvider = NotifierProvider<PairingViewModel, PairingState>(PairingViewModel.new);
