import '../model.dart';

const romans = [
  'i',
  'ii',
  'iii',
  'iv',
  'v',
  'vi',
  'vii',
  'viii',
  'ix',
  'x',
  'xi',
  'xii',
];
// Capture malformed mixed labels whole so the parser can reject them.
// U+25CB is captured only for rejection by the ordinal parser.
const _chinese = '零〇\u25cb一二两兩三四五六七八九十百千万萬亿億壹贰貳叁參肆伍陆陸柒捌玖拾佰仟';
const _numeric = '[0-9$_chinese]+';
const _ordinal = '($_numeric|[ivx]+)';
final chineseNumeral = RegExp('[$_chinese]');
const _number = r'\d+(?:\.\d+)?';
// Markers can be separated from their numbers, including after a range or
// list separator. Spaces inside a number must never join two digit strings.
const _nextMarker = r'(?:(?:ep?|#|第)\s*)?';
const _separator = r'\s*[-~～–—至+&、,，/和]\s*';
const _list = '$_number(?:(?:$_separator$_nextMarker|(?=e\\d)e)$_number)*';

final kindRules = <Kind, RegExp>{
  Kind.movie: RegExp(r'剧场版|电影版?|(?<![a-z])(?:the\s+)?movie(?![a-z])'),
  Kind.recap: RegExp(r'[总総]集[篇编]|回顾篇|(?<![a-z])recap(?![a-z])'),
  Kind.sp: RegExp(r'特别[篇编]|(?<!映像)特典|(?<![a-z])sp(?:ecial)?(?![a-z])'),
  Kind.extra: RegExp(r'番外篇?|花絮|映像特典|(?<![a-z])extra(?![a-z])'),
  for (final kind in [
    Kind.ova,
    Kind.oad,
    Kind.ex,
    Kind.ncop,
    Kind.nced,
    Kind.pv,
    Kind.cm,
  ])
    kind: RegExp('(?<![a-z])${kind.name}(?![a-z])'),
};
final editionRules = {
  'remake': RegExp(r'重[制置]版?|再制作版?|(?<![a-z])remake(?![a-z])'),
  'new': RegExp(r'新作|新版|新动画|(?<![a-z])new(?![a-z])'),
  'original': RegExp(r'原版|旧版|初版|(?<![a-z])original(?![a-z])'),
};
final finale = RegExp(r'最终[季期]|最終[季期]|(?<![a-z])(?:the\s+)?final\s+season\b');
final sequel = RegExp(r'[续続][篇编]|(?<![a-z])sequel\b');
final season = RegExp(
  '第\\s*$_ordinal\\s*[季期]|'
  '(?<![a-z])s(?:eason)?[ .-]*$_ordinal(?=ep?\\d|[^a-z0-9]|\$)|'
  r'(\d+)(?:st|nd|rd|th)\s+season\b|'
  r'(?<=[\s.\-]|[^\x00-\x7f])([ivx]+)(?![a-z0-9])',
);
final cour = RegExp(
  '(?<![a-z])(?:part|cour)[ .-]*$_ordinal(?![a-z0-9])|'
  '第\\s*$_ordinal\\s*(?:部分|部|クール)|'
  r'(前篇|后篇|前编|后编|上篇|下篇|前半|后半)',
);
final year = RegExp(r'(?<![a-z0-9#第])((?:19|20)\d{2})(?![a-z0-9集话話])年?');
// A numeric-looking label must be consumed in full. The fallback deliberately
// has no capture: a partial claim must not leave an external ID uncontested.
const _joiners = r'[\s.点點至到~～–—+&、,，/和-]';
const _half = r'\s*半';
const _suspect = '$_numeric(?:$_joiners+$_nextMarker$_numeric)*(?:$_half)?';
final chineseEpisode = RegExp(
  '([总総全]?)\\s*第\\s*'
  '(?:($_list|$_numeric)\\s*([集话話])(?!$_half)|$_suspect\\s*[集话話](?:$_half)?)',
);
final explicitEpisode = RegExp(
  '(?<![a-z])(?:episode|ep?|#)[ .]*'
  '(?:($_list)(?:v\\d+)?(?![a-z]|$_half|$_joiners*[0-9$_chinese])|$_suspect)',
);
final suffixEpisode = RegExp(
  '(?:^|[\\s.\\-])($_list)(?:v\\d+)?(?:\\s*-?\\s*(?:end|完结|完))?\\s*\$',
);
final bracket = RegExp(r'\[([^\[\]]*)\]|\(([^()]*)\)|【([^【】]*)】|「([^「」]*)」');
final release = RegExp(
  r'字幕[组社]|制作[组社]|发布[组社]|压制组|翻译组|汉化组|[a-z]+-(?:subs?|raws?)|'
  r'^(?:group|fansubs?|raws?|[a-f0-9]{8})$',
);
final technical = RegExp(
  r'(?<![a-z0-9])(?:\d{3,4}[pi]|\d{3,4}[x×]\d{3,4}|[248]k|'
  r'[xh]\.?26[45]|av[1c]|hevc|vp9|hi10p|(?:8|10|12)[ -]?bits?|'
  r'(?:hdr10\+?|hdr|dv|dolby[ .-]?vision|sdr|uhd|fhd|remux)|'
  r'(?:aac|flac|alac|opus|ac-?3|e-?ac-?3|dts(?:-?hd)?|truehd|ddp?|atmos)'
  r'(?:[ .-]?(?:[1257]\.[01](?:ch)?|[12]\d{2}k))?|[257]\.[01]ch|'
  r'web(?:[ .-]?(?:dl|rip))?|bd(?:rip|remux)?|blu[ .-]?ray|hdtv|dvd(?:rip)?|'
  r'amzn|nf|baha|cr|chs|cht|gb|big5|jpn?|eng|en|zh(?:[ .-]?(?:han[st]|cn|tw))?|'
  r'dual[ .-]?audio|multi[ .-]?(?:subs?|audio)|ass|srt|v\d+)(?![a-z0-9])|'
  r'简中|繁中|简繁日?|双语|双音轨|中日|国日|国语|日语|英语|'
  r'内封|外挂|内嵌|中字|字幕(?![组社])|多音轨|无修正|无修',
);
