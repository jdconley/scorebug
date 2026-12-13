import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import type { ScorebugOverlay, TeamScene } from '@scorebug/protocol';
import { CameraSource } from '../src/media/camera-source.js';
import { Compositor } from '../src/media/compositor.js';
import { deadTimeBackground } from '../src/media/dead-time.js';
import { buildEncoderArgs, Encoder } from '../src/media/encoder.js';
import type { OverlayLayer } from '../src/media/overlay-layer.js';
import { planFrame } from '../src/media/scene.js';
import { fakeSpawn, stuckWritable } from './fake-ffmpeg.js';
import { ffmpeg, makeClip, probe, realtimeSpawn, waitFor } from './media-clip.js';

const size = { width: 64, height: 36, fps: 30 };
const frameBytes = 64 * 36 * 1.5;
const grey = Buffer.alloc(frameBytes, 128);
const silence = Buffer.alloc(6400);

describe('buildEncoderArgs', () => {
  it('encodes raw frames and PCM to H.264 and AAC in FLV', () => {
    const args = buildEncoderArgs({
      publishUrl: 'rtmps://live.example/live/key',
      width: 1920,
      height: 1080,
      fps: 30,
      bitrateKbps: 6000,
    });
    const joined = args.join(' ');
    // Raw inputs are not analyzed: FFmpeg must not wait for seconds of sound before starting.
    expect(joined).toContain(
      '-probesize 32 -analyzeduration 0 -f rawvideo -pix_fmt yuv420p -s 1920x1080 -r 30 -i pipe:0',
    );
    expect(joined).toContain('-probesize 32 -analyzeduration 0 -f s16le -ar 48000 -ac 2 -i pipe:3');
    expect(joined).toContain(
      '-c:v libx264 -preset veryfast -tune zerolatency -b:v 6000k -maxrate 6000k -bufsize 12000k -g 60 -pix_fmt yuv420p',
    );
    expect(joined).toContain(
      '-colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv',
    );
    expect(joined).toContain('-c:a aac -b:a 128k -ar 44100');
    expect(joined).toContain('-progress pipe:1');
    expect(args.slice(-3)).toEqual(['-f', 'flv', 'rtmps://live.example/live/key']);
  });
});

describe('Encoder with a fake FFmpeg', () => {
  let time = 0;
  const now = () => time;
  let encoder: Encoder | undefined;

  beforeAll(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'] });
  });
  afterAll(() => {
    vi.useRealTimers();
  });
  afterEach(async () => {
    const stopping = encoder?.stop();
    await vi.runAllTimersAsync();
    await stopping;
    encoder = undefined;
    time = 0;
  });

  const create = (spawn: ReturnType<typeof fakeSpawn>['spawn']) =>
    new Encoder({ publishUrl: 'rtmps://view', size, bitrateKbps: 300, spawn, now });

  it('counts frames from progress and goes live', async () => {
    const { spawn, children } = fakeSpawn({ fd3: 'write' });
    encoder = create(spawn);
    encoder.start();
    expect(encoder.state).toBe('starting');
    expect(encoder.pid).toBe(children[0]!.pid);
    children[0]!.stdout.write('frame=12\nfps=30\nprogress=continue\nframe=4');
    await new Promise((resolve) => setImmediate(resolve));
    expect(encoder.frames).toBe(12);
    expect(encoder.state).toBe('live');
  });

  it('drops frames once a second of them is queued', () => {
    const { spawn, children } = fakeSpawn({ stdin: stuckWritable, fd3: 'write' });
    encoder = create(spawn);
    encoder.start();
    for (let index = 0; index < 40; index++) encoder.write(grey, silence);
    expect(children[0]!.stdin.writableLength).toBe(30 * frameBytes);
    expect(encoder.dropped).toBe(10);
  });

  it('restarts 2 s after an exit, adding to the frame count', async () => {
    const { spawn, children } = fakeSpawn({ fd3: 'write' });
    encoder = create(spawn);
    encoder.start();
    children[0]!.stdout.write('frame=30\nprogress=continue\n');
    await new Promise((resolve) => setImmediate(resolve));
    children[0]!.exit(1);
    await new Promise((resolve) => setImmediate(resolve));
    expect(encoder.state).toBe('retrying');
    encoder.write(grey, silence); // dropped while there is no encoder
    vi.advanceTimersByTime(1999);
    expect(children).toHaveLength(1);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(2);
    expect(encoder.state).toBe('starting');
    children[1]!.stdout.write('frame=5\nprogress=continue\n');
    await new Promise((resolve) => setImmediate(resolve));
    expect(encoder.frames).toBe(35);
  });

  it('warns about an unexpected exit but not about one after stop', async () => {
    const { spawn, children } = fakeSpawn({ fd3: 'write' });
    const warnings: string[] = [];
    const log = {
      debug: () => undefined,
      info: () => undefined,
      warn: (message: string) => warnings.push(message),
      error: () => undefined,
    };
    encoder = new Encoder({ publishUrl: 'rtmps://view', size, bitrateKbps: 300, spawn, now, log });
    encoder.start();
    children[0]!.exit(1);
    await new Promise((resolve) => setImmediate(resolve));
    expect(warnings).toEqual(['encoder_exited']);
    vi.advanceTimersByTime(2000);
    const stopping = encoder.stop();
    await vi.runAllTimersAsync();
    await stopping;
    expect(children[1]!.signals).toEqual(['SIGTERM']);
    expect(warnings).toEqual(['encoder_exited']);
  });

  it('kills and restarts an encoder that makes no progress for 15 s', async () => {
    const { spawn, children } = fakeSpawn({ fd3: 'write' });
    encoder = create(spawn);
    encoder.start();
    time = 14_000;
    vi.advanceTimersByTime(14_000);
    expect(children[0]!.signals).toEqual([]);
    time = 15_500;
    vi.advanceTimersByTime(1500);
    expect(children[0]!.signals).toEqual(['SIGTERM']);
    await new Promise((resolve) => process.nextTick(resolve));
    expect(encoder.state).toBe('retrying');
    vi.advanceTimersByTime(2000);
    expect(children).toHaveLength(2);
  });
});

