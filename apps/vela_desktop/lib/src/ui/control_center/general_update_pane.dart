import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show AppSettingsStore, kAppVersion, kAppReleaseChannel, VelaProfileTransferResult;
import '../../update/index.dart' show VelaSelfUpdateController, ReleaseUpdateChecker;
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';
import '../update_notice.dart';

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
  bool _picking = false;
  String? _notice;

  @override
  void initState() {
    super.initState();
    if (widget.controller == null) {
      _ownedController = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: widget.checker,
        currentVersion: widget.currentVersion,
      );
    }
    unawaited(_update.load());
  }

  @override
  void dispose() {
    _ownedController?.dispose();
    super.dispose();
  }

  Future<void> _migrationGuide() => showControlCenterDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: const Text('迁回当前用户目录'),
      content: const SelectableText(
        '先打开安装包目录，再关闭 Vela。保留原目录和用户配置、弹幕及观看数据。\n\n'
        '使用当前用户权限运行安装包，将安装位置设为：\n'
        r'%LOCALAPPDATA%\Programs\Vela'
        '\n\n确认新版从该目录启动，且安装登记已指向新目录后，再按支持的方式处理旧安装。请勿直接移动或删除旧目录。',
      ),
      actions: [
        ControlCenterActionButton(
          variant: ControlCenterActionVariant.primary,
          label: '知道了',
          onPressed: () => Navigator.pop(context),
        ),
      ],
    ),
  );

  Future<void> _import() async {
    if (_picking) return;
    setState(() {
      _picking = true;
      _notice = null;
    });
    try {
      final pick = widget.pickPackage;
      final path = pick == null
          ? (await openFile(acceptedTypeGroups: const [
              XTypeGroup(label: 'Vela 更新包', extensions: ['exe', 'zip']),
            ]))?.path
          : await pick();
      if (mounted && path != null) await _update.importPackage(path);
    } catch (_) {
      _notice = '无法导入安装包，请检查文件权限后重试';
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _copyLink(String url) async {
    try {
      await Clipboard.setData(ClipboardData(text: url));
      if (mounted) setState(() => _notice = '已复制发布页链接');
    } catch (_) {
      if (mounted) setState(() => _notice = '复制失败，请手动选择发布页链接');
    }
  }

  Future<void> _openDirectory(Directory directory) async {
    final open = widget.openDirectory;
    try {
      if (open == null) {
        await Process.start('explorer.exe', [directory.path]);
      } else {
        await open(directory);
      }
      if (mounted) setState(() => _notice = null);
    } catch (_) {
      if (mounted) setState(() => _notice = '无法打开安装包目录，请检查访问权限');
    }
  }

  Future<void> _transferProfile({required bool importing}) async {
    final callback = importing ? widget.onImportProfile : widget.onExportProfile;
    if (_profileBusy || callback == null) return;
    setState(() {
      _profileBusy = true;
      _profileResult = null;
    });
    try {
      if (importing) {
        final confirmed = await showControlCenterDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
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
                style: controlCenterTextTheme(context).bodySmall!.copyWith(
                  color: result.success ? tokens.focusRingColor : VelaAppearanceScope.of(context).statusFg(kControlCenterDanger),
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
      const metaPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
      return ControlCenterPanelBody(
        key: const ValueKey<String>('control-center-general-pane'),
        embedded: widget.embedded,
        children: [
          const ControlCenterSectionTitle(title: '更新设置'),
          ControlCenterGroupedCard(
            children: [
              Padding(
                padding: metaPadding,
                child: _UpdateMetaRow(label: '当前版本', value: widget.currentVersion, highlight: true),
              ),
              Padding(
                padding: metaPadding,
                child: _UpdateMetaRow(label: '发布渠道', value: widget.channel),
              ),
              ControlCenterSwitchRow(
                switchKey: const ValueKey('general-prerelease-channel'),
                label: '接收实验性版本',
                value: channel == UpdateChannel.prerelease,
                card: false,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                onChanged: busy || _picking ? null : (enabled) => unawaited(
                  _update.setChannel(enabled ? UpdateChannel.prerelease : UpdateChannel.stable),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ControlCenterActionButton(
                      buttonKey: const ValueKey<String>('general-check-update'),
                      variant: ControlCenterActionVariant.primary,
                      icon: Icons.refresh_rounded,
                      label: '检查更新',
                      onPressed: busy || _picking ? null : () {
                        setState(() => _notice = null);
                        unawaited(_update.check());
                      },
                    ),
                    ControlCenterActionButton(
                      buttonKey: const ValueKey('general-import-update'),
                      variant: ControlCenterActionVariant.secondary,
                      label: '导入本地安装包',
                      onPressed: busy || _picking ? null : _import,
                    ),
                    if (isWorkspaceBuild)
                      ControlCenterActionButton(
                        label: '预览更新提示',
                        icon: Icons.visibility_outlined,
                        onPressed: () => const PreviewUpdateRequest().dispatch(context),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (_notice != null)
            Semantics(liveRegion: true, child: Text(_notice!, style: controlCenterTextTheme(context).bodySmall)),
          if (progress.phase != UpdatePhase.idle) ...[
            const SizedBox(height: 28),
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
                          style: controlCenterSettingLabel,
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
                          onPressed: () => _copyLink(release.htmlUrl),
                        ),
                      ],
                    ),
                  ],
                  _UpdateStatus(progress: progress),
                  if (progress.phase == UpdatePhase.failed &&
                      progress.installMode == UpdateInstallMode.installer &&
                      progress.errorCode == 'installPermissionDenied') ...[
                    const SizedBox(height: 8),
                    const Text('Vela 无法以当前用户权限更新此目录。播放器尚未关闭，已下载的安装包已保留。'
                        '你可以使用管理员权限完成本次更新，或将 Vela 重新安装到当前用户目录，以便后续自动更新。'),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-update-uac'),
                          variant: ControlCenterActionVariant.primary,
                          label: '以管理员权限启动安装器（UAC）',
                          onPressed: () => unawaited(_update.applyElevated(progress)),
                        ),
                        ControlCenterActionButton(
                          buttonKey: const ValueKey('general-update-migrate'),
                          variant: ControlCenterActionVariant.secondary,
                          label: '迁回当前用户目录',
                          onPressed: () {
                            if (ModalRoute.of(context)?.isCurrent != false) {
                              unawaited(_migrationGuide());
                            }
                          },
                        ),
                      ],
                    ),
                  ],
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
                          label: '立即重启安装',
                          onPressed: () => unawaited(_update.apply()),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          if (installerFailure != null) ...[
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '安装异常处理'),
            ControlCenterCard(
              key: const ValueKey<String>('general-installer-failure'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.report_gmailerrorred_rounded,
                        size: 18,
                        color: VelaAppearanceScope.of(context).statusFg(kControlCenterDanger),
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
                    style: controlCenterTextTheme(context).bodySmall,
                  ),
                  const SizedBox(height: 10),
                  if (installerFailure.permissionDenied && !busy &&
                      progress.errorCode != 'installPermissionDenied')
                    ControlCenterActionButton(
                      buttonKey: const ValueKey('general-recover-install'),
                      variant: ControlCenterActionVariant.primary,
                      label: '重新验证官方安装包和目录，准备管理员安装',
                      onPressed: () => unawaited(_update.recoverInstallation(installerFailure)),
                    ),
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
            const SizedBox(height: 28),
            const ControlCenterSectionTitle(title: '配置备份'),
            _buildProfileCard(context),
          ],
          const SizedBox(height: 28),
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
  late final TextEditingController _prefix;
  bool _saving = false;
  String? _error;
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    _prefix = controlCenterDraftController(
      context,
      'download-source-prefix',
      () => widget.value.customMirrorPrefix ?? '',
    );
  }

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
            style: controlCenterTextTheme(context).bodySmall,
          ),
          Text('适用于 Vela、AnimeJaNai 和 RIFE。使用官方摘要在本机校验 SHA-256，设置对新任务生效。',
            style: controlCenterTextTheme(context).bodySmall),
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
              style: controlCenterTextTheme(context).bodySmall!.copyWith(
                color: _error == null ? VelaAppearanceScope.of(context).focusRingColor : VelaAppearanceScope.of(context).statusFg(kControlCenterDanger),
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
                ? TextStyle(color: VelaAppearanceScope.of(context).statusFg(kControlCenterDanger))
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
            style: controlCenterTextTheme(context).bodySmall,
          ),
        ],
        if (digest != null) ...[
          const SizedBox(height: 6),
          Text(switch (progress.expectedSha256) {
            null => '缺少 SHA256SUMS.txt，无法安装',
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
    final tokens = VelaAppearanceScope.of(context);
    return VelaSettingRow(
      label: label,
      control: Text(
        value.isEmpty ? 'n/a' : value,
        textAlign: TextAlign.end,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: controlCenterTextTheme(context).bodySmall!.copyWith(
          color: highlight ? tokens.accentTextColor : tokens.textSecondaryColor,
        ),
      ),
    );
  }
}
