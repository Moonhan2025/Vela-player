import { createReadStream } from 'node:fs';
import { open, readFile, readdir, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { createInterface } from 'node:readline';
import { join, resolve, relative } from 'node:path';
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

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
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
  let raw;
  try {
    raw = inflateSync(Buffer.concat(idat));
  } catch {
    throw pngError('Corrupt PNG compressed data.');
  }
  const channels = PNG_CHANNELS[colorType];
  const stride = width * channels;
  const expectedLength = (stride + 1) * height;
  if (raw.length < expectedLength) throw pngError('PNG pixel data is truncated.');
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
  const sorted = Array.from(samples).sort((a, b) => a - b);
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
  const [baselineBytes, candidateBytes] = await Promise.all([
    readFile(baselinePath),
    readFile(candidatePath),
  ]);
  const baseline = decodePng(baselineBytes);
  const candidate = decodePng(candidateBytes);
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
