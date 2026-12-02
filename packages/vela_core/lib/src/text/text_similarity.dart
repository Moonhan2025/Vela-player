import 'dart:math' as math;

String toHalfWidth(String input) {
  final buffer = StringBuffer();
  for (final code in input.codeUnits) {
    if (code == 0x3000) {
      buffer.writeCharCode(0x20);
    } else if (code >= 0xFF01 && code <= 0xFF5E) {
      buffer.writeCharCode(code - 0xFEE0);
    } else {
      buffer.writeCharCode(code);
    }
  }
  return buffer.toString();
}

Map<String, int> textBigrams(String text) {
  final counts = <String, int>{};
  for (var i = 0; i < text.length - 1; i++) {
    final bigram = text.substring(i, i + 2);
    counts.update(bigram, (count) => count + 1, ifAbsent: () => 1);
  }
  return counts;
}

double bigramDice(
  Map<String, int> a,
  int totalA,
  Map<String, int> b,
  int totalB,
) {
  final denominator = totalA + totalB;
  if (denominator <= 0) return 0.0;
  final smaller = a.length <= b.length ? a : b;
  final larger = a.length <= b.length ? b : a;
  var intersection = 0;
  for (final entry in smaller.entries) {
    final other = larger[entry.key];
    if (other != null) intersection += math.min(entry.value, other);
  }
  return (2.0 * intersection) / denominator;
}
