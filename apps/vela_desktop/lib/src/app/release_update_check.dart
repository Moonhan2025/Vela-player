import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'app_version.dart';

/// Default GitHub API root for the lightweight release check.
const String kUpdateBaseUrl = 'https://api.github.com';
const String kUpdateRepoOwner = 'Moonhan2025';
const String kUpdateRepoName = 'Vela-player';

/// The check must never delay startup: hard-stop after this budget.
const Duration kUpdateCheckTimeout = Duration(seconds: 5);

/// Minimal SemVer (https://semver.org) value object: `v?X.Y.Z(-pre)` with an
/// optional `+build` suffix that is ignored for ordering.
class SemanticVersion implements Comparable<SemanticVersion> {
  const SemanticVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease,
  });

  final int major;
  final int minor;
  final int patch;
  final String? prerelease;

  static final RegExp _pattern = RegExp(
    r'^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z][0-9A-Za-z.-]*))?(?:\+[0-9A-Za-z.-]+)?$',
  );

  /// Returns `null` for tags such as `m2-portable-r4`, which must be ignored
  /// by the update check.
  static SemanticVersion? tryParse(String raw) {
    final match = _pattern.firstMatch(raw.trim());
    if (match == null) return null;
    final major = int.tryParse(match.group(1) ?? '');
    final minor = int.tryParse(match.group(2) ?? '');
    final patch = int.tryParse(match.group(3) ?? '');
    if (major == null || minor == null || patch == null) return null;
    return SemanticVersion(
      major: major,
      minor: minor,
      patch: patch,
      prerelease: match.group(4),
    );
  }

  bool get isPrerelease => prerelease != null && prerelease!.isNotEmpty;

  @override
  int compareTo(SemanticVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    return _comparePrerelease(prerelease, other.prerelease);
  }

  static int _comparePrerelease(String? left, String? right) {
    if (left == right) return 0;
    // A release without a prerelease suffix outranks any prerelease.
    if (left == null) return 1;
    if (right == null) return -1;
    final leftIds = left.split('.');
    final rightIds = right.split('.');
    final length = leftIds.length < rightIds.length
        ? leftIds.length
        : rightIds.length;
    for (var i = 0; i < length; i++) {
      final a = leftIds[i];
      final b = rightIds[i];
      final aNumber = int.tryParse(a);
      final bNumber = int.tryParse(b);
      if (aNumber != null && bNumber != null) {
        if (aNumber != bNumber) return aNumber.compareTo(bNumber);
        continue;
      }
      // Numeric identifiers always have lower precedence than alphanumeric.
      if (aNumber != null) return -1;
      if (bNumber != null) return 1;
      final result = a.compareTo(b);
      if (result != 0) return result;
    }
    return leftIds.length.compareTo(rightIds.length);
  }

  @override
  String toString() =>
      '$major.$minor.$patch${isPrerelease ? '-$prerelease' : ''}';

  @override
  bool operator ==(Object other) =>
      other is SemanticVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch, prerelease);
}

/// A published release that is newer than the running build.
class VelaReleaseInfo {
  const VelaReleaseInfo({
    required this.tagName,
    required this.version,
    required this.htmlUrl,
  });

  final String tagName;
  final SemanticVersion version;

  /// Validated `https://github.com/Moonhan2025/Vela-player/releases/...` page.
  final String htmlUrl;

  @override
  String toString() => 'VelaReleaseInfo($tagName, $htmlUrl)';
}

/// Only GitHub release pages of this repository may be handed to the browser.
bool isTrustedReleaseUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return false;
  if (uri.scheme != 'https') return false;
  if (uri.host.toLowerCase() != 'github.com') return false;
  final path = uri.path.toLowerCase();
  return path == '/moonhan2025/vela-player/releases' ||
      path.startsWith('/moonhan2025/vela-player/releases/');
}

/// Additional guard for `cmd /c start <url>`: a release URL must not carry
/// characters that a command interpreter would treat as syntax.
bool isLaunchableReleaseUrl(String raw) {
  if (!isTrustedReleaseUrl(raw)) return false;
  return RegExp(r"^[A-Za-z0-9:/._~?#%=\-\[\]@!$'()*+,;]+$")
      .hasMatch(raw.trim());
}

/// Read-only release lookup.
///
/// Design constraints (ADR: no silent updates):
/// - one unauthenticated GitHub API request, 10 newest releases;
/// - only `v?X.Y.Z(-pre)` tags are considered, so `m2-portable-*` tags are
///   ignored by construction;
/// - [draft] releases and (for a stable build) prereleases are skipped;
/// - network errors, 403s and malformed JSON resolve to `null` silently;
/// - nothing is ever downloaded or installed: the caller only opens the
///   release page in the system browser after the user asks for it.
class ReleaseUpdateChecker {
  ReleaseUpdateChecker({
    http.Client? client,
    this.baseUrl = kUpdateBaseUrl,
    this.timeout = kUpdateCheckTimeout,
    this.currentVersion = kAppVersion,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  final http.Client _client;
  final bool _ownsClient;

  /// API root, overridable for tests.
  final String baseUrl;

  /// Hard upper bound for the single request.
  final Duration timeout;

  /// Version the running build reports (defaults to [kAppVersion]).
  final String currentVersion;

  /// The exact endpoint queried; exposed so tests can assert the contract.
  Uri get releasesUri => Uri.parse(
    '$baseUrl/repos/$kUpdateRepoOwner/$kUpdateRepoName/releases?per_page=10',
  );

  /// The newest SemVer release newer than [currentVersion], or `null`.
  Future<VelaReleaseInfo?> checkForUpdate() async {
    final current = SemanticVersion.tryParse(currentVersion);
    if (current == null) return null;

    final http.Response response;
    try {
      response = await _client
          .get(
            releasesUri,
            headers: const <String, String>{
              'Accept': 'application/vnd.github+json',
            },
          )
          .timeout(timeout);
    } catch (_) {
      // Offline, DNS failure, TLS error, timeout: stay silent.
      return null;
    }
    if (response.statusCode != 200) return null;

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      return null;
    }
    if (decoded is! List<Object?>) return null;

    VelaReleaseInfo? newest;
    for (final entry in decoded) {
      final candidate = _parseEntry(entry, current);
      if (candidate == null) continue;
      if (newest == null || candidate.version.compareTo(newest.version) > 0) {
        newest = candidate;
      }
    }
    return newest;
  }

  /// Releases the client owned by this checker (no-op for injected clients).
  void close() {
    if (_ownsClient) _client.close();
  }

  VelaReleaseInfo? _parseEntry(Object? entry, SemanticVersion current) {
    if (entry is! Map<Object?, Object?>) return null;
    if (entry['draft'] == true) return null;

    final tag = entry['tag_name'];
    if (tag is! String) return null;
    final version = SemanticVersion.tryParse(tag);
    if (version == null) return null;

    // Stable builds only look at stable releases.
    if (!current.isPrerelease && version.isPrerelease) return null;
    if (version.compareTo(current) <= 0) return null;

    final htmlUrl = entry['html_url'];
    if (htmlUrl is! String || !isTrustedReleaseUrl(htmlUrl)) return null;

    return VelaReleaseInfo(
      tagName: tag.trim(),
      version: version,
      htmlUrl: htmlUrl.trim(),
    );
  }
}
