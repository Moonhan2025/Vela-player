import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../danmaku_parser.dart';
import '../danmaku_style.dart';
import 'archive_restore.dart';
import 'archive_storage.dart';
import 'pipeline_models.dart';
import 'timeline_engine.dart';

enum PersonalRead { loaded, missing, failed }

mixin SourceAndPersonal on ArchiveRestore {
  late final String _userDanmakuDir;

  DanmakuBindingKey? _pendingPersonalKey;
  DanmakuBindingKey? _personalKey;
  PersonalRead? _personalRead;
  // Keep ownership on failure so the caller can show the save failure toast.
  bool ownsPersonalKey(DanmakuBindingKey key) => _personalRead != null && _personalKey == key;
  final _localOffsets = <String, int>{};
  Future<void>? _personalWrites;
  bool _hasPresentationPreferences = false;
  DanmakuPresentationStyle? _presentationStyle;
  int _offsetRevision = 0;

  bool get hasPresentationPreferences => _hasPresentationPreferences;
  DanmakuPresentationStyle? get presentationStyle => _presentationStyle;

  /// Applies persisted `danmakuSourceStates` toggles into memory without
  /// touching offline archive bodies.
  void applySourceStates(List<DanmakuSourceStateEntry> entries, {bool replace = false}) {
    final changed = applyEnabledStates(entries, replace);
    if (changed) {
      advanceSourceRevision();
      if (hasSources) {
        unawaited(rebuildMergedTimeline().then((_) => emitSources()));
      }
    }
  }

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {
    final bucket = source(sourceId);
    if (bucket == null) return;
    bucket.manualOffsetMs = offset.inMilliseconds;
    if (sourceId == 'user_local' || sourceId == 'local_sidecar' || sourceId.startsWith('file_')) {
      _localOffsets[sourceId] = offset.inMilliseconds;
    }
    final change = ++_offsetRevision;
    if (largePool) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      if (disposed || change != _offsetRevision || !identical(bucket, source(sourceId))) {
        return;
      }
    }
    await rebuildMergedTimeline();
    emitSources();
  }

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {
    advanceSourceRevision();
    final bucket = source(sourceId);
    if (sourceId == pipelineSupplementalSourceId) {
      if (bucket == null) return;
      bucket.manualEnabled = enabled;
    } else {
      setSourceState(sourceId, enabled);
    }
    if (bucket != null) {
      bucket.setInfo(enabled: enabled);
      await rebuildMergedTimeline();
      emitSources();
      return;
    }
    // Re-enabling a source that was previously disabled at episode open:
    // check offline archive locally with zero network before doing anything.
    final archive = offlineArchive;
    if (enabled && archive != null && activeEpisodeKey != null) {
      final canonicalId = normalizeCanonicalId(activeMediaCanonicalId, activeEpisodeKey!);
      final bindingKey = DanmakuBindingKey(
        mediaCanonicalId: canonicalId,
        episodeKey: activeEpisodeKey!,
      );
      final fence = currentFence;
      final entries = await safeListArchive(archive, bindingKey);
      if (!matchesFence(fence)) return;
      for (final entry in entries) {
        if (entry.sourceId != sourceId) continue;
        final decoded = await readAndDecodeArchiveEntry(archive, entry);
        if (!matchesFence(fence) || decoded == null || decoded.comments.isEmpty) {
          return;
        }
        if (!validPrimary(entry, decoded)) return;
        final fingerprint = sourceId == 'danmu_api'
            ? primaryPoolFingerprint(decoded.serverUrl, decoded.episodeId)
            : null;
        final extra = fingerprint == null
            ? null
            : entries
                  .where(
                    (e) =>
                        e.sourceId == pipelineSupplementalSourceId &&
                        e.bindingFingerprint == fingerprint,
                  )
                  .firstOrNull;
        final secondary = extra == null ? null : await readAndDecodeArchiveEntry(archive, extra);
        if (!matchesFence(fence)) return;
        // Publish both buckets together after the last asynchronous read.
        final restored = [
          (entry, decoded),
          if (extra != null && secondary != null && secondary.comments.isNotEmpty)
            (extra, secondary),
        ];
        for (final (index, data) in restored) {
          applyRestoredArchiveBucket(index, data);
          rememberEntry(index);
        }
        await rebuildMergedTimeline();
        emitSources();
        scheduleTouchRestored([
          for (final (index, _) in restored) (episode: bindingKey, sourceId: index.sourceId),
        ]);
        return;
      }
    }
  }

  @override
  Future<void> updateFilter(
    DanmakuFilterConfig config, {
    DanmakuPresentationStyle? presentationStyle,
  }) async {
    final previous = filterConfig;
    activeFilter = config;
    _presentationStyle = presentationStyle ?? _presentationStyle;
    _hasPresentationPreferences = true;
    if (previous.scriptMode != config.scriptMode ||
        previous.burstClusterEnabled != config.burstClusterEnabled ||
        previous.autoAlignEnabled != config.autoAlignEnabled ||
        previous.effectiveDedupStrength != config.effectiveDedupStrength ||
        previous.showScroll != config.showScroll ||
        previous.showTop != config.showTop ||
        previous.showBottom != config.showBottom ||
        previous.showAdvanced != config.showAdvanced ||
        previous.showColored != config.showColored ||
        !listEquals(previous.blockedKeywords, config.blockedKeywords)) {
      await rebuildMergedTimeline(
        alignSources: previous.autoAlignEnabled != config.autoAlignEnabled,
      );
      if (previous.autoAlignEnabled != config.autoAlignEnabled &&
          hasSource(pipelineSupplementalSourceId)) {
        emitSources();
      }
    } else {
      bumpTimelineRevision();
    }
  }

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    final comment = DanmakuComment(
      id: 'self-${DateTime.now().microsecondsSinceEpoch}',
      sourceId: 'user_local',
      timestamp: request.timestamp < Duration.zero ? Duration.zero : request.timestamp,
      text: request.text.trim(),
      mode: request.mode,
      colorArgb: request.colorArgb,
      fontSize: request.fontSize,
      isSelf: true,
    );

    final key = _personalKey;
    final revision = episodeRevision;
    if (_personalRead == PersonalRead.failed) {
      return DanmakuSendResult(
        comment: comment,
        persistedLocally: false,
        syncedUpstream: false,
        upstreamError: '个人弹幕读取失败，本次未保存，请重新加载后重试',
      );
    }
    var persisted = false;
    if (_personalRead != null &&
        key != null &&
        key.isValid &&
        key.mediaCanonicalId.trim().isNotEmpty &&
        key.episodeKey == request.episodeKey) {
      final previous = _personalWrites ?? Future<void>.value();
      await (_personalWrites = previous.then((_) async {
        if (!isCurrentEpisode(revision)) return;
        final comments = [...?source('user_local')?.rawComments, comment];
        final file = _userDanmakuFileFor(key);
        try {
          await file.parent.create(recursive: true);
          final staging = File('${file.path}.tmp');
          await staging.writeAsString(
            jsonEncode([
              for (final c in comments)
                {
                  'id': c.id,
                  'timestampMs': c.timestamp.inMilliseconds,
                  'mode': c.mode.name,
                  'colorArgb': c.colorArgb,
                  'fontSize': c.fontSize,
                  'text': c.text,
                  'isSelf': true,
                },
            ]),
            flush: true,
          );
          await staging.rename(file.path);
          persisted = true;
        } on FileSystemException {
          return;
        }
        if (!isCurrentEpisode(revision)) return;
        installLocalSource('user_local', '本地发送记录', '我的弹幕 (${comments.length})', comments);
      }));
      if (persisted && isCurrentEpisode(revision)) {
        await rebuildMergedTimeline(alignSources: false);
        emitSources();
      }
    }
    return DanmakuSendResult(
      comment: comment,
      persistedLocally: persisted,
      syncedUpstream: false,
      upstreamError: request.syncUpstream ? '目前仅支持本地保存' : null,
    );
  }

  File _userDanmakuFileFor(DanmakuBindingKey key) {
    final digest = sha256.convert(
      utf8.encode(jsonEncode([key.mediaCanonicalId.trim().toLowerCase(), key.episodeKey.trim()])),
    );
    return File(p.join(_userDanmakuDir, 'v2-$digest.json'));
  }
}

