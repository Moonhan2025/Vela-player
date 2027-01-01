import { parseDart } from './arch_dart.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs';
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
function runnerFixture(t) {
  const {root, budget, put, run} = fixture(t);
  const dir = 'apps/vela_desktop/windows/runner/';
  const backend = src+'playback/libmpv_plan_b_player_backend.dart';
  const prior = ['flutter_window.cpp','flutter_window.h','main.cpp','vulkan_probe.cpp','CMakeLists.txt'];
  const native = [...prior,'playback_worker.cpp','playback_worker.h','playback_transport.cpp','playback_transport.h'];
  const dart = ['isolated_player_backend','playback_command_router','playback_state_codec',
    'playback_transport','playback_wire','playback_worker_entry'];
  const paths = [...native.map(f => dir+f), ...dart.map(f => src+'playback/'+f+'.dart')];
  const all = [...paths, backend];
  const git = (...args) => execFileSync('git',args,
    {cwd:root,encoding:'utf8',windowsHide:true,stdio:'pipe'}).trim();
  const commit = () => git('-c','user.name=Fixture','-c','user.email=fixture@users.noreply.github.com',
    '-c','commit.gpgsign=false','commit','-qm','fixture');
  const blob = (ref,path) => execFileSync('git',['show',ref+':'+path],
    {cwd:import.meta.dirname,windowsHide:true});
  const historical = ref => all.map((path,i) =>
    i < prior.length || path === backend ? blob(ref,path) : null);
  const originals = historical(budget.baseline.commit);
  const probe = historical('9b468cd0b0a36a2a4746d736c02143fee98322f5');
  const approved = all.map(path => blob('c8b9a80c40ae6d5606e2813babb1cc4aab4ac2cb',path));
  const restore = (path,content) => content === null
    ? rmSync(join(root,path),{force:true}) : put(path,content);
  const install = files => all.forEach((path,i) => restore(path,files[i]));
  const check = expected => {
    const {checks,violations,summary} = run();
    assert.equal(checks.frozenPathLock,expected,JSON.stringify(violations.filter(v=>v.rule==='frozenPathLock')));
    assert.equal(summary.frozenOverride,undefined);
    return summary;
  };
  git('init','-q');
  put('.gitattributes','* text=auto eol=lf\n');
  install(originals);
  git('add','.');
  commit();
  const base = git('rev-parse','HEAD');
  budget.baseline = {ref:base,commit:base};
  return {root, dir, backend, paths, all, originals, probe, approved,
    put, git, commit, restore, install, check};
}
test('runner startup and shutdown require a complete reviewed revision', t => {
  const {root, dir, paths, originals, probe, approved, put, git, commit,
    restore, install, check} = runnerFixture(t);
  assert.deepEqual(check('PASS').frozenChanges,[]);
  install(probe);
  assert.equal(check('PASS').frozenRunner.worktree,'probe');
  put(paths[0],approved[0]);
  check('FAIL');
  install(probe);
  git('add','.');
  commit();
  install(approved);
  assert.deepEqual(check('PASS').frozenChanges,[...paths].sort());
  for (const [i,path] of paths.entries()) {
    restore(path,originals[i]);
    check('FAIL');
    put(path,Buffer.concat([approved[i],Buffer.from(' ')]));
    check('FAIL');
    put(path,approved[i].toString().replaceAll('\n','\r\n'));
    check('FAIL');
    rmSync(join(root,path));
    check('FAIL');
    put(path,approved[i]);
  }
  const extra = dir+'other.cpp';
  put(extra);
  check('FAIL');
  rmSync(join(root,extra));
  git('add','--',paths[0]);
  check('FAIL');
  git('add','--',...paths);
  check('PASS');
  git('update-index','--skip-worktree',paths[1]);
  check('FAIL');
  git('update-index','--no-skip-worktree',paths[1]);
  commit();
  assert.deepEqual(check('PASS').frozenRunner,
    {baseline:'original',head:'reviewed',index:'reviewed',worktree:'reviewed'});
  install(originals);
  check('FAIL');
  git('add','--',...paths);
  install(approved);
  check('FAIL');
});

test('runner backend and worker require the same retained revision', t => {
  const {root, dir, backend, all, probe, approved, put, git, commit, install, check} = runnerFixture(t);
  const worker = dir+'playback_worker.cpp';
  const changes = [backend, src+'playback/playback_transport.dart', worker];
  const retained = all.map(path => execFileSync('git',['show','3052ce8899adf9f4a2b3a6ec4af7f073c2485916:'+path],
    {cwd:import.meta.dirname,windowsHide:true}));
  const confirmed = all.map(path => readFileSync(join(import.meta.dirname,'../..',path)));
  const stage = () => git('add','--',...changes);
  const invalid = layer => assert.equal(check('FAIL').frozenRunner[layer], 'invalid');
  assert.deepEqual(all.filter((_,i) => !approved[i].equals(retained[i])).sort(), changes);
  assert.deepEqual(all.filter((_,i) => !confirmed[i].equals(retained[i])),[backend]);
  put(backend,retained[all.indexOf(backend)]);
  invalid('worktree');
  install(probe);
  rmSync(join(root,backend));
  invalid('worktree');
  install(approved);
  git('add','--',...all);
  commit();
  assert.equal(check('PASS').frozenRunner.head,'reviewed');
  install(retained);
  const forward = check('PASS');
  assert.deepEqual(forward.frozenChanges,[...all].sort());
  assert.deepEqual(forward.frozenRunner,
    {baseline:'original',head:'reviewed',index:'reviewed',worktree:'retained'});
  for (const path of changes) {
    const i = all.indexOf(path);
    put(path,approved[i]);
    invalid('worktree');
    stage();
    put(path,retained[i]);
    invalid('index');
    put(path,Buffer.concat([retained[i],Buffer.from(' ')]));
    invalid('worktree');
    stage();
    put(path,retained[i]);
    invalid('index');
    stage();
    put(path,retained[i].toString().replaceAll('\n','\r\n'));
    invalid('worktree');
    rmSync(join(root,path));
    invalid('worktree');
    put(path,retained[i]);
    const id = git('rev-parse',':'+path);
    git('update-index','--cacheinfo','100755,'+id+','+path);
    invalid('index');
    git('update-index','--cacheinfo','100644,'+id+','+path);
    git('update-index','--skip-worktree',path);
    invalid('index');
    git('update-index','--no-skip-worktree',path);
  }
  assert.equal(check('PASS').frozenRunner.index,'retained');
  install(approved);
  invalid('worktree');
  install(retained);
  commit();
  assert.deepEqual(check('PASS').frozenRunner,
    {baseline:'original',head:'retained',index:'retained',worktree:'retained'});
  install(confirmed);
  assert.equal(check('PASS').frozenRunner.worktree,'confirmed');
  put(backend,Buffer.concat([confirmed[all.indexOf(backend)],Buffer.from(' ')]));
  invalid('worktree');
  install(confirmed);
  stage();
  assert.equal(check('PASS').frozenRunner.index,'confirmed');
  install(retained);
  invalid('worktree');
  stage();
  install(approved);
  stage();
  install(retained);
  invalid('index');
  git('add','--',backend);
  commit();
  stage();
  invalid('head');
});

test('saving a quality slot requires the exact store and service revision together', t => {
  const {root, budget, put, run} = fixture(t);
  const paths = ['enhancement_service', 'vela_enhancement_store'].map(name => src+'quality/'+name+'.dart');
  const original = paths.map(path => execFileSync('git',['show',budget.baseline.commit+':'+path],
    {cwd:import.meta.dirname,windowsHide:true}));
  const reviewed = paths.map(path => readFileSync(join(import.meta.dirname,'../..',path)));
  const git = (...args) => execFileSync('git',args,
    {cwd:root,encoding:'utf8',windowsHide:true,stdio:'pipe'}).trim();
  const commit = () => git('-c','user.name=Fixture','-c','user.email=fixture@users.noreply.github.com',
    '-c','commit.gpgsign=false','commit','-qm','fixture');
  const install = pair => paths.forEach((path,i) => put(path,pair[i]));
  const stage = () => git('add','--',...paths);
  function check(expected, invalidLayer) {
    const {checks,violations,summary} = run();
    const failures = violations.filter(v => v.rule === 'frozenPathLock');
    assert.equal(checks.frozenPathLock,expected,JSON.stringify(failures));
    assert.equal(summary.frozenOverride,undefined);
    if (invalidLayer) assert.equal(summary.frozenSlotSave[invalidLayer],'invalid',JSON.stringify(failures));
    return summary;
  }
  git('init','-q');
  put('.gitattributes','*.dart text eol=lf\n');
  install(original);
  git('add','.');
  commit();
  const base = git('rev-parse','HEAD');
  budget.baseline = {ref:base,commit:base};
  assert.deepEqual(check('PASS').frozenSlotSave,
    {baseline:'original',head:'original',index:'original',worktree:'original'});
  install(reviewed);
  assert.deepEqual(check('PASS').frozenChanges,paths);
  for (const [i,path] of paths.entries()) {
    put(path,original[i]);
    check('FAIL','worktree');
    put(path,Buffer.concat([reviewed[i],Buffer.from(' ')]));
    check('FAIL','worktree');
    put(path,reviewed[i].toString().replaceAll('\n','\r\n'));
    check('FAIL','worktree');
    rmSync(join(root,path));
    check('FAIL','worktree');
    put(path,reviewed[i]);
  }
  install([reviewed[1],reviewed[0]]);
  check('FAIL','worktree');
  install(reviewed);
  const extra = src+'quality/other.dart';
  put(extra,reviewed[0]);
  check('FAIL');
  rmSync(join(root,extra));

  git('add','--',paths[0]);
  check('FAIL','index');
  put(paths[1],'// staged drift\n');
  stage();
  install(reviewed);
  check('FAIL','index');
  stage();
  assert.deepEqual(check('PASS').frozenSlotSave,
    {baseline:'original',head:'original',index:'reviewed',worktree:'reviewed'});
  for (const path of paths) {
    const blob = git('rev-parse',':'+path);
    for (const mode of ['100755','120000']) {
      git('update-index','--cacheinfo',mode+','+blob+','+path);
      check('FAIL','index');
    }
    git('update-index','--force-remove','--',path);
    check('FAIL','index');
    git('add','--',path);
  }
  git('update-index','--skip-worktree',paths[1]);
  check('FAIL','index');
  git('update-index','--no-skip-worktree',paths[1]);
  install(original);
  check('FAIL','worktree');
  install(reviewed);
  commit();
  assert.deepEqual(check('PASS').frozenSlotSave,
    {baseline:'original',head:'reviewed',index:'reviewed',worktree:'reviewed'});
  install(original);
  stage();
  check('FAIL','index');
  install(reviewed);
  check('FAIL','index');
  stage();
  check('PASS');
  put(paths[0],original[0]);
  stage();
  commit();
  install(reviewed);
  stage();
  check('FAIL','head');
});

