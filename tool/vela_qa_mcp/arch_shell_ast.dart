import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

Future<void> main() async {
  stdout.encoding = utf8;
  stdout.writeln(jsonEncode({'ready': true}));
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final request = jsonDecode(line);
    final id = request['id'];
    try {
      final source = request['source'] as String;
      final parsed = parseString(content: source, throwIfDiagnostics: false);
      final mapper = Signatures(List<int>.from(request['offsets']));
      mapper.scan(parsed.unit);
      stdout.writeln(jsonEncode({
        'id': id,
        'result': {
          'diagnostics': parsed.errors.isNotEmpty || mapper.ambiguous,
          'declarations': mapper.declarations,
          'runs': mapper.runs,
        },
      }));
    } catch (error, stack) {
      stderr.writeln('$error\n$stack');
      stdout.writeln(jsonEncode({'id': id, 'error': true}));
    }
  }
}

Expression unwrap(Expression e) {
  while (e is ParenthesizedExpression) {
    e = e.expression;
  }
  return e;
}

// Keep token boundaries (including string lexemes). Only fixed, audited
// alternatives can yield an integer marker, never candidate source text.
typedef Words = List<Object>;

Words words(AstNode node, {int? start, int? end}) {
  final result = <Object>[];
  final stop = end ?? node.end;
  var token = node is AnnotatedNode
      ? node.metadata.firstOrNull?.beginToken ?? node.firstTokenAfterCommentAndMetadata
      : node.beginToken;
  while (!token.isEof && token.offset < stop) {
    if (token.offset >= (start ?? 0)) result.add(token.lexeme);
    token = token.next!;
  }
  return result;
}

bool matches(Words input, int at, List<String> pattern) {
  if (at < 0 || at + pattern.length > input.length) return false;
  for (var i = 0; i < pattern.length; i++) {
    if (input[at + i] != pattern[i]) return false;
  }
  return true;
}

bool exact(Words input, String pattern) {
  final parts = pattern.split(' ');
  return input.length == parts.length && matches(input, 0, parts);
}

// Each pair has a fixed role in a single member. Include the shared anchor
// on both sides so that duplicating an optional fragment cannot erase it.
void fold(Words input, int marker, String original, String revised) {
  for (final alternative in [original, revised]) {
    final parts = alternative.split(' ');
    for (var i = 0; i < input.length; i++) {
      if (matches(input, i, parts)) {
        input.replaceRange(i, i + parts.length, [marker]);
        return;
      }
    }
  }
}

void callbacks(Words input, {required bool discovery}) {
  const session = 'widget . controller . streamPlaybackSession .';
  const cancel = 'widget . controller . cancelPendingStreamPlay';
  final receiver = discovery ? 'ctrl' : 'widget . controller';
  fold(input, 1,
    'onOpenWebViewChallenge : ( ) => unawaited ( $session openStreamWebViewChallenge ( ) , ) , '
    'onCancelWebViewChallenge : ( ) => $cancel ( ) , '
    'playPhaseListenable : $session streamPlayPhase , onCancelPlayPhase : ( ) => $cancel ( ) ,',
    'onOpenWebViewChallenge : $receiver . streamPlaybackSession . openStreamWebViewChallenge , '
    'onCancelWebViewChallenge : $receiver . cancelPendingStreamPlay , '
    'playPhaseListenable : $receiver . streamPlaybackSession . streamPlayPhase , '
    'onCancelPlayPhase : $receiver . cancelPendingStreamPlay ,');
}

Expression? argument(Expression? call, String name) {
  final list = switch (call) {
    MethodInvocation() => call.argumentList,
    InstanceCreationExpression() => call.argumentList,
    _ => null,
  };
  if (list == null) return null;
  return list.arguments.whereType<NamedArgument>()
      .where((a) => a.name.lexeme == name).singleOrNull?.argumentExpression;
}

Expression? returned(FunctionBody? body) {
  if (body is! BlockFunctionBody) return null;
  final last = body.block.statements.lastOrNull;
  return last is ReturnStatement ? last.expression : null;
}

