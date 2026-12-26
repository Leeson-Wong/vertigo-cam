import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { systemDateTime } from '@kit.BasicServicesKit';
import { CameraService } from '../camera/CameraService';
import { track } from 'libtracking.so';
import { exportClip } from '../camera/VideoRecorder';
import { stabilizeClip, stablePath } from '../camera/Stabilize';
import { dollyZoom, smoothZoom, framingScale, trackingStart, travelHint, Mode, SizePriority, LEAD_MS, MOVE_MS, END_MS, SubjectZoom } from '../camera/Zoom';

type Phase = 'PERM' | 'OPENING' | 'READY' | 'STARTING' | 'RECORDING' | 'SAVING' | 'PROCESSING' | 'REVIEW' | 'ERROR';

function now(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.ACTIVE);
}

@Entry
@Component
struct Index {
  @State phase: Phase = 'PERM';
  @State notice: string = '';
  @State mode: Mode = '跟踪';
  @State trackState: string = '';
  @State centerX: number = 0;
  @State centerY: number = 0;
  @State boxWidth: number = 0;
  @State boxHeight: number = 0;
  @State subjectScale: number = 1;
  @State sizePriority: SizePriority = '宽度优先';
  @State anchorX: number = 0;
  @State anchorY: number = 0;
  @State autoZoom: boolean = true;
  private control = new SubjectZoom();
  private lastFrame: number = 0;
  @State low: number = 1;
  @State high: number = 2.5;
  @State wideAvailable: boolean = false;
  @State settling: boolean = false;
  private settleUntil: number = 0;
  private selectedStart: number = 2.2;
  @State ratio: number = 1;
  @State target: number = 1;
  @State elapsed: number = 0;
  @State locked: boolean = false;
  @State focusX: number = -1;
  @State focusY: number = -1;
  @State clips: string[] = [];
  @State selected: number = 0;
  @State hasStable: boolean = false;
  @State showStable: boolean = false;
  @State canRender: boolean = false;
  private recordingMark: number[] = [];
  @State exporting: boolean = false;
  @State exported: boolean = false;
  @State viewWidth: number = 0;
  @State viewHeight: number = 0;
  private controller = new XComponentController();
  private service?: CameraService;
  private surface: string = '';
  private visible = true;
  private pending: Promise<void> = Promise.resolve();
  private startTime: number = 0;
  private tickId: number = -1;
  private focusId: number = -1;
  private lastTick: number = 0;
  private lastRead: number = 0;
  private command: number = 1;
  private failed: boolean = false;

