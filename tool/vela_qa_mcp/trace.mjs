import { requireThat } from './metrics.mjs';

// Positive allowlist, including values of string fields. Never output raw Bridge state.
const bool = v => typeof v === 'boolean';
const natural = v => Number.isSafeInteger(v) && v >= 0;
const oneOf = words => v => words.split(' ').includes(v);
const fields = {
  route: oneOf('startup home player'),
  mediaVisible: bool, initialized: bool, busy: bool,
  'playback.generation': natural,
  'playback.positionMs': natural,
  'playback.durationMs': natural,
  'playback.paused': bool,
  'playback.status': oneOf('uninitialized idle opening playing paused buffering completed error'),
  'playback.rate': v => Number.isFinite(v) && v > 0,
  'mpv.fps': v => Number.isFinite(v) && v >= 0,
  'mpv.frameDropCount': natural,
  'mpv.decoderFrameDropCount': natural,
  'quality.filterFailed': bool,
  'quality.busy': bool,
  'quality.slot': Number.isSafeInteger,
  'window.fullscreen': bool,
  'mpv.vo': oneOf('gpu-next gpu null auto no'),
  'workspace.activeTab': oneOf('home library sources'),
  'workspace.seriesDrawerOpen': bool,
  'danmaku.sidecarError': bool,
  'library.failed': bool,
  'workspace.scanning': bool,
  'workspace.seriesCount': natural,
  'sourcePlayback.hasActiveSession': bool,
  'sourcePlayback.protocol': oneOf('localDirectory webdav emby jellyfin'),
  'sourcePlayback.candidateCount': natural,
  'sourcePlayback.failedSourceCount': natural,
  'sourcePlayback.watchedMs': natural,
  'sourcePlayback.eligible': bool,
};

export function replay(frames, countCall) {
  requireThat(Array.isArray(frames) && frames.length > 0, 'invalid_frames');
  let last = -1;
  return frames.map(frame => {
    countCall('frame');
    requireThat(natural(frame?.atMs) && frame.atMs > last && frame.state && !frame.state.error,
      'invalid_frame');
    last = frame.atMs;
    const values = {};
    for (const [path, valid] of Object.entries(fields)) {
      const v = path.split('.').reduce((o, key) => o?.[key], frame.state);
      if (v == null) continue;
      requireThat(valid(v), 'invalid_field');
      values[path] = v;
    }
    requireThat(Object.keys(values).length > 0, 'empty_state');
    requireThat(frame.restart===undefined || bool(frame.restart),'invalid_restart');
    return { atMs: last, values, ...(frame.restart?{restart:true}:{}) };
  });
}

export function trace(frames, countCall) {
  const timeline = replay(frames, countCall);
  const anomalies = [];
  const coverage = {};
  const mark = field => { coverage[field] = (coverage[field] ?? 0) + 1; };
  let previous, lastGeneration, visibleGeneration, active=false;
  const gaps=[];
  for (const { atMs, values, restart } of timeline) {
    if(restart) {
      gaps.push({atMs,code:'declared_restart'});
      previous=lastGeneration=visibleGeneration=undefined;
    }
    const gen=values['playback.generation'];
    if(gen!==undefined) {
      if(gen<lastGeneration) anomalies.push({atMs,code:'stale_generation'});
      if(values.mediaVisible===false && gen===visibleGeneration)
        anomalies.push({atMs,code:'close_not_invalidated'});
      lastGeneration=gen;
      if(values.mediaVisible!==undefined) visibleGeneration=values.mediaVisible?gen:undefined;
    } else if(values['playback.status']!==undefined) gaps.push({atMs,code:'missing_generation'});
    if(['playing','paused','buffering'].includes(values['playback.status'])) active=true;
    if (Object.hasOwn(values, 'playback.status')) mark('playback.status');
    if (values['playback.status'] === 'error') anomalies.push({ atMs, code: 'playback_error' });
    for (const field of ['quality.filterFailed', 'danmaku.sidecarError', 'library.failed']) {
      if (Object.hasOwn(values, field)) mark(field);
      if (values[field]) anomalies.push({ atMs, code: field });
    }
    // A counter is meaningful only across adjacent samples in the same generation.
    if (values['playback.generation'] !== undefined &&
        values['playback.generation'] === previous?.['playback.generation']) {
      for (const field of ['mpv.frameDropCount', 'mpv.decoderFrameDropCount']) {
        const delta = values[field] - previous[field];
        if (Number.isFinite(delta)) mark(field);
        if(delta<0) gaps.push({atMs,code:'counter_reset',field});
        if (delta > 0) anomalies.push({ atMs, code: field, delta });
      }
    }
    previous = values;
  }
  const status = anomalies.length ? 'FAIL' : active && !gaps.length && coverage['playback.status'] >= 2 ? 'PASS' : 'REVIEW';
  return { status, timeline, anomalies, coverage, ...(gaps.length?{gaps}:{}) };
}

// Only for live.mjs's 30/32/34 s fixtures. A duration is a proxy for media identity.
export function switchProof(frames, first) {
  const seen=new Map();
  const fail=code=>({status:'FAIL',code});
  if(!Number.isInteger(first) || first<1) return fail('missing_generation');
  let last=first-1, paused=false,closed=false;
  for(const {state:s,restart} of frames) {
    if(restart) return fail('unexpected_restart');
    const p=s.playback;
    if(!Number.isInteger(p?.generation)) return fail('missing_generation');
    if(p.generation<last) return fail('stale_generation');
    if(last>=first && s.mediaVisible===false) {
      if(last!==first+(closed?10:9) || p.generation!==first+10) return fail('close_generation');
      if(p.status!=='idle' || (s.route!==undefined && s.route!=='home') ||
          (p.positionMs!==undefined && p.positionMs!==0) || (p.durationMs!==undefined && p.durationMs!==0))
        return fail('close_state');
      closed=true;
    } else if(closed || p.generation>first+9 || (p.generation>=first && s.mediaVisible!==true))
      return fail('unexpected_visibility');
    last=p.generation;
    if(last===first && p.status==='paused') paused=true;
    if(!s.mediaVisible || p.status!=='playing' || (last===first && paused)) continue;
    const i=last-first;
    if(i<0 || i>9 || !(Math.abs(p.durationMs-(30000+2000*(i%3)))<200)) return fail('unexpected_duration');
    if(!seen.has(i)) seen.set(i,[]);
    seen.get(i).push(p.positionMs);
  }
  if(seen.size!==10) return fail('missing_switch');
  const windows=[0,3,6,9].map(i=>seen.get(i).at(-1)-seen.get(i)[0]);
  if(!windows.every((ms,i)=>ms>=(i?500:300))) return fail('switch_progress');
  if(!closed || frames.at(-1).state.mediaVisible!==false) return fail('missing_close');
  return {status:'PASS',windows};
}
