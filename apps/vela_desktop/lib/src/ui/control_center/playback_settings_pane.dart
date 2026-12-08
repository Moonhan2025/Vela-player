import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/vela_player_controller.dart';
import '../../update/windows_update_handoff.dart';
import '../appearance_tokens_ext.dart';
import '../slot_labels.dart';
import 'control_center_widgets.dart';

/// Shell-less playback settings pane backed by controller preferences.
class PlaybackSettingsPane extends StatefulWidget {
  const PlaybackSettingsPane({
    super.key,
    required this.controller,
    this.detectInstallMode,
    this.openDefaultApps,
  });

  final VelaPlayerController controller;
  final Future<UpdateInstallMode?> Function()? detectInstallMode;
  final Future<bool> Function()? openDefaultApps;

  @override
  State<PlaybackSettingsPane> createState() => _PlaybackSettingsPaneState();
}

class _PlaybackSettingsPaneState extends State<PlaybackSettingsPane> {
  VelaPlayerController get controller => widget.controller;
  late final _installMode = _detectInstallMode();

  Future<UpdateInstallMode?> _detectInstallMode() async {
    try {
      final detect = widget.detectInstallMode;
      if (detect != null) return await detect();
      if (Platform.isWindows) return await WindowsUpdateHandoff().detectMode();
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

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        controller,
        controller.playbackPreferencesNotifier,
        controller.hwdecPolicyNotifier,
        controller.runtimePreferencesListenable,
      ]),
      builder: (context, _) {
        final slot = controller.activeSlotSpec;
        final prefs = controller.playbackPreferencesNotifier.value;
        final hwdec = controller.hwdecPolicyNotifier.value;
        final runtimePrefs = controller.runtimePreferencesListenable.value;
        final tokens = VelaAppearanceScope.of(context);
        void save(PlaybackPreferences value) {
          unawaited(controller.setPlaybackPreferences(value));
        }
        PlaybackPreferences currentPreferences() =>
            controller.playbackPreferencesNotifier.value;

        return ControlCenterPanelBody(
          key: const ValueKey<String>('control-center-playback-pane'),
          children: <Widget>[
            const ControlCenterSectionTitle(title: '播放行为'),
            ControlCenterSwitchRow(
              label: '自动连播下一集',
              description: '片尾无提示直接切换，默认开启',
              value: controller.autoNextEnabled,
              switchKey: const ValueKey<String>('playback-auto-next-switch'),
              onChanged: (value) =>
                  unawaited(controller.setAutoNextEnabled(value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '自动连播跳过非正片',
              value: prefs.skipNonMainFeatureOnAutoNext,
              switchKey: const ValueKey('playback-skip-non-main-feature-switch'),
              onChanged: (value) => save(
                currentPreferences().copyWith(skipNonMainFeatureOnAutoNext: value),
              ),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '允许增强时倍速',
              description: '超分或补帧激活时仍可调倍速，默认锁定 1.0x',
              value: controller.allowSpeedWithEnhancement,
              switchKey: const ValueKey<String>('playback-allow-speed-switch'),
              onChanged: (value) => unawaited(
                controller.setAllowSpeedWithEnhancement(value),
              ),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '自动续播上次位置',
              value: prefs.autoResumeLastPosition,
              switchKey: const ValueKey('playback-auto-resume-switch'),
              onChanged: (value) => save(prefs.copyWith(autoResumeLastPosition: value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '窗口最小化时自动暂停',
              value: prefs.pauseOnMinimize,
              switchKey: const ValueKey('playback-pause-on-minimize-switch'),
              onChanged: (value) => save(prefs.copyWith(pauseOnMinimize: value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '音频设备断开时自动暂停',
              value: prefs.pauseOnAudioDeviceDisconnect,
              switchKey: const ValueKey('playback-pause-on-audio-disconnect-switch'),
              onChanged: (value) => save(
                currentPreferences().copyWith(pauseOnAudioDeviceDisconnect: value),
              ),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '锁屏或系统休眠时自动暂停',
              value: prefs.pauseOnSystemLock,
              switchKey: const ValueKey('playback-pause-on-system-lock-switch'),
              onChanged: (value) => save(
                currentPreferences().copyWith(pauseOnSystemLock: value),
              ),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '进度条缩略图预览',
              description: '悬停或拖动进度条时显示预览画面',
              value: prefs.seekThumbnailPreviewEnabled,
              switchKey: const ValueKey('playback-thumbnail-preview-switch'),
              onChanged: (value) => save(prefs.copyWith(seekThumbnailPreviewEnabled: value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '自动跳过片头 / 片尾',
              value: prefs.autoSkipOpEd,
              switchKey: const ValueKey('playback-auto-skip-op-ed-switch'),
              onChanged: (value) => unawaited(controller.setAutoSkipOpEd(value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '允许双开',
              description: '多实例会额外占用显存，端口可能冲突',
              value: runtimePrefs.allowMultiInstance,
              switchKey: const ValueKey('playback-allow-multi-instance'),
              onChanged: (value) =>
                  unawaited(controller.setAllowMultiInstance(value)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '跳过启动动画',
              description: '启动后直接进入主页',
              value: runtimePrefs.skipStartupSplash,
              switchKey: const ValueKey('playback-skip-startup-splash-switch'),
              onChanged: (value) =>
                  unawaited(controller.setSkipStartupSplash(value)),
            ),
            const SizedBox(height: 10),
            ControlCenterCard(
              padding: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  ControlCenterToggle(
                    switchKey: const ValueKey('playback-low-memory-mode'),
                    title: const Text('低内存模式'),
                    subtitle: const Text('开播不自动匹配弹幕，手动搜索时才启动弹幕服务'),
                    value: runtimePrefs.lowMemoryMode,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 2,
                    ),
                    onChanged: (value) =>
                        unawaited(controller.setLowMemoryMode(value)),
                  ),
                  if (runtimePrefs.lowMemoryMode) ...<Widget>[
                    Divider(
                      height: 1,
                      thickness: 1,
                      color: tokens.hairlineBorderColor,
                    ),
                    ControlCenterToggle(
                      switchKey: const ValueKey(
                        'playback-low-memory-reduce-motion',
                      ),
                      title: const Text('减弱动画'),
                      subtitle: const Text('关闭位移和缩放，缩短淡入淡出'),
                      value: runtimePrefs.lowMemoryReduceMotion,
                      contentPadding: const EdgeInsets.fromLTRB(28, 2, 14, 2),
                      onChanged: (value) => unawaited(
                        controller.setLowMemoryReduceMotion(value),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            FutureBuilder<UpdateInstallMode?>(
              future: _installMode,
              builder: (context, snapshot) {
                if (snapshot.data != UpdateInstallMode.installer) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: ControlCenterCard(
                    child: VelaSettingRow(
                      label: '系统默认应用',
                      control: Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          key: const ValueKey('playback-system-default-apps'),
                          style: TextButton.styleFrom(
                            foregroundColor: tokens.accentColor,
                            textStyle: const TextStyle(
                              fontSize: VelaTypographyTokens.label,
                            ),
                          ),
                          onPressed: _openDefaultApps,
                          child: const Text('打开 Windows 设置'),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '视频'),
            ControlCenterSwitchRow(
              label: '硬件解码',
              value: prefs.hwdecEnabled,
              switchKey: const ValueKey('playback-hwdec-switch'),
              onChanged: (value) => save(prefs.copyWith(hwdecEnabled: value)),
            ),
            const SizedBox(height: 10),
            _PlaybackChoice<PlanBHwdecMode>(
              label: '解码器',
              value: prefs.hwdecMode,
              values: PlanBHwdecMode.values,
              displayLabel: (mode) => mode.displayLabel,
              onChanged: prefs.hwdecEnabled
                  ? (mode) => save(prefs.copyWith(hwdecMode: mode))
                  : null,
            ),
            if (hwdec.forcedByEnhancement && controller.activeSlot != 0)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'AI 增强运行中，已自动锁定 nvdec 防显存冲突；切回原画自动恢复',
                  key: ValueKey('playback-hwdec-r1'),
                  style: TextStyle(
                    color: kControlCenterWarning,
                    fontSize: VelaTypographyTokens.label,
                  ),
                ),
              ),
            const SizedBox(height: 10),
            _PlaybackChoice<VideoAspectPreset>(
              label: '默认视频画面比例',
              value: prefs.defaultAspectPreset,
              values: VideoAspectPreset.values,
              displayLabel: (preset) => preset.displayLabel,
              onChanged: (preset) => save(prefs.copyWith(defaultAspectPreset: preset)),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '截图包含字幕',
              value: prefs.screenshotIncludeSubtitles,
              switchKey: const ValueKey('playback-screenshot-subtitles-switch'),
              onChanged: (value) => unawaited(
                controller.setScreenshotIncludeSubtitles(value),
              ),
            ),
            const SizedBox(height: 10),
            ControlCenterSwitchRow(
              label: '截图同时复制到系统剪贴板',
              value: prefs.screenshotCopyToClipboard,
              switchKey: const ValueKey('playback-screenshot-copy-to-clipboard-switch'),
              onChanged: (value) => save(
                currentPreferences().copyWith(screenshotCopyToClipboard: value),
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '界面字体'),
            _PlaybackChoice<AppFontPreset>(
              label: '全局字体',
              value: prefs.fontConfig.preset,
              values: AppFontPreset.values,
              displayLabel: (preset) => preset == AppFontPreset.microsoftYaHeiUi
                  ? '${preset.displayLabel}（默认）'
                  : preset.displayLabel,
              onChanged: (preset) => save(prefs.copyWith(fontConfig: AppFontConfig(
                preset: preset,
                customFamilyName: prefs.fontConfig.customFamilyName,
              ))),
            ),
            if (prefs.fontConfig.preset == AppFontPreset.custom) ...[
              const SizedBox(height: 10),
              _PlaybackTextSetting(
                key: const ValueKey('playback-custom-font'),
                label: '本机字体名',
                initialValue: prefs.fontConfig.customFamilyName,
                onApply: (family) => save(prefs.copyWith(fontConfig: AppFontConfig(
                  preset: AppFontPreset.custom,
                  customFamilyName: family.trim(),
                ))),
              ),
            ],
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '音轨与字幕'),
            ControlCenterSwitchRow(
              label: '自动加载同目录 Fonts 字体',
              description: '载入视频同级 Fonts/ 目录的字体，切换剧集时自动更新',
              value: prefs.subtitlePresentation.autoLoadSiblingFonts,
              switchKey: const ValueKey('playback-sibling-fonts'),
              onChanged: (value) =>
                  unawaited(controller.setAutoLoadSiblingFonts(value)),
            ),
            const SizedBox(height: 10),
            _PlaybackTextSetting(
              key: const ValueKey('playback-audio-languages'),
              label: '默认音轨语言',
              hint: 'jpn, zh, en',
              initialValue: prefs.preferredAudioLanguages.join(', '),
              onApply: (value) => save(prefs.copyWith(
                preferredAudioLanguages: _parseLanguages(value),
              )),
            ),
            const SizedBox(height: 10),
            _PlaybackTextSetting(
              key: const ValueKey('playback-subtitle-languages'),
              label: '默认字幕语言',
              hint: 'zh-Hans, zh-Hant, en',
              initialValue: prefs.preferredSubtitleLanguages.join(', '),
              onApply: (value) => save(prefs.copyWith(
                preferredSubtitleLanguages: _parseLanguages(value),
              )),
            ),
            const SizedBox(height: 8),
            const Text(
              '按优先级输入语言代码，用逗号分隔。下次开片时应用，同系列手动选择优先。',
              style: TextStyle(
                color: Colors.white54,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
            const SizedBox(height: 10),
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
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: Text(
                        '增强槽位激活时锁定 1.0x，可在上方开启「允许增强时倍速」',
                        style: controlCenterSecondaryText,
                      ),
                    ),
                ],
              ),
            ),
          ],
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
    required this.value,
    required this.values,
    required this.displayLabel,
    required this.onChanged,
  });

  final String label;
  final T value;
  final List<T> values;
  final String Function(T) displayLabel;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    return VelaSettingRow(
      label: label,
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
  late final _text = TextEditingController(text: widget.initialValue);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return VelaSettingRow(
      label: widget.label,
      control: Semantics(
        label: widget.label,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: TextField(
            controller: _text,
            textAlignVertical: TextAlignVertical.center,
            style: const TextStyle(fontSize: VelaTypographyTokens.label),
            decoration: InputDecoration(
              hintText: widget.hint,
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 10,
              ),
              border: InputBorder.none,
              suffixIconConstraints: const BoxConstraints(
                minWidth: 38,
                minHeight: 38,
              ),
              suffixIcon: IconButton(
                tooltip: '应用${widget.label}',
                iconSize: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 38, height: 38),
                icon: const Icon(Icons.check_rounded),
                onPressed: () => widget.onApply(_text.text),
              ),
            ),
            onSubmitted: widget.onApply,
          ),
        ),
      ),
    );
  }
}
