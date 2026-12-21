import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../remote/auth/stream_transport.dart';
import '../stream_rule_adapter.dart';
import '../stream_rule_import.dart';
import 'capability_guard.dart';
import 'fetch_client.dart';
import 'index_parser.dart';
import 'location.dart';
import 'payload_classifier.dart';

enum StreamRepositoryRuleStatus {
  pendingConfirmation('待确认'),
  confirmed('已确认'),
  disabledUnknownCapability('未知能力已禁用'),
  disabledUnsupportedCapability('不支持能力已禁用'),
  versionMismatch('版本不匹配'),
  rejected('已拒绝'),
  failed('下载失败'),
  notFetched('未获取');

  const StreamRepositoryRuleStatus(this.label);
  final String label;
}

final class StreamRepositoryIndexSnapshot {
  StreamRepositoryIndexSnapshot._({
    required this.location,
    required this.index,
    required this.declaration,
    required this.indexDigest,
    required this.indexByteLength,
    required Uint8List indexBytes,
  }) : _indexBytes = Uint8List.fromList(indexBytes);

  final StreamRepositoryLocation location;
  final StreamRepositoryIndex index;
  final StreamRepositorySourceDeclaration declaration;
  final String indexDigest;
  final int indexByteLength;
  final Uint8List _indexBytes;

  String get requestHost => location.host;
  String get origin => location.origin;
  Uri get directoryUri => location.directoryUri;
  Uri get indexUri => location.indexUri;
  List<StreamRepositoryEntry> get entries => index.entries;
  List<StreamRepositoryCollection> get collections => index.collections;
  List<StreamRepositoryRejectedEntry> get rejectedEntries =>
      index.rejectedEntries;

  String recomputeIndexDigest() => sha256.convert(_indexBytes).toString();

  @override
  String toString() =>
      'StreamRepositoryIndexSnapshot($requestHost, $indexDigest)';
}

final class StreamRepositoryPendingRule {
  StreamRepositoryPendingRule._({
    required this._indexUri,
    required this.entry,
    required this.ruleUri,
    required this.digest,
    required this.indexDigest,
    required Uint8List bytes,
    required this._document,
    required this._compiled,
    required this._preview,
  }) : _bytes = Uint8List.fromList(bytes);

  final StreamRepositoryEntry entry;
  final Uri _indexUri;
  final Uri ruleUri;
  final String digest;
  final String indexDigest;
  final Uint8List _bytes;
  final StreamRuleDocument _document;
  final CompiledStreamRule _compiled;
  final StreamRulePreview _preview;

  int get byteLength => _bytes.length;
  StreamRulePreview get preview => _preview;

  String recomputeDigest() => sha256.convert(_bytes).toString();

  bool matchesDigest(String expected) =>
      _constantTimeEquals(recomputeDigest(), expected.trim().toLowerCase());

  @override
  String toString() =>
      'StreamRepositoryPendingRule(${entry.key}, $digest)';
}

final class StreamRepositoryRuleResult {
  const StreamRepositoryRuleResult({
    required this.entry,
    required this.status,
    this.code = '',
    this.message = '',
    this.statusCode,
    this.ruleUri,
    this.digest,
    this.byteLength,
    this.preview,
    this.requiredCapabilities = const <String>[],
    this.unknownCapabilities = const <String>[],
    this.unsupportedCapabilities = const <String>[],
    this.rule,
    this.compiled,
    this.pending,
  });

  final StreamRepositoryEntry entry;
  final StreamRepositoryRuleStatus status;
  final String code;
  final String message;
  final int? statusCode;
  final Uri? ruleUri;
  final String? digest;
  final int? byteLength;
  final StreamRulePreview? preview;
  final List<String> requiredCapabilities;
  final List<String> unknownCapabilities;
  final List<String> unsupportedCapabilities;
  final StreamRuleDocument? rule;
  final CompiledStreamRule? compiled;
  final StreamRepositoryPendingRule? pending;

  bool get declarativeReady =>
      status == StreamRepositoryRuleStatus.pendingConfirmation ||
      status == StreamRepositoryRuleStatus.confirmed;

  bool get livePlayable => false;

