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
    this.severity = StreamRuleDiagnosticSeverity.error,
  });

  final String code;
  final String message;
  final StreamRuleDiagnosticSeverity severity;

  bool get isError => severity == StreamRuleDiagnosticSeverity.error;

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code,
    'message': message,
    'severity': severity.name,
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
