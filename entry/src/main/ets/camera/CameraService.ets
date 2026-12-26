import { camera } from '@kit.CameraKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { VideoRecorder, WIDTH, HEIGHT, FPS } from './VideoRecorder';
import { AnalysisStream } from './AnalysisStream';
import { mainLimit } from './Zoom';

function isHD(profile: camera.Profile): boolean {
  return profile.format === camera.CameraFormat.CAMERA_FORMAT_YUV_420_SP &&
    profile.size.width === WIDTH && profile.size.height === HEIGHT;
}

// 一次取景到停录共用一个已提交的会话，避免录制中重新配置预览。
export class CameraService {
  private input?: camera.CameraInput;
  private preview?: camera.PreviewOutput;
  private output?: camera.VideoOutput;
  private session?: camera.VideoSession;
  private recorder = new VideoRecorder();
  analysis = new AnalysisStream();
  private streaming = false;
  private running = false;
  private fault = false;
  minZoom = 1;
  maxZoom = 2.5;
  wideMin = 1;

  async init(context: common.UIAbilityContext, surface: string, onFault: (code: number) => void): Promise<void> {
    const fail = (code: number): void => {
      if (!this.fault) {
        this.fault = true;
        console.error('[Dolly] stream error ' + code);
        onFault(code);
      }
    };
    const manager = camera.getCameraManager(context);
    const device = manager.getSupportedCameras().find(d => d.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK);
    if (!device) {
      throw new Error('未找到后置摄像头');
    }
    const mode = camera.SceneMode.NORMAL_VIDEO;
    const caps = manager.getSupportedOutputCapability(device, mode);
    const preview = caps.previewProfiles.find(isHD);
    const profiles = caps.videoProfiles.filter(p => isHD(p) && p.frameRateRange.min <= FPS && p.frameRateRange.max >= FPS);
    const video = profiles.find(p => p.frameRateRange.min === FPS && p.frameRateRange.max === FPS) ?? profiles[0];
    if (!preview || !video) {
      throw new Error('后置摄像头不支持 1080p / 30 fps');
    }
    const encoderSurface = await this.recorder.prepare(context.filesDir, fail);
    this.input = manager.createCameraInput(device);
    await this.input.open();
    this.preview = manager.createPreviewOutput(preview, surface);
    this.output = manager.createVideoOutput(video, encoderSurface);
    const analysis = await this.analysis.open(manager, caps.previewProfiles);
    this.output.on('error', (e: BusinessError) => fail(e.code));
    this.preview.on('error', (e: BusinessError) => fail(e.code));
    const session = manager.createSession(mode) as camera.VideoSession;
    this.session = session;
    session.on('error', (e: BusinessError) => fail(e.code));
    session.beginConfig();
    session.addInput(this.input);
    session.addOutput(this.preview);
    session.addOutput(this.output);
    if (analysis && session.canAddOutput(analysis)) {
      session.addOutput(analysis);
    } else {
      console.warn('[Tracking] analysis not supported');
    }
    await session.commitConfig();
    const range = session.getZoomRatioRange();
    this.minZoom = Math.max(1, range[0]);
    this.wideMin = range[0] > 0 ? range[0] : 1;
    let tele = 0;
    try {
      const lenses = device.lensEquivalentFocalLength ?? [];
      const points = session.getZoomPointInfos();
      for (const p of points) {
        if (p.zoomRatio > 1 && lenses.includes(p.equivalentFocalLength) &&
          (tele === 0 || p.zoomRatio < tele)) {
          tele = p.zoomRatio;
        }
      }
      console.info('[Dolly] zoom points=' + JSON.stringify(points) + ' lenses=' + JSON.stringify(lenses));
    } catch (_) {
      // Zoom point metadata is unavailable on older Camera Kit versions.
      console.info('[Dolly] no lens boundaries, using conservative zoom limits');
    }
    this.maxZoom = mainLimit(range[1], tele);
    console.info('[Dolly] hardware zoom=' + JSON.stringify(range) + ' tele=' + tele);
    if (this.maxZoom <= this.minZoom) {
      throw new Error('设备可用变焦范围不足');
    }
    this.autoFocus();
    await session.start();
    this.running = true;
    try {
      if (this.output.getSupportedFrameRates().some(r => r.min <= FPS && r.max >= FPS)) {
        this.output.setFrameRate(FPS, FPS);
      }
    } catch (e) {
      console.warn('[Dolly] using default fps ' + JSON.stringify(e));
    }
    console.info(`[Dolly] preview ready fps=${JSON.stringify(video.frameRateRange)} zoom=${this.minZoom}-${this.maxZoom}`);
  }

