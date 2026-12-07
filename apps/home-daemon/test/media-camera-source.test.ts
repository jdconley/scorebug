import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import { buildDecoderArgs, CameraSource } from '../src/media/camera-source.js';
import { fakeSpawn } from './fake-ffmpeg.js';
import { ffmpeg, makeClip, realtimeSpawn, waitFor } from './media-clip.js';

const size = { width: 64, height: 36, fps: 30 };
const frameBytes = 64 * 36 * 1.5;
const settle = () => new Promise((resolve) => setImmediate(resolve));

describe('buildDecoderArgs', () => {
  it('decodes the camera to the output canvas, video on stdout and sound on fd 3', () => {
    const args = buildDecoderArgs({ url: 'rtmps://example/live/key', ...size });
    const at = (flag: string, from = 0) => args.indexOf(flag, from);
    expect(args.slice(at('-rw_timeout'), at('-rw_timeout') + 2)).toEqual([
      '-rw_timeout',
      '4000000',
    ]);
    expect(args.slice(at('-probesize'), at('-probesize') + 4)).toEqual([
      '-probesize',
      '2000000',
      '-analyzeduration',
      '2500000',
    ]);
    expect(at('-rw_timeout')).toBeLessThan(at('-i'));
    expect(args[at('-i') + 1]).toBe('rtmps://example/live/key');
    expect(args[at('-vf') + 1]).toBe(
      'scale=64:36:force_original_aspect_ratio=decrease:out_color_matrix=bt709:out_range=tv,' +
        'pad=64:36:(ow-iw)/2:(oh-ih)/2,fps=30,format=yuv420p',
    );
    const video = at('-f', at('-vf'));
    expect(args.slice(video, video + 3)).toEqual(['-f', 'rawvideo', 'pipe:1']);
    const audio = at('-ac');
    expect(args.slice(audio, audio + 7)).toEqual([
      '-ac',
      '2',
      '-ar',
      '48000',
      '-f',
      's16le',
      'pipe:3',
    ]);
  });
});

describe('CameraSource with a fake decoder', () => {
  let time = 0;
  const now = () => time;
  let camera: CameraSource | undefined;

  beforeAll(() => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval'] });
  });
  afterAll(() => {
    vi.useRealTimers();
  });
  afterEach(async () => {
    const stopping = camera?.stop();
    await vi.runOnlyPendingTimersAsync();
    await stopping;
    camera = undefined;
    time = 0;
  });

  it('stays absent and spawns nothing without a url', () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => null, size, spawn, now });
    camera.start();
    vi.advanceTimersByTime(5000);
    expect(children).toHaveLength(0);
    expect(camera.connected).toBe(false);
    expect(camera.latestFrame()).toBeNull();
    expect(camera.takeAudio(6400).equals(Buffer.alloc(6400))).toBe(true);
  });

  it('assembles whole frames from split chunks', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    const [child] = children as [(typeof children)[0]];
    expect(camera.connected).toBe(false);
    const frame = Buffer.alloc(frameBytes);
    for (let at = 0; at < frameBytes; at++) frame[at] = at % 251;
    for (let at = 0; at < frameBytes; at += 1000) child.stdout.write(frame.subarray(at, at + 1000));
    child.stdout.write(Buffer.alloc(10, 1)); // the start of the next frame
    await settle();
    expect(camera.latestFrame()?.equals(frame)).toBe(true);
    expect(camera.connected).toBe(true);
    expect(camera.frames).toBe(1);
  });

  it('treats a decoder that goes quiet as disconnected after a second', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes, 9));
    await settle();
    time = 1000;
    expect(camera.connected).toBe(true);
    time = 1001;
    expect(camera.latestFrame()).toBeNull();
    expect(camera.connected).toBe(false);
  });

  it('restarts the decoder a second after it exits', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes, 9));
    await settle();
    children[0]!.exit(1);
    await settle();
    expect(camera.connected).toBe(false);
    expect(camera.latestFrame()).toBeNull();
    vi.advanceTimersByTime(999);
    expect(children).toHaveLength(1);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(2);
    expect(children[1]!.args).toContain('rtmps://camera');
  });

  it('restarts at once when the url changes', async () => {
    let url = 'rtmps://camera/one';
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => url, size, spawn, now });
    camera.start();
    url = 'rtmps://camera/two';
    vi.advanceTimersByTime(250);
    expect(children).toHaveLength(2);
    expect(children[0]!.signals).toEqual(['SIGTERM']);
    expect(children[1]!.args).toContain('rtmps://camera/two');
    // The old decoder's late output and exit are ignored.
    children[0]!.stdout.write(Buffer.alloc(frameBytes, 9));
    await settle();
    expect(camera.latestFrame()).toBeNull();
    vi.advanceTimersByTime(5000);
    expect(children).toHaveLength(2);
  });

  it('stops the decoder when the url goes away', async () => {
    let url: string | null = 'rtmps://camera';
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => url, size, spawn, now });
    camera.start();
    url = null;
    vi.advanceTimersByTime(250);
    expect(children[0]!.signals).toEqual(['SIGTERM']);
    vi.advanceTimersByTime(5000);
    expect(children).toHaveLength(1);
  });

  it('keeps at most 500 ms of sound and pads short reads with silence', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    const audio = children[0]!.stdio[3] as NodeJS.WritableStream;
    audio.write(Buffer.alloc(100_000, 1));
    audio.write(Buffer.alloc(6400, 2));
    await settle();
    const taken = camera.takeAudio(110_000);
    expect(taken.length).toBe(110_000);
    expect(taken.subarray(0, 96_000 - 6400).every((byte) => byte === 1)).toBe(true);
    expect(taken.subarray(96_000 - 6400, 96_000).every((byte) => byte === 2)).toBe(true);
    expect(taken.subarray(96_000).every((byte) => byte === 0)).toBe(true);
    // Partial samples wait for the rest of their bytes.
    audio.write(Buffer.from([1, 2, 3]));
    await settle();
    expect(camera.takeAudio(4).equals(Buffer.alloc(4))).toBe(true);
    audio.write(Buffer.from([4, 5, 6, 7, 8]));
    await settle();
    expect([...camera.takeAudio(8)]).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);
  });

  it('drops sound that keeps lagging the picture down to 100 ms', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    const audio = children[0]!.stdio[3] as NodeJS.WritableStream;
    audio.write(Buffer.alloc(96_000, 1)); // a start-up burst
    await settle();
    for (let take = 0; take < 60; take++) {
      expect(camera.takeAudio(6400).every((byte) => byte === 1)).toBe(true);
      audio.write(Buffer.alloc(6400, 1));
      await settle();
    }
    // 100 ms (19200 bytes) left after the 60th take, plus the sound written since.
    const rest = camera.takeAudio(96_000);
    expect(rest.indexOf(0)).toBe(19_200 + 6400);
  });
});

