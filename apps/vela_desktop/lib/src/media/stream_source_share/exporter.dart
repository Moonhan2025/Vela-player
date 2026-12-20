import 'dart:convert';

import '../stream_rule_import.dart';

import 'item_codec.dart';
import 'models.dart';
import 'safety.dart';
import 'sanitizer.dart';

final class StreamSourceShareExporter {
  const StreamSourceShareExporter({
    this.maxItems = 64,
    this.maxContentBytes = 64 * 1024,
    this.maxDepth = 12,
    this.maxNodes = 2048,
  });

  final int maxItems;
  final int maxContentBytes;
  final int maxDepth;
  final int maxNodes;

  StreamSourceShareExportResult export({
    required List<StreamSourceShareCandidate> candidates,
    Set<int>? selectedIndexes,
    bool includeEnabledState = false,
    Set<String> approvedPublicReferences = const <String>{},
    StreamSourceShareCancellation? cancellation,
  }) {
    try {
      checkCancellation(cancellation);
      if (candidates.length > maxItems) {
        return const StreamSourceShareExportResult(
          status: StreamSourceShareStatus.rejected,
          items: <StreamSourceShareItem>[],
          excluded: <StreamSourceShareExclusion>[],
          issues: <StreamSourceShareIssueCode>[
            StreamSourceShareIssueCode.tooManyItems,
          ],
        );
      }
      final selected = <int>[];
      if (selectedIndexes == null) {
        selected.addAll(<int>[for (var i = 0; i < candidates.length; i++) i]);
      } else {
        for (final index in selectedIndexes) {
          if (index < 0 || index >= candidates.length) {
            return const StreamSourceShareExportResult(
              status: StreamSourceShareStatus.rejected,
              items: <StreamSourceShareItem>[],
              excluded: <StreamSourceShareExclusion>[],
              issues: <StreamSourceShareIssueCode>[
                StreamSourceShareIssueCode.invalidInput,
              ],
            );
          }
        }
        for (var i = 0; i < candidates.length; i++) {
          if (selectedIndexes.contains(i)) selected.add(i);
        }
      }
      if (selected.isEmpty) {
        return const StreamSourceShareExportResult(
          status: StreamSourceShareStatus.empty,
          items: <StreamSourceShareItem>[],
          excluded: <StreamSourceShareExclusion>[],
          issues: <StreamSourceShareIssueCode>[],
        );
      }
      final items = <StreamSourceShareItem>[];
      final excluded = <StreamSourceShareExclusion>[];
      final seen = <String, List<({String version, String revision})>>{};
      final approved = approvedPublicReferences
          .map((reference) => reference.trim())
          .toSet();

      for (final index in selected) {
        checkCancellation(cancellation);
        final candidate = candidates[index];
        final reasons = <StreamSourceShareIssueCode>{};
        validateMetadataString(
          candidate.name,
          reasons,
          maxLength: 128,
          allowEmpty: false,
          nameField: true,
        );
        validateMetadataString(
          candidate.version,
          reasons,
          maxLength: 64,
          allowEmpty: false,
        );
        validateMetadataString(
          candidate.author,
          reasons,
          maxLength: 128,
          allowEmpty: false,
        );
        validateMetadataString(
          candidate.lastUpdate,
          reasons,
          maxLength: 64,
          allowEmpty: true,
        );
        if (reasons.isNotEmpty) {
          excluded.add(
            StreamSourceShareExclusion(
              index: index,
              reasons: reasons.toList(growable: false),
            ),
          );
          continue;
        }
        final referenceRaw = candidate.reference?.trim();
        var referenceUnapproved = false;
        if (referenceRaw != null && referenceRaw.isNotEmpty) {
          final referenceReasons = validateReference(
            candidate.reference!,
            candidate.name,
          );
          if (referenceReasons.isNotEmpty) {
            excluded.add(
              StreamSourceShareExclusion(
                index: index,
                reasons: referenceReasons,
              ),
            );
            continue;
          }
          if (approved.contains(referenceRaw)) {
            final revision = revisionForItemValues(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              reference: referenceRaw,
            );
            final item = StreamSourceShareItem(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              kind: StreamSourceShareItemKind.reference,
              revision: revision,
              enabled: includeEnabledState ? candidate.enabled : null,
              reference: referenceRaw,
            );
            _addExportedItem(
              item: item,
              index: index,
              items: items,
              excluded: excluded,
              seen: seen,
            );
            continue;
          }
          reasons.add(StreamSourceShareIssueCode.referenceNotApproved);
          referenceUnapproved = true;
        }
        if (!candidate.redistributable) {
          reasons.add(StreamSourceShareIssueCode.notRedistributable);
        }
        if (!candidate.verified) {
          reasons.add(StreamSourceShareIssueCode.notVerified);
        }
        final licenseName = candidate.licenseName?.trim();
        final licenseNotice = candidate.licenseNotice?.trim();
        if (licenseName == null || licenseName.isEmpty) {
          reasons.add(StreamSourceShareIssueCode.missingLicenseAttribution);
        } else {
          validateMetadataString(
            licenseName,
            reasons,
            maxLength: 64,
            allowEmpty: false,
          );
        }
        if (referenceUnapproved) {
          reasons.remove(StreamSourceShareIssueCode.referenceNotApproved);
        }
        if (licenseNotice != null && licenseNotice.isNotEmpty) {
          validateMetadataString(
            licenseNotice,
            reasons,
            maxLength: 512,
            allowEmpty: true,
          );
        }
        SanitizeOutcome? sanitized;
        if (candidate.content == null) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        } else {
          sanitized = sanitizeRuleContent(
            candidate.content,
            expectedName: candidate.name,
            expectedVersion: candidate.version,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
            maxContentBytes: maxContentBytes,
            cancellation: cancellation,
          );
          reasons.addAll(sanitized.reasons);
        }
        if (sanitized != null && sanitized.content != null && reasons.isEmpty) {
          final sharedContent = <String, Object?>{
            ...sanitized.content!,
            'name': candidate.name,
            'version': candidate.version,
            'useNativePlayer': candidate.useNativePlayer,
            'antiCrawlerEnabled': candidate.antiCrawlerEnabled,
            'author': candidate.author,
            'lastUpdate': candidate.lastUpdate,
          };
          final imported = const StreamRuleImporter().importPayload(
            sharedContent,
          );
          if (imported.entries.length != 1 ||
              imported.entries.single.disposition !=
                  StreamRuleImportDisposition.added ||
              imported.entries.single.compiled == null) {
            reasons.add(StreamSourceShareIssueCode.invalidRule);
          } else {
            final revision = revisionForItemValues(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              licenseName: licenseName,
              licenseNotice: licenseNotice,
              content: sharedContent,
            );
            final item = StreamSourceShareItem(
              name: candidate.name,
              version: candidate.version,
              useNativePlayer: candidate.useNativePlayer,
              antiCrawlerEnabled: candidate.antiCrawlerEnabled,
              author: candidate.author,
              lastUpdate: candidate.lastUpdate,
              kind: StreamSourceShareItemKind.content,
              revision: revision,
              enabled: includeEnabledState ? candidate.enabled : null,
              licenseName: licenseName,
              licenseNotice: licenseNotice == null || licenseNotice.isEmpty
                  ? null
                  : licenseNotice,
              content: sharedContent,
            );
            _addExportedItem(
              item: item,
              index: index,
              items: items,
              excluded: excluded,
              seen: seen,
            );
            continue;
          }
        }
        if (reasons.isEmpty) {
          reasons.add(StreamSourceShareIssueCode.invalidRule);
        }
        if (referenceUnapproved) {
          reasons.add(StreamSourceShareIssueCode.referenceNotApproved);
        }
        excluded.add(
          StreamSourceShareExclusion(
            index: index,
            reasons: reasons.toList(growable: false),
          ),
        );
      }

      if (items.isEmpty) {
        return StreamSourceShareExportResult(
          status: StreamSourceShareStatus.rejected,
          items: const <StreamSourceShareItem>[],
          excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
          issues: const <StreamSourceShareIssueCode>[],
        );
      }
      final document = ShareDocument(items);
      final fileText = jsonEncode(document.toJson());
      final velaLink = 'vela://${base64Encode(utf8.encode(fileText))}';
      final contentItems = items
          .where((item) => item.kind == StreamSourceShareItemKind.content)
          .map((item) => item.content!)
          .toList(growable: false);
      String? kazumiLink;
      if (contentItems.length == 1) {
        kazumiLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(contentItems.single)))}';
      } else if (contentItems.length > 1) {
        kazumiLink =
            'kazumi://${base64Encode(utf8.encode(jsonEncode(contentItems)))}';
      }
      return StreamSourceShareExportResult(
        status: excluded.isEmpty
            ? StreamSourceShareStatus.ok
            : StreamSourceShareStatus.partial,
        items: List<StreamSourceShareItem>.unmodifiable(items),
        excluded: List<StreamSourceShareExclusion>.unmodifiable(excluded),
        issues: const <StreamSourceShareIssueCode>[],
        fileText: fileText,
        payloadText: fileText,
        velaLink: velaLink,
        kazumiLink: kazumiLink,
      );
    } on ShareCancelled {
      return const StreamSourceShareExportResult(
        status: StreamSourceShareStatus.cancelled,
        items: <StreamSourceShareItem>[],
        excluded: <StreamSourceShareExclusion>[],
        issues: <StreamSourceShareIssueCode>[
          StreamSourceShareIssueCode.cancelled,
        ],
      );
    }
  }

  void _addExportedItem({
    required StreamSourceShareItem item,
    required int index,
    required List<StreamSourceShareItem> items,
    required List<StreamSourceShareExclusion> excluded,
    required Map<String, List<({String version, String revision})>> seen,
  }) {
    final prior = seen[item.name];
    if (prior != null) {
      final exact = prior.any(
        (entry) =>
            entry.version == item.version && entry.revision == item.revision,
      );
      final conflicting = prior.any(
        (entry) =>
            entry.version != item.version || entry.revision != item.revision,
      );
      final reasons = <StreamSourceShareIssueCode>[
        StreamSourceShareIssueCode.duplicate,
        if (conflicting && !exact) StreamSourceShareIssueCode.revisionDrift,
      ];
      excluded.add(StreamSourceShareExclusion(index: index, reasons: reasons));
      return;
    }
    seen[item.name] = <({String version, String revision})>[
      (version: item.version, revision: item.revision),
    ];
    items.add(item);
  }
}
