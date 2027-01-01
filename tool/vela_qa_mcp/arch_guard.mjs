import { parseShell, closeShellParser } from './arch_shell_worker.mjs';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { parseArgs } from 'node:util';
import { parseDart } from './arch_dart.mjs';
import { checkSources, checkTests, compareBudget } from './arch_rules.mjs';
import { existsSync, lstatSync, readFileSync, readdirSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const core = 'packages/vela_core', desktop = 'apps/vela_desktop/lib';
const controller = desktop + '/src/app/vela_player_controller.dart';
const forbidden = /^(?:dart:(?:io|ffi|html)$|package:(?:flutter\/|http\/|vela_desktop\/|media_kit|sqlite3))/;
const jargon = /VelaDataDir|\bBYOR\b|Plan\s+B\b|侧车|conf\s+overlay|DPAPI|\brehost\b|\bM5b\b|backend=TensorRT|（Reduce Motion）|（Pre-release \/ RC \/ Beta）/i;
const secret = /(?<!\w)(?:[a-z]:[\\/]|[\w.+%-]+@[\w.-]+\.[a-z]{2,}\b)/gi;

// Read only literal arguments. Keep grouping distinct from expressions and records.
function themeLiteral(tokens, start) {
  let i = start;
  function take(word) {
    if (tokens[i]?.word !== word) return false;
    i++;
    return true;
  }
  const named = take('.') && tokens[i++]?.word;
  if (!take('(')) return false;
  function number() {
    let depth = 0;
    while (take('(')) depth++;
    // parseDart splits hex at the leading zero and decimals at the point.
    let raw = tokens[i++]?.word ?? '';
    if (raw === '0' && /^x/i.test(tokens[i]?.word)) raw += tokens[i++].word;
    if (take('.')) raw += '.' + tokens[i++]?.word;
    while (depth-- > 0) if (!take(')')) return NaN;
    return Number(raw.replaceAll('_', ''));
  }
  let value = number();
  if (named) {
    if (named !== 'fromARGB' && named !== 'fromRGBO') return false;
    const args = [value];
    while (args.length < 4 && take(',')) args.push(number());
    if (args.length !== 4) return false;
    if (named === 'fromRGBO' && args.pop() !== 1) return false;
    if (!args.every(n => Number.isInteger(n) && n >= 0 && n <= 255)) return false;
    value = args.reduce((acc, n) => acc * 256 + n, named === 'fromARGB' ? 0 : 255);
  }
  take(',');
  return take(')') && [0xff0a0b0e, 0xff0d0d0d, 0xffffffff].includes(value);
}

function checkThemeWhites(tokens, report) {
  for (const [i, {word, offset}] of tokens.entries()) {
    if (word === 'Colors' && tokens[i+1]?.word === '.' &&
        /^white(?:70|60|54|38|30|24|12|10)?$/.test(tokens[i+2]?.word)) report(offset);
    if (word === 'Color' && themeLiteral(tokens, i+1)) report(offset);
  }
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

const defaultRoot = resolve(import.meta.dirname, '../..');
const budgetFile = 'tool/vela_qa_mcp/arch_guard_budget.json';
const sourceRoot = desktop + '/src/';

// Keep the original scanner's code/literal split. Both sides use UTF-16 offsets.
function shellStructure(text, file) {
  const tokens = [], members = new Map();
  function add(raw, at, kind = 'literal') {
    tokens.push({i:tokens.length, raw, kind, at, end:at+raw.length});
  }
  parseDart(text, file, (word, at) => add(word, at, 'code'), add);
  const {declarations, runs, diagnostics} = parseShell(text, tokens.map(t => t.at));
  for (const [owner, name, start, end] of declarations) {
    const line = text.lastIndexOf('\n', start) + 1;
    members.set(name, members.has(name) ? null : owner + '\n' + text.slice(line, end));
  }
  let cursor = 0;
  for (const [end, signature] of runs) {
    if (!Number.isInteger(end) || end <= cursor || end > tokens.length ||
        !Array.isArray(signature) || signature.length !== 9 || signature.includes(null))
      throw Error('Incomplete shell protection');
    const member = JSON.stringify(signature.slice(0,2)), scope = JSON.stringify(signature);
    while (cursor < end) Object.assign(tokens[cursor++], {member, scope});
  }
  if (cursor !== tokens.length || typeof diagnostics !== 'boolean')
    throw Error('Incomplete shell protection');
  return {tokens, members, diagnostics};
}

function sameShellBlock(before, after, from, to, length) {
  const within = (tokens, start) => tokens.filter(t => t.at >= start && t.end <= start+length);
  const expected = within(before, from), actual = within(after, to);
  if (!expected.length || expected.length !== actual.length) return false;
  const sameToken = (a,b) => a?.raw === b.raw && a.kind === b.kind;
  const sameMember = (a,b) => a.member === b.member;
  const sameScope = (a,b) => a.scope === b.scope;
  if (!expected.every((t,i) => t.at-from === actual[i].at-to &&
      sameToken(t,actual[i]) && sameScope(t,actual[i]))) return false;

  // Deleting a copy elsewhere cannot compensate for a copy in a child closure.
  function count(tokens) {
    const matches = test => ({i}) => expected.every((t,j) => test(tokens[i+j],t));
    const hits = tokens.filter(matches(sameToken));
    return [hits.length, hits.filter(matches(sameMember)).length, hits.filter(matches(sameScope)).length];
  }
  const [total, members] = count(before), [copies, local, scoped] = count(after);
  return total === copies && members === local && scoped === 1;
}

// The original tree has no download_routes.dart. Accept only these two complete
// revisions, never independently interchangeable files. Both columns pin raw LF bytes.
const downloads = new Map([
  ['download_cancel_token.dart', [
    'a60bbbfa7b6917f7da7a42db7c05fe1045eb81dd74578bbde10e4182193ef5b7',
    '18496065f7ce05be252df72587c6bdb48219e8839f249980c6760e39fd7f5522']],
  ['download_routes.dart', [null,
    'df571447cb296448415873639a18ffd411fbad01dbe3068b0434b569c3b88106']],
  ['enhancement_downloader.dart', [
    '3d7406e4e2474a6dbbabd3b26f9a319889c20ec74be5b833c4c61394cfae5b83',
    '9b3096c9eccfd8fb688d3be28c5fba773d51d86f3f41cdddd806b9fb0771dc43']],
  ['enhancement_installer_service.dart', [
    'ef4794fd332640a8f765ae94b4cfc75b449b8b1fa114236fc83a363d8fc5fae2',
    '89d5ce530b8e8c3dee48b4d51d684c0febda04edfc125c8982dfdac94587d1db']],
].map(([name, pair]) => [sourceRoot+'quality/'+name, pair]));

// A successful workshop save requires both sides of the persistence contract.
const slotSave = new Map([
  ['vela_enhancement_store.dart', [
    '65416a11e44952cfe0eabc0682731b8df2a6f2fbe756309142e55d3939832515',
    'ff60f927bf6cdac41d8c4c5fd64222cda108824aa1c6d5295d1a1ee56d68e261']],
  ['enhancement_service.dart', [
    '7147fd11a0d883f0c793647506b18738797c70a4ddb9c2af4624f8998d0e2210',
    '523d3feee1a6bb0aa62c8d755a93caa5cef64f2c61c5ea8aa43b93dadb962b1f']],
].map(([name, pair]) => [sourceRoot+'quality/'+name, pair]));

// Startup, modal shutdown and playback must match one complete revision.
// The fourth column inherits the reviewed bytes for every row except the worker, backend and transport.
const originalBackend = '4bf80a111fc16c0c5905dcc66fabd0c6021326e5459bd59005cab1638830c40f';
const runner = new Map([
  ['windows/runner/flutter_window.cpp', [
    '1f56771e014121cbd94c96db0aae0ba9771e0b658eae3b912216296d90ecdb32',
    'f4a96e599c83d63236862bb5b7fb1209188d221ebcd5d055a8b325b96df7a429',
    '9cc59bcb5729877c91bb81bf735ed5a2027168198b587ffe3e422afab1152c03']],
  ['windows/runner/flutter_window.h', [
    '71d60e57baeeca3eb102fe8b65088b9347683fa13cbe845d9e62b21878220a3f',
    '957d6a44750b83ccee014a3be8f05ae7cb968f331d545e10a2f3cd1187cfdb41',
    '0a34f83b26a54f2607699637369cbdc769ac666c4c363f4954c974fbf13df080']],
  ['windows/runner/main.cpp', [
    '2dd55275aeb2505d92ea20db28db7bb58932afd31265b9ad6fa07da7f0122073',
    'bc9dff9576959fda65572da77fee760ffe10f9b466cf01453ef1ebfd1f3c92d3',
    '6b6049799ad4dd803e52142a94f4677f5d652bbf6f7dcbb60c6f4936447c72bb']],
  ['windows/runner/vulkan_probe.cpp', [
    '44c67cda5bb5614e0027a6b589a7d86a754ddfd13383819faefb59bafca23561',
    '6e25768a27071b4002dd09c352034896fde26afc3d7b74236acf5d95a5380672',
    '6e25768a27071b4002dd09c352034896fde26afc3d7b74236acf5d95a5380672']],
  ['windows/runner/CMakeLists.txt', [
    'cd1ae8e1e84bae4793521d041ff093c88107bfd2fd3c4c50b105cf78092653c1',
    'cd1ae8e1e84bae4793521d041ff093c88107bfd2fd3c4c50b105cf78092653c1',
    'a438eb4e708ff8769ab8ac2669ced6ad7623edd94d10e5b55c5606f37014d181']],
  ['windows/runner/playback_worker.cpp', [null, null,
    '7602dfd23ef5894651c9d1a178f05abfd963521816f7b03ad68593c9fb419d91'],
    '0a8623bbfddb29b6d0df89e47e9d19c4b8d3d873722e3ef243f1d1d604439d2e'],
  ['windows/runner/playback_worker.h', [null, null,
    '790e0e900f13c2ec1088a2adbea6a4410a97d5a28d0788359b52240666365a38']],
  ['windows/runner/playback_transport.cpp', [null, null,
    '8c49f62ce0f51bc1bfc98a5a0a02cb94261aab88d38992af48b09008712b5a2b']],
  ['windows/runner/playback_transport.h', [null, null,
    '2efa8a3f130558e8ad027fa40eebe2e637b8eb045804b16b50d2cd5ad4f8a347']],
  ['lib/src/playback/isolated_player_backend.dart', [null, null,
    'cc20243edb0645d7c8268cef75a86c14da6a51607d43abda739aed08a4bb6e8f']],
  ['lib/src/playback/playback_command_router.dart', [null, null,
    'ac2290e911a97bfab03e3dc2c242c2a2c9e99551a788f89fa4fbcd8adac600de']],
  ['lib/src/playback/playback_state_codec.dart', [null, null,
    '9046fa4d5fa857a8fe9c465c9afe55fdbd94474036396318e38698ffbdd090fb']],
  ['lib/src/playback/playback_transport.dart', [null, null,
    '804a1f268e0b6ceeab73d52a2b29d1205510ad976c68a32c906be3b880bec806'],
    '1c5832164c9b4895c469b0814183684ce981f401d80ac16038deb0e7e77a5be7'],
  ['lib/src/playback/playback_wire.dart', [null, null,
    '46e6d5cb4f5e869763b5481785d63996b7350c2f40e20de61201c8dd8180a46a']],
  ['lib/src/playback/playback_worker_entry.dart', [null, null,
    'a53c2a63b100b72d641f557a1c312eedad69857a2b41cabe2e420bd9c8ddfa33']],
  ['lib/src/playback/libmpv_plan_b_player_backend.dart',
    [originalBackend, originalBackend, originalBackend],
    'cd9f5d1a6b00f10eb0b0949095cd28748ccb9895a000ce46f07ddd54eb6a2acf',
    '3e835d2c90d72d48ee4beaae1ed1b7e0c2a4dd86b1b18d825abdef398a5ada50'],
].map(([file, hashes, retained = hashes[2], confirmed = retained]) => ['apps/vela_desktop/'+file, [...hashes, retained, confirmed]]));

function exactPath(root, path) {
  const components = path.split('/');
  const file = components.pop();
  let parent = root;
  for (const part of components) {
    if (!readdirSync(parent).includes(part)) return false;
    parent = join(parent,part);
    if (!lstatSync(parent).isDirectory()) return false;
  }
  return readdirSync(parent).includes(file);
}

function checkRevision(root, hash, git, bytes, reject, name, revision, present, result) {
  const paths = [...revision.keys()], blobs = new Map();
  const digest = data => createHash('sha256').update(data).digest('hex');
  function snapshot(ref) {
    const state = new Map();
    const args = ref ? ['ls-tree','-z',ref] : ['ls-files','--stage','-v','-z'];
    for (const record of git(...args,'--',...paths).split('\0')) {
      if (!record) continue;
      const [metadata,path] = record.split('\t');
      const match = ref ? /^100644 blob ([a-f0-9]+)$/.exec(metadata)
        : /^H 100644 ([a-f0-9]+) 0$/.exec(metadata);
      if (!revision.has(path) || !match || state.has(path)) {
        reject(path,'Unexpected '+name+' path, mode or Git stage');
        continue;
      }
      const id = match[1];
      if (!blobs.has(id)) blobs.set(id,digest(bytes('cat-file','blob',id)));
      state.set(path,blobs.get(id));
    }
    return state;
  }
  const work = new Map();
  for (const path of paths) {
    const full = join(root,path);
    const stat = lstatSync(full,{throwIfNoEntry:false});
    if (!stat) continue;
    // Exact spelling and regular parent directories must also survive the source walk.
    if (!stat.isFile() || (stat.mode & 0o111) || !present(path)) {
      reject(path,'Unexpected '+name+' path or file mode');
      continue;
    }
    work.set(path,digest(readFileSync(full)));
  }
  const layers = {baseline:snapshot(hash), head:snapshot('HEAD'), index:snapshot(), worktree:work};
  const labels = revision === runner ? ['original', 'probe', 'reviewed', 'retained', 'confirmed'] : ['original', 'reviewed'];
  let floor = 0;
  for (const [layer, state] of Object.entries(layers)) {
    // Require one complete byte-identical revision per layer. Never allow
    // a staged partial migration or a working tree older than its index.
    const diffs = labels.map((_, column) =>
      paths.filter(path => (state.get(path) ?? null) !== revision.get(path)[column]));
    const end = layer === 'baseline' ? 1 : labels.length;
    const index = diffs.findIndex((diff,i) => i >= floor && i < end && !diff.length);
    if (index < 0) {
      result[layer] = 'invalid';
      const [closest] = diffs.slice(floor,end).sort((a,b) => a.length-b.length);
      for (const path of closest) reject(path,'Incomplete or unapproved '+name+' set in '+layer);
    } else {
      floor = index;
      result[layer] = labels[index];
    }
  }
  return result.worktree === 'reviewed' || result.worktree === 'probe' ||
    (revision === runner && ['retained','confirmed'].includes(result.worktree));
}

function frozenLock(root, budget, ref, reason, summary, fail, files) {
  const reject = (file, message) => fail('frozenPathLock', file, message);
  const git = (...args) => bytes(...args).toString('utf8');
  function bytes(...args) {
    // The MCP stdio environment strips inherited Git config. Trust only the
    // checkout executing this script, never arbitrary caller-supplied roots.
    if (root === defaultRoot) args.unshift('-c', 'safe.directory=' + root.replaceAll('\\','/'));
    return execFileSync('git', args, {cwd:root, stdio:['ignore','pipe','pipe'],
      windowsHide:true, maxBuffer:8 * 1024 * 1024});
  }
  try {
    const hash = git('rev-parse','--verify','--end-of-options', ref + '^{commit}').trim();
    if (hash !== budget.baseline.commit || (root === defaultRoot &&
        hash !== '3c9e91c869f62d445bd1eff789813bdf5e6be58b')) {
      reject('', 'Unexpected baseline commit');
      return;
    }
    const paths = budget.frozenPaths;
    let reviewed;
    if ((root === defaultRoot || files.has(budget.shellProtection.file)) &&
        git('ls-tree','--name-only','HEAD','--',budgetFile).trim()) {
      // A reviewed reduction becomes the ceiling for the next working tree.
      reviewed = JSON.parse(git('show', 'HEAD:' + budgetFile));
      if (root === defaultRoot) compareBudget(reviewed, budget, fail);
    }
    const tracked = git('ls-tree','-r','--name-only','-z',hash,'--',...paths).split('\0').filter(Boolean);
    summary.frozenRunnerFiles = tracked.filter(f => f.startsWith(paths[0])).length;
    summary.frozenTrackedFiles = tracked.length;
    const changed = new Set();
    // The extra staged comparison catches an index edit undone only in the working tree.
    for (const options of [['HEAD'], [], ['--cached']]) {
      const diff = git('diff','--no-ext-diff','--no-renames','--name-status','-z',
        ...options,hash,'--',...paths).split('\0');
      for (let i=1; i<diff.length; i+=2) changed.add(diff[i]);
    }
    for (const file of git('ls-files','--others','--exclude-standard','-z','--',...paths).split('\0'))
      if (file) changed.add(file);
    const inspected = root === defaultRoot || tracked.some(file => downloads.has(file));
    const reviewedDownloads = inspected && checkRevision(root,hash,git,bytes,reject,
      'download',downloads,path=>files.has(path.slice(sourceRoot.length)),summary.frozenDownloads={});
    const reviewedSlotSave = (root === defaultRoot || tracked.some(file => slotSave.has(file))) &&
      checkRevision(root,hash,git,bytes,reject,'slot save',slotSave,
        path=>files.has(path.slice(sourceRoot.length)) && exactPath(root,path),summary.frozenSlotSave={});
    const reviewedRunner = (root === defaultRoot || tracked.some(file => runner.has(file))) &&
      checkRevision(root,hash,git,bytes,reject,'runner',runner,path=>exactPath(root,path),summary.frozenRunner={});
    summary.frozenChanges = [...changed].sort();
    if (reason?.trim()) summary.frozenOverride = reason.trim();
    else for (const file of changed) {
      if (reviewedDownloads && downloads.has(file)) continue;
      if (reviewedSlotSave && slotSave.has(file)) continue;
      if (reviewedRunner && runner.has(file)) continue;
      reject(file, 'Changed frozen path');
    }

    const {file, ranges, protectedMembers:names} = budget.shellProtection;
    if (files.has(file) || budget.fileBudgets[file]?.mode === 'shellException' || root === defaultRoot) {
      const invalid = message => reject(sourceRoot + file, message);
      const shell = files.get(file)?.text;
      if (!shell || !Array.isArray(names) || names.length !== 13 || new Set(names).size !== names.length ||
          !Array.isArray(ranges) || ranges.length !== 30) return invalid('Incomplete shell protection');
      const baseline = git('show', hash + ':' + sourceRoot + file).replace(/\r\n?/g,'\n');
      let before, after;
      try {
        before = shellStructure(baseline, file);
        after = shellStructure(shell, file);
      } catch (error) {
        return invalid('Shell Analyzer unavailable: ' + error.message.replace(secret, '[redacted]').slice(0,240));
      }
      for (const name of names) {
        if (!before.members.get(name) || before.members.get(name) !== after.members.get(name))
          return invalid('Missing, ambiguous or changed protected member ' + name);
      }

      const base = baseline.split('\n');
      if (base.at(-1) === '') base.pop();
      const lineOffsets = [0];
      for (const line of base) lineOffsets.push(lineOffsets.at(-1) + line.length + 1);
      const source = '\n'+base.join('\n')+'\n', target = '\n'+shell.replace(/\n$/,'')+'\n';
      function occurrences(text, section) {
        let count = 0, from = -1;
        while ((from = text.indexOf(section,from+1)) >= 0) count++;
        return count;
      }
      let offset = 0, last = 0, blocks = 0;
      for (const range of ranges) {
        if (!Array.isArray(range) || range.length !== 2 || !range.every(Number.isInteger))
          return invalid('Invalid protected range');
        const [start,end] = range;
        if (start <= last || end < start || end > base.length) return invalid('Invalid range at ' + start);
        last = end;
        // Keep the historical blank in the ordering check, never as a search pattern.
        if (start === 272 && end === 272) {
          if (base[271] !== '') return invalid('Expected blank baseline line 272');
          continue;
        }
        const section = '\n'+base.slice(start-1,end).join('\n')+'\n';
        if (!section.trim()) return invalid('Empty protected range at ' + start);
        // Some single-line blocks recur. Do not let another copy cover a deletion.
        const index = target.indexOf(section,offset);
        if (index < 0 || occurrences(source,section) !== occurrences(target,section))
          return invalid('Missing or ambiguous protected OSD block at baseline line ' + start);
        // The extra newline in target cancels the leading newline of section.
        if (!sameShellBlock(before.tokens, after.tokens, lineOffsets[start-1], index, section.length-1))
          return invalid('Changed executable OSD block or scope at baseline line ' + start);
        offset = index + section.length - 1;
        blocks++;
      }
      if (blocks !== 29) return invalid('Expected 29 protected OSD blocks');
      // A same-size substitution of an unrelated, valid declaration or range
      // would otherwise pass both the count and the baseline comparison.
      const prior = reviewed?.shellProtection;
      if (prior && (file !== prior.file ||
          JSON.stringify(names) !== JSON.stringify(prior.protectedMembers) ||
          JSON.stringify(ranges) !== JSON.stringify(prior.ranges)))
        return invalid('Changed shell protection manifest');
      if (before.diagnostics || after.diagnostics) return invalid('Incomplete shell protection');
    }
  } catch {
    reject('', 'Cannot resolve or inspect Git baseline ' + ref);
  }
}

export function runArchGuard({ repoRoot = defaultRoot, diffBase, allowFrozenReason, wave } = {}) {
  repoRoot = resolve(repoRoot);
  const files = new Map(), summary = {}, warnings = [];
  const path = join(repoRoot, budgetFile);
  // Older API consumers use tiny, pre-budget, non-repository fixtures.
  const budget = existsSync(path) ? JSON.parse(readFileSync(path,'utf8')) : null;
  const violations = [];
  const checks = { corePurity: 'PASS', noBackdropFilter: 'PASS', noUiJargon: 'PASS', noHardcodedThemeWhite: 'PASS',
    noHardcodedSecretsOrDrives: 'PASS', controllerLineGuard: { lines: null, warnThreshold: 1200, failThreshold: 1350 } };
  function scan(file) {
    const src = readFileSync(join(repoRoot, file), 'utf8').replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
    if (file.endsWith('.dart') && src.includes('\0')) {
      fail('domainBoundaries', file, 'Invalid Dart text');
      return;
    }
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
    const from = file.slice(sourceRoot.length);
    const themeTokens = ui && /^ui\/(workspace|control_center)\//.test(from) ? [] : null;
    const info = parseDart(src, from, (word, offset) => {
      themeTokens?.push({word, offset});
      if (word === 'import' || word === 'export') directive = true;
      if (word === ';') directive = false;
      if (ui && word === 'BackdropFilter') report('noBackdropFilter', lineAt(offset));
    }, (value, offset) => {
      themeTokens?.push({word: '#', offset});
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
    }, !!budget?.constDataAllowlist[from]);
    if (themeTokens) checkThemeWhites(themeTokens, offset => report('noHardcodedThemeWhite', lineAt(offset)));
    if (file.startsWith(sourceRoot)) files.set(from, { ...info, lines:lines.length,
      text:from === budget?.shellProtection.file ? src : undefined });
    else if (budget) {
      for (const edge of info.edges.filter(e => e.directive.startsWith('part'))) {
        if (!budget.coreParts.some(e => e.file === file && e.directive === edge.directive && e.uri === edge.uri))
          fail('fileLineRatchet', file, 'New ' + edge.directive, edge.line);
      }
    }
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
  function fail(rule, file, snippet, line = 1, details = {}) {
    checks[rule] = 'FAIL';
    if (file && !/^(apps|packages|tool)\//.test(file)) file = sourceRoot + file;
    violations.push({rule, file, line, snippet, ...details});
  }
  if (budget) {
    for (const name of ['domainBoundaries','fileLineRatchet','testNamingGuard','frozenPathLock'])
      checks[name] ??= 'PASS';
    if (wave) budget.wave = wave;
    if (repoRoot !== defaultRoot && !existsSync(join(repoRoot,'.git')) && diffBase === undefined)
      checks.frozenPathLock = 'NOT_RUN';
    checkSources(files, budget, summary, fail, warnings);
    const tests = [];
    for (const dir of ['apps/vela_desktop/test', core + '/test']) {
      if (!existsSync(join(repoRoot, dir))) continue;
      for (const name of readdirSync(join(repoRoot,dir), {recursive:true}))
        if (name.endsWith('_test.dart')) tests.push(dir + '/' + name.replaceAll('\\','/'));
    }
    checkTests(tests, budget, summary, fail);
  } else if (repoRoot === defaultRoot || existsSync(join(repoRoot,'.git')) || diffBase) {
    fail('domainBoundaries', budgetFile, 'Missing architecture budget');
  }
  if (budget && (diffBase !== undefined || repoRoot === defaultRoot || existsSync(join(repoRoot,'.git'))))
    frozenLock(repoRoot, budget, diffBase ?? budget.baseline.ref, allowFrozenReason, summary, fail, files);
  return { status: violations.length ? 'FAIL' : 'PASS', checks, violations, summary, warnings };
}

export function guardOptions(args) {
  const {values} = parseArgs({args, options:{
    'diff-base': {type:'string'}, 'allow-frozen-reason': {type:'string'}, wave: {type:'string'}
  }});
  return {diffBase:values['diff-base'], allowFrozenReason:values['allow-frozen-reason'], wave:values.wave};
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const result = runArchGuard(guardOptions(process.argv.slice(2)));
    console.log(JSON.stringify(result));
    if (result.status === 'FAIL') process.exitCode = 1;
  } catch (error) {
    console.log(JSON.stringify({status:'FAIL', checks:{}, violations:[{rule:'archGuard', snippet:error.message}]}));
    process.exitCode = 1;
  } finally {
    closeShellParser();
  }
}
