import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_core/vela_core.dart';

import '../quality/windows_proxy_resolver.dart';
import '../quality/network_acceleration_policy.dart';
import '../quality/vela_http_client_factory.dart';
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
    r'^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
    r'(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?'
    r'(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
  );
  static final RegExp _numericIdentifier = RegExp(r'^\d+$');

  /// Returns `null` for tags such as `m2-portable-r4`, which must be ignored
  /// by the update check.
  static SemanticVersion? tryParse(String raw) {
    final match = _pattern.firstMatch(raw.trim());
    if (match == null) return null;
    final major = int.tryParse(match.group(1) ?? '');
    final minor = int.tryParse(match.group(2) ?? '');
    final patch = int.tryParse(match.group(3) ?? '');
    if (major == null || minor == null || patch == null) return null;
    final prerelease = match.group(4);
    if (prerelease != null &&
        prerelease
            .split('.')
            .any(
              (id) =>
                  id.length > 1 &&
                  id.startsWith('0') &&
                  _numericIdentifier.hasMatch(id),
            )) {
      return null;
    }
    return SemanticVersion(
      major: major,
      minor: minor,
      patch: patch,
      prerelease: prerelease,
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
      final aNumeric = _numericIdentifier.hasMatch(a);
      final bNumeric = _numericIdentifier.hasMatch(b);
      if (aNumeric && bNumeric && a.length != b.length) {
        return a.length.compareTo(b.length);
      }
      // Numeric identifiers always have lower precedence than alphanumeric.
      if (aNumeric != bNumeric) return aNumeric ? -1 : 1;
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

String _releaseSummary(Object? body) {
  if (body is! String) return '';
  final lines = body
      .split('\n')
      .map((s) => s.trim())
      .where(
        (s) =>
            s.isNotEmpty &&
            !s.startsWith('#') &&
            !s.startsWith('<') &&
            !s.contains('://') &&
            !s.startsWith('```'),
      )
      .map((s) => s.replaceFirst(RegExp(r'^[-*+]\s+'), '').replaceAll('**', ''))
      .take(2)
      .join(' · ');
  return String.fromCharCodes(lines.runes.take(120));
}

/// A published release that is newer than the running build.
class VelaReleaseInfo {
  const VelaReleaseInfo({
    required this.tagName,
    required this.version,
    required this.htmlUrl,
    this.installer,
    this.portable,
    this.checksums,
    this.isPrerelease = false,
    this.summary = '',
  });

  final String tagName;
  final SemanticVersion version;

  /// Validated `https://github.com/Moonhan2025/Vela-player/releases/...` page.
  final String htmlUrl;
  final VelaReleaseAsset? installer;
  final VelaReleaseAsset? portable;
  final VelaReleaseAsset? checksums;
  final bool isPrerelease;
  final String summary;

  VelaReleaseAsset? packageFor(UpdateInstallMode mode) =>
      mode == UpdateInstallMode.installer ? installer : portable;

  @override
  String toString() => 'VelaReleaseInfo($tagName, $htmlUrl)';
}

class VelaReleaseAsset {
  const VelaReleaseAsset(this.name, this.url, this.size, {this.sha256});

  final String name;
  final Uri url;
  final int size;
  final String? sha256;
}

/// Only GitHub release pages of this repository may be handed to the browser.
bool isTrustedReleaseUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return false;
  if (uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      uri.hasFragment) {
    return false;
  }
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

final class ReleaseLookupFailure implements Exception {
  const ReleaseLookupFailure(this.cause, {required this.mirrors});
  final Object cause;
  final bool mirrors;
}

/// GitHub release metadata lookup for the title bar and update settings.
class ReleaseUpdateChecker {
  ReleaseUpdateChecker({
    this._client,
    this.sources,
    WindowsProxyResolver? proxyResolver,
    this.baseUrl = kUpdateBaseUrl,
    this.timeout = kUpdateCheckTimeout,
    this.currentVersion = kAppVersion,
  }) : _proxyResolver = proxyResolver ?? WindowsProxyResolver();

  final WindowsProxyResolver _proxyResolver;
  final DownloadSourcePreferences Function()? sources;
  final http.Client? _client;
  final _aborts = <Completer<void>>{};
  int _generation = 0;
  void cancel() {
    _generation++;
    for (final abort in _aborts) {
      if (!abort.isCompleted) abort.complete();
    }
    for (final client in _activeClients) {
      client.close();
    }
    _activeClients.clear();
  }

  final _activeClients = <http.Client>{};
  bool _closed = false;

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
    try {
      return await _findNewest(current, null);
    } catch (_) {
      return null;
    }
  }

  /// The settings check reports lookup failures and uses the selected channel.
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) {
    final current = SemanticVersion.tryParse(currentVersion);
    if (current == null) throw const FormatException('当前版本号无效');
    return _findNewest(current, channel);
  }

  Future<VelaReleaseInfo?> _findNewest(
    SemanticVersion current,
    UpdateChannel? channel,
  ) async {
    final stopwatch = Stopwatch()..start();
    if (_closed) throw StateError('Release checker closed');
    final generation = _generation;
    final prefs = sources?.call() ?? DownloadSourcePreferences.defaults;
    final proxy = _client == null
        ? await _proxyResolver.resolveFromSettings().timeout(timeout)
        : ResolvedProxy.direct;
    if (_closed) throw StateError('Release checker closed');
    if (generation != _generation) throw http.RequestAbortedException();
    final api = channel == UpdateChannel.stable
        ? Uri.parse(
            '$baseUrl/repos/$kUpdateRepoOwner/$kUpdateRepoName/releases/latest',
          )
        : releasesUri;
    final routes = NetworkAccelerationPolicy.releaseCandidates(api, prefs);
    // Legacy background lookup tries the API first. Explicit channel checks
    // use the saved download order, including official-only mode.
    if (channel == null && routes.length > 1) {
      routes.insert(0, routes.removeLast());
    }
    if (routes.length == 1 && baseUrl == kUpdateBaseUrl) routes.add(api);
    for (final (index, route) in routes.indexed) {
      final remaining = timeout - stopwatch.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('Releases');
      final budget = remaining ~/ (routes.length - index);
      final abort = Completer<void>();
      final client =
          _client ??
          IOClient(VelaHttpClientFactory.open(proxy, timeout: budget));
      _aborts.add(abort);
      if (_client == null) _activeClients.add(client);
      try {
        return await _readPages(
          client,
          current,
          channel,
          route,
          abort,
          route == api,
        ).timeout(budget);
      } on ProxyUnavailable {
        rethrow;
      } on Exception catch (error) {
        if (_closed || abort.isCompleted) rethrow;
        if (route == api &&
            routes.every((r) => r == api) &&
            (error is FormatException ||
                (error is HttpException &&
                    error.message.startsWith('HTTP 4')))) {
          throw ReleaseLookupFailure(error, mirrors: false);
        }
        if (index == routes.length - 1) {
          throw ReleaseLookupFailure(
            error,
            mirrors: routes.any((r) => r != api),
          );
        }
      } finally {
        _aborts.remove(abort);
        if (!abort.isCompleted) abort.complete();
        if (_activeClients.remove(client)) client.close();
      }
    }
    throw const FormatException();
  }

  Future<VelaReleaseInfo?> _readPages(
    http.Client client,
    SemanticVersion current,
    UpdateChannel? channel,
    Uri route,
    Completer<void> abort,
    bool official,
  ) async {
    final accepts = channel == null
        ? current.isPrerelease
        : channel == UpdateChannel.prerelease;
    VelaReleaseInfo? newest;
    for (var page = 1; ; page++) {
      if (abort.isCompleted) throw http.RequestAbortedException();
      final uri = channel == UpdateChannel.prerelease
          ? route.replace(queryParameters: {'per_page': '10', 'page': '$page'})
          : route;
      final request =
          http.AbortableRequest('GET', uri, abortTrigger: abort.future)
            ..followRedirects = false
            ..headers['Accept'] = 'application/vnd.github+json';
      final response = await client.send(request);
      if (response.statusCode != 200) {
        await response.stream.listen(null).cancel();
        throw HttpException('HTTP ${response.statusCode}');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > 2 * 1024 * 1024) {
          throw const FormatException();
        }
        bytes.add(chunk);
      }
      final value = jsonDecode(utf8.decode(bytes.takeBytes()));
      final entries =
          channel == UpdateChannel.stable &&
              value is Map &&
              value['tag_name'] is String
          ? [value]
          : value;
      if (entries is! List ||
          (entries.isNotEmpty &&
              !entries.any((e) => e is Map && e['tag_name'] is String))) {
        throw const FormatException();
      }
      for (final entry in entries) {
        final candidate = _parseEntry(entry, current, accepts, official);
        if (candidate != null &&
            (newest == null ||
                candidate.version.compareTo(newest.version) > 0)) {
          newest = candidate;
        }
      }
      if (channel != UpdateChannel.prerelease ||
          !(response.headers['link'] ?? '').contains('rel="next"')) {
        return newest;
      }
    }
  }

  void close() {
    _closed = true;
    cancel();
  }

  VelaReleaseInfo? _parseEntry(
    Object? entry,
    SemanticVersion current,
    bool acceptsPrereleases,
    bool official,
  ) {
    if (entry is! Map<Object?, Object?>) return null;
    if (entry['draft'] == true) return null;

    final tag = entry['tag_name'];
    if (tag is! String) return null;
    final version = SemanticVersion.tryParse(tag);
    if (version == null) return null;

    final prerelease = entry['prerelease'] == true || version.isPrerelease;
    if (prerelease && !acceptsPrereleases) return null;
    if (version.compareTo(current) <= 0) return null;

    final htmlUrl = entry['html_url'];
    if (htmlUrl is! String || !isTrustedReleaseUrl(htmlUrl)) return null;

    final assets = entry['assets'];
    final parsed = assets is List
        ? assets
              .map((e) => _parseAsset(e, official))
              .nonNulls
              .where((asset) => asset.url.pathSegments[4] == tag.trim())
              .toList()
        : const <VelaReleaseAsset>[];
    return VelaReleaseInfo(
      tagName: tag.trim(),
      version: version,
      htmlUrl: official
          ? htmlUrl.trim()
          : 'https://github.com/$kUpdateRepoOwner/$kUpdateRepoName/releases/tag/${tag.trim()}',
      isPrerelease: prerelease,
      summary: official ? _releaseSummary(entry['body']) : '',
      installer: _selectAsset(parsed, '.exe', 'setup'),
      portable: _selectAsset(parsed, '.zip', 'portable'),
      checksums: parsed
          .where((asset) => asset.name.toLowerCase() == 'sha256sums.txt')
          .firstOrNull,
    );
  }

  VelaReleaseAsset? _parseAsset(Object? entry, bool official) {
    if (entry is! Map) return null;
    final name = entry['name'];
    final url = entry['browser_download_url'];
    final size = entry['size'];
    if (name is! String ||
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(name) ||
        url is! String ||
        size is! int ||
        size <= 0) {
      return null;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !isTrustedReleaseUrl(url) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.port != 443 ||
        uri.pathSegments.length != 6 ||
        !DownloadMirrorRouter.isReleaseAsset(uri) ||
        uri.pathSegments[3] != 'download' ||
        uri.pathSegments.last != name) {
      return null;
    }
    final digest = entry['digest'];
    return VelaReleaseAsset(
      name,
      uri,
      size,
      sha256:
          official &&
              digest is String &&
              RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(digest)
          ? digest.substring(7)
          : null,
    );
  }

  VelaReleaseAsset? _selectAsset(
    List<VelaReleaseAsset> assets,
    String extension,
    String preferred,
  ) {
    final candidates = assets
        .where((asset) => asset.name.toLowerCase().endsWith(extension))
        .toList();
    if (candidates.length == 1) return candidates.single;
    final matches = candidates
        .where((asset) => asset.name.toLowerCase().contains(preferred))
        .toList();
    return matches.length == 1 ? matches.single : null;
  }
}
