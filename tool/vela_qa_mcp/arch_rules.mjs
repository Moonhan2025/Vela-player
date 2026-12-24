import { pureData } from './arch_dart.mjs';

const ui = 'workspace_ui', catalog = 'catalog_metadata', stream = 'stream_engine';
const waves = ['W1','W2','W3','W4A','W4B','W5A','W5B','W6-a','W6-b','W6-c','W7'];
const waveIndex = w => waves.indexOf(w === 'W6' ? 'W6-c' : w);
const streamIndex = 'app/stream_play/index.dart';
const validation = 'storage/stream_repository/validation.dart';
const danmakuIndex = 'app/danmaku_session/index.dart';
const profileBackup = 'config/vela_profile_backup_service.dart';
// These configuration types live in the frozen host. A config manifest
// change alone must never expose a resolver, credential or HTTP client.
const configModels = new Map([
  ['quality/network_settings.dart', ['VelaNetworkSettings','VelaNetworkSettingsStore',
    'VelaProxyMode','StreamSourceNetworkRoute','StreamRuleProxyMode']],
  ['quality/windows_proxy_resolver.dart', ['DiagnosticProxyMode']],
]);
const configExport = e => e.from === 'config/index.dart' && e.directive === 'export' &&
  e.show.length && e.show.every(name => configModels.get(e.to)?.includes(name));
const playbackIndex = 'app/playback_orchestrator/index.dart';
// One exact import at the composition root, with the original UI edge gone.
const shellHostTransfers = new Map([
  ['playback/thumbnail_preview_service.dart', [playbackIndex, 'ui/vela_shell_page.dart', 'ThumbnailPreviewService', 'DefaultThumbnailPreviewService']],
  ['playback/win32_ime_guard.dart', [playbackIndex, 'ui/vela_shell_page.dart', 'PlatformImeGuard', 'Win32ImeGuard', 'NoopImeGuard']],
  ['playback/win32_plan_b_surface_host.dart', [playbackIndex, 'ui/empty_stage_home.dart', 'Win32PlanBSurfaceHost', 'FileDragHoverState']],
  ['playback/libmpv_thumbnail_worker.dart', [playbackIndex, 'ui/home_shelf_cover_coordinator.dart', 'LibmpvThumbnailFrameDecoder']],
  ['quality/windows_proxy_resolver.dart', ['config/index.dart', 'ui/control_center/network_settings_pane.dart', 'WindowsProxyResolver', 'ResolvedProxy', 'DiagnosticProxyMode']],
]);
function isShellHostTransfer(files, edge) {
  if (edge.directive !== 'import' || !shellHostTransfers.has(edge.to)) return false;
  const [owner, original, ...names] = shellHostTransfers.get(edge.to);
  return edge.from === owner && edge.uri === (owner === playbackIndex ? '../../' : '../') + edge.to &&
    JSON.stringify(edge.show) === JSON.stringify(names) &&
    !(files.get(original)?.edges ?? []).some(e => e.to === edge.to) &&
    files.get(owner).edges.filter(e => e.to === edge.to && !configExport(e)).length === 1;
}

// These imports are part of the frozen OSD library, independent of migration debt.
const osd = 'ui/playback_osd_overlay.dart';
const osdQuickBar = 'ui/osd/osd_danmaku_quick_bar.dart';
const osdImports = ['app/vela_player_controller.dart', 'danmaku/danmaku_style.dart',
  'danmaku/vela_danmaku_pipeline.dart', 'playback/thumbnail_preview_service.dart']
  .map(to => ({from:osd, to, directive:'import', uri:'../'+to, disposition:'frozen'}));
// Only these presentation values may pass through old workspace imports.
const chapterExports = new Map([
  ['ui/workspace/stream_local_binding.dart', ['StreamLocalBinding', 'StreamLocalPlaybackTarget']],
  ['ui/workspace/stream_discovery_binding.dart', ['StreamEpisodeCatalog', 'streamSubjectSeason',
    'streamSubjectYear', 'streamWorkChapterKey', 'resolveStreamSubject', 'StreamWorkLocalChaptersLoader']],
  ['ui/workspace/work_detail/models.dart', ['WorkChapterKind', 'WorkPlayRouteViewData',
    'WorkPlaySourceViewData', 'WorkChapterViewData', 'formatWorkTime']],
]);
const workspaceExport = edge => edge.directive === 'export' && edge.to === playbackIndex &&
  edge.show.length && edge.show.every(name => chapterExports.get(edge.from)?.includes(name));