  Map<String, Object?> toJson() => <String, Object?>{
        'entry': entry.key,
        'collection': entry.collection,
        'name': entry.name,
        'version': entry.version,
        'status': status.name,
        'code': code,
        if (message.isNotEmpty) 'message': message,
        if (statusCode != null) 'statusCode': statusCode,
        if (ruleUri != null) 'requestHost': ruleUri!.host.toLowerCase(),
        if (ruleUri != null) 'requestUri': ruleUri.toString(),
        if (digest != null) 'digest': digest,
        if (byteLength != null) 'byteLength': byteLength,
        'requiredCapabilities': requiredCapabilities,
        if (unknownCapabilities.isNotEmpty)
          'unknownCapabilities': unknownCapabilities,
        if (unsupportedCapabilities.isNotEmpty)
          'unsupportedCapabilities': unsupportedCapabilities,
        'declarativeReady': declarativeReady,
        'livePlayable': livePlayable,
        if (preview != null) 'preview': preview!.toJson(),
      };

  @override
  String toString() =>
      'StreamRepositoryRuleResult(${entry.key}, ${status.name}, digest=$digest)';
}

final class StreamRepositoryDownloadBatch {
  const StreamRepositoryDownloadBatch({required this.results});

  final List<StreamRepositoryRuleResult> results;

  StreamRepositoryRuleResult? resultFor(String entryKey) {
    for (final result in results) {
      if (result.entry.key == entryKey) return result;
    }
    return null;
  }

  List<StreamRepositoryRuleResult> get failed => List.unmodifiable(
        results.where(
          (result) =>
              result.status == StreamRepositoryRuleStatus.failed ||
              result.status == StreamRepositoryRuleStatus.notFetched,
        ),
      );

  int get totalBytes => results.fold<int>(
        0,
        (sum, result) => sum + (result.byteLength ?? 0),
      );
}

final class StreamRepositoryClient {
  StreamRepositoryClient({
    required this.fetcher,
    StreamRepositoryLimits? limits,
    this.capabilities = const StreamRepositoryCapabilities.standard(),
    this.importer = const StreamRuleImporter(),
    this.parser = const StreamRepositoryIndexParser(),
  }) : limits = limits ?? StreamRepositoryLimits();

  final StreamRepositoryFetcher fetcher;
  final StreamRepositoryLimits limits;
  final StreamRepositoryCapabilities capabilities;
  final StreamRuleImporter importer;
  final StreamRepositoryIndexParser parser;
  final Set<String> _revokedDirectories = <String>{};

  RepositoryFetchClient get _requests => RepositoryFetchClient(fetcher, limits);

  void revoke(StreamRepositoryIndexSnapshot snapshot) {
    _revokedDirectories.add(snapshot.directoryUri.toString());
  }

  void revokeSource(String directoryOrIndexUrl) {
    final location = StreamRepositoryLocation.parse(directoryOrIndexUrl);
    _revokedDirectories.add(location.directoryUri.toString());
  }

  bool isRevoked(StreamRepositoryIndexSnapshot snapshot) =>
      _revokedDirectories.contains(snapshot.directoryUri.toString());

  Future<StreamRepositoryIndexSnapshot> loadIndex(
    String directoryOrIndexUrl, {
    StreamRequestCancellation? cancellation,
  }) {
    return loadIndexLocation(
      StreamRepositoryLocation.parse(directoryOrIndexUrl),
      cancellation: cancellation,
    );
  }

  Future<StreamRepositoryIndexSnapshot> loadIndexLocation(
    StreamRepositoryLocation location, {
    StreamRequestCancellation? cancellation,
  }) async {
    final preview = await loadPreview(location, cancellation: cancellation);
    return preview.index ??
        (throw const StreamRepositoryException(
          'notIndex',
          '这是单站规则，请使用“确认范围并读取”直导。更新仓库需要索引。',
        ));
  }