FunctionBody? builder(Expression? call) {
  final fn = argument(call, 'builder');
  return fn is FunctionExpression ? fn.body : null;
}

// The call must be unprefixed and unnamed. Parser-only ASTs represent
// implicit construction as a method invocation. Preserve every argument.
Words? workspace(Expression? e) {
  if (e == null) return null;
  final call = unwrap(e);
  if (call is MethodInvocation && call.target == null &&
      call.methodName.name == 'StreamWorkspace' && call.typeArguments == null) {
    return words(call.argumentList);
  }
  if (call is InstanceCreationExpression && call.keyword?.lexeme == 'new' &&
      exact(words(call.constructorName), 'StreamWorkspace')) {
    return words(call.argumentList);
  }
  return null;
}

// A discarded field must itself be inert. Compare the finite numeric
// examples literally, without inferring the value of arbitrary operators.
bool inert(Expression e) {
  final tokens = words(e);
  return const [
    'const SizedBox ( )',
    '( const SizedBox ( ) , const SizedBox ( ) )',
    '( ) => 1 < double . infinity',
    '( ) => ( 1 < double . infinity )',
    '( ) => 1 < 2',
    '1 < double . infinity',
    '( ) => double . negativeInfinity < double . infinity',
  ].any((p) => exact(tokens, p));
}

// Follow only explicit record selectors. Each step removes one AST layer,
// and every discarded subtree is inspected once. Never chase identifiers.
Expression? selected(Expression value) {
  final selectors = <String>[];
  var projected = false;
  var current = unwrap(value);
  while (true) {
    if (current is PropertyAccess && current.operator.lexeme == '.' &&
        current.target != null) {
      selectors.add(current.propertyName.name);
      current = unwrap(current.target!);
    } else if (current is RecordLiteral && selectors.isNotEmpty &&
        current.constKeyword == null) {
      final key = selectors.removeLast();
      Expression? field;
      var index = 0;
      for (final f in current.fields) {
        final name = f is RecordLiteralNamedField ? f.name.lexeme : '\$${++index}';
        if (name == key) {
          if (field != null) return null;
          field = f.fieldExpression;
        } else if (!inert(f.fieldExpression)) {
          return null;
        }
      }
      if (field == null) return null;
      projected = true;
      current = unwrap(field);
    } else if (current is ConditionalExpression && projected && selectors.isEmpty &&
        exact(words(current.elseExpression), 'const SizedBox ( )') &&
        (exact(words(current.condition), 'double . infinity > 0') ||
         exact(words(current.condition), 'double . infinity > .5'))) {
      return unwrap(current.thenExpression);
    } else {
      return selectors.isEmpty ? current : null;
    }
  }
}

Words online(MethodDeclaration method) {
  final body = method.body;
  if (body is! ExpressionFunctionBody) return [];
  final args = workspace(selected(body.expression));
  if (args == null) return [];
  callbacks(args, discovery: false);
  return [words(method, end: body.expression.offset), args];
}