const deferredDanmaku = new Set(['danmaku/danmu_api_sidecar_client.dart',
  'danmaku/vela_danmaku_pipeline.dart', 'danmaku/danmaku_layout_engine.dart']);
const coverTransport = new Set(['StreamRequestCancellation', 'Cancelled', 'redirectStatuses']);
const highRisk = new Set(['storage/sqlite_library_repository.dart', 'media/webview_media_sniffer.dart',
  'danmaku/danmu_api_sidecar_client.dart']);
const catalogTransport = new Set(['HttpHopClient', 'RequestContext', 'RequestPolicy', 'StreamAddressPolicy',
  'TransportFailure', 'StreamTransportHostPolicy', 'stripStreamSeasonBaseAlias']);
const denied = new Set(('openStreamPlayRequest resolveStream StreamResolveRequest StreamResolveResult ' +
  'StreamPlayRequest StreamOpenLifecycle StreamPlayHandoff StreamPlayOpenHandoff StreamPlayLeaseFactory ' +
  'LeaseOwnership StreamSessionBinding StreamTransport StreamAddressPolicy StreamRuleHttpClient StreamSessionCookieJar StreamRuleRoute ' +
  'MethodChannelWebViewSniffer StreamRuleResolver DanmakuSessionCoordinator DanmakuSessionFacade ' +
  'VelaDanmakuPipeline DanmuApiSidecarClient DanmuMatchService DanmuMatchRun DiskDanmakuBindingStore ' +
  'advanceSessionGeneration advanceBindingRevision advanceSourceRevision advanceArchiveEpoch ' +
  'DanmakuLayoutEngine DanmakuLayoutItem ' +
  'SqliteLibraryRepository VelaTestBridge Win32PlanBSurfaceHost LibmpvThumbnailFrameDecoder WindowsProxyResolver ResolvedProxy').split(' '));
const edgeKey = ({from, to, directive, uri}) => JSON.stringify([from, to, directive, uri]);

function knownExport(budget, edge) {
  return budget.legacyExports[edge.from]?.some(([uri, ...symbols]) =>
    uri === edge.uri && JSON.stringify(symbols) === JSON.stringify(edge.show));
}