  Future<({StreamRepositoryIndexSnapshot? index, String? singleRule})>
  loadPreview(
    StreamRepositoryLocation location, {
    StreamRequestCancellation? cancellation,
  }) async {
    if (_revokedDirectories.contains(location.directoryUri.toString())) {
      throw const StreamRepositoryException('revoked', '来源已撤销');
    }
    if (cancellation?.isCancelled ?? false) {
      throw const StreamRepositoryException('cancelled', '请求已取消');
    }
    final response = await _requests.fetchChecked(
      location.indexUri,
      maxBytes: limits.maxIndexBytes,
      cancellation: cancellation,
    );
    final body = _requests.decodeBody(
      response.bodyBytes,
      response.headers,
      limits.maxIndexBytes,
    );
    final String text;
    try {
      text = utf8.decode(body);
    } on FormatException {
      throw const StreamRepositoryException(
        'invalidEncoding',
        '响应解码失败，需要 UTF-8。',
      );
    }
    final inspection = StreamRepositoryPayloadInspector.inspectText(
      text,
      contentType: repositoryHeader(response.headers, 'content-type'),
      maxEntries: limits.maxEntries,
      parser: parser,
      importer: importer,
      remote: true,
    );
    if (inspection.kind == StreamRepositoryPayloadKind.webPage) {
      throw const StreamRepositoryException(
        'webPageDetected',
        '收到 HTML 网页，请提供 JSON 文件地址。',
      );
    }
    if (inspection.kind == StreamRepositoryPayloadKind.singleRule) {
      if (body.length > limits.maxRuleBytes) {
        throw const StreamRepositoryException('responseTooLarge', '单站规则超过大小限制');
      }
      if (inspection.importBatch!.persistedRules.length != 1) {
        final unsafe = inspection.importBatch!.entries
            .expand((entry) => entry.diagnostics)
            .where((d) => d.code == 'dangerous_field' || d.code == 'dangerous_value')
            .firstOrNull;
        if (unsafe != null) {
          throw StreamRepositoryException(unsafe.code, unsafe.userMessage);
        }
        throw const StreamRepositoryException(
          'invalidRule',
          '单站规则验证失败，请检查 Kazumi 声明式规则字段和权限。',
        );
      }
      return (index: null, singleRule: text);
    }
    final index = inspection.index;
    if (index == null) {
      throw const StreamRepositoryException(
        'notIndex',
        '无法识别该 JSON，当前仅支持 Kazumi 标准声明式规则格式。',
      );
    }
    final digest = sha256.convert(body).toString();
    final declaration = StreamRepositorySourceDeclaration(
      directoryUri: location.directoryUri,
      indexUri: location.indexUri,
      requestHost: location.host,
      origin: location.origin,
      indexDigest: digest,
      indexByteLength: body.length,
      collectionNames: List.unmodifiable(
        index.collections.map((collection) => collection.name),
      ),
      entries: index.entries,
      rejectedEntries: index.rejectedEntries,
    );
    final snapshot = StreamRepositoryIndexSnapshot._(
      location: location,
      index: index,
      declaration: declaration,
      indexDigest: digest,
      indexByteLength: body.length,
      indexBytes: body,
    );
    return (index: snapshot, singleRule: null);
  }

  Future<StreamRepositoryDownloadBatch> downloadRules(
    StreamRepositoryIndexSnapshot snapshot, {
    StreamRequestCancellation? cancellation,
    Set<String>? keys,
  }) async {
    final selected = keys == null
        ? snapshot.entries
        : snapshot.entries
            .where((entry) => keys.contains(entry.key))
            .toList(growable: false);
    if (isRevoked(snapshot)) {
      return StreamRepositoryDownloadBatch(
        results: List.unmodifiable(<StreamRepositoryRuleResult>[
          for (final entry in selected)
            _result(
              entry,
              StreamRepositoryRuleStatus.notFetched,
              code: 'revoked',
              message: '来源已撤销',
            ),
        ]),
      );
    }
    final results = List<StreamRepositoryRuleResult?>.filled(
      selected.length,
      null,
    );
    final budget = _BatchBudget(limits.maxBatchBytes);
    var next = 0;

    Future<void> worker() async {
      while (true) {
        if (next >= selected.length) return;
        final index = next;
        next += 1;
        results[index] = await _processEntry(
          snapshot,
          selected[index],
          cancellation: cancellation,
          budget: budget,
        );
      }
    }

    final workerCount =
        limits.concurrency < selected.length ? limits.concurrency : selected.length;
    if (workerCount > 0) {
      await Future.wait(<Future<void>>[
        for (var i = 0; i < workerCount; i++) worker(),
      ]);
    }
    return StreamRepositoryDownloadBatch(
      results: List.unmodifiable(results.whereType<StreamRepositoryRuleResult>()),
    );
  }

