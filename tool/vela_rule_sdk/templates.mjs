import { childPath, record, urlError } from './safety.mjs';

const episode = 'source url detailUrl chapterUrl chapterPath episodeUrl episodeId episodeIndex episodeNumber roadIndex roadNumber id vid nid';
const scopes = {
  search: 'keyword page', detail: 'keyword page source url detailUrl detailPath',
  chapter: 'keyword page source url detailUrl detailPath', play: episode,
  item: 'source', episode: 'id episodeId roadIndex roadNumber episodeIndex episodeNumber',
};
// Consume the domain portion of mail literals before considering @variables.
const pattern = /\{\{\s*([A-Za-z_]\w*)\s*\}\}|\{([A-Za-z_]\w*)\}|@([A-Za-z_]\w*)/g;
function substitute(text, replace) {
  return text.replace(pattern, (raw, a, b, c, i) => {
    const prev = text[i - 1] ?? '';
    if (c && /[\w.%+-]/.test(prev)) {
      const tail = text.slice(i);
      if (/^@[\w-]+(?:\.[\w-]+)+/.test(tail) &&
          !(prev === '-' && (/^@(?:episodeNumber|roadNumber)\b/.test(tail) || /@\w+-$/.test(text.slice(0, i))))) return raw;
      if (prev !== '-' && c !== 'keyword') return raw;
    }
    return replace(a ?? b ?? c, raw, i, c && prev === '-');
  });
}

export function validateTemplates(report, base, newer) {
  return function check(value, path, stage, url = false, extra = []) {
    if (Array.isArray(value) || record(value)) {
      for (const [key, item] of Object.entries(value)) {
        check(item, Array.isArray(value) ? path + '[' + key + ']' : childPath(path, key), stage, false, extra);
      }
      return;
    }
    if (typeof value !== 'string') return;
    const names = new Set([...scopes[stage].split(' '), ...extra]);
    if (base && !['item', 'episode'].includes(stage)) { names.add('baseUrl'); names.add('baseURL'); }
    let dynamic = false;
    const sample = substitute(value, (name, raw, i, hyphen) => {
      if (!names.has(name)) report('missing_template_variable', path, 'Undefined in ' + stage + ': ' + name + '. Check variable scope.');
      else if (hyphen && name !== 'keyword') report('hyphen_template_variable', path,
        'v1.1.6 leaves -@' + name + ' literal. Use -{' + name + '}.', newer ? 'warning' : 'error');
      if (raw === value && !['search', 'episode'].includes(stage)) dynamic = true;
      return i === 0 && /^baseUrl$/i.test(name) && base ? String(base).replace(/\/$/, '') : 'value';
    });
    if (/\{\{|%s\b|\{[A-Za-z_][^{}]*\}/.test(sample))
      report('missing_template_variable', path, 'Use a supported {variable} or {{variable}}.');
    if (!url || dynamic) return;
    const authority = /^(?:https?:)?\/\/([^/?#]*)/i.exec(value)?.[1];
    const error = /[{}@]/.test(authority ?? '') || stage === 'episode' &&
      (/^(?:http:|\/\/)|#|%(?:0[\da-f]|1[\da-f]|7f|5c)/i.test(sample)) ? 'unsafe_url' : urlError(sample, base);
    if (error) report(error, path, 'Use a fixed public authority and an HTTP(S) URL or a relative path with baseUrl.', 'error', true);
  };
}

export function searchURL(plan, keyword) {
  const { url, query, base } = plan;
  const values = { keyword, page: '1', baseUrl: base, baseURL: base };
  const text = substitute(url, (name, raw, i) => {
    if (!Object.hasOwn(values, name) || values[name] == null) throw new Error('invalid_template');
    if (i === 0 && /^baseUrl$/i.test(name) && url[raw.length] === '/') return base.replace(/\/$/, '');
    return encodeURIComponent(values[name]);
  });
  if (urlError(text, base)) throw new Error('unsafe_url');
  const target = new URL(text, base);
  for (const [key, value] of Object.entries(query ?? {}))
    target.searchParams.set(key, substitute(String(value), name => values[name]));
  if (urlError(target.href)) throw new Error('unsafe_url');
  return target;
}
