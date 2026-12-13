/**
 * Renders the dead-time screensaver for review, or measures it live:
 *
 *   pnpm --filter @scorebug/home-daemon render-screensaver [out.mp4]
 *     [--riff=bounce] [--seconds=20] [--start=0] [--seed=1] [--size=1920x1080]
 *     [--card]
 *
 * Frames go through the same yuv420p path the compositor gets.
 *
 * With --realtime it instead runs the live source (render threads, lookahead)
 * against a 30 fps clock, encodes with the hosted x264 settings to nowhere,
 * and prints the process and encoder CPU in vCPUs plus late frames.
 */
import { spawn } from 'node:child_process';
import { mkdtemp, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import type { Writable } from 'node:stream';
import { pcmFrameBytes } from '../src/media/camera-buffer.js';
import { buildEncoderArgs } from '../src/media/encoder.js';
import { RIFFS } from '../src/screensaver/riffs/index.js';
import { ScreensaverFrames } from '../src/screensaver/frames.js';
import { ScreensaverSource } from '../src/screensaver/source.js';

const args = process.argv.slice(2);
const option = (name: string) =>
  args.find((arg) => arg.startsWith(`--${name}=`))?.slice(name.length + 3);
const out = resolve(args.find((arg) => !arg.startsWith('--')) ?? 'screensaver.mp4');
const seconds = Number(option('seconds') ?? 20);
const start = Number(option('start') ?? 0);
const seed = Number(option('seed') ?? 1);
const [width, height] = (option('size') ?? '1920x1080').split('x').map(Number) as [number, number];
const fps = 30;
const bitrateKbps = Number(
  option('bitrate') ?? (height > 1080 ? 18000 : height > 720 ? 6000 : 3000),
);
const output = { width, height };
// The Next card's place at 1920x1080 (part 3), scaled to the output.
const card = args.includes('--card')
  ? { x: width / 4, y: (760 * height) / 1080, width: width / 2, height: (200 * height) / 1080 }
  : null;
const realtime = args.includes('--realtime');
const riffName = option('riff');
if (riffName && !RIFFS.some((riff) => riff.name === riffName))
  throw new Error(`unknown riff ${riffName}; have ${RIFFS.map((riff) => riff.name).join(', ')}`);
const riffs = riffName ? [riffName] : undefined;
const frames = Math.round(seconds * fps);

const writeStream = async (stream: Writable, chunk: Uint8Array) => {
  if (!stream.write(chunk)) await new Promise((done) => stream.once('drain', done));
};

if (realtime) {
  const dir = await mkdtemp(join(tmpdir(), 'scorebug-screensaver-bench-'));
  const flvOut = join(dir, 'out.flv');
  try {
    const encoderArgs = buildEncoderArgs({
      publishUrl: flvOut,
      width,
      height,
      fps,
      bitrateKbps,
    });
    // Keep production encoder settings identical; raise loglevel to capture -benchmark CPU time.
    const logAt = encoderArgs.indexOf('-loglevel');
    if (logAt !== -1) encoderArgs.splice(logAt, 2, '-loglevel', 'info', '-benchmark');
    else encoderArgs.unshift('-loglevel', 'info', '-benchmark');

    const ffmpeg = spawn('ffmpeg', encoderArgs, {
      stdio: ['pipe', 'ignore', 'pipe', 'pipe'],
    });
    const audioPipe = ffmpeg.stdio[3] as Writable;
    const silence = Buffer.alloc(pcmFrameBytes(fps));
    let log = '';
    ffmpeg.stderr.on('data', (chunk) => (log += chunk));

    const source = new ScreensaverSource({
      output,
      fps,
      ...(riffs ? { riffs } : {}),
    });
    const frame = Buffer.alloc(source.bytes);
    const pool: Buffer[] = [];
    let fillMs = 0;
    let lateAtStart = 0;
    let dropped = 0;
    const began = performance.now();
    const cpu = process.cpuUsage();
    for (let index = 0; index < frames; index++) {
      const wait = began + (index * 1000) / fps - performance.now();
      if (wait > 0) await new Promise((done) => setTimeout(done, wait));
      const at = performance.now();
      source.fill(index, card, frame, index > 0);
      fillMs = Math.max(fillMs, performance.now() - at);
      // The thread starts behind the opening fade from ink; count lateness after it.
      if (index === Math.round(fps * 0.8)) lateAtStart = source.stats.late;
      // Match Encoder.write: write both pipes asynchronously without awaiting drain on frame 0
      // (FFmpeg 7 reads multiple audio frames from pipe:3 before draining pipe:0).
      if (
        ffmpeg.stdin.writableLength >= fps * frame.length ||
        audioPipe.writableLength >= fps * silence.length
      ) {
        dropped++;
        continue;
      }
      const copy = pool.pop() ?? Buffer.allocUnsafe(frame.length);
      frame.copy(copy);
      ffmpeg.stdin.write(copy, () => {
        if (pool.length < 4) pool.push(copy);
      });
      audioPipe.write(silence);
    }
    ffmpeg.stdin.end();
    audioPipe.end();
    await new Promise((done) => ffmpeg.once('close', done));
    source.close();
    const wall = (performance.now() - began) / 1000;
    const used = process.cpuUsage(cpu);
    const bench = /utime=([\d.]+)s stime=([\d.]+)s/.exec(log);
    const node = (used.user + used.system) / 1e6 / wall;
    const encoder = bench ? (Number(bench[1]) + Number(bench[2])) / wall : NaN;
    const { size: outputBytes } = await stat(flvOut);
    const outputKbps = (outputBytes * 8) / 1000 / seconds;
    const outputMbPerMin = (outputBytes / (1024 * 1024)) * (60 / seconds);
    console.log(
      JSON.stringify({
        output: `${width}x${height}`,
        riff: riffName ?? 'all',
        seconds,
        bitrateCapKbps: bitrateKbps,
        outputKbps: +outputKbps.toFixed(1),
        outputMbPerMin: +outputMbPerMin.toFixed(2),
        nodeVcpu: +node.toFixed(2),
        encoderVcpu: +encoder.toFixed(2),
        totalVcpu: +(node + encoder).toFixed(2),
        dropped,
        ...source.stats,
        lateAfterFadeIn: source.stats.late - lateAtStart,
        slowest: +source.stats.slowest.toFixed(1),
        slowestFillMs: +fillMs.toFixed(2),
      }),
    );
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
} else {
  const ffmpeg = spawn(
    'ffmpeg',
    [
      '-hide_banner',
      '-nostats',
      '-loglevel',
      'info',
      '-f',
      'rawvideo',
      '-pix_fmt',
      'yuv420p',
      '-s',
      `${width}x${height}`,
      '-r',
      String(fps),
      '-i',
      'pipe:0',
      '-c:v',
      'libx264',
      '-preset',
      'veryfast',
      '-tune',
      'zerolatency',
      '-crf',
      '23',
      '-maxrate',
      `${bitrateKbps}k`,
      '-bufsize',
      `${2 * bitrateKbps}k`,
      '-g',
      String(fps * 2),
      '-pix_fmt',
      'yuv420p',
      '-y',
      out,
    ],
    { stdio: ['pipe', 'inherit', 'pipe'] },
  );
  const painter = new ScreensaverFrames({
    output,
    fps,
    ...(riffs ? { riffs } : {}),
  });
  const frame = new Uint8Array(painter.bytes);
  for (let index = 0; index < frames; index++) {
    painter.draw(seed, Math.round(start * fps) + index, card, frame);
    await writeStream(ffmpeg.stdin, frame);
  }
  ffmpeg.stdin.end();
  await new Promise((done) => ffmpeg.once('close', done));
  console.log(JSON.stringify({ out, render: painter.render, frames }));
}
