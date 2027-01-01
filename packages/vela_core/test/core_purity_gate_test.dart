import 'dart:io';

// Both parsers are already resolved through package:test. Keep them test-only.
// ignore: depend_on_referenced_packages
import 'package:analyzer/dart/analysis/utilities.dart';
// ignore: depend_on_referenced_packages
import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';
// ignore: depend_on_referenced_packages
import 'package:yaml/yaml.dart';

Set<String> _unexpectedDependencies(String source) {
  final spec = loadYaml(source) as YamlMap;
  final runtime = spec['dependencies'] as YamlMap?;
  return {...?runtime?.keys.cast<String>()}..remove('meta');
}

bool _allowed(String value, Uri file) {
  const sdk = {
    'dart:async', 'dart:collection', 'dart:convert',
    'dart:core', 'dart:math', 'dart:typed_data',
  };
  if (sdk.contains(value)) return true;
  final uri = Uri.parse(value);
  if (uri.hasAuthority || uri.hasQuery || uri.hasFragment ||
      uri.hasAbsolutePath || value.contains(String.fromCharCode(92))) {
    return false;
  }
  if (uri.scheme == 'package') {
    return (value.startsWith('package:meta/') ||
            value.startsWith('package:vela_core/')) &&
        !Uri.decodeComponent(value).split('/').contains('..');
  }
  final root = Directory('lib').absolute.uri;
  return !uri.hasScheme && file.resolveUri(uri).toString().startsWith('$root');
}

List<String> _violations(String source, Uri file) {
  final unit = parseString(content: source).unit;
  final errors = <String>[];
  for (final directive in unit.directives.whereType<NamespaceDirective>()) {
    for (final literal in [
      directive.uri,
      for (final branch in directive.configurations) branch.uri,
    ]) {
      final value = literal.stringValue;
      if (value == null || !_allowed(value, file)) {
        errors.add(value ?? literal.toSource());
      }
    }
  }
  return errors;
}

void main() {
  final sample = File('lib/src/sample.dart').absolute.uri;

  test('R3 runtime dependencies are limited to meta', () {
    expect(_unexpectedDependencies(File('pubspec.yaml').readAsStringSync()), isEmpty);
  });

  test('R3 lib imports and exports stay inside the allowlist', () {
    final files = Directory('lib').listSync(recursive: true)
        .whereType<File>().where((f) => f.path.endsWith('.dart'));
    expect(files, isNotEmpty);
    for (final file in files) {
      expect(_violations(file.readAsStringSync(), file.absolute.uri), isEmpty,
          reason: file.path);
    }
  });

  test('rejects SDK, hosted and path runtime dependencies only', () {
    expect(_unexpectedDependencies('''
dependencies:
  meta: any
  flutter: {sdk: flutter}
  http: any
  "extra": {path: ../extra}
dev_dependencies: {test: any}
'''), {'flutter', 'http', 'extra'});
  });

  test('rejects forbidden libraries including unknown packages', () {
    for (final uri in [
      'dart:io', 'dart:ffi', 'dart:html', 'dart:isolate',
      'package:flutter/widgets.dart', 'package:http/http.dart',
      'package:media_kit/media_kit.dart', 'package:sqlite3/sqlite3.dart',
      'package:meta_extra/x.dart', 'package:unknown/x.dart',
      '../../test/helper.dart', 'file:///outside.dart',
    ]) {
      expect(_violations("import '$uri';", sample), [uri]);
      expect(_violations("export '$uri';", sample), [uri]);
    }
  });

  test('checks conditional branches of both imports and exports', () {
    expect(_violations('''
import 'stub.dart' if (dart.library.io) 'dart:io';
export /* selector */ '../safe.dart'
    if (dart.library.html) r"dart:html";
''', sample), ['dart:io', 'dart:html']);
  });

  test('ignores directive lookalikes in comments and strings', () {
    expect(_violations('''
import 'package:meta/meta.dart';
export 'package:vela_core/vela_core.dart';
// import 'dart:io';
const example = "export 'dart:ffi';";
''', sample), isEmpty);
  });
}
