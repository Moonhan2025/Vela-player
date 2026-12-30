import { spawn } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { delimiter, isAbsolute, join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { MessageChannel, receiveMessageOnPort, Worker, workerData } from 'node:worker_threads';

const toolRoot = resolve(import.meta.dirname, '../..');
const config = join(toolRoot, 'packages/vela_core/.dart_tool/package_config.json');
const entry = join(import.meta.dirname, 'arch_shell_ast.dart');
const cold = 30000, hot = 5000, shutdown = 2000;

function executable() {
  if (!existsSync(config)) throw Error('Missing Core package_config.json');
  const packages = JSON.parse(readFileSync(config, 'utf8'));
  const analyzer = packages.packages.find(p => p.name === 'analyzer');
  if (!analyzer || !existsSync(fileURLToPath(new URL(analyzer.rootUri, pathToFileURL(config)))))
    throw Error('Missing Core Analyzer dependency');
  const bins = [];
  const flutter = root => join(root, 'bin/cache/dart-sdk/bin');
  if (process.env.DART_SDK) bins.push(join(process.env.DART_SDK, 'bin'));
  if (process.env.FLUTTER_ROOT) bins.push(flutter(process.env.FLUTTER_ROOT));
  if (packages.flutterRoot) bins.push(flutter(fileURLToPath(packages.flutterRoot)));
  for (const dir of (process.env.PATH ?? '').split(delimiter)) {
    if (isAbsolute(dir)) bins.push(dir, join(dir, 'cache/dart-sdk/bin'));
  }
  for (const dir of bins.filter(isAbsolute)) {
    for (const name of ['dartvm', 'dart']) {
      const path = join(dir, name + (process.platform === 'win32' ? '.exe' : ''));
      if (existsSync(path)) return path;
    }
  }
  throw Error('Missing Dart SDK');
}

// Only this thread owns child stdio and timers. A failed transaction poisons
// the session. Never accept another line from it, even after a late reply.
function serve({port, state, command}) {
  let pending, timer, failure, closed = false, stderr = '';
  function reply(result) {
    clearTimeout(timer);
    port.postMessage({id:pending.id, result, error:failure});
    pending = undefined;
    Atomics.store(state, 0, 1);
    Atomics.notify(state, 0);
  }
  function abort(reason) {
    failure ??= reason;
    if (!closed) child.kill();
    else if (pending) reply();
  }
  let child;
  try {
    child = spawn(command, ['--packages=' + config, entry], {
      shell:false, windowsHide:true, cwd:toolRoot, stdio:'pipe',
    });
  } catch (error) {
    failure = 'Dart startup failed ' + error.code;
    port.once('message', request => { pending = request; reply(); });
    return;
  }
  Atomics.store(state, 1, child.pid ?? 0);
  child.stderr.setEncoding('utf8').on('data', s => { stderr = (stderr + s).slice(-2048); });
  child.on('error', e => abort('Dart startup failed ' + e.code));
  child.stdin.on('error', e => abort('Dart input failed ' + e.code));
  child.on('close', code => {
    closed = true;
    Atomics.store(state, 1, 0);
    if (!pending?.close || code !== 0) {
      failure ??= 'Dart exited ' + code + (stderr ? ' ' + stderr : '');
    }
    if (pending) reply();
  });

  let ready = false;
  function send() {
    clearTimeout(timer);
    timer = setTimeout(() => abort('Dart parser timeout'), hot);
    child.stdin.write(JSON.stringify(pending) + '\n', 'utf8');
  }
  const lines = createInterface({input:child.stdout.setEncoding('utf8'), crlfDelay:Infinity});
  lines.on('error', () => abort('Dart output failed'));
  lines.on('line', line => {
    if (failure) return;
    let data;
    try { data = JSON.parse(line); }
    catch { return abort('Invalid Dart JSON Lines'); }
    if (!ready && data?.ready === true) {
      ready = true;
      if (pending) send();
      return;
    }
    if (!ready || !pending || pending.close || data?.id !== pending.id)
      return abort('Unexpected Dart response ID');
    if (data.error || !data.result) return abort('Dart AST analysis failed');
    if (!Array.isArray(data.result.runs) || !Array.isArray(data.result.declarations) ||
        typeof data.result.diagnostics !== 'boolean') return abort('Invalid Dart AST response');
    reply(data.result);
  });
  port.on('message', request => {
    pending = request;
    if (closed) return reply();
    if (request.close) {
      timer = setTimeout(() => abort('Dart shutdown timeout'), shutdown);
      child.stdin.end();
    } else if (ready) send();
    else timer = setTimeout(() => abort('Dart startup timeout'), cold);
  });
}

let session, sequence = 0;
function start() {
  const command = executable();
  const state = new Int32Array(new SharedArrayBuffer(8));
  const {port1:port, port2} = new MessageChannel();
  const thread = new Worker(new URL(import.meta.url), {
    workerData:{shellParser:true, port:port2, state, command},
    transferList:[port2], execArgv:[],
  });
  thread.on('error', () => {
    Atomics.store(state, 0, -1);
    Atomics.notify(state, 0);
  });
  thread.unref();
  port.unref();
  process.once('beforeExit', closeShellParser);
  return {thread, port, state};
}

function dispose() {
  const {thread, port, state} = session;
  session = undefined;
  process.off('beforeExit', closeShellParser);
  port.close();
  // Last resort if the worker itself stopped servicing timers.
  const pid = Atomics.load(state, 1);
  if (pid) {
    try { process.kill(pid); }
    catch (error) { if (error.code !== 'ESRCH') throw error; }
  }
  void thread.terminate();
}

function transact(request, timeout) {
  const {port, state} = session;
  const id = ++sequence;
  Atomics.store(state, 0, 0);
  port.postMessage({id, ...request});
  if (Atomics.wait(state, 0, 0, timeout + shutdown) === 'timed-out')
    throw Error('Dart worker timeout');
  const response = receiveMessageOnPort(port)?.message;
  if (response?.id !== id) throw Error('Invalid Dart worker response');
  if (response.error) throw Error(response.error);
  return response.result;
}

export function parseShell(source, offsets) {
  const timeout = session ? hot : cold + hot;
  session ??= start();
  try {
    return transact({source, offsets}, timeout);
  } catch (error) {
    dispose();
    throw error;
  }
}

export function closeShellParser() {
  if (!session) return;
  try { transact({close:true}, shutdown); }
  finally { dispose(); }
}

export function shellParserPid() {
  return session && Atomics.load(session.state, 1);
}

if (workerData?.shellParser) serve(workerData);
