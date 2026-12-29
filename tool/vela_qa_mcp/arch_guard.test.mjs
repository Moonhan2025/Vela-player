import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { compareBudget } from './arch_rules.mjs';
import { guardOptions, runArchGuard } from './arch_guard.mjs';

const src = 'apps/vela_desktop/lib/src/', tests = 'apps/vela_desktop/test/';
const controller = 'app/vela_player_controller.dart';
const lines = n => '// x\n'.repeat(n);

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'vela-arch-'));
  t.after(() => rmSync(root, {force:true, recursive:true}));
  const budget = JSON.parse(readFileSync(new URL('./arch_guard_budget.json', import.meta.url)));
  budget.fileBudgets = {[controller]:budget.fileBudgets[controller]};
  Object.assign(budget, {
    aggregateBudgets:{}, legacyParts:[], legacyEdges:[], hostImports:[],
    uiLeakAllowlist:[], legacyExports:{}, uiCapabilities:{},
  });
  function put(path, content = '') {
    const file = join(root,path);
    mkdirSync(dirname(file),{recursive:true});
    writeFileSync(file,content);
  }
  const dart = (file, content) => put(src + file, content);
  put('packages/vela_core/pubspec.yaml','dependencies:\n  meta: any\n');
  put('packages/vela_core/lib/contract.dart');
  put('packaging/example.ps1');
  dart(controller);
  for (const [path, entry] of Object.entries(budget.barrels)) if (entry.barrelEnforced) dart(path);
  function run(options) {
    put('tool/vela_qa_mcp/arch_guard_budget.json',JSON.stringify(budget));
    return runArchGuard({repoRoot:root, ...options});
  }
  function rejectEdge(file, content, reason) {
    dart(file, content);
    rejects(run(), 'domainBoundaries', reason);
  }
  return {root, budget, put, dart, run, rejectEdge};
}

function guardTest(name, body) {
  test(name, t => body(fixture(t)));
}

function passes(result) {
  assert.deepEqual(result.violations, []);
  assert.equal(result.status, 'PASS');
}
function rejects(result, rule, part) {
  assert.equal(result.status,'FAIL');
  assert.equal(result.checks[rule],'FAIL');
  assert.ok(result.violations.some(v => v.rule === rule && (v.file + ' ' + v.snippet).includes(part)),
    JSON.stringify(result.violations));
}

guardTest('workspace and control center reject hardcoded theme whites in executable Dart', ({dart, run}) => {
  const cards = 'ui/workspace/stream_discovery/cards.dart';
  const settings = 'ui/control_center/nested/settings.dart';
  const equivalents = [
    'Colors.white30', 'Color((0xFFFFFFFF))', 'Color(((0xFF0A0B0E)),)', 'Color((0xFF0D0D0D))',
    'Color.fromARGB(255, 255, 255, 255)', 'Color.fromARGB(255, 10, 11, 14)',
    'Color.fromARGB(255, 13, 13, 13)', 'Color.fromRGBO(255, 255, 255, 1)',
    'Color.fromRGBO(255, 255, 255, 1.0,)', "'${Color.fromARGB(255, 10, 11, 14)}'",
  ];
  const curtain = 'final overlay = tokens.curtainColor.withValues(alpha: .68);';
  dart(cards, curtain);
  dart(settings, [
    'final foreground = tokens.textPrimaryColor;', '// Colors.white70',
    '/* Colors.white /* Color(0xFFFFFFFF) */ Colors.white54 */',
    "const label = 'Colors.white60 Color(0xFF0D0D0D)';",
    "const raw = r'${Colors.white38}';",
    'final translucent = Color.fromARGB(254, 255, 255, 255);', 'final expression = Color((0xffffffff) & mask);',
    'final partial = Color.fromRGBO(255, 255, 255, 0.1);',
    "const example = 'Color.fromARGB(255, 255, 255, 255)'; // Colors.white30",
    'const mask = 0xffffffff;', 'const other = CupertinoColors.white;',
  ].join('\n'));
  dart('ui/workspace_extra/view.dart', 'const color = Colors.white;');
  const clean = run();
  passes(clean);
  assert.equal(clean.checks.noHardcodedThemeWhite, 'PASS');

  dart(cards, curtain + "\nfinal label = '${Colors.white}';");
  dart(settings, [
    ...[70,60,54,38,24,12,10].map(n => 'final c' + n + ' = Colors.white' + n + ';'),
    'const c = Color(0xFF0A0B0E);', 'const d = Color(/* shade */ 0xff0d0d0d,);',
    'const e = Color(', '  0xFFFFFFFF);',
    'final f = Colors /* inline */ .', '  white.withValues(alpha: .6);',
  ].join('\n'));
  const result = run();
  rejects(result, 'noHardcodedThemeWhite', cards);
  const hits = result.violations.filter(v => v.rule === 'noHardcodedThemeWhite');
  assert.deepEqual(hits.filter(v => v.file === src + cards).map(v => v.line), [2]);
  assert.deepEqual(hits.filter(v => v.file === src + settings).map(v => v.line),
    [1,2,3,4,5,6,7,8,9,10,12]);
  for (const path of [cards, settings]) dart(path, equivalents.map((v,i) => 'final c'+i+' = '+v+';').join('\n'));
  const injected = run();
  for (const path of [cards, settings]) {
    rejects(injected, 'noHardcodedThemeWhite', path);
    const found = injected.violations.filter(v => v.file === src+path && v.rule === 'noHardcodedThemeWhite');
    assert.deepEqual(found.map(v => v.line), equivalents.map((_, i) => i+1));
  }
});

