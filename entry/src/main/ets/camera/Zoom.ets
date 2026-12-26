export type Mode = '跟踪' | '后退' | '推进' | '手动';
export type SizePriority = '宽度优先' | '均衡' | '高度优先';
export const LEAD_MS = 1500;
export const MOVE_MS = 8000;
export const END_MS = LEAD_MS + MOVE_MS + 500;

// Keep a take inside one optical range. A 2x digital crop can be listed as
// a zoom point even though it has no corresponding physical lens.
export function mainLimit(max: number, tele: number): number {
  const guard = tele > 1 ? tele - 0.1 : 2.5;
  return Math.min(max, 3.25, Math.max(1, guard));
}

export function trackingStart(low: number, high: number, requested: number): number {
  return Math.min(high, Math.max(low, requested));
}

// Relative change in subject distance at constant image size, rounded down.
export function travelHint(low: number, high: number, zoom: number): string {
  const start = trackingStart(low, high, zoom);
  const forward = Math.floor(100 * (1 - low / start) + 1e-6);
  const back = Math.floor(100 * (high / start - 1) + 1e-6);
  if (forward === 0) {
    return '已在广角端 · 约可后退 ' + back + '%';
  }
  if (back === 0) {
    return '已在长焦端 · 约可推进 ' + forward + '%';
  }
  return '约可推进 ' + forward + '% · 后退 ' + back + '%';
}

// 匀速移动时，保持主体大小所需的倍率与距离成正比。头尾各留半秒渐变速度。
export function dollyZoom(mode: Mode, low: number, high: number, elapsed: number): number {
  const t = Math.min(MOVE_MS, Math.max(0, elapsed - LEAD_MS));
  const remaining = MOVE_MS - t;
  const ramp = 500;
  let distance = t - ramp / 2;
  if (t < ramp) {
    distance = t * t / (2 * ramp);
  } else if (remaining < ramp) {
    distance = MOVE_MS - ramp - remaining * remaining / (2 * ramp);
  }
  const progress = distance / (MOVE_MS - ramp);
  return low + (high - low) * (mode === '推进' ? 1 - progress : progress);
}

// 合并滑块高频事件，按实际间隔低通滤波并限制每步的变化。
export function smoothZoom(current: number, target: number, dt: number): number {
  const diff = target - current;
  if (Math.abs(diff) < 0.001) {
    return target;
  }
  const step = Math.min(0.03, dt * 0.00085, current * Math.min(.022, dt * .00058));
  return current + Math.max(-step, Math.min(step, diff * (1 - Math.exp(-dt / 85))));
}

// The reference patch starts square. Bias its geometric mean toward the
// selected dimension (90:10 in log space). Cap the bias at about 6% so a
// foreshortened edge cannot dominate the whole image.
export function framingScale(scale: number, width: number, height: number, priority: SizePriority): number {
  if (priority === '均衡' || !(width > 0 && height > 0)) {
    return scale;
  }
  const bias = (priority === '宽度优先' ? 0.4 : -0.4) * Math.log(width / height);
  return scale * Math.exp(Math.max(-0.06, Math.min(0.06, bias)));
}

// scale is measured on the already zoomed preview, relative to the selected
// frame. Use the change in filtered error to ease off as the delayed camera
// catches up. Keep no accumulated error at either hardware limit.
export class SubjectZoom {
  private error: number = 0;
  private stable: number = 0;

  reset(): void {
    this.error = 0;
    this.stable = 0;
  }

  step(current: number, scale: number, confidence: number, dt: number, low: number, high: number): number {
    if (!(scale > 0 && Number.isFinite(scale) && confidence >= 0.80) || dt > 150) {
      this.reset();
      return current;
    }
    const ms = Math.min(50, Math.max(0, dt));
    const change = (1 - Math.exp(-ms / 40)) * (Math.log(scale) - this.error);
    this.error += change;
    this.stable++;
    if (this.stable < 3 || Math.abs(this.error) <= 0.0055) {
      return current;
    }
    const desired = current * Math.exp(-this.error * ms * 0.0053 - 0.38 * change);
    const limit = Math.min(0.025, ms * 0.00065, current * Math.min(.022, ms * .00055));
    const next = current + Math.min(limit, Math.max(-limit, desired - current));
    return Math.max(low, Math.min(high, next));
  }
}
