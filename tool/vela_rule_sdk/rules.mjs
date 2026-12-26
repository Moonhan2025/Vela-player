import { inspectXPath } from './xpath.mjs';
import { validJsonPath, scanSafety, childPath, record, urlError } from './safety.mjs';
import { validateTemplates } from './templates.mjs';

const canonical = ('id name title version tags enabled baseUrl searchURL searchList searchName searchResult ' +
  'searchMode searchApiConfig playMode playApiConfig playApi apiLevel useLegacyParser useWebview ' +
  'chapterRoadName adBlocker chapterMode chapterURL chapterRoads chapterResult chapterApiConfig usePost ' +
  'deprecated multiSources userAgent referer').split(' ');
const aliases = new Map(canonical.map(key => [key.toLowerCase(), key]));
for (const [old, key] of Object.entries({
  searchlink: 'searchResult', chapterlist: 'chapterRoads', chapterroadsname: 'chapterRoadName',
  mulisources: 'multiSources', roadname: 'chapterRoadName',
})) aliases.set(old, key);

const lower = value => typeof value === 'object' && value !== null ? 'invalid' : String(value ?? '').trim().toLowerCase();
const on = value => ['1', 'true'].includes(lower(value));
const filled = value => typeof value === 'string' && value.trim() !== '';
const pick = (map, keys) => keys.find(k => map?.[k] != null && map[k] !== '');
const flatKeys = canonical.filter(k => /^(?:search|chapter)/.test(k) && !['chapterRoadName', 'chapterURL'].includes(k));
const paths = ['urlPath', 'playUrlPath', 'mediaUrlPath', 'videoUrlPath', 'jsonPath', 'resultPath', 'path'];

