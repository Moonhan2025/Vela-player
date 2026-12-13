import { createReadStream } from 'node:fs';
import { open, readFile, readdir, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { createInterface } from 'node:readline';
import { join, resolve, relative } from 'node:path';

export async function parseLog({ logPath, tailLines = 20 }) {
  const surface = [], targetNits = [], cudaErrors = [], disabledAji = [], tail = [];
  let errors = 0, line = 0;
  for await (const s of createInterface({ input: createReadStream(logPath), crlfDelay: Infinity })) {
    line++;
    if (/Picked surface configuration/i.test(s)) {
      surface.push({ line, detail: s.split(/Picked surface configuration:?\s*/i).pop(),
        mode: /hdr10|st2084|\bpq\b|hlg/i.test(s) ? 'HDR' :
          /srgb|bt[._]?709|sdr/i.test(s) ? 'SDR' : 'unknown' });
    }
    const nit = s.match(/Dynamic tone map target[^0-9]*(\d+(?:\.\d+)?)\s*nits?/i);
    if (nit) targetNits.push(Number(nit[1]));
    if (/cudaError/i.test(s)) cudaErrors.push({ line, text: s });
    if (/Disabling filter @?aji\b/i.test(s)) disabledAji.push({ line, text: s });
    if (/\[\s*(?:e|f|error|fatal)\s*\]|\b(?:error|fatal)\s*:/i.test(s)) errors++;
    tail.push(s);
    if (tail.length > tailLines) tail.shift();
  }
  return { surface, targetNits, cudaErrors, disabledAji, errors, tail };
}

async function fingerprint(path) {
  try {
    const file = await open(path, 'r');
    try {
      const before = await file.stat({ bigint: true });
      const hash = createHash('sha256');
      for await (const data of file.createReadStream({ autoClose: false })) hash.update(data);
      const after = await file.stat({ bigint: true });
      if (before.mtimeNs !== after.mtimeNs || before.size !== after.size) throw Error('changed');
      return { bytes: Number(after.size), mtimeNs: String(after.mtimeNs), sha256: hash.digest('hex') };
    } finally { await file.close(); }
  } catch (e) {
    if (e.code === 'ENOENT') return null;
    throw e;
  }
}

export async function sentinels({ action, paths, snapshotPath }) {
  const snapshot = resolve(snapshotPath);
  const files = {};
  for (const name of paths) {
    const path = resolve(name);
    files[path] = await fingerprint(path);
  }
  if (action === 'snapshot') {
    await writeFile(snapshot, JSON.stringify(files), { flag: 'wx' });
    return { snapshot, files };
  }
  const original = JSON.parse(await readFile(snapshot, 'utf8'));
  const results = [];
  for (const path of new Set([...Object.keys(original), ...Object.keys(files)])) {
    const current = Object.hasOwn(files, path) ? files[path] : null;
    const baseline = original[path];
    const status = !current ? 'MISSING' :
      ['bytes', 'mtimeNs', 'sha256'].every(k => current[k] === baseline?.[k]) ? 'UNCHANGED' : 'MODIFIED';
    results.push({ path, status, current });
  }
  return { results, pass: results.every(r => r.status === 'UNCHANGED') };
}

export async function scan(root) {
  const hits = [];
  async function walk(dir) {
    for (const entry of await readdir(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isSymbolicLink() ||
          /^(?:(?:aji.*|nvinfer_.*)\.dll|.*\.(?:onnx|engine|trt|7z)|\.qoder|.*uosc_danmaku.*)$/i.test(entry.name)) {
        hits.push(relative(root, path));
      } else if (entry.isDirectory()) await walk(path);
    }
  }
  await walk(root);
  return hits;
}

export function parseBench(stdout) {
  const runs = [], summary = {};
  const number = v => v === 'NA' ? null : Number(v.replace(',', '.'));
  for (const line of stdout.trim().split(/\r?\n/)) {
    if (line.startsWith('{')) runs.push(JSON.parse(line));
    const m = line.match(/^(\w+) n=(\d+) median=(\S+) P95=(\S+)$/);
    if (m) summary[m[1]] = { n: +m[2], median: number(m[3]), p95: number(m[4]) };
  }
  if (!runs.length || !summary.processWallMs || !summary.appFirstFrameMs) throw Error('benchmark');
  return { runs, summary };
}
