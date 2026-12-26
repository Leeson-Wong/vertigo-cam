// Run with DevEco's Node 24. This loads the actual pure ArkTS functions.
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const source = readFileSync(new URL('../entry/src/main/ets/camera/Zoom.ets', import.meta.url), 'utf8');
const { dollyZoom, smoothZoom, SubjectZoom, framingScale, mainLimit, trackingStart, travelHint, LEAD_MS, MOVE_MS, END_MS } =
  await import('data:text/javascript,' + encodeURIComponent(stripTypeScriptTypes(source)));

test('optical ranges: allow a margin below tele and respect device limits', () => {
  assert.equal(mainLimit(20, 3.38), 3.25);
  assert.equal(mainLimit(20, 0), 2.5);
  assert.equal(mainLimit(20, 2), 1.9);
  assert.equal(mainLimit(1.5, 3.38), 1.5);
  assert.equal(trackingStart(1, 3.25, 2.2), 2.2);
  assert.equal(trackingStart(1, 1.9, 2.2), 1.9);
  assert.equal(trackingStart(1, 3.25, .8), 1);
  assert.equal(trackingStart(.51, .94, .8), .8);
});

test('distance guide: show the relative travel available at each start', () => {
  assert.equal(travelHint(1, 3.25, 2.2), '约可推进 54% · 后退 47%');
  assert.equal(travelHint(1, 3.25, 1.2), '约可推进 16% · 后退 170%');
  assert.equal(travelHint(.51, .94, .51), '已在广角端 · 约可后退 84%');
  assert.equal(travelHint(.51, .94, .7), '约可推进 27% · 后退 34%');
  assert.equal(travelHint(.51, .94, .8), '约可推进 36% · 后退 17%');
  assert.equal(travelHint(.51, .94, .94), '已在长焦端 · 约可推进 45%');
});

test('both lenses: cap relative steps and recover a fixed reference from either end', () => {
  for (const [low, high, ref] of [[.51, .94, .8], [1, 3.25, 2.2]]) {
    for (const end of [low, high]) {
      let z = ref;
      for (let i = 0; i < 120; ++i) {
        const next = smoothZoom(z, end, i % 7 ? 33 : 115);
        assert.ok(Math.abs(next / z - 1) <= .022001);
        z = next;
      }
      assert.equal(z, end);
      const controller = new SubjectZoom();
      const queue = Array(4).fill(z);
      for (let i = 0; i < 180; ++i) {
        const next = controller.step(z, queue.shift() / ref, .98, 33, low, high);
        assert.ok(next >= low && next <= high);
        assert.ok(Math.abs(next / z - 1) <= .022001);
        queue.push(next);
        z = next;
      }
      assert.ok(Math.abs(z / ref - 1) < .01);
    }
  }
});

test('preset: lead, midpoint, end hold and monotonic opposing directions', () => {
  assert.equal(END_MS, 10000);
  const out = t => dollyZoom('后退', 1, 2, t);
  assert.equal(out(LEAD_MS), 1);
  assert.equal(out(LEAD_MS + MOVE_MS / 2), 1.5);
  assert.equal(out(LEAD_MS + MOVE_MS), 2);
  assert.equal(out(END_MS + 200), 2);
  for (let t = 0; t <= END_MS; t += 33) {
    const step = out(t) - out(t - 33);
    assert.ok(step >= 0 && step < 0.005);
    assert.ok(Math.abs(out(t) + dollyZoom('推进', 1, 2, t) - 3) < 1e-10);
  }
});

test('manual: cap jumps even after a delayed tick, settle and reverse without overshoot', () => {
  let zoom = 1;
  for (const target of [2.5, 1.23, 2.31, 1]) {
    for (let i = 0; i < 100; i++) {
      const next = smoothZoom(zoom, target, i % 7 ? 33 : 150);
      assert.ok(Math.abs(next - zoom) <= 0.030001);
      assert.ok(next >= Math.min(target, zoom) && next <= Math.max(target, zoom));
      zoom = next;
    }
    assert.equal(zoom, target);
  }
});

