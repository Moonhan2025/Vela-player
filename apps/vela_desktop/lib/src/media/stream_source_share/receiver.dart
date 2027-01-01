import 'dart:convert';

import '../stream_rule_adapter.dart';
import '../stream_rule_import.dart';

import 'item_codec.dart';
import 'models.dart';
import 'safety.dart';
import 'sanitizer.dart';

final class StreamSourceShareReceiver {
  const StreamSourceShareReceiver({
    this.maxInputCharacters = 512 * 1024,
    this.maxDecodedBytes = 384 * 1024,
    this.maxItems = 64,
    this.maxContentBytes = 64 * 1024,
    this.maxDepth = 12,
    this.maxNodes = 2048,
  });

  final int maxInputCharacters;
  final int maxDecodedBytes;
  final int maxItems;
  final int maxContentBytes;
  final int maxDepth;
  final int maxNodes;

  StreamSourceSharePreviewResult preview(
    String input, {
    Iterable<StreamRuleDocument> existingRules = const <StreamRuleDocument>[],
    Map<String, String> existingRevisions = const <String, String>{},
    Set<String> approvedPublicReferences = const <String>{},
    Set<String> authorizedNames = const <String>{},
    StreamSourceShareCancellation? cancellation,
  }) {
    try {
      checkCancellation(cancellation);
      if (input.length > maxInputCharacters) {
        return _previewFailure(
          StreamSourceShareInputKind.fileJson,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.tooLarge,
          ],
        );
      }
      final trimmed = input.trim();
      if (trimmed.isEmpty) {
        return _previewFailure(
          StreamSourceShareInputKind.fileJson,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidInput,
          ],
        );
      }
      String decodedPayload = trimmed;
      var inputKind = StreamSourceShareInputKind.fileJson;
      final lower = trimmed.toLowerCase();
      if (lower.startsWith('kazumi://')) {
        inputKind = StreamSourceShareInputKind.kazumiLink;
        checkCancellation(cancellation);
        final decoded = _decodeLinkPayload(
          trimmed.substring('kazumi://'.length),
        );
        if (decoded.error != null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            <StreamSourceShareIssueCode>[decoded.error!],
          );
        }
        decodedPayload = decoded.text!;
      } else if (lower.startsWith('vela://')) {
        inputKind = StreamSourceShareInputKind.velaLink;
        checkCancellation(cancellation);
        final decoded = _decodeLinkPayload(trimmed.substring('vela://'.length));
        if (decoded.error != null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            <StreamSourceShareIssueCode>[decoded.error!],
          );
        }
        decodedPayload = decoded.text!;
      }
      checkCancellation(cancellation);
      if (jsonDepthExceeds(decodedPayload, maxDepth)) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.contentTooDeep,
          ],
        );
      }
      final Object? root;
      try {
        root = jsonDecode(decodedPayload);
      } catch (_) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidJson,
          ],
        );
      }
      final items = <StreamSourceSharePreviewItem>[];
      final excluded = <StreamSourceShareExclusion>[];
      final issues = <StreamSourceShareIssueCode>[];
      final seen = <String, ({String version, String revision})>{};
      final approved = approvedPublicReferences
          .map((reference) => reference.trim())
          .toSet();
      final existingList = existingRules.toList(growable: false);
      var itemIndex = 0;

      void addResult(int index, ParsedItemResult result) {
        if (result.reasons.isNotEmpty) {
          excluded.add(
            StreamSourceShareExclusion(index: index, reasons: result.reasons),
          );
          return;
        }
        final item = result.item!;
        final prior = seen[item.name];
        if (prior != null) {
          final exact =
              prior.version == item.version && prior.revision == item.revision;
          excluded.add(
            StreamSourceShareExclusion(
              index: index,
              reasons: <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.duplicate,
                if (!exact) StreamSourceShareIssueCode.revisionDrift,
              ],
            ),
          );
          return;
        }
        seen[item.name] = (version: item.version, revision: item.revision);
        items.add(item.toPreviewItem());
      }

      if (root is Map) {
        final rootMap = asStringMap(root);
        if (rootMap == null) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            const <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.invalidInput,
            ],
          );
        }
        if (rootMap.containsKey('schema')) {
          if (rootMap['schema'] != 'vela.stream_source_share.v1') {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidShareSchema,
              ],
            );
          }
          final topReasons = <StreamSourceShareIssueCode>{};
          for (final key in rootMap.keys) {
            if (key != 'schema' && key != 'items') {
              topReasons.addAll(classifyKey(key));
              topReasons.add(StreamSourceShareIssueCode.unknownField);
            }
          }
          if (topReasons.isNotEmpty) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              topReasons.toList(growable: false),
            );
          }
          final rawItems = rootMap['items'];
          if (rawItems is! List) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidFieldType,
              ],
            );
          }
          if (rawItems.length > maxItems) {
            return _previewFailure(
              inputKind,
              StreamSourceSharePreviewStatus.rejected,
              const <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.tooManyItems,
              ],
            );
          }
          for (final rawItem in rawItems) {
            checkCancellation(cancellation);
            final map = asStringMap(rawItem);
            if (map == null) {
              excluded.add(
                StreamSourceShareExclusion(
                  index: itemIndex,
                  reasons: const <StreamSourceShareIssueCode>[
                    StreamSourceShareIssueCode.invalidFieldType,
                  ],
                ),
              );
              itemIndex += 1;
              continue;
            }
            final result = _parseEnvelopeItem(
              map,
              approved: approved,
              authorizedNames: authorizedNames,
              existingRules: existingList,
              existingRevisions: existingRevisions,
              cancellation: cancellation,
            );
            addResult(itemIndex, result);
            itemIndex += 1;
          }
        } else {
          final result = _parsePlainRule(
            rootMap,
            authorizedNames: authorizedNames,
            existingRules: existingList,
            existingRevisions: existingRevisions,
            cancellation: cancellation,
          );
          addResult(0, result);
          itemIndex = 1;
        }
      } else if (root is List) {
        if (root.length > maxItems) {
          return _previewFailure(
            inputKind,
            StreamSourceSharePreviewStatus.rejected,
            const <StreamSourceShareIssueCode>[
              StreamSourceShareIssueCode.tooManyItems,
            ],
          );
        }
        for (final rawItem in root) {
          checkCancellation(cancellation);
          final map = asStringMap(rawItem);
          if (map == null) {
            excluded.add(
              StreamSourceShareExclusion(
                index: itemIndex,
                reasons: const <StreamSourceShareIssueCode>[
                  StreamSourceShareIssueCode.invalidFieldType,
                ],
              ),
            );
            itemIndex += 1;
            continue;
          }
          final result = _parsePlainRule(
            map,
            authorizedNames: authorizedNames,
            existingRules: existingList,
            existingRevisions: existingRevisions,
            cancellation: cancellation,
          );
          addResult(itemIndex, result);
          itemIndex += 1;
        }
      } else {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidShareSchema,
          ],
        );
      }
      if (items.isEmpty && excluded.isEmpty) {
        return _previewFailure(
          inputKind,
          StreamSourceSharePreviewStatus.rejected,
          const <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidInput,
          ],
        );
      }
      final status = excluded.isEmpty
          ? StreamSourceSharePreviewStatus.ok
          : StreamSourceSharePreviewStatus.partial;
      return StreamSourceSharePreviewResult(
        status: status,
        inputKind: inputKind,
        items: List<StreamSourceSharePreviewItem>.unmodifiable(items),
        excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
        issues: List<StreamSourceShareIssueCode>.unmodifiable(issues),
      );
    } on ShareCancelled {
      return _previewFailure(
        StreamSourceShareInputKind.fileJson,
        StreamSourceSharePreviewStatus.cancelled,
        const <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.cancelled,
        ],
      );
    }
  }

  ParsedItemResult _parseEnvelopeItem(
    Map<String, Object?> raw, {
    required Set<String> approved,
    required Set<String> authorizedNames,
    required List<StreamRuleDocument> existingRules,
    required Map<String, String> existingRevisions,
    required StreamSourceShareCancellation? cancellation,
  }) {
    final reasons = <StreamSourceShareIssueCode>{};
    for (final key in raw.keys) {
      if (!shareItemFields.contains(key)) {
        reasons.addAll(classifyKey(key));
        reasons.add(StreamSourceShareIssueCode.unknownField);
      }
    }
    if (reasons.isNotEmpty) {
      return ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    final name = raw['name'];
    final version = raw['version'];
    final useNativePlayer = raw['useNativePlayer'];
    final antiCrawlerEnabled = raw['antiCrawlerEnabled'];
    final author = raw['author'];
    final lastUpdate = raw['lastUpdate'];
    if (name is! String ||
        version is! String ||
        useNativePlayer is! bool ||
        antiCrawlerEnabled is! bool ||
        author is! String ||
        lastUpdate is! String) {
      return const ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidFieldType,
        ],
      );
    }
    validateMetadataString(
      name,
      reasons,
      maxLength: 128,
      allowEmpty: false,
      nameField: true,
    );
    validateMetadataString(version, reasons, maxLength: 64, allowEmpty: false);
    validateMetadataString(author, reasons, maxLength: 128, allowEmpty: false);
    validateMetadataString(
      lastUpdate,
      reasons,
      maxLength: 64,
      allowEmpty: true,
    );
    bool? enabled;
    if (raw.containsKey('enabled')) {
      final rawEnabled = raw['enabled'];
      if (rawEnabled is! bool) {
        reasons.add(StreamSourceShareIssueCode.invalidFieldType);
      } else {
        enabled = rawEnabled;
      }
    }
    final hasReference = raw.containsKey('reference');
    final hasContent = raw.containsKey('content');
    if (hasReference == hasContent) {
      reasons.add(StreamSourceShareIssueCode.invalidInput);
      return ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    if (hasReference && raw.containsKey('license')) {
      reasons.add(StreamSourceShareIssueCode.invalidInput);
    }
    if (reasons.isNotEmpty) {
      return ParsedItemResult(reasons: reasons.toList(growable: false));
    }
    final warnings = <StreamSourceShareIssueCode>{};
    final providedRevision = raw['revision'];
    if (raw.containsKey('revision') && providedRevision is! String) {
      return const ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidFieldType,
        ],
      );
    }
    if (hasReference) {
      final rawReference = raw['reference'];
      if (rawReference is! String) {
        return const ParsedItemResult(
          reasons: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidFieldType,
          ],
        );
      }
      String? safeReference;
      final referenceReasons = validateReference(rawReference, name);
      if (referenceReasons.isNotEmpty ||
          !approved.contains(rawReference.trim())) {
        warnings.add(StreamSourceShareIssueCode.referenceInvalid);
      } else {
        safeReference = rawReference.trim();
      }
      final revision = revisionForItemValues(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        reference: rawReference,
      );
      if (providedRevision is String &&
          providedRevision.isNotEmpty &&
          providedRevision != revision) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existingRevisions[name] != null &&
          existingRevisions[name] != revision) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      for (final existing in existingRules) {
        if (existing.name == name &&
            existing.declaredVersion != null &&
            existing.declaredVersion != version) {
          warnings.add(StreamSourceShareIssueCode.revisionDrift);
        }
      }
      if (safeReference == null || !authorizedNames.contains(name)) {
        warnings.add(StreamSourceShareIssueCode.requiresReauthorization);
      }
      return ParsedItemResult(
        item: ParsedShareItem(
          name: name,
          version: version,
          useNativePlayer: useNativePlayer,
          antiCrawlerEnabled: antiCrawlerEnabled,
          author: author,
          lastUpdate: lastUpdate,
          kind: StreamSourceShareItemKind.reference,
          revision: revision,
          warnings: warnings,
          enabled: enabled,
          reference: safeReference,
        ),
      );
    }
    Map<String, Object?>? license;
    if (raw.containsKey('license')) {
      final rawLicense = asStringMap(raw['license']);
      if (rawLicense == null) {
        return const ParsedItemResult(
          reasons: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.invalidFieldType,
          ],
        );
      }
      final licenseReasons = <StreamSourceShareIssueCode>{};
      for (final key in rawLicense.keys) {
        if (!licenseFields.contains(key)) {
          licenseReasons.addAll(classifyKey(key));
          licenseReasons.add(StreamSourceShareIssueCode.unknownField);
        }
      }
      final rawLicenseName = rawLicense['name'];
      final rawLicenseNotice = rawLicense['notice'];
      if (rawLicenseName is! String ||
          (rawLicenseNotice != null && rawLicenseNotice is! String)) {
        licenseReasons.add(StreamSourceShareIssueCode.invalidFieldType);
      } else {
        validateMetadataString(
          rawLicenseName,
          licenseReasons,
          maxLength: 64,
          allowEmpty: false,
        );
        if (rawLicenseNotice is String && rawLicenseNotice.isNotEmpty) {
          validateMetadataString(
            rawLicenseNotice,
            licenseReasons,
            maxLength: 512,
            allowEmpty: true,
          );
        }
      }
      if (licenseReasons.isNotEmpty) {
        return ParsedItemResult(
          reasons: licenseReasons.toList(growable: false),
        );
      }
      license = rawLicense;
    }
    final rawContent = raw['content'];
    final sanitized = sanitizeRuleContent(
      rawContent,
      expectedName: name,
      expectedVersion: version,
      maxDepth: maxDepth,
      maxNodes: maxNodes,
      maxContentBytes: maxContentBytes,
      cancellation: cancellation,
    );
    if (sanitized.reasons.isNotEmpty) {
      return ParsedItemResult(reasons: sanitized.reasons);
    }
    final content = <String, Object?>{
      ...sanitized.content!,
      'name': name,
      'version': version,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      'author': author,
      'lastUpdate': lastUpdate,
    };
    final imported = const StreamRuleImporter().importPayload(content);
    final importedEntry = imported.entries.length == 1
        ? imported.entries.single
        : null;
    if (importedEntry == null ||
        importedEntry.disposition != StreamRuleImportDisposition.added ||
        importedEntry.compiled == null ||
        importedEntry.rule == null) {
      return const ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final licenseName = license?['name'] as String?;
    final licenseNoticeRaw = license?['notice'];
    final licenseNotice =
        licenseNoticeRaw is String && licenseNoticeRaw.isNotEmpty
        ? licenseNoticeRaw
        : null;
    final revision = revisionForItemValues(
      name: name,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      author: author,
      lastUpdate: lastUpdate,
      licenseName: licenseName,
      licenseNotice: licenseNotice,
      content: content,
    );
    if (providedRevision is String &&
        providedRevision.isNotEmpty &&
        providedRevision != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    if (existingRevisions[name] != null &&
        existingRevisions[name] != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    for (final existing in existingRules) {
      if (existing.name != name) continue;
      if (existing.version != importedEntry.rule!.version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existing.declaredVersion != null &&
          existing.declaredVersion != version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
    }
    if (licenseName == null ||
        licenseName.isEmpty ||
        author.isEmpty ||
        !authorizedNames.contains(name)) {
      if (licenseName == null || licenseName.isEmpty || author.isEmpty) {
        warnings.add(StreamSourceShareIssueCode.missingLicenseAttribution);
      }
      warnings.add(StreamSourceShareIssueCode.requiresReauthorization);
    }
    return ParsedItemResult(
      item: ParsedShareItem(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        kind: StreamSourceShareItemKind.content,
        revision: revision,
        warnings: warnings,
        enabled: enabled,
        licenseName: licenseName,
        licenseNotice: licenseNotice,
        content: content,
      ),
    );
  }

  ParsedItemResult _parsePlainRule(
    Map<String, Object?> raw, {
    required Set<String> authorizedNames,
    required List<StreamRuleDocument> existingRules,
    required Map<String, String> existingRevisions,
    required StreamSourceShareCancellation? cancellation,
  }) {
    checkCancellation(cancellation);
    final rawName = raw['name'];
    if (rawName is! String || rawName.trim().isEmpty) {
      return const ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final name = rawName.trim();
    final rawVersion = raw['version'];
    final version = rawVersion is String && rawVersion.trim().isNotEmpty
        ? rawVersion.trim()
        : rawVersion is num
        ? rawVersion.toString()
        : '1';
    final useNativePlayer = raw['useNativePlayer'] == true;
    final antiCrawlerEnabled = raw['antiCrawlerEnabled'] == true;
    final rawAuthor = raw['author'];
    final rawLastUpdate = raw['lastUpdate'];
    final author = rawAuthor is String ? rawAuthor.trim() : '';
    final lastUpdate = rawLastUpdate is String ? rawLastUpdate.trim() : '';
    final metadataReasons = <StreamSourceShareIssueCode>{};
    validateMetadataString(
      name,
      metadataReasons,
      maxLength: 128,
      allowEmpty: false,
      nameField: true,
    );
    validateMetadataString(
      version,
      metadataReasons,
      maxLength: 64,
      allowEmpty: false,
    );
    if (author.isNotEmpty) {
      validateMetadataString(
        author,
        metadataReasons,
        maxLength: 128,
        allowEmpty: true,
      );
    }
    if (lastUpdate.isNotEmpty) {
      validateMetadataString(
        lastUpdate,
        metadataReasons,
        maxLength: 64,
        allowEmpty: true,
      );
    }
    if (metadataReasons.isNotEmpty) {
      return ParsedItemResult(reasons: metadataReasons.toList(growable: false));
    }
    final sanitized = sanitizeRuleContent(
      raw,
      expectedName: name,
      expectedVersion: version,
      maxDepth: maxDepth,
      maxNodes: maxNodes,
      maxContentBytes: maxContentBytes,
      cancellation: cancellation,
    );
    if (sanitized.reasons.isNotEmpty) {
      return ParsedItemResult(reasons: sanitized.reasons);
    }
    final content = <String, Object?>{
      ...sanitized.content!,
      'name': name,
      'version': version,
      'useNativePlayer': useNativePlayer,
      'antiCrawlerEnabled': antiCrawlerEnabled,
      if (author.isNotEmpty) 'author': author,
      if (lastUpdate.isNotEmpty) 'lastUpdate': lastUpdate,
    };
    final imported = const StreamRuleImporter().importPayload(content);
    final importedEntry = imported.entries.length == 1
        ? imported.entries.single
        : null;
    if (importedEntry == null ||
        importedEntry.disposition != StreamRuleImportDisposition.added ||
        importedEntry.compiled == null ||
        importedEntry.rule == null) {
      return const ParsedItemResult(
        reasons: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.invalidRule,
        ],
      );
    }
    final revision = revisionForItemValues(
      name: name,
      version: version,
      useNativePlayer: useNativePlayer,
      antiCrawlerEnabled: antiCrawlerEnabled,
      author: author,
      lastUpdate: lastUpdate,
      content: content,
    );
    final warnings = <StreamSourceShareIssueCode>{
      StreamSourceShareIssueCode.missingLicenseAttribution,
      StreamSourceShareIssueCode.requiresReauthorization,
    };
    if (existingRevisions[name] != null &&
        existingRevisions[name] != revision) {
      warnings.add(StreamSourceShareIssueCode.revisionDrift);
    }
    for (final existing in existingRules) {
      if (existing.name != name) continue;
      if (existing.version != importedEntry.rule!.version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
      if (existing.declaredVersion != null &&
          existing.declaredVersion != version) {
        warnings.add(StreamSourceShareIssueCode.revisionDrift);
      }
    }
    return ParsedItemResult(
      item: ParsedShareItem(
        name: name,
        version: version,
        useNativePlayer: useNativePlayer,
        antiCrawlerEnabled: antiCrawlerEnabled,
        author: author,
        lastUpdate: lastUpdate,
        kind: StreamSourceShareItemKind.content,
        revision: revision,
        warnings: warnings,
        content: content,
      ),
    );
  }

  StreamSourceSharePreviewResult _previewFailure(
    StreamSourceShareInputKind inputKind,
    StreamSourceSharePreviewStatus status,
    List<StreamSourceShareIssueCode> issues,
  ) => StreamSourceSharePreviewResult(
    status: status,
    inputKind: inputKind,
    items: const <StreamSourceSharePreviewItem>[],
    excluded: const <StreamSourceShareExclusion>[],
    issues: List<StreamSourceShareIssueCode>.unmodifiable(issues),
  );

  ({String? text, StreamSourceShareIssueCode? error}) _decodeLinkPayload(
    String payload,
  ) {
    final trimmed = payload.trim();
    if (trimmed.isEmpty ||
        trimmed.length > maxDecodedBytes * 2 ||
        RegExp(r'\s').hasMatch(trimmed) ||
        !RegExp(r'^[A-Za-z0-9+/]*={0,2}$').hasMatch(trimmed) ||
        trimmed.length % 4 != 0) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(trimmed);
    } catch (_) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
    if (bytes.length > maxDecodedBytes) {
      return (text: null, error: StreamSourceShareIssueCode.tooLarge);
    }
    try {
      return (text: utf8.decode(bytes), error: null);
    } catch (_) {
      return (text: null, error: StreamSourceShareIssueCode.invalidEncoding);
    }
  }
}
