import { posix } from 'node:path';

// Keep original offsets. Interpolations re-enter code, including nested quotes.
export function parseDart(src, from, code = () => {}, literal = () => {}, data = false) {
  const edges = [], words = [], declarations = [];
  let directive, interpolated = false;
  function accept(word, offset, uri) {
    if (data) declarations.push(word);
    if (word !== '#') words.push(word);
    if (!directive && ['import', 'export', 'part'].includes(word)) {
      directive = { kind: word, tokens: [] };
    } else if (directive) {
      const { kind, tokens } = directive;
      if (kind === 'part' && !tokens.length && word !== '#' && word !== 'of') {
        directive = null; // ordinary identifier or named argument
      } else if (word === ';') {
        const type = kind === 'part' && tokens[0]?.word === 'of' ? 'part of' : kind;
        const candidates = tokens.filter((t, n) => t.word === '#' &&
          (n === 0 || tokens[n-1].word === ')' || type === 'part of'));
        if (type === 'part of' && !candidates.length) candidates.push(tokens[0]);
        const show = [];
        let showing = false;
        for (const t of tokens) {
          if (t.word === 'show' || t.word === 'hide') showing = t.word === 'show';
          else if (showing && t.word !== ',') show.push(t.word);
        }
        for (const t of candidates) {
          const uri = t.uri ?? '';
          edges.push({ from, directive: type, uri, to: target(from, uri), show,
            line: src.slice(0, t.offset).split('\n').length });
        }
        directive = null;
      } else tokens.push({ word, offset, uri });
    }
  }
  let i = 0;
  const token = /\/\/[^\n]*|\/\*|r?(?:'''|"""|['"])|[A-Za-z_$][\w$]*|\d+|\S/g;
  function expression(nested = false) {
    let depth = 0;
    while (i < src.length) {
      token.lastIndex = i;
      const match = token.exec(src);
      if (!match) { i = src.length; return; }
      const word = match[0];
      i = token.lastIndex;
      if (word.startsWith('//')) continue;
      if (word === '/*') {
        let level = 1;
        while (level && i < src.length) {
          if (src.startsWith('/*', i)) { level++; i += 2; }
          else if (src.startsWith('*/', i)) { level--; i += 2; }
          else i++;
        }
      } else if (/['"]/.test(word)) {
        const raw = word.startsWith('r'), quote = word.slice(+raw);
        const begin = i;
        let start = i;
        while (i < src.length && !src.startsWith(quote, i)) {
          if (!raw && src[i] === '\\') i += 2;
          else if (!raw && src.startsWith('$' + '{', i)) {
            literal(src.slice(start, i), start);
            i += 2;
            expression(true);
            start = i;
          } else if (!raw && src[i] === '$' && /[a-z_]/i.test(src[i+1])) {
            literal(src.slice(start, i), start);
            i++;
            while (i < src.length && /\w/.test(src[i])) i++;
            start = i;
          } else i++;
        }
        literal(src.slice(start, i), start);
        if (!nested) {
          interpolated ||= start !== begin;
          accept('#', begin, start === begin ? src.slice(begin, i) : '');
        }
        i += quote.length;
      } else {
        if (word === '{') depth++;
        if (word === '}' && depth-- === 0) return;
        code(word, match.index);
        if (!nested) accept(word, match.index);
      }
    }
  }
  expression();
  return { edges, words: words.join(' '), declarations, interpolated };
}

function target(from, uri) {
  try {
    const path = decodeURIComponent(uri);
    if (!path || /[\\?#\0]/.test(path)) return null;
    if (/^(dart:|package:(?!vela_desktop\/))/.test(path)) return undefined;
    const local = path.startsWith('package:vela_desktop/src/')
      ? path.slice('package:vela_desktop/src/'.length)
      : posix.join(posix.dirname(from), path);
    if (/^\/|:/.test(local) || path.startsWith('/')) return null;
    const to = posix.normalize(local);
    return to.startsWith('../') ? null : to;
  } catch { return null; }
}

// The two dictionaries contain strings, lists, maps and named records only.
export function pureData({ declarations, interpolated }, symbols) {
  if (interpolated || declarations.at(-1) !== ';') return false;
  const remaining = new Set(symbols);
  for (const statement of declarations.join(' ').split(' ;').slice(0, -1)) {
    const match = /^const (?:String )?(\w+) = (.+)$/.exec(statement.trim());
    if (!match || !remaining.delete(match[1])) return false;
    const value = match[2].replace(/^< \( \{ String version , String date , Map < String , List < String > > groups , \} \) > /, '');
    if (!/^(?:#|version :|date :|groups :|[\[\]{}(),: ])+$/.test(value)) return false;
  }
  return !remaining.size;
}
