// Estimate the unclamped zoom required along a recorded path, using the app's
// sparse tracking log. Assumes the same relative distances and subject pose.
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
const source = readFileSync(new URL('../entry/src/main/ets/camera/Zoom.ets', import.meta.url), 'utf8');
const { framingScale, mainLimit } = await import('data:text/javascript,' + encodeURIComponent(stripTypeScriptTypes(source)));
const path = process.argv[2] ?? new URL('verify/m2-round3.log', import.meta.url);
const limit = mainLimit(20, 3.38); // LAP-AL10 in NORMAL_VIDEO
let frames;
for (const line of readFileSync(path, 'utf8').split(/\r?\n/)) {
  if (line.includes('[Dolly] start ms=')) frames = [];
  if (!frames) continue;
  if (line.includes('[Tracking] n=')) {
    const f = Object.fromEntries([...line.matchAll(/(\w+)=(\S+)/g)].map(m => [m[1], m[2]]));
    if (+f.fit >= .8 && +f.scale > 0 && +f.zoom > 0) {
      const size = framingScale(+f.scale, +f.w, +f.h, f.priority);
      frames.push({ zoom: +f.zoom, size });
    }
  }
  if (line.includes('[Dolly] completed ')) {
    console.log(line.split('/').pop(), frames.length, 'reliable samples');
    for (const start of [1.6, 2.2]) {
      if (!frames.length) break;
      const ratios = frames.map(f => start * f.zoom / (f.size * frames[0].zoom));
      console.log('start', start, 'required', Math.min(...ratios).toFixed(2),
        'to', Math.max(...ratios).toFixed(2), 'outside 1–' + limit,
        ratios.filter(z => z < 1 || z > limit).length);
    }
    frames = undefined;
  }
}
