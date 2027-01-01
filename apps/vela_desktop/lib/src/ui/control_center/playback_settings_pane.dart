import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart';
import '../../update/index.dart' show detectUpdateInstallMode;
import '../appearance_tokens_ext.dart';
import '../slot_labels.dart';
import 'control_center_widgets.dart';

enum PlaybackPage { all, playback, startup, video, fonts, audio, subtitles }

/// Shell-less playback settings pane backed by controller preferences.
class PlaybackSettingsPane extends StatefulWidget {
  const PlaybackSettingsPane({
    super.key,
    required this.controller,
    this.page = PlaybackPage.all,
    this.detectInstallMode,
    this.openDefaultApps,
  });

  final VelaPlayerController controller;
  final PlaybackPage page;
  final Future<UpdateInstallMode?> Function()? detectInstallMode;
  final Future<bool> Function()? openDefaultApps;

  @override
  State<PlaybackSettingsPane> createState() => _PlaybackSettingsPaneState();
}

class _PlaybackSettingsPaneState extends State<PlaybackSettingsPane> {
  VelaPlayerController get controller => widget.controller;
  bool _customRewind = false;
  late final _installMode = _detectInstallMode();

  Future<UpdateInstallMode?> _detectInstallMode() async {
    try {
      final detect = widget.detectInstallMode;
      if (detect != null) return await detect();
      if (Platform.isWindows) return await detectUpdateInstallMode();
    } catch (_) {
      // A missing or inconsistent installation record leaves the row hidden.
    }
    return null;
  }

