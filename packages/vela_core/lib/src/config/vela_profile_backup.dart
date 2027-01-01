import 'dart:convert';

import 'package:meta/meta.dart';

import '../appearance/visual_tokens.dart';
import '../danmaku/danmaku_binding_cache.dart';
import '../danmaku/danmaku_block_rules.dart';
import '../danmaku/danmaku_pipeline.dart';
import '../danmaku/danmaku_source_health.dart';
import '../input/shortcut_config.dart';
import '../json_fields.dart';
import '../playback/audio_config.dart';
import '../playback/playback_preferences.dart';
import '../quality/custom_enhancement_slot.dart';
import 'app_runtime_preferences.dart';

@immutable
final class VelaProfileValidationResult {
  const VelaProfileValidationResult({
    required this.isValid,
    this.profile,
    this.errorCode,
    this.errorMessage,
    this.warnings = const <String>[],
  });

  final bool isValid;
  final VelaProfileBackup? profile;
  final String? errorCode;
  final String? errorMessage;
  final List<String> warnings;
}

/// Whitelisted portable manual Bangumi binding for `.vela-profile` v2.
///
/// Only portable scope keys (e.g. `title:...`, `canonical:...`) are allowed;
/// device-local `folder:`/`item:` keys and cover URLs are excluded.
@immutable
final class ProfileManualBangumiBinding {
  const ProfileManualBangumiBinding({
    required this.seriesScopeKey,
    required this.bangumiSubjectId,
    required this.bangumiChineseTitle,
    this.bangumiOriginalTitle = '',
    required this.updatedAtUtcIso,
  });

  final String seriesScopeKey;
  final int bangumiSubjectId;
  final String bangumiChineseTitle;
  final String bangumiOriginalTitle;
  final String updatedAtUtcIso;

  Map<String, Object?> toJson() => <String, Object?>{
    'seriesScopeKey': seriesScopeKey,
    'bangumiSubjectId': bangumiSubjectId,
    'bangumiChineseTitle': bangumiChineseTitle,
    if (bangumiOriginalTitle.isNotEmpty)
      'bangumiOriginalTitle': bangumiOriginalTitle,
    'updatedAtUtcIso': updatedAtUtcIso,
  };

  static ProfileManualBangumiBinding? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    const allowedKeys = <String>{
      'seriesScopeKey',
      'bangumiSubjectId',
      'bangumiChineseTitle',
      'bangumiOriginalTitle',
      'updatedAtUtcIso',
    };
    if (!raw.keys.every(allowedKeys.contains)) return null;

    final scopeKey = jsonString(raw['seriesScopeKey'])?.trim() ?? '';
    final subjectId = jsonInt(raw['bangumiSubjectId']);
    final chineseTitle = jsonString(raw['bangumiChineseTitle'])?.trim() ?? '';
    final originalTitle = jsonString(raw['bangumiOriginalTitle'])?.trim() ?? '';
    final updatedAt = jsonString(raw['updatedAtUtcIso'])?.trim() ?? '';
    if (!isPortableManualScopeKey(scopeKey) ||
        subjectId == null ||
        subjectId <= 0 ||
        (chineseTitle.isEmpty && originalTitle.isEmpty) ||
        DateTime.tryParse(updatedAt)?.isUtc != true) {
      return null;
    }
    return ProfileManualBangumiBinding(
      seriesScopeKey: scopeKey,
      bangumiSubjectId: subjectId,
      bangumiChineseTitle: chineseTitle,
      bangumiOriginalTitle: originalTitle,
      updatedAtUtcIso: updatedAt,
    );
  }

  static bool isPortableManualScopeKey(String scopeKey) {
    final trimmed = scopeKey.trim();
    if (trimmed.isEmpty) return false;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('folder:') || lower.startsWith('item:')) {
      return false;
    }
    return _stringRisk(trimmed, isPathKey: true) == null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileManualBangumiBinding &&
          seriesScopeKey == other.seriesScopeKey &&
          bangumiSubjectId == other.bangumiSubjectId &&
          bangumiChineseTitle == other.bangumiChineseTitle &&
          bangumiOriginalTitle == other.bangumiOriginalTitle &&
          updatedAtUtcIso == other.updatedAtUtcIso;

  @override
  int get hashCode => Object.hash(
    seriesScopeKey,
    bangumiSubjectId,
    bangumiChineseTitle,
    bangumiOriginalTitle,
    updatedAtUtcIso,
  );
}

/// Whitelisted portable per-series playback/danmaku preference entry for v2.
@immutable
final class ProfileSeriesPreferenceEntry {
  const ProfileSeriesPreferenceEntry({
    required this.seriesId,
    this.audioLanguage,
    this.subtitleLanguage,
    this.subtitleDelayMs,
    this.subtitleScale,
    this.danmakuEnabled,
    this.danmakuOffsetMs,
    this.danmakuFilter,
    this.slotRef,
  });

  final String seriesId;
  final String? audioLanguage;
  final String? subtitleLanguage;
  final int? subtitleDelayMs;
  final double? subtitleScale;
  final bool? danmakuEnabled;
  final int? danmakuOffsetMs;
  final DanmakuFilterConfig? danmakuFilter;
  final String? slotRef;

  Map<String, Object?> toJson() => <String, Object?>{
    'seriesId': seriesId,
    'audioLanguage': ?audioLanguage,
    'subtitleLanguage': ?subtitleLanguage,
    'subtitleDelayMs': ?subtitleDelayMs,
    'subtitleScale': ?subtitleScale,
    'danmakuEnabled': ?danmakuEnabled,
    'danmakuOffsetMs': ?danmakuOffsetMs,
    if (danmakuFilter != null) 'danmakuFilter': danmakuFilter!.toJson(),
    'slotRef': ?slotRef,
  };

  static ProfileSeriesPreferenceEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    const allowedKeys = <String>{
      'seriesId',
      'audioLanguage',
      'subtitleLanguage',
      'subtitleDelayMs',
      'subtitleScale',
      'danmakuEnabled',
      'danmakuOffsetMs',
      'danmakuFilter',
      'slotRef',
    };
    if (!raw.keys.every(allowedKeys.contains)) return null;

    final seriesId = jsonString(raw['seriesId'])?.trim() ?? '';
    if (seriesId.isEmpty || _isPathKey(seriesId)) return null;

    String? optText(String key) {
      if (!raw.containsKey(key) || raw[key] == null) return null;
      final value = jsonString(raw[key])?.trim();
      return value == null || value.isEmpty ? null : value;
    }

    if (raw['audioLanguage'] != null && optText('audioLanguage') == null) {
      return null;
    }
    if (raw['subtitleLanguage'] != null &&
        optText('subtitleLanguage') == null) {
      return null;
    }
    if (raw['slotRef'] != null && optText('slotRef') == null) return null;

    final delayMs = raw['subtitleDelayMs'] == null
        ? null
        : jsonInt(raw['subtitleDelayMs']);
    if (raw['subtitleDelayMs'] != null && delayMs == null) return null;

    final scaleRaw = raw['subtitleScale'];
    double? scale;
    if (scaleRaw != null) {
      if (scaleRaw is! num ||
          !scaleRaw.isFinite ||
          scaleRaw < 0.5 ||
          scaleRaw > 2.0) {
        return null;
      }
      scale = scaleRaw.toDouble();
    }

    final danmakuEnabled = raw['danmakuEnabled'] == null
        ? null
        : jsonBool(raw['danmakuEnabled']);
    if (raw['danmakuEnabled'] != null && danmakuEnabled == null) return null;

    final offsetMs = raw['danmakuOffsetMs'] == null
        ? null
        : jsonInt(raw['danmakuOffsetMs']);
    if (raw['danmakuOffsetMs'] != null && offsetMs == null) return null;

    final filterRaw = raw['danmakuFilter'];
    DanmakuFilterConfig? filter;
    if (filterRaw != null) {
      if (filterRaw is! Map<String, Object?>) return null;
      filter = DanmakuFilterConfig.fromJson(filterRaw);
    }