  private contextOfPage(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  aboutToAppear(): void {
    this.permissions();
  }

  private async permissions(): Promise<void> {
    this.notice = '';
    const context = this.contextOfPage();
    try {
      const names = await fs.listFile(context.filesDir);
      this.clips = names.filter(n => /^Dolly_[0-9]+\.mp4$/.test(n)).sort().reverse()
        .map(n => context.filesDir + '/' + n);
      const result = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(context,
        ['ohos.permission.CAMERA', 'ohos.permission.MICROPHONE']);
      if (result.authResults.length !== 2 || !result.authResults.every(v => v === 0)) {
        this.notice = '请允许使用相机和麦克风';
        return;
      }
      this.phase = 'OPENING';
    } catch (e) {
      console.error('[Dolly] permissions ' + JSON.stringify(e));
      this.notice = '请在设置中允许相机和麦克风';
    }
  }

  onPageShow(): void {
    this.visible = true;
    this.openCamera();
  }

  onPageHide(): void {
    this.hide();
  }

  aboutToDisappear(): void {
    this.hide();
  }

  private hide(): void {
    this.visible = false;
    this.stopTicks();
    this.endFocus();
    this.enqueue(async () => {
      if (this.phase === 'RECORDING') {
        await this.finish();
      } else if (this.service) {
        await this.closeCamera();
        this.phase = 'OPENING';
      }
    });
  }

  // 串行处理生命周期和录制切换，避免快速连点或切后台时重复开关相机。
  private enqueue(action: () => Promise<void>): void {
    this.pending = this.pending.then(action).catch(async (e: Error) => {
      console.error(`[Dolly] ${this.phase}: ${e.message} ${JSON.stringify(e)}`);
      this.notice = this.phase === 'SAVING' ? '未能确认成片，请重新拍摄' : '相机不可用，请重试';
      this.phase = 'ERROR';
      await this.closeCamera();
    });
  }

  private openCamera(): void {
    this.enqueue(async () => {
      if (!this.visible || !this.surface || this.service || this.phase !== 'OPENING') {
        return;
      }
      this.notice = '';
      this.failed = false;
      this.locked = false;
      this.elapsed = 0;
      const service = new CameraService();
      this.service = service;
      await service.init(this.contextOfPage(), this.surface, (code: number) => {
        if (this.service === service) {
          this.fault(code);
        }
      });
      this.wideAvailable = service.wideMin <= 0.8;
      this.setRange(this.mode === '跟踪' && this.selectedStart < 1);
      this.command = this.startRatio();
      this.target = this.command;
      service.zoom(this.command);
      this.ratio = service.getZoom();
      this.settleUntil = now() + (this.command < 1 ? 650 : 250);
      this.settling = true;
      this.phase = 'READY';
      this.startTicks();
    });
  }

  private async closeCamera(): Promise<void> {
    this.clearTarget();
    this.stopTicks();
    this.endFocus();
    const service = this.service;
    this.service = undefined;
    await service?.release();
  }

  private fault(code: number): void {
    if (this.failed) {
      return;
    }
    this.failed = true;
    this.stopTicks();
    this.enqueue(async () => {
      if (!this.service) {
        return;
      }
      if (this.phase === 'RECORDING') {
        await this.finish();
      } else {
        await this.closeCamera();
        this.phase = 'ERROR';
        this.notice = '相机输出中断 (' + code + ')，请重试';
      }
    });
  }

  private changeMode(mode: Mode): void {
    if (this.phase !== 'READY' || this.settling || mode === this.mode) {
      return;
    }
    // Keep the same reference when adjusting framing manually and resuming compensation.
    if (!this.preset() && (mode === '手动' || mode === '跟踪') && this.boxWidth > 0) {
      this.control.reset();
      this.mode = mode;
      this.target = this.command;
      return;
    }
    this.clearTarget();
    this.mode = mode;
    if (mode !== '手动') {
      this.setRange(mode === '跟踪' && this.selectedStart < 1);
    }
    this.target = mode === '手动' ? this.command : this.startRatio();
    if (this.command < this.low || this.command > this.high ||
      (mode === '跟踪' && Math.abs(this.command - this.target) > 0.01)) {
      this.applyStart(this.target);
    }
  }

  private setRange(wide: boolean): void {
    if (!this.service) {
      return;
    }
    const ultra = wide && this.wideAvailable;
    this.low = ultra ? this.service.wideMin : this.service.minZoom;
    this.high = ultra ? 0.94 : this.service.maxZoom;
  }

  // A change of physical lens must finish before selecting a patch or recording.
  private applyStart(value: number): void {
    if (!this.service) {
      return;
    }
    try {
      const cross = (this.command < 1) !== (value < 1);
      this.service.zoom(value);
      this.target = value;
      this.command = value;
      this.settleUntil = now() + (cross ? 650 : 250);
      this.settling = true;
    } catch (_) {
      this.fault(-1);
    }
  }

  private chooseStart(value: number): void {
    if (this.phase !== 'READY' || this.boxWidth > 0 || this.settling) {
      return;
    }
    this.clearTarget();
    this.selectedStart = value;
    this.setRange(value < 1);
    this.applyStart(this.startRatio());
  }

  private startRatio(): number {
    if (this.mode === '跟踪') {
      return trackingStart(this.low, this.high, this.selectedStart);
    }
    return this.mode === '推进' ? Math.min(2 * this.low, this.high) : this.low;
  }

  private preset(): boolean {
    return this.mode === '推进' || this.mode === '后退';
  }

  private startTicks(): void {
    this.stopTicks();
    this.lastTick = now();
    this.tickId = setInterval(() => this.tick(), 33);
  }

  private stopTicks(): void {
    clearInterval(this.tickId);
    this.tickId = -1;
  }

  private tick(): void {
    if (!this.service || (this.phase !== 'READY' && this.phase !== 'RECORDING')) {
      return;
    }
    const time = now();
    const dt = time - this.lastTick;
    this.lastTick = time;
    if (this.service.analysis.onFrame && time - this.lastFrame > 500) {
      this.clearTarget('画面中断，点按重选');
    }
    const recording = this.phase === 'RECORDING';
    const elapsed = recording ? time - this.startTime : 0;
    if (recording && elapsed - this.elapsed >= 95) {
      this.elapsed = elapsed;
    }
    let next = smoothZoom(this.command, this.target, dt);
    if (recording && this.preset()) {
      if (elapsed >= END_MS) {
        this.stop();
        return;
      }
      next = dollyZoom(this.mode, this.low, Math.min(2 * this.low, this.high), elapsed);
    }
    try {
      if (next !== this.command) {
        this.service.zoom(next);
        this.command = next;
      }
      // setZoomRatio 后设备要到后续帧才回报实际倍率，静止后也要补读。
      if (time - this.lastRead >= 95 && Math.abs(this.ratio - this.command) > 0.0001) {
        this.ratio = this.service.getZoom();
        this.lastRead = time;
      }
      if (this.settling && time >= this.settleUntil) {
        this.settling = false;
      }
    } catch (e) {
      console.error('[Dolly] zoom failed ' + JSON.stringify(e));
      this.fault(-1);
    }
  }

  private record(): void {
    if (this.phase !== 'READY' || !this.service || this.settling) {
      return;
    }
    const service = this.service;
    this.phase = 'STARTING';
    this.enqueue(async () => {
      if (!this.visible || this.service !== service) {
        return;
      }
      const t = now();
      if (this.preset()) {
        service.zoom(this.target);
        this.command = this.target;
        this.ratio = service.getZoom();
      }
      if (!this.locked) {
        this.locked = service.setExposureLocked(true);
      }
      await service.start();
      this.startTime = now();
      this.recordingMark = [];
      if (this.mode === '跟踪' && this.low >= 1 && this.autoZoom && this.trackState === '已锁定') {
        const priority = this.sizePriority === '宽度优先' ? 1 : this.sizePriority === '高度优先' ? -1 : 0;
        this.recordingMark = [this.centerX, this.centerY, this.anchorX, this.anchorY, priority];
      }
      this.phase = 'RECORDING';
      console.info('[Dolly] start ms=' + (this.startTime - t) + ' mode=' + this.mode);
    });
  }

  private stop(): void {
    if (this.phase === 'RECORDING') {
      this.phase = 'SAVING';
      this.stopTicks();
      this.enqueue(async () => this.finish());
    }
  }

  private async finish(): Promise<void> {
    if (!this.service) {
      return;
    }
    this.phase = 'SAVING';
    const t = now();
    const path = await this.service.stop();
    console.info('[Dolly] stop ms=' + (now() - t) + ' expected=' + (t - this.startTime));
    const mark = this.recordingMark;
    this.recordingMark = [];
    await this.closeCamera();
    this.clips = [path, ...this.clips];
    if (mark.length && !this.failed) {
      await this.processTake(0, mark);
      return;
    }
    this.review(0);
    if (this.failed) {
      this.notice = '录制中断，请检查片段是否完整';
    }
  }

  private async processTake(index: number, mark: number[]): Promise<void> {
    this.surface = '';
    this.phase = 'PROCESSING';
    try {
      await stabilizeClip(this.clips[index], mark);
      this.review(index);
    } catch (e) {
      console.error('[Dolly] stabilization failed ' + (e as Error).message + ' ' + JSON.stringify(e));
      this.review(index);
      this.notice = '稳像未完成，已保留原片';
    }
  }

  private playbackPath(): string {
    const path = this.clips[this.selected];
    return this.showStable ? stablePath(path) : path;
  }

  private review(index: number): void {
    this.selected = index;
    this.hasStable = fs.accessSync(stablePath(this.clips[index]));
    this.showStable = this.hasStable;
    this.canRender = !this.hasStable && fs.accessSync(this.clips[index] + '.mark');
    this.notice = '';
    this.exported = false;
    this.phase = 'REVIEW';
    this.surface = '';
    if (this.service) {
      this.enqueue(async () => this.closeCamera());
    }
  }

  private async saveToGallery(): Promise<void> {
    if (this.exporting || this.exported) {
      return;
    }
    this.exporting = true;
    try {
      this.exported = await exportClip(this.contextOfPage(), this.playbackPath());
      this.notice = this.exported ? '已导出到图库 · 相册 → DollyZoom' : '未导出，原片仍在应用内';
    } catch (e) {
      console.error('[Dolly] export ' + JSON.stringify(e));
      this.notice = '未完成导出，原片仍在应用内';
    } finally {
      this.exporting = false;
    }
  }

  onBackPress(): boolean {
    if (this.phase === 'REVIEW') {
      if (!this.exporting) {
        this.phase = 'OPENING';
      }
      return true;
    }
    if (this.phase === 'RECORDING') {
      this.stop();
      return true;
    }
    return this.phase === 'SAVING' || this.phase === 'STARTING' || this.phase === 'PROCESSING';
  }

  private endFocus(): void {
    clearTimeout(this.focusId);
    this.focusX = -1;
  }

  private clearTarget(message: string = ''): void {
    if (this.phase === 'RECORDING') {
      this.recordingMark = [];
    }
    this.control.reset();
    if (this.service) {
      this.service.analysis.onFrame = undefined;
    }
    this.trackState = message;
    this.boxWidth = 0;
    this.boxHeight = 0;
    this.subjectScale = 1;
  }

  private selectTarget(x: number, y: number): void {
    if (!this.service?.analysis.ready) {
      this.clearTarget('分析画面未就绪，请稍后重试');
      return;
    }
    this.clearTarget('正在定位');
    this.anchorX = x;
    this.anchorY = y;
    if (this.mode === '跟踪') {
      this.target = this.command;
    }
    this.lastFrame = now();
    let frames = 0;
    let cost = 0;
    const since = now();
    this.service.analysis.onFrame = (data: ArrayBuffer, width: number, height: number, stride: number) => {
      const t = now();
      const dt = t - this.lastFrame;
      this.lastFrame = t;
      const result = track(data, width, height, stride, frames === 0 ? x : -1, frames === 0 ? y : -1);
      if (!result.length) {
        console.info('[Tracking] lost after ' + frames);
        this.clearTarget(frames === 0 ? '纹理太少，试试点图案或边角' : '已跟丢，点按重选');
        return;
      }
      const confidence = result[3];
      if (confidence >= 0.80) {
        this.centerX = result[0];
        this.centerY = result[1];
        this.subjectScale = result[2];
        this.boxWidth = result[4];
        this.boxHeight = result[5];
        this.trackState = '已锁定';
      } else {
        this.trackState = '匹配不稳';
      }
      if (this.mode === '跟踪' && this.autoZoom && this.service &&
        (this.phase === 'READY' || this.phase === 'RECORDING')) {
        const scale = framingScale(this.subjectScale, this.boxWidth, this.boxHeight, this.sizePriority);
        const next = this.control.step(this.command, scale, confidence, dt, this.low, this.high);
        if (next !== this.command) {
          try {
            this.service.zoom(next);
            this.command = next;
            this.target = next;
          } catch (e) {
            console.error('[Tracking] zoom rejected ' + JSON.stringify(e));
            this.clearTarget('变焦失败，点按重选');
            return;
          }
        }
      }
      cost += now() - t;
      frames++;
      if (frames === 1 || frames % 15 === 0) {
        console.info(`[Tracking] n=${frames} x=${result[0].toFixed(3)} y=${result[1].toFixed(3)}` +
          ` scale=${result[2].toFixed(3)} fit=${confidence.toFixed(3)} zoom=${this.ratio.toFixed(3)}` +
          ` cmd=${this.command.toFixed(4)} w=${result[4].toFixed(4)} h=${result[5].toFixed(4)}` +
          ` priority=${this.sizePriority} auto=${this.autoZoom}` +
          ` ms=${(cost/frames).toFixed(2)} fps=${((frames-1)*1000/Math.max(1,t-since)).toFixed(1)}`);
      }
    };
  }

  private tap(event: ClickEvent): void {
    if (this.settling || (this.phase !== 'READY' && this.phase !== 'RECORDING') || !this.viewWidth || !this.viewHeight) {
      return;
    }
    if (!this.preset()) {
      this.selectTarget(event.x / this.viewWidth, event.y / this.viewHeight);
    }
    if (this.service?.focusAt(event.x / this.viewWidth, event.y / this.viewHeight)) {
      this.endFocus();
      this.focusX = this.preset() ? event.x : -1;
      this.focusY = event.y;
      this.focusId = setTimeout(() => {
        this.focusX = -1;
        this.service?.autoFocus();
      }, 1600);
    }
  }

  private hint(): string {
    if (this.settling) {
      return '正在调整取景';
    }
    if (this.phase === 'OPENING') {
      return '正在打开相机';
    }
    if (this.phase === 'STARTING') {
      return '准备录制';
    }
    if (this.phase === 'SAVING') {
      return '正在保存到应用';
    }
    if (this.trackState) {
      if (this.mode === '跟踪' && this.autoZoom && this.trackState === '已锁定') {
        const scale = framingScale(this.subjectScale, this.boxWidth, this.boxHeight, this.sizePriority);
        if (this.ratio <= this.low + 0.015 && scale > 1.015) {
          return '已到广角端，请稍后退';
        }
        if (this.ratio >= this.high - 0.01 && scale < 0.97) {
          return '已到最大倍率，请稍靠近';
        }
        if (this.ratio <= this.low * 1.08) {
          return '接近广角端，放慢推进';
        }
        if (this.ratio >= this.high * 0.94) {
          return '接近长焦端，放慢后退';
        }
        const width = this.subjectScale * Math.sqrt(this.boxWidth / this.boxHeight);
        const height = this.subjectScale * Math.sqrt(this.boxHeight / this.boxWidth);
        return '宽 ' + Math.round(width * 100) + '%  ·  高 ' + Math.round(height * 100) + '%';
      }
      return this.trackState === '已锁定' ? '跟踪中 · 大小 ' + Math.round(this.subjectScale * 100) + '%' : this.trackState;
    }
    if (this.mode === '跟踪') {
      return this.autoZoom ? '点按主体  ·  ' + travelHint(this.low, this.high, this.target) :
        '点按主体，跟踪位置和大小';
    }
    if (this.mode === '手动') {
      return '拖动滑块平滑变焦';
    }
    if (this.phase !== 'RECORDING') {
      const max = Math.min(this.low * 2, this.high);
      if (this.low !== 1 || max !== 2) {
        const from = this.mode === '后退' ? this.low : max;
        const to = this.mode === '后退' ? max : this.low;
        return from.toFixed(1) + '× → ' + to.toFixed(1) + '×   ·   8 秒匀速' + this.mode;
      }
      return this.mode === '后退' ? '1× → 2×   ·   8 秒后退到两倍距离' : '2× → 1×   ·   8 秒靠近到一半距离';
    }
    if (this.elapsed < LEAD_MS) {
      return '保持不动，准备' + this.mode;
    }
    if (this.elapsed >= LEAD_MS + MOVE_MS) {
      return '停稳';
    }
    return '匀速' + this.mode + '   ·   还剩 ' + Math.ceil((LEAD_MS + MOVE_MS - this.elapsed) / 1000) + ' 秒';
  }

  @Builder
  startButton(value: number, label: string) {
    Button(label).fontSize(13).height(32)
      .fontColor(Math.abs(this.target - value) < 0.015 ? '#121515' : '#FFFFFF')
      .backgroundColor(Math.abs(this.target - value) < 0.015 ? '#F4D779' : '#B3141818')
      .enabled(!this.settling)
      .onClick(() => this.chooseStart(value))
  }

  @Builder
  modeButton(label: Mode) {
    Button(label).fontSize(15).fontWeight(FontWeight.Medium)
      .fontColor(this.mode === label ? '#121515' : '#EEEEEE')
      .backgroundColor(this.mode === label ? '#F4D779' : '#242628')
      .height(36).layoutWeight(1)
      .enabled(this.phase === 'READY')
      .onClick(() => this.changeMode(label))
  }

  @Builder
  preview() {
    Stack() {
      XComponent({ type: XComponentType.SURFACE, controller: this.controller })
        .id('previewSurface').width('100%').height('100%')
        .onLoad(() => {
          this.surface = this.controller.getXComponentSurfaceId();
          this.openCamera();
        })
        .onAreaChange((_old, area) => {
          this.viewWidth = Number(area.width);
          this.viewHeight = Number(area.height);
        })
      Column().width('100%').height('100%').onClick((e: ClickEvent) => this.tap(e))
      if (this.preset()) {
        Rect({ width: '36%', height: '30%', radius: 12 }).fillOpacity(0)
          .stroke('#99FFFFFF').strokeWidth(1).strokeDashArray([8, 6])
          .hitTestBehavior(HitTestMode.None)
      }
      if (this.boxWidth > 0) {
        if (this.mode === '跟踪') {
          Row().width(18).height(18).borderRadius(9).border({ width: 1.5, color: '#F4D779' })
            .position({ x: this.anchorX * this.viewWidth - 9, y: this.anchorY * this.viewHeight - 9 })
            .hitTestBehavior(HitTestMode.None)
          Row().width(6).height(6).borderRadius(3)
            .backgroundColor(this.trackState === '已锁定' ? '#6EFFBC' : '#F4D779')
            .position({ x: this.centerX * this.viewWidth - 3, y: this.centerY * this.viewHeight - 3 })
            .hitTestBehavior(HitTestMode.None)
        }
        Row().id('subjectBox')
          .width(this.boxWidth * this.viewWidth).height(this.boxHeight * this.viewWidth)
          .position({ x: (this.centerX - this.boxWidth / 2) * this.viewWidth,
            y: this.centerY * this.viewHeight - this.boxHeight * this.viewWidth / 2 })
          .border({ color: this.trackState === '已锁定' ? '#6EFFBC' : '#F4D779', width: 2, radius: 9 })
          .hitTestBehavior(HitTestMode.None)
      }
      if (this.focusX >= 0) {
        Row().width(54).height(54).border({ width: 2, color: '#F4D779', radius: 27 })
          .position({ x: this.focusX - 27, y: this.focusY - 27 }).hitTestBehavior(HitTestMode.None)
      }
      Column() {
        Row({ space: 8 }) {
          Text(this.ratio.toFixed(2) + '×').fontColor(Color.White).fontSize(16).fontWeight(FontWeight.Bold)
          Blank()
          if (this.phase === 'RECORDING') {
            Row().width(9).height(9).borderRadius(5).backgroundColor('#FF4747')
            Text((this.elapsed / 1000).toFixed(1) + ' s').fontColor(Color.White).fontSize(16)
          }
          Blank()
          Text(this.locked ? '曝光锁定' : '自动曝光').fontSize(13)
            .fontColor(this.locked ? '#F4D779' : Color.White).padding(10)
            .onClick(() => {
              if ((this.phase === 'READY' || this.phase === 'RECORDING') &&
                this.service?.setExposureLocked(!this.locked)) {
                this.locked = !this.locked;
              }
            })
        }.width('100%').padding({ left: 15, right: 5 }).backgroundColor('#55000000')
        Blank().hitTestBehavior(HitTestMode.None)
        if (this.mode === '手动') {
          Row() {
            Text(this.low.toFixed(2) + '×').fontColor(Color.White).padding({ right: 8 })
              .onClick(() => this.target = this.low)
            Slider({ min: this.low, max: this.high, value: this.target, step: 0.01 })
              .layoutWeight(1).selectedColor('#F4D779').blockColor(Color.White)
              .onChange((value: number) => this.target = value)
            Text(this.high.toFixed(2) + '×').fontColor(Color.White).padding({ left: 8 })
              .onClick(() => this.target = this.high)
          }.width('100%').padding(12).backgroundColor('#77000000')
        }
        if (this.mode === '跟踪' && this.phase === 'READY' && !this.trackState) {
          Row({ space: 6 }) {
            if (this.low < 1) {
              this.startButton(2.2, '主摄')
              if (this.low < 0.7) {
                this.startButton(this.low, this.low.toFixed(2) + '×')
              }
              if (this.low <= 0.7) {
                this.startButton(0.7, '0.7×')
              }
              this.startButton(0.8, '0.8×')
            } else {
              if (this.wideAvailable) {
                this.startButton(0.8, '超广角')
              }
              if (this.low <= 1.2 && this.high > 1.2) {
                this.startButton(1.2, '1.2×')
              }
              if (this.high > 1.6) {
                this.startButton(1.6, '1.6×')
              }
              this.startButton(Math.min(2.2, this.high), this.high >= 2.2 ? '2.2×' : this.high.toFixed(2) + '×')
            }
          }.margin({ bottom: 6 })
        }
        Row({ space: 8 }) {
          if (this.mode === '跟踪') {
            Button(this.autoZoom ? '自动变焦 · 开' : '自动变焦 · 关')
              .fontColor(this.autoZoom ? '#6EFFBC' : Color.White).fontSize(13)
              .backgroundColor('#B3141818').height(34)
              .onClick(() => {
                this.control.reset();
                if (this.phase === 'RECORDING') {
                  this.recordingMark = [];
                }
                this.autoZoom = !this.autoZoom;
              })
            if (this.autoZoom) {
              Button(this.sizePriority).fontColor('#F4D779').fontSize(13)
                .backgroundColor('#B3141818').height(34)
                .enabled(this.phase === 'READY')
                .onClick(() => {
                  this.control.reset();
                  this.sizePriority = this.sizePriority === '宽度优先' ? '均衡' :
                    this.sizePriority === '均衡' ? '高度优先' : '宽度优先';
                })
            }
          }
          if (this.trackState) {
            Button('取消跟踪').fontSize(13).backgroundColor('#AA141818').height(34)
              .onClick(() => this.clearTarget())
          }
        }.margin({ bottom: 6 })
        Text(this.hint()).fontSize(15).fontColor(Color.White).padding(10)
          .backgroundColor('#99000000').borderRadius(16).margin({ bottom: 10 })
        if (this.phase === 'RECORDING' && this.preset()) {
          Progress({ value: Math.max(0, this.elapsed - LEAD_MS), total: MOVE_MS })
            .color('#F4D779').width('100%')
        }
      }.width('100%').height('100%').hitTestBehavior(HitTestMode.Transparent)
    }.width('100%').aspectRatio(9 / 16).constraintSize({ maxHeight: '100%' }).clip(true)
  }

  @Builder
  player() {
    Column({ space: 12 }) {
      Row() {
        Button('上一段').enabled(this.selected + 1 < this.clips.length && !this.exporting)
          .onClick(() => this.review(this.selected + 1)).backgroundColor('#242628')
        Blank()
        Text('应用内 · ' + (this.clips.length - this.selected) + ' / ' + this.clips.length)
          .fontColor(Color.White)
        Blank()
        Button('下一段').enabled(this.selected > 0 && !this.exporting)
          .onClick(() => this.review(this.selected - 1)).backgroundColor('#242628')
      }.width('100%').padding({ left: 12, right: 12 })
      Video({ src: fileUri.getUriFromPath(this.playbackPath()) })
        .objectFit(ImageFit.Contain).autoPlay(true).controls(true)
        .width('100%').layoutWeight(1)
        .onPrepared(e => console.info('[Dolly] playback seconds=' + e.duration))
        .onError(() => this.notice = '播放失败，请重新选择片段')
      if (this.hasStable) {
        Row({ space: 14 }) {
          Text(this.showStable ? '稳像版 · 画面略有裁切' : '原片 · 完整取景')
            .fontSize(14).fontColor('#F4D779')
          Button(this.showStable ? '查看原片' : '查看稳像版').fontSize(14).height(32)
            .backgroundColor('#292B2E').enabled(!this.exporting)
            .onClick(() => {
              this.showStable = !this.showStable;
              this.notice = '';
              this.exported = false;
            })
        }
      } else if (this.canRender) {
        Button('生成稳像版').fontSize(14).height(34).backgroundColor('#292B2E')
          .enabled(!this.exporting).onClick(() => this.processTake(this.selected, []))
      }
      Text(this.notice || (this.hasStable ? '保存到图库将导出当前版本' : '已存到应用内，卸载前请导出原片'))
        .fontSize(14).fontColor('#DADADA')
      Row({ space: 12 }) {
        Button('继续拍摄').layoutWeight(1).backgroundColor('#292B2E').enabled(!this.exporting)
          .onClick(() => this.phase = 'OPENING')
        Button(this.exported ? '已导出' : this.exporting ? '导出中' : '保存到图库')
          .layoutWeight(1).fontColor(Color.Black).backgroundColor('#F4D779')
          .enabled(!this.exporting && !this.exported)
          .onClick(() => this.saveToGallery())
      }.padding({ left: 16, right: 16 }).width('100%')
    }.width('100%').height('100%').padding({ top: 10, bottom: 16 })
  }

  build() {
    Stack() {
      if (this.phase === 'PERM' || this.phase === 'ERROR') {
        Column({ space: 16 }) {
          Text(this.notice || '正在申请相机与麦克风权限').fontColor(Color.White)
          if (this.notice) {
            Button('重试').onClick(() => {
              if (this.phase === 'PERM') {
                this.permissions();
              } else {
                this.phase = 'OPENING';
              }
            })
          }
          if (this.clips.length > 0) {
            Button('查看原片').onClick(() => this.review(0))
          }
        }
      } else if (this.phase === 'PROCESSING') {
        Column({ space: 14 }) {
          LoadingProgress().width(40).height(40).color('#F4D779')
          Text('正在稳定主体').fontSize(19).fontColor(Color.White)
          Text('原片已保存，处理完成后可对比两个版本').fontSize(14).fontColor('#DADADA')
        }
      } else if (this.phase === 'REVIEW') {
        this.player()
      } else {
        Column() {
          Stack() {
            this.preview()
          }.width('100%').layoutWeight(1)
          Row({ space: 8 }) {
            this.modeButton('跟踪')
            this.modeButton('后退')
            this.modeButton('推进')
            this.modeButton('手动')
          }.width('100%').padding({ left: 20, right: 20, top: 8 })
          Row() {
            Button('原片 ' + this.clips.length).fontSize(14).backgroundColor('#242628')
              .width(84).enabled(this.clips.length > 0 && this.phase === 'READY')
              .onClick(() => this.review(0))
            Blank()
            Button(this.phase === 'RECORDING' ? '停止' : this.phase === 'READY' ? '录制' : '…')
              .width(68).height(68).borderRadius(34).fontSize(17).fontWeight(FontWeight.Bold)
              .backgroundColor(this.phase === 'RECORDING' ? '#F4D779' : '#E84140')
              .fontColor(this.phase === 'RECORDING' ? Color.Black : Color.White)
              .enabled(!this.settling && (this.phase === 'READY' || this.phase === 'RECORDING'))
              .onClick(() => {
                if (this.phase === 'RECORDING') {
                  if (now() - this.startTime > 500) {
                    this.stop();
                  }
                } else {
                  this.record();
                }
              })
            Blank()
            Text(this.preset() ? '10 秒自动停' : '手动停止').fontSize(13)
              .textAlign(TextAlign.Center).fontColor('#BBBBBB').width(84)
          }.width('100%').padding({ left: 16, right: 16, top: 10, bottom: 12 })
        }.width('100%').height('100%')
      }
    }.width('100%').height('100%').backgroundColor('#0C0D0F')
  }
}