guardTest('physical and aggregate ratchets, dictionaries, real part directives and Rule of Two', ({budget,dart,run}) => {
  const owner = 'storage/main.dart', part = 'storage/item.dart';
  const data = 'media/stream_rules/public_suffix_data.dart';
  budget.legacyParts.push({owner,part});
  budget.aggregateBudgets[owner] = 3;
  budget.fileBudgets[owner] = {baselineLines:2,maxLines:2};
  budget.fileBudgets[part] = {baselineLines:1,maxLines:1};
  dart(owner, "part 'item.dart';\nfinal part = 2;");
  dart(part, "part of 'main.dart';");
  dart(data, "// class Allowed {}\nconst streamPublicSuffixData = r'''abc\nxyz''';");
  dart('ui/panel.dart', '\uFEFF' + '//x\r\n'.repeat(599) + 'final text = "part of";');
  dart('storage/save.dart', lines(699) + 'void f() { call(part: 1); } /* part "x"; */');
  dart(controller,lines(1194));
  const shell = budget.shellProtection.file;
  budget.fileBudgets[shell] = {mode:'shellException',baselineLines:2611,maxLines:2611};
  dart(shell,lines(2611));
  dart('storage/pair.dart', 'abstract class IStore {} class One implements IStore {} class Two implements IStore {}');
  const ok = run();
  passes(ok);
  assert.equal(ok.warnings.length,2);
  dart(part,"part of 'main.dart';\nfinal a = 1;");
  dart(controller,lines(1195));
  dart(shell,lines(2612));
  budget.fileBudgets['storage/split.dart'] = {mode:'split',baselineLines:835,maxLines:650};
  dart('storage/split.dart',lines(651));
  dart('ui/panel.dart',lines(601));
  dart('storage/save.dart',lines(701));
  dart('storage/new.dart',lines(649) + "part 'new_part.dart';");
  dart('storage/new_part.dart',"part of 'new.dart';\n" + lines(99));
  dart('storage/more_helpers.dart','abstract interface class IFoo {} class Foo implements IFoo {}');
  dart('ui/foo_utils.dart');
  dart('storage/foo_misc.dart');
  dart(data,'const streamPublicSuffixData = 1; void run() {}');
  const bad = run();
  for (const term of ['2 lines > 1','Aggregate 4','2612','651 lines > 650','1195','601','701','Aggregate 750','New or invalid part',
    'more_helpers','foo_utils','foo_misc','constant data']) rejects(bad,'fileLineRatchet',term);
  assert.equal(bad.warnings.find(w => w.name === 'IFoo').implementations.length,1);
  dart(controller,lines(1351));
  assert.ok(run().violations.some(v=>v.rule==='controllerLineGuard' && v.line===1351));
});

guardTest('DAG, conditional package URI, orphan, ambiguity and exact single-use history', ({budget,dart,run}) => {
  budget.wave = 'W3'; // Exercise the W4A migration on both sides of its deadline.
  const from = 'danmaku/load.dart', to = 'ui/panel.dart', uri = '../ui/panel.dart';
  budget.legacyEdges.push({from,to,directive:'import',uri,disposition:'migrate',removeBy:'W4A'});
  for (const file of [to,'danmaku/model.dart','media/stream_internal.dart']) dart(file);
  dart(from, "/* /* nested */ import 'missing.dart'; */\nimport '../ui/panel.dart';\n" +
    "import 'model.dart' deferred as m\n show DTO hide Secret;\nfinal s = \"export 'a.dart';\";");
  passes(run());
  rejects(run({wave:'W4A'}),'domainBoundaries','Expired');
  dart(from, "import '../ui/panel.dart';\nimport '../ui/panel.dart';\nimport 'model.dart'\n" +
    " if (dart.library.io == 'true') 'package:vela_desktop/src/media/stream_internal.dart' as s;\n" +
    "export '../../escape.dart';");
  dart('unknown/new.dart');
  dart('storage/conflict.dart');
  budget.domainRules.push({domain:'workspace_ui', priority:8, kind:'prefix', pattern:'storage/'});
  const bad = run();
  for (const term of ['Orphan','Ambiguous','escaping URI','Forbidden DAG']) rejects(bad,'domainBoundaries',term);
  assert.ok(bad.violations.some(v=>v.line===4 && v.target==='stream_engine'));
  assert.ok(bad.violations.some(v=>v.line===2 && v.target==='workspace_ui'));
  const previous = structuredClone(budget);
  previous.legacyEdges = [];
  const violations = [];
  compareBudget(previous,budget,(...v) => violations.push(v));
  assert.equal(violations.length,1);
  assert.equal(violations[0][0],'domainBoundaries');
  budget.legacyEdges = [];
  dart(from, "import '../ui/./panel.dart';");
  assert.ok(run().violations.some(v=>v.to===to));
});