    return ProfileSeriesPreferenceEntry(
      seriesId: seriesId,
      audioLanguage: optText('audioLanguage'),
      subtitleLanguage: optText('subtitleLanguage'),
      subtitleDelayMs: delayMs,
      subtitleScale: scale,
      danmakuEnabled: danmakuEnabled,
      danmakuOffsetMs: offsetMs,
      danmakuFilter: filter,
      slotRef: optText('slotRef'),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileSeriesPreferenceEntry &&
          seriesId == other.seriesId &&
          audioLanguage == other.audioLanguage &&
          subtitleLanguage == other.subtitleLanguage &&
          subtitleDelayMs == other.subtitleDelayMs &&
          subtitleScale == other.subtitleScale &&
          danmakuEnabled == other.danmakuEnabled &&
          danmakuOffsetMs == other.danmakuOffsetMs &&
          _deepEquals(danmakuFilter?.toJson(), other.danmakuFilter?.toJson()) &&
          slotRef == other.slotRef;

  @override
  int get hashCode => Object.hash(
    seriesId,
    audioLanguage,
    subtitleLanguage,
    subtitleDelayMs,
    subtitleScale,
    danmakuEnabled,
    danmakuOffsetMs,
    danmakuFilter?.toJson().length,
    slotRef,
  );
}

/// Whitelisted portable manual merge/split identity override entry for v2.
@immutable
final class ProfileIdentityOverrideEntry {
  const ProfileIdentityOverrideEntry({
    required this.overrideId,
    required this.sequence,
    required this.kind,
    required this.fromId,
    required this.toId,
    required this.createdAt,
    this.endpointId,
    this.providerItemId,
  });

  final String overrideId;
  final int sequence;
  final String kind;
  final String fromId;
  final String toId;
  final String createdAt;
  final String? endpointId;
  final String? providerItemId;

  Map<String, Object?> toJson() => <String, Object?>{
    'overrideId': overrideId,
    'sequence': sequence,
    'kind': kind,
    'fromId': fromId,
    'toId': toId,
    'createdAt': createdAt,
    'endpointId': ?endpointId,
    'providerItemId': ?providerItemId,
  };

  static ProfileIdentityOverrideEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    const allowedKeys = <String>{
      'overrideId',
      'sequence',
      'kind',
      'fromId',
      'toId',
      'createdAt',
      'endpointId',
      'providerItemId',
    };
    if (!raw.keys.every(allowedKeys.contains)) return null;

    final overrideId = jsonString(raw['overrideId'])?.trim() ?? '';
    final sequence = jsonInt(raw['sequence']);
    final kind = jsonString(raw['kind'])?.trim() ?? '';
    final fromId = jsonString(raw['fromId'])?.trim() ?? '';
    final toId = jsonString(raw['toId'])?.trim() ?? '';
    final createdAt = jsonString(raw['createdAt'])?.trim() ?? '';
    final endpointId = jsonString(raw['endpointId'])?.trim();
    final providerItemId = jsonString(raw['providerItemId'])?.trim();

    if (overrideId.isEmpty ||
        sequence == null ||
        sequence < 0 ||
        (kind != 'merge' && kind != 'split') ||
        fromId.isEmpty ||
        toId.isEmpty ||
        fromId == toId ||
        _isPathKey(overrideId) ||
        _isPathKey(fromId) ||
        _isPathKey(toId) ||
        DateTime.tryParse(createdAt)?.isUtc != true) {
      return null;
    }

    if (kind == 'split') {
      if (endpointId == null ||
          endpointId.isEmpty ||
          providerItemId == null ||
          providerItemId.isEmpty ||
          _isPathKey(endpointId) ||
          _isPathKey(providerItemId)) {
        return null;
      }
    } else if (endpointId != null || providerItemId != null) {
      return null;
    }

    return ProfileIdentityOverrideEntry(
      overrideId: overrideId,
      sequence: sequence,
      kind: kind,
      fromId: fromId,
      toId: toId,
      createdAt: createdAt,
      endpointId: endpointId,
      providerItemId: providerItemId,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileIdentityOverrideEntry &&
          overrideId == other.overrideId &&
          sequence == other.sequence &&
          kind == other.kind &&
          fromId == other.fromId &&
          toId == other.toId &&
          createdAt == other.createdAt &&
          endpointId == other.endpointId &&
          providerItemId == other.providerItemId;

  @override
  int get hashCode => Object.hash(
    overrideId,
    sequence,
    kind,
    fromId,
    toId,
    createdAt,
    endpointId,
    providerItemId,
  );
}

/// Whitelisted portable media library workspace filter/sort/view preferences.
@immutable
final class ProfileWorkspacePreferences {
  const ProfileWorkspacePreferences({
    this.libraryFilter = 'all',
    this.librarySort = 'lastWatched',
    this.libraryViewMode = 'grid',
  });

  static const ProfileWorkspacePreferences defaults =
      ProfileWorkspacePreferences();
  static const Set<String> allowedFilters = <String>{
    'all',
    'local',
    'webdav',
    'emby',
    'jellyfin',
  };
  static const Set<String> allowedSorts = <String>{
    'lastWatched',
    'recentlyAdded',
    'title',
  };
  static const Set<String> allowedViewModes = <String>{'grid', 'list'};

  final String libraryFilter;
  final String librarySort;
  final String libraryViewMode;

  bool get isValid =>
      allowedFilters.contains(libraryFilter) &&
      allowedSorts.contains(librarySort) &&
      allowedViewModes.contains(libraryViewMode);

  Map<String, Object?> toJson() => <String, Object?>{
    'libraryFilter': libraryFilter,
    'librarySort': librarySort,
    'libraryViewMode': libraryViewMode,
  };

  static ProfileWorkspacePreferences? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    const allowedKeys = <String>{
      'libraryFilter',
      'librarySort',
      'libraryViewMode',
    };
    if (!raw.keys.every(allowedKeys.contains)) return null;
    final filter = jsonString(raw['libraryFilter']);
    final sort = jsonString(raw['librarySort']);
    final viewMode = jsonString(raw['libraryViewMode']);
    if (filter == null ||
        sort == null ||
        viewMode == null ||
        !allowedFilters.contains(filter) ||
        !allowedSorts.contains(sort) ||
        !allowedViewModes.contains(viewMode)) {
      return null;
    }
    return ProfileWorkspacePreferences(
      libraryFilter: filter,
      librarySort: sort,
      libraryViewMode: viewMode,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileWorkspacePreferences &&
          libraryFilter == other.libraryFilter &&
          librarySort == other.librarySort &&
          libraryViewMode == other.libraryViewMode;

  @override
  int get hashCode => Object.hash(libraryFilter, librarySort, libraryViewMode);
}

/// Whitelisted portable remote media source endpoint entry for v2 (ruling 3A).
///
/// Never contains `credentialRef`, `lastScannedAt`, `userinfo`, `query`, or
/// `fragment`.
@immutable
final class ProfileRemoteEndpointEntry {
  const ProfileRemoteEndpointEntry({
    required this.endpointId,
    this.kind = 'privateCloud',
    required this.protocol,
    required this.displayName,
    required this.baseUri,
    this.readOnly = true,
    this.enabled = true,
  });

  static const Set<String> allowedProtocols = <String>{
    'webdav',
    'emby',
    'jellyfin',
  };

  final String endpointId;
  final String kind;
  final String protocol;
  final String displayName;
  final String baseUri;
  final bool readOnly;
  final bool enabled;

  Map<String, Object?> toJson() => <String, Object?>{
    'endpointId': endpointId,
    'kind': kind,
    'protocol': protocol,
    'displayName': displayName,
    'baseUri': baseUri,
    'readOnly': readOnly,
    'enabled': enabled,
  };

  static ProfileRemoteEndpointEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    const allowedKeys = <String>{
      'endpointId',
      'kind',
      'protocol',
      'displayName',
      'baseUri',
      'readOnly',
      'enabled',
    };
    if (!raw.keys.every(allowedKeys.contains)) return null;

