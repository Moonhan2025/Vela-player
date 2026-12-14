import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/app_settings_store.dart';
import '../../app/app_version.dart';
import '../../app/release_update_check.dart';
import '../../config/vela_profile_backup_service.dart';
import '../../update/vela_self_update_controller.dart';
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class GeneralUpdatePane extends StatefulWidget {
  const GeneralUpdatePane({
    super.key,
    this.controller,
    this.checker,
    this.pickPackage,
    this.openDirectory,
    this.currentVersion = kAppVersion,
    this.channel = kAppReleaseChannel,
    this.embedded = false,
    this.onExportProfile,
    this.onImportProfile,
  });

  final VelaSelfUpdateController? controller;
  final ReleaseUpdateChecker? checker;
  final Future<String?> Function()? pickPackage;
  final Future<void> Function(Directory directory)? openDirectory;
  final String currentVersion;
  final String channel;
  final bool embedded;
  final Future<VelaProfileTransferResult?> Function()? onExportProfile;
  final Future<VelaProfileTransferResult?> Function()? onImportProfile;

  @override
  State<GeneralUpdatePane> createState() => _GeneralUpdatePaneState();
}

class _GeneralUpdatePaneState extends State<GeneralUpdatePane> {
  VelaSelfUpdateController? _ownedController;
  VelaSelfUpdateController get _update => widget.controller ?? _ownedController!;
  bool _profileBusy = false;
  VelaProfileTransferResult? _profileResult;

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) {
      _ownedController = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: widget.checker ?? ReleaseUpdateChecker(currentVersion: widget.currentVersion),
      );
    }
    unawaited(_update.load());
  }

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  Future<void> _import() async {
    final pick = widget.pickPackage;
    final path = pick == null
        ? (await openFile(acceptedTypeGroups: const [
            XTypeGroup(label: 'Vela 更新包', extensions: ['exe', 'zip']),
          ]))?.path
        : await pick();
    if (mounted && path != null) await _update.importPackage(path);
  }

  Future<void> _apply() async {
    if (!_update.needsLocalConfirmation) {
      await _update.apply();
      return;
    }
    final digest = _update.progress.value.actualSha256!;
    final confirmed = await showControlCenterDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('确认使用本地更新包'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('没有适用的旁侧校验记录。请确认更新包来源后继续。'),
          ],
        ),
        actions: [
          ControlCenterActionButton(
            variant: ControlCenterActionVariant.text,
            label: '取消',
            onPressed: () => Navigator.pop(context, false),
          ),
          ControlCenterActionButton(
            buttonKey: const ValueKey('general-confirm-local-update'),
            variant: ControlCenterActionVariant.primary,
            label: '确认并重启安装',
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _update.apply(confirmedSha256: digest);
    }
  }

  Future<void> _openDirectory(Directory directory) async {
    final open = widget.openDirectory;
    if (open != null) return open(directory);
    try {
      await Process.start('explorer.exe', [directory.path]);
    } on ProcessException {
      // Best-effort affordance; the summary keeps the retained location.
    }
  }

  Future<void> _transferProfile({required bool importing}) async {
    final callback = importing ? widget.onImportProfile : widget.onExportProfile;
    if (_profileBusy || callback == null) return;
    setState(() => _profileBusy = true);
    try {
      if (importing) {
        final confirmed = await showControlCenterDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('导入配置备份'),
            content: const Text('导入会更新备份中包含的设置。保存正在进行的操作后再继续。'),
            actions: [
              ControlCenterActionButton(
                variant: ControlCenterActionVariant.text,
                label: '取消',
                onPressed: () => Navigator.pop(context, false),
              ),
              ControlCenterActionButton(
                variant: ControlCenterActionVariant.primary,
                label: '确认导入',
                onPressed: () => Navigator.pop(context, true),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true) return;
      }
      final result = await callback();
      if (mounted && result != null) setState(() => _profileResult = result);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _profileResult = VelaProfileTransferResult(
          success: false,
          message: importing ? '导入配置失败。' : '导出配置失败。',
        );
      });
    } finally {
      if (mounted) setState(() => _profileBusy = false);
    }
  }

  Widget _buildProfileCard(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          VelaSettingRow(
            label: '配置文件',
            control: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ControlCenterActionButton(
                  buttonKey: const ValueKey('general-export-profile'),
                  variant: ControlCenterActionVariant.primary,
                  label: '导出配置',
                  onPressed: _profileBusy || widget.onExportProfile == null
                      ? null
                      : () => unawaited(_transferProfile(importing: false)),
                ),
                ControlCenterActionButton(
                  buttonKey: const ValueKey('general-import-profile'),
                  variant: ControlCenterActionVariant.secondary,
                  label: '导入配置',
                  onPressed: _profileBusy || widget.onImportProfile == null
                      ? null
                      : () => unawaited(_transferProfile(importing: true)),
                ),
              ],
            ),
          ),
          if (_profileResult case final result?) ...[
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: Text(
                [
                  result.message,
                  ...result.warnings,
                  if (result.needsReload) '配置已热刷新生效（如调整多开设置，重启后生效）。',
                ].join('\n'),
                style: controlCenterSecondaryText.copyWith(
                  color: result.success ? tokens.accentColor : kControlCenterDanger,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _update.channel,
      _update.progress,
      _update.installerFailureListenable,
    ]),
    builder: (context, _) {
      final progress = _update.progress.value;
      final channel = _update.channel.value;
      final release = _update.release;
      final installerFailure = _update.installerFailure;
      final busy = switch (progress.phase) {
        UpdatePhase.checking || UpdatePhase.downloading || UpdatePhase.verifying ||
        UpdatePhase.staging || UpdatePhase.applying => true,
        _ => false,
      };
      const metaPadding = EdgeInsets.symmetric(horizontal: 14, vertical: 4);
      return ControlCenterPanelBody(
        key: const ValueKey<String>('control-center-general-pane'),
        embedded: widget.embedded,
        children: [
          const ControlCenterSectionTitle(title: '更新设置'),
          ControlCenterGroupedCard(
            children: [
              Padding(
                padding: metaPadding,
                child: _UpdateMetaRow(
                  label: '当前版本',
                  value: widget.currentVersion,
                  highlight: true,
                ),
              ),
              Padding(
                padding: metaPadding,
                child: _UpdateMetaRow(
                  label: '发布渠道',
                  value: widget.channel,
                ),
              ),
              ControlCenterSwitchRow(
                switchKey: const ValueKey('general-prerelease-channel'),
                label: '接收实验性版本',
                value: channel == UpdateChannel.prerelease,
                card: false,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 2,
                ),
                onChanged: busy
                    ? null
                    : (enabled) => unawaited(
                          _update.setChannel(
                            enabled
                                ? UpdateChannel.prerelease
                                : UpdateChannel.stable,
                          ),
                        ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ControlCenterActionButton(
                      buttonKey: const ValueKey<String>('general-check-update'),
                      variant: ControlCenterActionVariant.primary,
                      icon: Icons.refresh_rounded,
                      label: '检查更新',
                      onPressed: busy ? null : () => unawaited(_update.check()),
                    ),
                    ControlCenterActionButton(
                      buttonKey: const ValueKey('general-import-update'),
                      variant: ControlCenterActionVariant.secondary,
                      label: '导入本地安装包',
                      onPressed: busy ? null : () => unawaited(_import()),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (progress.phase != UpdatePhase.idle) ...[
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '更新状态'),
            ControlCenterCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (release != null && progress.origin == UpdatePackageOrigin.remoteRelease) ...[
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '发现新版本 ${release.version}（${release.tagName}）',
                          key: const ValueKey<String>('general-update-available'),
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Chip(
                          label: Text(release.isPrerelease ? '实验性版本' : '稳定版'),
                          shape: const RoundedRectangleBorder(
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                          ),
                          visualDensity: VisualDensity.compact,
                          chipAnimationStyle: controlCenterChipAnimation(VelaAppearanceScope.of(context)),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(child: SelectableText(release.htmlUrl)),
                        IconButton(
                          key: const ValueKey<String>('general-copy-release-link'),
                          tooltip: '复制发布页链接',
                          style: IconButton.styleFrom(
                            shape: const RoundedRectangleBorder(
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            ),
                          ),
                          icon: const Icon(Icons.content_copy_rounded, size: 14),
                          onPressed: () => unawaited(
                            Clipboard.setData(ClipboardData(text: release.htmlUrl)),
                          ),
                        ),
                      ],
                    ),
                  ],
                  _UpdateStatus(progress: progress),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (progress.phase == UpdatePhase.available)
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-download-update'),
                          variant: ControlCenterActionVariant.primary,
                          label: '下载更新',
                          onPressed: () => unawaited(_update.download()),
                        ),
                      if (progress.phase == UpdatePhase.downloading || progress.phase == UpdatePhase.verifying)
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-cancel-update'),
                          variant: ControlCenterActionVariant.secondary,
                          label: '取消',
                          onPressed: _update.cancel,
                        ),
                      if (progress.canRetry)
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-retry-update'),
                          variant: ControlCenterActionVariant.secondary,
                          label: '重试',
                          onPressed: () => unawaited(_update.retry()),
                        ),
                      if (progress.phase == UpdatePhase.readyToApply)
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-apply-update'),
                          variant: ControlCenterActionVariant.primary,
                          label: _update.needsLocalConfirmation ? '确认后重启安装' : '立即重启安装',
                          onPressed: () => unawaited(_apply()),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          if (installerFailure != null) ...[
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '安装异常处理'),
            ControlCenterCard(
              key: const ValueKey<String>('general-installer-failure'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.report_gmailerrorred_rounded,
                        size: 18,
                        color: kControlCenterDanger,
                      ),
                      const SizedBox(width: 8),
                      Text('上次安装未完成', style: controlCenterSettingLabel),
                    ],
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    installerFailure.summary,
                    key: const ValueKey<String>(
                      'general-installer-failure-summary',
                    ),
                    style: controlCenterSecondaryText,
                  ),
                  const SizedBox(height: 10),
                  ControlCenterActionButton(
                    buttonKey: const ValueKey<String>(
                      'general-open-installer-directory',
                    ),
                    variant: ControlCenterActionVariant.secondary,
                    icon: Icons.folder_open_rounded,
                    label: '打开安装包目录',
                    onPressed: () =>
                        unawaited(_openDirectory(installerFailure.directory)),
                  ),
                ],
              ),
            ),
          ],
          if (widget.onExportProfile != null || widget.onImportProfile != null) ...[
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '配置备份'),
            _buildProfileCard(context),
          ],
          const SizedBox(height: 14),
          const ControlCenterSectionTitle(title: '下载源'),
          ValueListenableBuilder<AppRuntimePreferences>(
            valueListenable: _update.runtimePreferences,
            builder: (_, prefs, _) => _DownloadSourceCard(
              value: prefs.downloadSource,
              save: _update.setDownloadSource,
            ),
          ),
        ],
      );
    },
  );
}