  async start(): Promise<void> {
    if (!this.output || this.fault) {
      throw new Error('相机未就绪');
    }
    const rotation = this.output.getVideoRotation(0);
    await this.output.start();
    this.streaming = true;
    await this.recorder.start(rotation);
    console.info('[Dolly] recording rotation=' + rotation);
  }

  async stop(): Promise<string> {
    await this.stopStream();
    const path = await this.recorder.finish();
    return path;
  }

  private async stopStream(): Promise<void> {
    if (this.streaming && this.output) {
      this.streaming = false;
      await this.output.stop().catch((e: BusinessError) => console.warn('[Dolly] output stop ' + e.code));
    }
  }

  async release(): Promise<void> {
    this.fault = true;
    await this.stopStream();
    if (this.session) {
      if (this.running) {
        await this.session.stop().catch(() => {});
      }
      await this.session.release().catch(() => {});
      this.session = undefined;
    }
    await this.output?.release().catch(() => {});
    await this.analysis.release();
    await this.preview?.release().catch(() => {});
    await this.input?.close().catch(() => {});
    await this.recorder.release();
  }

  zoom(target: number): void {
    this.session?.setZoomRatio(Math.min(this.maxZoom, Math.max(this.wideMin, target)));
  }

  getZoom(): number {
    return this.session?.getZoomRatio() ?? this.minZoom;
  }

  autoFocus(): void {
    try {
      const mode = camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO;
      if (this.session?.isFocusModeSupported(mode)) {
        this.session.setFocusMode(mode);
      } else {
        this.focusAt(0.5, 0.5);
      }
    } catch (e) {
      console.warn('[Dolly] continuous AF ' + JSON.stringify(e));
    }
  }

  // 竖屏 9:16 完整显示后置相机 16:9 的取景范围。
  focusAt(x: number, y: number): boolean {
    if (!this.session) {
      return false;
    }
    try {
      this.session.setFocusMode(camera.FocusMode.FOCUS_MODE_AUTO);
      this.session.setFocusPoint({ x: y, y: 1 - x });
      console.info('[Dolly] focus ' + JSON.stringify(this.session.getFocusPoint()));
      return true;
    } catch (e) {
      console.warn('[Dolly] focus ' + JSON.stringify(e));
      this.autoFocusAfterFailure();
      return false;
    }
  }

  private autoFocusAfterFailure(): void {
    try {
      this.session?.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO);
    } catch (e) {
      console.warn('[Dolly] AF unavailable');
    }
  }

  setExposureLocked(lock: boolean): boolean {
    if (!this.session) {
      return false;
    }
    const modes: camera.ExposureMode[] = lock ? [camera.ExposureMode.EXPOSURE_MODE_LOCKED] :
      [camera.ExposureMode.EXPOSURE_MODE_CONTINUOUS_AUTO, camera.ExposureMode.EXPOSURE_MODE_AUTO];
    for (const mode of modes) {
      try {
        if (this.session.isExposureModeSupported(mode)) {
          this.session.setExposureMode(mode);
          return this.session.getExposureMode() === mode;
        }
      } catch (e) {
        console.warn('[Dolly] AE ' + JSON.stringify(e));
      }
    }
    return false;
  }
}
