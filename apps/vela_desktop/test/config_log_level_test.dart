import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';

void main() {
  test('mpvLogLevel parsing accepts known names and falls back to warn', () {
    expect(parseMpvLogLevelValue('trace'), BackendLogLevel.trace);
    expect(parseMpvLogLevelValue('DEBUG'), BackendLogLevel.debug);
    expect(parseMpvLogLevelValue('v'), BackendLogLevel.debug);
    expect(parseMpvLogLevelValue('info'), BackendLogLevel.info);
    expect(parseMpvLogLevelValue('warning'), BackendLogLevel.warn);
    expect(parseMpvLogLevelValue('error'), BackendLogLevel.error);
    expect(parseMpvLogLevelValue('fatal'), BackendLogLevel.fatal);
    expect(parseMpvLogLevelValue(null), BackendLogLevel.warn);
    expect(parseMpvLogLevelValue('nonsense'), BackendLogLevel.warn);
  });
}