  Future<StreamRepositoryRuleResult> retryEntry(
    StreamRepositoryIndexSnapshot snapshot,
    String entryKey, {
    StreamRequestCancellation? cancellation,
  }) async {
    for (final entry in snapshot.entries) {
      if (entry.key == entryKey) {
        if (isRevoked(snapshot)) {
          return _result(
            entry,
            StreamRepositoryRuleStatus.notFetched,
            code: 'revoked',
            message: '来源已撤销',
          );
        }
        return _processEntry(
          snapshot,
          entry,
          cancellation: cancellation,
          budget: _BatchBudget(limits.maxBatchBytes),
        );
      }
    }
    throw const StreamRepositoryException('entryNotFound', '未找到索引条目');
  }

  StreamRepositoryRuleResult confirmRule(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryPendingRule pending, {
    required String expectedDigest,
  }) {
    if (isRevoked(snapshot)) {
      return _result(
        pending.entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'revoked',
        message: '来源已撤销',
        ruleUri: pending.ruleUri,
        digest: pending.digest,
        byteLength: pending.byteLength,
        preview: pending.preview,
      );
    }
    final indexDigest = snapshot.recomputeIndexDigest();
    final ruleDigest = pending.recomputeDigest();
    final expected = expectedDigest.trim().toLowerCase();
    final valid = _constantTimeEquals(indexDigest, snapshot.indexDigest) &&
        _constantTimeEquals(pending.indexDigest, snapshot.indexDigest) &&
        _constantTimeEquals(ruleDigest, pending.digest) &&
        _constantTimeEquals(ruleDigest, expected) &&
        snapshot.indexUri == pending._indexUri &&
        snapshot.requestHost == pending.ruleUri.host.toLowerCase();
    if (!valid) {
      return _result(
        pending.entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'digestMismatch',
        message: '确认前摘要校验失败',
        ruleUri: pending.ruleUri,
        digest: pending.digest,
        byteLength: pending.byteLength,
        preview: pending.preview,
        pending: pending,
      );
    }
    return _result(
      pending.entry,
      StreamRepositoryRuleStatus.confirmed,
      ruleUri: pending.ruleUri,
      digest: ruleDigest,
      byteLength: pending.byteLength,
      preview: pending.preview,
      rule: pending._document,
      compiled: pending._compiled,
    );
  }

  StreamRepositoryDownloadBatch confirmBatch(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryDownloadBatch batch, {
    required Map<String, String> expectedDigests,
  }) {
    final results = <StreamRepositoryRuleResult>[];
    for (final result in batch.results) {
      final pending = result.pending;
      if (pending == null) {
        results.add(result);
        continue;
      }
      if (isRevoked(snapshot)) {
        results.add(
          _result(
            result.entry,
            StreamRepositoryRuleStatus.rejected,
            code: 'revoked',
            message: '来源已撤销',
            ruleUri: result.ruleUri,
            digest: result.digest,
            byteLength: result.byteLength,
            preview: result.preview,
          ),
        );
        continue;
      }
      final expected = expectedDigests[result.entry.key];
      if (expected == null) {
        results.add(
          _result(
            result.entry,
            StreamRepositoryRuleStatus.rejected,
            code: 'digestMismatch',
            message: '确认前摘要校验失败',
            ruleUri: result.ruleUri,
            digest: result.digest,
            byteLength: result.byteLength,
            preview: result.preview,
            pending: pending,
          ),
        );
        continue;
      }
      results.add(
        confirmRule(snapshot, pending, expectedDigest: expected),
      );
    }
    return StreamRepositoryDownloadBatch(results: List.unmodifiable(results));
  }