guardTest('a catalog split may relocate a dependency once, without changing its target or deadline', ({budget}) => {
  const from = 'media/bangumi_search_client.dart';
  const barrel = 'media/bangumi/index.dart';
  const edge = {from, to:'media/stream_episode_match.dart', uri:'stream_episode_match.dart',
    directive:'import', disposition:'migrate', removeBy:'W3'};
  const moved = {...edge, from:'media/bangumi/discovery_feeds.dart', uri:'../' + edge.uri};
  budget.wave = 'W1';
  budget.barrels[barrel].barrelEnforced = false;
  budget.legacyEdges = [edge];
  budget.fileBudgets[from] = {mode:'target', baselineLines:3641, maxLines:3641, deadline:'W2'};
  const split = structuredClone(budget);
  split.wave = 'W2';
  split.barrels[barrel].barrelEnforced = true;
  Object.assign(split.fileBudgets[from], {mode:'split', maxLines:450});
  function violations(...edges) {
    const errors = [];
    compareBudget(budget, {...split, legacyEdges:edges}, (...v) => errors.push(v));
    return errors;
  }
  assert.deepEqual(violations(moved), []);
  for (const bad of [[edge,moved], [moved,edge], [moved,moved], [{...moved,removeBy:'W4A'}],
    [{...moved,from:'media/bangumi/other.dart'}], [{...moved,to:'media/other.dart'}],
    [{...moved,uri:'.././stream_episode_match.dart'}], [{...moved,directive:'export'}]]) {
    assert.ok(violations(...bad).some(([rule]) => rule === 'domainBoundaries'));
  }
  budget.legacyEdges = [];
  assert.ok(violations(moved).length);
});

guardTest('enforced barrels, all six UI entries, explicit exports and transitive bypasses', ({budget,dart,run}) => {
  const panel = 'ui/panel.dart', management = 'app/stream_play/management_index.dart';
  const search = 'app/danmaku_session/search_index.dart';
  const imports = paths => paths.map(p => "import '../" + p + "';").join('\n');
  for (const [file,entry] of Object.entries(budget.barrels)) {
    dart(file);
    entry.barrelEnforced = true;
  }
  dart(panel,imports(budget.uiAllowedBarrels));
  dart('app/stream_play/model.dart','class DTO {}');
  budget.barrels[management].exports['app/stream_play/model.dart'] = ['DTO'];
  dart(management,"export 'model.dart' show DTO;");
  passes(run());
  for (const file of ['storage/sqlite_library_repository.dart','app/stream_play/launch.dart','app/danmaku_session/session.dart']) dart(file);
  dart('app/stream_play/bridge.dart',"export 'launch.dart' show openStreamPlayRequest;");
  dart(management,"export 'bridge.dart' show DTO;");
  dart(search,"export 'session.dart' show DanmakuSessionCoordinator;");
  dart(panel,imports([management,search,'app/stream_play/launch.dart','storage/sqlite_library_repository.dart',
    'storage/index.dart','app/stream_play/index.dart','app/danmaku_session/index.dart']) +
    '\nvoid f() { controller.streamPlaybackSession.streamSessionBinding.open(); }');
  const bad = run();
  for (const term of ['Barrel required','Forbidden barrel consumer','UI re-export','Unauthorized barrel export',
    'UI capability']) rejects(bad,'domainBoundaries',term);
  for (const n of [3,4,5,6,7]) assert.ok(bad.violations.some(v=>v.file===src+panel && v.line===n));
  dart(management, "export 'launch.dart' show openStreamPlayRequest;");
  assert.ok(run().violations.some(v=>v.file===src+management));
});

guardTest('stream compatibility shows do not grant UI access to the business barrel', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W3';
  const binding = 'app/stream_session_binding.dart', panel = 'ui/panel.dart';
  const uri = 'stream_play/index.dart';
  budget.legacyExports[binding] = [[uri,'StreamPlayPhase']];
  budget.uiLeakAllowlist.push({from:panel,to:binding,directive:'import',
    uri:'../'+binding,disposition:'migrate',removeBy:'W6-c'});
  dart(panel, "import '../app/stream_session_binding.dart';");
  dart('app/stream_discovery/play_models.dart');
  dart('app/'+uri, "export '../stream_discovery/play_models.dart' show StreamPlayPhase, StreamPlayLeaseFactory;");
  rejectEdge(binding, "export 'stream_play/index.dart' show StreamPlayPhase;",'Barrel required');
  // Replay the W3 path before O enforcement to exercise transitive shows.
  budget.barrels['app/playback_orchestrator/index.dart'].barrelEnforced = false;
  passes(run());
  rejectEdge(binding, "export 'stream_play/index.dart' show StreamPlayPhase, StreamPlayLeaseFactory;",'UI re-export');
  rejectEdge(binding, "export 'stream_play/index.dart';",'UI re-export');
});

guardTest('management denies playback capabilities even if added to the export manifest', ({budget,dart,run}) => {
  const management = 'app/stream_play/management_index.dart';
  const denied = ('openStreamPlayRequest resolveStream StreamResolveRequest StreamResolveResult ' +
    'StreamPlayRequest StreamOpenLifecycle StreamPlayHandoff StreamPlayOpenHandoff StreamPlayLeaseFactory ' +
    'LeaseOwnership StreamSessionBinding StreamTransport StreamSessionCookieJar StreamRuleRoute ' +
    'MethodChannelWebViewSniffer StreamRuleResolver').split(' ');
  budget.barrels[management].exports['app/stream_play/model.dart'] = denied;
  dart('app/stream_play/model.dart');
  dart(management,denied.map(name => "export 'model.dart' show " + name + ";").join('\n'));
  const rejected = run().violations.filter(v => v.file === src+management && v.snippet === 'Unauthorized barrel export');
  assert.deepEqual(rejected.map(v => v.line),denied.map((_,i) => i+1));
});

