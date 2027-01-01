import 'dart:convert';

import 'package:meta/meta.dart';

@immutable
final class VersionedJsonEnvelope {
  /// Pass an immutable payload when constructing an envelope directly.
  const VersionedJsonEnvelope({
    required this.schemaVersion,
    required this.payload,
  });

  final int schemaVersion;
  final Map<String, Object?> payload;

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'payload': payload,
  };
}

enum EnvelopeDecodeStatus { ok, legacyUnwrapped, futureVersion, corrupt }

@immutable
final class EnvelopeDecodeResult {
  const EnvelopeDecodeResult({
    required this.status,
    required this.schemaVersion,
    required this.payload,
    this.reason,
  });

  final EnvelopeDecodeStatus status;
  final int schemaVersion;
  final Map<String, Object?>? payload;
  final String? reason;

  bool get isUsable => payload != null && status != EnvelopeDecodeStatus.corrupt;
}

EnvelopeDecodeResult decodeVersionedJsonEnvelope(
  String rawJson, {
  required int currentSchemaVersion,
}) {
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException {
    return const EnvelopeDecodeResult(
      status: EnvelopeDecodeStatus.corrupt,
      schemaVersion: 0,
      payload: null,
      reason: 'Invalid JSON',
    );
  }

  if (decoded is! Map<String, Object?>) {
    return const EnvelopeDecodeResult(
      status: EnvelopeDecodeStatus.corrupt,
      schemaVersion: 0,
      payload: null,
      reason: 'Expected a JSON object',
    );
  }
  if (!decoded.containsKey('schemaVersion')) {
    return EnvelopeDecodeResult(
      status: EnvelopeDecodeStatus.legacyUnwrapped,
      schemaVersion: 0,
      payload: Map<String, Object?>.unmodifiable(decoded),
    );
  }

  final version = decoded['schemaVersion'];
  final payload = decoded['payload'];
  if (version is! int || version <= 0 || payload is! Map<String, Object?>) {
    return EnvelopeDecodeResult(
      status: EnvelopeDecodeStatus.corrupt,
      schemaVersion: version is int ? version : 0,
      payload: null,
      reason: 'Expected a positive integer schemaVersion and an object payload',
    );
  }
  return EnvelopeDecodeResult(
    status: version > currentSchemaVersion
        ? EnvelopeDecodeStatus.futureVersion
        : EnvelopeDecodeStatus.ok,
    schemaVersion: version,
    payload: Map<String, Object?>.unmodifiable(payload),
  );
}

String encodeVersionedJsonEnvelope({
  required int schemaVersion,
  required Map<String, Object?> payload,
}) {
  return jsonEncode(
    VersionedJsonEnvelope(schemaVersion: schemaVersion, payload: payload)
        .toJson(),
  );
}
