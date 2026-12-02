// Internal readers for tolerant domain-model JSON decoding.
T? jsonEnum<T extends Enum>(Object? value, List<T> values) {
  if (value is! String) return null;
  for (final candidate in values) {
    if (candidate.name == value) return candidate;
  }
  return null;
}

bool? jsonBool(Object? value) => value is bool ? value : null;

String? jsonString(Object? value) => value is String ? value : null;

int? jsonInt(Object? value, {int? minimum, int? maximum}) {
  final int integer;
  if (value is int) {
    integer = value;
  } else if (value is double && value.isFinite &&
      value == value.truncateToDouble()) {
    integer = value.toInt();
  } else {
    return null;
  }
  if (minimum != null && integer < minimum) return minimum;
  if (maximum != null && integer > maximum) return maximum;
  return integer;
}

double? jsonDouble(Object? value, double minimum, double maximum) {
  if (value is! num || !value.isFinite) return null;
  return value.toDouble().clamp(minimum, maximum);
}

List<String> jsonStrings(Object? value) => value is List<Object?>
    ? List<String>.unmodifiable(value.whereType<String>())
    : const <String>[];

// Distinguishes an omitted copyWith argument from an explicit null.
const keepNullable = Object();

T? copyNullable<T>(Object? value, T? current) =>
    identical(value, keepNullable) ? current : value as T?;