guardTest('only a named, single-use W6 stream import survives until the UI deadline', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W3';
  const from = 'ui/workspace/stream_workspace/view.dart', to = 'media/webview_media_sniffer.dart';
  const uri = '../../../'+to, name = 'MethodChannelWebViewSniffer';
  const edge = {from,to,directive:'import',uri,disposition:'migrate',removeBy:'W6',show:[name]};
  budget.uiLeakAllowlist.push(edge);
  budget.uiCapabilities[from] = {[name]:1};
  const scoped = "import '"+uri+"' show "+name+";\n";
  dart(to);
  dart(from,scoped+name+'? host;');
  passes(run());
  rejects(run({wave:'W6-c'}),'domainBoundaries','Expired');
  rejectEdge(from,scoped+name+'? host; '+name+'? other;','UI capability');
  for (const replacement of [scoped+scoped, "import '"+uri+"';", scoped.replace(name,name+', StreamTransport')]) {
    rejectEdge(from,replacement,'Barrel required');
  }
});

guardTest('W4B permits only the exact outstanding W6 danmaku imports and counts real UI uses', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W6-b'; // Replay the last pre-deadline manifest.
  const from = 'ui/danmaku_canvas_overlay.dart', to = 'danmaku/vela_danmaku_pipeline.dart';
  const uri = '../'+to, name = 'VelaDanmakuPipeline';
  const edge = {from,to,directive:'import',uri,disposition:'migrate',removeBy:'W6',show:[name]};
  budget.uiLeakAllowlist.push(edge);
  budget.uiCapabilities[from] = {[name]:1};
  const scoped = "import '"+uri+"' show "+name+";\n";
  dart(to);
  dart(from,scoped+name+'? pipeline;');
  passes(run());
  rejects(run({wave:'W6-c'}),'domainBoundaries','Expired');
  rejectEdge(from,scoped+name+'? pipeline; '+name+'? extra;','UI capability');
  for (const bad of [scoped+scoped, "import '"+uri+"';", scoped.replace(name,name+', DanmakuVersionFence')]) {
    rejectEdge(from,bad,'Barrel required');
  }
  dart(from,scoped);
  budget.uiLeakAllowlist = [];
  rejects(run(),'domainBoundaries','Barrel required');
});

guardTest('danmaku search denies engine and revision writers even in a changed manifest', ({budget,dart,run}) => {
  const search = 'app/danmaku_session/search_index.dart';
  const names = ('DanmakuSessionCoordinator DanmakuSessionFacade VelaDanmakuPipeline DanmuApiSidecarClient ' +
    'DanmuMatchService DanmuMatchRun DiskDanmakuBindingStore advanceSessionGeneration ' +
    'advanceBindingRevision advanceSourceRevision advanceArchiveEpoch DanmakuLayoutEngine DanmakuLayoutItem').split(' ');
  budget.barrels[search].exports['app/danmaku_session/internal.dart'] = names;
  dart('app/danmaku_session/internal.dart');
  dart(search,names.map(s => "export 'internal.dart' show "+s+";").join('\n'));
  const bad = run().violations.filter(v => v.file === src+search && v.snippet === 'Unauthorized barrel export');
  assert.deepEqual(bad.map(v => v.line),names.map((_,i) => i+1));
});

guardTest('W5A enforces storage alone, with single-use UI migrations that expire on schedule', ({budget,dart,run,rejectEdge}) => {
  const sql = 'storage/sqlite_library_repository.dart', config = 'config/vela_data_dir.dart';
  const update = 'app/release_update_check.dart', panel = 'ui/vela_shell_page.dart';
  const migrate = (from,to,removeBy) => ({from,to,uri:'../'+to,directive:'import',disposition:'migrate',removeBy});
  const legacy = "import '../" + sql + "';";
  for (const path of [sql,config,update]) dart(path);
  budget.wave = 'W5A';
  // Recreate the W5A manifest even after the real W5B switch is on.
  for (const entry of Object.values(budget.barrels)) {
    if (entry.enforceAt === 'W5B') entry.barrelEnforced = false;
  }
  budget.uiLeakAllowlist.push({...migrate(panel,sql,'W6'),reason:'highRisk'});
  budget.legacyEdges.push(...[config,update].map(to=>migrate(controller,to,'W5B')));
  dart(controller,"import '../config/vela_data_dir.dart';\nimport '../app/release_update_check.dart';");
  dart(panel,legacy);
  passes(run());
  dart(controller,"import '../storage/index.dart';");
  for (const [path,entry] of Object.entries(budget.barrels)) if (entry.enforceAt === 'W5B') dart(path);
  passes(run({wave:'W5B'}));
  rejects(run({wave:'W6-c'}),'domainBoundaries','Expired migration');
  budget.wave = 'W5A';
  rejectEdge(panel,legacy + legacy,'Barrel required');
  rejectEdge(panel,"import '../storage/index.dart';",'Forbidden barrel consumer');
  dart(panel);
  budget.legacyEdges.push(migrate(controller,sql,'W6'));
  rejectEdge(controller,legacy,'Barrel required');
  dart(controller);
  rejectEdge('ui/other.dart',legacy,'Barrel required');
});

