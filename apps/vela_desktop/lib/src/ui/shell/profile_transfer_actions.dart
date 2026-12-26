// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../app/playback_orchestrator/index.dart' show VelaPlayerController;
import '../../config/index.dart'
    show VelaProfileBackupService, VelaProfileTransferResult;
import '../appearance_tokens_ext.dart';
import 'shell_command_palette_helper.dart';

/// Resolve the current library after rebinds and refresh stores in their original order.
final class ProfileTransferActions {
  const ProfileTransferActions({
    required this.controller,
    required this.isMounted,
    required this.readContext,
    required this.backupService,
    required this.exportPicker,
    required this.importPicker,
    required this.reloadAppearance,
    required this.reloadShortcuts,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isMounted;
  final BuildContext Function() readContext;
  final VelaProfileBackupService? Function() backupService;
  final Future<String?> Function()? Function() exportPicker;
  final Future<String?> Function()? Function() importPicker;
  final Future<void> Function() reloadAppearance;
  final Future<void> Function() reloadShortcuts;

  Future<VelaProfileBackupService?> _profileService() async {
    final library = controller().library;
    if (library == null) return backupService();
    await library.ready();
    return library.backup;
  }

  Future<VelaProfileTransferResult?> exportProfile() async {
    final service = await _profileService();
    if (!isMounted() || (service == null && controller().library != null)) {
      return null;
    }
    return exportShellProfile(
      profileBackupService: service,
      picker: exportPicker(),
      confirmLanEndpoints: (inspection) async {
        if (!isMounted()) return false;
        final names = inspection.lanEndpointNames.join('、');
        final warning =
            inspection.warningMessage ?? '备份包含家庭内网/局域网远端片源地址，请仅在可信设备间分享。';
        final tokens = VelaAppearanceScope.of(readContext());
        final confirmed = await showDialog<bool>(
          context: readContext(),
          barrierColor: tokens.scrimColor,
          builder: (dialogContext) => AlertDialog(
            backgroundColor: tokens.elevatedSurfaceColor,
            titleTextStyle: Theme.of(dialogContext).textTheme.titleLarge
                ?.copyWith(color: tokens.textPrimaryColor),
            contentTextStyle: Theme.of(dialogContext).textTheme.bodyMedium
                ?.copyWith(color: tokens.textSecondaryColor),
            title: const Text('导出配置备份'),
            content: Text(
              names.isEmpty ? warning : '$warning\n包含：$names\n是否继续导出？',
            ),
            actions: <Widget>[
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: tokens.focusRingColor,
                ),
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.accentColor,
                  foregroundColor: tokens.onAccentColor,
                ),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text('继续导出'),
              ),
            ],
          ),
        );
        return confirmed == true;
      },
    );
  }

  Future<VelaProfileTransferResult?> importProfile() async {
    final service = await _profileService();
    if (!isMounted() || (service == null && controller().library != null)) {
      return null;
    }
    return importShellProfile(
      profileBackupService: service,
      picker: importPicker(),
      onReload: () async {
        // Hot refresh every persisted layer without restarting the app.
        await reloadAppearance();
        await reloadShortcuts();
        await controller().reloadAfterProfileImport();
        final current = controller();
        final library = current.library;
        if (library != null) {
          current.danmakuSessionCoordinator.sourceSettings.restoreSourceStates(
            library.bindings.danmakuSourceStates,
          );
        }
      },
    );
  }
}