extension PersonalAccess on SourceAndPersonal {
  void configurePersonalDirectory(String dir) => _userDanmakuDir = dir;
  void primePersonalKey(DanmakuBindingKey? key) => _pendingPersonalKey = key;
  void resetPersonalKeys() {
    _localOffsets.clear();
    _personalRead = null;
    _personalKey = null;
    _pendingPersonalKey = null;
  }

  bool changesPersonalKey(DanmakuBindingKey key) =>
      _personalKey != null && _personalKey != (_pendingPersonalKey ?? key);

  DanmakuBindingKey takePersonalKey(DanmakuBindingKey fallback) {
    final key = _pendingPersonalKey ?? fallback;
    if (_personalKey != key) _localOffsets.clear();
    _pendingPersonalKey = null;
    _personalKey = key;
    _personalRead = null;
    return key;
  }

  Future<void>? get personalWrites => _personalWrites;
  void commitPersonalRead(PersonalRead result) => _personalRead = result;

  void installLocalSource(String id, String provider, String label, List<DanmakuComment> comments) {
    final offset = _localOffsets[id];
    installSource(
      DanmakuSourceBucket(
        info: DanmakuSourceInfo(
          sourceId: id,
          providerName: provider,
          label: label,
          commentCount: comments.length,
          enabled: isSourceEnabled(id),
          offset: Duration(milliseconds: offset ?? 0),
        ),
        rawComments: comments,
      )..manualOffsetMs = offset,
    );
  }