Words control(MethodDeclaration method) {
  final body = method.body;
  if (body is! BlockFunctionBody) return [];
  for (final statement in body.block.statements) {
    if (statement is! ExpressionStatement ||
        !exact(words(statement), '_shortcutDispatcher . cancelHeldShortcuts ( ) ;')) continue;
    final prefix = words(method, end: statement.end);
    const before = '_clearAltModifierAndSelection ( ) ;';
    fold(prefix, 1, 'bool showDiagnostics = false , } )',
        'bool showDiagnostics = false , SettingsMatch ? match } )');
    const compare = 'bool less ( int a , int b ) => a < b ; '
        'bool both ( int a , int b , int c , int d ) => a < b && c > d ;';
    const arrows = 'void done ( ) => print ( 1 ) ; final tasks = [ ( ) => [ 1 , 2 ] , '
        '( ) => ( 1 , 2 ) ] ; tasks . map ( ( f ) => f ( ) ) ;';
    for (final neighbor in [compare, arrows]) {
      final pattern = '$before $neighbor'.split(' ');
      if (matches(prefix, prefix.indexOf('_clearAltModifierAndSelection'), pattern)) {
        final at = prefix.indexOf('_clearAltModifierAndSelection');
        prefix.replaceRange(at, at + pattern.length, before.split(' '));
      }
    }
    final suffix = words(method, start: statement.end);
    fold(suffix, 1,
      '_osdPopover . close ( ) ; if ( _isTextInputFocused ( ) || _danmakuFocusNode . hasFocus ) '
      '{ _dismissTextInput ( ) ; } _osdHideTimer ?. cancel ( ) ; '
      'if ( _queueDrawerOpen ) { _queueDrawerOpen = false ; } setState ( ( ) { '
      '_controlCenterOpen = true ; _controlCenterSection = section ; '
      '_showControlCenterDiagnostics = showDiagnostics ; _osdVisible . value = true ; } ) ; '
      '_syncOsdSubtitleOcclusion ( ) ; _syncPlaybackCursor ( ) ;',
      '_workspaceCoordinator . navigation . saveSearch ( ) ; '
      '_settingsRequest = match == null ? null : ( match : match , serial : ++ _settingsSerial ) ; '
      '_controlCenterSection = section ; _showControlCenterDiagnostics = showDiagnostics ; '
      'if ( _isTextInputFocused ( ) || _danmakuFocusNode . hasFocus ) _dismissTextInput ( ) ; '
      '_openPanel ( ( ) => _controlCenterOpen = true ) ;');
    return [prefix, suffix];
  }
  return [];
}

// Count lexical declarations and unqualified reads, never selector names.
class LocalUses extends UnifyingAstVisitor<void> {
  final String name;
  int count = 0;
  LocalUses(this.name);
  @override
  void visitNode(AstNode n) {
    final id = switch (n) {
      VariableDeclaration() => n.name.lexeme,
      FormalParameter() => n.name?.lexeme,
      SimpleIdentifier() when !n.isQualified && n.parent is! Label && n.parent is! NamedType => n.name,
      _ => null,
    };
    if (id == name) count++;
    n.visitChildren(this);
  }
}

// Only the producer and the direct Padding.child reference may share this name.
Words discovery(Expression host, Set<String> reserved) {
  final body = builder(argument(host, 'child'));
  if (body is! BlockFunctionBody) return [];
  final statements = body.block.statements;
  if (statements.length < 2) return [];
  final producer = statements[statements.length - 2];
  if (producer is! VariableDeclarationStatement) return [];
  final variable = producer.variables.variables.singleOrNull;
  if (variable == null || !producer.variables.isFinal) return [];
  final init = variable.initializer;
  final args = workspace(init);
  if (init == null || args == null) return [];
  var leaf = returned(body);
  for (var i = 0; i < 4; i++) {
    leaf = argument(leaf, 'child');
  }
  if (leaf == null) return [];
  final ref = unwrap(leaf);
  final name = variable.name.lexeme;
  if (ref is! SimpleIdentifier || ref.name != name || name == '_' ||
      reserved.contains(name) || (LocalUses(name)..visitNode(host)).count != 2) {
    return [];
  }

  final prefix = words(host, end: variable.name.offset);
  final bridge = words(host, start: variable.name.end, end: init.offset);
  final tree = words(host, start: init.end, end: leaf.offset);
  final suffix = words(host, start: leaf.end);
  // The work-back closure refers to the navigation local introduced with it.
  if (prefix.contains('ws') != args.contains('ws')) return [];
  fold(prefix, 2,
    'final discoveryActive = ! ctrl . mediaVisible && _workspaceCoordinator . activeTab == '
    'WorkspaceTab . discovery ; if ( discoveryActive ) { _discoveryTabMounted = true ; } '
    'if ( ! _discoveryTabMounted ) { return const SizedBox . shrink ( ) ; }',
    'final ws = _workspaceCoordinator ; final discoveryActive = ! ctrl . mediaVisible && '
    'ws . navigation . page == null && ws . activeTab == WorkspaceTab . discovery ; '
    'if ( discoveryActive ) _discoveryTabMounted = true ; '
    'if ( ! _discoveryTabMounted ) return const SizedBox . shrink ( ) ;');
  fold(args, 4, "key : const ValueKey < String > ( 'stream-workspace-discovery' , )",
    "key : const ValueKey < String > ( 'stream-workspace-discovery' )");
  fold(args, 5, 'onWorkBack : _handleDiscoveryWorkBack ,',
    'onWorkBack : ( ) { _handleDiscoveryWorkBack ( ) ; if ( ws . navigation . inDetail ) '
    'setState ( ( ) => ws . navigation . inDetail = false ) ; } ,');
  callbacks(args, discovery: true);
  fold(tree, 6, 'child : Padding ( padding :',
    'child : Padding ( key : ObjectKey ( ctrl ) , padding :');
  return [prefix, bridge, args, tree, suffix];
}

