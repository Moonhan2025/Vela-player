// Mirrors StreamRuleSafety. Keep the network probe's URL policy separate.
export const record = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const decode = text => text.replace(/%([0-7][\da-f])/gi, (_, pair) => String.fromCharCode(parseInt(pair, 16)));
const words = key => key.replace(/([a-z0-9])([A-Z])/g, '$1_$2').toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
const keyId = key => words(key).join('');
const cookie = key => {
  const name = (key.length > 512 ? key : decode(key)).trim();
  return /^__(host-http|host|secure|http)-/i.test(name) || key.length <= 512 &&
    /^(cookies?|setcookie2?|cfclearance|cfbm|cfduid|phpsessid|jsessionid|sessionid|session|sid|[cx]srftoken|aspnetsessionid)$/.test(keyId(name));
};
function secret(key) {
  const parts = words(key);
  return cookie(key) ||
    /^(accesstoken|refreshtoken|privatekey(?:pem)?|clientsecret|secretkey|authtoken|sessionkey|accesskey(?:id)?|secretaccesskey|tokenpath|signaturefield|apikey|password|authorization|cookie|secret|token|pwd|passphrase)$/.test(parts.join('')) ||
    parts.some(token => /^(authorization|cookies?|password|passwd|secrets?|tokens?|auth|apikeys?|credentials?|signature|jwt|bearer|sessionid)$/.test(token)) ||
    parts.some((part, i) => /^(apikey|accesstoken|refreshtoken|idtoken|clientsecret|privatekey|secretkey|sessionid|authtoken)$/.test(part + parts[i + 1]));
}
function script(key) {
  const id = keyId(key);
  return /^(code|expression|js|customjs|customjavascript|customscript|javascript|script)$/.test(id) ||
    !id.startsWith('anticrawler') && words(key).some(part =>
      /^(scripts?|javascript|eval|exec|execute|commands?|cmd|shell|powershell|bash|plugins?|functions?|sourcecode|inject|injection|hooks?)$/.test(part));
}
const dangerous = text => /javascript\s*:|vbscript\s*:|data\s*:\s*text\/html|file\s*:|<script\b|document\.cookie|\beval\s*\(/i.test(text);

function highEntropy(text) {
  const mixed = /[A-Z]/.test(text) && /[a-z]/.test(text), digit = /\d/.test(text);
  if (!(mixed && digit || /[+/=]/.test(text) && (mixed || digit))) return false;
  const counts = new Map();
  for (const c of text) counts.set(c, (counts.get(c) ?? 0) + 1);
  let entropy = 0;
  for (const n of counts.values()) {
    const p = n / text.length;
    entropy -= p * Math.log(p) / Math.LN2;
  }
  return entropy >= (text.length < 24 ? 3.5 : 4.2);
}

const hex = /^[a-f0-9]{32,}$/i, longPart = /^[a-z0-9]{16,}$/i;
function opaque(text, phrase = false) {
  if (text.length < 16) return false;
  if (hex.test(text) || /^[\w-]{10,}\.[\w-]{10,}\.[\w-]{10,}$/.test(text)) return true;
  if (/[-_]/.test(text)) {
    if (text.split(/[-_]/).some(part => hex.test(part) || longPart.test(part) && highEntropy(part))) return true;
    if (/^[a-z0-9]{1,16}(?:[-_][a-z0-9]{1,16})+$/i.test(text)) return false;
  } else if (phrase && longPart.test(text)) return highEntropy(text);
  return /^[\w+/=-]{24,}$/.test(text) && highEntropy(text);
}

const placeholder = /^(?:\$?\{[A-Za-z_]\w*\}|\{\{[A-Za-z_]\w*\}\})$/;
const bearer = /\b(?:basic|bearer)\s+\S+/i;
function queryDecode(raw) {
  try { return decodeURIComponent(raw.replaceAll('+', ' ')); } catch { return raw; }
}
function sensitiveQuery(text) {
  for (const match of text.matchAll(/[?&]([^?&=#;"\s:]+)(?:\s*[:=]([^?&#;"\s]*))?/g)) {
    const key = queryDecode(match[1]), raw = match[2] ?? '', value = queryDecode(raw);
    if (placeholder.test(value) && text[match.index + match[0].length] !== '?') continue;
    if (/^(token|access_token|refresh_token|id_token|api[_-]?key|key|password|passwd|secret|client_secret|signature|sign|sig|auth|authorization|cookie|session|expires?|exp|x-(amz|oss)-(signature|credential|security-token)|ossaccesskeyid|awsaccesskeyid|key-pair-id|policy)$/i.test(key) ||
        value && cookie(key) || bearer.test(value)) return true;
    if (!value.includes(' ')) {
      if (opaque(value)) return true;
      continue;
    }
    let possible = /[+/=]/.test(value) || !value.trim().includes(' ');
    for (const word of value.split(' ')) {
      if (opaque(word, true)) return true;
      if (word.length >= 8 && !/^(?!.*(?:[a-z][A-Z]){4})[A-Za-z]{1,24}[0-9]{0,4}$/.test(word) &&
          (word.length > 20 || (word.match(/[a-z0-9][A-Z]|[a-zA-Z][0-9]+[a-zA-Z]/g) ?? []).length >= 2)) possible = true;
    }
    if (possible && raw.includes('+') && opaque(queryDecode(raw.replaceAll('+', '%2B')))) return true;
  }
  return false;
}

function cookieAssignment(text) {
  let custom = false;
  const spans = text.matchAll(/\?[^#;"\s]*/g);
  let span = spans.next().value;
  for (const m of text.matchAll(/(?<![\w.!#$%*+^\x60|~-])([\w.!#$%*+^\x60|~-]+)["']?\s*([=:])\s*/g)) {
    const known = cookie(m[1]);
    if (!known && (custom || m[2] !== '=' || /^(path|domain|samesite|max-age|expires)$/i.test(m[1]))) continue;
    while (span && span.index + span[0].length <= m.index) span = spans.next().value;
    const inQuery = span && span.index < m.index && /[?&]/.test(text[m.index - 1]);
    const data = (inQuery ? /^"?([^;"\s&#]+)/ : /^"?([^;"\s]+)/).exec(text.slice(m.index + m[0].length));
    if (!data || placeholder.test(decode(data[1]))) continue;
    if (known) return true;
    custom = true;
  }
  if (!custom) return false;
  const attributes = new Set();
  for (const m of text.matchAll(/;\s*(?:(path|domain|samesite|max-age|expires)\s*=|(secure|httponly)(?=\s*(?:;|$|["',])))/gi))
    attributes.add((m[1] ?? m[2]).toLowerCase());
  return attributes.size >= 2;
}

function secretText(text) {
  for (const m of text.matchAll(/(?:^|[\[{:,])\s*["']([\w.% -]{1,128})["'](?=\s*[,}\]:])/g))
    if (cookie(m[1])) return true;
  return !/[=:]/.test(text) && cookie(text) || cookieAssignment(text) ||
    /-----BEGIN [A-Z ]*PRIVATE KEY-----|\beyJ[\w-]+\.[\w-]+\.[\w-]+|:\/\/[^/\s@]+@/.test(text) ||
    /["'](?:authorization|password|passwd|secret|client[_-]?secret|access[_-]?token|token|api[_-]?key)["']\s*:\s*["']?[^"'\s,}]/i.test(text) ||
    sensitiveQuery(text) || bearer.test(text) ||
    /(?:^|;\s*)(?:token|auth|authorization|password|passwd|secret)\s*=|(?:^|[;\s])(?:token|auth|password|secret|api[_-]?key|authorization)\s*[:=]\s*\S/i.test(text);
}
const credentials = text => text.includes('%') && secretText(decode(text)) || secretText(text);

export function publicAddress(address) {
  if (address.includes(':')) {
    let host;
    try { host = new URL('http://[' + address + ']').hostname.slice(1, -1); }
    catch { return false; }
    return /^2[0-9a-f]{3}:|^3[0-9a-f]{3}:/.test(host) &&
      !/^(?:2002:|2001:(?::|db8:|2:|[12][0-9a-f]:)|3fff:)/.test(host);
  }
  const parts = address.split('.');
  if (parts.length !== 4 || parts.some(n => !/^(?:0|[1-9]\d{0,2})$/.test(n) || +n > 255)) return false;
  const [a, b, c] = parts.map(Number);
  return !(a === 0 || a === 10 || a === 127 || a >= 224 || a === 169 && b === 254 ||
    a === 172 && b >= 16 && b <= 31 || a === 100 && b >= 64 && b <= 127 ||
    a === 192 && (b === 168 || b === 0 && [0, 2].includes(c) || b === 88 && c === 99) ||
    a === 198 && ([18, 19].includes(b) || b === 51 && c === 100) || a === 203 && b === 0 && c === 113);
}

export function urlError(raw, base) {
  if (typeof raw !== 'string' || !raw || raw.length > 4096 || /[\x00-\x20\x7f\\<>"]/.test(raw) ||
      /^(?:[a-z][\w+.-]*:(?!\/\/)|(?:https?:)?\/\/\/)/i.test(raw)) return 'unsafe_url';
  let url;
  try { url = new URL(raw, base); } catch { return 'unsafe_url'; }
  const host = url.hostname;
  const authority = /^(?:https?:)?\/\/([^/?#]*)/i.exec(raw)?.[1];
  if (!/^https?:$/.test(url.protocol) || url.port === '0' || !host || host.endsWith('.') ||
      /(?:^|\.)(?:localhost|local|internal|localdomain|lan)$/i.test(host) ||
      authority !== undefined && (!authority || /[%{}]/.test(authority))) return 'unsafe_url';
  if (url.username || url.password || authority?.includes('@')) return 'secret_field';
  if (/^[\d.]+$/.test(host)) {
    if (!publicAddress(host) || authority && authority.split(':')[0] !== host) return 'unsafe_url';
  } else if (host.startsWith('[')) {
    if (!publicAddress(host.slice(1, -1))) return 'unsafe_url';
  } else if (!host.includes('.') || host.split('.').some(part => !/^[a-z0-9-]{1,63}$/i.test(part))) return 'unsafe_url';
  for (const [key, value] of url.searchParams) {
    if (secret(key) || opaque(value) || credentials(value) ||
        /^(?:sig|sign|expires?|exp|policy|x-amz-credential|x-oss-credential|ossaccesskeyid|awsaccesskeyid|key-pair-id)$/i.test(key))
      return 'secret_field';
    if (script(key)) return 'dangerous_field';
  }
}

// DeclarativeHeaders in the desktop stream_rules domain owns this policy.
const standard = new Set(['accept', 'accept-language', 'content-type', 'user-agent']);
const controls = /[\x00-\x1f\x7f-\x9f\\]/;
const headerName = /^[a-z0-9]+(?:-[a-z0-9]+)*$/i;
const controlNames = new Set(('host range if-range content-range expect content-length transfer-encoding connection ' +
  'proxy-connection upgrade te trailer keep-alive cookie set-cookie authorization proxy-authorization proxy-authenticate ' +
  'www-authenticate apikey api-key x-api-key forwarded via x-real-ip client-ip true-client-ip cf-connecting-ip ' +
  'x-original-url x-rewrite-url x-http-method-override').split(' ').map(keyId));

const headerSecret = key => secret(key) ||
  /auth|apikey|accesskey|password|passwd|secret|credential|token|bearer|session|cookie|signature|jwt|csrf|xsrf|privatekey|passphrase|passcode/.test(keyId(key)) ||
  /(^|[-_])(sid|pwd|sig|sign|key)($|[-_])/i.test(key);

export function forbiddenHeader(name) {
  const compact = keyId(name), bare = compact.replace(/^x/, '');
  return headerSecret(name) || controlNames.has(compact) || controlNames.has(bare) ||
    /^(x-)?sec-/i.test(name) || /^(proxy|forwarded)/.test(bare) ||
    /^x(origin|referer|realip|originalurl|rewriteurl|httpmethodoverride|methodoverride|httpmethod|urlscheme)$/.test(compact);
}

function secretHeaderValue(text) {
  if (credentials(text) || /\b(digest|negotiate|ntlm|oauth|token|apikey|bearer|basic)\s+\S+/i.test(text) ||
      headerName.test(text) && headerSecret(text)) return true;
  for (const m of text.matchAll(/([\w.-]+)\s*[:=]/g)) if (headerSecret(m[1])) return true;
  return (text.match(/[\w+=/-]{16,}/g) ?? []).some(word => opaque(word, true));
}

function validateHeader(key, value) {
  if (key.length > 64 || !headerName.test(key)) return 'invalid_header';
  if (headerSecret(key)) return 'secret_field';
  if (forbiddenHeader(key)) return 'forbidden_header';
  if (script(key)) return 'dangerous_field';
  if (value.length > 512 || !value.trim() ||
      /^x-bangumi-app$/i.test(key) && !/^[\w.-]{1,64}$/.test(value)) return 'invalid_header';
  for (let round = 0; ; round++) {
    if (controls.test(value)) return 'invalid_header';
    if (secretHeaderValue(value)) return 'secret_field';
    if (dangerous(value)) return 'dangerous_value';
    if (!value.includes('%')) return null;
    if (round === 3 || /[^\x00-\x7f]/.test(value)) return 'invalid_header';
    try { value = decodeURIComponent(value); } catch { return 'invalid_header'; }
  }
}

function safeBase(raw) {
  if (typeof raw !== 'string' || raw.length > 4096 || controls.test(raw) || raw.includes('#')) return;
  let url;
  try { url = new URL(raw.trim()); } catch { return; }
  if (!/^https?:\/\//i.test(raw.trim()) || url.href.length > 4096 || url.port === '0' || url.username || url.password ||
      !url.hostname.includes('.') || /^[\d.]+$/.test(url.hostname) || /(?:\.localhost|\.local|\.internal|\.)$/.test(url.hostname) ||
      credentials(url.href) || [...url.searchParams.keys()].some(secret)) return;
  let text = url.href;
  for (let i = 0; i < 8; i++) {
    if (/(?:password|passwd|token|cookies?|secret|api[-_]?key|authorization|credential|auth|signature|sig|sessionid)\s*[:=/]|\b(?:basic|bearer)\s+|[\x00-\x1f\x7f\\]|:\/\/[^/\s]*@/i.test(text)) return;
    if (!/%[\da-f]{2}/i.test(text)) return url;
    try { text = decodeURIComponent(text); } catch { return; }
  }
}

function sameOrigin(value, base, expanded) {
  if (base?.protocol !== 'https:') return false;
  let raw = expanded ? value : value.replace(/^\{(?:baseUrl|baseURL)\}(?=\/|$)/, () => base.href);
  if (!/^https:\/\/[a-z0-9.-]+(?::[0-9]+)?(?:\/|$)/i.test(raw) ||
      /[\s?#\\]|%(?:25|2f|5c|3f|23|2e|7b|7d|40)/i.test(raw)) return false;
  if (!expanded) raw = raw.replace(/\{\s*[A-Za-z_]\w*\s*\}/g, 'v');
  return !/[{}]/.test(raw) && safeBase(raw)?.origin === base.origin;
}

function headerFailure(raw, base, expanded) {
  if (!record(raw)) return { code: 'invalid_header' };
  if (Object.keys(raw).length > 24) return { code: 'too_many_headers' };
  const seen = new Set();
  for (const [key, value] of Object.entries(raw)) {
    const lower = key.toLowerCase();
    if (typeof value !== 'string' || seen.has(lower)) return { key, code: 'invalid_header' };
    seen.add(lower);
    const code = validateHeader(key, value);
    if (code) return { key, code };
    if (standard.has(lower)) continue;
    if (lower === 'referer') {
      if (!sameOrigin(value, base, expanded)) return { key, code: 'unsafe_referer' };
    } else if (!lower.startsWith('x-') || !base) return { key, code: 'header_not_allowed' };
  }
}

export function headerRejectionCode(raw, ruleBase, expanded = false) {
  return headerFailure(raw, safeBase(ruleBase), expanded)?.code ?? null;
}

// StreamRuleSafety only exempts tokenPath/signatureField when parseFieldPlan
// accepts the entire API path. Never exempt arbitrary filter expressions.
const integer = value => /^-?\d+$/.test(value) && +value >= -2147483648 && +value <= 2147483647;
function bracketCost(text) {
  if (!text || text === '*' || /^[a-zA-Z_$][\w$-]*$/.test(text) || integer(text) ||
      /^(?:'[^']+'|"[^"]+")$/.test(text)) return 1;
  const filter = /^\?\(\s*@\.[a-zA-Z_][\w-]*\s*==\s*('[^'\\]*'|"[^"\\]*"|true|false|null|-?\d+(?:\.\d+)?)\s*\)$/.exec(text);
  if (filter) {
    if (filter[1].startsWith("'")) return 4;
    try {
      const literal = JSON.parse(filter[1]);
      return typeof literal === 'number' && !Number.isFinite(literal) ? 0 : 4;
    } catch { return 0; }
  }
  const parts = text.split(':');
  return parts.length >= 2 && parts.length <= 3 && parts.every(p => !p || integer(p)) &&
    (!parts[2] || +parts[2] !== 0) ? 4 : 0;
}

export function validJsonPath(raw) {
  const list = Array.isArray(raw) ? raw : [raw];
  if (!list.length || list.length > 4 || !list.every(item => typeof item === 'string' && item.trim()) || list.join('').length > 512) return false;
  let steps = 0, descents = 0, nodes = list.length;
  for (const item of list) {
    const text = item.trim();
    let i = text.startsWith('$') ? 1 : 0;
    while (i < text.length) {
      if (++steps > 64) return false;
      if (text[i] === '[') {
        const end = text.indexOf(']', i + 1);
        if (end < 0) return false;
        const cost = bracketCost(text.slice(i + 1, end).trim());
        if (!cost) return false;
        nodes += cost;
        i = end + 1;
      } else {
        const recursive = text.startsWith('..', i);
        if (recursive && ++descents > 2) return false;
        if (text[i] === '.') i += recursive ? 2 : 1;
        else if (i !== 0) return false;
        const start = i;
        while (i < text.length && !'.['.includes(text[i])) i++;
        const key = text.slice(start, i);
        if (!(recursive && key === '*') && !/^[\w$-]+$/.test(key)) return false;
        nodes++;
      }
      if (nodes > 128) return false;
    }
  }
  return true;
}

export function childPath(path, key) {
  return /^[\w-]+$/.test(key) ? path + '.' + key : path + '[' + JSON.stringify(key) + ']';
}

export function scanSafety(input, _base, report, newer) {
  let nodes = 0;
  function reject(code, path) {
    report(code, path, ({
      secret_field: 'Remove credentials and session data at the source.',
      invalid_field: 'Check field types and length limits.',
      too_many_headers: 'Use at most 24 headers.',
      header_not_allowed: 'Use a standard header or a business header with a safe rule origin.',
      dangerous_value: 'Remove executable content.',
      dangerous_field: 'Use declarative fields only. Remove executable content.',
      auth_required: 'Use a public endpoint that requires no login.',
      unsafe_url: 'Use a canonical public HTTP(S) address without user info.',
      invalid_header: 'Use a safe header name and a single line value (1–512 characters).',
      forbidden_header: 'Remove transport, forwarding or unapproved headers.',
      unsafe_referer: 'Use a fixed, same-origin Referer without query or fragment.',
      payload_too_large: 'Reduce nesting, field lengths or document size.',
    })[code], 'error', true);
  }
  function headers(raw, base, path, root = false) {
    const failure = headerFailure(raw, base, false);
    if (failure) {
      const key = failure.key;
      return reject(failure.code, root || !key ? path : childPath(path, credentials(key) ? 'redacted' : key));
    }
    if (!root) for (const key of Object.keys(raw)) {
      if (!/^(accept|accept-language|content-type)$/i.test(key))
        report('header_not_allowed', childPath(path, key), 'Requires v1.1.7 header storage.', newer ? 'warning' : 'error');
    }
  }
  function visit(value, path, depth, parent = '', context = {}) {
    let { base, header = false, request = false, selectors = false, bodyDepth = 0, payload = false } = context;
    if (++nodes > 10000 || depth > 40 || bodyDepth > 16) return reject('payload_too_large', path);
    if (typeof value === 'string') {
      if (value.length > 65536) return reject('invalid_field', path);
      if (dangerous(value)) reject('dangerous_value', path);
      const label = !header && !request && ['name', 'description', 'author'].includes(parent) &&
        /^(cookie|authentication) +(bearer|basic) +(password|cookie|authentication)$/i.test(value);
      if (!label && credentials(value)) reject('secret_field', path);
      if (!header && (/^https?:\/\//i.test(value.trim()) ||
          /^(searchurl|chapterurl|endpoint|episodeurltemplate)$/i.test(parent) && /^\/\//.test(value))) {
        const error = urlError(value.trim().replace(/\{\{\s*(\w+)\s*\}\}/g, '{$1}'), value.startsWith('//') ? base : undefined);
        if (error) reject(error, path);
      }
      const text = value.trim();
      if (text.startsWith('{') && text.endsWith('}') || text.startsWith('[') && text.endsWith(']')) {
        let nested;
        try { nested = JSON.parse(text); } catch { return; }
        visit(nested, path, depth + 1, parent, { header, request, bodyDepth, payload });
      }
      return;
    }
    if (Array.isArray(value)) {
      const row = depth === 0 || parent === 'rules' || parent === 'history';
      if (value.length === 2 && typeof value[0] === 'string' && secret(value[0])) reject('secret_field', path);
      for (let i = 0; i < value.length && nodes <= 10000; i++)
        visit(value[i], path + '[' + i + ']', depth + 1, row ? 'rules' : '',
          { base: row ? undefined : base, header, request, bodyDepth: bodyDepth && bodyDepth + 1, payload });
      return;
    }
    if (!record(value)) return;
    const ruleRoot = !header && (depth === 0 || ['rule', 'document', 'rules', 'history'].includes(parent));
    if (ruleRoot) base = safeBase([value.baseUrl, value.baseURL, value.base_url].find(v => typeof v === 'string' && v.trim()));
    const keys = Object.keys(value);
    const fields = Object.fromEntries(keys.map(k => [keyId(k), value[k]]));
    const label = fields.name ?? fields.key ?? fields.header;
    if (typeof label === 'string' && label.trim() && fields.value != null && fields.value !== '' && (secret(label.trim()) ||
        ['path', 'domain', 'httponly', 'samesite', 'secure', 'expires', 'maxage', 'partitioned'].some(k => Object.hasOwn(fields, k))))
      reject('secret_field', path);
    for (const key of keys) {
      if (nodes > 10000) break;
      if (key.length > 128) { reject('invalid_field', path); break; }
      const item = value[key], id = keyId(key), lower = key.toLowerCase();
      const at = childPath(path, credentials(key) ? 'redacted' : key);
      if (credentials(key)) reject('secret_field', at);
      const body = id === 'body' || id === 'data';
      const neutral = !header && !request;
      const disabled = neutral && key === 'auth' &&
        (item === null || record(item) && item.enabled === false && Object.keys(item).length === 1);
      const selector = neutral && selectors && (key === 'tokenPath' || key === 'signatureField') &&
        typeof item === 'string' && validJsonPath(item);
      if (depth === 1 && parent === 'antiCrawlerConfig' && key === 'captchaScript') {
        if (item === '') continue;
        reject(typeof item === 'string' && dangerous(item) ? 'dangerous_value' : 'dangerous_field', at);
      } else if (script(key) || id === 'captchascript') reject('dangerous_field', at);
      if (neutral && (key === 'auth' && (item === true || item?.enabled === true) ||
          /^(requiresauth|authrequired|requireslogin|loginrequired|login|refreshcredentials)$/.test(id) &&
          (item === true || record(item)))) reject('auth_required', at);
      else if (!disabled && !selector && (secret(key) || request && /^(username|sid|pwd|credential|passphrase)$/.test(id)))
        reject('secret_field', at);
      const map = /^(headers?|requestheaders?|httpheaders?|xheaders)$/.test(id);
      if (map) headers(item, base, at);
      const defaultName = lower.replaceAll('_', '');
      const common = ruleRoot && (defaultName === 'referer' || defaultName === 'useragent');
      if (common && item != null && item !== '') headers({ [defaultName === 'referer' ? 'Referer' : 'User-Agent']: item }, base, at, true);
      const inner = neutral && key === 'rule' && !payload && (parent === '' && depth === 0 ||
        ['document', 'rule'].includes(parent) && value.schema === 'vela.stream_rule.v1');
      visit(item, at, inner ? 0 : depth + 1, key, {
        base: ['rule', 'rules', 'document', 'history'].includes(lower) ? undefined : base,
        header: header || map, request: request || /^(auth|login|credentials|body|data|query)$/.test(lower),
        selectors: depth === 0 && ['searchApiConfig', 'chapterApiConfig', 'playApiConfig', 'playApi'].includes(key) ||
          selectors && ['response', 'play'].includes(key),
        bodyDepth: bodyDepth ? bodyDepth + 1 : Number(body), payload: payload || inner,
      });
      if (body && !bodyDepth && typeof item === 'string' && Buffer.byteLength(item) > 65536) reject('payload_too_large', at);
    }
  }
  visit(input, '$', 0);
}