export function checkSources(files, budget, summary, fail, warnings) {
  const { domainRules, allowedImports, barrels, uiAllowedBarrels, wave } = budget;
  const reached = w => waveIndex(wave) >= waveIndex(w);
  if (!waves.includes(wave)) fail('domainBoundaries', '', 'Unknown wave');
  const domains = summary.domains = {};
  const names = new Set();
  summary.orphans = summary.ambiguities = 0;
  for (const [file, info] of files) {
    const matches = domainRules.filter(r => r.kind === 'prefix' ? file.startsWith(r.pattern) : file === r.pattern);
    const priority = Math.min(...matches.map(r => r.priority));
    const choices = new Set(matches.filter(r => r.priority === priority).map(r => r.domain));
    if (!choices.size) {
      summary.orphans++;
      fail('domainBoundaries', file, 'Orphan source');
    } else if (choices.size !== 1 || names.has(file.toLowerCase())) {
      summary.ambiguities++;
      fail('domainBoundaries', file, 'Ambiguous path or domain');
    }
    names.add(file.toLowerCase());
    info.domain = [...choices][0];
    domains[info.domain] = (domains[info.domain] ?? 0) + 1;
  }

  checkSizes(files, budget, summary, fail, warnings);
  summary.uiLeakAllowlist = budget.uiLeakAllowlist;
  if (reached('W6-c') && budget.uiLeakAllowlist.length)
    fail('domainBoundaries', '', 'uiLeakAllowlist must be empty');
  const frozenUi = files.has(osd) || budget.fileBudgets[osd] ? osdImports : [];
  const history = new Map([...budget.legacyEdges, ...budget.hostImports, ...budget.uiLeakAllowlist,
    ...frozenUi].map(e => [edgeKey(e), e]));
  const enforced = new Set();
  for (const [path, entry] of Object.entries(barrels)) {
    if (entry.barrelEnforced || reached(entry.enforceAt)) {
      // P has independent storage, settings and update deadlines.
      enforced.add(entry.domain === 'persistence_config' ? path : entry.domain);
      if (!files.has(path)) fail('domainBoundaries', path, 'Missing enforced barrel');
    }
  }
  Object.assign(summary, { crossDomainDirectives: 0, uiCrossDomainImports: 0, uiBarrelImports: 0, uiHighRiskImports: 0,
    expandedDanmakuStorage: 0, frozen: 0, legacy: 0, migrate: 0, host: 0,
    danmakuExtensions: 0, reverseMigrations: {} });
  for (const [from, info] of files) {
    const source = info.domain;
    if (source === ui) {
      const limits = budget.uiCapabilities[from] ?? {};
      // A narrowed import names the type once without adding a runtime use.
      const uses = {};
      const body = info.words.replace(/\bimport show (?:MethodChannelWebViewSniffer|DanmuApiSidecarClient|VelaDanmakuPipeline) ;/g, '');
      for (const [name] of body.matchAll(/\b(?:MethodChannelWebViewSniffer|StreamSessionCookieJar|StreamRuleRoute \. restricted|openStreamPlayRequest|StreamPlayLeaseFactory|SqliteLibraryRepository|DanmuApiSidecarClient|VelaDanmakuPipeline|streamSessionBinding|HttpClient)\b/g)) {
        uses[name] = (uses[name] ?? 0) + 1;
        const frozenUse = from === osdQuickBar && name === 'VelaDanmakuPipeline' && uses[name] <= 4 &&
          budget.legacyParts.some(e => e.owner === osd && e.part === from);
        if (uses[name] > (limits[name] ?? 0) || (reached('W6-c') && !frozenUse))
          fail('domainBoundaries', from, 'UI capability: ' + name);
      }
    }
    for (const edge of info.edges) {
      const { to, directive, line, show, uri } = edge;
      if (directive.startsWith('part')) continue;
      const target = files.get(to)?.domain;
      const reject = reason => fail('domainBoundaries', from, reason, line, { to, directive, source, target });
      const owner = barrels[from], entry = barrels[to];
      const required = target === 'persistence_config'
        ? enforced.has(to.startsWith('storage/') ? 'storage/index.dart' :
          to.startsWith('update/') || to === 'app/release_update_check.dart' ? 'update/index.dart' : 'config/index.dart')
        : enforced.has(target);
      if (owner && directive === 'export') {
        const permit = owner.exports[to];
        if (!show.length || (target !== source && !configExport(edge)) || entry ||
            (Object.keys(owner.exports).length && (!permit || show.some(s => !permit.includes(s)))) ||
            (uiAllowedBarrels.includes(from) && show.some(s => denied.has(s)))) reject('Unauthorized barrel export');
      }
      if (to === undefined) {
        if (source === ui && uri.startsWith('package:http/') &&
            (from !== 'ui/workspace/stream_discovery_binding.dart' || reached('W2'))) reject('UI HTTP access');
        continue;
      }
      if (!target) { reject('Missing, invalid or escaping URI'); continue; }
      if (source !== target) {
        summary.crossDomainDirectives++;
        if (from.startsWith('ui/') && directive === 'import') {
          if (entry && uiAllowedBarrels.includes(to)) summary.uiBarrelImports++;
          else summary.uiCrossDomainImports++;
          if (highRisk.has(to)) summary.uiHighRiskImports++;
          else if (to.startsWith('danmaku/')) summary.danmakuExtensions++;
          if (highRisk.has(to) || to.startsWith('danmaku/')) summary.expandedDanmakuStorage++;
        }
        // Consume once: duplicating an existing directive is an expansion too.
        const old = history.get(edgeKey(edge));
        history.delete(edgeKey(edge));
        if (source === ui && !entry && reached('W6-c') &&
            !(frozenUi.includes(old) && !show.length)) reject('Unexpected direct UI edge');
        if (old) summary[old.disposition]++;
        if (old?.disposition === 'migrate' && !allowedImports[source]?.includes(target)) {
          const key = source + ' -> ' + target;
          summary.reverseMigrations[key] = (summary.reverseMigrations[key] ?? 0) + 1;
        }
        if (old?.disposition === 'migrate' && reached(old.removeBy)) reject('Expired migration');
        if (!old && !allowedImports[source]?.includes(target)) reject('Forbidden DAG direction');
        if (directive === 'export' && old && !knownExport(budget,edge)) reject('Changed historical export');
        if (entry) {
          // Keep each reverse storage edge restricted to its original consumer and type.
          const safety = old?.disposition === 'legacy' && from === validation && to === streamIndex &&
            directive === 'import' && show.length === 1 && show[0] === 'StreamRuleSafety';
          const schema = old?.disposition === 'legacy' && from === profileBackup && to === danmakuIndex &&
            directive === 'import' && show.length === 1 && show[0] === 'DiskDanmakuBindingStore';
          if ((!entry.allowedConsumers.includes(source) && !safety && !schema) || (source === ui && !uiAllowedBarrels.includes(to)))
            reject('Forbidden barrel consumer');
          if (source === ui && to === 'config/index.dart' &&
              files.get(to).edges.some(e => e.directive === 'export' && e.to?.startsWith('platform/') &&
                (!show.length || e.show.some(name => show.includes(name))))) reject('Platform adapter is not a UI capability');
          if (source === ui && to === 'update/index.dart' &&
              files.get(to).edges.some(e => e.directive === 'export' && e.show.includes('WindowsUpdateHandoff')) &&
              (!show.length || show.includes('WindowsUpdateHandoff'))) reject('Update handoff is not a UI capability');
          if (source === catalog && target === stream &&
              (!show.length || show.some(s => !catalogTransport.has(s) &&
                !(from === 'media/stream_cover_cache.dart' && coverTransport.has(s)))))
            reject('Catalog transport only');
        } else if (!configExport(edge) && (!old || (required && old.disposition === 'migrate'))) {
          const pendingSql = source === ui && directive === 'import' && !show.length &&
            to === 'storage/sqlite_library_repository.dart' && old?.reason === 'highRisk' &&
            old.disposition === 'migrate' && ['W5B','W6'].includes(old.removeBy);
          const deferred = source === ui && directive === 'import' &&
            old?.removeBy === 'W6' && show.length && JSON.stringify(old.show) === JSON.stringify(show) &&
            ((target === stream && (to === 'media/remote/auth/stream_transport.dart' || to === 'media/webview_media_sniffer.dart')) ||
              (target === 'danmaku_engine' && deferredDanmaku.has(to)));
          const pendingPlayback = source === ui && directive === 'import' && old?.removeBy === 'W6' &&
            old.reason === 'uiDirect' && old.disposition === 'migrate' && show.length === 1 &&
            old.show?.length === 1 && old.show[0] === show[0] &&
            ((from === 'ui/workspace/stream_repository/source_tabs.dart' &&
              to === 'app/stream_session_binding.dart' && show[0] === 'StreamSessionBinding') ||
             (from === 'ui/control_center/playback_settings_pane.dart' &&
              to === 'update/windows_update_handoff.dart' && show[0] === 'WindowsUpdateHandoff'));
          const pendingProbe = source === ui && directive === 'import' && old?.removeBy === 'W6' &&
            old.disposition === 'migrate' && old.reason === 'uiDirect' &&
            from === 'ui/shell/workspace_shell_coordinator.dart' && to === 'testing/vela_test_bridge.dart' &&
            show.join(',') === 'WorkspaceBridgeState,VelaTestBridge' && JSON.stringify(show) === JSON.stringify(old.show);
          if (!pendingSql && !deferred && !pendingPlayback && !pendingProbe && !isShellHostTransfer(files, edge))
            reject(required ? 'Barrel required' : 'New direct dependency');
        }
      }
      // An authorized entry only grants access to its own implementation. Walk
      // every export, including same-domain proxies and conditional branches.
      const seen = new Set();
      function visit(path, via = edge) {
        if (seen.has(path)) return;
        seen.add(path);
        for (const e of files.get(path)?.edges ?? []) {
          if (e.directive !== 'export' || !files.has(e.to)) continue;
          const next = files.get(e.to).domain;
          const historical = knownExport(budget,e);
          if (configExport(e)) continue;
          // The target barrel itself is checked against its manifest. Only
          // allow these exact UI projections when reached from another UI file.
          if (source === ui && target === ui && workspaceExport(e)) continue;
          // The O barrel shows only the controller and its constructor.
          // Its historical enhancement exports are invisible through this show.
          if (historical && via.from === 'app/playback_orchestrator/index.dart' &&
              path === 'app/vela_player_controller.dart' && e.to === 'app/enhancement_coordinator.dart' &&
              via.show.length && e.show.length && !e.show.some(name => via.show.includes(name))) continue;
          if ((entry || owner) && (next !== target || barrels[e.to])) reject('Barrel re-export via ' + path + ' -> ' + e.to);
          if (!historical && next !== source && next !== target)
            reject('Transitive export via ' + path + ' -> ' + e.to);
          if ((source === ui || uiAllowedBarrels.includes(from)) && next !== ui && !historical &&
              (!e.show.length || e.show.some(s => denied.has(s))))
            reject('UI re-export via ' + path + ' -> ' + e.to);
          // Exact compatibility exports expose only their recorded show list.
          // The barrel's own exports are checked separately against its manifest.
          if (historical && e.show.length && barrels[e.to]?.domain === stream) {
            if (source === ui && e.show.some(s => denied.has(s))) reject('UI re-export via ' + path + ' -> ' + e.to);
          } else visit(e.to,e);
        }
      }
      visit(to);
    }
  }
  for (const edge of history.values()) {
    if (edge.disposition === 'frozen') fail('domainBoundaries', edge.from, 'Missing frozen edge to ' + edge.to);
  }
}

