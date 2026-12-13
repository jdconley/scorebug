/**
 * Opt-in wall clock test: a real H.264/AAC live source, burst delivery, the production
 * decoder, compositor and encoder, then read frame numbers back from the saved FLV.
 * No credentials, external network or camera required.
 */
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { setTimeout as delay } from 'node:timers/promises';
import { CameraSource } from '../src/media/camera-source.js';
import { Compositor } from '../src/media/compositor.js';
import { Encoder } from '../src/media/encoder.js';
import { createLogger } from '../src/logger.js';
import { renderLayer } from '../src/team-worker.js';
import { planFrame } from '../src/media/scene.js';
import type { TeamScene } from '@scorebug/protocol';

const size = { width: 1920, height: 1080, fps: 30 };
const ffmpeg = process.env.SCOREBUG_FFMPEG_PATH ?? 'ffmpeg';
const log = createLogger('warn');
const dir = await mkdtemp(join(tmpdir(), 'scorebug-jitter-'));
const output = join(dir, 'view.flv');
const scene: TeamScene = {
  kind: 'match',
  revision: 1,
  overlay: {
    style: 'bar',
    label: null,
    bestOf: 3,
    teams: {
      home: { name: 'Home', shortName: 'HOM', color: '#1D4ED8' },
      away: { name: 'Away', shortName: 'AWY', color: '#FACC15' },
    },
    score: { home: 18, away: 15, set: 3, homeSets: 1, awaySets: 1 },
    completedSets: [],
    serving: null,
  },
};
const layer = await renderLayer(scene, size, Date.now());
// Eight black/white squares carry the low byte of the frame index through both encodes.
const marks = Array.from(
  { length: 8 },
  (_, bit) =>
    `drawbox=x=${bit * 32}:y=0:w=32:h=32:color=white:t=fill:enable='bitand(n,${1 << bit})'`,
);
const pauses = [33, 80, 180, 300, 33, 120, 400, 67, 100, 330, 600, 800, 900, 1250, 1500, 1750];
let bursts = 0;
const server = createServer((_req, res) => {
  res.writeHead(200, { 'Content-Type': 'video/x-flv' });
  const source = spawn(
    ffmpeg,
    [
      ...['-v', 'error', '-re', '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=30'],
      ...['-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=44100'],
      // One short beep per source second, aligned to frames 0, 30, 60, ...
      ...['-af', "volume='lt(mod(t,1),0.1)':eval=frame"],
      ...['-vf', ['drawbox=x=0:y=0:w=256:h=32:color=black:t=fill', ...marks].join(',')],
      ...[
        '-c:v',
        'libx264',
        '-preset',
        'ultrafast',
        '-tune',
        'zerolatency',
        '-g',
        '60',
        '-b:v',
        '6M',
      ],
      ...[
        '-c:a',
        'aac',
        '-flush_packets',
        '1',
        '-flvflags',
        'no_duration_filesize',
        '-f',
        'flv',
        'pipe:1',
      ],
    ],
    { stdio: ['ignore', 'pipe', 'inherit'] },
  );
  source.on('error', (error) => res.destroy(error));
  let timer: NodeJS.Timeout | undefined;
  const chunks: Buffer[] = [];
  source.stdout.on('data', (data: Buffer) => {
    chunks.push(data);
    if (!timer)
      timer = setTimeout(
        () => {
          res.write(Buffer.concat(chunks));
          chunks.length = 0;
          timer = undefined;
          bursts++;
        },
        pauses[bursts % pauses.length],
      );
  });
  res.on('close', () => {
    clearTimeout(timer);
    source.kill();
  });
});
await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
const address = server.address();
assert(address && typeof address === 'object');
const camera = new CameraSource({
  url: () => `http://127.0.0.1:${address.port}/camera.flv`,
  size,
  ffmpegPath: ffmpeg,
  log,
});
const encoder = new Encoder({
  publishUrl: output,
  size,
  bitrateKbps: 6000,
  ffmpegPath: ffmpeg,
  log,
});
let latestRepeats = 0,
  lastDecoded = 0;
const compositor = new Compositor({
  size,
  fps: size.fps,
  camera,
  encoder,
  layer: () => layer,
  background: (_, out) => out.fill(16),
  plan: () => {
    // Simultaneously measure how often a latest-only consumer would reread a picture.
    if (camera.frames && camera.frames === lastDecoded) latestRepeats++;
    lastDecoded = camera.frames;
    return planFrame(scene, camera.connected);
  },
  log,
});
try {
  try {
    camera.start();
    encoder.start();
    compositor.start();
    await delay(66_000);
  } finally {
    compositor.stop();
    server.close();
    server.closeAllConnections();
    await Promise.all([camera.stop(), encoder.stop()]);
  }
  const { stdout } = await promisify(execFile)(
    ffmpeg,
    [
      ...['-v', 'error', '-xerror', '-i', output, '-map', '0:v'],
      ...['-vf', 'crop=256:32:0:0,scale=8:1:flags=area,format=gray'],
      ...['-fps_mode', 'passthrough', '-f', 'rawvideo', '-'],
    ],
    { encoding: 'buffer' },
  );
  const ids: number[] = [];
  for (let at = 0; at < stdout.length; at += 8) {
    let id = 0;
    for (let bit = 0; bit < 8; bit++) if (stdout[at + bit]! > 128) id |= 1 << bit;
    ids.push(id);
  }
  const first = ids.findIndex((id) => id !== 0);
  assert(first >= 0, 'no pictures');
  const frames = ids.slice(first);
  const jumps = frames.filter((id, i) => i && id !== ((frames[i - 1]! + 1) & 255));
  // Check the actual encoded sound, allowing for AAC priming and frame rounding.
  const { stdout: pcm } = await promisify(execFile)(
    ffmpeg,
    [
      ...['-v', 'error', '-xerror', '-i', output, '-map', '0:a'],
      ...['-ac', '1', '-ar', '16000', '-f', 's16le', '-'],
    ],
    { encoding: 'buffer', maxBuffer: 4 << 20 },
  );
  const firstPicture = (first - ids[first]!) / size.fps;
  const offsets: number[] = [];
  let lastBeep = -1;
  for (let at = 0; at < pcm.length; at += 2) {
    const time = at / (2 * 16000);
    if (time - lastBeep < 0.5 || Math.abs(pcm.readInt16LE(at)) < 800) continue;
    lastBeep = time;
    const sourceTime = time - firstPicture;
    if (sourceTime >= 0.5) offsets.push(Math.round(1000 * (sourceTime - Math.round(sourceTime))));
  }
  const maxSkewMs = Math.max(...offsets.map(Math.abs));
  console.log({
    bursts,
    beeps: offsets.length,
    maxSkewMs,
    latestRepeats,
    verifiedFrames: frames.length,
    discontinuities: jumps.length,
    playout: camera.playoutStats,
    encoderDrops: encoder.dropped,
    compositorSkips: compositor.skipped,
  });
  assert(bursts >= 7 * pauses.length && latestRepeats > 200 && frames.length > 750);
  assert.equal(encoder.dropped + compositor.skipped, 0);
  assert.equal(camera.playoutStats.audioShort, 0);
  assert.equal(camera.playoutStats.repeated + camera.playoutStats.skipped, 0);
  assert(offsets.length >= 25 && maxSkewMs < 80);
  assert.equal(jumps.length, 0);
} finally {
  await rm(dir, { recursive: true, force: true });
}