  Future<void> _openDefaultApps() async {
    try {
      final open = widget.openDefaultApps;
      if (open != null) {
        if (await open()) return;
      } else {
        final launcher = await Process.run(
          'rundll32.exe',
          const ['url.dll,FileProtocolHandler', 'ms-settings:defaultapps'],
        ).timeout(const Duration(seconds: 5));
        if (launcher.exitCode == 0) return;
      }
    } catch (_) {
      // Windows Settings can be unavailable on managed desktops.
    }
    if (mounted) {
      controller.pushToast('无法打开系统设置，可在 Windows 设置中搜索「默认应用」');
    }
  }
  Future<void> _setAllowOverwolfOverlay(bool value) async {
    final owner = controller;
    final store = owner.settingsStore;
    final saving = store.setAllowOverwolfOverlay(value,
        canWrite: () => !owner.isDisposed && (owner.library?.allowsProfileWrites ?? true));
    final revision = store.overlayRevision;
    try {
      await saving;
    } catch (_) {
      if (mounted && identical(controller, owner) && revision == store.overlayRevision) {
        owner.pushToast('未能保存 Overwolf 叠加层设置，请重试');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        controller,
        controller.playbackPreferencesNotifier,
        controller.hwdecPolicyNotifier,
        controller.runtimePreferencesListenable,
        controller.settingsStore.allowOverwolfOverlay,
      ]),
      builder: (context, _) {
        final slot = controller.activeSlotSpec;
        final prefs = controller.playbackPreferencesNotifier.value;
        final hwdec = controller.hwdecPolicyNotifier.value;
        final runtimePrefs = controller.runtimePreferencesListenable.value;
        void save(PlaybackPreferences value) {
          unawaited(controller.setPlaybackPreferences(value));
        }
        PlaybackPreferences currentPreferences() =>
            controller.playbackPreferencesNotifier.value;

        const rowPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
        const switchPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 2);

        final all = widget.page == PlaybackPage.all;
        final sections = <Widget>[
            if (all || widget.page == PlaybackPage.playback) ...[
              const ControlCenterSectionTitle(title: '续播与连播'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  ControlCenterSwitchRow(
                    label: '自动续播上次位置',
                    value: prefs.autoResumeLastPosition,
                    switchKey: const ValueKey('playback-auto-resume-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        save(prefs.copyWith(autoResumeLastPosition: value)),
                  ),
                  if (prefs.autoResumeLastPosition) ...[
                    Padding(padding: rowPadding, child: _PlaybackChoice<int>(
                      label: '续播回退',
                      value: _customRewind || !const [0, 3, 5, 10].contains(prefs.resumeRewindSeconds) ? -1 : prefs.resumeRewindSeconds,
                      values: const [0, 3, 5, 10, -1],
                      displayLabel: (n) => n < 0 ? '自定义' : n == 0 ? '关闭' : '$n 秒',
                      onChanged: (n) {
                        setState(() => _customRewind = n < 0);
                        if (n >= 0) save(currentPreferences().copyWith(resumeRewindSeconds: n));
                      },
                    )),
                    if (_customRewind || !const [0, 3, 5, 10].contains(prefs.resumeRewindSeconds))
                      Padding(padding: rowPadding, child: _PlaybackTextSetting(
                        label: '回退秒数', hint: '0–120', initialValue: '${prefs.resumeRewindSeconds}',
                        onApply: (text) {
                          final n = int.tryParse(text.trim());
                          if (n == null || n < 0 || n > 120) {
                            controller.pushToast('请输入 0 到 120 之间的整数秒数');
                            return;
                          }
                          save(currentPreferences().copyWith(resumeRewindSeconds: n));
                        },
                      )),
                  ],
                  Padding(padding: rowPadding, child: _PlaybackChoice<bool>(
                    label: '多版本选源',
                    value: prefs.preferQualitySource,
                    values: const [false, true],
                    displayLabel: (quality) => quality ? '画质优先' : '连续性优先',
                    onChanged: (quality) => save(currentPreferences().copyWith(preferQualitySource: quality)),
                  )),
                  ControlCenterSwitchRow(
                    label: '自动连播下一集',
                    value: controller.autoNextEnabled,
                    switchKey: const ValueKey<String>('playback-auto-next-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        unawaited(controller.setAutoNextEnabled(value)),
                  ),
                  if (controller.autoNextEnabled)
                    ControlCenterSwitchRow(
                      label: '自动连播跳过非正片',
                      value: prefs.skipNonMainFeatureOnAutoNext,
                      switchKey: const ValueKey('playback-skip-non-main-feature-switch'),
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: (value) => save(
                        currentPreferences().copyWith(
                          skipNonMainFeatureOnAutoNext: value,
                        ),
                      ),
                    ),
                  ControlCenterSwitchRow(
                    label: '自动跳过片头 / 片尾',
                    value: prefs.autoSkipOpEd,
                    switchKey: const ValueKey('playback-auto-skip-op-ed-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        unawaited(controller.setAutoSkipOpEd(value)),
                  ),
                ],
              ),
              const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '自动暂停'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  ControlCenterSwitchRow(
                    label: '窗口最小化时自动暂停',
                    value: prefs.pauseOnMinimize,
                    switchKey: const ValueKey('playback-pause-on-minimize-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        save(prefs.copyWith(pauseOnMinimize: value)),
                  ),
                  ControlCenterSwitchRow(
                    label: '音频设备断开时自动暂停',
                    value: prefs.pauseOnAudioDeviceDisconnect,
                    switchKey: const ValueKey('playback-pause-on-audio-disconnect-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => save(
                      currentPreferences().copyWith(
                        pauseOnAudioDeviceDisconnect: value,
                      ),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '锁屏或系统休眠时自动暂停',
                    value: prefs.pauseOnSystemLock,
                    switchKey: const ValueKey('playback-pause-on-system-lock-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => save(
                      currentPreferences().copyWith(pauseOnSystemLock: value),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '进度条'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  ControlCenterSwitchRow(
                    label: '进度条缩略图预览',
                    description: '悬停或拖动进度条时显示预览画面',
                    value: prefs.seekThumbnailPreviewEnabled,
                    switchKey: const ValueKey('playback-thumbnail-preview-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => save(
                      prefs.copyWith(seekThumbnailPreviewEnabled: value),
                    ),
                  ),
                ],
              ),
            ],
            if (all || widget.page == PlaybackPage.startup) ...[
              if (all) const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '启动与资源占用'),
              FutureBuilder<UpdateInstallMode?>(
                future: _installMode,
                builder: (context, snapshot) => ControlCenterGroupedCard(
                  children: <Widget>[
                    ControlCenterSwitchRow(
                      label: '允许双开',
                      description: '多实例会额外占用显存，端口可能冲突',
                      value: runtimePrefs.allowMultiInstance,
                      switchKey: const ValueKey('playback-allow-multi-instance'),
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: (value) =>
                          unawaited(controller.setAllowMultiInstance(value)),
                    ),
                    ControlCenterSwitchRow(
                      label: '跳过启动动画',
                      description: '启动后直接进入主页',
                      value: runtimePrefs.skipStartupSplash,
                      switchKey: const ValueKey(
                        'playback-skip-startup-splash-switch',
                      ),
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: (value) =>
                          unawaited(controller.setSkipStartupSplash(value)),
                    ),
                    ControlCenterToggle(
                      switchKey: const ValueKey('playback-low-memory-mode'),
                      title: const Text('低内存模式'),
                      subtitle: const Text('开播不自动匹配弹幕，手动搜索时才启动弹幕服务'),
                      value: runtimePrefs.lowMemoryMode,
                      contentPadding: switchPadding,
                      onChanged: (value) =>
                          unawaited(controller.setLowMemoryMode(value)),
                    ),
                    if (runtimePrefs.lowMemoryMode)
                      ControlCenterToggle(
                        switchKey: const ValueKey(
                          'playback-low-memory-reduce-motion',
                        ),
                        title: const Text('减弱动画'),
                        subtitle: const Text('关闭位移和缩放，缩短淡入淡出'),
                        value: runtimePrefs.lowMemoryReduceMotion,
                        contentPadding: const EdgeInsets.fromLTRB(36, 2, 16, 2),
                        onChanged: (value) => unawaited(
                          controller.setLowMemoryReduceMotion(value),
                        ),
                      ),
                    if (snapshot.data == UpdateInstallMode.installer)
                      Padding(
                        padding: rowPadding,
                        child: VelaSettingRow(
                          label: '系统默认应用',
                          control: Align(
                            alignment: Alignment.centerRight,
                            child: ControlCenterActionButton(
                              buttonKey: const ValueKey(
                                'playback-system-default-apps',
                              ),
                              variant: ControlCenterActionVariant.text,
                              label: '打开 Windows 设置',
                              onPressed: _openDefaultApps,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (all || widget.page == PlaybackPage.video) ...[
              if (all) const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '解码与显示'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  ControlCenterSwitchRow(
                    label: '允许增强时倍速',
                    description: '超分或补帧激活时仍可调倍速，默认锁定 1.0x',
                    value: controller.allowSpeedWithEnhancement,
                    switchKey: const ValueKey<String>('playback-allow-speed-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => unawaited(
                      controller.setAllowSpeedWithEnhancement(value),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '硬件解码',
                    value: prefs.hwdecEnabled,
                    switchKey: const ValueKey('playback-hwdec-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        save(prefs.copyWith(hwdecEnabled: value)),
                  ),
                  Padding(
                    padding: rowPadding,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _PlaybackChoice<PlanBHwdecMode>(
                          label: '解码器',
                          description: prefs.hwdecEnabled ? null : '开启硬件解码后可选择解码器',
                          value: prefs.hwdecMode,
                          values: PlanBHwdecMode.values,
                          displayLabel: (mode) => mode.displayLabel,
                          onChanged: prefs.hwdecEnabled
                              ? (mode) => save(prefs.copyWith(hwdecMode: mode))
                              : null,
                        ),
                        if (hwdec.forcedByEnhancement &&
                            controller.activeSlot != 0)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              'AI 增强运行中，已自动锁定 nvdec 防显存冲突；切回原画自动恢复',
                              key: const ValueKey('playback-hwdec-r1'),
                              style: TextStyle(
                                color: VelaAppearanceScope.of(context).statusFg(kControlCenterWarning),
                                fontSize: VelaTypographyTokens.label,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: rowPadding,
                    child: _PlaybackChoice<VideoAspectPreset>(
                      label: '默认视频画面比例',
                      value: prefs.defaultAspectPreset,
                      values: VideoAspectPreset.values,
                      displayLabel: (preset) => preset.displayLabel,
                      onChanged: (preset) =>
                          save(prefs.copyWith(defaultAspectPreset: preset)),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '截图包含字幕',
                    value: prefs.screenshotIncludeSubtitles,
                    switchKey: const ValueKey('playback-screenshot-subtitles-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => unawaited(
                      controller.setScreenshotIncludeSubtitles(value),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '截图同时复制到系统剪贴板',
                    value: prefs.screenshotCopyToClipboard,
                    switchKey: const ValueKey('playback-screenshot-copy-to-clipboard-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) => save(
                      currentPreferences().copyWith(
                        screenshotCopyToClipboard: value,
                      ),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '允许 Overwolf 游戏叠加层',
                    description: '部分环境下，Overwolf 叠加层可能导致播放器启动异常。建议保持关闭，仅影响 Vela。'
                        '下次启动 Vela 时生效。',
                    value: controller.settingsStore.allowOverwolfOverlay.value,
                    switchKey: const ValueKey('playback-allow-overwolf-overlay-switch'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: _setAllowOverwolfOverlay,
                  ),
                ],
              ),
              const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '当前活动槽位'),
              ControlCenterCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ControlCenterKeyValue(
                      label: '槽位',
                      value: qualitySlotPrimaryLabel(slot),
                      highlight: true,
                    ),
                    ControlCenterKeyValue(
                      label: '画质方案',
                      // Never surface the developer tier enum
                      // (`passthrough` / `flagship` / …): plain Chinese only.
                      value: qualitySlotModelSubtitle(slot) ?? '原画直通',
                    ),
                    ControlCenterKeyValue(
                      label: '超分 / 补帧',
                      value: '${slot.usesUpscale ? '超分' : '未超分'} · '
                          '${slot.usesRife ? 'RIFE' : '未补帧'}',
                    ),
                    ControlCenterKeyValue(
                      label: '倍速锁',
                      value: controller.speedLocked ? '锁定 1.0x' : '未锁定',
                      highlight: controller.speedLocked,
                    ),
                    if (controller.speedLocked)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '增强槽位激活时锁定 1.0x，可在上方开启「允许增强时倍速」',
                          style: controlCenterTextTheme(context).bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
            ],
            if (all || widget.page == PlaybackPage.fonts) ...[
              if (all) const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '界面字体'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  Padding(
                    padding: rowPadding,
                    child: _PlaybackChoice<AppFontPreset>(
                      label: '全局字体',
                      value: prefs.fontConfig.preset,
                      values: AppFontPreset.values,
                      displayLabel: (preset) =>
                          preset == AppFontPreset.microsoftYaHeiUi
                          ? '${preset.displayLabel}（默认）'
                          : preset.displayLabel,
                      onChanged: (preset) => save(
                        prefs.copyWith(
                          fontConfig: AppFontConfig(
                            preset: preset,
                            customFamilyName: prefs.fontConfig.customFamilyName,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (prefs.fontConfig.preset == AppFontPreset.custom)
                    Padding(
                      padding: rowPadding,
                      child: _PlaybackTextSetting(
                        key: const ValueKey('playback-custom-font'),
                        label: '本机字体名',
                        initialValue: prefs.fontConfig.customFamilyName,
                        onApply: (family) => save(
                          prefs.copyWith(
                            fontConfig: AppFontConfig(
                              preset: AppFontPreset.custom,
                              customFamilyName: family.trim(),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
            if (all || widget.page == PlaybackPage.audio) ...[
              if (all) const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '音轨选择'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  Padding(
                    padding: rowPadding,
                    child: _PlaybackTextSetting(
                      key: const ValueKey('playback-audio-languages'),
                      label: '默认音轨语言',
                      hint: 'jpn, zh, en',
                      initialValue: prefs.preferredAudioLanguages.join(', '),
                      onApply: (value) => save(
                        prefs.copyWith(
                          preferredAudioLanguages: _parseLanguages(value),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '按优先级输入语言代码，用逗号分隔。下次开片时应用，同系列手动选择优先。',
                style: controlCenterTextTheme(context).bodySmall,
              ),
            ],
            if (all || widget.page == PlaybackPage.subtitles) ...[
              if (all) const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '语言与字体'),
              ControlCenterGroupedCard(
                children: <Widget>[
                  Padding(
                    padding: rowPadding,
                    child: _PlaybackTextSetting(
                      key: const ValueKey('playback-subtitle-languages'),
                      label: '默认字幕语言',
                      hint: 'zh-Hans, zh-Hant, en',
                      initialValue: prefs.preferredSubtitleLanguages.join(', '),
                      onApply: (value) => save(
                        prefs.copyWith(
                          preferredSubtitleLanguages: _parseLanguages(value),
                        ),
                      ),
                    ),
                  ),
                  ControlCenterSwitchRow(
                    label: '自动加载同目录 Fonts 字体',
                    description: '载入视频同级 Fonts/ 目录的字体，切换剧集时自动更新',
                    value: prefs.subtitlePresentation.autoLoadSiblingFonts,
                    switchKey: const ValueKey('playback-sibling-fonts'),
                    card: false,
                    contentPadding: switchPadding,
                    onChanged: (value) =>
                        unawaited(controller.setAutoLoadSiblingFonts(value)),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '按优先级输入语言代码，用逗号分隔。下次开片时应用，同系列手动选择优先。',
                style: controlCenterTextTheme(context).bodySmall,
              ),
            ],
        ];
        if (widget.page == PlaybackPage.fonts || widget.page == PlaybackPage.audio) {
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [...sections, const SizedBox(height: 28)]);
        }
        return ControlCenterPanelBody(
          key: ValueKey('control-center-${all ? 'playback' : widget.page.name}-pane'),
          children: sections,
        );
      },
    );
  }

  static List<String> _parseLanguages(String value) => value
      .split(RegExp(r'[,，\s]+'))
      .where((tag) => RegExp(r'^[a-zA-Z0-9]+(-[a-zA-Z0-9]+)*$').hasMatch(tag))
      .toSet()
      .toList();
}

class _PlaybackChoice<T> extends StatelessWidget {
  const _PlaybackChoice({
    required this.label,
    this.description,
    required this.value,
    required this.values,
    required this.displayLabel,
    required this.onChanged,
  });

  final String label;
  final String? description;
  final T value;
  final List<T> values;
  final String Function(T) displayLabel;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    return VelaSettingRow(
      label: label,
      description: description,
      control: ControlCenterDropdown<T>(
        label: label,
        value: value,
        items: [for (final option in values) ControlCenterOption(option, displayLabel(option))],
        onChanged: onChanged,
      ),
    );
  }
}

class _PlaybackTextSetting extends StatefulWidget {
  const _PlaybackTextSetting({
    super.key,
    required this.label,
    required this.initialValue,
    required this.onApply,
    this.hint,
  });

  final String label;
  final String initialValue;
  final String? hint;
  final ValueChanged<String> onApply;

  @override
  State<_PlaybackTextSetting> createState() => _PlaybackTextSettingState();
}

class _PlaybackTextSettingState extends State<_PlaybackTextSetting> {
  late final _text = controlCenterDraftController(
    context,
    widget.key ?? widget.label,
    () => widget.initialValue,
  );

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return VelaSettingRow(
      label: widget.label,
      control: Semantics(
        label: widget.label,
        child: ControlCenterTextField(
          controller: _text,
          hintText: widget.hint,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 38,
            minHeight: 38,
          ),
          suffixIcon: IconButton(
            tooltip: '应用${widget.label}',
            iconSize: 18,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 38, height: 38),
            style: IconButton.styleFrom(
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            icon: const Icon(Icons.check_rounded),
            onPressed: () => widget.onApply(_text.text),
          ),
          onSubmitted: widget.onApply,
        ),
      ),
    );
  }
}
