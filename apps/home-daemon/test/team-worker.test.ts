import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type {
  ScorebugOverlay,
  TeamScene,
  WorkerStatusReport,
  WorkerTeamState,
} from '@scorebug/protocol';
import type { OverlayLayer } from '../src/media/overlay-layer.js';
import type { FramePlan } from '../src/media/scene.js';
import type { PixelRect } from '../src/scorebug/layout.js';
import {
  TeamWorker,
  type MediaFactory,
  type WorkerCamera,
  type WorkerCompositor,
  type WorkerEncoder,
} from '../src/team-worker.js';

const START = Date.parse('2026-12-07T15:00:00.000Z');
const profile = { width: 64, height: 36, fps: 30, bitrateKbps: 300 };
const cardRect: PixelRect = { x: 16, y: 22, width: 32, height: 6 };

function overlay(home: number, away = 0): ScorebugOverlay {
  return {
    style: 'bar',
    label: null,
    bestOf: 3,
    teams: {
      home: { name: 'Spikers', shortName: 'SPK', color: '#1D4ED8' },
      away: { name: 'Diggers', shortName: 'DIG', color: '#F97316' },
    },
    score: { home, away, set: 1, homeSets: 0, awaySets: 0 },
    completedSets: [],
    serving: null,
  };
}

const match = (revision: number, home = revision): TeamScene => ({
  kind: 'match',
  revision,
  overlay: overlay(home),
});

const between = (scheduledAt: string | null = null): TeamScene => ({
  kind: 'between',
  showCamera: false,
  card: { kind: 'next', title: 'Spikers vs Blockers', scheduledAt, detail: 'Court 3' },
});

function teamState(
  scene: TeamScene,
  options: { streamId?: string; cameraUrl?: string | null } = {},
): WorkerTeamState {
  return {
    streamId: options.streamId ?? 'stream-1',
    cameraUrl:
      options.cameraUrl === undefined ? 'rtmps://live.example/camera-a' : options.cameraUrl,
    publishUrl: 'rtmps://live.example/view-key',
    scene,
    serverTime: new Date(Date.now()).toISOString(),
  };
}

function fakeClient() {
  const client = {
    current: null as WorkerTeamState | null | Error,
    polls: 0,
    reports: [] as WorkerStatusReport[],
    state: async () => {
      client.polls++;
      if (client.current instanceof Error) throw client.current;
      return client.current;
    },
    status: async (report: WorkerStatusReport) => {
      client.reports.push(report);
    },
  };
  return client;
}

type Mutable<T> = { -readonly [K in keyof T]: T[K] };
type FakeCamera = Mutable<WorkerCamera> & {
  url: () => string | null;
  started: number;
  stopped: number;
};
type FakeEncoder = Mutable<WorkerEncoder> & {
  publishUrl: string;
  started: number;
  stopped: number;
};
type CompositorOptions = Parameters<MediaFactory['compositor']>[0];
type FakeCompositor = Mutable<WorkerCompositor> & {
  options: CompositorOptions;
  started: number;
  stopped: number;
};

function fakeMedia() {
  const cameras: FakeCamera[] = [];
  const encoders: FakeEncoder[] = [];
  const compositors: FakeCompositor[] = [];
  const media: MediaFactory = {
    camera: ({ url }) => {
      const camera: FakeCamera = {
        url,
        connected: false,
        started: 0,
        stopped: 0,
        start: () => void camera.started++,
        stop: async () => void camera.stopped++,
        latestFrame: () => null,
        takeAudio: (bytes) => Buffer.alloc(bytes),
      };
      cameras.push(camera);
      return camera;
    },
    encoder: ({ publishUrl }) => {
      const encoder: FakeEncoder = {
        publishUrl,
        state: 'starting',
        frames: 0,
        dropped: 0,
        started: 0,
        stopped: 0,
        start: () => void encoder.started++,
        stop: async () => void encoder.stopped++,
        write: () => undefined,
      };
      encoders.push(encoder);
      return encoder;
    },
    compositor: (options) => {
      const compositor: FakeCompositor = {
        options,
        written: 0,
        skipped: 0,
        started: 0,
        stopped: 0,
        start: () => void compositor.started++,
        stop: () => void compositor.stopped++,
      };
      compositors.push(compositor);
      return compositor;
    },
  };
  return { media, cameras, encoders, compositors };
}

/** Each rendered layer is a distinct object, tagged with the scene it was made for. */
const layers = new WeakMap<OverlayLayer, TeamScene>();
function fakeRender() {
  const renders: { scene: TeamScene; now: number }[] = [];
  let failing = false;
  const render = async (scene: TeamScene, _size: unknown, now: number) => {
    if (failing) throw new Error('resvg failed');
    renders.push({ scene, now });
    const empty = new Uint8Array(0);
    const layer: OverlayLayer = {
      bounds: null,
      y: empty,
      u: empty,
      v: empty,
      alpha: empty,
      chromaAlpha: empty,
    };
    layers.set(layer, scene);
    return { layer, cardRect: scene.kind === 'between' ? cardRect : null };
  };
  return {
    render,
    renders,
    fail: (value: boolean) => {
      failing = value;
    },
  };
}

