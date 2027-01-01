enum StreamSourceShareItemKind { reference, content }

enum StreamSourceShareInputKind { fileJson, kazumiLink, velaLink }

enum StreamSourceShareStatus { ok, partial, empty, rejected, cancelled }

enum StreamSourceSharePreviewStatus { ok, partial, rejected, cancelled }

enum StreamSourceShareIssueCode {
  invalidInput('输入无效'),
  invalidJson('规则 JSON 无效'),
  invalidEncoding('分享链接编码无效'),
  tooLarge('输入超过安全长度限制'),
  tooManyItems('规则数量超过安全限制'),
  contentTooLarge('规则内容超过安全长度限制'),
  contentTooDeep('规则内容嵌套过深或节点过多'),
  invalidRule('规则内容无效'),
  invalidFieldType('规则字段类型无效'),
  duplicate('规则重复'),
  cancelled('操作已取消'),
  referenceInvalid('公共引用无效'),
  referenceNotApproved('公共引用未获批准'),
  invalidReferenceName('公共引用文件名必须为原根 name.json'),
  privateOrIntranetHost('目标属于私服或内网地址'),
  insecureScheme('仅允许 HTTPS 公共地址'),
  credentialField('规则包含账号或凭据字段'),
  credentialValue('规则包含账号或凭据内容'),
  signatureParameter('规则包含签名参数'),
  headerField('规则包含请求头字段'),
  proxyField('规则包含代理字段'),
  pathField('规则包含本机路径字段'),
  historyField('规则包含历史记录字段'),
  preferenceField('规则包含偏好设置字段'),
  unknownField('规则包含未知字段'),
  dangerousValue('规则包含危险内容'),
  notRedistributable('声明不允许再分发'),
  notVerified('声明尚未验证'),
  missingLicenseAttribution('缺少许可署名'),
  revisionDrift('修订发生漂移'),
  requiresReauthorization('需要重新授权'),
  invalidShareSchema('分享文档格式不受支持');

  const StreamSourceShareIssueCode(this.message);

  final String message;
}

abstract interface class StreamSourceShareCancellation {
  bool get isCancelled;
}

final class StreamSourceShareCancelToken
    implements StreamSourceShareCancellation {
  bool _cancelled = false;

  @override
  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }
}

final class StreamSourceShareCandidate {
  const StreamSourceShareCandidate({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    this.enabled = false,
    this.reference,
    this.content,
    this.redistributable = false,
    this.verified = false,
    this.licenseName,
    this.licenseNotice,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final bool enabled;
  final String? reference;
  final Object? content;
  final bool redistributable;
  final bool verified;
  final String? licenseName;
  final String? licenseNotice;
}

final class StreamSourceShareItem {
  const StreamSourceShareItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    if (enabled != null) 'enabled': enabled,
    'revision': revision,
    if (kind == StreamSourceShareItemKind.reference) 'reference': reference,
    if (kind == StreamSourceShareItemKind.content) ...<String, Object?>{
      'license': <String, Object?>{
        'name': licenseName,
        if (licenseNotice != null && licenseNotice!.isNotEmpty)
          'notice': licenseNotice,
      },
      'content': content,
    },
  };

  @override
  String toString() =>
      'StreamSourceShareItem(${kind.name}, revision=$revision)';
}

final class StreamSourceShareExclusion {
  const StreamSourceShareExclusion({
    required this.index,
    required this.reasons,
  });

  final int index;
  final List<StreamSourceShareIssueCode> reasons;

  Map<String, Object?> toJson() => <String, Object?>{
    'index': index,
    'reasons': reasons.map((reason) => reason.name).toList(growable: false),
  };

  @override
  String toString() =>
      'StreamSourceShareExclusion($index, ${reasons.map((reason) => reason.name).join(',')})';
}

final class StreamSourceShareExportResult {
  const StreamSourceShareExportResult({
    required this.status,
    required this.items,
    required this.excluded,
    required this.issues,
    this.fileText,
    this.payloadText,
    this.velaLink,
    this.kazumiLink,
  });

  final StreamSourceShareStatus status;
  final List<StreamSourceShareItem> items;
  final List<StreamSourceShareExclusion> excluded;
  final List<StreamSourceShareIssueCode> issues;
  final String? fileText;
  final String? payloadText;
  final String? velaLink;
  final String? kazumiLink;

  bool get ok =>
      status == StreamSourceShareStatus.ok ||
      status == StreamSourceShareStatus.partial;

  @override
  String toString() =>
      'StreamSourceShareExportResult(${status.name}, items=${items.length}, '
      'excluded=${excluded.length})';
}

final class StreamSourceSharePreviewItem {
  const StreamSourceSharePreviewItem({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.kind,
    required this.revision,
    required this.warnings,
    this.enabled,
    this.reference,
    this.licenseName,
    this.licenseNotice,
    this.content,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final StreamSourceShareItemKind kind;
  final String revision;
  final List<StreamSourceShareIssueCode> warnings;
  final bool? enabled;
  final String? reference;
  final String? licenseName;
  final String? licenseNotice;
  final Map<String, Object?>? content;

  bool get previewOnly => true;

  bool get referenceInvalid =>
      warnings.contains(StreamSourceShareIssueCode.referenceInvalid);

  bool get revisionDrift =>
      warnings.contains(StreamSourceShareIssueCode.revisionDrift);

  bool get requiresReauthorization =>
      warnings.contains(StreamSourceShareIssueCode.requiresReauthorization);

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    if (enabled != null) 'enabled': enabled,
    'kind': kind.name,
    'revision': revision,
    'previewOnly': true,
    'warnings': warnings.map((reason) => reason.name).toList(growable: false),
    if (reference != null) 'reference': reference,
    if (licenseName != null)
      'license': <String, Object?>{
        'name': licenseName,
        if (licenseNotice != null && licenseNotice!.isNotEmpty)
          'notice': licenseNotice,
      },
    if (content != null) 'content': content,
  };

  @override
  String toString() =>
      'StreamSourceSharePreviewItem(${kind.name}, warnings=${warnings.length})';
}

final class StreamSourceSharePreviewResult {
  const StreamSourceSharePreviewResult({
    required this.status,
    required this.inputKind,
    required this.items,
    required this.excluded,
    required this.issues,
  });

  final StreamSourceSharePreviewStatus status;
  final StreamSourceShareInputKind inputKind;
  final List<StreamSourceSharePreviewItem> items;
  final List<StreamSourceShareExclusion> excluded;
  final List<StreamSourceShareIssueCode> issues;

  bool get previewOnly => true;

  bool get automaticExecutionAllowed => false;

  bool get networkAccessAllowed => false;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status.name,
    'inputKind': inputKind.name,
    'previewOnly': true,
    'automaticExecutionAllowed': false,
    'networkAccessAllowed': false,
    'items': items.map((item) => item.toJson()).toList(growable: false),
    'excluded': excluded.map((item) => item.toJson()).toList(growable: false),
    'issues': issues.map((reason) => reason.name).toList(growable: false),
  };

  @override
  String toString() =>
      'StreamSourceSharePreviewResult(${status.name}, '
      'items=${items.length}, excluded=${excluded.length})';
}