guardTest('P/O exports limit frozen configuration and exclude hidden controller exports', ({budget,dart,run,rejectEdge}) => {
  const config = 'config/index.dart', network = 'quality/network_settings.dart';
  const orchestrator = 'app/playback_orchestrator/index.dart';
  dart('ui/panel.dart',"import '../config/index.dart';\nimport '../app/playback_orchestrator/index.dart';");
  dart(network);
  dart(config,"export '../quality/network_settings.dart' show VelaNetworkSettingsStore;");
  dart('app/enhancement_coordinator.dart');
  const flag = 'shouldAnnounceUnknownResumeFallback';
  budget.legacyExports[controller] = [['enhancement_coordinator.dart', flag]];
  budget.legacyEdges.push({from:controller,to:'app/enhancement_coordinator.dart',
    directive:'export',uri:'enhancement_coordinator.dart',disposition:'host'});
  dart(controller,"export 'enhancement_coordinator.dart' show "+flag+";");
  dart(orchestrator,"export '../vela_player_controller.dart' show VelaPlayerController;");
  passes(run());
  budget.barrels[config].exports[network].push('HttpClient');
  rejectEdge(config,"export '../quality/network_settings.dart' show HttpClient;",'Unauthorized barrel export');
  dart(config);
  budget.barrels[orchestrator].exports[controller].push(flag);
  rejectEdge(orchestrator,"export '../vela_player_controller.dart' show "+flag+";",'Barrel re-export');
});

guardTest('only profile backup may move the binding schema dependency to the business barrel once', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W4B';
  const from = 'config/vela_profile_backup_service.dart', to = 'app/danmaku_session/index.dart';
  const before = 'danmaku/danmaku_binding_store.dart';
  const edge = {from,to,directive:'import',uri:'../'+to,disposition:'legacy'};
  const prior = structuredClone(budget);
  prior.wave = 'W4A';
  prior.barrels[to].barrelEnforced = false;
  prior.legacyEdges = [{...edge,to:before,uri:'../'+before}];
  budget.legacyEdges = [edge];
  const errors = [];
  compareBudget(prior,budget,(...args)=>errors.push(args));
  assert.deepEqual(errors,[]);
  compareBudget(prior,{...budget,legacyEdges:[edge,edge]},(...args)=>errors.push(args));
  assert.equal(errors.length,1);
  const good = "import '../"+to+"' show DiskDanmakuBindingStore;";
  dart(from,good);
  passes(run());
  for (const bad of [good+good, good.replace(' show DiskDanmakuBindingStore',''),
    good.replace(';',', VelaDanmakuPipeline;')]) {
    rejectEdge(from,bad,'Forbidden barrel consumer');
  }
  dart(from,good);
  rejectEdge('config/new.dart',good,'Forbidden DAG direction');
});

guardTest('storage validator and artwork transport can migrate without broader stream access', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W3';
  const from = 'storage/stream_repository/validation.dart', to = 'app/stream_play/index.dart';
  const uri = '../../'+to, cover = 'media/stream_cover_cache.dart';
  const prior = structuredClone(budget);
  prior.wave = 'W2';
  prior.barrels[to].barrelEnforced = false;
  const edge = {from,to,directive:'import',uri,disposition:'legacy'};
  prior.legacyEdges = [{...edge,to:'media/stream_rules/safety.dart',uri:'../../media/stream_rules/safety.dart'}];
  budget.legacyEdges = [edge];
  const errors = [];
  compareBudget(prior,budget,(...args)=>errors.push(args));
  assert.deepEqual(errors,[]);
  compareBudget(prior,{...budget,legacyEdges:[edge,edge]},(...args)=>errors.push(args));
  assert.equal(errors.length,1);
  const artwork = "import '../"+to+"' show StreamRequestCancellation, Cancelled, redirectStatuses;";
  dart(cover,artwork);
  dart(from,"import '"+uri+"' show StreamRuleSafety;");
  passes(run());
  rejectEdge(from,"import '"+uri+"' show StreamRuleSafety, StreamTransport;",'Forbidden barrel consumer');
  rejectEdge('media/bangumi_search_client.dart',artwork,'Catalog transport only');
});

guardTest('diff base includes committed, index-only, dirty, renamed and untracked frozen paths', ({root,put,budget,run}) => {
  const git = (...args) => execFileSync('git',args,{cwd:root,encoding:'utf8',windowsHide:true,stdio:'pipe'}).trim();
  const commit = () => git('-c','user.name=Fixture','-c','user.email=fixture@users.noreply.github.com',
    '-c','commit.gpgsign=false','commit','-qm','fixture');
  const runner = 'apps/vela_desktop/windows/runner/';
  git('init','-q');
  for (const f of ['old','dirty','index','moved']) put(runner+f,'initial\n');
  git('add','.');
  commit();
  const diffBase = git('rev-parse','HEAD');
  budget.baseline = {ref:diffBase,commit:diffBase};
  passes(run());
  put(runner+'old','changed');
  git('add',runner+'old');
  commit();
  put(runner+'index','staged');
  git('add',runner+'index');
  put(runner+'index','initial\n');
  put(runner+'dirty',' ');
  renameSync(join(root,runner+'moved'),join(root,'outside'));
  put(runner+'new file.cpp');
  const bad = run(guardOptions(['--diff-base',diffBase]));
  for (const f of ['old','dirty','index','moved','new file.cpp']) rejects(bad,'frozenPathLock',runner+f);
  passes(run(guardOptions(['--diff-base',diffBase,'--allow-frozen-reason','TICKET-123'])));
  rejects(run({diffBase:'no-such-ref',allowFrozenReason:'TICKET-123'}),'frozenPathLock','Cannot resolve');
  rejects(run({diffBase:'HEAD'}),'frozenPathLock','Unexpected baseline');
});

