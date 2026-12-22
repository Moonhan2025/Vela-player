import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

final _blocked = RegExp('error 1020|sorry, you have been blocked|you are unable to access');
final _prompt = RegExp(
  'just a moment|checking your browser|verify you are human|captcha|'
  '人机验证|安全验证|访问验证|请完成验证|人機驗證|安全驗證|訪問驗證|請完成驗證|cf-chl|challenge-platform',
);
final _component = RegExp('challenge-form|cf-chl|captcha|cf-turnstile|challenge-platform');
final _hidden = RegExp(r'display\s*:\s*none|visibility\s*:\s*hidden');

/// Only the main response contributes evidence. Script text, resource URLs,
/// comments and hidden templates do not establish a visible challenge.
String? streamRuleBlockCode(Map<String, String> headers, String body, {int? statusCode}) {
  var challenge = headers.entries.any((e) {
    final key = e.key.trim().toLowerCase();
    final value = e.value.trim().toLowerCase();
    return key == 'cf-mitigated' && value == 'challenge' ||
        key == 'x-challenge' && const {'challenge', 'true', '1'}.contains(value);
  });
  final lower = body.toLowerCase();
  if (_blocked.hasMatch(lower) || _prompt.hasMatch(lower) || _component.hasMatch(lower)) {
    var visible = lower;
    if (lower.contains('<')) {
      final text = StringBuffer();
      final stack = <Node>[html.parse(lower)];
      while (stack.isNotEmpty) {
        final node = stack.removeLast();
        if (node is Text) {
          text.write(node.data);
        } else if (node is Element) {
          final attrs = node.attributes;
          if (node.localName == 'script') {
            final src = attrs['src'] ?? '';
            if (src.contains('/cdn-cgi/challenge-platform/') &&
                !src.contains('/cdn-cgi/challenge-platform/scripts/jsd/') &&
                src.contains('/orchestrate/')) {
              challenge = true;
            }
            continue;
          }
          if (const {'style', 'template', 'iframe', 'noscript'}.contains(node.localName) ||
              attrs.containsKey('hidden') || attrs['aria-hidden'] == 'true' ||
              _hidden.hasMatch(attrs['style'] ?? '')) {
            continue;
          }
          if (['id', 'class', 'action', 'name'].any((key) =>
              _component.hasMatch(attrs[key] ?? ''))) {
            challenge = true;
          }
          text.write(' ');
        }
        stack.addAll(node.nodes.reversed);
      }
      visible = text.toString().replaceAll(RegExp(r'\s+'), ' ');
    }
    if (_blocked.hasMatch(visible)) return 'site_blocked';
    if (_prompt.hasMatch(visible) ||
        (statusCode == 403 || statusCode == 503) && lower.contains('challenge-platform')) {
      challenge = true;
    }
  }
  return challenge ? 'challenge_detected' : null;
}

bool streamRuleLooksLikeChallenge(
  Map<String, String> headers,
  String body, {
  int? statusCode,
}) => streamRuleBlockCode(headers, body, statusCode: statusCode) == 'challenge_detected';
