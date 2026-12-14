import { readFileSync, readdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const core = 'packages/vela_core', desktop = 'apps/vela_desktop/lib';
const controller = desktop + '/src/app/vela_player_controller.dart';
const forbidden = /^(?:dart:(?:io|ffi|html)$|package:(?:flutter\/|http\/|media_kit|sqlite3))/;
const jargon = /VelaDataDir|\bBYOR\b|Plan\s+B\b|侧车|conf\s+overlay|DPAPI|\brehost\b|\bM5b\b|backend=TensorRT|（Reduce Motion）|（Pre-release \/ RC \/ Beta）/i;
const secret = /(?<!\w)(?:[a-z]:[\\/]|[\w.+%-]+@[\w.-]+\.[a-z]{2,}\b)/gi;

// Keep original offsets. Interpolations re-enter code, including nested quotes.
function dartTokens(src, code, literal) {
  let i = 0;
  const token = /\/\/[^\n]*|\/\*|r?(?:'''|"""|['"])|[A-Za-z_$][\w$]*|[{};]/g;
  function expression() {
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
        let start = i;
        while (i < src.length && !src.startsWith(quote, i)) {
          if (!raw && src[i] === '\\') i += 2;
          else if (!raw && src.startsWith('$' + '{', i)) {
            literal(src.slice(start, i), start);
            i += 2;
            expression();
            start = i;
          } else if (!raw && src[i] === '$' && /[a-z_]/i.test(src[i+1])) {
            literal(src.slice(start, i), start);
            i++;
            while (i < src.length && /\w/.test(src[i])) i++;
            start = i;
          } else i++;
        }
        literal(src.slice(start, i), start);
        i += quote.length;
      } else {
        if (word === '{') depth++;
        if (word === '}' && depth-- === 0) return;
        code(word, match.index);
      }
    }
  }
  expression();
}

function dependencies(lines, report) {
  let active = false, indent;
  for (const [n, raw] of lines.entries()) {
    const line = raw.replace(/#.*$/, '').trimEnd();
    if (!line) continue;
    if (/^\S/.test(line)) {
      active = /^['"]?dependencies['"]?\s*:/.test(line);
      if (!active) continue;
      indent = undefined;
      const flow = line.slice(line.indexOf(':') + 1).trim();
      if (flow && !/^\{\s*(?:['"]?meta['"]?\s*:\s*[^,{}]+,?\s*)?\}$/.test(flow)) report(n + 1);
    } else if (active) {
      indent ??= line.search(/\S/);
      if (line.search(/\S/) === indent && !/^\s+['"]?meta['"]?\s*:/.test(line)) report(n + 1);
    }
  }
}

export function runArchGuard({ repoRoot = resolve(import.meta.dirname, '../..') } = {}) {
  const violations = [];
  const checks = { corePurity: 'PASS', noBackdropFilter: 'PASS', noUiJargon: 'PASS',
    noHardcodedSecretsOrDrives: 'PASS', controllerLineGuard: { lines: null, warnThreshold: 1200, failThreshold: 1350 } };
  function scan(file) {
    const src = readFileSync(join(repoRoot, file), 'utf8').replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
    if (src.includes('\0')) return;
    const lines = src.split('\n');
    if (!lines.at(-1)) lines.pop();
    function report(rule, line, snippet = lines[line-1]?.trim().replace(secret, '[redacted]').slice(0, 140)) {
      if (rule !== 'controllerLineGuard') checks[rule] = 'FAIL';
      violations.push({ rule, file, line, snippet });
    }
    if (file === core + '/pubspec.yaml') return dependencies(lines, n => report('corePurity', n));
    if (file === controller) {
      const guard = checks.controllerLineGuard;
      guard.lines = lines.length;
      if (guard.lines > guard.failThreshold) report('controllerLineGuard', guard.failThreshold + 1, guard.lines + ' lines');
    }
    function secrets(text, line, regex = false) {
      for (const match of text.matchAll(secret)) {
        const [hit] = match;
        // Escaped character classes such as \d:\d and [^\w:/] aren't drives.
        if (regex && text[match.index-1] === '\\' && /^[dws]:/i.test(hit)) continue;
        if (/^(?:no-?reply@|.*@(?:[\w-]+\.)*noreply\.)/i.test(hit)) continue;
        report('noHardcodedSecretsOrDrives', line, hit.includes('@') ? '[email]' : '[drive path]');
      }
    }
    if (file.startsWith('packaging/')) {
      const ps = /\.ps(?:m|d)?1$/i.test(file);
      const clean = ps ? src.replace(/<#[\s\S]*?#>/g, s => s.replace(/[^\n]/g, ' ')) : src;
      clean.split('\n').forEach((s, i) => {
        if (/^\s*(?:#|;|\/\/|rem\s|::)/i.test(s)) return;
        secrets(s.replace(/"[^"]*"|'[^']*'|\s(?:#|;|\/\/).*$/g, m => /^\s/.test(m) ? '' : m), i+1);
      });
      return;
    }
    const ui = file.startsWith(desktop + '/src/ui/');
    const labels = ui && !/\/(?:diagnostics_pane|(?:redacted|sanitized)_diagnostics?_export)\.dart$/.test(file);
    let directive = false;
    const lineAt = offset => src.slice(0, offset).split('\n').length;
    dartTokens(src, (word, offset) => {
      if (word === 'import' || word === 'export') directive = true;
      if (word === ';') directive = false;
      if (ui && word === 'BackdropFilter') report('noBackdropFilter', lineAt(offset));
    }, (value, offset) => {
      if (directive && file.startsWith(core + '/') && forbidden.test(value)) report('corePurity', lineAt(offset));
      if (value.search(secret) < 0 && !(labels && jargon.test(value))) return;
      const before = src.slice(Math.max(0, offset-180), offset);
      const regex = /\bRegExp\s*\(\s*r?['"]+$/.test(before);
      const windowsFallback = /^c:\\windows$/i.test(value) &&
        /Platform\.environment\[['"]WINDIR['"]\]\s*\?\?\s*r['"]$/.test(before);
      const internal = directive || regex ||
        /\b(?:ValueKey|Key)(?:<[^>]+>)?\s*\(\s*r?['"]+$/.test(before) ||
        /\b(?:debugLabel|restorationId):\s*r?['"]+$/.test(before) ||
        /\b_?(?:redacted|sanitized)Diagnostics?Export\s*=\s*r?['"]+$/i.test(before);
      const start = lineAt(offset);
      value.split('\n').forEach((s, i) => {
        if (!windowsFallback) secrets(s, start+i, regex);
        if (labels && !internal && jargon.test(s)) report('noUiJargon', start+i);
      });
    });
  }
  function walk(dir) {
    for (const entry of readdirSync(join(repoRoot, dir), { withFileTypes: true })) {
      const file = dir + '/' + entry.name;
      if (entry.isDirectory()) walk(file);
      else if (entry.isFile() && (file.startsWith('packaging/') || file.endsWith('.dart'))) scan(file);
    }
  }
  scan(core + '/pubspec.yaml');
  for (const dir of [core + '/lib', desktop, 'packaging']) walk(dir);
  if (checks.controllerLineGuard.lines === null) {
    violations.push({ rule: 'controllerLineGuard', file: controller, line: 1, snippet: 'Missing controller' });
  }
  return { status: violations.length ? 'FAIL' : 'PASS', checks, violations };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const result = runArchGuard();
  console.log(JSON.stringify(result));
  if (result.status === 'FAIL') process.exitCode = 1;
}
