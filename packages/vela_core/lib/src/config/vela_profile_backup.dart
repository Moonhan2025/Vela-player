import 'dart:convert';

import 'package:meta/meta.dart';

import '../appearance/visual_tokens.dart';
import '../danmaku/danmaku_block_rules.dart';
import '../danmaku/danmaku_pipeline.dart';
import '../input/shortcut_config.dart';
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
  });

  static const String formatMagic = 'vela-profile';
  static const int currentSchemaVersion = 1;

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
    );
    return _requireValid(snapshot._portableJson()).profile!;
  }

  Map<String, Object?> toJson() {
    final json = _portableJson();
    _requireValid(json);
    return json;
  }

  String encodePrettyJson() => const JsonEncoder.withIndent('  ').convert(
    toJson(),
  );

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
      'audio': settings.copyWith(
        deviceName: 'auto',
        deviceDelaysSeconds: {
          'auto': ?settings.deviceDelaysSeconds['auto'],
        },
      ).toJson(),
    'danmakuPreferences': ?danmakuPreferences,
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
  if (raw is! Map<String, Object?> || raw['format'] != VelaProfileBackup.formatMagic) {
    return _invalid('invalid_format', 'Expected a vela-profile object.');
  }
  final version = raw['schemaVersion'];
  if (version is! int || version <= 0 ||
      version > VelaProfileBackup.currentSchemaVersion) {
    return _invalid('unsupported_schema', 'Unsupported vela-profile schemaVersion.');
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
  if (exportedAt is! String ||
      DateTime.tryParse(exportedAt)?.isUtc != true ||
      appVersion is! String || appVersion.trim().isEmpty ||
      !_matchesShape(raw, _profileShape)) {
    return _invalid('invalid_structure', 'Invalid vela-profile section or metadata.');
  }
  if (!_portableSections(raw)) {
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
          for (final slot in slots)
            CustomEnhancementSlot.fromImportJson(slot)!,
      ]),
      enhancementEnabled: raw['enhancementEnabled'] as bool?,
      enhancementPreset: raw['enhancementPreset'] as String?,
      audio: _read(raw, 'audio', AudioPreferences.fromJson),
      danmakuPreferences: raw['danmakuPreferences'] == null
          ? null
          : _cleanMap(raw['danmakuPreferences'] as Map<String, Object?>),
      danmakuBlockRules: _read(
        raw, 'danmakuBlockRules', DanmakuBlockListConfig.fromJson,
      ),
      danmakuBindings: _readRows(raw['danmakuBindings']),
      danmakuSeriesBindings: _readRows(raw['danmakuSeriesBindings']),
      recentWatch: _readRows(raw['recentWatch']),
    ),
  );
}

T? _read<T>(
  Map<String, Object?> raw,
  String key,
  T Function(Object?) parse,
) => raw[key] == null ? null : parse(raw[key]);

List<Map<String, Object?>> _readRows(Object? raw) =>
    List<Map<String, Object?>>.unmodifiable([
      if (raw case final List<Object?> rows)
        for (final row in rows) _cleanMap(row as Map<String, Object?>),
    ]);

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
  'extraRawKeys': (Object? raw) => raw is Map<String, Object?> &&
      raw.values.every((value) => value is String),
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
const _seriesBindingShape = <String, Object?>{
  'key': '',
  'storageKey': '',
  'seriesKey': '',
  'bangumiId': 0,
  'bangumiTitle': '',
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

final _profileShape = <String, Object?>{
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
    'rules': [const DanmakuBlockRule(id: '', pattern: '').toJson()],
  },),
  'danmakuBindings': [_episodeBindingShape],
  'danmakuSeriesBindings': [_seriesBindingShape],
  'recentWatch': [_recentWatchShape],
};

final _danmakuPreferencesShape = <String, Object?>{
  ...DanmakuFilterConfig.defaults.toJson(),
  'blockedKeywords': [''],
  'scrollSpeed': 0.0,
  'scaleWithScreen': false,
  'avoidSubtitles': false,
  'fontFamily': ('',),
  'strokeStyle': '',
};

