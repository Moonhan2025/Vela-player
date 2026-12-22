/// User-visible Vela version.
///
/// Keep this in sync with `version:` in `apps/vela_desktop/pubspec.yaml`.
/// [kAppVersion] is the SemVer part without the `+build` metadata, because
/// that is what release tags and the update check compare.
/// `test/app_version_test.dart` guards the pair.
const String kAppVersion = '1.1.3';

/// Windows installer and portable archive names use the release SemVer.
const String kAppReleaseChannel = kAppVersion;