const protected = {
  '_effectiveAutoHideLocked', 'didChangeDependencies', '_handleOsdOcclusionChanged',
  '_syncOsdSubtitleOcclusion', '_onControllerChanged', '_onSkipSuggestionChanged',
  '_bumpOsdVisibility', '_hasBlockingCursorOverlay', '_isPlaybackEndPageVisible',
  '_syncPlaybackCursor', '_handleStagePointerEnter', '_handleStagePointerHover',
  '_handleStagePointerExit',
};

const hosts = {
  'Focus', 'Scaffold', 'Stack', 'StackFit', 'Colors', 'Widget', 'String', 'bool', 'Listenable',
  'EdgeInsets', 'WorkspaceTab', 'WorkspaceNavLayout', 'StreamWorkspaceDestination',
  'WorkspaceSidebar', 'WorkspaceWindowChromeStrip', 'WorkspaceTopBar', 'WorkspaceSeriesDrawer',
  'ValueListenableBuilder', 'PlaybackLoadingOverlay', 'CustomTitleBar', 'IgnorePointer',
  'AnimatedSlide', 'AnimatedOpacity', 'Offset', 'Duration', 'Curves', 'ControlCenterSection',
  'StreamWorkspace', 'ListenableBuilder', 'Positioned', 'CinemaWorkspaceLayers',
  'Offstage', 'TickerMode', 'ExcludeFocus', 'Padding', 'ObjectKey', 'ValueKey',
  'SizedBox', 'double', 'ShellShortcutDispatcher', 'WorkspaceShellCoordinator',
};

bool keyed(CollectionElement element, String key) {
  if (element is! Expression) return false;
  final value = argument(element, 'key');
  return value != null && exact(words(value), "const ValueKey < String > ( '$key' )");
}

// Two independent 64-bit accumulators, encoded once per long class name.
String ownerId(String name) {
  if (name.length <= 48) return name;
  var a = 0xcbf29ce484222325, b = 0x9e3779b97f4a7c15;
  for (final c in name.codeUnits) {
    a = (a ^ c) * 0x100000001b3;
    b = (b + c) * 0xc6a4a7935bd1e995;
    b ^= b >>> 47;
  }
  final bytes = [for (final x in [a, b]) for (var i = 0; i < 64; i += 8) (x >>> i) & 255];
  return '#${base64UrlEncode(bytes)}';
}

class Signatures extends SimpleAstVisitor<void> {
  final List<int> offsets;
  final declarations = <List<Object>>[], runs = <List<Object>>[];
  final reserved = <String>{...protected, 'context', 'widget', 'mounted'};
  final order = <String>[];
  bool ambiguous = false;
  int cursor = 0;
  String owner = '', member = '';

  Signatures(this.offsets);

  // The JS scanner and Analyzer both index UTF-16. Emit one run per
  // disjoint domain, never a copy of an ancestor path per raw token.
  void flush(int end, [String role = '', Words shape = const []]) {
    final first = cursor;
    while (cursor < offsets.length && offsets[cursor] < end) {
      cursor++;
    }
    if (cursor > first) {
      runs.add([cursor, [owner, member, role, shape, 0, '', const [], true, '']]);
    }
  }

