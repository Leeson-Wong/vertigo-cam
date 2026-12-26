import { media } from '@kit.MediaKit';
import { fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';

export const WIDTH = 1920;
export const HEIGHT = 1080;
export const FPS = 30;

export async function clipDuration(path: string): Promise<number> {
  const file = await fs.open(path, fs.OpenMode.READ_ONLY);
  try {
    const extractor = await media.createAVMetadataExtractor();
    try {
      extractor.fdSrc = { fd: file.fd };
      const meta = await extractor.fetchMetadata();
      const duration = Number(meta.duration);
      console.info(`[Dolly] MP4 ${meta.videoWidth}x${meta.videoHeight} rotation=${meta.videoOrientation} ms=${duration}`);
      if (!(duration > 0 && Number(meta.videoWidth) > 0 && Number(meta.videoHeight) > 0)) {
        throw new Error('没有有效的视频轨道');
      }
      return duration;
    } finally {
      await extractor.release();
    }
  } finally {
    await fs.close(file);
  }
}

// 仅在用户选择导出时请求单个媒体资源的写入权限。
export async function exportClip(context: common.UIAbilityContext, path: string): Promise<boolean> {
  const helper = photoAccessHelper.getPhotoAccessHelper(context);
  try {
    const config: photoAccessHelper.PhotoCreationConfig = {
      title: path.substring(path.lastIndexOf('/') + 1, path.length - 4),
      fileNameExtension: 'mp4',
      photoType: photoAccessHelper.PhotoType.VIDEO
    };
    const uris = await helper.showAssetsCreationDialog([fileUri.getUriFromPath(path)], [config]);
    if (!uris.length || !uris[0]) {
      return false;
    }
    const src = await fs.open(path, fs.OpenMode.READ_ONLY);
    try {
      const dest = await fs.open(uris[0], fs.OpenMode.WRITE_ONLY);
      try {
        await fs.copyFile(src.fd, dest.fd);
        if ((await fs.stat(src.fd)).size !== (await fs.stat(dest.fd)).size) {
          throw new Error('导出文件大小不符');
        }
      } finally {
        await fs.close(dest);
      }
    } finally {
      await fs.close(src);
    }
    console.info('[Dolly] gallery copy complete');
    return true;
  } finally {
    await helper.release();
  }
}

export class VideoRecorder {
  private recorder?: media.AVRecorder;
  private file?: fs.File;
  private draft: string = '';

  async prepare(dir: string, onFault: (code: number) => void): Promise<string> {
    this.draft = dir + '/recording.tmp';
    this.file = await fs.open(this.draft, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    const recorder = await media.createAVRecorder();
    this.recorder = recorder;
    recorder.on('error', (err: BusinessError) => {
      console.error(`[Dolly] recorder error ${err.code} ${err.message}`);
      onFault(err.code);
    });
    const config: media.AVRecorderConfig = {
      audioSourceType: media.AudioSourceType.AUDIO_SOURCE_TYPE_MIC,
      videoSourceType: media.VideoSourceType.VIDEO_SOURCE_TYPE_SURFACE_YUV,
      profile: {
        fileFormat: media.ContainerFormatType.CFT_MPEG_4,
        videoBitrate: 14000000,
        videoCodec: media.CodecMimeType.VIDEO_AVC,
        videoFrameWidth: WIDTH,
        videoFrameHeight: HEIGHT,
        videoFrameRate: FPS,
        audioBitrate: 128000,
        audioChannels: 2,
        audioCodec: media.CodecMimeType.AUDIO_AAC,
        audioSampleRate: 48000
      },
      url: 'fd://' + this.file.fd
    };
    await recorder.prepare(config);
    return recorder.getInputSurface();
  }

  async start(rotation: number): Promise<void> {
    if (!this.recorder) {
      throw new Error('录制器未就绪');
    }
    await this.recorder.updateRotation(rotation);
    await this.recorder.start();
  }

  async finish(): Promise<string> {
    if (!this.recorder) {
      throw new Error('没有录制器');
    }
    await this.recorder.stop();
    await this.release();
    await clipDuration(this.draft);
    const path = this.draft.replace('recording.tmp', 'Dolly_' + Date.now() + '.mp4');
    await fs.rename(this.draft, path);
    console.info('[Dolly] completed ' + path);
    return path;
  }

  async release(): Promise<void> {
    if (this.recorder) {
      await this.recorder.release().catch((err: BusinessError) => console.warn('[Dolly] release ' + err.code));
      this.recorder = undefined;
    }
    if (this.file) {
      const file = this.file;
      this.file = undefined;
      await fs.close(file);
    }
  }
}