    final endpointId = jsonString(raw['endpointId'])?.trim() ?? '';
    final kind = jsonString(raw['kind'])?.trim() ?? '';
    final protocol = jsonString(raw['protocol'])?.trim() ?? '';
    final displayName = jsonString(raw['displayName'])?.trim() ?? '';
    final baseUri = jsonString(raw['baseUri'])?.trim() ?? '';
    final readOnly = raw.containsKey('readOnly')
        ? jsonBool(raw['readOnly'])
        : true;
    final enabled = raw.containsKey('enabled')
        ? jsonBool(raw['enabled'])
        : true;

    if (endpointId.isEmpty ||
        !_validEndpointKeyRegex.hasMatch(endpointId) ||
        kind != 'privateCloud' ||
        !allowedProtocols.contains(protocol) ||
        displayName.isEmpty ||
        readOnly == null ||
        enabled == null ||
        !_isAllowedLanEndpointUri(baseUri, protocol: protocol)) {
      return null;
    }

    return ProfileRemoteEndpointEntry(
      endpointId: endpointId,
      kind: kind,
      protocol: protocol,
      displayName: displayName,
      baseUri: baseUri,
      readOnly: readOnly,
      enabled: enabled,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileRemoteEndpointEntry &&
          endpointId == other.endpointId &&
          kind == other.kind &&
          protocol == other.protocol &&
          displayName == other.displayName &&
          baseUri == other.baseUri &&
          readOnly == other.readOnly &&
          enabled == other.enabled;

  @override
  int get hashCode => Object.hash(
    endpointId,
    kind,
    protocol,
    displayName,
    baseUri,
    readOnly,
    enabled,
  );
}

@immutable
final class VelaProfileBackup {
  /// Pass immutable collections when constructing directly.
  const VelaProfileBackup({
    this.schemaVersion = currentSchemaVersion,
    required this.exportedAtUtcIso,
    required this.appVersion,
    this.shortcuts,
    this.appearance,
    this.playback,
    this.runtime,
    this.allowSpeedWithEnhancement,
    this.customEnhancementSlots = const <CustomEnhancementSlot>[],
    this.enhancementEnabled,
    this.enhancementPreset,
    this.audio,
    this.danmakuPreferences,
    this.danmakuBlockRules,
    this.danmakuBindings = const <Map<String, Object?>>[],
    this.danmakuSeriesBindings = const <Map<String, Object?>>[],
    this.recentWatch = const <Map<String, Object?>>[],
    this.manualBangumiBindings,
    this.seriesPreferences,
    this.identityOverrides,
    this.workspacePreferences,
    this.danmakuSourceStates,
    this.remoteEndpoints,
  });

  static const String formatMagic = 'vela-profile';
  static const int v1SchemaVersion = 1;
  static const int v2SchemaVersion = 2;
  static const int currentSchemaVersion = v2SchemaVersion;

  final int schemaVersion;
  final String exportedAtUtcIso;
  final String appVersion;
  final ShortcutConfig? shortcuts;
  final AppearancePreferences? appearance;
  final PlaybackPreferences? playback;
  final AppRuntimePreferences? runtime;
  final bool? allowSpeedWithEnhancement;
  final List<CustomEnhancementSlot> customEnhancementSlots;
  final bool? enhancementEnabled;
  final String? enhancementPreset;
  final AudioPreferences? audio;
  final Map<String, Object?>? danmakuPreferences;
  final DanmakuBlockListConfig? danmakuBlockRules;
  final List<Map<String, Object?>> danmakuBindings;
  final List<Map<String, Object?>> danmakuSeriesBindings;
  final List<Map<String, Object?>> recentWatch;

  // Schema v2 nullable partitions: null means missing partition (preserve local);
  // non-null empty list means explicitly empty.
  final List<ProfileManualBangumiBinding>? manualBangumiBindings;
  final List<ProfileSeriesPreferenceEntry>? seriesPreferences;
  final List<ProfileIdentityOverrideEntry>? identityOverrides;
  final ProfileWorkspacePreferences? workspacePreferences;
  final List<DanmakuSourceStateEntry>? danmakuSourceStates;
  final List<ProfileRemoteEndpointEntry>? remoteEndpoints;

  /// Whether [remoteEndpoints] includes at least one LAN/private-network host
  /// allowed under ruling 3A, so the UI can display an explicit prompt before
  /// exporting.
  bool get hasLanRemoteEndpoints =>
      remoteEndpoints?.any((entry) {
        final uri = Uri.tryParse(entry.baseUri);
        if (uri == null) return false;
        return _isAllowedLanEndpointUri(entry.baseUri) &&
            _isLanEndpointHost(uri.host);
      }) ??
      false;

  factory VelaProfileBackup.sanitized({
    int schemaVersion = currentSchemaVersion,
    required String exportedAtUtcIso,
    required String appVersion,
    ShortcutConfig? shortcuts,
    AppearancePreferences? appearance,
    PlaybackPreferences? playback,
    AppRuntimePreferences? runtime,
    bool? allowSpeedWithEnhancement,
    List<CustomEnhancementSlot> customEnhancementSlots = const [],
    bool? enhancementEnabled,
    String? enhancementPreset,
    AudioPreferences? audio,
    Map<String, Object?>? danmakuPreferences,
    DanmakuBlockListConfig? danmakuBlockRules,
    List<Map<String, Object?>> danmakuBindings = const [],
    List<Map<String, Object?>> danmakuSeriesBindings = const [],
    List<Map<String, Object?>> recentWatch = const [],
    List<ProfileManualBangumiBinding>? manualBangumiBindings,
    List<ProfileSeriesPreferenceEntry>? seriesPreferences,
    List<ProfileIdentityOverrideEntry>? identityOverrides,
    ProfileWorkspacePreferences? workspacePreferences,
    List<DanmakuSourceStateEntry>? danmakuSourceStates,
    List<ProfileRemoteEndpointEntry>? remoteEndpoints,
  }) {
    final snapshot = VelaProfileBackup(
      schemaVersion: schemaVersion,
      exportedAtUtcIso: exportedAtUtcIso,
      appVersion: appVersion,
      shortcuts: shortcuts,
      appearance: appearance,
      playback: playback,
      runtime: runtime,
      allowSpeedWithEnhancement: allowSpeedWithEnhancement,
      customEnhancementSlots: customEnhancementSlots,
      enhancementEnabled: enhancementEnabled,
      enhancementPreset: enhancementPreset,
      audio: audio,
      danmakuPreferences: danmakuPreferences,
      danmakuBlockRules: danmakuBlockRules,
      danmakuBindings: danmakuBindings,
      danmakuSeriesBindings: danmakuSeriesBindings,
      recentWatch: recentWatch,
      manualBangumiBindings: manualBangumiBindings,
      seriesPreferences: seriesPreferences,
      identityOverrides: identityOverrides,
      workspacePreferences: workspacePreferences,
      danmakuSourceStates: danmakuSourceStates,
      remoteEndpoints: remoteEndpoints,
    );
    return _requireValid(snapshot._portableJson()).profile!;
  }

  Map<String, Object?> toJson() {
    final json = _portableJson();
    _requireValid(json);
    return json;
  }

  String encodePrettyJson() =>
      const JsonEncoder.withIndent('  ').convert(toJson());

