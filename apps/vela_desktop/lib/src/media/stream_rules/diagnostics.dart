enum StreamRuleStageKind { search, detail, chapter, play }

extension StreamRuleStageKindKey on StreamRuleStageKind {
  String get key => switch (this) {
    StreamRuleStageKind.search => 'search',
    StreamRuleStageKind.detail => 'detail',
    StreamRuleStageKind.chapter => 'chapter',
    StreamRuleStageKind.play => 'play',
  };
}

enum StreamRuleRequestFormat { xpath, api }

enum StreamRuleResponseFormat { xpath, api }

enum StreamRuleDiagnosticSeverity { warning, error }

enum StreamRuleChapterLayout { itemList, xpathRoads, apiNested, apiDelimited }

final class StreamRuleDiagnostic {
  const StreamRuleDiagnostic({
    required this.code,
    required this.message,
    this.stage,
    this._field,
    this.severity = StreamRuleDiagnosticSeverity.error,
  });

  final StreamRuleStageKind? stage;
  final String? _field;
  String? get field {
    final value = _field;
    if (value == null || value == 'auth') return value;
    final prefix = stage?.key;
    if (prefix == null || !value.startsWith('$prefix.')) return null;
    final key = value.substring(prefix.length + 1);
    return const {
      'listPath', 'namePath', 'urlPath', 'sourcePath', 'roadsPath', 'roadNamePath',
      'roadNamesPath', 'roadEpisodesPath', 'episodesPath', 'episodeNamePath',
      'episodeUrlPath', 'episodeIdPath', 'request.bodyType', 'cover', 'description',
      'id', 'name', 'url',
    }.contains(key) || RegExp(r'^extract\[(?:[0-9]|1[0-5])\]$').hasMatch(key)
        ? value : null;
  }

  final String code;
  final String message;
  final StreamRuleDiagnosticSeverity severity;

  String get userMessage => switch (code) {
    'auth_required' => '需规则登录（暂不支持）',
    'dangerous_field' || 'dangerous_value' => '规则包含自定义脚本或可执行内容，请改用无需运行脚本的规则。',
    'invalid_base_url' || 'unsafe_url' => '地址无效，请使用 HTTP 或 HTTPS 网页地址。',
    'missing_stage' => '缺少搜索设置，请向维护者索取完整规则。',
    'invalid_selector' || 'unsupported_xpath' => '无法按这条规则找到页面内容，请联系维护者更新规则。',
    _ => message.isEmpty ? '无法读取规则，请检查文件格式。' : message,
  };

  bool get isError => severity == StreamRuleDiagnosticSeverity.error;

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code,
    'message': message,
    'severity': severity.name,
    if (stage != null) 'stage': stage!.key,
    if (field != null) 'field': field,
  };

  @override
  String toString() => 'StreamRuleDiagnostic($code)';
}

final class StreamRuleFormatException implements FormatException {
  const StreamRuleFormatException(this.code, [this.message = '']);

  final String code;

  @override
  final String message;

  @override
  dynamic get source => null;

  @override
  int? get offset => null;

  @override
  String toString() => 'StreamRuleFormatException($code)';
}

final class SelectorBudget {
  SelectorBudget({required int maxSteps, required this.maxResults, this.parent, this.onExceeded})
      : _remaining = maxSteps;

  int _remaining;
  final int maxResults;
  final SelectorBudget? parent;
  final void Function()? onExceeded;

  Never _exceeded() {
    onExceeded?.call();
    throw const StreamRuleFormatException('selector_budget_exceeded');
  }

  void consume([int count = 1]) {
    if (count < 0 || count > _remaining || count > (parent?._remaining ?? _remaining)) {
      _exceeded();
    }
    parent?.consume(count);
    _remaining -= count;
  }

  void checkResults(int count) {
    if (count > maxResults) {
      _exceeded();
    }
  }
}