class _DownloadSourceCard extends StatefulWidget {
  const _DownloadSourceCard({required this.value, required this.save});

  final DownloadSourcePreferences value;
  final Future<void> Function(DownloadSourcePreferences) save;

  @override
  State<_DownloadSourceCard> createState() => _DownloadSourceCardState();
}

class _DownloadSourceCardState extends State<_DownloadSourceCard> {
  late final _prefix = TextEditingController(text: widget.value.customMirrorPrefix);
  bool _saving = false;
  String? _error;
  bool _saved = false;

  @override
  void didUpdateWidget(_DownloadSourceCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      _prefix.text = widget.value.customMirrorPrefix ?? '';
      _error = null;
      _saved = false;
    }
  }

  @override
  void dispose() {
    _prefix.dispose();
    super.dispose();
  }

  Future<void> _save({DownloadSourceMode? mode}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saved = false;
      _error = null;
    });
    try {
      final prefs = DownloadSourcePreferences(
        mode: mode ?? widget.value.mode,
        customMirrorPrefix: mode == null ? _prefix.text : widget.value.customMirrorPrefix,
      );
      await widget.save(prefs);
      if (mounted) {
        _prefix.text = prefs.customMirrorPrefix ?? '';
        _saved = true;
      }
    } on FormatException {
      _error = '请填写 HTTPS 域名及可选路径，不含账号、查询参数或片段。';
    } catch (_) {
      _error = '保存失败，原下载设置仍然有效。';
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final auto = widget.value.mode == DownloadSourceMode.autoMirror;
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          VelaSettingRow(
            label: '软件更新与增强组件',
            control: ControlCenterDropdown<DownloadSourceMode>(
              key: const ValueKey('download-source-mode'),
              value: widget.value.mode,
              items: const [
                ControlCenterOption(DownloadSourceMode.autoMirror, '自动镜像'),
                ControlCenterOption(DownloadSourceMode.officialDirect, '官方直连'),
              ],
              onChanged: _saving ? null : (mode) => _save(mode: mode),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            auto ? '优先使用自定义镜像，再尝试内置镜像，最后回退官方源。' : '只从官方源下载，保留已保存的镜像设置。',
            style: controlCenterSecondaryText,
          ),
          const Text('适用于 Vela、AnimeJaNai 和 RIFE。使用官方摘要在本机校验 SHA-256，设置对新任务生效。',
            style: controlCenterSecondaryText),
          if (auto) ...[
            const SizedBox(height: 12),
            ControlCenterTextField(
              fieldKey: const ValueKey('download-source-prefix'),
              controller: _prefix,
              enabled: !_saving,
              autocorrect: false,
              outline: true,
              labelText: '自定义 HTTPS 镜像前缀（可选）',
              hintText: 'https://mirror.example.org/',
              helperText: '前缀后会拼接完整官方链接。留空保存即可清除。',
              onChanged: (_) => setState(() {
                _error = null;
                _saved = false;
              }),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 8),
            ControlCenterActionButton(
              buttonKey: const ValueKey('download-source-save'),
              variant: ControlCenterActionVariant.tonal,
              label: '保存前缀',
              onPressed: _saving ? null : () => _save(),
            ),
          ],
          if (_error != null || _saved)
            Semantics(liveRegion: true, child: Text(_error ?? '下载源已保存',
              style: controlCenterSecondaryText.copyWith(
                color: _error == null ? VelaAppearanceScope.of(context).accentColor : kControlCenterDanger,
              ),
            )),
        ],
      ),
    );
  }
}