  Map<String, Object?> _portableJson() => _cleanMap({
    'format': formatMagic,
    'schemaVersion': schemaVersion,
    'exportedAtUtcIso': exportedAtUtcIso,
    'appVersion': appVersion,
    if (shortcuts != null) 'shortcuts': shortcuts!.toJson(),
    if (appearance != null) 'appearance': appearance!.toJson(),
    if (playback != null) 'playback': playback!.toJson(),
    if (runtime != null) 'runtime': runtime!.toJson(),
    'allowSpeedWithEnhancement': ?allowSpeedWithEnhancement,
    'customEnhancementSlots': [
      for (final slot in customEnhancementSlots)
        _portableSlot(slot.toSanitizedExportJson()),
    ],
    'enhancementEnabled': ?enhancementEnabled,
    'enhancementPreset': ?enhancementPreset,
    if (audio case final settings?)
      'audio': settings
          .copyWith(
            deviceName: 'auto',
            deviceDelaysSeconds: {'auto': ?settings.deviceDelaysSeconds['auto']},
          )
          .toJson(),
    if (danmakuPreferences case final prefs?)
      'danmakuPreferences': {
        for (final entry in prefs.entries)
          if (_danmakuPreferencesShape.containsKey(entry.key))
            entry.key: entry.value,
      },
    if (danmakuBlockRules case final config?)
      'danmakuBlockRules': {
        ...config.toJson(),
        'rules': [
          for (final rule in config.rules)
            if (_stringRisk(rule.id) == null &&
                _stringRisk(rule.pattern) == null)
              rule.toJson(),
        ],
      },
    'danmakuBindings': _portableBindings(danmakuBindings),
    'danmakuSeriesBindings': _portableBindings(danmakuSeriesBindings),
    'recentWatch': [
      for (final row in recentWatch) ?_portableWatchRecord(row),
    ],
    if (manualBangumiBindings case final bindings?)
      'manualBangumiBindings': [
        for (final entry in bindings)
          if (ProfileManualBangumiBinding.isPortableManualScopeKey(
                entry.seriesScopeKey,
              ) &&
              entry.bangumiSubjectId > 0 &&
              (entry.bangumiChineseTitle.trim().isNotEmpty ||
                  entry.bangumiOriginalTitle.trim().isNotEmpty) &&
              DateTime.tryParse(entry.updatedAtUtcIso)?.isUtc == true &&
              _stringRisk(entry.bangumiChineseTitle) == null &&
              _stringRisk(entry.bangumiOriginalTitle) == null)
            entry.toJson(),
      ],
    if (seriesPreferences case final prefs?)
      'seriesPreferences': [
        for (final entry in prefs)
          if (entry.seriesId.trim().isNotEmpty &&
              !_isPathKey(entry.seriesId) &&
              _stringRisk(entry.seriesId) == null)
            entry.toJson(),
      ],
    if (identityOverrides case final overrides?)
      'identityOverrides': [
        for (final entry in overrides)
          if (ProfileIdentityOverrideEntry.fromJson(entry.toJson()) != null)
            entry.toJson(),
      ],
    if (workspacePreferences case final workspace?)
      'workspacePreferences': workspace.toJson(),
    if (danmakuSourceStates case final states?)
      'danmakuSourceStates': [
        for (final entry in states)
          if (entry.sourceKey.trim().isNotEmpty &&
              _stringRisk(entry.sourceKey) == null)
            entry.toJson(),
      ],
    if (remoteEndpoints case final endpoints?)
      'remoteEndpoints': [
        for (final entry in endpoints)
          if (ProfileRemoteEndpointEntry.fromJson(entry.toJson()) != null &&
              _stringRisk(entry.endpointId) == null &&
              _stringRisk(entry.displayName) == null)
            entry.toJson(),
      ],
  });

  static VelaProfileValidationResult decodeAndValidate(String rawJson) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } on FormatException {
      return _invalid('invalid_json', 'Expected valid JSON.');
    }
    return _validate(decoded, rawJson: rawJson);
  }

  static List<String> scanForbiddenSecretsOrPaths(Object? jsonNode) {
    if (jsonNode is String) {
      try {
        return _scanJsonText(jsonNode, jsonDecode(jsonNode));
      } on FormatException {
        // The caller may have passed a standalone string value.
      }
    }
    return _scan(jsonNode);
  }
}

bool _deepEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map<Object?, Object?> && b is Map<Object?, Object?>) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || !_deepEquals(entry.value, b[entry.key])) {
        return false;
      }
    }
    return true;
  }
  if (a is List<Object?> && b is List<Object?>) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

VelaProfileValidationResult _requireValid(Map<String, Object?> json) {
  final result = _validate(json);
  if (!result.isValid) throw StateError(result.errorMessage!);
  return result;
}

VelaProfileValidationResult _invalid(String code, String message) =>
    VelaProfileValidationResult(
      isValid: false,
      errorCode: code,
      errorMessage: message,
    );

VelaProfileValidationResult _validate(Object? raw, {String? rawJson}) {
  if (raw is! Map<String, Object?> ||
      raw['format'] != VelaProfileBackup.formatMagic) {
    return _invalid('invalid_format', 'Expected a vela-profile object.');
  }
  final version = raw['schemaVersion'];
  if (version is! int ||
      (version != VelaProfileBackup.v1SchemaVersion &&
          version != VelaProfileBackup.v2SchemaVersion)) {
    return _invalid(
      'unsupported_schema',
      'Unsupported vela-profile schemaVersion.',
    );
  }
  final risks = rawJson == null ? _scan(raw) : _scanJsonText(rawJson, raw);
  if (risks.isNotEmpty) {
    return _invalid(
      'forbidden_content',
      'The profile contains a local path, non-portable endpoint or secret.',
    );
  }
  final exportedAt = raw['exportedAtUtcIso'];
  final appVersion = raw['appVersion'];
  final expectedShape = version == VelaProfileBackup.v1SchemaVersion
      ? _profileShapeV1
      : _profileShapeV2;
  if (exportedAt is! String ||
      DateTime.tryParse(exportedAt)?.isUtc != true ||
      appVersion is! String ||
      appVersion.trim().isEmpty ||
      !_matchesShape(raw, expectedShape)) {
    return _invalid(
      'invalid_structure',
      'Invalid vela-profile section or metadata.',
    );
  }
  if (!_portableSections(raw, version)) {
    return _invalid('invalid_structure', 'Invalid portable profile section.');
  }

  return VelaProfileValidationResult(
    isValid: true,
    profile: VelaProfileBackup(
      schemaVersion: version,
      exportedAtUtcIso: exportedAt,
      appVersion: appVersion,
      shortcuts: _read(raw, 'shortcuts', ShortcutConfig.fromJson),
      appearance: _read(raw, 'appearance', AppearancePreferences.fromJson),
      playback: _read(raw, 'playback', PlaybackPreferences.fromJson),
      runtime: _read(raw, 'runtime', AppRuntimePreferences.fromJson),
      allowSpeedWithEnhancement: raw['allowSpeedWithEnhancement'] as bool?,
      customEnhancementSlots: List.unmodifiable([
        if (raw['customEnhancementSlots'] case final List<Object?> slots)
          for (final slot in slots) CustomEnhancementSlot.fromImportJson(slot)!,
      ]),
      enhancementEnabled: raw['enhancementEnabled'] as bool?,
      enhancementPreset: raw['enhancementPreset'] as String?,
      audio: _read(raw, 'audio', AudioPreferences.fromJson),
      danmakuPreferences: raw['danmakuPreferences'] == null
          ? null
          : _cleanMap(raw['danmakuPreferences'] as Map<String, Object?>),
      danmakuBlockRules: _read(
        raw,
        'danmakuBlockRules',
        DanmakuBlockListConfig.fromJson,
      ),
      danmakuBindings: _readRows(raw['danmakuBindings']),
      danmakuSeriesBindings: _readRows(raw['danmakuSeriesBindings']),
      recentWatch: _readRows(raw['recentWatch']),
      manualBangumiBindings: _readTypedList(
        raw['manualBangumiBindings'],
        ProfileManualBangumiBinding.fromJson,
      ),
      seriesPreferences: _readTypedList(
        raw['seriesPreferences'],
        ProfileSeriesPreferenceEntry.fromJson,
      ),
      identityOverrides: _readTypedList(
        raw['identityOverrides'],
        ProfileIdentityOverrideEntry.fromJson,
      ),
      workspacePreferences: _read(
        raw,
        'workspacePreferences',
        ProfileWorkspacePreferences.fromJson,
      ),
      danmakuSourceStates: _readTypedList(
        raw['danmakuSourceStates'],
        DanmakuSourceStateEntry.fromJson,
      ),
      remoteEndpoints: _readTypedList(
        raw['remoteEndpoints'],
        ProfileRemoteEndpointEntry.fromJson,
      ),
    ),
  );
}

T? _read<T>(
  Map<String, Object?> raw,
  String key,
  T? Function(Object?) parse,
) => raw[key] == null ? null : parse(raw[key]);