guardTest('test naming is exact by package and path, business names stay valid', ({put,budget,run}) => {
  const pending = tests+'v114_sample_pending_test.dart';
  budget.wave = 'W6-c';
  budget.pendingMigrationTests = {[pending]:[tests+'domains/stream_engine/transport_test.dart']};
  put(budget.legacyTestAllowlist[0]);
  put(pending);
  put(tests+'domains/stream_engine/transport_test.dart');
  put(tests+'domains/stream_engine/fixtures/shared_probe.dart');
  put(tests+'stream_v113_recovery_test.dart');
  put(tests+'stream_fix1_v112_test.dart');
  put('packages/vela_core/test/clock_fixture_test.dart');
  passes(run());
  rejects(run({wave:'W7'}),'testNamingGuard','overdue');
  put(tests+'domains/v115_fix_test.dart');
  put('packages/vela_core/test/rt7_hotfix_test.dart');
  put(tests+'transport_w2_test.dart');
  put(tests+'model_rt3_test.dart');
  put(tests+'queue_fix_test.dart');
  put(tests+'queue_fix9a_test.dart');
  const bad = run();
  for (const term of ['v115_fix','rt7_hotfix','transport_w2','model_rt3','queue_fix','queue_fix9a'])
    rejects(bad,'testNamingGuard',term);
});

guardTest('W5B enforces O, config and update imports and restricts W6 exceptions to one exact use', ({budget,dart,run,rejectEdge}) => {
  budget.wave = 'W6-b'; // Replay the last pre-deadline manifest.
  const panel = 'ui/panel.dart';
  for (const to of ['app/audio_coordinator.dart','config/vela_data_dir.dart','update/vela_self_update_controller.dart']) {
    dart(to);
    rejectEdge(panel, "import '../"+to+"';",'Barrel required');
  }
  dart(panel);
  const from = 'ui/workspace/stream_repository/source_tabs.dart';
  const to = 'app/stream_session_binding.dart', uri = '../../../'+to;
  dart(to);
  const rule = {from,to,uri,directive:'import',disposition:'migrate',reason:'uiDirect',
    removeBy:'W6',show:['StreamSessionBinding']};
  budget.uiLeakAllowlist.push(rule);
  const narrow = "import '"+uri+"' show StreamSessionBinding;";
  dart(from,narrow);
  passes(run());
  rejects(run({wave:'W6-c'}),'domainBoundaries','Expired migration');
  budget.wave = 'W5B';
  for (const directive of [narrow+narrow, "import '"+uri+"';", "import '"+uri+"' show StreamSessionBinding, Other;"]) {
    rejectEdge(from,directive,'Barrel required');
  }
});

guardTest('W5B rejects transports even if the O manifest requests one and protects update handoff', ({budget,dart,run,rejectEdge}) => {
  const o = 'app/playback_orchestrator/index.dart', actions = 'app/stream_controller_actions.dart';
  dart(actions);
  for (const name of ['StreamAddressPolicy','StreamPlayLeaseFactory','StreamTransport','StreamRuleHttpClient']) {
    budget.barrels[o].exports[actions] = [name];
    rejectEdge(o,"export '../stream_controller_actions.dart' show "+name+";",'Unauthorized barrel export');
  }
  dart(o);
  dart('update/windows_update_handoff.dart');
  dart('update/index.dart',"export 'windows_update_handoff.dart' show WindowsUpdateHandoff;");
  dart(controller,"import '../update/index.dart' show WindowsUpdateHandoff;");
  dart('ui/panel.dart',"import '../update/index.dart' show VelaReleaseInfo;");
  passes(run());
  for (const clause of ['', ' show WindowsUpdateHandoff']) {
    rejectEdge('ui/panel.dart',"import '../update/index.dart'"+clause+";",'Update handoff');
  }
});

guardTest('W5B keeps config platform adapters out of UI imports', ({dart,run,rejectEdge}) => {
  dart('platform/win32_wake_lock.dart');
  dart('config/index.dart',"export '../platform/win32_wake_lock.dart' show Win32WakeLock;");
  dart(controller,"import '../config/index.dart';");
  dart('ui/panel.dart',"import '../config/index.dart' show AppearanceStore;");
  passes(run());
  for (const clause of ['', ' show Win32WakeLock']) {
    rejectEdge('ui/panel.dart',"import '../config/index.dart'"+clause+";",'Platform adapter');
  }
});

guardTest('W6A allows exact shell host import transfer only after UI import is removed', ({dart,run,rejectEdge}) => {
  for (const file of ['playback/thumbnail_preview_service.dart','playback/win32_ime_guard.dart','ui/vela_shell_page.dart']) dart(file);
  dart('app/playback_orchestrator/index.dart',
    "import '../../playback/thumbnail_preview_service.dart' show ThumbnailPreviewService, DefaultThumbnailPreviewService;\n" +
    "import '../../playback/win32_ime_guard.dart' show PlatformImeGuard, Win32ImeGuard, NoopImeGuard;");
  passes(run());
  rejectEdge('ui/vela_shell_page.dart',"import '../playback/win32_ime_guard.dart';",'New direct dependency');
  dart('ui/vela_shell_page.dart');
  dart('app/playback_orchestrator/index.dart',
    "import '../../playback/win32_ime_guard.dart' show PlatformImeGuard, Win32ImeGuard, NoopImeGuard, Extra;");
  rejects(run(),'domainBoundaries','New direct dependency');
});

