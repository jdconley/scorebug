import { execFile, spawn, type SpawnOptions } from 'node:child_process';
import { join } from 'node:path';
import { promisify } from 'node:util';

export const ffmpeg = process.env.SCOREBUG_FFMPEG_PATH ?? 'ffmpeg';
export const ffprobe = process.env.SCOREBUG_FFPROBE_PATH ?? 'ffprobe';
const execute = promisify(execFile);

export const run = (binary: string, args: string[]) =>
  execute(binary, args, { timeout: 15000, maxBuffer: 4 * 1024 * 1024 });

/** A phone-like FLV (H.264 + mono 44.1 kHz AAC) test pattern with a tone, `seconds` long. */
export async function makeClip(directory: string, seconds: number): Promise<string> {
  const path = join(directory, `clip-${seconds}s.flv`);
  await run(ffmpeg, [
    ...['-v', 'error', '-f', 'lavfi', '-i', `testsrc=size=160x90:rate=30:duration=${seconds}`],
    ...['-f', 'lavfi', '-i', `sine=frequency=440:sample_rate=44100:duration=${seconds}`],
    ...['-c:v', 'libx264', '-preset', 'ultrafast', '-g', '15', '-c:a', 'aac', '-f', 'flv', path],
  ]);
  return path;
}

/** Spawns FFmpeg reading its input at native rate, so a file behaves like a live camera. */
export const realtimeSpawn = (command: string, args: readonly string[], options: SpawnOptions) =>
  spawn(command, ['-re', ...args], options);

export async function probe(path: string): Promise<{
  streams: { codec_name: string; width?: number; height?: number }[];
  format: { duration: string };
}> {
  const { stdout } = await run(ffprobe, [
    ...['-v', 'error', '-show_streams', '-show_format', '-of', 'json', path],
  ]);
  return JSON.parse(stdout);
}

export async function waitFor(check: () => boolean, timeoutMs: number): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error('timed out waiting');
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}