  void scan(CompilationUnit unit) {
    final top = unit.directives.whereType<ImportDirective>()
        .map((d) => d.prefixName?.lexeme).nonNulls.toSet();
    var states = 0;
    for (final d in unit.declarations) {
      if (d is TopLevelVariableDeclaration) {
        top.addAll(d.variables.variables.map((v) => v.name.lexeme));
        continue;
      }
      final name = switch (d) {
        ClassDeclaration() => d.namePart.typeName,
        EnumDeclaration() => d.namePart.typeName,
        ExtensionTypeDeclaration() => d.namePart.typeName,
        ExtensionDeclaration() => d.name,
        FunctionDeclaration(:final name) || TypeAlias(:final name) || MixinDeclaration(:final name) => name,
        _ => null,
      };
      if (name != null) top.add(name.lexeme);
      if (name?.lexeme == '_VelaShellPageState') states++;
    }
    reserved.addAll(top);
    if (states > 1 || states == 1 && top.any(hosts.contains)) ambiguous = true;
    unit.visitChildren(this);
    if (order.isNotEmpty && !exact(order, protected.join(' '))) ambiguous = true;
    flush(unit.end + 1);
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    flush(node.offset);
    owner = ownerId(node.namePart.typeName.lexeme);
    final state = owner == '_VelaShellPageState';
    final names = <String>{}, setters = <String>{};
    void declare(String name, {bool setter = false}) {
      if (state && !(setter ? setters : names).add(name)) ambiguous = true;
    }
    if (node.namePart case PrimaryConstructorDeclaration(:final formalParameters)) {
      for (final p in formalParameters.parameters) {
        if (p.constFinalOrVarKeyword != null && p.name != null) declare(p.name!.lexeme);
      }
    }
    final members = node.body.members;
    for (final n in members) {
      if (n is MethodDeclaration) {
        final name = n.name.lexeme;
        final start = n.metadata.firstOrNull?.offset ?? n.firstTokenAfterCommentAndMetadata.offset;
        if (protected.contains(name) && state) order.add(name);
        declarations.add([owner, name, start, n.end]);
        declare(name, setter: n.isSetter);
      } else if (n is FieldDeclaration) {
        for (final v in n.fields.variables) declare(v.name.lexeme);
      }
    }
    if (state) {
      names.addAll(setters);
      node.namePart.typeParameters?.typeParameters.forEach((p) => declare(p.name.lexeme));
      reserved.addAll(names);
      if (names.any(hosts.contains)) ambiguous = true;
    }
    for (final n in members) {
      flush(n.offset);
      if (n is FieldDeclaration) {
        member = 'field:${n.fields.variables.firstOrNull?.name.lexeme}';
        final tokens = words(n, start: n.firstTokenAfterCommentAndMetadata.offset);
        if (member == 'field:_shortcutDispatcher') {
          const escape = 'onEscapeStreamWorkspace : ( ) => ! widget . controller . mediaVisible &&';
          fold(tokens, 1, '$escape _workspaceCoordinator . activeTab',
            '$escape _workspaceCoordinator . navigation . back ( ) || '
            '! widget . controller . mediaVisible && _workspaceCoordinator . activeTab');
        }
        flush(n.end, 'field', tokens);
      } else if (n is MethodDeclaration) {
        final kind = n.isGetter ? 'getter' : n.isSetter ? 'setter' : 'method';
        member = '$kind:${n.name.lexeme}';
        method(n);
      } else if (n is ConstructorDeclaration) {
        member = 'constructor:${n.name?.lexeme ?? ''}';
        flush(n.end, 'constructor');
      }
      member = '';
    }
    flush(node.end);
    owner = '';
  }