function checkSizes(files, budget, summary, fail, warnings) {
  const { fileBudgets, aggregateBudgets, legacyParts, limits, shellProtection } = budget;
  const pairs = new Set(legacyParts.map(e => e.owner + ':' + e.part));
  const imports = new Set(), owners = new Map(), totals = {};
  const reject = (file, reason, line) => fail('fileLineRatchet', file, reason, line);
  Object.assign(summary, { sourceFiles: files.size, oversize: 0, nonUiOversize: 0, uiOversize: 0,
    controllerLines: files.get('app/vela_player_controller.dart')?.lines,
    shellLines: files.get(shellProtection.file)?.lines, aggregateLines: totals });
  for (const [file, info] of files) {
    const { lines, edges, words } = info;
    const item = fileBudgets[file], data = budget.constDataAllowlist[file];
    const isUi = file.startsWith('ui/'), hard = isUi ? limits.ui : limits.logic;
    if (lines > hard) {
      summary.oversize++;
      summary[isUi ? 'uiOversize' : 'nonUiOversize']++;
    }
    let max = item ? Math.min(item.maxLines, item.baselineLines) : hard;
    if (item?.mode === 'split') max = Math.min(hard, max);
    if (file === 'app/vela_player_controller.dart') max = Math.min(max, limits.controllerRatchet);
    if (file === shellProtection.file) max = Math.min(max, shellProtection.maxLines);
    if (item && item.domain && item.domain !== info.domain) reject(file, 'Budget domain mismatch');
    if (data && !pureData(info, data.symbols)) reject(file, 'Expected registered constant data only');
    if (lines > max && (!data || item?.baselineLines > hard)) reject(file, lines + ' lines > ' + max, max + 1);
    else if ((!item || item.mode === 'split') && lines > limits.warning)
      warnings.push({rule:'fileLineRatchet', file, lines});
    if (/(?:^|\/)[^/]+_(?:helpers|utils|misc)\.dart$/i.test(file) &&
        !budget.legacyFileNameAllowlist.includes(file)) reject(file, 'Generic filename');

    for (const {directive, to, line} of edges) {
      if (!directive.startsWith('part')) continue;
      const [owner, part] = directive === 'part' ? [file, to] : [to, file];
      const key = owner + ':' + part;
      if (!pairs.has(key) || !files.has(to) || info.domain !== files.get(to)?.domain)
        reject(file, 'New or invalid ' + directive, line);
      if (directive === 'part') {
        if (imports.has(key)) reject(file, 'Duplicate part', line);
        imports.add(key);
        totals[file] = (totals[file] ?? lines) + (files.get(to)?.lines ?? 0);
      } else {
        if (owners.has(file)) reject(file, 'Duplicate owner', line);
        owners.set(file, to);
      }
    }
    for (const [,name] of words.matchAll(/\babstract (?:(?:interface|base) )?class (I[A-Z]\w*)\b/g)) {
      const implementations = [];
      for (const [path, source] of files) {
        for (const [,type,header] of source.words.matchAll(/\bclass (\w+) ([^{};]*)\{/g)) {
          const bases = header.split(/\b(?:implements|extends)\b/).slice(1);
          if (bases.some(list => list.split(/\W+/).includes(name))) implementations.push({path,type});
        }
      }
      if (implementations.length < 2) warnings.push({rule:'ruleOfTwo', file, name, implementations});
    }
  }
  for (const {owner, part} of legacyParts) {
    if (!imports.has(owner + ':' + part) || owners.get(part) !== owner || owners.has(owner))
      reject(owner, 'Missing, cyclic or unmatched part: ' + part);
  }
  for (const [file, lines] of Object.entries(totals)) {
    const max = aggregateBudgets[file] ?? (file.startsWith('ui/') ? limits.ui : limits.logic);
    if (lines > max) reject(file, 'Aggregate ' + lines + ' > ' + max);
  }
  summary.partOwners = Object.keys(totals).length;
  summary.partRelations = imports.size;
  for (const [file, item] of Object.entries(fileBudgets)) {
    if ((item.mode === 'target' || item.mode === 'shellException') && !files.has(file))
      reject(file, 'Missing original entry');
  }
}

export function checkTests(paths, budget, summary, fail) {
  const legacy = new Set(budget.legacyTestAllowlist);
  const pending = budget.pendingMigrationTests;
  const others = new Set(budget.otherBaselineTests);
  summary.legacyVersionTests = summary.pendingMigrationTests = 0;
  for (const file of paths) {
    if (legacy.has(file)) summary.legacyVersionTests++;
    else if (pending[file]) {
      summary.pendingMigrationTests++;
      if (budget.wave === 'W7') fail('testNamingGuard', file, 'Migration overdue');
    } else if (!others.has(file) &&
        /^(?:v\d+|rt\d+)|_(?:rt\d+[a-z]?|(?:hot)?fix(?:\d+[a-z]?)?|w\d+[a-z]?)(?:_|$)/i.test(file.split('/').pop()))
      fail('testNamingGuard', file, 'Version or round in test name');
  }
}

// Compare paths and directive identities, independent of line numbers or JSON order.
export function compareBudget(previous, current, fail) {
  const file = 'tool/vela_qa_mcp/arch_guard_budget.json';
  const reject = (rule, reason) => fail(rule, file, reason);
  // At the first catalog split only, match the moved import against the
  // original entry. Consume it once so the two paths cannot coexist.
  const client = 'media/bangumi_search_client.dart', barrel = 'media/bangumi/index.dart';
  const splitting = previous.fileBudgets[client]?.mode === 'target' &&
    current.fileBudgets[client]?.mode === 'split' && !previous.barrels[barrel]?.barrelEnforced &&
    current.barrels[barrel]?.barrelEnforced && current.wave === 'W2';
  for (const key of ['legacyEdges','uiLeakAllowlist','hostImports']) {
    const prior = new Map(previous[key].map(e => [edgeKey(e),e]));
    for (const edge of current[key]) {
      let id = edgeKey(edge);
      if (key === 'legacyEdges' && current.wave === 'W3' && !previous.barrels[streamIndex]?.barrelEnforced &&
          current.barrels[streamIndex]?.barrelEnforced && edge.from === validation && edge.to === streamIndex &&
          edge.uri === '../../' + streamIndex && edge.directive === 'import' && edge.disposition === 'legacy') {
        id = edgeKey({...edge, to:'media/stream_rules/safety.dart', uri:'../../media/stream_rules/safety.dart'});
      }
      if (key === 'legacyEdges' && current.wave === 'W4B' && !previous.barrels[danmakuIndex]?.barrelEnforced &&
          current.barrels[danmakuIndex]?.barrelEnforced && edge.from === profileBackup && edge.to === danmakuIndex &&
          edge.uri === '../' + danmakuIndex && edge.directive === 'import' && edge.disposition === 'legacy') {
        id = edgeKey({...edge, to:'danmaku/danmaku_binding_store.dart', uri:'../danmaku/danmaku_binding_store.dart'});
      }
      if (splitting && !prior.has(id) && edge.directive === 'import' && edge.uri.startsWith('../')) {
        const owner = edge.to === 'media/stream_episode_match.dart' ? 'discovery_feeds' :
          edge.to === 'app/app_version.dart' || key === 'hostImports' ? 'proxy_transport' : 'request_transport';
        if (edge.from === 'media/bangumi/' + owner + '.dart')
          id = edgeKey({...edge, from:client, uri:edge.uri.slice(3)});
      }
      const old = prior.get(id);
      prior.delete(id);
      if (!old || edge.disposition !== old.disposition ||
          (old.show && JSON.stringify(edge.show) !== JSON.stringify(old.show)) ||
          waveIndex(edge.removeBy) > waveIndex(old.removeBy))
        reject('domainBoundaries', 'Expanded ' + key + ' from ' + edge.from + ' to ' + edge.to);
    }
  }
  for (const [path, item] of Object.entries(current.fileBudgets)) {
    const old = previous.fileBudgets[path];
    if ((!old && item.mode !== 'split') || (old &&
        (old.baselineLines !== item.baselineLines || old.maxLines < item.maxLines ||
          (old.mode === 'split' && item.mode !== 'split'))))
      reject('fileLineRatchet', 'Raised or fabricated budget for ' + path);
  }
  for (const [path, old] of Object.entries(previous.fileBudgets)) {
    if (['target','shellException','frozen'].includes(old.mode) && !current.fileBudgets[path])
      reject('fileLineRatchet', 'Missing protected budget for ' + path);
  }
  for (const [path, max] of Object.entries(current.aggregateBudgets))
    if (!(max <= previous.aggregateBudgets[path])) reject('fileLineRatchet', 'Raised aggregate for ' + path);
  for (const key of ['legacyTestAllowlist','otherBaselineTests']) {
    const old = new Set(previous[key]);
    for (const path of current[key]) if (!old.has(path)) reject('testNamingGuard','New exception ' + path);
  }
  for (const path of Object.keys(current.pendingMigrationTests))
    if (!previous.pendingMigrationTests[path]) reject('testNamingGuard','New migration exception ' + path);
  for (const [path, barrel] of Object.entries(previous.barrels))
    if (!current.barrels[path] || (barrel.barrelEnforced && !current.barrels[path].barrelEnforced))
      reject('domainBoundaries','Removed or disabled barrel ' + path);
  if (waves.indexOf(current.wave) < waves.indexOf(previous.wave)) reject('domainBoundaries','Wave rollback');
  for (const [key,rule] of Object.entries({
    frozenPaths:'frozenPathLock', constDataAllowlist:'fileLineRatchet', legacyParts:'fileLineRatchet', legacyFileNameAllowlist:'fileLineRatchet',
    coreParts:'fileLineRatchet', uiAllowedBarrels:'domainBoundaries', allowedImports:'domainBoundaries'
  })) {
    if (JSON.stringify(previous[key]) !== JSON.stringify(current[key])) reject(rule,'Changed locked field ' + key);
  }
}