List<Map<String, Object?>> _readRows(Object? raw) =>
    List<Map<String, Object?>>.unmodifiable([
      if (raw case final List<Object?> rows)
        for (final row in rows) _cleanMap(row as Map<String, Object?>),
    ]);

List<T>? _readTypedList<T>(Object? raw, T? Function(Object?) parse) {
  if (raw == null) return null;
  if (raw is! List<Object?>) return null;
  return List<T>.unmodifiable([for (final item in raw) parse(item)!]);
}

// Sample values describe types. Maps list optional members, and a single list
// entry describes all elements. One-field records describe nullable values.
final _shortcutShape = {
  ...ShortcutConfig.defaults.toJson(),
  'bindings': {
    for (final action in ShortcutAction.values)
      action.storageKey: {
        'primary': (_chordShape,),
        'secondary': (_chordShape,),
      },
  },
};
final _chordShape = const ShortcutChord(usbHidUsage: 1).toJson();
final _slotShape = {
  ...const CustomEnhancementSlot(id: '', name: '').toSanitizedExportJson(),
  'chains': [
    {
      ...CustomEnhancementChain.purePostProcess.toJson(),
      'modelNames': [''],
      'preUpscaleResizeFactor': (0.0,),
      'preUpscaleResizeHeight': (0,),
    },
  ],
  'extraRawKeys': (Object? raw) =>
      raw is Map<String, Object?> && raw.values.every((value) => value is String),
};

const _episodeBindingShape = <String, Object?>{
  'key': '',
  'storageKey': '',
  'mediaCanonicalId': '',
  'episodeKey': '',
  'episodeId': 0,
  'label': '',
  'serverUrl': '',
  'serverLabel': '',
  'updatedAt': '',
  'isManual': false,
};
bool _positiveOrdinal(Object? value) =>
    value is int && value > 0 && value <= 0x7fffffff;

bool _signedOffset(Object? value) =>
    value is int && value >= -0x80000000 && value <= 0x7fffffff;

final _scopedSeriesSuffix = RegExp(r'::season=\d*::part=\d*$', caseSensitive: false);

final _seriesBindingShape = <String, Object?>{
  'key': '',
  'storageKey': '',
  'seriesKey': '',
  'bangumiId': 0,
  'bangumiTitle': '',
  'seasonNumber': _positiveOrdinal,
  'partNumber': _positiveOrdinal,
  'startEpisode': _positiveOrdinal,
  'labelOffset': _signedOffset,
  'episodeOffset': _signedOffset,
  'numberingMode': (Object? v) => v == 'absolute' || v == 'season',
  'mappingEvidence': (Object? v) => v == 'manual' || v == 'verifiedCatalogue',
  'serverUrl': '',
  'serverLabel': '',
  'updatedAt': '',
  'isManual': false,
};
const _recentWatchShape = <String, Object?>{
  'md5': '',
  'partialHash16Mb': '',
  'bangumiSubjectId': 0,
  'seriesKey': '',
  'episodeNumber': 0,
  'displayTitle': '',
  'lastPositionMs': 0,
  'durationMs': 0,
  'lastOpenedAt': '',
  'lastSlot': 0,
};

const _manualBindingShape = <String, Object?>{
  'seriesScopeKey': '',
  'bangumiSubjectId': 0,
  'bangumiChineseTitle': '',
  'bangumiOriginalTitle': ('',),
  'updatedAtUtcIso': '',
};

final _danmakuFilterShape = <String, Object?>{
  ...DanmakuFilterConfig.defaults.toJson(),
  'blockedKeywords': [''],
};

final _seriesPreferenceShape = <String, Object?>{
  'seriesId': '',
  'audioLanguage': ('',),
  'subtitleLanguage': ('',),
  'subtitleDelayMs': (0,),
  'subtitleScale': (
    (Object? v) => v is num && v.isFinite && v >= 0.5 && v <= 2.0,
  ),
  'danmakuEnabled': (false,),
  'danmakuOffsetMs': (0,),
  'danmakuFilter': (_danmakuFilterShape,),
  'slotRef': ('',),
};

const _identityOverrideShape = <String, Object?>{
  'overrideId': '',
  'sequence': 0,
  'kind': '',
  'fromId': '',
  'toId': '',
  'createdAt': '',
  'endpointId': ('',),
  'providerItemId': ('',),
};

const _workspacePreferencesShape = <String, Object?>{
  'libraryFilter': '',
  'librarySort': '',
  'libraryViewMode': '',
};

const _danmakuSourceStateShape = <String, Object?>{
  'sourceKey': '',
  'enabled': false,
};

const _remoteEndpointShape = <String, Object?>{
  'endpointId': '',
  'kind': '',
  'protocol': '',
  'displayName': '',
  'baseUri': '',
  'readOnly': true,
  'enabled': true,
};

final _profileShapeV1 = <String, Object?>{
  'format': '',
  'schemaVersion': 0,
  'exportedAtUtcIso': '',
  'appVersion': '',
  'shortcuts': (_shortcutShape,),
  'appearance': (AppearancePreferences.defaults.toJson(),),
  'playback': ({
    ...PlaybackPreferences.defaults.toJson(),
    'autoNextEpisode': true,
  },),
  'runtime': ({
    ...AppRuntimePreferences.defaults.toJson(),
    'alternatePosters': (false,),
    'downloadSource': {'mode': '', 'customMirrorPrefix': ('',)},
  },),
  'allowSpeedWithEnhancement': (false,),
  'customEnhancementSlots': [_slotShape],
  'enhancementEnabled': (false,),
  'enhancementPreset': ('',),
  'audio': ({
    ...AudioPreferences.defaults.toJson(),
    'deviceDelaysSeconds': {'auto': 0.0},
  },),
  'danmakuPreferences': (_validDanmakuPreferences,),
  'danmakuBlockRules': ({
    ...DanmakuBlockListConfig.defaults.toJson(),
    'rules': [
      {
        ...const DanmakuBlockRule(id: '', pattern: '').toJson(),
        'kind': ('',),
        'similarityThreshold': (
          (Object? v) => v is num && v.isFinite && v >= 0.60 && v <= 0.98,
        ),
      },
    ],
  },),
  'danmakuBindings': [_episodeBindingShape],
  'danmakuSeriesBindings': [_seriesBindingShape],
  'recentWatch': [_recentWatchShape],
};

final _profileShapeV2 = <String, Object?>{
  ..._profileShapeV1,
  'manualBangumiBindings': ([_manualBindingShape],),
  'seriesPreferences': ([_seriesPreferenceShape],),
  'identityOverrides': ([_identityOverrideShape],),
  'workspacePreferences': (_workspacePreferencesShape,),
  'danmakuSourceStates': ([_danmakuSourceStateShape],),
  'remoteEndpoints': ([_remoteEndpointShape],),
};

final _danmakuPreferencesShape = <String, Object?>{
  ...DanmakuFilterConfig.defaults.toJson(),
  'blockedKeywords': [''],
  'scrollSpeed': 0.0,
  'scaleWithScreen': false,
  'avoidSubtitles': false,
  'fontFamily': ('',),
  'strokeStyle': '',
  'inlineInteractionEnabled': false,
  'hdrAdaptiveEnabled': false,
  'hdrAdaptiveStrength': (Object? v) =>
      v is num && v.isFinite && v >= 0.0 && v <= 1.0,
  'offlineArchiveMaxBytes': (Object? v) => v is int && v > 0,
};

bool _validDanmakuPreferences(Object? raw) =>
    raw is Map<String, Object?> &&
    raw.entries.every(
      (entry) =>
          _danmakuPreferencesShape.containsKey(entry.key) &&
          _matchesShape(entry.value, _danmakuPreferencesShape[entry.key]),
    );

bool _matchesShape(Object? value, Object? sample) => switch (sample) {
  (final inner,) => value == null || _matchesShape(value, inner),
  Map<String, Object?>() =>
    value is Map<String, Object?> &&
        value.entries.every(
          (entry) =>
              sample.containsKey(entry.key) &&
              _matchesShape(entry.value, sample[entry.key]),
        ),
  List<Object?>() =>
    value is List<Object?> &&
        (sample.isEmpty
            ? value.isEmpty
            : value.every((element) => _matchesShape(element, sample.first))),
  bool() => value is bool,
  int() => value is int,
  num() => value is num && value.isFinite,
  String() => value is String,
  final bool Function(Object?) validate => validate(value),
  _ => value == null,
};