export function inspectRule(document, { newer = false, rewrite = false, strip = false } = {}) {
  const diagnostics = [], changes = [];
  const seen = new Set();
  function report(code, path, suggestion, severity = 'error', security = false) {
    const key = JSON.stringify([path, code, suggestion]);
    if (seen.has(key)) return;
    seen.add(key);
    diagnostics.push({ severity, code, path, suggestion, ...(security && { security }) });
  }
  const wrapped = record(document) && Object.hasOwn(document, 'rule');
  let raw = wrapped ? document.rule : document;
  const root = wrapped ? '$.rule' : '$';
  const result = () => {
    const errors = diagnostics.some(d => d.severity === 'error');
    const blocked = diagnostics.some(d => d.security || ['invalid_rule', 'alias_conflict'].includes(d.code));
    const compatLevel = errors ? 'incompatible' : diagnostics.some(d =>
      ['header_not_allowed', 'hyphen_template_variable', 'css_xpath', 'implicit_episode_page', 'combined_play_api'].includes(d.code)) ? 'v1.1.7' : 'v1.1.6';
    return { diagnostics, changes, blocked, compatLevel };
  };
  if (!record(raw)) {
    scanSafety(document, undefined, report, newer);
    report('invalid_rule', root, 'Provide a JSON rule object.');
    return result();
  }
  const rule = Object.create(null), origins = new Map();
  const at = key => childPath(root, origins.get(key) ?? key);
  // Do not normalize, drop fields or rewrite anything until the entire envelope passes.
  const baseKey = Object.keys(raw).find(k => lower(k).replaceAll('_', '') === 'baseurl');
  const base = baseKey === undefined ? undefined : raw[baseKey] ?? undefined;
  scanSafety(document, base, report, newer);
  if (diagnostics.some(d => d.security)) return result();
  if (rewrite) raw = structuredClone(raw);
  for (const [key, value] of Object.entries(raw)) {
    const name = aliases.get(key.toLowerCase().replaceAll('_', '')) ?? key;
    if (Object.hasOwn(rule, name) && JSON.stringify(rule[name]) !== JSON.stringify(value)) {
      report('alias_conflict', childPath(root, key), 'Resolve conflicting values for ' + name + '.');
      continue;
    }
    if (name !== key) changes.push({ path: childPath(root, key), rename: name });
    origins.set(name, key);
    rule[name] = value;
  }
  for (const key of ['searchMode', 'chapterMode', 'playMode']) {
    if (typeof rule[key] === 'string' && rule[key] !== lower(rule[key])) {
      changes.push({ path: at(key), normalize: 'lowercase' });
      rule[key] = lower(rule[key]);
    }
  }
  if (strip && Object.hasOwn(rule, 'deprecated')) {
    changes.push({ path: at('deprecated'), remove: true });
    delete rule.deprecated;
  }
  if (on(rule.deprecated)) report('deprecated', at('deprecated'), 'Confirm the rule is still maintained.');
  const name = rule.name ?? rule.title;
  if (!filled(name) || name.trim().length > 128) report('invalid_name', at('name'), 'Supply a name of 1–128 characters.');
  if (rule.version != null && (!['string', 'number'].includes(typeof rule.version) ||
      !String(rule.version).trim() || String(rule.version).length > 64))
    report('invalid_version', at('version'), 'Use a short release label.');
  if (base !== undefined && urlError(base)) {
    report('unsafe_url', at('baseUrl'), 'Use a public absolute base URL.', 'error', true);
    return result();
  }
  for (const key of ['api', 'apiLevel']) if (rule[key] != null && !/^[1-9]\d?$/.test(lower(rule[key])))
    report('invalid_api_level', at(key), 'Use an integer from 1 to 99.');
  for (const key of ['usePost', 'useLegacyParser', 'useWebview', 'enabled', 'deprecated', 'multiSources', 'antiCrawlerEnabled', 'useNativePlayer']) {
    if (rule[key] != null && !['true', 'false', '1', '0', ''].includes(lower(rule[key])))
      report('invalid_field', at(key), 'Use a boolean switch.');
  }
  function protocol(value, path) {
    if (!record(value) && !Array.isArray(value)) return;
    for (const [key, v] of Object.entries(value)) {
      const p = Array.isArray(value) ? path + '[' + key + ']' : childPath(path, key);
      if (/^protobuf(?:http)?$/i.test(key) || /(?:mode|protocol|format|type|transport|parser|encoding)$/i.test(key) &&
          typeof v === 'string' && /^(?:application\/(?:x-)?)?protobuf(?:http)?$/i.test(v.trim()))
        report('unsupported_protocol', p, 'protobuf / protobufHttp requires a separate adapter. Use declarative JSON or XPath.');
      protocol(v, p);
    }
  }
  protocol(raw, root);
  for (const key of ['charset', 'requestCharset']) if (rule[key] && !/^utf-?8$/.test(lower(rule[key])))
    report('unsupported_charset', at(key), 'Use UTF-8.');
  const templates = validateTemplates(report, base, newer);
  // Each declaration was checked during traversal. The effective request also
  // has a 24-name limit after case-insensitive overrides (compiler_support).
  const defaults = { ...(rule.referer && { Referer: rule.referer }),
    ...(rule.userAgent && { 'User-Agent': rule.userAgent }) };
  function checkMerged(path, maps, rejectConflicts = false) {
    const names = new Map();
    for (const fields of maps) {
      for (const [key, value] of Object.entries(fields ?? {})) {
        const lower = key.toLowerCase();
        if (rejectConflicts && names.has(lower) && names.get(lower) !== value)
          report('invalid_play_api', path, 'Resolve conflicting play headers.', 'error', true);
        names.set(lower, value);
      }
      if (names.size > 24) report('too_many_headers', path, 'Use at most 24 effective headers.', 'error', true);
    }
  }
  function selector(obj, key, path, api = false) {
    const value = obj?.[key];
    if (value == null || value === '') return report('missing_selector', path, 'Provide this required selector.');
    if (api) {
      if (!validJsonPath(value)) report('unsupported_selector', path, 'Use a bounded JSON path or up to four alternatives.');
      return;
    }
    const parsed = inspectXPath(value, rewrite);
    if (parsed.error) return report(parsed.error, path, 'Check XPath syntax and the length, depth and step limits.');
    if (parsed.output !== value) {
      obj[key] = parsed.output;
      changes.push({ path, rewrite: parsed.comparisons.filter(c => c.replacement).map(c => c.op) });
    }
    for (const c of parsed.comparisons) {
      if (rewrite && c.replacement) continue;
      if (c.op === '$=') {
        report('css_xpath', path, '$= at offset ' + c.start + ' requires v1.1.7. Preserve native suffix semantics.',
          newer ? 'warning' : 'error');
        continue;
      }
      report('css_xpath', path, c.op + ' at offset ' + c.start + (c.replacement ?
        ' is CSS syntax. Use --rewrite-css-xpath.' : ' needs manual XPath conversion.'),
        newer ? 'warning' : 'error');
    }
  }
  let search;
  function request(obj, path, stage, api, extra = [], legacy = false, suppliedUrlPath) {
    if (!record(obj)) return report('missing_field', path, 'Provide a request object.');
    const key = pick(obj, legacy ? ['url', 'requestUrl', 'endpoint', 'api', 'path'] : ['url']) ?? 'url';
    const url = obj[key];
    const urlPath = suppliedUrlPath ?? path + '.' + key;
    if (!filled(url)) report('missing_request_url', urlPath, 'Provide the stage request URL.');
    else templates(url, urlPath, stage, true, extra);
    const method = lower(obj.method ?? 'GET').toUpperCase();
    for (const k of ['charset', 'requestCharset']) if (obj[k] && !/^utf-?8$/.test(lower(obj[k])))
      report('unsupported_charset', path + '.' + k, 'Use UTF-8.');
    for (const k of ['bodyType', 'contentType']) if (obj[k] != null) {
      const [type, ...parameters] = lower(obj[k]).split(';').map(v => v.trim());
      if (!['', 'application/json', 'json', 'none', 'text', 'raw', 'text/plain', 'multipart/form-data',
        'form', 'urlencoded', 'form-urlencoded', 'application/x-www-form-urlencoded'].includes(type))
        report('unsupported_body_type', path + '.' + k, 'Use JSON, form, multipart, text or none.');
      if (parameters.some(v => !/^charset\s*=\s*(?:utf-?8|"utf-?8")$/.test(v)))
        report('unsupported_charset', path + '.' + k, 'Use UTF-8.');
    }
    if (!['GET', 'POST'].includes(method)) report('unsupported_request_method', path + '.method', 'Use GET or POST.');
    for (const k of ['body', 'data']) if (obj[k] != null && Buffer.byteLength(
      typeof obj[k] === 'string' ? obj[k] : JSON.stringify(obj[k])) > 65536)
      report('body_too_large', path + '.' + k, 'Reduce the request body to 64 KiB.');
    if (obj.query != null && (!record(obj.query) || Object.keys(obj.query).length > 32 ||
        Object.entries(obj.query).some(([k, v]) => !/^[\w.-]{1,64}$/.test(k) || !['string', 'number', 'boolean'].includes(typeof v))))
      report('invalid_field', path + '.query', 'Use up to 32 scalar query parameters.');
    for (const k of ['query', 'body', 'data', 'headers', 'template']) templates(obj[k], path + '.' + k, stage, false, extra);
    for (const k of ['body', 'data']) if (obj[k] != null && obj[k] !== '' && method === 'GET' && Object.keys(Object(obj[k])).length)
      report('body_requires_post', path + '.' + k, 'Remove the GET body or declare POST.');
    if (stage === 'search') search = { url, method, base, query: obj.query, api };
  }

  function apiStage(stage) {
    const key = stage + 'ApiConfig', config = rule[key], path = at(key);
    if (!record(config)) {
      report('missing_stage', path, 'Declare the API stage configuration.');
      return;
    }
    checkMerged(path + '.request.headers', [defaults, config.headers, config.request?.headers]);
    request(config.request, path + '.request', stage, true);
    templates(config.headers, path + '.headers', stage);
    const required = keys => keys.forEach(k => selector(config, k, path + '.' + k, true));
    if (stage === 'search') {
      required(['listPath', 'namePath', 'sourcePath']);
      if (config.sourceTemplate) templates(config.sourceTemplate, path + '.sourceTemplate', 'item', true);
      return;
    }
    const format = lower(config.format ?? 'nested');
    if (format === 'delimited') {
      report('delimited', path + '.format', 'Check roadEpisodesPath (vod_play_url) and all three separators.', 'info');
      required(['roadNamesPath', 'roadEpisodesPath']);
      for (const k of ['roadSeparator', 'episodeSeparator', 'fieldSeparator']) {
        if (!filled(config[k]) || config[k].length > 16) report('invalid_separator', path + '.' + k, 'Use a separator of 1–16 characters.');
      }
    } else if (format === 'nested') {
      if (JSON.stringify(config).includes('vod_play_url'))
        report('delimited', path + '.format', 'For delimited vod_play_url use format=delimited and declare separators.', 'warning');
      required(['episodesPath', 'episodeNamePath']);
      if (config.roadNamePath || config.roadsPath) required(['roadsPath']);
      if (config.roadNamePath) required(['roadNamePath']);
      if (config.episodeIdPath || config.episodeUrlTemplate) required(['episodeIdPath']);
      if (config.episodeUrlPath) required(['episodeUrlPath']);
      if (config.episodeUrlTemplate) templates(config.episodeUrlTemplate, path + '.episodeUrlTemplate', 'episode', true);
      if (!config.episodeUrlPath && !config.episodeUrlTemplate && !config.episodePage && !config.play && rule.playMode !== 'api')
        report('missing_selector', path + '.episodeUrlPath', 'Provide an episode URL path, template or playback request.');
    } else report('unsupported_chapter_format', path + '.format', 'Use nested or delimited.');
  }
  function playback() {
    const chapter = rule.chapterApiConfig ?? {}, path = at('chapterApiConfig');
    const entries = [[chapter, 'episodePage', path + '.episodePage'], [chapter, 'play', path + '.play'],
      [rule, 'playApiConfig', at('playApiConfig')], [rule, 'playApi', at('playApi')]].filter(([o, k]) => Object.hasOwn(o, k));
    const page = chapter.episodePage, play = chapter.play;
    const params = play?.request?.query ?? {}, query = page?.query ?? {};
    const combined = newer && entries.length === 2 && record(page) && record(play) && record(play.request) &&
      !['steps', 'requests', 'url'].some(k => Object.hasOwn(play, k)) && (play.request.url ?? '') === '' &&
      Object.keys(page).every(k => ['url', 'query', 'headers'].includes(k)) && filled(page.url) && record(params) && record(query) &&
      Object.keys(query).every(k => !Object.hasOwn(params, k) || query[k] === params[k]);
    if (combined) report('combined_play_api', path + '.play', 'v1.1.7 combines a single endpoint with a response selector.', 'warning');
    else if (entries.length > 1) report('invalid_play_api', entries[1][2], 'Declare exactly one of episodePage, play, playApiConfig or playApi.');
    if (combined) {
      checkMerged(path + '.play', [page.headers, play.headers, play.request.headers], true);
      templates(page.headers, path + '.episodePage.headers', 'play');
    } else if (page != null) {
      checkMerged(path + '.episodePage.headers', [defaults, chapter.headers, chapter.request?.headers, page.headers]);
      request(page, path + '.episodePage', 'play', false);
    }
    if (chapter.play == null && rule.playMode !== 'api') {
      if (rule.playApiConfig || rule.playApi) report('invalid_play_api', at('playMode'), 'Set playMode to api.');
      if (newer && !page && lower(chapter.format) === 'delimited') {
        report('implicit_episode_page', path + '.format', 'v1.1.7 uses the selected chapter URL. For v1.1.6 specify episodePage.', 'warning');
        return true;
      }
      return !!(chapter.episodePage || chapter.episodeUrlPath || chapter.episodeUrlTemplate);
    }
    if (chapter.play != null && (!record(chapter.play) || rule.playMode != null && rule.playMode !== 'api'))
      report('invalid_play_api', path + '.play', 'Use one play object and API mode.');
    const config = chapter.play ?? rule.playApiConfig ?? rule.playApi;
    const p = chapter.play != null ? path + '.play' : at(rule.playApi ? 'playApi' : 'playApiConfig');
    const list = Array.isArray(config) ? config : config?.steps ?? config?.requests ?? [config];
    if (!Array.isArray(list) || !list.length || list.length > 6 || !list.every(record)) {
      report('invalid_play_api', p, 'Provide one to six playback request objects.');
      return false;
    }
    const extra = [];
    for (const [i, step] of list.entries()) {
      const prefix = list === config ? p + '[' + i + ']' : list[0] === config ? p :
        p + (config.steps ? '.steps[' : '.requests[') + i + ']';
      const req = combined ? { ...step.request, url: page.url, query: { ...query, ...params } } : step.request ?? step;
      const requestPath = prefix + (step.request ? '.request' : '');
      checkMerged(requestPath + '.headers', [defaults, combined ? page.headers : null, config.headers, step.headers, req.headers]);
      if (chapter.play && filled(req.url) && (/^(?:http:|\/\/)|#/i.test(req.url) || /^(?:@\w+|\{\{?\w+\}?\})$/.test(req.url)))
        report('unsafe_url', requestPath + '.url', 'Use a fixed HTTPS endpoint or same-origin relative path.', 'error', true);
      if (step.request) templates(step.headers, prefix + '.headers', 'play', false, extra);
      request(req, requestPath, 'play', true, extra, false, combined ? path + '.episodePage.url' : undefined);
      const last = i === list.length - 1;
      const source = [[step, prefix], [step.response, prefix + '.response'], [step.request, prefix + '.request'],
        ...(last ? [[config, p]] : [])].find(([o]) => pick(o, paths));
      if (source) {
        const key = pick(source[0], paths);
        selector(source[0], key, source[1] + '.' + key, true);
        extra.push('nextUrl');
      }
      const bindings = step.extract ?? step.response?.extract ?? step.variables ?? {};
      if (!source && (last || !Object.keys(bindings).length))
        report('missing_selector', prefix + '.urlPath', 'Declare a result URL path or intermediate extraction.');
      if (!last) {
        if (!record(bindings) || Object.keys(bindings).length > 16)
          report('invalid_play_api', prefix, 'Use up to 16 named extractions.');
        for (const key of Object.keys(bindings)) {
          selector(bindings, key, prefix + '.extract.' + key, true);
          extra.push(key);
        }
      }
    }
    return true;
  }

  function legacyStage(obj, path, stage) {
    if (!record(obj)) return report('missing_stage', path, 'Provide a stage object.');
    const response = obj.response ?? {};
    const type = lower(response.responseType ?? response.format ?? response.type ?? obj.responseType ?? obj.format ?? obj.type ?? rule.responseType ?? rule.format ?? 'xpath');
    const api = ['api', 'json', 'jsonpath'].includes(type);
    if (!api && !['xpath', 'html', 'xml', 'default'].includes(type))
      report('unsupported_response_format', path, 'Use XPath or JSON.');
    checkMerged(path + '.headers', [defaults, obj.request?.headers ?? obj.headers]);
    request(obj.request ?? obj, path + (obj.request ? '.request' : ''), stage, api, [], true);
    const fields = response.fields ?? obj.fields ?? {};
    const fp = path + (response.fields ? '.response.fields' : '.fields');
    const sources = [[response, path + '.response'], [obj, path]];
    function field(keys, list = false) {
      for (const [o, p] of list ? sources : [[fields, fp], ...sources]) {
        const key = pick(o, o === obj ? keys.filter(k => k !== 'url') : keys);
        if (!key) continue;
        selector(o, key, p + '.' + key, api);
        return;
      }
      report('missing_selector', path + '.' + keys[0], 'Declare the ' + keys[0] + ' selector.');
    }
    if (stage !== 'detail') {
      field(['list', 'items', 'results', 'chapterList'], true);
      field(stage === 'play' ? ['name', 'line', 'lineName', 'title'] : ['name', 'title']);
      field(['url', 'href', 'link', 'result', ...(stage === 'play' ? ['playUrl', 'src'] : [])]);
    } else if (!Object.keys(fields).length && ![obj, response].some(o => pick(o, ['name', 'title', 'href', 'cover', 'image', 'description'])))
      report('missing_selector', fp, 'Declare at least one detail selector.');
    for (const k of Object.keys(fields)) {
      if (stage === 'detail' || !['name', 'line', 'lineName', 'title', 'url', 'href', 'link', 'result', 'playUrl', 'src'].includes(k))
        selector(fields, k, childPath(fp, k), api);
    }
  }

  for (const key of ['userAgent', 'referer', 'headers']) templates(rule[key], at(key), 'search');
  if (flatKeys.some(k => Object.hasOwn(rule, k))) {
    if (rule.playMode != null && !['', 'xpath', 'webview', 'api'].includes(rule.playMode))
      report('unsupported_play_mode', at('playMode'), 'Use xpath, webview or api.');
    for (const stage of ['search', 'chapter']) {
      const mode = rule[stage + 'Mode'] ?? 'xpath';
      if (mode === 'api') { apiStage(stage); continue; }
      if (mode !== 'xpath') { report('unsupported_' + stage + '_mode', at(stage + 'Mode'), 'Use xpath or api.'); continue; }
      const keys = stage === 'search' ? ['searchList', 'searchName', 'searchResult'] : ['chapterRoads', 'chapterResult'];
      if (!keys.some(k => rule[k]) && !rule[stage + 'URL']) report('missing_stage', at(stage), 'Declare the ' + stage + ' stage.');
      for (const k of keys) selector(rule, k, at(k));
      if (stage === 'chapter' && rule.chapterRoadName) selector(rule, 'chapterRoadName', at('chapterRoadName'));
      const url = rule[stage + 'URL'];
      if (stage === 'search') {
        if (!filled(url)) report('missing_request_url', at('searchURL'), 'Declare searchURL.');
        search = { url, method: on(rule.usePost) ? 'POST' : 'GET', base, api: false };
      }
      if (url) templates(url, at(stage + 'URL'), stage, true);
    }
    const hasPlay = playback();
    if (rule.chapterMode === 'api' && !hasPlay || rule.chapterMode !== 'api' && (!rule.chapterRoads || !rule.chapterResult))
      report('notPlayableDeclaratively', at('chapterApiConfig'), 'Provide a chapter entry and an episode page or play request.');
  } else {
    const chapter = rule.chapter ?? rule.chapters ?? rule.detail?.chapter ?? rule.detail?.chapters;
    const play = rule.play ?? rule.detail?.play;
    legacyStage(rule.search, at('search'), 'search');
    if (rule.detail) legacyStage(rule.detail, at('detail'), 'detail');
    if (chapter) legacyStage(chapter, root + (rule.chapter || rule.chapters ? '.' : '.detail.') +
      (rule.chapter || !rule.chapters && rule.detail?.chapter ? 'chapter' : 'chapters'), 'chapter');
    else report('missing_stage', at('chapter'), 'Provide a chapter stage.');
    if (play) legacyStage(play, rule.play ? at('play') : at('detail') + '.play', 'play');
    if (!chapter || !play && !on(rule.useWebview))
      report('notPlayableDeclaratively', at('play'), 'Provide a play stage or a usable WebView chapter entry.');
  }
  const summary = result();
  if (summary.blocked) return summary;
  return { ...summary, search, rule, output: wrapped ? { ...document, rule } : rule };
}