describe('Encoder with FFmpeg', () => {
  let directory: string;
  const stops: (() => Promise<void> | void)[] = [];

  beforeAll(async () => {
    directory = await mkdtemp(join(tmpdir(), 'scorebug-encoder-'));
  });
  afterEach(async () => {
    for (const stop of stops.splice(0).reverse()) await stop();
  });
  afterAll(async () => {
    await rm(directory, { recursive: true, force: true });
  });

  it('encodes written frames to H.264 and AAC', { timeout: 15_000 }, async () => {
    const publishUrl = join(directory, 'encoded.flv');
    const encoder = new Encoder({ publishUrl, size, bitrateKbps: 200, ffmpegPath: ffmpeg });
    stops.push(() => encoder.stop());
    encoder.start();
    for (let index = 0; index < 30; index++) encoder.write(grey, silence);
    await encoder.stop();
    const { streams } = await probe(publishUrl);
    expect(streams.map((stream) => stream.codec_name)).toEqual(['h264', 'aac']);
    expect(streams[0]).toMatchObject({ width: 64, height: 36 });
  });

  it('goes live on less than a second of input', { timeout: 15_000 }, async () => {
    const publishUrl = join(directory, 'prompt.flv');
    const encoder = new Encoder({ publishUrl, size, bitrateKbps: 200, ffmpegPath: ffmpeg });
    stops.push(() => encoder.stop());
    encoder.start();
    // 20 frames (0.67 s), paced: FFmpeg must encode them without waiting for more sound.
    for (let index = 0; index < 20; index++) {
      encoder.write(grey, Buffer.alloc(6400));
      await new Promise((resolve) => setTimeout(resolve, 33));
    }
    await waitFor(() => encoder.frames > 0, 3000);
    expect(encoder.state).toBe('live');
    expect(encoder.dropped).toBe(0);
  });

  // Review focus 1: the camera drops and returns mid-match; the output never restarts.
  it('camera loss keeps the encoder running', { timeout: 30_000 }, async () => {
    const clip = await makeClip(directory, 3);
    const publishUrl = join(directory, 'camera-loss.flv');
    const overlay: ScorebugOverlay = {
      style: 'bar',
      label: null,
      bestOf: 3,
      teams: {
        home: { name: 'Eagles', shortName: 'EAG', color: '#1D4ED8' },
        away: { name: 'Hawks', shortName: 'HWK', color: '#FACC15' },
      },
      score: { home: 1, away: 2, set: 1, homeSets: 0, awaySets: 0 },
      completedSets: [],
      serving: null,
    };
    const scene: TeamScene = { kind: 'match', revision: 1, overlay };
    const empty = new Uint8Array(0);
    const layer: OverlayLayer = {
      bounds: null,
      y: empty,
      u: empty,
      v: empty,
      alpha: empty,
      chromaAlpha: empty,
    };
    const camera = new CameraSource({
      url: () => clip,
      size,
      ffmpegPath: ffmpeg,
      spawn: realtimeSpawn,
    });
    const encoder = new Encoder({ publishUrl, size, bitrateKbps: 200, ffmpegPath: ffmpeg });
    const backgrounds: string[] = [];
    const dead = deadTimeBackground(size);
    let hadSound = false;
    let sawFreeze = false;
    let recovered = false;
    let cutaways = 0;
    const compositor = new Compositor({
      size,
      fps: 30,
      camera,
      encoder: {
        write(frame, audio) {
          if (!audio.equals(silence)) {
            hadSound = true;
            if (sawFreeze) recovered = true;
          } else if (hadSound && camera.playoutStats.repeated > 0) {
            sawFreeze = true;
          }
          encoder.write(frame, audio);
        },
      },
      background: (context, frame) => {
        if (hadSound) cutaways++;
        dead(context, frame);
      },
      plan: () => {
        const plan = planFrame(scene, camera.connected);
        if (backgrounds.at(-1) !== plan.background) backgrounds.push(plan.background);
        return plan;
      },
      layer: () => layer,
    });
    stops.push(
      () => camera.stop(),
      () => encoder.stop(),
      () => compositor.stop(),
    );
    camera.start();
    encoder.start();
    const pid = encoder.pid;
    expect(pid).toBeTypeOf('number');
    await waitFor(() => camera.connected, 5000);
    compositor.start();
    const pids = new Set<number | undefined>();
    await waitFor(() => {
      pids.add(encoder.pid);
      return backgrounds.length >= 3 && recovered;
    }, 15_000);
    compositor.stop();
    expect([...pids]).toEqual([pid]);
    // The clip ended (camera lost), and the decoder came back with it again.
    expect(cutaways).toBe(0);
    expect(backgrounds.slice(0, 3)).toEqual(['camera', 'dead', 'camera']);
    expect(encoder.frames).toBeGreaterThanOrEqual(100);
    expect(compositor.written).toBeGreaterThanOrEqual(134);
    await encoder.stop();
    const { streams, format } = await probe(publishUrl);
    expect(streams.map((stream) => stream.codec_name)).toEqual(['h264', 'aac']);
    expect(Number(format.duration)).toBeGreaterThanOrEqual(4);
  });
});