bool _validDanmakuPreferences(Object? raw) =>
    raw is Map<String, Object?> &&
    raw.entries.every((entry) => !_danmakuPreferencesShape.containsKey(entry.key) ||
        _matchesShape(entry.value, _danmakuPreferencesShape[entry.key]));

bool _matchesShape(Object? value, Object? sample) => switch (sample) {
  (final inner,) => value == null || _matchesShape(value, inner),
  Map<String, Object?>() => value is Map<String, Object?> &&
      value.entries.every((entry) => sample.containsKey(entry.key) &&
          _matchesShape(entry.value, sample[entry.key])),
  List<Object?>() => value is List<Object?> &&
      (sample.isEmpty ? value.isEmpty :
          value.every((element) => _matchesShape(element, sample.first))),
  bool() => value is bool,
  int() => value is int,
  num() => value is num && value.isFinite,
  String() => value is String,
  final bool Function(Object?) validate => validate(value),
  _ => value == null,
};

bool _portableSections(Map<String, Object?> raw) {
  if (raw['shortcuts'] case {'bindings': final Map<String, Object?> bindings}) {
    for (final entry in bindings.values.cast<Map<String, Object?>>()) {
      for (final chord in entry.values.nonNulls) {
        if (ShortcutChord.fromJson(chord) == null) return false;
      }
    }
  }
  if (raw['audio'] case {'deviceName': final String device} when device != 'auto') {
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
    if (rules.any((rule) => DanmakuBlockRule.fromJson(rule) == null)) return false;
  }
  return true;
}

const _bindingKeys = {
  'key', 'storageKey', 'mediaCanonicalId', 'episodeKey', 'seriesKey',
};

List<Map<String, Object?>> _portableBindings(List<Map<String, Object?>> rows) => [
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
    for (final key in _recentWatchShape.keys)
      key: ?row[key],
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
  'byorroot', 'managedruntimeroot', 'proxyoverride', 'proxyurl', 'proxy',
  'proxypassword', 'proxyusername', 'proxyauthorization', 'windowbounds',
  'runtimesource', 'locator', 'thumbnailpath', 'localthumbnailpath', 'token',
  'accesstoken', 'refreshtoken', 'apitoken', 'apikey', 'secret', 'clientsecret',
  'password', 'authorization', 'cookie', 'cookies', 'credential', 'credentials',
};
final _fieldSeparators = RegExp('[^a-z0-9]');
final _secretFieldSuffix = RegExp(r'(?:token|secret|password|apikey|credentials?)$');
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
final _url = RegExp(r'\b[a-z][a-z0-9+.-]*://[^\s<>"\x27]+', caseSensitive: false);
final _privateV4 = RegExp(
  r'(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])',
);
final _numericHost = RegExp(r'^(?:0x[0-9a-f]+|\d+)(?:\.(?:0x[0-9a-f]+|\d+))*$');
final _decimalV4 = RegExp(r'^(?:(?:0|[1-9]\d{0,2})\.){3}(?:0|[1-9]\d{0,2})$');
final _percentByte = RegExp(r'%([0-7][0-9a-f])', caseSensitive: false);
final _pathKeyChars = RegExp(r'[/\\\u2044\u2215\u29f5\uff0f\uff3c]|^[a-z]:',
    caseSensitive: false);

