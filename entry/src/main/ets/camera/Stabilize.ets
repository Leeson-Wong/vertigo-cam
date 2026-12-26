import { fileIo as fs } from '@kit.CoreFileKit';
import { taskpool } from '@kit.ArkTS';
import { stabilize } from 'libtracking.so';
import { clipDuration } from './VideoRecorder';

export function stablePath(original: string): string {
  return original.replace('.mp4', '_stable.mp4');
}

@Concurrent
function render(input: number, output: number, mark: number[]): number {
  return stabilize(input, output, mark[0], mark[1], mark[2], mark[3], mark[4]);
}

// The sidecar allows another attempt after interruption without touching the original video.
export async function stabilizeClip(original: string, mark: number[]): Promise<void> {
  const meta = original + '.mark';
  if (mark.length === 5) {
    const file = await fs.open(meta, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      await fs.write(file.fd, JSON.stringify(mark));
    } finally {
      await fs.close(file);
    }
  } else {
    mark = JSON.parse(await fs.readText(meta)) as number[];
  }
  const target = stablePath(original);
  const temp = target + '.tmp';
  const start = Date.now();
  try {
    const input = await fs.open(original, fs.OpenMode.READ_ONLY);
    try {
      const output = await fs.open(temp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        const frames = await taskpool.execute(new taskpool.Task(render, input.fd, output.fd, mark)) as number;
        console.info('[Dolly] stabilized frames=' + frames + ' ms=' + (Date.now() - start));
      } finally {
        await fs.close(output);
      }
    } finally {
      await fs.close(input);
    }
    const duration = await clipDuration(original);
    const rendered = await clipDuration(temp);
    if (Math.abs(rendered - duration) > 100) {
      throw new Error('时长不符');
    }
    await fs.rename(temp, target);
    console.info('[Dolly] stabilized clip ' + target);
  } finally {
    if (fs.accessSync(temp)) {
      await fs.unlink(temp).catch(() => {});
    }
  }
}