bool _portableSections(Map<String, Object?> raw, int version) {
  if (raw['danmakuSeriesBindings'] case final List<Object?> rows) {
    for (final row in rows.cast<Map<String, Object?>>()) {
      // An unscoped base must never impersonate a different row's storage key.
      if (row['seriesKey'] case final String base
          when _scopedSeriesSuffix.hasMatch(base.trim())) {
        return false;
      }
      // Legacy profiles may contain partial, unscoped rows. New scopes must
      // be complete and any redundant key must agree with their coordinates.
      if (row.containsKey('seasonNumber') || row.containsKey('partNumber')) {
        final binding = DanmakuSeriesBinding.fromJson(row);
        if (binding == null ||
            (row.containsKey('storageKey') &&
                row['storageKey'] != binding.storageKey)) {
          return false;
        }
      }
    }
  }
  if (raw['shortcuts'] case {'bindings': final Map<String, Object?> bindings}) {
    for (final entry in bindings.values.cast<Map<String, Object?>>()) {
      for (final chord in entry.values.nonNulls) {
        if (ShortcutChord.fromJson(chord) == null) return false;
      }
    }
  }
  if (raw['audio'] case {'deviceName': final String device}
      when device != 'auto') {
    return false;
  }
  if (raw['customEnhancementSlots'] case final List<Object?> slots) {
    for (final slot in slots.cast<Map<String, Object?>>()) {
      if (CustomEnhancementSlot.fromImportJson(slot) == null) return false;
      if (slot['extraRawKeys'] case final Map<String, Object?> extras) {
        if (!validateCustomSlotRawIni(extras.cast<String, String>()).isValid) {
          return false;
        }
      }
    }
  }
  if (raw['danmakuBlockRules'] case {'rules': final List<Object?> rules}) {
    if (rules.any((rule) => DanmakuBlockRule.fromJson(rule) == null)) {
      return false;
    }
  }
  if (version >= VelaProfileBackup.v2SchemaVersion) {
    if (raw['manualBangumiBindings'] case final List<Object?> rows) {
      if (rows.any((row) => ProfileManualBangumiBinding.fromJson(row) == null)) {
        return false;
      }
    }
    if (raw['seriesPreferences'] case final List<Object?> rows) {
      if (rows.any((row) => ProfileSeriesPreferenceEntry.fromJson(row) == null)) {
        return false;
      }
    }
    if (raw['identityOverrides'] case final List<Object?> rows) {
      if (rows.any((row) => ProfileIdentityOverrideEntry.fromJson(row) == null)) {
        return false;
      }
    }
    if (raw['workspacePreferences'] case final Object workspace) {
      if (ProfileWorkspacePreferences.fromJson(workspace) == null) {
        return false;
      }
    }
    if (raw['danmakuSourceStates'] case final List<Object?> rows) {
      if (rows.any((row) => DanmakuSourceStateEntry.fromJson(row) == null)) {
        return false;
      }
    }
    if (raw['remoteEndpoints'] case final List<Object?> rows) {
      if (rows.any((row) => ProfileRemoteEndpointEntry.fromJson(row) == null)) {
        return false;
      }
    }
  }
  return true;
}

const _bindingKeys = {
  'key',
  'storageKey',
  'mediaCanonicalId',
  'episodeKey',
  'seriesKey',
};

List<Map<String, Object?>> _portableBindings(List<Map<String, Object?>> rows) =>
    [
      for (final row in rows)
        if (!_bindingKeys.any((key) => _isPathKey(row[key])))
          {
            for (final entry in row.entries)
              if (entry.value != null &&
                  (entry.key != 'serverLabel' ||
                      _stringRisk(row['serverUrl']) == null))
                entry.key: entry.value,
          },
    ];

Map<String, Object?>? _portableWatchRecord(Map<String, Object?> row) {
  final portable = _cleanMap({
    for (final key in _recentWatchShape.keys) key: ?row[key],
  });
  return portable.isEmpty ? null : portable;
}

Map<String, Object?> _portableSlot(Map<String, Object?> slot) {
  final portable = _cleanMap(slot);
  return {
    ...portable,
    'id': portable['id'] ?? 'custom-slot',
    'name': portable['name'] ?? 'Custom slot',
  };
}

const _maxNesting = 64;
const _forbiddenFields = {
  'byorroot',
  'managedruntimeroot',
  'proxyoverride',
  'proxyurl',
  'proxy',
  'proxypassword',
  'proxyusername',
  'proxyauthorization',
  'windowbounds',
  'runtimesource',
  'locator',
  'thumbnailpath',
  'localthumbnailpath',
  'token',
  'accesstoken',
  'refreshtoken',
  'apitoken',
  'apikey',
  'secret',
  'clientsecret',
  'password',
  'authorization',
  'cookie',
  'cookies',
  'credential',
  'credentials',
  'credentialref',
  'lastscannedat',
  'dpapi',
  'outboundproxy',
  'danmakuproxy',
  'offlinearchive',
  'archivebody',
  'originalurl',
  'directurl',
};
final _fieldSeparators = RegExp('[^a-z0-9]');
final _secretFieldSuffix = RegExp(
  r'(?:token|secret|password|apikey|credentials?)$',
);
final _localPath = RegExp(
  r'(?:^|[^a-z0-9])[a-z]:[/\\]|\\\\[^/\\\s]+[/\\]|'
  r'(?<![:/])//[^/\s]+/|'
  r'''(?:^|[\s='"([:,])/(?:users|home|private|mnt|media|volumes|var|tmp|etc|opt|root)(?:[/\\]|$)|'''
  r'\bfile:|%userprofile%|%localappdata%|\$(?:\{home\}|home\b)',
  caseSensitive: false,
);
final _wasapiDeviceId = RegExp(
  r'\bwasapi/|\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\}',
  caseSensitive: false,
);
final _credentials = RegExp(
  r'(?:^|[\s/([="])[^:/\s@()"]+:[^/\s@()"]+@|'
  r'\b(?:[a-z_]*token|[a-z_]*key|[a-z_]*secret|password|authorization)'
  r'\s*=\s*\S+|\bbearer\s+[a-z0-9._~+/-]+',
  caseSensitive: false,
);
final _url = RegExp(
  r'\b[a-z][a-z0-9+.-]*://[^\s<>"\x27]+',
  caseSensitive: false,
);
final _privateV4 = RegExp(
  r'(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])',
);
final _numericHost = RegExp(
  r'^(?:0x[0-9a-f]+|\d+)(?:\.(?:0x[0-9a-f]+|\d+))*$',
  caseSensitive: false,
);
final _decimalV4 = RegExp(r'^(?:(?:0|[1-9]\d{0,2})\.){3}(?:0|[1-9]\d{0,2})$');
final _percentByte = RegExp(r'%([0-7][0-9a-f])', caseSensitive: false);
final _pathKeyChars = RegExp(
  r'[/\\\u2044\u2215\u29f5\uff0f\uff3c]|^[a-z]:',
  caseSensitive: false,
);
final _validEndpointKeyRegex = RegExp(r'^[a-zA-Z0-9_.:-]+$');
final _validHostnameRegex = RegExp(
  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$',
);
final _controlOrSpaceUriRegex = RegExp(r'[\x00-\x20\x7F\\]');
final _dotDotSegmentUriRegex = RegExp(r'(?:^|/)\.\.(?:/|\?|#|$)');
final _encodedDangerUriRegex = RegExp(
  r'%(?:0[0-9a-f]|1[0-9a-f]|2e|2f|40|5c|7f)',
  caseSensitive: false,
);

bool _isPathKey(Object? value) =>
    value is String && _stringRisk(value, isPathKey: true) != null;