bool _isPathKey(Object? value) => value is String &&
    _stringRisk(value, isPathKey: true) != null;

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
    final decoded = value.replaceAllMapped(_percentByte, (match) =>
      String.fromCharCode(int.parse(match[1]!, radix: 16)));
    final risk = _stringRisk(
      decoded, depth: depth + 1, isKey: isKey, isPathKey: isPathKey,
    );
    if (risk != null) return risk;
  }
  final trimmed = value.trimLeft();
  if (trimmed.startsWith('{') || trimmed.startsWith('[') ||
      trimmed.startsWith('"')) {
    try {
      final nested = _scanJsonText(
        value, jsonDecode(value), initialDepth: depth + 1,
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
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty || uri.userInfo.isNotEmpty) {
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

bool _isPrivateV4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  final bytes = parts.map(int.tryParse).toList();
  if (bytes.any((byte) => byte == null || byte < 0 || byte > 255)) return false;
  final first = bytes[0]!;
  final second = bytes[1]!;
  return first == 0 || first == 10 || first == 127 || first >= 224 ||
      first == 169 && second == 254 ||
      first == 172 && second >= 16 && second <= 31 ||
      first == 192 && second == 168 ||
      first == 100 && second >= 64 && second <= 127;
}

List<String> _scan(Object? node, {int initialDepth = 0}) {
  final risks = <String>{};
  final pending = [(value: node, depth: initialDepth)];
  while (pending.isNotEmpty) {
    final (:value, :depth) = pending.removeLast();
    if (depth > _maxNesting) {
      risks.add('nesting_limit');
      continue;
    }
    if (value is Map<Object?, Object?>) {
      for (final entry in value.entries) {
        final key = entry.key;
        final risk = _entryRisk(key, entry.value, depth + 1);
        if (risk != null) {
          risks.add(risk);
        }
        pending.add((value: entry.value, depth: depth + 1));
      }
    } else if (value is List<Object?>) {
      pending.addAll(value.map((item) => (value: item, depth: depth + 1)));
    } else if (_stringRisk(value, depth: depth) case final risk?) {
      risks.add(risk);
    } else if (value != null && value is! String && value is! bool &&
        (value is! num || !value.isFinite)) {
      risks.add('invalid_json_value');
    }
  }
  return List<String>.unmodifiable(risks);
}

// jsonDecode keeps the last value of a repeated key. Examine literals in
// the validated source too, so overwritten content still reaches the scan.
const _jsonStringLiteral = r'"(?:[^"\\]|\\.)*"';
final _jsonMemberOrString = RegExp(
  '($_jsonStringLiteral)' r'(?:\s*(:)\s*' '($_jsonStringLiteral)?)?',
  dotAll: true,
);

List<String> _scanJsonText(
  String source,
  Object? decoded, {
  int initialDepth = 0,
}) {
  final risks = _scan(decoded, initialDepth: initialDepth);
  if (risks.isNotEmpty) return risks;
  for (final match in _jsonMemberOrString.allMatches(source)) {
    final first = jsonDecode(match[1]!) as String;
    final second = match[3] == null ? null : jsonDecode(match[3]!) as String;
    final risk = match[2] == null
        ? _stringRisk(first, depth: initialDepth)
        : _entryRisk(first, second, initialDepth) ??
            _stringRisk(second, depth: initialDepth);
    if (risk != null) return List<String>.unmodifiable([risk]);
  }
  return const [];
}

String? _entryRisk(Object? key, Object? value, int depth) {
  if (key is! String) return 'forbidden_field';
  final keyRisk = _stringRisk(key, depth: depth, isKey: true);
  if (keyRisk != null) return keyRisk;
  if (_bindingKeys.contains(key)) {
    return _stringRisk(value, depth: depth, isPathKey: true);
  }
  if (value case final String url when key == 'serverUrl' && url.isNotEmpty) {
    if (!_portableUrl(url)) return 'non_portable_url';
  }
  return null;
}

Map<String, Object?> _cleanMap(Map<Object?, Object?> raw, [int depth = 0]) =>
    Map<String, Object?>.unmodifiable({
      for (final entry in raw.entries)
        if (entry.key case final String key
            when _entryRisk(key, entry.value, depth + 1) == null)
          if (_cleanValue(entry.value, depth + 1) case final value
              when !identical(value, _omit))
            key: value,
    });

const _omit = Object();

Object? _cleanValue(Object? value, int depth) {
  if (depth > _maxNesting) return _omit;
  return switch (value) {
    Map<Object?, Object?>() => _cleanMap(value, depth),
    List<Object?>() => List<Object?>.unmodifiable([
        for (final item in value)
          if (_cleanValue(item, depth + 1) case final sanitized
              when !identical(sanitized, _omit))
            sanitized,
      ]),
    String() => _stringRisk(value, depth: depth) == null ? value : _omit,
    num() => value.isFinite ? value : _omit,
    bool() || null => value,
    _ => _omit,
  };
}