test('subject: aspect changes bias zoom only as far as the limit allows', () => {
  for (const priority of ['均衡','宽度优先','高度优先']) {
    assert.equal(framingScale(1.2,.4,.4,priority),1.2);
  }
  assert.equal(framingScale(1,.2,.4,'均衡'),1);
  assert.equal(framingScale(1,.2,.4,'宽度优先'),Math.exp(-.06));
  assert.equal(framingScale(1,.2,.4,'高度优先'),Math.exp(.06));
  assert.ok(framingScale(1,.29,.3,'宽度优先') < 1);
  assert.ok(framingScale(1,.29,.3,'高度优先') > 1);
});

test('subject: approach, stop, reverse and settle with delayed camera feedback', () => {
  for (const delay of [1, 3, 5, 7]) {
    const controller = new SubjectZoom();
    const queue = Array(delay).fill(1.6);
    let z = 1.6;
    let peak = 0;
    for (let i = 0; i <= 540; i++) {
      const distance = 1 - 0.3 * Math.min(i/150, 1) + 0.6 * Math.max(0, Math.min((i-210)/240, 1));
      const scale = queue.shift() / 1.6 / distance;
      peak = Math.max(peak, Math.abs(scale - 1));
      const next = controller.step(z, scale, 1, 1000/30, 1, 2.5);
      assert.ok(Math.abs(next - z) <= .025 && next >= 1 && next <= 2.5);
      z = next;
      queue.push(z);
    }
    assert.ok(peak < .08, 'peak error ' + peak);
    assert.ok(Math.abs(z / (1.6*1.3) - 1) < .015);
  }
});

test('subject: freeze on noise, loss, delayed frame and physical limits', () => {
  const controller = new SubjectZoom();
  for (let i = 0; i < 60; ++i) {
    assert.equal(controller.step(1.6, 1 + .006 * Math.sin(i), 1, 33, 1, 2.5), 1.6);
  }
  for (const [z, scale] of [[1, 1.5], [2.5, .6]]) {
    controller.reset();
    for (let i = 0; i < 60; ++i) {
      assert.equal(controller.step(z, scale, 1, 33, 1, 2.5), z);
    }
    assert.equal(controller.step(z, 1, .55, 33, 1, 2.5), z);
    assert.equal(controller.step(z, NaN, 1, 33, 1, 2.5), z);
    assert.equal(controller.step(z, scale, 1, 220, 1, 2.5), z);
  }
});

test('subject: follow a slow push and retreat close to each optical boundary', () => {
  for (const [low, high, start, near, far] of [[1, 3.25, 2.2, 1.04, 3.24], [.51, .94, .8, .53, .92]]) {
    for (const delay of [2, 4, 6]) {
      const controller = new SubjectZoom();
      let z = start;
      const queue = Array(delay).fill(start);
      let last = start;
      for (const [to, frames] of [[near, 150], [far, 270], [start, 150]]) {
        for (let i = 1; i <= frames + 45; ++i) {
          const required = last + (to - last) * Math.min(1, i / frames);
          const scale = queue.shift() / required;
          assert.ok(Math.abs(scale - 1) < .09, 'tracking error ' + scale);
          z = controller.step(z, scale, .98, 1000/30, low, high);
          assert.ok(z >= low && z <= high);
          queue.push(z);
        }
        assert.ok(Math.abs(z / to - 1) < .01, 'settled zoom ' + z);
        last = to;
      }
    }
  }
});

test('subject: recover the same reference from both sides, despite feedback delay', () => {
  for (const delay of [2, 3, 4, 5]) {
    for (const start of [1.91, 1.35]) {
      const controller = new SubjectZoom();
      const queue = Array(delay).fill(start);
      const direction = Math.sign(start - 1.6);
      let z = start;
      for (let i = 0; i < 120; ++i) {
        const scale = queue.shift() / 1.6;
        assert.ok((scale - 1) * direction > -.01, 'overshoot ' + scale);
        if (i > 30) assert.ok(Math.abs(scale - 1) < .01);
        z = controller.step(z, scale, .98, 1000/30, 1, 2.5);
        queue.push(z);
      }
    }
  }
});
