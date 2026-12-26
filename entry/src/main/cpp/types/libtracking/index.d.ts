// Pass normalized portrait x,y on the first frame, then -1,-1.
// Returns [x, y, scale, confidence, width, height] or [] on loss.
// Both patch dimensions use the portrait preview width as their unit.
export const track: (buffer: ArrayBuffer, width: number, height: number, stride: number,
  x: number, y: number) => number[];
export const stabilize: (input: number, output: number, x: number, y: number, anchorX: number,
  anchorY: number, priority: number) => number;