  // A type lookup alone can report notFound on access errors. Require both
  // probes to agree before treating a path as safe to create.
  Future<String?> _readIfPresent(File file) async {
    // Start both operations together to keep a cold miss to one I/O round.
    final missing = FileSystemEntity.type(file.path, followLinks: false)
        .then((type) => type == FileSystemEntityType.notFound)
        .onError<FileSystemException>((_, _) => false);
    try {
      return await file.readAsString();
    } on PathNotFoundException {
      if (!await missing) rethrow;
      return null;
    }
  }

  Future<PersonalRead> loadUserDanmakuFile(DanmakuBindingKey key, int revision) async {
    final file = _userDanmakuFileFor(key);
    try {
      var raw = await _readIfPresent(file);
      final fromLegacy = raw == null;
      if (raw == null) {
        final safe = key.episodeKey.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
        raw = await _readIfPresent(File(p.join(_userDanmakuDir, '$safe.json')));
        if (raw == null) return PersonalRead.missing;
      }
      final rows = jsonDecode(raw);
      if (rows is! List) return PersonalRead.failed;
      if (fromLegacy) {
        // The old filename is lossy. Never infer ownership from playback order.
        if (rows.isEmpty ||
            !rows.every(
              (row) =>
                  row is Map &&
                  row['mediaCanonicalId'] == key.mediaCanonicalId &&
                  row['episodeKey'] == key.episodeKey,
            )) {
          return PersonalRead.missing;
        }
        raw = jsonEncode(rows);
      }
      final parsed = DanmakuParser.parseJson(raw, sourceId: 'user_local', isSelfDefault: true);
      // The shared importer tolerates bad rows. Rewriting a partial history would lose them.
      if (parsed.length != rows.length || !isCurrentEpisode(revision)) return PersonalRead.failed;
      if (fromLegacy) {
        await file.writeAsString(raw, flush: true);
        if (!isCurrentEpisode(revision)) return PersonalRead.failed;
      }
      if (parsed.isNotEmpty) {
        installLocalSource('user_local', '本地发送记录', '我的弹幕 (${parsed.length})', parsed);
      }
      return PersonalRead.loaded;
    } on FileSystemException {
      return PersonalRead.failed;
    } on FormatException {
      return PersonalRead.failed;
    } on UnsupportedError {
      // Non-finite timestamps cannot be converted to an integer.
      return PersonalRead.failed;
    }
  }
}
