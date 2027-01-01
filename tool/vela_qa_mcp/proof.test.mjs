import { test } from 'node:test';
import assert from 'node:assert/strict';
import { switchProof, trace } from './trace.mjs';

test('a single healthy flag cannot prove playback',()=>{
  const t=trace([{atMs:1,state:{library:{failed:false}}}],()=>{});
  assert.equal(t.status,'REVIEW');
});

test('switch proof requires visible progress, ordered generations and matching durations',()=>{
  const frames=[];
  for(let i=0;i<10;i++) {
    for(const positionMs of [100,700]) frames.push({state:{mediaVisible:true,playback:{
      generation:i+4,status:'playing',positionMs,durationMs:30000+(i%3)*2000}}});
  }
  frames.push({state:{mediaVisible:false,playback:{generation:14,status:'idle'}}});
  assert.equal(switchProof(frames,4).status,'PASS');
  for(const change of [
    a=>a.splice(2,2),
    a=>a[8].state.playback.generation--,
    a=>a[4].state.playback.durationMs=30000,
    a=>a[19].state.playback.positionMs=120,
    a=>a.pop()
  ]){
    const bad=structuredClone(frames);
    change(bad);
    assert.equal(switchProof(bad,4).status,'FAIL');
  }
});