class _UpdateStatus extends StatelessWidget {
  const _UpdateStatus({required this.progress});
  final UpdateProgressSnapshot progress;

  @override
  Widget build(BuildContext context) {
    final phase = progress.phase;
    final message = switch (phase) {
      UpdatePhase.idle || UpdatePhase.available => '',
      UpdatePhase.checking => '正在检查更新…',
      UpdatePhase.upToDate => '当前版本已是最新',
      UpdatePhase.downloading => '正在下载更新…',
      UpdatePhase.verifying => '正在计算 SHA-256…',
      UpdatePhase.staging => '正在解压并检查便携包…',
      UpdatePhase.readyToApply => '更新包已就绪',
      UpdatePhase.applying => '正在关闭播放器并交接更新…',
      UpdatePhase.failed => progress.errorMessage ?? '更新失败',
    };
    final digest = progress.actualSha256;
    final total = progress.totalBytes;
    final downloaded = progress.receivedBytes;
    final fraction = total == null || total <= 0 ? null : (downloaded / total).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (message.isNotEmpty)
          Text(
            message,
            key: phase == UpdatePhase.upToDate
                ? const ValueKey<String>('general-update-none')
                : phase == UpdatePhase.failed
                    ? const ValueKey<String>('general-update-error')
                    : null,
            style: phase == UpdatePhase.failed
                ? const TextStyle(color: kControlCenterDanger)
                : null,
          ),
        if (progress.source case final source?)
          Text('下载来源 · ${source.label}', key: const ValueKey('update-source-hit')),
        if (progress.installMode case final mode?)
          Text(mode == UpdateInstallMode.installer ? '安装版' : '便携版'),
        if (phase == UpdatePhase.downloading) ...[
          if (showControlCenterProgress(context, fraction)) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(
              key: const ValueKey('general-update-progress'),
              value: fraction,
            ),
            const SizedBox(height: 4),
          ],
          Text(
            formatDownloadProgress(
              receivedBytes: downloaded,
              totalBytes: total,
              bytesPerSecond: progress.bytesPerSecond,
            ),
            key: const ValueKey('general-update-download-stats'),
            style: controlCenterSecondaryText,
          ),
        ],
        if (digest != null) ...[
          const SizedBox(height: 6),
          Text(switch (progress.expectedSha256) {
            null => '无法校验来源，需确认后继续',
            final expected when expected == digest => 'SHA-256 校验通过',
            _ => 'SHA-256 校验失败',
          }),
        ],
      ],
    );
  }
}

class _UpdateMetaRow extends StatelessWidget {
  const _UpdateMetaRow({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    final labelText = Text(label, style: controlCenterSettingLabel);
    final valueText = Text(
      value.isEmpty ? 'n/a' : value,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: controlCenterSettingLabel.copyWith(
        color: highlight ? accent : Colors.white70,
        fontWeight: FontWeight.w500,
        fontFamily: 'Consolas',
        fontFamilyFallback: const ['Microsoft YaHei UI', 'sans-serif'],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 220) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                labelText,
                const SizedBox(height: 2),
                valueText,
              ],
            );
          }
          return Row(
            children: [
              labelText,
              const SizedBox(width: 12),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: valueText,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