test('W6B permits one exact home or proxy import and rejects host re-exports', t => {
  const playback = 'app/playback_orchestrator/index.dart';
  for (const [owner, original, target, names] of [
    [playback, 'ui/empty_stage_home.dart', 'playback/win32_plan_b_surface_host.dart', 'Win32PlanBSurfaceHost, FileDragHoverState'],
    [playback, 'ui/home_shelf_cover_coordinator.dart', 'playback/libmpv_thumbnail_worker.dart', 'LibmpvThumbnailFrameDecoder'],
    ['config/index.dart', 'ui/control_center/network_settings_pane.dart', 'quality/windows_proxy_resolver.dart',
      'WindowsProxyResolver, ResolvedProxy, DiagnosticProxyMode'],
  ]) {
    const {dart,run,budget,rejectEdge} = fixture(t);
    const uri = (owner === playback ? '../../' : '../') + target;
    const statement = "import '" + uri + "' show " + names + ";";
    dart(target);
    dart(original);
    dart(owner,statement);
    passes(run());
    dart(original,"import '" + (owner === playback ? '../' : '../../') + target + "';");
    const both = run();
    rejects(both,'domainBoundaries','Unexpected direct UI edge');
    assert.ok(both.violations.some(v => v.file === src+owner && v.to === target));
    dart(original);
    for (const bad of [statement+statement, statement.replace(';',', Extra;'), "import '"+uri+"';"]) {
      rejectEdge(owner,bad,'New direct dependency');
    }
    budget.barrels[owner].exports[target] = names.split(', ');
    rejectEdge(owner,statement.replace('import','export'),'Unauthorized barrel export');
  }
});

guardTest('W6B requires the four exact frozen OSD imports separately from UI barrels and migrations', ({dart,run,budget,rejectEdge}) => {
  const osd = 'ui/playback_osd_overlay.dart';
  const targets = [controller, 'danmaku/danmaku_style.dart', 'danmaku/vela_danmaku_pipeline.dart',
    'playback/thumbnail_preview_service.dart'];
  for (const path of targets) dart(path);
  const imports = targets.map(path => "import '../"+path+"';");
  dart(osd,imports.join('\n'));
  dart('ui/panel.dart',"import '../app/playback_orchestrator/index.dart';");
  const ok = run();
  passes(ok);
  assert.equal(ok.summary.uiCrossDomainImports,4);
  assert.equal(ok.summary.uiBarrelImports,1);
  assert.equal(ok.summary.frozen,4);
  assert.deepEqual(ok.summary.uiLeakAllowlist,[]);
  rejectEdge(osd,imports.slice(1).join('\n'),'Missing frozen edge');
  rejectEdge(osd,imports.join('\n')+imports[0],'Unexpected direct UI edge');
  dart(osd,imports.join('\n'));
  budget.uiLeakAllowlist.push({from:'ui/panel.dart',to:controller,directive:'import',
    uri:'../'+controller,disposition:'migrate',removeBy:'W7'});
  rejects(run(),'domainBoundaries','uiLeakAllowlist must be empty');
});

guardTest('W6B keeps the test server out of UI even with an edited manifest', ({dart,run,budget,rejectEdge}) => {
  const owner = 'app/playback_orchestrator/index.dart', probe = 'app/playback_orchestrator/workspace_probe.dart';
  dart(probe);
  dart(owner,"export 'workspace_probe.dart' show WorkspaceBridgeState, attachWorkspaceProbe, detachWorkspaceProbe;");
  passes(run());
  budget.barrels[owner].exports[probe].push('VelaTestBridge');
  rejectEdge(owner,"export 'workspace_probe.dart' show VelaTestBridge;",'Unauthorized barrel export');
  dart(owner);
  dart('testing/vela_test_bridge.dart');
  rejectEdge('ui/shell/workspace_shell_coordinator.dart',"import '../../testing/vela_test_bridge.dart' show WorkspaceBridgeState;",'Unexpected direct UI edge');
});

