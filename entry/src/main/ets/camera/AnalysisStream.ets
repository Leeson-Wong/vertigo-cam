import { image } from '@kit.ImageKit';
import { camera } from '@kit.CameraKit';

export type FrameHandler = (buffer: ArrayBuffer, width: number, height: number, stride: number) => void;

// Always drain the receiver, including while no target is selected.
export class AnalysisStream {
  private receiver?: image.ImageReceiver;
  private output?: camera.PreviewOutput;
  private pending?: Promise<void>;
  private again = false;
  private received = 0;
  private loggedError = false;
  get ready(): boolean {
    return this.received > 0;
  }
  onFrame?: FrameHandler;

  async open(manager: camera.CameraManager, profiles: camera.Profile[]): Promise<camera.PreviewOutput | undefined> {
    const available = profiles.filter(p => p.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP &&
      p.size.width * 9 === p.size.height * 16 && p.size.width >= 480 && p.size.width <= 1920);
    available.sort((a, b) => Math.abs(a.size.width - 640) - Math.abs(b.size.width - 640));
    console.info('[Tracking] 16:9 widths ' + available.map(p => p.size.width).join(','));
    if (!available.length) {
      return undefined;
    }
    const profile = available[0];
    const receiver = image.createImageReceiver(profile.size, image.ImageFormat.JPEG, 4);
    this.receiver = receiver;
    this.output = manager.createPreviewOutput(profile, await receiver.getReceivingSurfaceId());
    receiver.on('imageArrival', () => {
      if (this.pending) {
        this.again = true;
      } else if (this.receiver) {
        this.pending = this.drain(receiver);
      }
    });
    return this.output;
  }

  private async drain(receiver: image.ImageReceiver): Promise<void> {
    do {
      this.again = false;
      try {
        const frame = await receiver.readLatestImage();
        if (!frame) {
          continue;
        }
        try {
          if (this.onFrame || !this.received) {
            // Camera Kit produces NV21 here. The JPEG component exposes the full buffer.
            const plane = await frame.getComponent(image.ComponentType.JPEG);
            const w = frame.size.width;
            const h = frame.size.height;
            if (this.received === 0) {
              console.info(`[Tracking] frame ${w}x${h} stride=${plane.rowStride} bytes=${plane.byteBuffer.byteLength} format=${frame.format}`);
            }
            this.onFrame?.(plane.byteBuffer, w, h, plane.rowStride);
          }
          this.received++;
        } finally {
          await frame.release();
        }
      } catch (e) {
        if (!this.loggedError) {
          console.warn('[Tracking] read frame ' + JSON.stringify(e));
          this.loggedError = true;
        }
      }
    } while (this.receiver && this.again);
    this.pending = undefined;
  }

  async release(): Promise<void> {
    this.onFrame = undefined;
    const receiver = this.receiver;
    this.receiver = undefined;
    receiver?.off('imageArrival');
    await this.pending;
    await this.output?.release().catch(() => {});
    await receiver?.release().catch(() => {});
    console.info('[Tracking] received ' + this.received);
  }
}
