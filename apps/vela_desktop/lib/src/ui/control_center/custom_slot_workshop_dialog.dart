import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';
import 'custom_slot_risk_dialog.dart';

class CustomSlotWorkshopDialog extends StatefulWidget {
  const CustomSlotWorkshopDialog({
    super.key,
    required this.slot,
    required this.globalOverrides,
    this.upscaleModels = const [],
    this.rifeModels = const [],
    this.creating = false,
  });

  final CustomEnhancementSlot slot;
  final GlobalEngineOverrides globalOverrides;
  final List<String> upscaleModels;
  final List<String> rifeModels;
  final bool creating;

  static Future<(CustomEnhancementSlot, GlobalEngineOverrides)?> show(
    BuildContext context, {
    required CustomEnhancementSlot slot,
    required GlobalEngineOverrides globalOverrides,
    required List<String> upscaleModels,
    required List<String> rifeModels,
    required bool creating,
  }) {
    return showControlCenterDialog<(CustomEnhancementSlot, GlobalEngineOverrides)>(
      context: context,
      builder: (_) => CustomSlotWorkshopDialog(
        slot: slot,
        globalOverrides: globalOverrides,
        upscaleModels: upscaleModels,
        rifeModels: rifeModels,
        creating: creating,
      ),
    );
  }

  @override
  State<CustomSlotWorkshopDialog> createState() => _CustomSlotWorkshopDialogState();
}

class _CustomSlotWorkshopDialogState extends State<CustomSlotWorkshopDialog> {
  final _form = GlobalKey<FormState>();
  late var _slot = widget.slot;
  late final _chains = _slot.chains.isEmpty
      ? [CustomEnhancementChain.purePostProcess]
      : _slot.chains.toList();
  late var _global = widget.globalOverrides;
  late var _rawEnabled = _slot.extraRawKeys.isNotEmpty;
  late var _rawText = _slot.extraRawKeys.entries
      .map((entry) => '${entry.key}=${entry.value}').join('\n');

  VelaVisualTokens get _tokens => VelaAppearanceScope.of(context);

  void _updateChain(int index, CustomEnhancementChain chain) {
    setState(() => _chains[index] = chain);
  }

  Future<void> _enableRisk(
    bool enabling,
    EnhancementHighRiskFeature feature,
    VoidCallback update,
  ) async {
    if (enabling && !await CustomSlotRiskDialog.confirm(context, feature)) return;
    if (mounted) setState(update);
  }