// Exercise the frozen rule in an isolated repository. Use the actual source bytes
// so a new product revision cannot silently replace a recorded SHA-256.
test('C3 frozen downloads require a complete, byte-exact revision per layer', async t => {
  const {root, budget, put, run} = fixture(t);
  const quality = src+'quality/';
  const paths = ['download_cancel_token', 'download_routes', 'enhancement_downloader',
    'enhancement_installer_service'].map(name => quality+name+'.dart');
  const [token, routes, downloader] = paths;
  const original = new Map(paths.filter(path => path !== routes).map(path => [path,
    execFileSync('git',['show',budget.baseline.commit+':'+path],{cwd:import.meta.dirname,windowsHide:true})]));
  const approved = new Map(paths.map(path => [path, readFileSync(join(import.meta.dirname,'../..',path))]));
  function git(...args) {
    return execFileSync('git',args,{cwd:root,encoding:'utf8',windowsHide:true,stdio:'pipe'}).trim();
  }
  const commit = () => git('-c','user.name=Fixture','-c','user.email=fixture@users.noreply.github.com',
    '-c','commit.gpgsign=false','commit','-qm','fixture');
  const stage = () => git('add','--',...paths);
  const install = () => { for (const [path,bytes] of approved) put(path,bytes); };
  const remove = path => rmSync(join(root,path));
  const expectLock = (expected, file) => {
    const {checks,violations,summary} = run();
    const failures = violations.filter(v => v.rule === 'frozenPathLock');
    assert.equal(checks.frozenPathLock,expected,JSON.stringify(failures));
    if (file) assert.ok(failures.some(v => v.file === file),JSON.stringify(failures));
    if (expected === 'PASS') assert.equal(summary.frozenOverride,undefined);
    return summary;
  };
  git('init','-q');
  put('.gitattributes','*.dart text eol=lf\n');
  for (const [path,bytes] of original) put(path,bytes);
  git('add','.');
  commit();
  const base = git('rev-parse','HEAD');
  budget.baseline = {ref:base,commit:base};
  await t.test('unchanged originals, including absent routes', () => {
    assert.deepEqual(expectLock('PASS').frozenChanges,[]);
  });
  await t.test('unchanged Git diff cannot mask an original with CRLF', () => {
    put(token,original.get(token).toString().replaceAll('\n','\r\n'));
    assert.equal(git('diff','--name-only','--',token),'');
    expectLock('FAIL',token);
    put(token,original.get(token));
  });
  await t.test('untracked routes with approved siblings', () => {
    install();
    assert.deepEqual(expectLock('PASS').frozenChanges,paths);
  });
  for (const path of paths) {
    await t.test('one extra byte in '+path, () => {
      put(path,Buffer.concat([approved.get(path), Buffer.from(' ')]));
      expectLock('FAIL',path);
      install();
    });
    await t.test('missing '+path, () => {
      remove(path);
      expectLock('FAIL',path);
      install();
    });
  }
  await t.test('no newline or BOM normalization', () => {
    put(token,approved.get(token).toString().replaceAll('\n','\r\n'));
    expectLock('FAIL',token);
    put(token,Buffer.concat([Buffer.from([0xef,0xbb,0xbf]),approved.get(token)]));
    expectLock('FAIL',token);
    install();
  });
  await t.test('swapped, mixed and misnamed inputs', () => {
    put(token,approved.get(downloader));
    put(downloader,approved.get(token));
    expectLock('FAIL',token);
    install();
    put(downloader,original.get(downloader));
    expectLock('FAIL',downloader);
    install();
    const moved = quality+'moved.dart';
    renameSync(join(root,routes),join(root,moved));
    expectLock('FAIL',moved);
    renameSync(join(root,moved),join(root,routes));
  });
  await t.test('fifth path and runner still frozen', () => {
    for (const path of [quality+'another.dart', 'apps/vela_desktop/windows/runner/other.cpp']) {
      put(path,approved.get(token));
      expectLock('FAIL',path);
      remove(path);
    }
  });
  await t.test('partial staging and changes hidden beneath reviewed checkout', () => {
    git('add','--',token);
    expectLock('FAIL');
    put(token,'// staged\n');
    stage();
    install();
    expectLock('FAIL',token);
    stage();
    expectLock('PASS');
  });
  await t.test('index executable, symlink, deletion and unresolved merge', () => {
    const blob = git('rev-parse',':'+routes);
    for (const mode of ['100755','120000']) {
      git('update-index','--cacheinfo',mode+','+blob+','+routes);
      expectLock('FAIL',routes);
    }
    git('update-index','--force-remove','--',routes);
    expectLock('FAIL',routes);
    execFileSync('git',['update-index','--index-info'],{cwd:root,windowsHide:true,
      input:`100644 ${blob} 1\t${routes}\n100644 ${blob} 2\t${routes}\n`});
    expectLock('FAIL',routes);
    stage();
    expectLock('PASS');
  });
  await t.test('redirected checkout directory cannot supply approved bytes', () => {
    const current = join(root,quality.slice(0,-1)), saved = join(root,'saved');
    renameSync(current,saved);
    symlinkSync(saved,current,'junction');
    try {
      expectLock('FAIL',token);
    } finally {
      unlinkSync(current);
      renameSync(saved,current);
    }
  });
  await t.test('a reviewed index cannot conceal a full worktree rollback', () => {
    for (const [path,bytes] of original) put(path,bytes);
    remove(routes);
    expectLock('FAIL',routes);
    install();
    git('update-index','--assume-unchanged','--',token);
    expectLock('FAIL',token);
    git('update-index','--no-assume-unchanged','--',token);
    assert.deepEqual(expectLock('PASS').frozenDownloads,
      {baseline:'original',head:'original',index:'reviewed',worktree:'reviewed'});
  });
  await t.test('committed approved set and subsequent index-only deletion', () => {
    commit();
    expectLock('PASS');
    git('update-index','--force-remove','--',routes);
    expectLock('FAIL',routes);
    stage();
  });
  await t.test('committed drift cannot hide behind approved index and checkout', () => {
    put(token,'// committed\n');
    stage();
    commit();
    install();
    stage();
    expectLock('FAIL',token);
  });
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
function shellFixture(t) {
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
  const check = (label, text, expected = 'FAIL', changes = {}, diagnostic) => t.test(label, () => {
    budget.shellProtection = {...protection,...changes};
    dart(file,text);
    const {status,checks,violations} = run();
    if (expected === 'FAIL') assert.equal(status, 'FAIL');
    const failures = violations.filter(v => v.rule === 'frozenPathLock');
    assert.equal(checks.frozenPathLock,expected,JSON.stringify(failures));
    if (expected === 'FAIL') assert.ok(failures.some(v => v.file === src+file),JSON.stringify(failures));
    if (diagnostic) assert.deepEqual(failures.map(v => v.snippet), [diagnostic]);
  });
  return {base, shell, names, ranges, check};
}

// E1 rejects unapproved structure even when a particular execution would be harmless.
function mutations(t) {
  const {shell, check} = shellFixture(t);
  const anchor = 'onPlayLocalTarget: (target) async {';
  const enter = code => shell.replace(anchor, () => anchor+' '+code);
  const before = code => shell.replace('final streamWidget =', 'var streamWidget =')
    .replace('return Offstage(', () => code+' return Offstage(');
  const branch = code => before('if (discoveryActive) { '+code.replaceAll('WRITE',write+';')+' }');
  const write = 'streamWidget = const StreamWorkspace()';
  const child = code => shell.replace('child: streamWidget,', 'child: '+code+',');
  const prefix = 'Widget _buildOnlineSourcesWorkspace(BuildContext context) => ';
  const start = shell.indexOf(prefix) + prefix.length, end = shell.indexOf('\n  );', start) + 4;
  const workspace = shell.slice(start,end);
  assert.ok(workspace.startsWith('StreamWorkspace(') && shell[end] === ';');
  const project = expr => shell.slice(0,start) +
    expr.replace(/\bB\b/g,'const SizedBox()').replace(/\bW\b/,() => workspace) + shell.slice(end);
  async function cases(transform, line, codes, group = transform.name) {
    for (const code of codes) {
      const text = transform(code);
      assert.notEqual(text, shell);
      await check(group+' '+code, text, line ? 'FAIL' : 'PASS', {},
        line && 'Changed executable OSD block or scope at baseline line '+line);
    }
  }
  const local = (name, fn, reject, inputs) => cases(fn, reject ? 1729 : null, inputs, name);
  return {shell, check, enter, branch, before, child, write, project, cases, local};
}

test('shell protection follows members and keeps the ordered baseline blocks', async t => {
  const {base, shell, names, ranges, check} = shellFixture(t);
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

test('shell OSD ranges retain executable tokens and their declaring scopes', async t => {
  const {base, ranges, check} = shellFixture(t);
  const original = base.split('\n');
  function block(line) {
    const [,end] = ranges.find(([start]) => start === line);
    return original.slice(line-1,end).join('\n');
  }
  const changed = (label, line, text) => check(label, text, 'FAIL', {},
    'Changed executable OSD block or scope at baseline line ' + line);
  const body = block(593);
  const wrap = (left, right) => base.replace(body, [left, body, right].join('\n'));
  const field = block(280);
  const extra = [
    '  /* before a field /* } */ */',
    '  void _extra<T>({bool enabled = false}) {',
    "    final example = r'''class Other { void dispose() {} }''';",
    '  }',
    '  int get _value => 1;',
    '  set _value(int next) {}',
    '',
  ].join('\n');
  await check('new members, comments and shifted lines outside ranges',
    '// shifted\n' + base.replace(field, extra + field), 'PASS');
  await check('comments and strings mentioning a call outside the range',
    base.replace(body, "    // _ticker.dispose();\n    final label = '_ticker.dispose();';\n" + body), 'PASS');
  await check('ordinary conditional keeps the enclosing member', wrap('    if (mounted) {', '    }'), 'PASS');
  await changed('only copy inside a block comment', 593, wrap('/*', '*/'));
  await changed('only copy inside nested comments', 593, wrap('/* outer /*', '*/ end */'));
  await changed('outer comment remains open after nested comment', 593, wrap('/* /* inner */', '*/'));
  // Valid inline literals lose the original line anchors. Also reject
  // unfinished single-line strings that still contain the exact block.
  for (const quote of ["'", '"']) {
    await check('inline literal ' + quote, base.replace(field,
      '  final example = ' + quote + field + quote + ';'));
  }
  for (const quote of ["'", '"', "'''", '"""', "r'''", 'r"""']) {
    await changed('only copy in literal delimited by ' + quote, 593,
      wrap('    final example = ' + quote, quote + ';'));
  }
  await changed('interpolation cannot supply the original code', 593,
    wrap("    final example = '''${() {", "    }}''';"));
  await changed('method body moved into a new dead method', 593,
    wrap('  }\n  void _dead() {', '  }\n  void _tail() {'));
  await changed('method body hidden inside a local function', 593,
    wrap('    void _dead() {', '    }'));
  await changed('annotation does not name the method', 593,
    wrap('  }\n  @dispose()\n  void _dead() {', '  }\n  void _tail() {'));
  await changed('field moved into a method', 280,
    base.replace(field, '  void _dead() {\n' + field + '\n  }'));
  await changed('field moved to the preceding class', 154,
    base.replace(block(154), '').replace('\n}\n', '\n' + block(154) + '\n}\n'));
  const otherClass = [
    'class Other {',
    '  Widget _buildShell() {',
    '    return StreamWorkspace(',
    ...original.slice(1725,1735),
    '    );',
    '  }',
    '}',
  ].join('\n');
  await changed('identically named method in another class', 1729,
    base.replace(block(1729), original.slice(1729,1733).join('\n')) + '\n' + otherClass);
  await changed('field initializer attributed to a different field', 257,
    base.replace('ShellShortcutDispatcher _shortcutDispatcher =', 'ShellShortcutDispatcher _other ='));
  await changed('arrow method has a different owner', 1224,
    base.replace('_buildOnlineSourcesWorkspace(BuildContext context)', '_other(BuildContext context)'));
  await changed('closing brace belongs to another lifecycle method', 566,
    base.replace('void didChangeAppLifecycleState(', 'void _other('));
  await changed('first half of a range spanning several methods moves', 1140,
    base.replace('void _openEpisodeQueue()', 'void _other()'));
  // The same statement occurs six times at this indentation. Move just the
  // protected instance without changing the raw count or the search order.
  const moved = [...original];
  moved[1257] = '';
  moved.splice(1279, 0, block(1258));
  await changed('repeated statement moved to adjacent method', 1258, moved.join('\n'));
  await changed('second executable copy with different indentation', 593,
    base.replace(body, body + '\n' + body.replaceAll('    ', '      ')));
  await check('duplicate executable copy', wrap(body, ''));
  await check('duplicate raw copy inside comment', wrap('/*', '*/\n' + body));
  await check('missing executable block', base.replace(body, ''));
  const next = block(613);
  await check('unchanged blocks in reverse order',
    base.replace(body, '__SWAP__').replace(next, body).replace('__SWAP__', next));
});

test('current shell distinguishes member identity, closure paths and per-member copies', async t => {
  const {shell, check} = shellFixture(t);
  const reject = (label, line, text) => check(label, text, 'FAIL', {},
    'Changed executable OSD block or scope at baseline line ' + line);
  function edit(text, anchor, replacement) {
    assert.equal(text.split(anchor).length, 2, anchor);
    return text.replace(anchor, replacement);
  }
  const field = '  String? _lastSyncedThumbLocator;';
  await check('metadata on a protected field', edit(shell, field,
    '  @Deprecated("old")\n' + field), 'PASS');
  await check('stacked and qualified metadata', edit(shell, field,
    '  @visibleForTesting\n  @docs.Note.named("old")\n' + field), 'PASS');
  await check('generic metadata on a protected field', edit(shell, field,
    '  @Note<String>()\n' + field), 'PASS');
  await check('stacked named annotation with nested type arguments', edit(shell, field,
    '  @Deprecated("old") @Note<Map<String, int>>.named((1, [2, 3]))\n' + field), 'PASS');
  const call = '    _shortcutDispatcher.cancelHeldShortcuts();';
  const save = '    _workspaceCoordinator.navigation.saveSearch();';
  const control = call + '\n' + save;
  await reject('arrow local function hides a statement', 1258,
    edit(shell, control, '    void dead() =>\n' + control));
  for (const [label, expression] of [
    ['map literal', '<int, int>{}.isEmpty'],
    ['generic call', 'flag<int, String>()'],
    ['nested type arguments', 'flag<Map<String, int>, List<int>>()'],
  ]) {
    await reject('type argument comma inside an arrow with ' + label, 1258,
      edit(shell, control, [
        '    bool flag<T, U>() => true;',
        '    void dead() => ' + expression + ' ? _dismissTextInput() :',
        control,
      ].join('\n')));
  }
  await check('comparisons leave the next statement outside the arrow', edit(shell, control, [
    '    bool less(int a, int b) => a < b;',
    '    bool both(int a, int b, int c, int d) => a < b && c > d;',
    control,
  ].join('\n')), 'PASS');
  await check('neighboring arrow expressions end before the protected statement',
    edit(shell, control, [
      '    void done() => print(1);',
      '    final tasks = [() => [1, 2], () => (1, 2)];',
      '    tasks.map((f) => f());',
      control,
    ].join('\n')), 'PASS');
  const ctor = name => '  }\n  _VelaShellPageState();\n  _VelaShellPageState.' + name + '() {';
  const lifecycle = '  }\n\n  @override\n  void dispose() {';
  await reject('named constructor takes the lifecycle closing brace', 566,
    edit(shell, lifecycle, ctor('didChangeAppLifecycleState') + '\n' + lifecycle));
  const queue = '    _dismissTextInput();\n\n    _osdHideTimer?.cancel();';
  await reject('named constructor takes the episode queue body', 1140,
    edit(shell, queue, '    _dismissTextInput();\n' + ctor('_openEpisodeQueue') + '\n    _osdHideTimer?.cancel();'));
  const workspace = 'Widget _buildOnlineSourcesWorkspace(BuildContext context) => ';
  const wrapped = edit(shell, workspace, workspace + '_discard(() { return ');
  const end = '    returnRefreshListenable: _streamWorkspaceRefresh,\n  );';
  await reject('block closure inside an arrow member', 1224, edit(wrapped, end,
    end + ' });\n  Widget _discard(Widget Function() f) => const SizedBox();'));
  const arrow = edit(shell, workspace, workspace + '_discard(() => ');
  await reject('arrow closure inside an arrow member', 1224, edit(arrow, end,
    end.replace(');', '));') + '\n  Widget _discard(Widget Function() f) => const SizedBox();'));
  const discardMap = edit(shell, workspace,
    workspace + '_discard(() => <int, int>{}.isEmpty ? const SizedBox() : ');
  await reject('map literal inside a discarded arrow callback', 1224, edit(discardMap, end,
    end.replace(');', '));') + '\n  Widget _discard(Widget Function() f) => const SizedBox();'));
  const callback = 'onPlayLocalTarget: (target) async {';
  const challenge = '                            .streamWebViewChallenge,';
  const stream = 'final streamWidget = StreamWorkspace(';
  await check('unrelated member and line shifts keep the callback host',
    edit(shell, field, '  void _extra() {}\n\n' + field), 'PASS');
  const start = shell.indexOf(callback);
  const finish = shell.indexOf(challenge, start);
  assert.ok(start >= 0 && finish > start);
  const args = shell.slice(start, finish + challenge.length);
  const empty = edit(shell, args, 'onPlayLocalTarget: (target) async {},\n' +
    '    webViewChallengeListenable: ctrl.streamPlaybackSession.streamWebViewChallenge,');
  for (const host of ['', 'otherFn']) {
    const sibling = 'final unused = ' + host + '(' + args.replace('(target)', '(dynamic target)') + '\n  );';
    await reject('same callback moved to sibling ' + (host || 'record'), 1729,
      edit(empty, stream, sibling + '\n  ' + stream));
  }
  for (const label of ['task', 'onPlayLocalTarget']) {
    const nested = edit(shell, callback, callback + '\n  final unused = (' + label + ': () async {');
    await reject('nested record callback named ' + label, 1729, edit(nested, challenge,
      challenge + '\n  ); },\n  webViewChallengeListenable: ctrl.streamPlaybackSession.streamWebViewChallenge,'));
  }
  const consume = 'child: streamWidget,', tree = 'return Offstage(';
  const spare = 'final unused = StreamWorkspace(' + args + '); ';
  await reject('unused earlier workspace', 1729, edit(empty, stream, spare + stream));
  await reject('unused qualified workspace', 1729, edit(empty, stream, 'final unused = Other.StreamWorkspace(' + args + '); ' + stream));
  await reject('unused later workspace', 1729, edit(empty, tree, spare + tree));
  await reject('qualified host', 1729, edit(shell, stream, 'final streamWidget = Other.StreamWorkspace('));
  await reject('different child', 1729, edit(shell, consume, 'child: StreamWorkspace(),'));
  await reject('different consumption path', 1729, edit(shell, consume, 'child: Center(child: streamWidget),'));
  await reject('dead declaration', 1729, edit(shell, stream, 'return const SizedBox(); ' + stream));
  for (const prefix of ['', 'Widget local() ', 'final local = () ']) {
    const nested = edit(shell, stream, prefix + '{ ' + stream);
    await reject('shadowed binding ' + prefix, 1729, edit(nested, tree,
      (prefix ? 'return const SizedBox(); ' : '') + '}; final streamWidget = StreamWorkspace(); ' + tree));
  }
  await check('binding rename', shell.replaceAll('streamWidget', 'renamed'), 'PASS');
  await check('unrelated constructor', edit(shell, field, '  Widget helper() => StreamWorkspace();\n' + field), 'PASS');
  await reject('extra workspace', 1729, edit(shell, stream, 'final extra = StreamWorkspace(); ' + stream));
  await check('constructor comment', edit(shell, stream, stream.replace('(', ' /* host */ (')), 'PASS');
  await reject('conditional return', 1729, edit(shell, tree, 'if (mounted) return const SizedBox(); ' + tree));
  const note = '@Note<int>.named((1, [2, 3]))', compare = '@Note<int>.named(3 > 2)';
  for (const type of ['@deprecated int', '@Deprecated("old") int', note + ' int', compare + ' int',
    '@deprecated (int, String)', '{required (int, {String name}) value}'].map(p => 'void Function(' + p + ')').concat(
      ['void Function<@Deprecated("old") T>(T)', 'void Function<' + compare + ' T>(T)'])) {
    await reject('annotated generic ' + type, 1258, edit(shell, control,
      '    void dead() => flag<int, ' + type + '>() ? _dismissTextInput() :\n' + control));
  }
  for (const test of ['x is Map<int, String>', 'x is! prefix.Map<int, String>', '(x as prefix.Map<int, String>).isEmpty',
    'flag<int, String> == other', 'flag<int, String> != other', '<int, String>{}.isEmpty']) {
    await reject('type context ' + test, 1258, edit(shell, control,
      '    void dead() => ' + test + ' ? _dismissTextInput() :\n' + control));
  }
  await reject('cast type context', 1258, edit(shell, control,
    '    void dead() => x as prefix.Map<int, String> ??\n' + control));
  const nestedNote = '@docs.Note<void Function(' + note + ' int)>.named(1)';
  for (const meta of ['@Note<void Function(int)>.named(1)', '@Note<void Function(@deprecated int)>.named(1)', nestedNote])
    await check('field ' + meta, edit(shell, field, '  ' + meta + '\n' + field), 'PASS');
  await reject('annotated local field', 280, edit(shell, field, '  void dead() { ' + nestedNote + '\n' + field + '\n  }'));
  const result = (left, right = '') => edit(edit(shell, workspace, workspace + left), end, end.slice(0,-1) + right + ';');
  const box = 'const SizedBox()', pair = '(' + box + ', ';
  for (const comparison of ['() => 1 < double.infinity, double.infinity > 0', '() => (a < b), (c > d)',
    '() => x.a < x.b, x.c > x.d', '() => a < b, c > -d', '() => a < b, c > d', '() => 1 < a, b > [0].first',
    '() => a < b, c > {0}.first', '1 < a, b > 0']) {
    const text = result('(' + comparison + ' ? ', ' : ' + box + ').$2');
    if (comparison === '() => 1 < double.infinity, double.infinity > 0') await check(comparison, text, 'PASS');
    else await reject(comparison, 1224, text);
  }
  await reject('discard annotated map', 1224, result('_discard(() => <int, void Function(@deprecated int)>{}.isEmpty ? ', ' : ' + box + ')'));
  await reject('uninvoked record closure', 1224, result('(() => ', ', ' + box + ').$1'));
  await check('selected workspace', result(pair, ').$2'), 'PASS');
  await check('grouped projection', result('(' + pair, ')).$2'), 'PASS');
  await reject('other record field', 1224, result(pair, ').$1'));
  await check('transparent groups', result('((', '))'), 'PASS');
  await reject('discard projection', 1224, result('_discard(' + pair, ').$2)'));
  await reject('discard direct call', 1224, result('_discard(', ')'));
  await reject('qualified arrow host', 1224, result('Other.'));
  await reject('dead then branch', 1224, result('false ? ', ' : ' + box));
  await reject('grouped false condition', 1224, result('((false)) ? ', ' : ' + box));
  await reject('dead else branch', 1224, result('true ? ' + box + ' : '));
  await reject('live branch', 1224, result('true ? ', ' : ' + box));
  const mutable = edit(shell, stream, 'var streamWidget = StreamWorkspace(');
  for (const op of ['=', '??=', '+=', '>>=']) {
    await reject('overwritten binding ' + op, 1729, edit(mutable, tree,
      'streamWidget ' + op + ' const StreamWorkspace(); ' + tree));
  }
  await reject('unchanged mutable binding', 1729, mutable);
  await reject('write in nested block', 1729, edit(mutable, tree, '{ streamWidget = StreamWorkspace(); } ' + tree));
  await reject('comparison preserves binding', 1729, edit(mutable, tree, 'if (streamWidget == null) return ' + box + '; ' + tree));
  await reject('unreachable callback body', 1729, edit(shell, callback, callback + ' return;'));
  await reject('constant exit', 1729, edit(shell, tree, 'if (true) return ' + box + '; ' + tree));
  await reject('constant block exit', 1729, edit(shell, tree, 'if (true) { return ' + box + '; } ' + tree));
  const deadBlock = edit(shell, stream, 'return ' + box + '; { ' + stream);
  const treeEnd = deadBlock.indexOf('\n                    },', deadBlock.indexOf(consume));
  assert.ok(treeEnd > deadBlock.indexOf(tree));
  await reject('dead child block', 1729, deadBlock.slice(0,treeEnd) + ' }' + deadBlock.slice(treeEnd));
  await reject('conditional block exit', 1729, edit(shell, tree, 'if (mounted) { return ' + box + '; } ' + tree));
  await reject('conditional callback exit', 1729, edit(shell, callback, callback + ' if (mounted) { return; }'));
  const emptyType = 'void Function(@deprecated ())';
  for (const expression of ['flag<int, ()>()', 'flag<int, ' + emptyType + '>()', '(flag)<int, String>()',
    '[flag][0]<int, String>()', '(<A,B>() => true)<int, String>()',
    'await <int, Future<bool>>{0: Future.value(true)}[0]!']) {
    await reject('generic expression ' + expression, 1258, edit(shell, control,
      '    bool flag<A,B>() => true; void dead() async => ' + expression + ' ? _dismissTextInput() :\n' + control));
  }
  await check('empty record metadata', edit(shell, field, '  @Note<' + emptyType + '>.named(1)\n' + field)
    + '\nclass Note<T> { const Note.named(int n); }', 'PASS');
  for (const comparison of ['(a) < b, c > d', 'a[0] < b, c > d',
    'double.negativeInfinity < double.infinity, double.infinity > .5']) {
    const text = result('(() => ' + comparison + ' ? ', ' : ' + box + ').$2');
    if (comparison === 'double.negativeInfinity < double.infinity, double.infinity > .5') await check(comparison, text, 'PASS');
    else await reject(comparison, 1224, text);
  }
  const project = suffix => result('(' + pair, '), ' + box + ')' + suffix);
  await check('chained projection', project('.$1.$2'), 'PASS');
  for (const suffix of ['.$1.$1', '.$2']) await reject('wrong projection ' + suffix, 1224, project(suffix));
  await check('explicit new', result('new '), 'PASS');
  await reject('qualified new', 1224, result('new Other.'));
  const beforeTree = ');\n                      ' + tree;
  const grouped = edit(edit(shell, stream, 'final streamWidget = (StreamWorkspace('), beforeTree, ')' + beforeTree);
  await check('grouped initializer', grouped, 'PASS');
  await reject('unused grouped initializer', 1729, edit(edit(grouped, 'final streamWidget = (', 'final unused = ('),
    tree, 'final streamWidget = StreamWorkspace(); ' + tree));
  await check('explicit new initializer', edit(shell, stream, 'final streamWidget = new StreamWorkspace('), 'PASS');
  await reject('qualified new initializer', 1729, edit(shell, stream, 'final streamWidget = new Other.StreamWorkspace('));
  const write = 'streamWidget = const StreamWorkspace()', active = 'if (discoveryActive) ';
  for (const stmt of [active + write + ';', active + '{ ' + write + '; }',
    active + '{ ' + write + '; } else return ' + box + ';', '(' + write + ');',
    active + '{} else { ' + write + '; }', 'use(' + write + ');', active + 'streamWidget ??= StreamWorkspace();',
    'void replace() { ' + write + '; } replace();', 'if (false) {} else ' + active + write + ';']) {
    await reject('conditional or nested assignment ' + stmt, 1729, edit(mutable, tree, stmt + ' ' + tree));
  }
  for (const decl of ['StreamWorkspace streamWidget', 'late StreamWorkspace streamWidget', 'var streamWidget',
    'var first, streamWidget', 'var streamWidget = StreamWorkspace()']) {
    await reject('shadow ' + decl, 1729, edit(shell, tree,
      '{ ' + decl + '; ' + write + '; assert(!streamWidget.embedded); } ' + tree));
  }
  for (const local of ['void local(StreamWorkspace streamWidget) { ' + write + '; }',
    'void local({required StreamWorkspace streamWidget}) { ' + write + '; }',
    'final local = (streamWidget) => ' + write + ';', 'if (false) ' + write + ';']) {
    await reject('preserved binding ' + local, 1729, edit(shell, tree, local + ' ' + tree));
  }
  const hidden = deadBlock.slice(0,treeEnd).replace('return ' + box + '; { ' + stream, 'if (false) { ' + stream);
  await reject('unreachable declaration and tree', 1729, hidden + ' } return ' + box + ';' + deadBlock.slice(treeEnd));
  const inCallback = stmt => edit(shell, callback, callback + ' ' + stmt);
  for (const stmt of ['if (false) {} else { return; }', 'if (mounted) { return; } else { return; }',
    'if (true) { return; }', 'if (mounted) throw 1; else return;', 'if (false) return; else throw 1;',
    'if (mounted) return; else if (discoveryActive) { throw 1; } else return;', 'throw 1;']) {
    await reject('callback exits ' + stmt, 1729, inCallback(stmt));
  }
  for (const stmt of ['if (mounted) return;', 'if (mounted) { return; }', 'if (false) { return; }',
    "if (mounted) { return; } else { debugPrint('ok'); }", 'if (mounted) throw 1; else if (mounted) return;',
    'if (true) {} else throw 1;']) await reject('live callback ' + stmt, 1729, inCallback(stmt));
  for (const condition of ['f!<int, String>.call()', 'f!<int, String> == yes', 'f!<int, String> != yes',
    '(f!)<int, String>.call()', 'f!<int, String>()', '!<int, String>{}.isEmpty']) {
    await reject('assertion or negation ' + condition, 1258, edit(shell, control,
      '    bool yes() => true; void dead(bool Function<A,B>()? f) => ' + condition + ' ? _dismissTextInput() :\n' + control));
  }
  for (const comparison of ['!a < b, c > d', 'a! < b, c > d'])
    await reject(comparison, 1224, result('(() => ' + comparison + ' ? ', ' : ' + box + ').$2'));
  const inner = '), ' + box + ')';
  await check('group between projections', result('((' + pair, inner + '.$1).$2'), 'PASS');
  await check('groups around both projections', result('(((' + pair, inner + ').$1).$2'), 'PASS');
  for (const suffix of ['.$1).$1', '.$2)'])
    await reject('grouped wrong field ' + suffix, 1224, result('((' + pair, inner + suffix));
  const copied = edit(shell, control, [call, '    () {', call, '    }();', save].join('\n'));
  await reject('deleting a call elsewhere cannot offset a copy in a child closure', 1258,
    edit(copied, call + '\n    if (quick) {', '    (_shortcutDispatcher).cancelHeldShortcuts();\n    if (quick) {'));
});

test('Analyzer local flow, lexical scopes and returned expressions', async t => {
  const {shell, check} = shellFixture(t);
  function sample(group, label, text, line = 1729) {
    assert.notEqual(text, shell);
    return check(group + ' ' + label, text, line ? 'FAIL' : 'PASS', {},
      line && 'Changed executable OSD block or scope at baseline line ' + line);
  }
  const callback = 'onPlayLocalTarget: (target) async {';
  const enter = code => shell.replace(callback, callback + ' ' + code);
  for (const statement of [
    "(throw StateError('stop'));", "if (true) (throw StateError('stop'));",
    "if (mounted) { return; } else (throw StateError('stop'));",
    '((throw 1));', '(mounted ? throw 1 : (throw 2));', 'try {} finally { (throw 1); }',
  ]) await sample('E', statement, enter(statement), 1729);
  for (const test of ['mounted', 'false'])
    await sample('E', test, enter("if (" + test + ") (throw StateError('stop'));"));
  const anchor = '    _shortcutDispatcher.cancelHeldShortcuts();\n    _workspaceCoordinator.navigation.saveSearch();';
  for (const expr of ['!!<int, String>{}.isEmpty', '! !<int, String>{}.isEmpty', '!(!<int, String>{}.isEmpty)',
    '!!!<int, String>{}.isEmpty', '!!f!<int, String>.call()', 'f!<int, String>.call()']) {
    await sample('G', expr, shell.replace(anchor,
      '    void hidden(bool Function<A,B>()? f) => ' + expr + ' ? _dismissTextInput() :\n' + anchor), 1258);
  }
  const mutable = shell.replace('final streamWidget =', 'var streamWidget =');
  const beforeReturn = stmt => mutable.replace('return Offstage(', stmt + ' return Offstage(');
  const param = 'StreamWorkspace streamWidget = const StreamWorkspace()';
  const write = 'streamWidget = const StreamWorkspace()';
  for (const stmt of [
    'void local([' + param + ']) {}', 'void local({' + param + '}) {}',
    '{ @deprecated StreamWorkspace streamWidget; ' + write + '; }',
    'for (var streamWidget in const [StreamWorkspace()]) { ' + write + '; }',
    'for (var streamWidget = StreamWorkspace(); mounted;) { ' + write + '; }',
    'if (value case var streamWidget) { ' + write + '; }',
  ]) await sample('S', stmt, beforeReturn(stmt));
  const prefix = 'Widget _buildOnlineSourcesWorkspace(BuildContext context) => ';
  const suffix = '    returnRefreshListenable: _streamWorkspaceRefresh,\n  )';
  const start = shell.indexOf(prefix) + prefix.length, end = shell.indexOf(suffix, start) + suffix.length;
  const workspace = shell.slice(start, end);
  assert.ok(workspace.startsWith('StreamWorkspace(') && shell[end] === ';');
  function project(template) {
    const expression = template.replace(/\bB\b/g, 'const SizedBox()').replace(/\bW\b/, () => workspace);
    return shell.slice(0,start) + expression + shell.slice(end);
  }
  for (const expr of [
    '(B, (W)).$2', '((B, W), (B, B)).$1.$2', '(((B, W), B).$1).$2',
    '(true ? (B, W) : (B, B)).$2', '(mounted ? (B, W) : (B, B)).$2',
    '(mounted ? (slot: W,) : (slot: B,)).slot', 'W..toString()',
    '(switch (mounted) { true => (B, W), false => (B, B), }).$2',
    '(mounted ? (B, W) : throw 1).$2', '((slot: (B, W),).slot).$2',
    '(B, (slot: W,)).$2.slot', 'null ?? W', 'W ?? B', '(null ?? (B, W)).$2',
    'switch (true) { false => B, _ => W }', 'switch (mounted) { _ when mounted => W, _ => B }',
    '(mounted ? (B, B) : (B, W)).$2', '(switch (mounted) { true => (slot: W,), _ => throw 1 }).slot',
  ]) await sample('P', expr, project(expr), [
    '(B, (W)).$2', '((B, W), (B, B)).$1.$2', '(((B, W), B).$1).$2',
    '((slot: (B, W),).slot).$2', '(B, (slot: W,)).$2.slot',
  ].includes(expr) ? null : 1224);
  for (const expr of [
    '(B, (W)).$1', '(false ? (B, W) : (B, B)).$2', '_discard((B, (W)).$2)', 'B..discard(W)',
    'switch (true) { false => W, _ => B, }', 'switch (mounted) { _ when false => W, _ => B, }',
    '(W, (throw 1)).$1', '((throw 1), W).$2', '(B, (slot: W,)).$1',
    '(mounted ? (B, W) : (B, B)).$1', '(true ? (slot: B,) : (slot: W,)).slot',
    'B ?? W', '((B, B) ?? (B, W)).$2', '(switch (mounted) { true => (B, W), _ => (B, B) }).$1',
  ]) await sample('P', expr, project(expr), 1224);
  for (const stmt of [
    'switch (mounted) { case true: return; case false: throw 1; }',
    'switch (mounted) { case true: throw 1; default: return; }',
    'if (!false) return;', 'try { return; } catch (e) { throw e; }',
  ]) await sample('F', stmt, enter(stmt), 1729);
  for (const stmt of [
    'try {} catch (streamWidget) { WRITE; }',
    'switch (value) { case var streamWidget: WRITE; }',
    '{ var (streamWidget, _) = value; WRITE; }', '{ var [streamWidget] = value; WRITE; }',
    'void local([' + param + ']) { WRITE; }',
  ]) await sample('D', stmt, beforeReturn(stmt.replace('WRITE', write)));
  for (const stmt of ['(streamWidget, _) = value;', 'for (streamWidget in values) {}',
    'mounted ? (' + write + ') : null;']) await sample('W', stmt, beforeReturn(stmt), 1729);
  for (const op of ['-=', '*=', '/=', '~/=', '%=', '<<=', '>>>=', '&=', '^=', '|='])
    await sample('assignment', op, beforeReturn('streamWidget ' + op + ' value;'), 1729);
  const treeEnd = shell.indexOf('\n                    },',shell.indexOf('child: streamWidget,'));
  assert.ok(treeEnd > shell.indexOf('return Offstage('));
  const inTry = shell.slice(0,treeEnd).replace('return Offstage(', 'try { return Offstage(');
  for (const [exit, line] of [['return const SizedBox();',1729], ['if (mounted) return const SizedBox();',undefined]])
    await sample('finally', exit, inTry + ' } finally { ' + exit + ' }' + shell.slice(treeEnd), line);
  await sample('conditional null', '(true ? B : null) ?? W', project('(true ? B : null) ?? W'), 1224);
  await check('recovered syntax alone cannot pass', shell+'\nclass Broken {','FAIL',{},'Incomplete shell protection');
  for (const stmt of ['++streamWidget;', 'streamWidget--;', '[streamWidget] = value;',
    'if (value case _ when (' + write + ') == null && false) {}',
    'for (var streamWidget in [' + write + ']) {}', 'true && (' + write + ') == null;'])
    await sample('write', stmt, beforeReturn(stmt), 1729);
  for (const stmt of ['false && (' + write + ') == null;', 'true || (' + write + ') == null;',
    '1 ?? (' + write + ');', 'for (var [streamWidget] in values) { ' + write + '; }'])
    await sample('shadow or short circuit', stmt, beforeReturn(stmt));
});
import { existsSync } from 'node:fs';
import { delimiter } from 'node:path';
import { pathToFileURL } from 'node:url';
import { closeShellParser, parseShell, shellParserPid } from './arch_shell_worker.mjs';
test.after(closeShellParser);
test('R01 temporary checked repo needs no package config', async t => {
  const {shell, check} = shellFixture(t);
  await check('use the tool checkout', shell, 'PASS');
  assert.ok(shellParserPid() > 0);
});
test('R02 pre-budget fixture never starts a VM', t => {
  closeShellParser();
  const {root} = fixture(t);
  passes(runArchGuard({repoRoot:root}));
  assert.equal(shellParserPid(), undefined);
});
function gone(pid) {
  assert.ok(Number.isInteger(pid) && pid > 0);
  for (let i = 0; i < 100; i++) {
    try { process.kill(pid, 0); }
    catch (error) { assert.equal(error.code, 'ESRCH'); return; }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 25);
  }
  assert.fail('Parser still running ' + pid);
}

// Isolate tool-side files from the checked repository. Faults are injected
// only in disposable copies; the production API has no parser override.
const checkout = join(import.meta.dirname, '../..');
const packageFile = 'packages/vela_core/.dart_tool/package_config.json';
async function isolated(t, mode, script) {
  const root = mkdtempSync(join(tmpdir(), 'vela AST 本地 '));
  t.after(() => rmSync(root, {recursive:true, force:true}));
  const tool = join(root, 'tool/vela_qa_mcp');
  mkdirSync(tool, {recursive:true});
  for (const name of ['arch_guard.mjs','arch_rules.mjs','arch_dart.mjs','arch_shell_worker.mjs','arch_shell_ast.dart'])
    writeFileSync(join(tool,name),readFileSync(join(import.meta.dirname,name)));
  const config = JSON.parse(readFileSync(join(checkout, packageFile)));
  if (mode === 'analyzer') config.packages.find(p => p.name === 'analyzer').rootUri = './absent';
  if (mode === 'sdk') delete config.flutterRoot;
  const file = join(root, mode === 'desktop' ? packageFile.replace('packages/vela_core','apps/vela_desktop') : packageFile);
  if (mode !== 'missing') {
    mkdirSync(dirname(file), {recursive:true});
    writeFileSync(file, JSON.stringify(config));
  }
  const pidFile = join(root,'pid');
  if (script) writeFileSync(join(tool,'arch_shell_ast.dart'), [
    "import 'dart:io';", "import 'dart:convert';", "Future<void> main() async {",
    "File('pid').writeAsStringSync('$pid');", script, "}",
  ].join('\n'));
  const load = name => import(pathToFileURL(join(tool, name)));
  const parser = await load('arch_shell_worker.mjs');
  t.after(parser.closeShellParser);
  const {runArchGuard:guard} = await load('arch_guard.mjs');
  return {parser, run:() => guard({repoRoot:checkout}), pidFile, file};
}
async function unavailable(t, mode, expected, script) {
  const {parser, run, pidFile, file} = await isolated(t, mode, script);
  const result = run();
  assert.equal(result.status,'FAIL');
  assert.equal(result.checks.frozenPathLock,'FAIL');
  const failure = result.violations.find(v => v.rule === 'frozenPathLock');
  assert.equal(failure.file, src+'ui/vela_shell_page.dart');
  assert.match(failure.snippet, expected);
  assert.equal(parser.shellParserPid(), undefined);
  if (mode === 'missing') assert.equal(existsSync(file),false);
  if (script) gone(Number(readFileSync(pidFile,'utf8')));
}

test('R03 missing Core config', t => unavailable(t,'missing',/Missing Core package_config/));
test('R04 desktop config alone', t => unavailable(t,'desktop',/Missing Core package_config/));
test('R05 absent analyzer directory', t => unavailable(t,'analyzer',/Missing Core Analyzer/));
test('R06 missing SDK', async t => {
  const saved = process.env;
  try {
    const path = saved.PATH.split(delimiter).filter(dir => !['dart','dart.exe','dartvm','dartvm.exe',
      'cache/dart-sdk/bin'].some(name => existsSync(join(dir,name))));
    process.env = {...saved, PATH:path.join(delimiter), DART_SDK:'', FLUTTER_ROOT:''};
    await unavailable(t,'sdk',/Missing Dart SDK/);
  } finally { process.env = saved; }
});
test('R07 spaces and Unicode in the tool path', async t => {
  const {parser,run} = await isolated(t);
  passes(run());
  const pid = parser.shellParserPid();
  parser.closeShellParser();
  gone(pid);
});
test('R08 child exits during startup', t => unavailable(t,'startup',/Dart exited 42/,'exit(42);'));
const ready = "stdout.writeln(jsonEncode({'ready':true})); await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter()))";
test('R09 corrupt response', t => unavailable(t,'invalid',/Invalid Dart JSON/,ready+" { stdout.writeln('bad'); }"));
test('R09 missing AST signatures', t => unavailable(t,'incomplete',/Invalid Dart AST response/,
  ready+" { stdout.writeln(jsonEncode({'id':jsonDecode(line)['id'],'result':{}})); }"));
test('R09 wrong request ID', t => unavailable(t,'wrong',/Unexpected Dart response ID/,
  ready+" { stdout.writeln(jsonEncode({'id':-1})); }"));
test('R10 timeout kills the child', t => unavailable(t,'timeout',/Dart parser timeout/,
  ready+' { await Future<void>.delayed(const Duration(minutes:1)); }'));
test('R11 synchronous reuse', () => {
  const first = runArchGuard(), pid = shellParserPid();
  passes(first);
  assert.ok(pid > 0);
  assert.deepEqual(runArchGuard(),first);
  assert.equal(shellParserPid(),pid);
});
test('R12 explicit shutdown, natural exit and abrupt parent EOF', () => {
  parseShell('void f() {}',[0]);
  const pid = shellParserPid();
  closeShellParser();
  gone(pid);
  const url = new URL('./arch_shell_worker.mjs',import.meta.url).href;
  for (const exit of ['', 'process.exit(0);']) {
    const source = 'import {parseShell,shellParserPid} from '+JSON.stringify(url)+';' +
      "parseShell('void f() {}',[0]); console.log(shellParserPid());" + exit;
    gone(Number(execFileSync(process.execPath,['--input-type=module','-e',source],
      {encoding:'utf8',windowsHide:true,timeout:45000})));
  }
});

test('shell flow joins, reachable writes and equivalent uses', async t => {
  const {enter, before: insert, project, child, cases, write} = mutations(t);
  const before = code => insert(code.replace('WRITE', write+';'));
  await cases(enter, 1729, [
    'try { return; } catch (_) {}', 'try { return; } finally {}', 'try { return; } catch (_) { return; }',
    'try { final n = 1; return; } catch (_) {}', 'try { return; mightThrow(); } catch (_) {}',
    'if (true case (true)) return;', 'if (true case true || false) return;',
    'if (true case ((true && true) || false)) return;', 'switch (true) { case (true): return; }',
    'switch (mounted) { case true when true: return; case false: return; }',
    'switch (mounted) { case (true) when (true): return; case false: return; }',
    'switch (mounted) { case true || false: return; }',
    'switch (value != null) { case true: return; case false: return; }',
    'final int unused = throw 1;', 'done: { return; }', 'done: { try { break done; } finally { return; } }',
  ]);
  await cases(enter, 1729, [
    'try { throw 1; } catch (_) {}', 'try { mightThrow(); return; } catch (_) {}',
    'try { final x = widget.controller; return; } catch (_) {}', 'late final int unused = throw 1;',
    'int? n = 1; n ??= throw 1;', 'done: { break done; }', 'done: while (true) { break done; }',
    'switch (value) { case true: return; case false: return; }',
    'dynamic mounted = value; switch (mounted) { case true: return; case false: return; }',
    'switch (mounted) { case true when false: return; case false: return; }',
  ]);
  const nullable = 'switch (discoveryActive ? null : mounted) ';
  await cases(before, 1729, [
    nullable + '{ case true: break; case false: break; case null: WRITE }',
    nullable + '{ case null: WRITE case true: break; case false: break; }',
    'switch (value) { case true: break; case false: break; default: WRITE }',
    'streamWidget ??= throw 1;', 'late final lazy = (streamWidget = const StreamWorkspace());',
    'outer: { inner: { break outer; } } WRITE', 'done: for (;;) { break done; } WRITE',
  ]);
  for (const head of ['late final int unused = throw 1;', 'int? n = 1; n ??= throw 1;', 'done: { break done; }'])
    await cases(before, 1729, ['if (discoveryActive) { '+head+' WRITE }', 'void local() { '+head+' WRITE } local();']);
  await cases(before, 1729, [
    'if (true case (false)) { WRITE }', 'if (true case true && false) { WRITE }',
    'try {} catch (_) { WRITE }', 'done: { while (true) { break done; } WRITE }',
    'if (discoveryActive) { final int unused = throw 1; WRITE }',
  ]);
  await cases(project, 1224, [
    'switch (true) { (false) => W, _ => B }', 'switch (true) { (true) => B, _ => W }',
    'switch (true) { (true && false) => W, _ => B }', 'B ?? W', 'B ?? B ?? W', '(null ?? B) ?? W',
    '(switch (mounted) { true => B, false => B }) ?? W', '(mounted ? B : throw 1) ?? W',
    '(switch (true) { false => null, _ => B }) ?? W', '(value ?? B) ?? W',
  ]);
  await cases(project, 1224, ['null ?? W', '(mounted ? null : B) ?? W',
    '(switch (mounted) { true => null, false => B }) ?? W', '(null ?? null) ?? W']);
  await cases(child, 1729, [
    'mounted ? streamWidget : streamWidget',
    'switch (mounted) { true => streamWidget, false => streamWidget, }',
    'mounted ? streamWidget : const SizedBox()', '(streamWidget, streamWidget).$2',
  ]);
  await cases(child, 1729, ['mounted ? streamWidget : Center(child: streamWidget)']);
  await cases(enter, 1729, [
    'int? n = null; n ??= throw 1;', 'int? n; n ??= throw 1;',
    'try { final int n = 1; return; } catch (_) {}',
    'final flag = mounted; switch (flag) { case true: return; case false: return; }',
    'switch (this.mounted) { case true: return; case false: return; }',
  ]);
  await cases(enter, 1729, [
    'done: do { break done; } while (true);', 'int? n = null; n = 1; n ??= throw 1;',
    'bool? flag = value; switch (flag) { case true: return; case false: return; }',
  ]);
  await cases(before, 1729, [
    'int? n = 1; n ??= (streamWidget = const StreamWorkspace()).hashCode;',
    'try { late final x = mightThrow(); } catch (_) { WRITE }',
  ]);
});

test('local reads, deferred captures and short-circuited assignments', async t => {
  const {shell, enter, before, branch, write, cases} = mutations(t);
  const hash = '(' + write + ').hashCode';
  await cases(enter, 1729, [
    'try { final int a = 1; final int b = a; return; } catch (_) {}',
    'try { int? n = 1; n ??= throw 1; return; } catch (_) {}',
    'try { int? n = 1; n ??= mightThrow(); final b = (n); return; } catch (_) {}',
  ]);
  await cases(enter, 1729, [
    'try { int? n = null; n ??= throw 1; return; } catch (_) {}',
    'try { final x = widget.controller; return; } catch (_) {}',
    'try { late final int x = throw 1; final y = x; return; } catch (_) {}',
    'try { final f = () => throw 1; f(); return; } catch (_) {}', 'late final int unused = throw 1;',
    'switch ((other).mounted) { case true: return; case false: return; }',
  ]);
  const start = shell.indexOf('StreamWorkspace(', shell.indexOf('Widget _buildOnlineSourcesWorkspace('));
  const end = shell.indexOf('\n  );', start) + 4;
  assert.ok(start > 0 && end > start && shell[end] === ';');
  const project = expr => shell.slice(0,start) + expr + shell.slice(start);
  for (const target of ['(this)', '((this))']) {
    await cases(enter, 1729, ['switch (' + target + '.mounted) { case true when true: return; case false: return; }']);
    await cases(project, 1224, ['(switch (' + target +
      '.mounted) { true => const SizedBox(), false => const SizedBox(), _ => null }) ?? ']);
  }
  await cases(branch, 1729, [
    'int? n = 1; late final lazy = n ?? (' + write + '); n = null; final used = lazy;',
    'int? n = 1; late final lazy = n ??= ' + hash + '; n = null; final used = lazy;',
    'var flag = true; late final lazy = switch (flag) { true => 0, false => ' + hash + ' }; flag = false; final used = lazy;',
    'int? n = 1; int local() => n ?? ' + hash + '; n = null; local();',
    'int? n = 1; final local = () => n ??= ' + hash + '; n = null; local();',
    'var flag = false; late final lazy = flag ? ' + hash + ' : 0; flag = true; final used = lazy;',
    'int? n = null; n ??= ' + hash + ';',
  ]);
  await cases(before, 1729, ['streamWidget ??= const StreamWorkspace();', 'streamWidget ??= throw 1;']);
  await cases(branch, 1729, [
    'int? n = 1; n ??= 2; n ??= ' + hash + ';',
    'int? n = 1; n ??= throw 1; n ??= ' + hash + ';',
    'int? n = 1; n ??= 2; switch (n) { case null: ' + write + '; default: break; }',
    'final int? n = 1; late final lazy = n ?? ' + hash + '; final used = lazy;',
    'const n = 1; int local() => n ?? ' + hash + '; local();',
    'final flag = false; late final lazy = flag ? ' + hash + ' : 0;',
    'late final lazy = false ? ' + hash + ' : 0;',
  ]);
});

test('scalar expressions, reachable loop writes and delayed captures', async t => {
  const {shell, check, enter, branch, child, project, write} = mutations(t);
  const transform = {enter, branch, child, project};
  const samples = [];
  function group(name, kind, reject, codes) {
    for (const code of codes) {
      const text = transform[kind](code.replaceAll('HASH', '('+write+').hashCode').replaceAll('WRITE',write+';'));
      assert.notEqual(text, shell);
      const line = kind === 'project' ? 1224 : 1729;
      samples.push([name+' '+code, text, line, reject]);
    }
  }
  const two = body => 'for (final i in [1,2]) { '+body+' }';
  const flip = 'if (flag) { WRITE } flag = true;';
  const loop = 'var flag = false; ';
  group('P1-01', 'branch', true, [loop+two(flip),loop+'for(var i=0;i<2;++i){ '+flip+' }',
    loop+two('flag && (HASH > 0); flag = true;'),'var flag = true; '+two('flag || (HASH > 0); flag = false;'),
    loop+two('flag ? HASH : 0; flag = true;'),'var flag = true; '+two(flip)]);
  group('P1-01', 'branch', false, [loop+two('if (flag) { WRITE }')]);
  const tries = (codes, reject, name) => group(name, 'enter', reject,
    codes.map(code => 'try { '+code+' return; } catch (_) {}'));
  tries(['int? n=null;n ??= 2;', 'int? n=null;n ??= null;', 'int? n=null;n ??= n;',
    'int? n=null;n ??= 2; n ??= throw 1;', 'int? n=1;n ??= 2;', 'int? n=null;n ?? 2;'], true, 'P1-02');
  tries(['int? n=null;n ??= throw 1;', 'int? n=null;n ??= widget.hashCode;'], false, 'P1-02');
  group('P1-03', 'enter', true, ['bool? flag=true;if (flag ??= false) return;', 'bool? flag=true;flag ??= false;if (flag) return;',
    'int? n=1; switch (n ??= 2) { case 1: return; }', 'int? n=1;n ??= 2;switch(n){case 1:return;}']);
  group('P1-03', 'enter', false, ['bool? flag=false;if(flag ??= false)return;']);
  group('P1-03', 'branch', false, ['int? n=1;(n ??= 2) ?? HASH;', 'int? n=1;(n ??= throw 1) ?? HASH;',
    'int? n=1;final a=n ??= 2;a ?? HASH;', 'int? n=1;switch(n ??= 2){case null:WRITE default:break;}']);
  group('P1-04', 'enter', true, ['final flag=false;if(!flag)return;', 'final bool flag=false;if(!(flag))return;',
    'final flag=false;if(flag){}else{return;}', 'if(!false)return;']);
  group('P1-04', 'enter', false, ['final flag=true;if(!flag)return;']);
  group('P1-04', 'branch', false, ['!flag ? 0 : HASH', '!false ? 0 : HASH', 'flag ? HASH : 0']
    .map(x => 'final flag=false;late final lazy='+x+';final used=lazy;'));
  group('loops', 'branch', true, [
    'int i=0;'+loop+'while(i++ < 2){'+flip+'continue;}',
    'int i=0;'+loop+'do{'+flip+'continue;}while(++i < 2);',
    loop+'while(true){ if(flag){WRITE break;} flag=true; continue; }',
    loop+'do {if(flag){WRITE break;}flag=true;}while(true);',
    loop+'for(;;flag=true){if(flag){WRITE break;}continue;}',
    loop+'outer: for(;;flag=true){while(true){if(flag){WRITE break outer;}continue outer;}}',
    loop+'outer: for(;;){if(flag){WRITE break;}try{continue outer;}finally{flag=true;}}',
    loop+'outer: do {if(flag){WRITE break outer;}flag=true;continue outer;}while(true);',
    'var a=false,b=false,c=false; for(final i in [1,2,3,4]){if(c){WRITE}c=b;b=a;a=true;}',
    loop+two('if(flag){WRITE}(flag,_)=(true,0);'),
    loop+two('if(flag){WRITE}void flip(){flag=true;}flip();'),
    loop+two('if(flag){WRITE}late final set=flag=true;final x=set;'),
    'int? n=1;'+two('n ?? HASH; n=null;'),
    loop+'outer:{while(true){try{break outer;}finally{if(flag){return const SizedBox();}}}} WRITE',
    loop+'for(var i=0;i<2;++i){switch(flag){case true:WRITE break;case false:flag=true;continue;}}',
    'int i=0;'+loop+'while(i++<2){if(flag){WRITE}flag |= true;}',
    'int i=0;'+loop+'while(i++<2){if(flag){WRITE}final set=()=>flag=true;set();}',
    'int? n=1; for (n in [null]){n ?? HASH;}',
    'int i=0;'+two('if (i!=0){WRITE} i++;'),
    'int i=0;'+two('if (i!=0){WRITE} --i;')]);
  group('loops', 'branch', false, [
    loop+'while(flag){WRITE flag=true;}',loop+'do{if(flag){WRITE}flag=true;}while(false);',
    loop+'for(;;flag=true){if(flag){WRITE}break;}',
    loop+two('if(flag){WRITE}{var flag=true;flag=false;}'),
    loop+two('if(flag){WRITE}if(false)flag=true;'),
    loop+'done: {for(;;){break done;} WRITE}',
    'outer: for(;;){try{break outer;}finally{}} if(false){WRITE}',
    loop+'do{if(flag){WRITE}flag=true;break;}while(true);',
    'for(var i=0;false;){WRITE}', 'for(final i in [1,2]) {var flag=false;if(flag){WRITE}flag=true;}',
    'for(;;){break;WRITE}', loop+'for(final flag in [true,false]){} if(flag){WRITE}'
  ]);
  tries(['int? n;n=2;', 'int? n=1;n=2;final a=n;', 'final flag=false;final x = !flag;',
    'int n=0;n += 1;n++;--n;', 'int? a,b; a ??= (b ??= 1);', 'int? n=1; n ??= widget.hashCode;',
    'bool? f=false;final a=!(f ??= true);', 'final f=false;f && mightThrow();',
    'int? n=null;final b=n==null;', 'final f=true;final a=f || mightThrow();',
    'bool? f=false; final x= (f ??= throw 1) ? mightThrow() : 1;',
    'final k=1;switch(k){case 1 when true:break;default:throw 2;}', 'final f=true;final x=f!=false;'
  ], true, 'try');
  tries(['int? n;n=widget.hashCode;', 'int? n;n=throw 1;', 'int? n;n ??= mightThrow();',
    'int? n=1;n=values[0];', 'late int a;final b=a;', 'var x=1; x ~/= 0;',
    'int? a,b; a ??= (b ??= throw 1);', 'final f=true;f && mightThrow();'], false, 'try');
  group('flow', 'enter', true, ['try{throw 1;}catch(_){return;}finally{}',
    'try{int? n=null;n ??= throw 1;} catch(_) {} finally{return;}',
    'done:{try{break done;}finally{return;}}',
    'var f=false;try{f=true;throw 1;}catch(_){if(f)return;}',
    'var f=false;try{f=true;}finally{if(f)return;}',
    'var f=false;if(mounted){f=true;}else{f=true;}if(f)return;',
    'var f=false;if(mounted){return;}else{f=true;}if(f)return;']);
  group('flow', 'enter', false, ['done:{try{return;}finally{break done;}}', 'try{mightThrow();return;}catch(_){}finally{}',
    'var f=false;if(mounted)f=true;if(f)return;', 'var f=false;try{f=true;throw 1;}catch(_){f=false;}if(f)return;']);
  group('scalar', 'enter', true, [
    'bool? a,b;if(a ??= (b ??= true))return;',
    'bool? a=false,b;if(!(a ??= (b ??= true)))return;',
    'int? a,b;if((a ??= (b ??= 2))==2)return;',
    'final f=false; if(!f && (!f || mightThrow()))return;',
    'final f=true;if(!!f)return;', 'final f=false;if(!(f || false) && true)return;',
    'final f=false; if (f != true)return;', 'final f=false; if ((f ? true : !f) == true)return;',
    'bool? f; if ((f=true) && f)return;', 'int? n; switch(n ??= 2){case 2:return;}',
    'final f=false; switch(((this)).mounted){case (true || false) when !f:return;}',
    'final f=false;if(true case (true && true) when !f)return;',
    'final f=false;final b=switch(!f){true=>false,false=>true};if(!b)return;']);
  group('scalar', 'branch', false, [
    'int? a,b;(a ??= (b ??= 2)) ?? HASH;', 'int? a=1,b;(a ??= (b ??= HASH)) ?? HASH;',
    'int? a;final b=(a=1);b ?? HASH;', 'final f=false;!f || HASH>0;', 'final f=true;!f && HASH>0;',
    'final f=false; if(!(!f || false)){WRITE}',
    'final f=false;switch((this).mounted){case true when !f: break;case false:break;default:WRITE}',
    'final f=false;late final x=!f?0:HASH; final used=x;',
    'const f=false;int local()=>!f?0:HASH;local();', 'final f=false;final local=()=>!f?0:HASH;local();']);
  group('scalar', 'branch', true, [
    'int? a,b;(a ??= (b ??= null)) ?? HASH;',
    'bool? f=true; if(f ??= false){WRITE}', 'final f=true;!f || HASH>0;',
    'final f=false;!f && HASH>0;', 'var f=false; late final x=!f?0:HASH; f=true;final y=x;',
    'var f=false; int local()=>!f?0:HASH; f=true;local();',
    'var f=false;final local=()=>!f?0:HASH; f=true;local();',
    'var f=false; void change(){f=true;} change(); if(f){WRITE}',
    'bool? f=discoveryActive?null:mounted;switch(f){case true || false:break;case null:WRITE}',
    'dynamic mounted=value; switch(mounted){case true || false:break;default:WRITE}',
    'final f=true;switch((this).mounted){case true when !f:break;case false:break;default:WRITE}',
    'bool? f=false;switch(f ??= true){case false when true:WRITE default:break;}']);
  group('use', 'project', true, ['(switch(((this)).mounted){(true || false) when !false => B, _=> null}) ?? W',
    'switch((this).mounted){(true || false)=>B,_=>W}', '(null ?? B) ?? W']);
  group('use', 'project', false, ['switch((this).mounted){(true || false)=>W,_=>B}', '(mounted ? null : B) ?? W']);
  group('use', 'child', false, ['mounted ? streamWidget : streamWidget',
    'switch((this).mounted){true => streamWidget, false=> streamWidget}', 'mounted ? (streamWidget,1).$1 : streamWidget']);
  group('use', 'child', true, ['mounted ? streamWidget : Center(child: streamWidget)']);
  const ops = ['=', '??=', '+=', '-=', '*=', '/=', '~/=', '%=', '<<=', '>>=', '>>>=', '&=', '^=', '|='];
  tries(ops.map(op => {
    if (op === '??=') return 'int? n=null;final v=2;n ??= v;';
    return op === '/=' ? 'double n=8.0;n /= 2;' : 'int n=8;n '+op+' 2;';
  }), true, 'ops');
  tries(['bool b=true; b &= false;', 'bool b=false; b |= true;', 'bool b=true; b ^= true;', "String s='a';s+='b';"], true, 'ops');
  tries(['int n=1;n %= 0;', 'int n=4;n ~/= 0;', 'int? n; n ??= widget.hashCode;',
    'int n=0;n+=mightThrow();', 'dynamic n=target; n += 1;', 'target.value = 2;', 'values[0]=2;'], false, 'ops');
  group('ops', 'enter', true, ['bool f=true;if(!(f &= false))return;', 'bool f=false;if(f |= true)return;',
    "String x='abc';if((x+='a')!=null)return;"]);
  group('capture', 'branch', false, ['var f=false;void flip(){f=true;}if(f){WRITE}',
    'var f=false; late final x=(f=true); if(f){WRITE}', 'final x=false;void flip(){var x=false;x=true;}flip();if(x){WRITE}']);
  group('capture', 'branch', true, ['var f=false;late final x=(f=true);final used=x;if(f){WRITE}',
    'var f=false;final flip=()=>f=true;f=false;flip();if(f){WRITE}',
    'var f=false;void flip(){f=true;}f=false;flip();if(f){WRITE}']);
  assert.equal(new Set(samples.map(([, text]) => text)).size, 174);
  assert.deepEqual([true,false].map(flag => samples.filter(row => row[3] === flag).length), [113,61]);
  for (const [label,text,line] of samples)
    await check(label,text,'FAIL',{},'Changed executable OSD block or scope at baseline line '+line);
});

test('shell bypass edges, implicit effects and scalar type checks', async t => {
  const {shell, branch, enter:callback, child, local:cases} = mutations(t);
  const append = code => shell+'\n'+code;
  await cases('case jump', branch, true, [
    'switch (1) {case 1: continue hit; hit: case 2: WRITE}',
    'switch (1) {hit: case 2: WRITE case 1: continue hit;}',
    'switch (1) {case 1: continue hit; hit: default: WRITE}',
    'var f=false;switch(1){hit:case 1:if(f){WRITE break;}f=true;continue hit;}',
    'var f=false;outer:for(;;f=true){switch(f){case false:continue outer;case true:WRITE break outer;}}',
  ]);
  await cases('case exit', branch, true, ['switch(1){case 1:break;hit:case 2:WRITE}']);
  await cases('nullable bypass', branch, true, [
    ...['a?.add(throw 1)', 'a?[throw 1]', 'a?..add(throw 1)', 'a?.first.toString(throw 1)',
      'a?.length = throw 1'].map(x => 'List<int>? a; '+x+'; WRITE'),
    'var f=true;List<bool>? a;a?.add(f=false);if(f){WRITE}',
    'List<int>? a=mounted?null:[];a?.add(throw 1);WRITE',
    'int? k;final m=<int,int>{?k:throw 1};WRITE',
    'int? k;final l=<int>[?k];WRITE',
    'List<int>? a;final l=[...?a];WRITE',
  ]);
  await cases('skipped operand', branch, true, [
    'List<int>? a;a?.add((streamWidget=const StreamWorkspace()).hashCode);',
    'List<int>? a;a?[(streamWidget=const StreamWorkspace()).hashCode];',
    'List<int>? a;a?..add((streamWidget=const StreamWorkspace()).hashCode);',
    'int? k;final m=<int,int>{?k:(streamWidget=const StreamWorkspace()).hashCode};',
  ]);
  await cases('assert', branch, true, ['assert(true,throw 1);WRITE',
    'bool x=false;assert(x=true);if(!x){WRITE}', 'try{assert(false);}catch(_){WRITE}']);
  await cases('assert message', branch, true, ['assert(true,streamWidget=const StreamWorkspace());',
    'try{assert(true,throw 1);}catch(_){WRITE}']);
  const catches = code => branch('try{'+code+'}catch(_){WRITE}');
  await cases('store', catches, true, [
    "dynamic x='s';int i=x;", "dynamic x='s';int i=1;i=x;", "dynamic x='s';int? i;i??=x;",
    'late final int n;for(var i=0;i<2;i++){n=i;}', 'late final int n;n=1;if(mounted)n=2;',
  ]);
  await cases('safe store', catches, true, [
    'int? i;i??=1;i=2;', "String s='s';s+='t';", 'double n=4.0;n/=2;', 'num n=1;n=1.5;',
  ]);
  await cases('implicit cast at store', branch, true, [
    "dynamic x='s';try{int i=x;}catch(_){WRITE}",
    "dynamic x='s';int i=1;try{i=x;}catch(_){WRITE}",
    "dynamic x='s';int? i;try{i??=x;}catch(_){WRITE}",
    'dynamic x=value;try{bool flag=x;}catch(_){WRITE}',
  ]);
  await cases('pattern', catches, true, [
    'int? x;if(x case var y!){}', 'var [x]=<int>[];', 'switch(1){case var y as String:break;}',
    "var {'k':x}=<String,int>{};", 'dynamic x=1;var (a,b)=x;', 'if(value case Box(:var x)){}',
    'if(value case > 0){}',
  ]);
  const lazy = 'final xs=[1].map<int>((_)=>throw 1);';
  await cases('implicit call', branch, true, [
    ...['[...xs]', '[...?xs]', "'$xs'"].map(x => lazy+'try{final ys='+x+';}catch(_){WRITE}'),
    'var f=false;final it=[1].map((i){f=true;return i;});f=false;final l=[...it];if(f){WRITE}',
  ]);
  await cases('safe implicit operation', catches, true, [
    "final n=1;final s='$n';", 'List<int>? xs;final l=[...?xs];', 'final l=[...const [1,2]];',
    'const xs=const [1,2];final l=[...xs];',
  ]);
  await cases('deferred iteration', branch, true, [
    ...['[...?it]', "'$it'"].map(x =>
      'var f=false;final it=[1].map((i){f=true;return i;});f=false;final l='+x+';if(f){WRITE}'),
  ]);
  await cases('constructor', branch, true, [
    "if(const bool.fromEnvironment('dart.library.core')){WRITE}",
    "if(!const bool.hasEnvironment('RT07_TEST')){WRITE}",
  ]);
  const box = op => branch('dynamic v=_Box();if((v '+op+' 1)==42){WRITE}')+
    '\nclass _Box {int operator '+op+'(int x)=>42;}';
  await cases('overload', box, true, ['<','<=','>','>=']);
  await cases('function shadow', branch, true, ['final f=null;{void f(){}if(f!=null){WRITE}}']);
  const state = 'class _VelaShellPageState';
  const member = code => branch('if(_rt){WRITE}').replace(state, 'const _rt=false; '+state)
    .replace('WidgetsBindingObserver {', 'WidgetsBindingObserver { '+code);
  await cases('member shadow', member, true, [
    'static const _rt=true;', 'final _rt=true;', 'bool get _rt=>true;',
  ]);
  await cases('type shadow', branch, true, [
    'void p<bool>(bool x){if(x==1){WRITE}}p<int>(1);',
    'void p<int>(int x){if(x==true){WRITE}}p<bool>(true);',
    'void p<bool>(){if(1 is bool){WRITE}}p<int>();',
  ]);
  await cases('scalar test', callback, true, [
    'if(1 is int)return;', 'if(true as bool)return;', 'if(1 is! String)return;',
    'if(1.5 is double)return;', 'if(1 is num)return;', 'if(null is Null)return;',
    'if(null is int?)return;', "if('s' is Object)return;", '1 as String;',
    'try{if(true as bool)return;}catch(_){}',
  ]);
  await cases('scalar fallthrough', callback, true, [
    'if(1 is String)return;', 'if(false as bool)return;', 'if(null is Object)return;',
  ]);
  await cases('typed control', callback, true, [
    'if(1 is! double)return;', 'try{1 as int;return;}catch(_){}',
    'try{throw 1;}on double{}on num{return;}catch(_){}',
    'try{throw 1.5;}on int{}on double{return;}catch(_){}',
  ]);
  await cases('typed handler', callback, true, [
    'try{throw 1;}on String{}catch(_){return;}', 'try{throw 1;}on int{return;}catch(_){}',
    "try{throw 's';}on num{}on String{return;}", 'try{throw true;}on bool catch(x){if(x)return;}',
    'try{try{throw 1;}finally{}}on String{}catch(_){return;}',
  ]);
  await cases('possible handler', callback, true, [
    'try{throw 1;}on String{return;}catch(_){}', 'try{throw value;}on int{}catch(_){return;}',
  ]);
  await cases('lazy top level', code => shell.replace(state, code+' '+state), false, ['final int _unused=throw 1;']);
  await cases('cast consumption', child, true, ['streamWidget as Widget', '(streamWidget as Widget) as Object']);
  const nested = 'try{if(x)return;}finally{'.repeat(24)+'}'.repeat(24);
  const aliases = Array.from({length:24}, (_,i) => 'final a'+(i+1)+'=b?a'+i+':a'+i+';').join('');
  await cases('bounded traversal', append, false, [
    'void f(bool x){'+nested+'}', 'Object f(bool b){final a0=Object();'+aliases+'return a24;}',
  ]);
});

test('shell pending destinations, typed values and bounded revisits', async t => {
  const {shell, branch, enter:callback, local:cases} = mutations(t);
  const safe = code => callback('try{'+code+' return;}catch(_){}');
  const caught = code => branch('try{'+code+'}catch(_){WRITE}');
  await cases('finally destination', callback, true, [
    'var f=false;try{if(mounted)return;f=true;}finally{}if(f)return;',
    'var f=false;try{if(mounted){f=true;return;}}finally{if(!f)return;}',
    'var f=false;switch(1){case 1:try{if(mounted)return;f=true;continue hit;}finally{}hit:case 2:if(f)return;}',
    'var f=false;out:{try{if(mounted)return;f=true;break out;}finally{}}if(f)return;',
    'var f=false;while(true){try{if(mounted)return;f=true;break;}finally{}}if(f)return;',
    'var f=false;try{if(mounted)throw 1;f=true;}finally{}if(f)return;',
    'var f=false;try{if(mounted)return;f=true;}finally{f=!f;}if(!f)return;',
  ]);
  await cases('finally isolation', branch, true, [
    'var f=false;try{if(mounted){f=true;return const SizedBox();}}finally{}if(f){WRITE}',
    'var f=false;try{if(mounted){f=true;throw 1;}}finally{}if(f){WRITE}',
  ]);
  await cases('numeric identity', branch, true, [
    'num n=1;for(final i in [1,2]){if(n is double){WRITE}n=1.0;}',
    'num n=1.0;do{if(n is int){WRITE break;}n=1;}while(true);',
    'num n=1;switch(1){again:case 1:if(n is double){WRITE break;}n=1.0;continue again;}',
    'num n=mounted?1:1.0;if(n is double){WRITE}',
    'num n=mounted?1.0:1;if(n is int){WRITE}',
    'num n=1;try{if(mounted)n=1.0;}finally{if(n is double){WRITE}}',
    'num n=mounted?0:-0.0;if(n is double){WRITE}',
    'num n=1;switch(0){a:case 0:if(n is double){WRITE break;}n=1.0;continue b;b:case 1:continue a;}',
  ]);
  await cases('numeric equality', callback, true, [
    'if(1==1.0)return;', 'if(!(1!=1.0))return;', 'if(-0.0==0)return;',
    'if(1<1.5)return;', 'if(1.0<=1)return;', 'switch(1.0){case 1:return;}',
  ]);
  await cases('double context', branch, true, [
    'double x=1;WRITE', 'double x=-1;if(x is double){WRITE}',
    'double x=0.0;x=1;if(x is double){WRITE}', 'double? x;x??=1;WRITE',
    'double? x;x??=-1;if(x==-1.0){WRITE}', 'double x=0.0;if((x=1) is double){WRITE}',
  ]);
  await cases('safe conversion', safe, true, ['double x=1;', 'double? x;x??=-2;', 'double x=0.0;x=(1);']);
  await cases('no dynamic conversion', caught, true, ['dynamic n=1;double x=n;']);
  await cases('selector chain', branch, true, [
    'List<int?>? a;a?.first!;WRITE', 'List<List<int>?>? a;a?.first!.add(throw 1);WRITE',
    'List<int?>? a;final x=a?[0]!??1;if(x==1){WRITE}',
    'List<int?>? a;try{(a?.first)!;}on TypeError{WRITE}',
  ]);
  await cases('parenthesis boundary', branch, true, [
    'List<int?>? a;(a?.first)!;WRITE', 'List<int?>? a;try{a?.first!;}catch(_){WRITE}',
  ]);
  // A failed cast throws a TypeError. The original operand is never caught as an int.
  await cases('failed cast continues', callback, true, ['try{1 as String;}on int{return;}catch(_){}']);
  await cases('cast handler', branch, true, [
    'try{1 as String;}on int{}catch(_){WRITE}',
    ...['TypeError','Error','Object'].map(t => 'try{1 as String;}on '+t+'{WRITE}'),
    ...['TypeError','Error','Object'].map(t => 'try{dynamic d=null;throw d;}on '+t+'{WRITE}'),
    'try{dynamic d=mounted?1:null;throw d;}on int{}on TypeError{WRITE}',
    'try{dynamic d=mounted?1:null;throw d;}on TypeError{}on int{WRITE}',
  ]);
  await cases('type error exclusions', branch, true,
    ['int','double','String','bool','Null'].map(t => 'try{dynamic d=null;throw d;}on '+t+'{WRITE}catch(_){}'));
  await cases('rethrow', callback, true, [
    'try{try{throw 1;}on int{rethrow;}}on String{}catch(_){return;}',
    'try{try{throw 1;}on int catch(x){throw x;}}on String{}catch(_){return;}',
    'try{try{throw 1;}catch(_){try{throw true;}catch(_){}rethrow;}}on int{return;}catch(_){}',
    'try{try{1 as String;}on Error{rethrow;}}on TypeError{return;}catch(_){}',
    'try{try{throw 1.0;}catch(_){rethrow;}finally{}}on int{}on double{return;}',
  ]);
  const fork = "final b=mounted;var f=false;try{if(b)throw 1;f=true;throw 's';}";
  await cases('exception environment', callback, true, [
    fork+'on int{return;}on String{if(f)return;}',
    fork+'on String{if(f)return;}on int{return;}',
    fork.replace("'s'",'1.0')+'on int{if(!f)return;}on double{if(f)return;}',
    fork.replace("throw 's';",'1 as String;')+'on int{return;}on TypeError{if(f)return;}',
  ]);
  await cases('exception isolation', branch, true, [fork+'on int{if(f){WRITE}}on String{if(!f){WRITE}}']);
  await cases('safe patterns', safe, true, [
    'if(1 case var n!){}', 'if(1 case var n as int){}', 'if(1 case > 0){}',
    'if(1.0 case >= 0){}', "if('a' case == 'a'){}", 'final (a,b)=(1,2);',
    'final [a,b]=[1,2];', 'final (a,[b,c])=(1,[2,3]);', 'final [a,(b,c)]=[1,(2,3)];',
    'final (:a,:b)=(b:2,a:1);', 'switch(1){case > 0:break;}',
    'if(1 case > 0 && <= 2){}', 'if([1,2] case [var a!,var b as int]){}',
    'if(<int>[] case []){}',
  ]);
  await cases('unsafe patterns', caught, true, [
    'var [x]=<int>[];', 'final (a,[b,c])=(1,[2]);', 'if(1 case var n as String){}',
    'int? x;if(x case var n!){}', 'dynamic x=value;if(x case > 0){}',
  ]);
  await cases('storage check', branch, true, [
    'dynamic x=0;try{List<int> l=x;}catch(_){WRITE}',
    'dynamic x=0;List<int>? l;try{l??=x;}catch(_){WRITE}',
    "dynamic x='s';var i=0;try{i=x;}catch(_){WRITE}",
    "dynamic x='s';var i=0.0;try{i=x;}on TypeError{WRITE}",
    "dynamic x=1;var s='a';try{s=x;}catch(_){WRITE}",
    'dynamic x=1;var b=true;try{b=x;}catch(_){WRITE}',
    "dynamic x='s';var i=-1;try{i=x;}catch(_){WRITE}",
    'dynamic x=0;var l=[1];try{l=x;}catch(_){WRITE}',
    'dynamic x=0;var l=<int>{};try{l=x;}catch(_){WRITE}',
  ]);
  await cases('unrestricted store', safe, true, [
    "dynamic x='s';x=1;", 'Object? x=1;x=null;', "var x;x=1;x='s';", 'var x=1;x=2;',
  ]);
  const badElement = expr => branch('const xs=const [_Bad()];try{final s='+expr+';}catch(_){WRITE}')+
    '\nclass _Bad {const _Bad();String toString()=>throw 1;int get hashCode=>throw 1;}';
  await cases('constant list effects', badElement, true, ["'$xs'", '<_Bad>{...xs}', '<_Bad>{...?xs}']);
  await cases('plain list spread', badElement, true, ['[...xs]', '[...?xs]']);
  let nested = '';
  for (let i=1; i<=24; i++) {
    nested = 'switch(0){case 0:'+nested+'continue h'+i+';h'+i+':case 1:break;}';
  }
  const cleanup = 'try{if(x)return;}finally{'.repeat(24)+'}'.repeat(24);
  const aliases = Array.from({length:24}, (_,i) => 'final a'+(i+1)+'=x?a'+i+':a'+i+';').join('');
  const small = body => 'void f(bool x){'+body+'}';
  const locals = exit => small(Array.from({length:24}, (_,i) =>
    'try{if(x){final y'+(23-i)+'=0;'+exit+';}}finally{').join('')+'}'.repeat(24));
  const samples = [
    'void f(){'+nested+'}', small(cleanup), 'Object f(bool x){final a0=Object();'+aliases+'return a24;}',
    locals('return'), locals('throw 1'), small('try{if(x)throw 1;throw 2;}catch(_){'.repeat(24)+'}'.repeat(24)),
  ];
  await cases('24 levels', code => shell+'\n'+code, false, samples);
  await cases('24 levels in callback', callback, true, samples);
  const panel = 'if (_controlCenterOpen)\n                  Positioned.fill(';
  await cases('independent UI', code => shell.replace(panel, code+panel), false, ['const SizedBox(), ']);
  const probes = samples.map(code => {
    const offsets = [], add = (_,at) => offsets.push(at);
    parseDart(code,'',add,add);
    return {code,offsets,times:[]};
  });
  for (let i=-15; i<30; i++) for (const {code,offsets,times} of probes) {
    const start = performance.now();
    const result = parseShell(code,offsets);
    const elapsed = performance.now()-start;
    assert.equal(result.diagnostics,false);
    if (i>=0) times.push(elapsed);
  }
  for (const {times} of probes) {
    times.sort((a,b) => a-b);
    t.diagnostic('24 levels median/p95/max ms '+[14,28,29].map(i=>times[i].toFixed(3)).join('/'));
    assert.ok(times[29] < 5);
  }
});

// The three independent reviews, grouped by round.finding. WRITE uses
// the mutable producer. Callback-only probes keep the original final.
test('33 discovery bypass classes', async t => {
  const {shell, check, enter, branch} = mutations(t);
  const consume = 'return Offstage(';
  for (const [reason, text] of [
    ['capture builder parameter',shell.replaceAll('streamWidget','context')],
    ['capture controller',shell.replaceAll('streamWidget','ctrl')],
    ['write to final',shell.replace(consume,'if (false) { streamWidget = const StreamWorkspace(); } '+consume)],
    ['callback generator',shell.replace('onPlayLocalTarget: (target) async {','onPlayLocalTarget: (target) async* {')],
    ['changed key',shell.replace('key: ObjectKey(ctrl),','key: throw 1,')],
  ]) await check(reason,text,'FAIL',{},'Changed executable OSD block or scope at baseline line 1729');
  await check('top-level constructor shadow',shell+'\nclass StreamWorkspace {}');
  await check('type parameter shadow',shell.replace('class _VelaShellPageState ', 'class _VelaShellPageState<Padding> '));
  const rows = [
    ['1.1', "switch (1) { case 1: continue hit; hit: case 2: WRITE }"],
    ['1.2', "List<int>? a; a?.add(throw 1); WRITE", "List<int>? a; a?[throw 1]; WRITE", "List<int>? a; a?..add(throw 1); WRITE"],
    ['1.2', "var f = true; List<bool>? a; a?.add(f = false); if (f) { WRITE }"],
    ['1.2', "int? k; final m = <int, int>{?k: throw 1}; WRITE"],
    ['1.3', "assert(true, throw 1); WRITE", "bool x = false; assert(x = true); if (!x) { WRITE }"],
    ['1.4', "dynamic x = 's'; try { int i = x; } catch (_) { WRITE }"],
    ['1.4', "dynamic x = 's'; int? i; try { i ??= x; } catch (_) { WRITE }"],
    ['1.4', "late final int n; try { for (var i = 0; i < 2; i++) { n = i; } } catch (_) { WRITE }"],
    ['1.5', "int? x; try { if (x case var y!) {} } catch (_) { WRITE }", "try { var [x] = <int>[]; } catch (_) { WRITE }"],
    ['1.5', "try { switch (1) { case var y as String: break; } } catch (_) { WRITE }"],
    ['1.6', "final xs = [1].map<int>((_) => throw 1); try { final ys = [...xs]; } catch (_) { WRITE }"],
    ['1.6', "final xs = [1].map<int>((_) => throw 1); try { final s = '$xs'; } catch (_) { WRITE }"],
    ['1.6', "var f = false; final it = [1].map<int>((i) { f = true; return i; }); f = false; final l = [...it]; if (f) { WRITE }"],
    ['1.7', "if (const bool.fromEnvironment('dart.library.core')) { WRITE }"],
    ['1.7', "if (!const bool.hasEnvironment('RT07_TEST')) { WRITE }"],
    ['1.8', ["dynamic v = _Box(); if ((v < 1) == 42) { WRITE }","class _Box { int operator <(int x) => 42; }"]],
    ['1.9', "final f = null; { void f() {} if (f != null) { WRITE } }"],
    ['1.10', "if (_rt) { WRITE }"],
    ['1.11', "void p<bool>(bool x) { if (x == 1) { WRITE } } p<int>(1);"],
    ['1.12', "if (1 is int) return;", "if (true as bool) return;"],
    ['1.13', "try { throw 1; } on String { } catch (_) { return; }"],
    ['2.1', "var f = false; try { if (mounted) return; f = true; } finally {} if (f) return;"],
    ['2.1', "var f = false; try { if (mounted) { f = true; return; } } finally { if (!f) return; }"],
    ['2.1', "var f = false; switch (1) { case 1: try { if (mounted) return; f = true; continue hit; } finally {} hit: case 2: if (f) return; }"],
    ['2.2', "num n = 1; for (final i in [1, 2]) { if (n is double) { WRITE } n = 1.0; }"],
    ['2.2', "num n = 1; switch (1) { again: case 1: if (n is double) { WRITE break; } n = 1.0; continue again; }"],
    ['2.3', "double x = 1; WRITE", "double x = 0.0; x = 1; if (x is double) { WRITE }", "double? x; x ??= 1; WRITE"],
    ['2.4', "List<int?>? a; a?.first!; WRITE", "List<List<int>?>? a; a?.first!.add(throw 1); WRITE"],
    ['2.4', "List<int?>? a; final x = a?[0]! ?? 1; if (x == 1) { WRITE }"],
    ['2.5', "try { 1 as String; } on int { } catch (_) { WRITE }"],
    ['2.6', "try { dynamic d = null; throw d; } on Object { WRITE }"],
    ['2.7', "try { try { throw 1; } on int { rethrow; } } on String { } catch (_) { return; }"],
    ['2.8', "final b = mounted; var f = false; try { if (b) throw 1; f = true; throw 's'; } on int { return; } on String { if (f) return; }"],
    ['2.9', "try { if (1 case > 0) {} return; } catch (_) {}", "try { if (1 case var n!) {} return; } catch (_) {}"],
    ['2.9', "try { if (1 case var n as int) {} return; } catch (_) {}", "try { final (a, b) = (1, 2); return; } catch (_) {}"],
    ['2.10', "dynamic x = 0; try { List<int> l = x; } catch (_) { WRITE }"],
    ['2.10', "dynamic x = 's'; var i = 0; try { i = x; } catch (_) { WRITE }"],
    ['2.11', ["const xs = const [_Bad()]; try { final s = '$xs'; } catch (_) { WRITE }","class _Bad { const _Bad(); @override String toString() => throw 1; }"]],
    ['2.11', ["const xs = const [_Bad()]; try { final s = <_Bad>{...xs}; } catch (_) { WRITE }","class _Bad { const _Bad(); @override int get hashCode => throw 1; }"]],
    ['3.1', "if (1 case 1 || _ as String) { WRITE }", "if ((1, 2) case (var n, _) || (_, var n)) { if (n == 1) { WRITE } }"],
    ['3.2', "if ((0, null) case (1, _!)) { } else { WRITE }", "if ([0, null] case [1, _!]) { } else { WRITE }"],
    ['3.3', "dynamic d = 'x'; try { final (int n, _) = (d, 0); } catch (_) { WRITE }"],
    ['3.3', "dynamic d = 'x'; try { final [int n] = [d]; } catch (_) { WRITE }"],
    ['3.4', "double d = true ? 1 : 2; WRITE", "double d = switch (1) { 1 => 1, _ => 2, }; WRITE", "double d = null ?? 1; WRITE"],
    ['3.4', "double? d; d ??= discoveryActive ? 1 : 2; WRITE", "final [x] = <double>[1]; if (x is double) { WRITE }"],
    ['3.5', "dynamic d = 's'; var n = 1 + 1; try { n = d; } catch (_) { WRITE }"],
    ['3.5', "var src = [1]; var dst = src; dynamic d = 0; try { dst = d; } catch (_) { WRITE }"],
    ['3.6', "try { List<int> a = <int>[]; return; } catch (_) {}", "try { var a = <int>[]; a = <int>[]; return; } catch (_) {}"],
    ['3.6', "try { List<int>? a; a ??= <int>[]; return; } catch (_) {}"],
    ['3.7', "late final int n; try { for (var i = 0; i < 2; i++) { n = i; } } on TypeError { } catch (_) { WRITE }"],
    ['3.8', ["try { throw _E(); } on Error catch (e) { try { if (e == 0) {} } catch (_) { WRITE } }","class _E extends Error { @override bool operator ==(Object x) => throw 1; }"]],
    ['3.9', "if (1 case > 0) return;", "if (1 case var n!) return;", "if (1 case var n as int) return;"],
    ['3.9', "switch (1) { case > 0: return; }"],
  ];
  assert.equal(new Set(rows.map(([id]) => id)).size, 33);
  const counts = [0,0,0];
  for (const [id, ...inputs] of rows) for (const input of inputs) {
    const [code, helper] = Array.isArray(input) ? input : [input];
    let text = code.includes('WRITE') ? branch(code) : enter(code);
    assert.notEqual(text, shell);
    if (helper) text += '\n'+helper;
    if (id === '1.10') text = text.replace('class _VelaShellPageState','const _rt = false;\n$&')
      .replace('WidgetsBindingObserver {', '$&\nstatic const _rt = true;');
    counts[id[0]-1]++;
    assert.equal(parseShell(text,[]).diagnostics,false,id);
    await check(id+' '+code, text,'FAIL',{},'Changed executable OSD block or scope at baseline line 1729');
  }
  assert.deepEqual(counts,[26,23,22]);
});
test('host declarations, lexical renames and bounded owner signatures', async t => {
  const {shell, check} = shellFixture(t);
  const primary = p => shell.replace('class _VelaShellPageState', '$&('+p+')');
  const member = s => shell.replace('WidgetsBindingObserver {', '$& '+s);
  const reject = (label,text) => check(label,text,'FAIL',{},'Incomplete shell protection');
  for (const name of ['Offstage','Stack','Scaffold','Focus']) {
    await reject(name+' method',member('Widget '+name+'() => const SizedBox();'));
    await reject(name+' field',member('final '+name+' = () => const SizedBox();'));
    await reject(name+' top',shell+'\nfinal '+name+' = () => const SizedBox();');
    for (const p of ['var '+name,'{final Function? '+name+' = null}']) await reject(p,primary(p));
  }
  for (const name of ['child','source','controller','renamed','pane','ctrl'])
    await check('rename '+name,shell.replaceAll('streamWidget',name),name==='ctrl'?'FAIL':'PASS',{},
      name==='ctrl'?'Changed executable OSD block or scope at baseline line 1729':undefined);
  const sizes = [256,512,1024,2048].map(n => {
    const code = 'class '+'A'.repeat(n)+'{'+Array.from({length:n},(_,i)=>'void f'+i+'(){}').join('')+'}';
    const result = parseShell(code,[...code.matchAll(/\w+|\S/g)].map(m=>m.index));
    assert.deepEqual([result.diagnostics,result.declarations.length],[false,n]);
    return Buffer.byteLength(JSON.stringify(result));
  });
  assert.ok(sizes[3]<350000 && sizes[3]/sizes[1]<6,JSON.stringify(sizes));
});