bool _forbiddenFieldName(String key) {
  final normalized = key.toLowerCase().replaceAll(_fieldSeparators, '');
  return _forbiddenFields.contains(normalized) ||
      _secretFieldSuffix.hasMatch(normalized);
}

String? _stringRisk(
  Object? value, {
  int depth = 0,
  bool isKey = false,
  bool isPathKey = false,
}) {
  if (value is! String || value.isEmpty) return null;
  if (depth > _maxNesting) return 'nesting_limit';
  if (isKey && _forbiddenFieldName(value)) return 'forbidden_field';
  if (isPathKey && _pathKeyChars.hasMatch(value.trimLeft())) {
    return 'local_identity_key';
  }
  if (_localPath.hasMatch(value) || _wasapiDeviceId.hasMatch(value)) {
    return 'local_path_or_device';
  }
  if (_credentials.hasMatch(value)) return 'credentials';
  for (final match in _url.allMatches(value)) {
    if (!_portableUrl(match[0]!)) return 'non_portable_url';
  }
  for (final match in _privateV4.allMatches(value)) {
    if (_isPrivateV4(match[0]!)) return 'private_address';
  }
  if (_percentByte.hasMatch(value)) {
    final decoded = value.replaceAllMapped(
      _percentByte,
      (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
    );
    final risk = _stringRisk(
      decoded,
      depth: depth + 1,
      isKey: isKey,
      isPathKey: isPathKey,
    );
    if (risk != null) return risk;
  }
  final trimmed = value.trimLeft();
  if (trimmed.startsWith('{') ||
      trimmed.startsWith('[') ||
      trimmed.startsWith('"')) {
    try {
      final nested = _scanJsonText(
        value,
        jsonDecode(value),
        initialDepth: depth + 1,
      );
      if (nested.isNotEmpty) return nested.first;
    } on FormatException {
      // Ordinary text can start with a bracket or quote.
    }
  }
  return null;
}

bool _portableUrl(String text) {
  final uri = Uri.tryParse(text);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return false;
  }
  try {
    if (uri.queryParametersAll.keys.any(_forbiddenFieldName)) return false;
  } on FormatException {
    return false;
  }
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (host.contains(':')) {
    final List<int> bytes;
    try {
      bytes = Uri.parseIPv6Address(host);
    } on FormatException {
      return false;
    }
    if (bytes.take(10).every((byte) => byte == 0)) {
      // Unspecified, loopback, and IPv4-compatible/mapped addresses.
      if (bytes[10] == 0 && bytes[11] == 0 ||
          bytes[10] == 255 && bytes[11] == 255) {
        return !_isPrivateV4(bytes.skip(12).join('.'));
      }
    }
    return bytes[0] & 0xE0 == 0x20; // Global unicast.
  }
  if (_numericHost.hasMatch(host)) {
    // Reject non-canonical forms, which clients can resolve as IPv4.
    return _decimalV4.hasMatch(host) &&
        host.split('.').every((part) => int.parse(part) <= 255) &&
        !_isPrivateV4(host);
  }
  return host.contains('.') &&
      !const ['.localhost', '.local', '.lan', '.internal', '.home.arpa']
          .any(host.endsWith);
}

/// Ruling 3A validator scoped exclusively to `remoteEndpoints[].baseUri`.
bool _isAllowedLanEndpointUri(String raw, {String? protocol}) {
  if (raw.isEmpty || raw != raw.trim()) return false;
  if (_controlOrSpaceUriRegex.hasMatch(raw) ||
      _dotDotSegmentUriRegex.hasMatch(raw) ||
      _encodedDangerUriRegex.hasMatch(raw) ||
      raw.contains('?') ||
      raw.contains('#') ||
      _localPath.hasMatch(raw) ||
      _wasapiDeviceId.hasMatch(raw) ||
      _credentials.hasMatch(raw)) {
    return false;
  }

  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  const allowedSchemes = <String>{
    'http',
    'https',
    'dav',
    'davs',
    'webdav',
    'webdavs',
  };
  if (!allowedSchemes.contains(scheme)) return false;
  if ((protocol == 'emby' || protocol == 'jellyfin') &&
      scheme != 'http' &&
      scheme != 'https') {
    return false;
  }
  if (uri.userInfo.isNotEmpty ||
      uri.authority.contains('@') ||
      uri.hasQuery ||
      uri.hasFragment) {
    return false;
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
  if (uri.pathSegments.any((segment) => segment == '..' || segment == '.')) {
    return false;
  }

  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (host.isEmpty || host.contains('%')) return false;
  if (host.contains(':')) {
    final List<int> bytes;
    try {
      bytes = Uri.parseIPv6Address(host);
    } on FormatException {
      return false;
    }
    // Reject unspecified ::
    if (bytes.every((byte) => byte == 0)) return false;
    // Reject multicast ff00::/8
    if (bytes[0] == 0xFF) return false;
    // Reject link-local fe80::/10
    if (bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80) return false;
    // IPv4-compatible/mapped addresses: check embedded IPv4 with LAN rules.
    if (bytes.take(10).every((byte) => byte == 0) &&
        ((bytes[10] == 0 && bytes[11] == 0) ||
            (bytes[10] == 0xFF && bytes[11] == 0xFF))) {
      // Allow ::1 loopback.
      if (bytes[10] == 0 &&
          bytes[11] == 0 &&
          bytes[12] == 0 &&
          bytes[13] == 0 &&
          bytes[14] == 0 &&
          bytes[15] == 1) {
        return true;
      }
      return _isAllowedLanV4(bytes.skip(12).join('.'));
    }
    // Allow Global Unicast (2000::/3) and Unique Local Addresses (fc00::/7).
    return (bytes[0] & 0xE0) == 0x20 || (bytes[0] & 0xFE) == 0xFC;
  }

  if (_numericHost.hasMatch(host)) {
    return _decimalV4.hasMatch(host) && _isAllowedLanV4(host);
  }
  return _validHostnameRegex.hasMatch(host);
}

bool _isAllowedLanV4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final bytes = parts.map(int.tryParse).toList();
  if (bytes.any((byte) => byte == null || byte < 0 || byte > 255)) return false;
  final first = bytes[0]!;
  final second = bytes[1]!;
  // Reject 0.0.0.0/8, 169.254.0.0/16 (link-local/metadata), and >=224 (multicast/reserved).
  if (first == 0 || first >= 224 || (first == 169 && second == 254)) {
    return false;
  }
  return true;
}

bool _isLanEndpointHost(String rawHost) {
  final host = rawHost.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (host.isEmpty) return false;
  if (host.contains(':')) {
    try {
      final bytes = Uri.parseIPv6Address(host);
      // ULA fc00::/7, loopback ::1, or mapped private IPv4.
      if ((bytes[0] & 0xFE) == 0xFC) return true;
      if (bytes.take(15).every((b) => b == 0) && bytes[15] == 1) return true;
      if (bytes.take(10).every((b) => b == 0) &&
          bytes[10] == 0xFF &&
          bytes[11] == 0xFF) {
        return _isPrivateV4(bytes.skip(12).join('.'));
      }
      return false;
    } on FormatException {
      return true;
    }
  }
  if (_decimalV4.hasMatch(host)) return _isPrivateV4(host);
  return !host.contains('.') ||
      host == 'localhost' ||
      const ['.localhost', '.local', '.lan', '.internal', '.home.arpa']
          .any(host.endsWith);
}

bool _isPrivateV4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final bytes = parts.map(int.tryParse).toList();
  if (bytes.any((byte) => byte == null || byte < 0 || byte > 255)) return false;
  final first = bytes[0]!;
  final second = bytes[1]!;
  return first == 0 ||
      first == 10 ||
      first == 127 ||
      first >= 224 ||
      first == 169 && second == 254 ||
      first == 172 && second >= 16 && second <= 31 ||
      first == 192 && second == 168 ||
      first == 100 && second >= 64 && second <= 127;
}