describe('CameraSource with FFmpeg', () => {
  let directory: string;
  let camera: CameraSource | undefined;

  beforeAll(async () => {
    directory = await mkdtemp(join(tmpdir(), 'scorebug-camera-source-'));
  });
  afterEach(async () => {
    await camera?.stop();
    camera = undefined;
  });
  afterAll(async () => {
    await rm(directory, { recursive: true, force: true });
  });

  it('delivers whole frames and audio from a real decoder', { timeout: 15_000 }, async () => {
    const clip = await makeClip(directory, 2);
    camera = new CameraSource({
      url: () => clip,
      size,
      ffmpegPath: ffmpeg,
      spawn: realtimeSpawn,
    });
    camera.start();
    await waitFor(() => camera!.connected, 5000);
    expect(camera.latestFrame()!.length).toBe(frameBytes);
    await new Promise((resolve) => setTimeout(resolve, 300));
    const audio = camera.takeAudio(6400);
    expect(audio.length).toBe(6400);
    expect(audio.some((byte) => byte !== 0)).toBe(true);
    // The test pattern is not flat grey.
    const frame = camera.latestFrame()!;
    expect(new Set(frame.subarray(0, 64 * 36)).size).toBeGreaterThan(8);
  });

  it('reports disconnected within a second of the source ending', { timeout: 15_000 }, async () => {
    const clip = await makeClip(directory, 1);
    camera = new CameraSource({
      url: () => clip,
      size,
      ffmpegPath: ffmpeg,
      spawn: realtimeSpawn,
    });
    camera.start();
    await waitFor(() => camera!.connected, 5000);
    let frames = camera.frames;
    let lastFrameAt = Date.now();
    await waitFor(() => {
      if (camera!.frames !== frames) {
        frames = camera!.frames;
        lastFrameAt = Date.now();
      }
      return !camera!.connected;
    }, 5000);
    expect(Date.now() - lastFrameAt).toBeLessThanOrEqual(1000);
    expect(frames).toBeGreaterThanOrEqual(25);
  });
});
