import { execFileSync } from 'node:child_process';
import { createReadStream } from 'node:fs';
import { lstat, open, readFile, readdir, realpath, stat, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { createInterface } from 'node:readline';
import { dirname, isAbsolute, join, resolve, relative, sep } from 'node:path';
import { crc32, inflateSync } from 'node:zlib';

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

async function fingerprint(path, inspect) {
  try {
    const file = await open(path, 'r');
    try {
      const before = await file.stat({ bigint: true });
      const hash = createHash('sha256');
      for await (const data of file.createReadStream({ autoClose: false })) {
        hash.update(data);
        inspect?.(data);
      }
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

export async function scan(root, files) {
  if (!(await lstat(root)).isDirectory()) return ['invalid root'];
  const hits = [];
  async function walk(dir) {
    for (const entry of await readdir(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isSymbolicLink() ||
          /^(?:(?:aji.*|nvinfer_.*)\.dll|.*\.(?:onnx|engine|trt|7z)|\.qoder|.*uosc_danmaku.*)$/i.test(entry.name)) {
        hits.push(relative(root, path));
      } else if (entry.isDirectory()) await walk(path);
      else if (entry.isFile()) files?.add(relative(root, path).split(sep).join('/'));
      else hits.push(relative(root, path));
    }
  }
  await walk(root);
  return hits;
}

// Trust is provisioned by the server operator, never by MCP request arguments.
// The digest must come from the ordinary release builder independently of this tree.
async function releaseReceipt(root) {
  const path = process.env.VELA_RELEASE_RECEIPT;
  const pin = process.env.VELA_RELEASE_RECEIPT_SHA256;
  if (!path || !pin) return null;
  if (!isAbsolute(path) || !/^[a-f0-9]{64}$/i.test(pin)) throw Error('receipt');
  const fromRoot = relative(await realpath(root), await realpath(path));
  if (!isAbsolute(fromRoot) && !fromRoot.startsWith('..' + sep)) throw Error('receipt');
  const bytes = await readFile(path);
  if (createHash('sha256').update(bytes).digest('hex') !== pin.toLowerCase()) throw Error('digest');
  const receipt = JSON.parse(bytes.toString('utf8').replace(/^\uFEFF/, ''));
  if (![1, 2].includes(receipt.schema) || receipt.build !== 'windows-release' ||
      receipt.define !== 'VELA_TEST_BRIDGE=false' || !receipt.files ||
      typeof receipt.files !== 'object' || Array.isArray(receipt.files)) throw Error('receipt');
  return receipt;
}

const requiredArtifacts = ['vela_desktop.exe', 'data/app.so', 'libmpv-2.dll',
  'flutter_windows.dll', 'data/icudtl.dat', 'sqlite3.dll'];

export async function auditPackage(root, scanOnly = false) {
  const scope = scanOnly ? 'scanOnly' : 'release';
  const files = new Set();
  const hits = await scan(root, files);
  if (scanOnly) return { scope, hits, releaseStatus: 'NOT_RUN' };
  const fail = (code, extra) => ({ scope, hits, releaseStatus: 'FAIL', code, ...extra });
  if (hits.length) return fail('forbidden_artifacts');
  const missing = requiredArtifacts.filter(name => !files.has(name));
  if (missing.length) return fail('missing_artifacts', { missing });

  // Positive markers exclude the known QA AOT. Their absence is not proof.
  let qa = false, carry = Buffer.alloc(0);
  const aot = await fingerprint(join(root, 'data/app.so'), chunk => {
    const bytes = Buffer.concat([carry, chunk]);
    qa ||= bytes.includes('VELA_TEST_BRIDGE_TOKEN') || bytes.includes('VELA_TEST_BRIDGE_PORT');
    carry = bytes.subarray(-32);
  });
  if (qa) return fail('qa_bridge_marker');
  let expected;
  try { expected = (await releaseReceipt(root))?.files; }
  catch { return fail('invalid_release_receipt'); }
  if (!expected) return { scope, hits, releaseStatus: 'REVIEW', code: 'unverified_origin' };
  if (Object.keys(expected).length !== files.size) return fail('file_set_mismatch');
  for (const name of files) {
    if (!Object.hasOwn(expected, name)) return fail('file_set_mismatch');
    const actual = name === 'data/app.so' ? aot : await fingerprint(join(root, name));
    if (!actual || (!actual.bytes && requiredArtifacts.includes(name)) ||
        typeof expected[name] !== 'string' || actual.sha256 !== expected[name].toLowerCase()) {
      return fail('artifact_mismatch');
    }
  }
  return { scope, hits, releaseStatus: 'PASS', verifiedFiles: files.size };
}

const buildArgs = ['build', 'windows', '--release', '--no-pub', '--dart-define=VELA_TEST_BRIDGE=false'];
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

// The operator approves both the base and the exact index (including staged candidates).
export async function releaseSource(app) {
  const git = (...args) => execFileSync('git', args, { cwd: app, encoding: 'utf8' }).trim();
  const commit = git('rev-parse', 'HEAD'), tree = git('write-tree');
  if (commit !== process.env.VELA_RELEASE_COMMIT || tree !== process.env.VELA_RELEASE_TREE ||
      git('diff', '--name-only') || git('ls-files', '--others', '--exclude-standard', '--', '../..')) {
    throw Error('release source differs from approved commit/tree');
  }
  const spec = await readFile(join(app, 'pubspec.yaml'), 'utf8');
  const raw = /^version:\s*(\S+\+\d+)\s*$/m.exec(spec)?.[1];
  if (!raw) throw Error('release version needs a build number');
  return { commit, tree, raw, lock: sha256(await readFile(join(app, 'pubspec.lock'))),
    config: 'Release', args: buildArgs };
}

async function payload(root) {
  const names = new Set();
  if ((await scan(root, names)).length) throw Error('forbidden release payload');
  const files = Object.create(null);
  for (const name of names) {
    const path = join(root, name);
    if ((await lstat(path)).nlink !== 1) throw Error('linked release artifact');
    files[name] = (await fingerprint(path)).sha256;
  }
  return files;
}

// Called only after a clean ordinary build, never by the packager or auditPackage.
export async function issueRelease(app, runner, output, args) {
  const source = await releaseSource(app);
  if (JSON.stringify(args) !== JSON.stringify(buildArgs)) throw Error('release arguments');
  const cmake = await readFile(join(app, 'windows/flutter/ephemeral/generated_config.cmake'), 'utf8');
  const matches = [...cmake.matchAll(/"DART_DEFINES=([^"]*)"/g)];
  if (matches.length !== 1) throw Error('release defines missing');
  const defs = matches[0][1].split(',').map(v => Buffer.from(v, 'base64').toString());
  const [name, number] = source.raw.split('+');
  const define = 'VELA_TEST_BRIDGE=false';
  const flags = defs.filter(v => !/^FLUTTER_(VERSION|CHANNEL|GIT_URL|FRAMEWORK_REVISION|ENGINE_REVISION|DART_VERSION)=/.test(v));
  if (flags.sort().join('\n') !== [define, 'FLUTTER_BUILD_NAME='+name, 'FLUTTER_BUILD_NUMBER='+number].sort().join('\n')) {
    throw Error('release define or version mismatch');
  }
  if (!isAbsolute(output) || !outside(await realpath(app), await realpath(dirname(output)))) {
    throw Error('store receipt outside application');
  }
  const files = await payload(runner);
  const audit = await auditPackage(runner);
  if (audit.code !== 'unverified_origin' || Object.hasOwn(files, 'vela_runtime.json')) {
    throw Error('invalid release input or ambient receipt');
  }
  const bytes = JSON.stringify({ schema: 2, build: 'windows-release', define, ...source, files });
  await writeFile(output, bytes, { flag: 'wx' });
  return sha256(bytes);
}

function outside(root, path) {
  const rel = relative(root, path);
  return isAbsolute(rel) || rel.startsWith('..' + sep);
}

// Metadata is checked against independently approved source inputs. Stage additions
// come from a second, operator-pinned source manifest, never the staging directory.
export async function verifyReleaseInputs(runner, source, stage, status = 'PASS', output) {
  if (status !== 'PASS' || (await auditPackage(runner)).releaseStatus !== 'PASS') {
    throw Error('release audit did not pass');
  }
  const receipt = await releaseReceipt(runner);
  if (receipt?.schema !== 2 || source.config !== 'Release' ||
      ['commit', 'tree', 'lock', 'raw', 'config', 'args'].some(k =>
        !source[k] || JSON.stringify(receipt[k]) !== JSON.stringify(source[k]))) {
    throw Error('release metadata mismatch');
  }
  if (!stage && !output) return 'PASS';
  const root = await realpath(output || stage);
  if (output && stage && outside(root, await realpath(stage))) throw Error('stage location');
  const path = process.env.VELA_RELEASE_STAGE_POLICY;
  if (!path || !isAbsolute(path) || !outside(root, await realpath(path)) ||
      !outside(root, await realpath(process.env.VELA_RELEASE_RECEIPT)) ||
      !outside(await realpath(runner), await realpath(path))) throw Error('stage policy location');
  const bytes = await readFile(path);
  if (sha256(bytes) !== process.env.VELA_RELEASE_STAGE_POLICY_SHA256) throw Error('stage policy pin');
  const policy = JSON.parse(bytes.toString('utf8').replace(/^\uFEFF/, ''));
  if (policy.receipt !== process.env.VELA_RELEASE_RECEIPT_SHA256 || !policy.add ||
      typeof policy.add !== 'object' || Array.isArray(policy.add)) throw Error('stage policy');
  const remove = /(?:^|\/)(?:native_assets\.json|vulkan-1\.dll|vk_swiftshader\.dll|.*\.(?:pdb|exp|lib))$/i;
  const expected = Object.fromEntries(Object.entries(receipt.files).filter(([k]) => !remove.test(k)));
  const taken = new Set(Object.keys(receipt.files).map(k => k.toLowerCase()));
  for (const [key, hash] of Object.entries(policy.add)) {
    if (!/^(?:(?:danmu_api|LICENSES)\/.+|tools\/7zr\.exe|LICENSE|THIRD_PARTY_LICENSES\.md|UPSTREAM\.md|vela_runtime\.json)$/.test(key) ||
        taken.has(key.toLowerCase()) || !/^[a-f0-9]{64}$/.test(hash)) throw Error('stage policy entry');
    expected[key] = hash;
    taken.add(key.toLowerCase());
  }
  if (!stage) return 'PASS';
  const actual = await payload(stage);
  if (Object.keys(expected).length !== Object.keys(actual).length ||
      Object.keys(expected).some(k => expected[k] !== actual[k])) throw Error('stage artifact mismatch');
  return 'PASS';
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

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
// Allow UHD 8K screenshots, while bounding compressed data, scanlines and RGB/luma arrays.
const MAX_PNG_BYTES = 160 * 1024 * 1024;
const MAX_PIXELS = 32 * 1024 * 1024;
const PNG_CHANNELS = { 0: 1, 2: 3, 4: 2, 6: 4 };

function pngError(message, code = 'invalid_png') {
  const error = new Error(message);
  error.code = code;
  return error;
}

function paethPredictor(left, up, upLeft) {
  const p = left + up - upLeft;
  const pa = Math.abs(p - left);
  const pb = Math.abs(p - up);
  const pc = Math.abs(p - upLeft);
  if (pa <= pb && pa <= pc) return left;
  if (pb <= pc) return up;
  return upLeft;
}

export function decodePng(buffer) {
  if (buffer.byteLength > MAX_PNG_BYTES) throw pngError('PNG exceeds file size limit.');
  const bytes = Buffer.isBuffer(buffer) ? buffer : Buffer.from(buffer);
  if (bytes.length < 8 || !bytes.subarray(0, 8).equals(PNG_SIGNATURE)) {
    throw pngError('File is not a PNG image.');
  }
  let offset = 8;
  let width = 0, height = 0, colorType = -1, sawIhdr = false, sawIend = false;
  const idat = [];
  while (offset + 8 <= bytes.length) {
    const length = bytes.readUInt32BE(offset);
    const type = bytes.toString('ascii', offset + 4, offset + 8);
    const dataStart = offset + 8;
    const dataEnd = dataStart + length;
    if (dataEnd + 4 > bytes.length) throw pngError('Truncated PNG chunk.');
    const expectedCrc = bytes.readUInt32BE(dataEnd);
    const actualCrc = crc32(bytes.subarray(offset + 4, dataEnd)) >>> 0;
    if (expectedCrc !== actualCrc) throw pngError(`CRC mismatch in ${type} chunk.`);
    const data = bytes.subarray(dataStart, dataEnd);
    offset = dataEnd + 4;
    if (type === 'IHDR') {
      if (sawIhdr || length !== 13) throw pngError('Invalid PNG IHDR chunk.');
      sawIhdr = true;
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      const bitDepth = data[8];
      colorType = data[9];
      if (data[10] !== 0 || data[11] !== 0 || data[12] !== 0) {
        throw pngError('Unsupported PNG compression, filter or interlace method.');
      }
      if (width === 0 || height === 0) throw pngError('Invalid PNG dimensions.');
      if (width > 32768 || height > 32768 || width * height > MAX_PIXELS) {
        throw pngError('PNG exceeds pixel limit.');
      }
      if (bitDepth !== 8) throw pngError(`Unsupported PNG bit depth ${bitDepth}.`);
      if (!(colorType in PNG_CHANNELS)) {
        throw pngError(`Unsupported PNG color type ${colorType}.`);
      }
    } else if (type === 'IDAT') {
      if (!sawIhdr) throw pngError('PNG IDAT chunk before IHDR.');
      idat.push(data);
    } else if (type === 'IEND') {
      sawIend = true;
      break;
    }
  }
  if (!sawIhdr || !sawIend || idat.length === 0) throw pngError('Incomplete PNG image.');
  const channels = PNG_CHANNELS[colorType];
  const stride = width * channels;
  const expectedLength = (stride + 1) * height;
  let raw;
  try {
    raw = inflateSync(Buffer.concat(idat), { maxOutputLength: expectedLength });
  } catch {
    throw pngError('Corrupt or oversized PNG compressed data.');
  }
  if (raw.length !== expectedLength) throw pngError('Invalid PNG pixel data length.');
  const pixels = Buffer.alloc(stride * height);
  let previousRow = Buffer.alloc(stride);
  for (let y = 0; y < height; y++) {
    const rowStart = y * (stride + 1);
    const filter = raw[rowStart];
    const source = raw.subarray(rowStart + 1, rowStart + 1 + stride);
    const out = pixels.subarray(y * stride, (y + 1) * stride);
    for (let x = 0; x < stride; x++) {
      const left = x >= channels ? out[x - channels] : 0;
      const up = previousRow[x];
      const upLeft = x >= channels ? previousRow[x - channels] : 0;
      let reconstructed;
      switch (filter) {
        case 0: reconstructed = source[x]; break;
        case 1: reconstructed = source[x] + left; break;
        case 2: reconstructed = source[x] + up; break;
        case 3: reconstructed = source[x] + Math.floor((left + up) / 2); break;
        case 4: reconstructed = source[x] + paethPredictor(left, up, upLeft); break;
        default: throw pngError(`Unsupported PNG row filter ${filter}.`);
      }
      out[x] = reconstructed & 0xff;
    }
    previousRow = out;
  }
  const rgb = new Uint8Array(width * height * 3);
  for (let i = 0; i < width * height; i++) {
    const base = i * channels;
    if (channels >= 3) {
      rgb[i * 3] = pixels[base];
      rgb[i * 3 + 1] = pixels[base + 1];
      rgb[i * 3 + 2] = pixels[base + 2];
    } else {
      const gray = pixels[base];
      rgb[i * 3] = gray;
      rgb[i * 3 + 1] = gray;
      rgb[i * 3 + 2] = gray;
    }
  }
  return { width, height, colorType, channels, rgb };
}

function normalizeRoi(roi, width, height) {
  if (roi === undefined || roi === null) return { x: 0, y: 0, width, height };
  if (typeof roi !== 'object' || Array.isArray(roi)) {
    throw pngError('ROI must be an object with x, y, width and height.', 'invalid_roi');
  }
  const { x, y, width: widthValue, height: heightValue } = roi;
  for (const [name, value] of [
    ['x', x], ['y', y], ['width', widthValue], ['height', heightValue],
  ]) {
    if (!Number.isInteger(value) || value < 0) {
      throw pngError(`ROI ${name} must be a non-negative integer.`, 'invalid_roi');
    }
  }
  if (widthValue === 0 || heightValue === 0) {
    throw pngError('ROI width and height must be positive.', 'invalid_roi');
  }
  if (x + widthValue > width || y + heightValue > height) {
    throw pngError('ROI exceeds image dimensions.', 'roi_out_of_bounds');
  }
  return { x, y, width: widthValue, height: heightValue };
}

function lumaStats(image, region) {
  const samples = new Float64Array(region.width * region.height);
  let total = 0, maximum = 0, index = 0;
  for (let y = 0; y < region.height; y++) {
    for (let x = 0; x < region.width; x++) {
      const offset = ((region.y + y) * image.width + (region.x + x)) * 3;
      const luma = 0.2126 * image.rgb[offset] +
        0.7152 * image.rgb[offset + 1] +
        0.0722 * image.rgb[offset + 2];
      samples[index++] = luma;
      total += luma;
      if (luma > maximum) maximum = luma;
    }
  }
  const sorted = samples.sort();
  const p95Index = Math.min(
    sorted.length - 1,
    Math.max(0, Math.ceil(0.95 * sorted.length) - 1),
  );
  return {
    meanLuma: total / samples.length,
    p95Luma: sorted[p95Index],
    maxLuma: maximum,
  };
}

export async function pixelDiff({ baselinePath, candidatePath, roi }) {
  async function readPng(path) {
    if ((await stat(path)).size > MAX_PNG_BYTES) throw pngError('PNG exceeds file size limit.');
    return decodePng(await readFile(path));
  }
  const baseline = await readPng(baselinePath);
  const candidate = await readPng(candidatePath);
  if (baseline.width !== candidate.width || baseline.height !== candidate.height) {
    throw pngError(
      `Image size mismatch: ${baseline.width}x${baseline.height} vs ` +
      `${candidate.width}x${candidate.height}.`,
      'size_mismatch',
    );
  }
  const region = normalizeRoi(roi, baseline.width, baseline.height);
  let totalPixels = 0, changedPixelCount = 0, maxAbsDiff = 0, sumAbsDiff = 0;
  for (let y = 0; y < region.height; y++) {
    for (let x = 0; x < region.width; x++) {
      const offset = ((region.y + y) * baseline.width + (region.x + x)) * 3;
      let changed = false;
      for (let channel = 0; channel < 3; channel++) {
        const diff = Math.abs(
          baseline.rgb[offset + channel] - candidate.rgb[offset + channel],
        );
        if (diff > 0) changed = true;
        if (diff > maxAbsDiff) maxAbsDiff = diff;
        sumAbsDiff += diff;
      }
      totalPixels++;
      if (changed) changedPixelCount++;
    }
  }
  const baselineLuma = lumaStats(baseline, region);
  const candidateLuma = lumaStats(candidate, region);
  return {
    width: baseline.width,
    height: baseline.height,
    roi: region,
    totalPixels,
    changedPixelCount,
    maxAbsDiff,
    meanAbsDiff: sumAbsDiff / (totalPixels * 3),
    baselineMeanLuma: baselineLuma.meanLuma,
    candidateMeanLuma: candidateLuma.meanLuma,
    baselineP95Luma: baselineLuma.p95Luma,
    candidateP95Luma: candidateLuma.p95Luma,
    baselineMaxLuma: baselineLuma.maxLuma,
    candidateMaxLuma: candidateLuma.maxLuma,
  };
}