  void method(MethodDeclaration n) {
    final name = n.name.lexeme;
    if (name == '_buildShell') {
      shell(n);
    } else if (name == '_buildOnlineSourcesWorkspace') {
      flush(n.end, 'online', online(n));
    } else if (name == '_openControlCenter') {
      flush(n.end, 'shortcut', control(n));
    } else if (name == 'dispose' && n.body is BlockFunctionBody) {
      dispose(n, n.body as BlockFunctionBody);
    } else {
      final shape = words(n);
      if (name == 'didUpdateWidget') {
        const anchor = '_workspaceCoordinator . rebind (';
        fold(shape, 1, '{ $anchor', '{ _workspaceCoordinator . navigation . resetPages ( ) ; '
          '_actions . dispose ( ) ; _settingsRequest = null ; _detailReturnTab = null ; '
          '_actions = _bindSearch ( ) ; $anchor');
      }
      flush(n.end, 'method', shape);
    }
  }

  void dispose(MethodDeclaration n, BlockFunctionBody body) {
    for (final stmt in body.block.statements) {
      if (stmt is ExpressionStatement &&
          exact(words(stmt), '_displayHdrState . dispose ( ) ;')) {
        flush(stmt.end, 'teardown', words(n, end: stmt.end));
        final tail = words(n, start: stmt.end);
        const remove = 'widget . controller . removeListener (';
        fold(tail, 1, '_actions . dispose ( ) ; $remove', remove);
        const block = '_webViewPrewarm . cancel ( ) ; _osdHideTimer ?. cancel ( ) ; '
          '_osdVisible . dispose ( ) ; _homeCovers . dispose ( ) ; '
          '_workspaceCoordinator . dispose ( ) ; _shortcutDispatcher . dispose ( ) ; '
          '_statsOverlayMode . removeListener ( _syncFrameTicker ) ; '
          'widget . controller . observeTelemetry ( false ) ; _ticker . dispose ( ) ;';
        const anchor = 'cancelHoldCompare ( ) ;';
        const label = "final label = '_ticker.dispose();' ;";
        fold(tail, 2, '$anchor $label $block', '$anchor $block');
        fold(tail, 2, '$anchor if ( mounted ) { $block }', '$anchor $label if ( mounted ) { $block }');
        flush(n.end, 'cleanup', tail);
        return;
      }
    }
    flush(n.end, 'invalid teardown');
  }

  // Follow direct return/child roles. Project the enclosing calls with
  // their child lists cut out. Independent siblings remain outside the lock.
  void shell(MethodDeclaration n) {
    final focus = returned(builder(returned(n.body)));
    final stack = argument(argument(focus, 'child'), 'body');
    final outer = argument(stack, 'children');
    if (outer is! ListLiteral) {
      flush(n.end, 'invalid shell');
      return;
    }
    final header = [words(n, end: outer.leftBracket.end), words(n, start: outer.rightBracket.offset)];
    flush(outer.leftBracket.end, 'shell', header);
    final layersCall = outer.elements.whereType<MethodInvocation>()
        .where((e) => e.methodName.name == 'CinemaWorkspaceLayers').singleOrNull;
    for (final element in outer.elements) {
      flush(element.offset);
      if (element is MethodInvocation && element == layersCall) {
        final inner = argument(element, 'children');
        if (inner is ListLiteral) {
          layers(element, inner);
          continue;
        }
      }
      flush(element.end, 'overlay', words(element));
    }
    flush(n.end);
  }

  void layers(MethodInvocation call, ListLiteral list) {
    final frame = [words(call, end: list.leftBracket.end),
      words(call, start: list.rightBracket.offset)];
    final host = list.elements.where((e) => keyed(e, 'shell-discovery-workspace-host')).singleOrNull;
    final drawer = list.elements.whereType<IfElement>()
        .where((e) => keyed(e.thenElement, 'shell-series-drawer-host')).singleOrNull;
    for (final child in list.elements) {
      flush(child.offset);
      if (child is Expression && child == host) {
        flush(child.end, 'discovery', [frame, discovery(child, reserved)]);
      } else if (child == drawer) {
        flush(child.end, 'layer', [frame, words(child)]);
      } else {
        flush(child.end, 'sibling');
      }
    }
    flush(call.end);
  }
}
