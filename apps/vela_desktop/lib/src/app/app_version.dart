/// User-visible Vela version.
///
/// Keep this in sync with `version:` in `apps/vela_desktop/pubspec.yaml`
/// (`0.6.0-dev.1+3`); [kAppVersion] is the SemVer part without the `+build`
/// metadata, because that is what release tags and the update check compare.
/// `test/app_version_test.dart` guards the pair.
const String kAppVersion = '0.6.0-dev.1';

/// Release channel label used by packaging output names (`m3-dev`).
const String kAppReleaseChannel = 'm3-dev';
