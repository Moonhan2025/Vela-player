import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('size move defaults to false and survives unrelated copies', () {
    const idle = WindowStateSnapshot();
    expect(idle.isInSizeMove, isFalse);
    final moving = idle.copyWith(isInSizeMove: true);
    expect(moving.isInSizeMove, isTrue);
    expect(moving.copyWith(isPip: true).isInSizeMove, isTrue);
    expect(moving.copyWith(isInSizeMove: false), idle);
  });

  test('size move participates in equality and hashing', () {
    const idle = WindowStateSnapshot();
    const moving = WindowStateSnapshot(isInSizeMove: true);
    expect(moving, isNot(idle));
    expect(moving.hashCode, isNot(idle.hashCode));
    expect(moving.copyWith(), moving);
    expect(moving.copyWith().hashCode, moving.hashCode);
  });
}
