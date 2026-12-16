import { join } from 'node:path';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { visual } from './audit.mjs';
import { decodePng } from './checks.mjs';
import { rawPng } from './fixtures.mjs';
import { save } from './evidence.mjs';

// Retain full-frame failures. A region breakdown may explain motion but cannot suppress a hit.
export async function difference(left,right,out,count=()=>{}) {
  mkdirSync(out);
  const report=await visual(left,right,count);
  for(const [index,row] of report.items.entries()) {
    if(row.code) continue;
    const a=decodePng(readFileSync(join(left,row.name)));
    const b=decodePng(readFileSync(join(right,row.name)));
    const {width,height}=a;
    const raw=Buffer.alloc((width*3+1)*height);
    const parts={top:0,center:0,bottom:0};
    for(let y=0;y<height;y++) for(let x=0;x<width;x++) {
      const i=(y*width+x)*3;
      if(a.rgb[i]===b.rgb[i] && a.rgb[i+1]===b.rgb[i+1] && a.rgb[i+2]===b.rgb[i+2]) continue;
      raw[i+y+1]=255;
      parts[y<height/5?'top':y>=height*4/5?'bottom':'center']++;
    }
    row.diff='diff-'+index+'.png';
    row.regions=parts;
    writeFileSync(join(out,row.diff),rawPng(width,height,raw),{flag:'wx'});
  }
  save(join(out,'diff.json'),report);
  return report;
}