  void _save(CustomSlotRawIniValidationResult raw) {
    if (!raw.isValid || !_form.currentState!.validate()) return;
    Navigator.pop(context, (
      _slot.copyWith(
        name: _slot.name.trim(),
        note: _slot.note.trim(),
        chains: List.unmodifiable(_chains),
        extraRawKeys: raw.sanitizedKeys,
      ),
      _global,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = _tokens;
    final raw = parseAndValidateCustomSlotRawIni(_rawEnabled ? _rawText : '');
    return Theme(
      data: controlCenterTheme(context, tokens),
      child: AlertDialog(
        backgroundColor: tokens.surfaceColor,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        ),
        title: Text(
          widget.creating ? '新建方案' : '编辑方案',
          style: const TextStyle(fontSize: VelaTypographyTokens.title),
        ),
        content: SizedBox(
          width: 540,
          child: SingleChildScrollView(
            child: Form(
              key: _form,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _field(
                    '名称', _slot.name,
                    (value) => _slot = _slot.copyWith(name: value),
                    maxLength: CustomEnhancementSlot.maxNameLength,
                    validator: (value) => value.trim().isEmpty ? '请输入方案名称' : null,
                  ),
                  _field(
                    '备注', _slot.note,
                    (value) => _slot = _slot.copyWith(note: value),
                    maxLength: CustomEnhancementSlot.maxNoteLength,
                  ),
                  ..._chainBasics(0),
                  const SizedBox(height: 12),
                  const ControlCenterSectionTitle(title: '画面后处理'),
                  ..._postProcess(),
                  const SizedBox(height: 12),
                  _expansion('进阶参数', _advanced(raw)),
                ],
              ),
            ),
          ),
        ),
        actions: [
          ControlCenterActionButton(
            variant: ControlCenterActionVariant.text,
            label: '取消',
            onPressed: () => Navigator.pop(context),
          ),
          ControlCenterActionButton(
            variant: ControlCenterActionVariant.primary,
            label: '保存',
            onPressed: raw.isValid ? () => _save(raw) : null,
          ),
        ],
      ),
    );
  }

  Widget _expansion(String title, List<Widget> children) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    maintainState: true,
    title: Text(title, style: const TextStyle(
      fontSize: VelaTypographyTokens.title,
      fontWeight: FontWeight.w600,
    )),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    shape: const Border(),
    collapsedShape: const Border(),
    children: children,
  );

  Widget _row(String label, Widget child) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: VelaSettingRow(label: label, control: child),
  );

  InputDecoration _inputDecoration({
    String? hint,
    Widget? suffixIcon,
  }) {
    final tokens = _tokens;
    return InputDecoration(
      isDense: true,
      hintText: hint,
      filled: true,
      fillColor: tokens.insetSurfaceColor,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      suffixIcon: suffixIcon,
      border: OutlineInputBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        borderSide: BorderSide(color: tokens.hairlineBorderColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        borderSide: BorderSide(color: tokens.hairlineBorderColor),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        borderSide: BorderSide(color: tokens.accentColor, width: 1.5),
      ),
    );
  }

  Widget _field(
    String label,
    String value,
    ValueChanged<String> onChanged, {
    int? maxLength,
    String? Function(String)? validator,
    String? hint,
  }) => _row(label, TextFormField(
    initialValue: value,
    onChanged: onChanged,
    validator: validator == null ? null : (text) => validator(text ?? ''),
    maxLength: maxLength,
    cursorColor: _tokens.accentColor,
    style: const TextStyle(fontSize: VelaTypographyTokens.body),
    decoration: _inputDecoration(hint: hint),
  ));

  Widget _number(
    String label,
    num value,
    ValueChanged<num> onChanged, {
    required double min,
    double? max,
    bool integer = false,
  }) {
    num? parse(String text) {
      final parsed = integer ? int.tryParse(text.trim()) : double.tryParse(text.trim());
      if (parsed == null || !parsed.isFinite || parsed < min ||
          (max != null && parsed > max)) {
        return null;
      }
      return parsed;
    }
    return _field(
      label, '$value',
      (text) {
        final parsed = parse(text);
        if (parsed != null) onChanged(parsed);
      },
      validator: (text) => parse(text) != null
          ? null
          : max == null ? '请输入不小于 $min 的数值' : '请输入 $min–$max 的数值',
    );
  }

  Widget _choice<T>(
    String label,
    T value,
    Iterable<T> values,
    String Function(T) display,
    ValueChanged<T> change,
  ) => _row(label, ControlCenterDropdown<T>(
    label: label,
    value: value,
    items: [for (final option in values) ControlCenterOption(option, display(option))],
    onChanged: change,
  ));

  Widget _toggle(String label, bool value, ValueChanged<bool> change) =>
      ControlCenterSwitchRow(label: label, value: value, onChanged: change);

  List<Widget> _chainBasics(int index) {
    final chain = _chains[index];
    final model = chain.modelNames.firstOrNull ?? '';
    final factor = switch (chain.effectiveRifeFactor) {
      2 => '2x',
      2.5 => '2.5x',
      3 => '3x',
      _ => '自定义',
    };
    return [
      _toggle('AI 超分', chain.upscale, (enabled) {
        final models = chain.modelNames.isEmpty
            ? [widget.upscaleModels.firstOrNull ?? '']
            : chain.modelNames;
        _updateChain(index, chain.copyWith(upscale: enabled, modelNames: models));
      }),
      if (chain.upscale)
        _modelField(index, 0, model),
      _toggle('RIFE 补帧', chain.rife,
        (enabled) => _updateChain(index, chain.copyWith(rife: enabled))),
      if (chain.rife) ...[
        _choice('补帧倍率', _customRifeFactors.contains(index) ? '自定义' : factor,
          ['2x', '2.5x', '3x', '自定义'], (value) => value, (value) {
            if (value == '自定义') {
              setState(() => _customRifeFactors.add(index));
              return;
            }
            _customRifeFactors.remove(index);
            final (n, d) = switch (value) {
              '2x' => (2, 1),
              '2.5x' => (5, 2),
              _ => (3, 1),
            };
            _updateChain(index, chain.copyWith(
              rifeFactorNumerator: n,
              rifeFactorDenominator: d,
            ));
          }),
        if (factor == '自定义' || _customRifeFactors.contains(index)) ...[
          _number('倍率分子', chain.rifeFactorNumerator,
            (value) => _updateChain(index, _chains[index].copyWith(
              rifeFactorNumerator: value.toInt(),
            )), min: 1, integer: true),
          _number('倍率分母', chain.rifeFactorDenominator,
            (value) => _updateChain(index, _chains[index].copyWith(
              rifeFactorDenominator: value.toInt(),
            )), min: 1, integer: true),
        ],
      ],
    ];
  }

  final _customRifeFactors = <int>{};

  Widget _modelField(int index, int stage, String model) => _modelInput(
    stage == 0 ? '主超分模型' : '第 ${stage + 1} 级模型',
    model,
    widget.upscaleModels,
    (name) {
      final chain = _chains[index];
      final names = chain.modelNames.toList();
      if (stage == names.length) names.add('');
      names[stage] = name.trim();
      _updateChain(index, chain.copyWith(modelNames: names));
    },
  );

  Widget _modelInput(
    String label,
    String model,
    List<String> choices,
    ValueChanged<String> change,
  ) => _row(label, _WorkshopModelInput(
    value: model,
    label: label,
    choices: choices,
    onChanged: change,
  ));

  List<Widget> _postProcess() {
    final post = _slot.postProcess;
    void update(MpvPostProcessConfig value) {
      setState(() => _slot = _slot.copyWith(postProcess: value));
    }
    Widget slider(String label, double value, double min, double max, int divisions,
        ValueChanged<double> change) => _row(
      '$label ${value.toStringAsFixed(divisions == 40 ? 1 : 0)}',
      SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: _tokens.accentColor,
          thumbColor: _tokens.accentColor,
          inactiveTrackColor: Colors.white12,
          overlayColor: _tokens.accentColor.withValues(alpha: 0.14),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
          trackHeight: 3,
        ),
        child: Slider(
          value: value,
          min: min,
          max: max,
          divisions: divisions,
          onChanged: change,
        ),
      ),
    );
    return [
      _toggle('去色带', post.deband, (value) => update(post.copyWith(deband: value))),
      if (post.deband) ...[
        slider('迭代次数', post.debandIterations.toDouble(), 1, 4, 3,
          (value) => update(post.copyWith(debandIterations: value.round()))),
        slider('去色带阈值', post.debandThreshold, 0, 128, 128,
          (value) => update(post.copyWith(debandThreshold: value))),
        slider('去色带范围', post.debandRange, 1, 64, 63,
          (value) => update(post.copyWith(debandRange: value))),
        slider('去色带颗粒', post.debandGrain, 0, 64, 64,
          (value) => update(post.copyWith(debandGrain: value))),
      ],
      slider('锐化', post.sharpen, -2, 2, 40,
        (value) => update(post.copyWith(sharpen: value))),
      _choice('缩放算法', post.scalePreset, MpvScalePreset.values,
        (value) => value.displayLabel,
        (value) => update(post.copyWith(scalePreset: value))),
      slider('亮度', post.brightness.toDouble(), -100, 100, 200,
        (value) => update(post.copyWith(brightness: value.round()))),
      slider('对比度', post.contrast.toDouble(), -100, 100, 200,
        (value) => update(post.copyWith(contrast: value.round()))),
      slider('饱和度', post.saturation.toDouble(), -100, 100, 200,
        (value) => update(post.copyWith(saturation: value.round()))),
      slider('伽马', post.gamma.toDouble(), -100, 100, 200,
        (value) => update(post.copyWith(gamma: value.round()))),
      _choice('HDR 色调映射', post.toneMapping, MpvToneMapping.values,
        (value) => value.displayLabel,
        (value) => update(post.copyWith(toneMapping: value))),
      _row('本地 GLSL', ControlCenterActionButton(
        variant: ControlCenterActionVariant.secondary,
        label: '选择着色器',
        onPressed: _pickShaders,
      )),
      for (final path in post.glslShaderPaths)
        VelaSettingRow(
          label: path.split(RegExp(r'[/\\]')).last,
          control: Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: '移除着色器',
              onPressed: () => update(post.copyWith(glslShaderPaths: [
                for (final other in post.glslShaderPaths)
                  if (other != path) other,
              ])),
              icon: const Icon(Icons.close),
            ),
          ),
        ),
    ];
  }

  Future<void> _pickShaders() async {
    final files = await openFiles(acceptedTypeGroups: const [
      XTypeGroup(label: 'GLSL 着色器', extensions: ['glsl', 'hook']),
    ]);
    if (!mounted || files.isEmpty) return;
    final post = _slot.postProcess;
    setState(() => _slot = _slot.copyWith(postProcess: post.copyWith(
      glslShaderPaths: {
        ...post.glslShaderPaths,
        for (final file in files) file.path,
      }.toList(),
    )));
  }

  List<Widget> _advanced(CustomSlotRawIniValidationResult raw) => [
    ControlCenterSwitchRow(
      label: '解除 1080p / 31 fps 保护',
      description: '放开引擎的 540p 下限，按本方案的条件链处理 360p 和 480p',
      value: _slot.unlockRangeEnvelope,
      onChanged: (value) => _enableRisk(
        value, EnhancementHighRiskFeature.unlockRangeEnvelope,
        () => _slot = _slot.copyWith(unlockRangeEnvelope: value),
      ),
    ),
    for (var index = 0; index < _chains.length; index++)
      _expansion('条件链 ${index + 1}', [
        if (index > 0) ..._chainBasics(index),
        ..._chainDetails(index),
        if (index > 0 && index == _chains.length - 1)
          TextButton(
            onPressed: () => setState(() {
              _chains.removeLast();
              _customRifeFactors.remove(index);
            }),
            child: Text('移除条件链 ${index + 1}'),
          ),
      ]),
    TextButton.icon(
      onPressed: _chains.length >= CustomEnhancementSlot.maxChains ? null : () {
        setState(() => _chains.add(CustomEnhancementChain.purePostProcess));
      },
      icon: const Icon(Icons.add, size: 16),
      label: const Text('添加条件链'),
    ),
    _toggle('实验方案', _slot.isExperimental,
      (value) => setState(() => _slot = _slot.copyWith(isExperimental: value))),
    _choice('倍速策略', _slot.speedPolicy, CustomSlotSpeedPolicy.values,
      (value) => switch (value) {
        CustomSlotSpeedPolicy.followGlobalLock => '跟随全局',
        CustomSlotSpeedPolicy.alwaysLock1x => '锁定 1.0x',
        CustomSlotSpeedPolicy.allowSpeed => '允许倍速',
      }, (value) => setState(() => _slot = _slot.copyWith(speedPolicy: value))),
    _toggle('单槽 Raw INI', _rawEnabled,
      (value) => _enableRisk(value, EnhancementHighRiskFeature.rawSlotIni,
        () => _rawEnabled = value)),
    if (_rawEnabled) ...[
      TextFormField(
        key: const ValueKey('custom-slot-raw-ini'),
        initialValue: _rawText,
        onChanged: (text) => setState(() => _rawText = text),
        minLines: 3,
        maxLines: 6,
        cursorColor: _tokens.accentColor,
        style: const TextStyle(fontSize: VelaTypographyTokens.body),
        decoration: _inputDecoration(hint: 'key=value'),
      ),
      if (!raw.isValid)
        Text(
          raw.errors.join('\n'),
          key: const ValueKey('custom-slot-raw-errors'),
          style: TextStyle(
            color: Theme.of(context).colorScheme.error,
            fontSize: VelaTypographyTokens.caption,
          ),
        ),
    ],
    _expansion('全局引擎参数', [
      const Text('应用后会重建增强滤镜链，影响所有 AI 方案。', style: TextStyle(
        fontSize: VelaTypographyTokens.caption,
      )),
      _globalChoice('保留帧复用', _global.reuseHeldFrames,
        (value) => _global.copyWith(reuseHeldFrames: value, clearReuseHeldFrames: value == null)),
      _globalChoice('引擎日志', _global.logging,
        (value) => _global.copyWith(logging: value, clearLogging: value == null)),
      TextButton(
        onPressed: _global.hasOverrides
            ? () => setState(() => _global = GlobalEngineOverrides.defaults)
            : null,
        child: const Text('还原引擎默认'),
      ),
    ]),
  ];

  Widget _globalChoice(
    String label,
    bool? current,
    GlobalEngineOverrides Function(bool?) update,
  ) => _choice(
    label, current == null ? '默认' : current ? '开启' : '关闭',
    ['默认', '开启', '关闭'], (value) => value,
    (value) {
      final next = value == '默认' ? null : value == '开启';
      _enableRisk(current == null && next != null,
        EnhancementHighRiskFeature.globalEngineOverrides,
        () => _global = update(next));
    },
  );

  List<Widget> _chainDetails(int index) {
    final chain = _chains[index];
    final models = chain.modelNames;
    void update(CustomEnhancementChain value) => _updateChain(index, value);
    final dimensions = RegExp(r'^[1-9]\d*x[1-9]\d*$');
    String? checkResolution(String value) =>
        dimensions.hasMatch(value.trim()) ? null : '请输入宽x高，如 640x360';
    void resize(bool enabled) => _enableRisk(
      enabled,
      EnhancementHighRiskFeature.preUpscaleResize,
      () => _chains[index] = chain.copyWith(
        preUpscaleResizeFactor: enabled ? 0.75 : null,
        clearPreUpscaleResizeFactor: !enabled,
        clearPreUpscaleResizeHeight: true,
      ),
    );
    return [
      _field('最低分辨率', chain.minResolution,
        (value) => update(_chains[index].copyWith(minResolution: value.trim())),
        validator: checkResolution, hint: '640x360'),
      _field('最高分辨率', chain.maxResolution,
        (value) => update(_chains[index].copyWith(maxResolution: value.trim())),
        validator: checkResolution, hint: '1920x1080'),
      _number('最低帧率', chain.minFps,
        (value) => update(_chains[index].copyWith(minFps: value.toDouble())), min: 0),
      _number('最高帧率', chain.maxFps,
        (value) => update(_chains[index].copyWith(maxFps: value.toDouble())), min: 0),
      if (chain.upscale) ...[
        for (var stage = 1; stage < models.length; stage++)
          _modelField(index, stage, models[stage]),
        Wrap(
          spacing: 8,
          children: [
            if (models.length < CustomEnhancementChain.maxModelsPerChain)
              TextButton(
                onPressed: () => _enableRisk(models.length == 2,
                  EnhancementHighRiskFeature.tripleModelCascade,
                  () => _chains[index] = chain.copyWith(
                    modelNames: [...models, widget.upscaleModels.firstOrNull ?? ''],
                  )),
                child: Text('添加第 ${models.length + 1} 级模型'),
              ),
            if (models.length > 1)
              TextButton(
                onPressed: () => update(chain.copyWith(
                  modelNames: models.take(models.length - 1).toList(),
                )),
                child: Text('移除第 ${models.length} 级模型'),
              ),
          ],
        ),
        _toggle('输入前预缩放', chain.usesPreUpscaleResize, resize),
        if (chain.usesPreUpscaleResize) ...[
          _choice('预缩放方式', chain.preUpscaleResizeHeight != null, [false, true],
            (height) => height ? '目标高度' : '缩放比例',
            (height) => update(chain.copyWith(
              preUpscaleResizeFactor: height ? null : 0.75,
              preUpscaleResizeHeight: height ? 480 : null,
              clearPreUpscaleResizeFactor: height,
              clearPreUpscaleResizeHeight: !height,
            ))),
          if (chain.preUpscaleResizeHeight case final height?)
            _number('目标高度', height, (value) => update(_chains[index].copyWith(
              preUpscaleResizeHeight: value.toInt(),
            )), min: 1, integer: true)
          else
            _number('缩放比例', chain.preUpscaleResizeFactor ?? 0.75,
              (value) => update(_chains[index].copyWith(
                preUpscaleResizeFactor: value.toDouble(),
              )), min: 0.01),
        ],
      ],
      if (chain.rife) ...[
        _modelInput('RIFE 模型版本', chain.rifeModel, widget.rifeModels,
          (name) => update(_chains[index].copyWith(rifeModel: name.trim()))),
        _number('切镜防果冻阈值', chain.rifeSceneDetectThreshold,
          (value) => update(_chains[index].copyWith(
            rifeSceneDetectThreshold: value.toDouble(),
          )), min: 0, max: 1),
        _toggle('增强切镜检测', chain.rifeSceneDetectEnhanced,
          (value) => update(chain.copyWith(rifeSceneDetectEnhanced: value))),
        _toggle('Ensemble', chain.rifeEnsemble,
          (value) => update(chain.copyWith(rifeEnsemble: value))),
        _toggle('先补帧再超分', chain.rifeBeforeUpscale,
          (value) => update(chain.copyWith(rifeBeforeUpscale: value))),
      ],
    ];
  }
}

