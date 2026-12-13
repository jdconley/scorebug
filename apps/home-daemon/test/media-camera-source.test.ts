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
      '8000000',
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
        'pad=64:36:(ow-iw)/2:(oh-ih)/2,fps=30:start_time=0,format=yuv420p',
    );
    const video = at('-f', at('-vf'));
    expect(args.slice(video, video + 3)).toEqual(['-f', 'rawvideo', 'pipe:1']);
    expect(args[at('-af') + 1]).toBe('aresample=48000:async=1:first_pts=0');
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
    expect(camera.takeFrame()).toBeNull();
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
    expect(camera.takeFrame()).toBeNull();
    expect(camera.connected).toBe(true);
    expect(camera.frames).toBe(1);
    child.stdout.write(Buffer.alloc(frameBytes * 60 - 10, 1));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    expect(camera.takeFrame()?.frame.equals(frame)).toBe(true);
    expect(camera.takeFrame()?.frame.every((byte) => byte === 1)).toBe(true);
  });

  it('treats a decoder that goes quiet as disconnected after the reserve and 500 ms grace', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes, 9));
    await settle();
    time = 2500;
    expect(camera.connected).toBe(true);
    time = 2501;
    expect(camera.takeFrame()).toBeNull();
    expect(camera.connected).toBe(false);
  });

  it('keeps the timeline when the next batch arrives one tick after two seconds of reserve', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    const child = children[0]!;
    child.stdout.write(Buffer.alloc(frameBytes * 61, 7));
    child.stdio[3].write(Buffer.alloc(6400 * 61, 8));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    for (let i = 0; i <= 60; i++) {
      time = (i * 1000) / 30;
      expect(camera.takeFrame()?.audio[0]).toBe(8);
    }
    time = 2033;
    child.stdout.write(Buffer.alloc(frameBytes * 61, 9));
    child.stdio[3].write(Buffer.alloc(6400 * 61, 10));
    await settle();
    const resumed = camera.takeFrame()!;
    expect(resumed.frame[0]).toBe(9);
    expect(resumed.audio[0]).toBe(10);
    expect(camera.playoutStats).toMatchObject({ repeated: 0, skipped: 0, buffered: 60 });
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
    expect(camera.takeFrame()).toBeNull();
    vi.advanceTimersByTime(999);
    expect(children).toHaveLength(1);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(2);
    expect(children[1]!.args).toContain('rtmps://camera');
  });

  it('backs off empty retries up to 4 s during dead time and wakes at once when active', async () => {
    let active = false;
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({
      url: () => 'rtmps://camera',
      active: () => active,
      size,
      spawn,
      now,
    });
    camera.start();
    expect(children).toHaveLength(1);
    // 1st empty exit -> 1 s retry
    children[0]!.exit(1);
    await settle();
    vi.advanceTimersByTime(999);
    expect(children).toHaveLength(1);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(2);
    // 2nd empty exit -> 2 s retry
    children[1]!.exit(1);
    await settle();
    vi.advanceTimersByTime(1999);
    expect(children).toHaveLength(2);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(3);
    // 3rd empty exit -> 4 s retry
    children[2]!.exit(1);
    await settle();
    vi.advanceTimersByTime(3999);
    expect(children).toHaveLength(3);
    vi.advanceTimersByTime(1);
    expect(children).toHaveLength(4);
    // 4th empty exit -> capped at 4 s, then active flips true -> wakes on next 250 ms check
    children[3]!.exit(1);
    await settle();
    active = true;
    vi.advanceTimersByTime(250);
    expect(children).toHaveLength(5);
    // While active, empty retry stays fast (1 s)
    children[4]!.exit(1);
    await settle();
    vi.advanceTimersByTime(1000);
    expect(children).toHaveLength(6);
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
    expect(camera.takeFrame()).toBeNull();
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

  it('drains primed pictures on decoder exit, then primes the next decoder from scratch', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes * 61, 7));
    children[0]!.stdio[3].write(Buffer.alloc(6400 * 61, 9));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    expect(camera.takeFrame()?.frame[0]).toBe(7);
    children[0]!.exit(1);
    await settle();
    for (let i = 0; i < 60; i++) {
      vi.advanceTimersByTime(33);
      expect(camera.takeFrame()?.audio[0]).toBe(9);
    }
    expect(children).toHaveLength(1);
    expect(camera.connected).toBe(false);
    expect(camera.holdFrame()?.[0]).toBe(7);
    expect(camera.takeFrame()).toBeNull();
    vi.advanceTimersByTime(20);
    expect(camera.holdFrame()?.[0]).toBe(7);
    children[1]!.stdout.write(Buffer.alloc(frameBytes * 60, 8));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    children[1]!.stdout.write(Buffer.alloc(frameBytes, 8));
    await settle();
    const resumed = camera.takeFrame()!;
    expect(resumed.frame[0]).toBe(8);
    expect(resumed.audio.every((b) => b === 0)).toBe(true);
  });

  it('holds through gaps modeled on all 14 December 12 replay cutaways, including refill', async () => {
    // Model a decoder stall as the old 1.5 s freshness window plus each observed
    // cutaway. The replay gives durations, not exact decoder arrival timestamps.
    const cutawaysMs = [
      1270, 2130, 1270, 1070, 1500, 1370, 2030, 700, 1530, 1200, 1000, 2000, 1170, 2070,
    ];
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    const child = children[0]!;
    const send = async (count: number, value: number) => {
      child.stdout.write(Buffer.alloc(frameBytes * count, value));
      child.stdio[3].write(Buffer.alloc(6400 * count, value));
      await settle();
    };
    await send(61, 1);
    expect(camera.takeFrame()).toBeNull();
    expect(camera.takeFrame()?.frame[0]).toBe(1);
    for (const [index, ms] of cutawaysMs.entries()) {
      const reserve = camera.playoutStats.buffered;
      const gap = Math.round(((1500 + ms) * 30) / 1000);
      for (let i = 1; i <= gap; i++) {
        time += 1000 / 30;
        const live = camera.takeFrame();
        expect((live?.frame ?? camera.holdFrame())?.[0]).toBe(index + 1);
        expect(live?.audio[0] ?? 0).toBe(i <= reserve ? index + 1 : 0);
      }
      // Deliver the delayed media in one burst. After a stale decoder, the first
      // tick waits for startup pacing before returning to the new picture and sound.
      await send(gap, index + 2);
      let resumed = camera.takeFrame();
      if (!resumed) {
        expect(camera.holdFrame()?.[0]).toBe(index + 1);
        time += 1000 / 30;
        resumed = camera.takeFrame();
      }
      expect(resumed?.frame[0]).toBe(index + 2);
      expect(resumed?.audio[0]).toBe(index + 2);
      // The 2.2 s gap stays inside the grace period and preserves all 66 arrivals.
      expect(camera.playoutStats.buffered).toBe(ms === 700 ? 65 : 60);
    }
    expect(camera.playoutStats.audioShort).toBe(0);
  });

  it('keeps a bounded freeze through a retry even as the decoder reuses the entire ring', async () => {
    const { spawn, children } = fakeSpawn();
    camera = new CameraSource({ url: () => 'rtmps://camera', size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes * 61, 7));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    for (let i = 0; i < 61; i++) expect(camera.takeFrame()?.frame[0]).toBe(7);
    children[0]!.exit(1);
    await settle();
    vi.advanceTimersByTime(1000);
    time = 9999;
    children[1]!.stdout.write(Buffer.alloc(frameBytes * 150, 8));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    expect(camera.holdFrame()?.every((byte) => byte === 7)).toBe(true);
    time = 10000;
    expect(camera.holdFrame()).toBeNull();
    expect(camera.takeFrame()?.frame[0]).toBe(8);
    await camera.stop();
    expect(camera.holdFrame()).toBeNull();
  });

  it('flushes old media on a source change or a stale camera', async () => {
    const { spawn, children } = fakeSpawn();
    let url = 'rtmps://one';
    camera = new CameraSource({ url: () => url, size, spawn, now });
    camera.start();
    children[0]!.stdout.write(Buffer.alloc(frameBytes * 61, 7));
    children[0]!.stdio[3].write(Buffer.alloc(6400 * 61, 7));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    expect(camera.takeFrame()?.audio[0]).toBe(7);
    url = 'rtmps://two';
    vi.advanceTimersByTime(250);
    expect(camera.holdFrame()).toBeNull();
    expect(camera.takeFrame()).toBeNull();
    children[1]!.stdout.write(Buffer.alloc(frameBytes * 61, 8));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    expect(camera.takeFrame()?.audio[0]).toBe(0);
    time = 2501;
    expect(camera.takeFrame()).toBeNull();
    children[1]!.stdout.write(Buffer.alloc(frameBytes * 60, 9));
    await settle();
    expect(camera.takeFrame()).toBeNull();
    children[1]!.stdout.write(Buffer.alloc(frameBytes, 9));
    await settle();
    expect(camera.takeFrame()?.frame[0]).toBe(9);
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
    const clip = await makeClip(directory, 4);
    camera = new CameraSource({
      url: () => clip,
      size,
      ffmpegPath: ffmpeg,
      spawn: realtimeSpawn,
    });
    camera.start();
    await waitFor(() => camera!.connected, 5000);
    const { frame, audio } = await vi.waitUntil(() => camera!.takeFrame(), {
      interval: 33,
      timeout: 5000,
    });
    expect(frame.length).toBe(frameBytes);
    expect(audio.length).toBe(6400);
    expect(audio.some((byte) => byte !== 0)).toBe(true);
    // The test pattern is not flat grey.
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
