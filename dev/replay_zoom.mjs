// Simulate the controller on the same camera path with measured video dimensions.
// The analysis stream and video share the field of view. Zoom samples in the log
// are sparse, so this cannot measure the performance of the next device capture.
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
const source = readFileSync(new URL('../entry/src/main/ets/camera/Zoom.ets', import.meta.url), 'utf8');
const { SubjectZoom, framingScale } = await import('data:text/javascript,' + encodeURIComponent(stripTypeScriptTypes(source)));
const read = name => readFileSync(new URL('verify/' + name, import.meta.url), 'utf8').trim().split(/\r?\n/);
const csv = name => read(name).filter(x => x && !x.startsWith('#')).map(row => row.split(',').map(Number));
const median = a => {
  a.sort((x,y)=>x-y);
  return (a[Math.floor(a.length/2)]+a[Math.floor((a.length-1)/2)])/2;
};
function zoomCurve(log, clip) {
  const lines = read(log);
  const last = lines.findIndex(s => s.includes(clip + '.mp4'));
  const start = lines.slice(0,last).findLastIndex(s => s.includes('start ms='));
  if(start < 0) throw Error('missing start: '+clip);
  const time = s => Date.parse('2026-' + s.slice(0, 5) + 'T' + s.slice(6, 18) + 'Z')/1000;
  const points = lines.slice(start,last).filter(s=>s.includes(' zoom=')).map(s => [
    time(s)-time(lines[start]), Number(s.match(/ zoom=([\d.]+)/)[1])]);
  return t => {
    const j=points.findIndex(p => p[0]>=t);
    if (j<0) return points.at(-1)[1];
    if (!j) return points[0][1];
    const [a,x]=points[j-1], [b,y]=points[j];
    return x + (y-x)*(t-a)/(b-a);
  };
}
const clips = [
  ['orig','Dolly_1797843392187','m2-auto.log',6],
  ['cap','Dolly_1797844738866','m2-round2.log',7.5]
];

function evaluate([key,clip,log,near]) {
  const pixels = csv(clip+'-compare.csv');
  const patch = csv(key+'-test.csv');
  const old = zoomCurve(log,clip);
  if (pixels.length!==patch.length) throw Error('lost '+key);
  const refs = [3,4].map(k=>median(pixels.slice(0,30).map(p=>p[k])));

  function simulate(priority, delay, offset) {
    const controller = new SubjectZoom();
    let z = old(0);
    const queue = Array(delay).fill(z);
    const values = pixels.map(([t,,,w,h],i)=>{
      const actual = queue.shift();
      const factor = priority === '原片' ? 1 : actual/old(t+offset);
      const [,,s,fit,pw,ph] = patch[i];
      const estimate = framingScale(s*factor,pw,ph,priority);
      z = controller.step(z,estimate,fit,1000/30,1,2.5);
      queue.push(z);
      const width = w*factor/refs[0], height = h*factor/refs[1];
      return [width,height,Math.sqrt(width*height),z];
    });
    return [0,1,2].flatMap(k=>{
      const a = values.map(p=>(p[k]-1)*100);
      return [Math.min(...a),Math.max(...a),a[Math.round(near*30)]];
    });
  }
  console.log(clip,'width, height, geometric mean (%). Each group shows min, max, near.');
  for(const priority of ['原片','均衡','宽度优先','高度优先']){
    const runs = [2,3,4,5].flatMap(d=>[-.1,0,.1].map(o=>simulate(priority,d,o)));
    const nominal = simulate(priority,4,0);
    const ranges = nominal.map((v,i)=>i%3===2 ? v :
      (i%3===1 ? Math.max : Math.min)(...runs.map(a=>a[i])));
    console.log(priority,ranges.map(x=>x.toFixed(2)).join(' '));
  }
}

if (process.argv.includes('--feedback')) {
  // For a frame-by-frame camera simulation feed the tracker new pixels after
  // applying each delayed command. Use the same ArkTS controller as the app.
  const {createInterface} = await import('node:readline');
  const controller = new SubjectZoom();
  let z, old, queue, priority, high;
  for await (const line of createInterface({input:process.stdin})) {
    const msg = JSON.parse(line);
    if (msg.start) {
      old = zoomCurve(msg.log,msg.clip);
      priority = msg.priority;
      controller.reset();
      high = msg.high ?? 2.5;
      z = msg.initial ?? old(0);
      queue = Array(msg.delay).fill(z);
    } else {
      const [,,s,fit,w,h] = msg.patch;
      z = controller.step(z,framingScale(s,w,h,priority),fit,1000/30,1,high);
      queue.push(z);
    }
    const applied = queue.shift();
    console.log(JSON.stringify([applied/old(msg.time),applied]));
  }
} else {
  clips.forEach(evaluate);
}