class _WorkshopModelInput extends StatefulWidget {
  const _WorkshopModelInput({
    required this.value,
    required this.label,
    required this.choices,
    required this.onChanged,
  });

  final String value;
  final String label;
  final List<String> choices;
  final ValueChanged<String> onChanged;

  @override
  State<_WorkshopModelInput> createState() => _WorkshopModelInputState();
}

class _WorkshopModelInputState extends State<_WorkshopModelInput> {
  late final _controller = TextEditingController(text: widget.value);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return TextFormField(
      controller: _controller,
      onChanged: widget.onChanged,
      validator: (value) => (value ?? '').trim().isEmpty ? '请选择或输入模型' : null,
      cursorColor: tokens.accentColor,
      style: const TextStyle(fontSize: VelaTypographyTokens.body),
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        fillColor: tokens.insetSurfaceColor,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(color: tokens.hairlineBorderColor),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(color: tokens.hairlineBorderColor),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          borderSide: BorderSide(color: tokens.accentColor, width: 1.5),
        ),
        suffixIcon: widget.choices.isEmpty ? null : ControlCenterActionMenu<String>(
          tooltip: '选择${widget.label}',
          onSelected: (value) {
            _controller.text = value;
            widget.onChanged(value);
          },
          itemBuilder: (_) => [
            for (final model in widget.choices.toSet())
              PopupMenuItem(value: model, child: Text(model, maxLines: 1, overflow: TextOverflow.ellipsis)),
          ],
        ),
      ),
    );
  }
}