List<String> _scan(Object? node, {int initialDepth = 0}) {
  final risks = <String>{};
  final pending = <({Object? value, int depth, bool isRemoteEndpointsList, bool isRemoteEndpointItem})>[
    (
      value: node,
      depth: initialDepth,
      isRemoteEndpointsList: false,
      isRemoteEndpointItem: false,
    ),
  ];
  while (pending.isNotEmpty) {
    final (:value, :depth, :isRemoteEndpointsList, :isRemoteEndpointItem) =
        pending.removeLast();
    if (depth > _maxNesting) {
      risks.add('nesting_limit');
      continue;
    }
    if (value is Map<Object?, Object?>) {
      for (final entry in value.entries) {
        final key = entry.key;
        final isTopRemoteList =
            initialDepth == 0 && depth == 0 && key == 'remoteEndpoints';
        final isLanBaseUri =
            initialDepth == 0 && isRemoteEndpointItem && key == 'baseUri';
        final risk = _entryRisk(
          key,
          entry.value,
          depth + 1,
          allowLanBaseUri: isLanBaseUri,
        );
        if (risk != null) {
          risks.add(risk);
        }
        if (isLanBaseUri && entry.value is String) {
          // Validated exclusively via _isAllowedLanEndpointUri above.
          continue;
        }
        pending.add((
          value: entry.value,
          depth: depth + 1,
          isRemoteEndpointsList: isTopRemoteList,
          isRemoteEndpointItem: false,
        ));
      }
    } else if (value is List<Object?>) {
      for (final item in value) {
        pending.add((
          value: item,
          depth: depth + 1,
          isRemoteEndpointsList: false,
          isRemoteEndpointItem: isRemoteEndpointsList && item is Map<Object?, Object?>,
        ));
      }
    } else if (_stringRisk(value, depth: depth) case final risk?) {
      risks.add(risk);
    } else if (value != null &&
        value is! String &&
        value is! bool &&
        (value is! num || !value.isFinite)) {
      risks.add('invalid_json_value');
    }
  }
  return List<String>.unmodifiable(risks);
}

final class _JsonScanFrame {
  _JsonScanFrame.object() : isArray = false;
  _JsonScanFrame.array() : isArray = true;

  final bool isArray;
  String? pendingKey;
  bool expectingValue = false;
}

// jsonDecode keeps the last value of a repeated key. Walk the raw JSON
// structure so overwritten values are still scanned at their exact JSON path,
// preventing duplicate-key smuggling into the 3A remoteEndpoints[].baseUri slot.
List<String> _scanJsonText(
  String source,
  Object? decoded, {
  int initialDepth = 0,
}) {
  final risks = _scan(decoded, initialDepth: initialDepth);
  if (risks.isNotEmpty) return risks;

  final frames = <_JsonScanFrame>[];
  var i = 0;
  final len = source.length;
  while (i < len) {
    final c = source.codeUnitAt(i);
    if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
      i++;
      continue;
    }
    if (c == 0x7B) {
      // '{'
      frames.add(_JsonScanFrame.object());
      if (initialDepth + frames.length > _maxNesting) {
        return const ['nesting_limit'];
      }
      i++;
      continue;
    }
    if (c == 0x5B) {
      // '['
      frames.add(_JsonScanFrame.array());
      if (initialDepth + frames.length > _maxNesting) {
        return const ['nesting_limit'];
      }
      i++;
      continue;
    }
    if (c == 0x7D || c == 0x5D) {
      // '}' or ']'
      if (frames.isNotEmpty) frames.removeLast();
      if (frames.isNotEmpty && !frames.last.isArray) {
        frames.last.expectingValue = false;
      }
      i++;
      continue;
    }
    if (c == 0x3A) {
      // ':'
      if (frames.isNotEmpty && !frames.last.isArray) {
        frames.last.expectingValue = true;
      }
      i++;
      continue;
    }
    if (c == 0x2C) {
      // ','
      if (frames.isNotEmpty && !frames.last.isArray) {
        frames.last.pendingKey = null;
        frames.last.expectingValue = false;
      }
      i++;
      continue;
    }
    if (c == 0x22) {
      // '"'
      var j = i + 1;
      while (j < len) {
        final ch = source.codeUnitAt(j);
        if (ch == 0x5C) {
          j += 2;
          continue;
        }
        if (ch == 0x22) break;
        j++;
      }
      if (j >= len) break;
      final String str;
      try {
        str = jsonDecode(source.substring(i, j + 1)) as String;
      } on FormatException {
        i = j + 1;
        continue;
      }
      i = j + 1;

      final depth = initialDepth + frames.length;
      if (frames.isNotEmpty &&
          !frames.last.isArray &&
          !frames.last.expectingValue) {
        frames.last.pendingKey = str;
        final keyRisk = _stringRisk(str, depth: depth, isKey: true);
        if (keyRisk != null) return List<String>.unmodifiable([keyRisk]);
      } else {
        final isLanBaseUri =
            initialDepth == 0 &&
            frames.length == 3 &&
            !frames[0].isArray &&
            frames[0].pendingKey == 'remoteEndpoints' &&
            frames[1].isArray &&
            !frames[2].isArray &&
            frames[2].pendingKey == 'baseUri';
        final key =
            frames.isNotEmpty && !frames.last.isArray
                ? frames.last.pendingKey
                : null;
        if (key != null) {
          final entryRisk = _entryRisk(
            key,
            str,
            depth,
            allowLanBaseUri: isLanBaseUri,
          );
          if (entryRisk != null) {
            return List<String>.unmodifiable([entryRisk]);
          }
          if (isLanBaseUri) continue;
        }
        final valRisk = _stringRisk(str, depth: depth);
        if (valRisk != null) return List<String>.unmodifiable([valRisk]);
      }
      continue;
    }
    i++;
  }
  return const [];
}

String? _entryRisk(
  Object? key,
  Object? value,
  int depth, {
  bool allowLanBaseUri = false,
}) {
  if (key is! String) return 'forbidden_field';
  final keyRisk = _stringRisk(key, depth: depth, isKey: true);
  if (keyRisk != null) return keyRisk;
  if (_bindingKeys.contains(key)) {
    return _stringRisk(value, depth: depth, isPathKey: true);
  }
  if (value case final String url when key == 'serverUrl' && url.isNotEmpty) {
    if (!_portableUrl(url)) return 'non_portable_url';
  }
  if (allowLanBaseUri && key == 'baseUri' && value is String) {
    return _isAllowedLanEndpointUri(value) ? null : 'non_portable_url';
  }
  return null;
}

Map<String, Object?> _cleanMap(
  Map<Object?, Object?> raw, [
  int depth = 0,
  bool isRemoteEndpointItem = false,
]) => Map<String, Object?>.unmodifiable({
  for (final entry in raw.entries)
    if (entry.key case final String key
        when _entryRisk(
              key,
              entry.value,
              depth + 1,
              allowLanBaseUri: isRemoteEndpointItem && key == 'baseUri',
            ) ==
            null)
      if (_cleanValue(
            entry.value,
            depth + 1,
            isRemoteEndpointsList: depth == 0 && key == 'remoteEndpoints',
            isAllowedLanBaseUri: isRemoteEndpointItem && key == 'baseUri',
          )
          case final value when !identical(value, _omit))
        key: value,
});

const _omit = Object();

Object? _cleanValue(
  Object? value,
  int depth, {
  bool isRemoteEndpointsList = false,
  bool isRemoteEndpointItem = false,
  bool isAllowedLanBaseUri = false,
}) {
  if (depth > _maxNesting) return _omit;
  return switch (value) {
    Map<Object?, Object?>() => _cleanMap(
      value,
      depth,
      isRemoteEndpointItem,
    ),
    List<Object?>() => List<Object?>.unmodifiable([
      for (final item in value)
        if (_cleanValue(
              item,
              depth + 1,
              isRemoteEndpointItem:
                  isRemoteEndpointsList && item is Map<Object?, Object?>,
            )
            case final sanitized when !identical(sanitized, _omit))
          sanitized,
    ]),
    String() => isAllowedLanBaseUri
        ? (_isAllowedLanEndpointUri(value) ? value : _omit)
        : (_stringRisk(value, depth: depth) == null ? value : _omit),
    num() => value.isFinite ? value : _omit,
    bool() || null => value,
    _ => _omit,
  };
}
