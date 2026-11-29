import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';

GpuAdapterInfo _adapter({
  int vendorId = 0x8086,
  int deviceId = 0x1912,
  String description = 'Intel(R) HD Graphics 530',
  String driverVersion = '26.20.100.8142',
  bool active = true,
}) {
  return GpuAdapterInfo(
    description: description,
    vendorId: vendorId,
    deviceId: deviceId,
    driverVersion: driverVersion,
    driverDate: '4-11-2020',
    active: active,
  );
}

void main() {
  group('resolveHwdecForAdapters', () {
    test('forces software decode on an Intel-only legacy driver', () {
      final decision = resolveHwdecForAdapters('auto', <GpuAdapterInfo>[
        _adapter(),
      ]);
      expect(decision.hwdec, 'no');
      expect(decision.changed, isTrue);
      expect(decision.fallbackReason, contains('26.20.100.8142'));
    });

    test('keeps hardware decode with a modern Intel driver', () {
      final decision = resolveHwdecForAdapters('auto', <GpuAdapterInfo>[
        _adapter(driverVersion: '31.0.101.4502'),
      ]);
      expect(decision.hwdec, 'auto');
      expect(decision.changed, isFalse);
    });

    test('does not override a hybrid laptop with a discrete GPU', () {
      final decision = resolveHwdecForAdapters('auto', <GpuAdapterInfo>[
        _adapter(),
        _adapter(
          vendorId: 0x10DE,
          deviceId: 0x2489,
          description: 'NVIDIA GeForce RTX 3060 Laptop GPU',
          driverVersion: '32.0.15.6094',
        ),
      ]);
      expect(decision.hwdec, 'auto');
      expect(decision.changed, isFalse);
    });

    test('never changes an explicit software request', () {
      final decision = resolveHwdecForAdapters('no', <GpuAdapterInfo>[
        _adapter(),
      ]);
      expect(decision.hwdec, 'no');
      expect(decision.changed, isFalse);
    });

    test('leaves non-Intel systems untouched', () {
      final decision = resolveHwdecForAdapters('auto', <GpuAdapterInfo>[
        _adapter(
          vendorId: 0x10DE,
          description: 'NVIDIA GeForce RTX 4070 SUPER',
          driverVersion: '32.0.15.6094',
        ),
      ]);
      expect(decision.hwdec, 'auto');
      expect(decision.changed, isFalse);
    });

    test('parses the driver major from registry strings', () {
      expect(_adapter().driverMajor, 26);
      expect(_adapter(driverVersion: '31.0.101.4502').driverMajor, 31);
      expect(_adapter(driverVersion: '').driverMajor, 0);
    });
  });
}