function recordingLog() {
  const lines: { level: string; message: string; meta?: Record<string, unknown> }[] = [];
  const at = (level: string) => (message: string, meta?: Record<string, unknown>) =>
    lines.push({ level, message, ...(meta ? { meta } : {}) });
  return {
    lines,
    messages: () => lines.map((line) => line.message),
    log: { debug: at('debug'), info: at('info'), warn: at('warn'), error: at('error') },
  };
}

function setup(scoreDelayMs = 3000) {
  const client = fakeClient();
  const media = fakeMedia();
  const render = fakeRender();
  const log = recordingLog();
  const worker = new TeamWorker({
    client,
    profile,
    scoreDelayMs,
    media: media.media,
    render: render.render,
    log: log.log,
  });
  const compositor = () => media.compositors.at(-1)!;
  const plan = (): FramePlan => compositor().options.plan();
  const shown = () => layers.get(compositor().options.layer());
  return { client, media, render, log, worker, compositor, plan, shown };
}

describe('TeamWorker', () => {
  let worker: TeamWorker | undefined;

  beforeEach(() => {
    vi.useFakeTimers({ now: START });
  });
  afterEach(async () => {
    const closing = worker?.close();
    await vi.runOnlyPendingTimersAsync();
    await closing;
    worker = undefined;
    vi.useRealTimers();
  });

  it('starts nothing until there is a stream', async () => {
    const t = setup();
    worker = t.worker;
    worker.start();
    await vi.advanceTimersByTimeAsync(1600);
    expect(t.client.polls).toBe(4);
    expect(t.media.encoders).toHaveLength(0);
    expect(t.media.cameras).toHaveLength(0);
    expect(t.media.compositors).toHaveLength(0);
  });

  it('starts once per stream and survives scene and camera changes', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    const changes: [TeamScene, string | null][] = [
      [match(2), 'rtmps://live.example/camera-a'],
      [match(3), null],
      [between(), 'rtmps://live.example/camera-b'],
      [match(4), 'rtmps://live.example/camera-c'],
    ];
    for (const [scene, cameraUrl] of changes) {
      t.client.current = teamState(scene, { cameraUrl });
      await vi.advanceTimersByTimeAsync(500);
    }
    expect(t.client.polls).toBe(5);
    expect(t.media.encoders).toHaveLength(1);
    expect(t.media.cameras).toHaveLength(1);
    expect(t.media.compositors).toHaveLength(1);
    const [encoder] = t.media.encoders;
    const [camera] = t.media.cameras;
    expect(encoder).toMatchObject({
      started: 1,
      stopped: 0,
      publishUrl: 'rtmps://live.example/view-key',
    });
    expect(camera).toMatchObject({ started: 1, stopped: 0 });
    expect(t.compositor()).toMatchObject({ started: 1, stopped: 0 });
    // The camera source follows the latest camera URL without a restart.
    expect(camera!.url()).toBe('rtmps://live.example/camera-c');
    expect(t.compositor().options.size).toEqual({ width: 64, height: 36 });
    expect(t.compositor().options.fps).toBe(30);
  });

  it('stops everything when the stream ends', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    t.client.current = null;
    await vi.advanceTimersByTimeAsync(500);
    expect(t.media.encoders[0]!.stopped).toBe(1);
    expect(t.media.cameras[0]!.stopped).toBe(1);
    expect(t.compositor().stopped).toBe(1);
    await vi.advanceTimersByTimeAsync(2000);
    expect(t.media.encoders).toHaveLength(1);
  });

  it('starts over for a new stream', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    t.client.current = teamState(match(1), { streamId: 'stream-2' });
    await vi.advanceTimersByTimeAsync(500);
    expect(t.media.encoders).toHaveLength(2);
    expect(t.media.encoders[0]!.stopped).toBe(1);
    expect(t.media.cameras[0]!.stopped).toBe(1);
    expect(t.media.compositors[0]!.stopped).toBe(1);
    expect(t.media.encoders[1]).toMatchObject({ started: 1, stopped: 0 });
  });

  it('applies scene changes after the score delay', async () => {
    const t = setup(3000);
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    // The first scene shows at once.
    expect(t.plan().overlay).toEqual({ kind: 'scorebug', overlay: overlay(1) });
    expect(t.shown()).toEqual(match(1));

    t.client.current = teamState(match(2));
    await vi.advanceTimersByTimeAsync(500); // pushed at 500 ms
    await vi.advanceTimersByTimeAsync(2950); // 3450 ms
    expect(t.plan().overlay).toEqual({ kind: 'scorebug', overlay: overlay(1) });
    expect(t.shown()).toEqual(match(1));
    await vi.advanceTimersByTimeAsync(100); // 3550 ms
    expect(t.plan().overlay).toEqual({ kind: 'scorebug', overlay: overlay(2) });
    expect(t.shown()).toEqual(match(2));

    // Between matches: the card, and its rectangle for the dead-time background.
    t.client.current = teamState(between());
    await vi.advanceTimersByTimeAsync(500);
    expect(t.compositor().options.cardRect()).toBeNull();
    await vi.advanceTimersByTimeAsync(3100);
    expect(t.plan()).toEqual({
      background: 'dead',
      audio: 'silence',
      overlay: { kind: 'card', card: (between() as { card: unknown }).card },
    });
    expect(t.compositor().options.cardRect()).toEqual(cardRect);
  });

  it('re-renders only when the overlay or the card minute text changes', async () => {
    const t = setup(0);
    worker = t.worker;
    // 10.5 minutes away: "in 11 min" until 30 s from now, then "in 10 min".
    const scheduledAt = new Date(START + 10.5 * 60_000).toISOString();
    t.client.current = teamState(between(scheduledAt));
    worker.start();
    await vi.advanceTimersByTimeAsync(29_000);
    expect(t.render.renders).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(2000);
    expect(t.render.renders).toHaveLength(2);

    t.client.current = teamState(match(5, 3));
    await vi.advanceTimersByTimeAsync(1000);
    expect(t.render.renders).toHaveLength(3);
    // A new revision that draws the same scorebug is not drawn again.
    t.client.current = teamState(match(6, 3));
    await vi.advanceTimersByTimeAsync(5000);
    expect(t.render.renders).toHaveLength(3);
    expect(t.plan().overlay).toEqual({ kind: 'scorebug', overlay: overlay(3) });
    t.client.current = teamState(match(7, 4));
    await vi.advanceTimersByTimeAsync(1000);
    expect(t.render.renders).toHaveLength(4);
  });

  it('keeps the last layer when rendering fails', async () => {
    const t = setup(0);
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    t.render.fail(true);
    t.client.current = teamState(match(2));
    await vi.advanceTimersByTimeAsync(2000);
    expect(t.shown()).toEqual(match(1));
    expect(t.log.messages().filter((message) => message === 'layer_render_failed')).toHaveLength(1);
    t.render.fail(false);
    t.client.current = teamState(match(3));
    await vi.advanceTimersByTimeAsync(1000);
    expect(t.shown()).toEqual(match(3));
  });

  it('reports output and camera state every 2 s', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(1999);
    expect(t.client.reports).toEqual([]);
    const encoder = t.media.encoders[0]!;
    const camera = t.media.cameras[0]!;
    encoder.state = 'live';
    encoder.frames = 60;
    camera.connected = true;
    await vi.advanceTimersByTimeAsync(1);
    expect(t.client.reports).toEqual([
      { streamId: 'stream-1', output: 'live', camera: 'connected', frames: 60 },
    ]);
    encoder.state = 'retrying';
    encoder.frames = 75;
    camera.connected = false;
    await vi.advanceTimersByTimeAsync(2000);
    expect(t.client.reports.at(-1)).toEqual({
      streamId: 'stream-1',
      output: 'retrying',
      camera: 'absent',
      frames: 75,
    });
    expect(t.client.reports).toHaveLength(2);
    t.client.current = null;
    await vi.advanceTimersByTimeAsync(6000);
    expect(t.client.reports).toHaveLength(2);
  });

  it('logs dropped and skipped frames once a minute', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    t.media.encoders[0]!.dropped = 3;
    t.compositor().skipped = 7;
    await vi.advanceTimersByTimeAsync(60_000);
    const stats = t.log.lines.filter((line) => line.message === 'team_stream_stats');
    expect(stats).toHaveLength(1);
    expect(stats[0]!.meta).toMatchObject({ streamId: 'stream-1', dropped: 3, skipped: 7 });
  });

  it('keeps streaming while the control plane is unreachable', async () => {
    const t = setup();
    worker = t.worker;
    t.client.current = teamState(match(1));
    worker.start();
    await vi.advanceTimersByTimeAsync(0);
    t.client.current = new Error('fetch failed');
    await vi.advanceTimersByTimeAsync(5000);
    expect(t.media.encoders[0]!.stopped).toBe(0);
    expect(t.log.messages().filter((message) => message === 'control_unavailable')).toHaveLength(1);
    t.client.current = teamState(match(1));
    await vi.advanceTimersByTimeAsync(500);
    expect(t.log.messages()).toContain('control_recovered');
    expect(t.media.encoders).toHaveLength(1);
  });

  it('stops everything on close', async () => {
    const t = setup();
    t.client.current = teamState(match(1));
    t.worker.start();
    await vi.advanceTimersByTimeAsync(0);
    await t.worker.close();
    expect(t.media.encoders[0]!.stopped).toBe(1);
    expect(t.media.cameras[0]!.stopped).toBe(1);
    expect(t.compositor().stopped).toBe(1);
    const polls = t.client.polls;
    await vi.advanceTimersByTimeAsync(5000);
    expect(t.client.polls).toBe(polls);
    expect(t.client.reports).toEqual([]);
  });
});