// Use the real Git base in a private fixture. Other domains are absent here,
// so assert only the result and diagnostics of the frozen-path rule.
test('shell protection follows members and keeps the ordered baseline blocks', async t => {
  const {root, budget, dart, put, run} = fixture(t);
  const protection = budget.shellProtection;
  const {file, ranges, protectedMembers: names} = protection;
  const base = execFileSync('git',['show',budget.baseline.commit+':'+src+file],
    {cwd:import.meta.dirname,encoding:'utf8',windowsHide:true}).replace(/\r\n?/g,'\n');
  const shell = readFileSync(join(import.meta.dirname,'../..',src,file),'utf8').replace(/\r\n?/g,'\n');
  const git = (...args) => execFileSync('git',args,{cwd:root,encoding:'utf8',windowsHide:true,stdio:'pipe'}).trim();
  git('init','-q');
  dart(file,base);
  const manifest = 'tool/vela_qa_mcp/arch_guard_budget.json';
  put(manifest,JSON.stringify({shellProtection:protection}));
  git('add',src+file,manifest);
  git('-c','user.name=Fixture','-c','user.email=fixture@users.noreply.github.com',
    '-c','commit.gpgsign=false','commit','-qm','shell fixture');
  const commit = git('rev-parse','HEAD');
  budget.baseline = {ref:commit,commit};
  const check = (label, text, expected = 'FAIL', changes = {}) => t.test(label, () => {
    budget.shellProtection = {...protection,...changes};
    dart(file,text);
    const {checks,violations} = run();
    const failures = violations.filter(v => v.rule === 'frozenPathLock');
    assert.equal(checks.frozenPathLock,expected,JSON.stringify(failures));
    if (expected === 'FAIL') assert.ok(failures.some(v => v.file === src+file),JSON.stringify(failures));
  });

  await check('unaltered baseline',base,'PASS');
  await check('current shell',shell,'PASS');
  await check('insertion outside protection','// shifted\n'+shell,'PASS');
  await check('declaration in comment is not a member',shell+'\n/*\n  void _handleStagePointerExit(int deviceId) {}\n*/','PASS');
  const anchor = '  bool _osdInteractionLocked = false;';
  assert.ok(shell.includes(anchor));
  const withHelper = code => shell.replace(anchor,anchor+'\n  '+code);
  await check('getter reference after arrow',withHelper('bool get _copyLock => _effectiveAutoHideLocked;'),'PASS');
  await check('method call after arrow',withHelper('void _forward() => _handleStagePointerExit(1);'),'PASS');
  await check('qualified call after arrow',withHelper('void _forward() => this._handleStagePointerExit(1);'),'PASS');
  await check('call inside block',withHelper('void _forward() { _handleStagePointerExit(1); }'),'PASS');
  assert.equal(names.length,13);
  for (const name of names) {
    const header = new RegExp('^  (?:bool get|bool|void) '+name+'(?:[(].*[)] [{]| =>)$','m').exec(shell);
    assert.ok(header,name);
    const insert = (at, text) => shell.slice(0,at)+text+shell.slice(at);
    const body = header.index+header[0].length+1;
    await check(name+' declaration',insert(header.index+2,'external '));
    await check(name+' declaration spacing',insert(header.index+header[0].indexOf(name),' '));
    await check(name+' body',insert(body,header[0].endsWith('=>') ? 'false && ' : 'throw 1; '));
  }
  const start = shell.indexOf('  void _handleStagePointerExit(');
  const end = shell.indexOf('\n  }',start)+4;
  assert.ok(start>0 && end>start);
  const member = shell.slice(start,end);
  await check('missing declaration',shell.replace(member,''));
  await check('comment cannot replace declaration',shell.replace(member,'/*\n'+member+'\n*/'));
  await check('duplicate declaration',shell.replace(member,member+'\n'+member));
  await check('different duplicate body',shell.replace(member,member+'\n  void _handleStagePointerExit() {}'));
  await check('generic duplicate declaration',shell.replace(member,member+'\n  Future<void> _handleStagePointerExit() async {}'));
  await check('truncated member',shell.slice(0,end-1));
  await check('duplicate name',shell,'FAIL',{protectedMembers:[...names,names[0]]});
  await check('missing name',shell,'FAIL',{protectedMembers:names.slice(1)});
  await check('empty names',shell,'FAIL',{protectedMembers:[]});
  await check('duplicate name with original count',shell,'FAIL',{protectedMembers:[...names.slice(1),names[1]]});
  await check('unresolved name',shell,'FAIL',{protectedMembers:[...names.slice(1),'_absent']});
  await check('range-only change',shell.replace('_discoveryStreamController.handleEscape(),','_discoveryStreamController.handleEscape( ),'));
  const original = base.split('\n');
  assert.equal(ranges.length,30);
  assert.equal(original[271],'');
  const blocks = ranges.filter(([a,b]) => a !== 272 || b !== 272);
  assert.equal(blocks.length,29);
  for (const [start,end] of blocks) {
    assert.ok(original.slice(start-1,end).join('').trim());
    const edit = [...original];
    edit[start-1] = '// removed';
    await check('protected block '+start+'-'+end,edit.join('\n'));
  }
  const copy = original.slice(153,159).join('\n');
  const reordered = [...original];
  reordered[279] = copy;
  reordered.splice(153,6,original[279]);
  await check('intact blocks moved out of sequence',reordered.join('\n'));
  await check('ambiguous block',base.replace(copy,copy+'\n'+copy));
  await check('ambiguous one-line block',base.replace(original[256],original[256]+'\n'+original[256]));
  await check('empty range list',shell,'FAIL',{ranges:[]});
  for (const [label,range] of Object.entries({
    zero:[0,2],reversed:[190,185],fractional:[180,181.5],string:['183',198],short:[183],
    overlap:[159,170],secondBlank:[165,165],
    overflow:[1729,9999],pastEnd:[9999,10000],duplicate:ranges[0],
  })) {
    const invalid = [...ranges];
    invalid[range[0] >= 1729 ? invalid.length-1 : 1] = range;
    await check(label+' range',shell,'FAIL',{ranges:invalid});
  }
  assert.equal(original[164],'');
  await check('additional range',shell,'FAIL',{ranges:[[10,10],...ranges]});
  await check('substitution with an unrelated import',base,'FAIL',{ranges:ranges.with(0,[10,10])});
  await check('substitution with another real blank',base,'FAIL',{ranges:ranges.with(0,[4,4])});
  await check('same count with a different member',base,'FAIL',{protectedMembers:names.with(0,'initState')});
  await check('duplicate blank',shell,'FAIL',{ranges:ranges.with(7,[272,272])});
  await check('missing historical blank',shell,'FAIL',{ranges:blocks});
  await check('replace blank with nonempty line',base,'FAIL',{ranges:ranges.with(6,[271,271])});
  await check('out of order',shell,'FAIL',{ranges:ranges.with(0,ranges[1]).with(1,ranges[0])});
});
