import 'package:vela_core/vela_core.dart' show UpdateInstallMode;

import 'windows_update_handoff.dart' show WindowsUpdateHandoff;

export '../app/release_update_check.dart'
    show VelaReleaseInfo, ReleaseUpdateChecker, isLaunchableReleaseUrl;
export 'vela_self_update_controller.dart' show VelaSelfUpdateController;
export 'windows_update_handoff.dart' show WindowsUpdateHandoff;

Future<UpdateInstallMode> detectUpdateInstallMode() => WindowsUpdateHandoff().detectMode();
