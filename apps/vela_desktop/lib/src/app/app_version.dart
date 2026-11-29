/// User-visible Vela version.
///
/// Keep this in sync with `version:` in `apps/vela_desktop/pubspec.yaml`
/// (`0.6.0-rc.1+4`); [kAppVersion] is the SemVer part without the `+build`
/// metadata, because that is what release tags and the update check compare.
/// `test/app_version_test.dart` guards the pair.
const String kAppVersion = '0.6.0-rc.1';

/// Release channel label used by packaging output names (`m3-rc1`).
const String kAppReleaseChannel = 'm3-rc1';