  Future<StreamRepositoryRuleResult> _processEntry(
    StreamRepositoryIndexSnapshot snapshot,
    StreamRepositoryEntry entry, {
    required StreamRequestCancellation? cancellation,
    required _BatchBudget budget,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'cancelled',
        message: '请求已取消',
      );
    }
    if (isRevoked(snapshot)) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'revoked',
        message: '来源已撤销',
      );
    }
    final entryCapabilities = <String>[
      ...entry.requiredCapabilities,
      if (entry.useNativePlayer) 'nativeplayer',
      if (entry.antiCrawlerEnabled) 'anticrawler',
    ];
    final preVerdict = capabilities.evaluate(entryCapabilities);
    if (preVerdict.unknown.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnknownCapability,
        code: 'unknownCapability',
        message: '规则需要无法识别的功能，已停用。',
        requiredCapabilities: entryCapabilities,
        unknownCapabilities: preVerdict.unknown,
      );
    }
    if (preVerdict.unsupported.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnsupportedCapability,
        code: 'unsupportedCapability',
        message: '当前版本不支持这条规则需要的功能，已停用。',
        requiredCapabilities: entryCapabilities,
        unsupportedCapabilities: preVerdict.unsupported,
      );
    }
    final Uri ruleUri;
    try {
      ruleUri = snapshot.location.ruleUriFor(
        entry.name,
        reference: entry.reference,
      );
    } on StreamRepositoryException catch (error) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: error.code,
        message: error.message,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (budget.exceeded) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.failed,
        code: 'batchLimitExceeded',
        message: '整批下载体积超过限制',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }

    final StreamRepositoryFetchResponse fetched;
    final Uint8List decoded;
    try {
      fetched = await _requests.fetchChecked(
        ruleUri,
        maxBytes: limits.maxRuleBytes,
        cancellation: cancellation,
      );
      decoded = _requests.decodeBody(
        fetched.bodyBytes,
        fetched.headers,
        limits.maxRuleBytes,
      );
    } on StreamRepositoryException catch (error) {
      final status = error.code == 'cancelled'
          ? StreamRepositoryRuleStatus.notFetched
          : StreamRepositoryRuleStatus.failed;
      return _result(
        entry,
        status,
        code: error.code,
        message: error.message,
        statusCode: error.statusCode,
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (cancellation?.isCancelled ?? false) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.notFetched,
        code: 'cancelled',
        message: '请求已取消',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (!budget.tryReserve(decoded.length)) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.failed,
        code: 'batchLimitExceeded',
        message: '整批下载体积超过限制',
        ruleUri: ruleUri,
        requiredCapabilities: entryCapabilities,
      );
    }

    final digest = sha256.convert(decoded).toString();
    final expected = entry.extra['sha256'];
    if (expected is String && expected.toLowerCase() != digest) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'digestMismatch',
        message: '文件与仓库公布的内容不一致，已拒绝安装。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
      );
    }
    final StreamRuleImportBatch importBatch;
    try {
      final inspection = StreamRepositoryPayloadInspector.inspectText(
        utf8.decode(decoded),
        contentType: repositoryHeader(fetched.headers, 'content-type'),
        remote: true,
        importer: importer,
        maxEntries: limits.maxEntries,
      );
      if (inspection.kind == StreamRepositoryPayloadKind.webPage) {
        throw const StreamRepositoryException(
          'webPageDetected',
          '收到 HTML 网页，无法作为规则导入。',
        );
      }
      if (inspection.kind != StreamRepositoryPayloadKind.singleRule) {
        throw const StreamRepositoryException(
          'notSingleRule',
          '规则文件不是单条 Kazumi 声明式规则。',
        );
      }
      importBatch = inspection.importBatch!;
    } on StreamRepositoryException catch (error) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: error.code,
        message: error.message,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        requiredCapabilities: entryCapabilities,
      );
    } on FormatException {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidEncoding',
        message: '规则解码失败，需要 UTF-8。',
        requiredCapabilities: entryCapabilities,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
      );
    }
    if (importBatch.entries.length != 1) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidRule',
        message: '规则导入结果无效',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        requiredCapabilities: entryCapabilities,
      );
    }
    final importEntry = importBatch.entries.single;
    final rule = importEntry.rule;
    final compiled = importEntry.compiled;
    final preview = importEntry.preview;
    if (importEntry.disposition != StreamRuleImportDisposition.added ||
        rule == null ||
        compiled == null ||
        preview == null) {
      final code = importEntry.diagnostics.isEmpty
          ? importEntry.disposition.name
          : importEntry.diagnostics.first.code;
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: code,
        message: importEntry.diagnostics.isEmpty
            ? '无法读取规则，请检查文件格式。'
            : importEntry.diagnostics.first.userMessage,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    if (rule.declaredVersion != entry.version) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.versionMismatch,
        code: 'versionMismatch',
        message: '规则版本与索引声明不一致',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    final ruleCapabilities = readRepositoryRuleCapabilities(rule.payload, preview);
    if (ruleCapabilities.malformed) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'invalidCapabilityDeclaration',
        message: '规则能力声明无效',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: entryCapabilities,
      );
    }
    final combined = <String>[];
    final seenCapabilities = <String>{};
    for (final capability in <String>[
      ...entryCapabilities,
      ...ruleCapabilities.capabilities,
    ]) {
      final normalized = capability.trim().toLowerCase();
      if (normalized.isNotEmpty && seenCapabilities.add(normalized)) {
        combined.add(normalized);
      }
    }
    final verdict = capabilities.evaluate(combined);
    if (verdict.unknown.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnknownCapability,
        code: 'unknownCapability',
        message: '规则需要无法识别的功能，已停用。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
        unknownCapabilities: verdict.unknown,
      );
    }
    if (verdict.unsupported.isNotEmpty) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.disabledUnsupportedCapability,
        code: 'unsupportedCapability',
        message: '当前版本不支持这条规则需要的功能，已停用。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
        unsupportedCapabilities: verdict.unsupported,
      );
    }
    if (!compiled.playReady && !combined.contains('webview')) {
      return _result(
        entry,
        StreamRepositoryRuleStatus.rejected,
        code: 'notPlayableDeclaratively',
        message: '缺少可用的分集或播放设置，请联系维护者补全规则。',
        ruleUri: ruleUri,
        digest: digest,
        byteLength: decoded.length,
        preview: preview,
        requiredCapabilities: combined,
      );
    }
    final pending = StreamRepositoryPendingRule._(
      indexUri: snapshot.indexUri,
      entry: entry,
      ruleUri: ruleUri,
      digest: digest,
      indexDigest: snapshot.indexDigest,
      bytes: decoded,
      document: rule,
      compiled: compiled,
      preview: preview,
    );
    return _result(
      entry,
      StreamRepositoryRuleStatus.pendingConfirmation,
      message: '待确认',
      ruleUri: ruleUri,
      digest: digest,
      byteLength: decoded.length,
      preview: preview,
      requiredCapabilities: combined,
      pending: pending,
    );
  }

  StreamRepositoryRuleResult _result(
    StreamRepositoryEntry entry,
    StreamRepositoryRuleStatus status, {
    String code = '',
    String message = '',
    int? statusCode,
    Uri? ruleUri,
    String? digest,
    int? byteLength,
    StreamRulePreview? preview,
    List<String> requiredCapabilities = const <String>[],
    List<String> unknownCapabilities = const <String>[],
    List<String> unsupportedCapabilities = const <String>[],
    StreamRuleDocument? rule,
    CompiledStreamRule? compiled,
    StreamRepositoryPendingRule? pending,
  }) =>
      StreamRepositoryRuleResult(
        entry: entry,
        status: status,
        code: code,
        message: message,
        statusCode: statusCode,
        ruleUri: ruleUri,
        digest: digest,
        byteLength: byteLength,
        preview: preview,
        requiredCapabilities: List.unmodifiable(requiredCapabilities),
        unknownCapabilities: List.unmodifiable(unknownCapabilities),
        unsupportedCapabilities: List.unmodifiable(unsupportedCapabilities),
        rule: rule,
        compiled: compiled,
        pending: pending,
      );
}

final class _BatchBudget {
  _BatchBudget(this.maxBytes);

  final int maxBytes;
  int used = 0;
  bool exceeded = false;

  bool tryReserve(int bytes) {
    if (exceeded || used + bytes > maxBytes) {
      exceeded = true;
      return false;
    }
    used += bytes;
    return true;
  }
}

bool _constantTimeEquals(String left, String right) {
  if (left.length != right.length) return false;
  var difference = 0;
  for (var i = 0; i < left.length; i++) {
    difference |= left.codeUnitAt(i) ^ right.codeUnitAt(i);
  }
  return difference == 0;
}
