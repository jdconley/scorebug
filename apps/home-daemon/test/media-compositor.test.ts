import { describe, expect, it } from 'vitest';
import type { ScorebugOverlay } from '@scorebug/protocol';
import { Compositor } from '../src/media/compositor.js';
import type { DeadTimeContext } from '../src/media/dead-time.js';
import type { OverlayLayer } from '../src/media/overlay-layer.js';
import type { FramePlan } from '../src/media/scene.js';
import type { PixelRect } from '../src/scorebug/layout.js';

const size = { width: 64, height: 36 };
const frameBytes = size.width * size.height * 1.5;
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
const onAir: FramePlan = {
  background: 'camera',
  audio: 'camera',
  overlay: { kind: 'scorebug', overlay },
};
const between: FramePlan = {
  background: 'dead',
  audio: 'silence',
  overlay: { kind: 'card', card: { kind: 'team', name: 'Eagles' } },
};
const empty = new Uint8Array(0);
const noLayer: OverlayLayer = {
  bounds: null,
  y: empty,
  u: empty,
  v: empty,
  alpha: empty,
  chromaAlpha: empty,
};
/** A fully transparent layer covering `bounds`. */
const clearLayer = (bounds: PixelRect): OverlayLayer => ({
  bounds,
  y: new Uint8Array(bounds.width * bounds.height),
  alpha: new Uint8Array(bounds.width * bounds.height),
  u: new Uint8Array((bounds.width * bounds.height) / 4),
  v: new Uint8Array((bounds.width * bounds.height) / 4),
  chromaAlpha: new Uint8Array((bounds.width * bounds.height) / 4),
});

/** A clock whose scheduled callbacks run only when the test advances it. */
function fakeClock() {
  let time = 0;
  let pending: { at: number; run: () => void }[] = [];
  return {
    now: () => time,
    schedule: (run: () => void, delayMs: number) => {
      const entry = { at: time + delayMs, run };
      pending.push(entry);
      return () => {
        pending = pending.filter((other) => other !== entry);
      };
    },
    /** Moves time without running anything, like a blocked event loop. */
    stall: (ms: number) => {
      time += ms;
    },
    advance: (ms: number) => {
      const end = time + ms;
      for (;;) {
        pending.sort((a, b) => a.at - b.at);
        const next = pending[0];
        if (!next || next.at > end) break;
        pending.shift();
        time = Math.max(time, next.at);
        next.run();
      }
      time = end;
    },
    pending: () => pending.length,
  };
}

function fakeCamera(connected = true) {
  const frame = Buffer.alloc(frameBytes, 200);
  const camera = {
    connected,
    taken: 0,
    takeFrame: () => {
      camera.taken++;
      return camera.connected ? { frame, audio: Buffer.alloc(6400, 7) } : null;
    },
  };
  return camera;
}

function fakeEncoder() {
  const writes: { frame: Buffer; audio: Buffer }[] = [];
  return {
    writes,
    write: (frame: Buffer, audio: Buffer) =>
      writes.push({ frame: Buffer.from(frame), audio: Buffer.from(audio) }),
  };
}

function setup(options: {
  plan: () => FramePlan;
  camera?: ReturnType<typeof fakeCamera>;
  layer?: () => OverlayLayer;
}) {
  const clock = fakeClock();
  const camera = options.camera ?? fakeCamera();
  const encoder = fakeEncoder();
  const contexts: DeadTimeContext[] = [];
  const compositor = new Compositor({
    size,
    fps: 30,
    camera,
    encoder,
    background: (context, out) => {
      contexts.push({ ...context });
      out.fill(50);
    },
    plan: options.plan,
    layer: options.layer ?? (() => noLayer),
    now: clock.now,
    schedule: clock.schedule,
  });
  return { clock, camera, encoder, contexts, compositor };
}

describe('Compositor', () => {
  it('keeps a silent raw picture under the live score during a gap, never over a card', () => {
    let plan: FramePlan = { ...onAir, background: 'dead', audio: 'silence' };
    const held = Buffer.alloc(frameBytes, 185);
    const camera = { ...fakeCamera(false), holdFrame: () => held };
    const layer = clearLayer({ x: 0, y: 0, width: 2, height: 2 });
    layer.alpha.fill(255);
    layer.y.fill(75);
    const { clock, encoder, compositor } = setup({ plan: () => plan, camera, layer: () => layer });
    compositor.start();
    clock.advance(40);
    layer.y.fill(90);
    clock.advance(40);
    plan = between;
    clock.advance(40);
    compositor.stop();
    expect(encoder.writes.map((w) => w.frame[0])).toEqual([75, 75, 90, 90]);
    expect(encoder.writes.map((w) => w.frame[4])).toEqual([185, 185, 185, 50]);
    expect(held[0]).toBe(185);
    for (const write of encoder.writes) expect(write.audio.equals(Buffer.alloc(6400))).toBe(true);
  });

  it('writes 30 frames a second with 6400 bytes of audio each', () => {
    const { clock, encoder, compositor } = setup({ plan: () => onAir });
    compositor.start();
    clock.advance(999);
    expect(encoder.writes).toHaveLength(30);
    clock.advance(1000);
    expect(encoder.writes).toHaveLength(60);
    for (const { frame, audio } of encoder.writes) {
      expect(frame.length).toBe(frameBytes);
      expect(audio.length).toBe(6400);
    }
    compositor.stop();
    clock.advance(1000);
    expect(encoder.writes).toHaveLength(60);
    expect(clock.pending()).toBe(0);
  });

  it('uses the dead-time background and silence between matches', () => {
    const { clock, camera, encoder, contexts, compositor } = setup({ plan: () => between });
    compositor.start();
    clock.advance(999);
    compositor.stop();
    expect(encoder.writes).toHaveLength(30);
    expect(contexts).toHaveLength(30);
    for (const { frame, audio } of encoder.writes) {
      expect(frame.every((byte) => byte === 50)).toBe(true);
      expect(audio.every((byte) => byte === 0)).toBe(true);
    }
    // The camera's video and sound are drained even when unused, so it is fresh when it returns.
    expect(camera.taken).toBe(30);
  });

  it('starts a dead-time period at frame 0 each time', () => {
    let plan = between;
    const card = { x: 16, y: 24, width: 32, height: 8 };
    const scorebug = { x: 2, y: 2, width: 20, height: 10 };
    let layer = clearLayer(card);
    const { clock, encoder, contexts, compositor } = setup({
      plan: () => plan,
      layer: () => layer,
    });
    // Frames fall due at 0, 33.3, 66.7, 100, 133.3 and 166.7 ms.
    compositor.start(); // frame 0
    clock.advance(40); // frame 1
    clock.advance(30); // frame 2
    plan = onAir;
    layer = clearLayer(scorebug);
    clock.advance(40); // frame 3: camera
    clock.advance(30); // frame 4: camera
    plan = { ...onAir, background: 'dead', audio: 'silence' };
    clock.advance(30); // frame 5: dead again, scorebug over it
    compositor.stop();
    expect(encoder.writes).toHaveLength(6);
    expect(contexts.map((context) => context.frame)).toEqual([0, 1, 2, 0]);
    // The background is told where the overlay sits, card or scorebug, to keep the art calm there.
    expect(contexts.map((context) => context.overlay)).toEqual([card, card, card, scorebug]);
    expect(contexts[0]).toMatchObject({ width: 64, height: 36, fps: 30 });
    expect(encoder.writes[3]!.frame.every((byte) => byte === 200)).toBe(true);
    expect(encoder.writes[3]!.audio.every((byte) => byte === 7)).toBe(true);
  });

  it('never writes the camera while it is disconnected', () => {
    const camera = fakeCamera(false);
    const { clock, encoder, contexts, compositor } = setup({ plan: () => onAir, camera });
    compositor.start();
    clock.advance(500);
    compositor.stop();
    expect(encoder.writes.length).toBeGreaterThan(10);
    expect(contexts).toHaveLength(encoder.writes.length);
    for (const { frame, audio } of encoder.writes) {
      expect(frame.includes(200)).toBe(false);
      expect(audio.every((byte) => byte === 0)).toBe(true);
    }
  });

  it('blends the overlay layer over the frame', () => {
    const layer: OverlayLayer = {
      bounds: { x: 2, y: 2, width: 2, height: 2 },
      y: new Uint8Array([235, 235, 235, 235]),
      alpha: new Uint8Array([255, 255, 255, 255]),
      u: new Uint8Array([128]),
      v: new Uint8Array([128]),
      chromaAlpha: new Uint8Array([255]),
    };
    const { encoder, compositor } = setup({ plan: () => onAir, layer: () => layer });
    compositor.start();
    compositor.stop();
    const { frame } = encoder.writes[0]!;
    expect(frame[2 * 64 + 2]).toBe(235);
    expect(frame[0]).toBe(200);
  });

  it('catches up at most 5 frames after the event loop stalls', () => {
    const { clock, encoder, compositor } = setup({ plan: () => onAir });
    compositor.start();
    clock.advance(99); // frames 0..2
    expect(encoder.writes).toHaveLength(3);
    clock.stall(1000);
    clock.advance(0);
    expect(encoder.writes).toHaveLength(8);
    clock.advance(33);
    expect(encoder.writes).toHaveLength(9);
    // Frames 3..27 were never written.
    expect(compositor.skipped).toBe(25);
    compositor.stop();
  });

  it('keeps the clock running when the encoder throws', () => {
    const clock = fakeClock();
    const errors: string[] = [];
    let calls = 0;
    let written = 0;
    const compositor = new Compositor({
      size,
      fps: 30,
      camera: fakeCamera(),
      encoder: {
        write: () => {
          if (calls++ === 0) throw new Error('broken pipe');
          written++;
        },
      },
      background: (_context, out) => out.fill(50),
      plan: () => onAir,
      layer: () => noLayer,
      now: clock.now,
      schedule: clock.schedule,
      log: {
        debug: () => undefined,
        info: () => undefined,
        warn: () => undefined,
        error: (message: string) => errors.push(message),
      },
    });
    compositor.start();
    clock.advance(999);
    // Frame 0 was refused; frames 1..29 went out on time.
    expect(written).toBe(29);
    clock.advance(1000);
    expect(written).toBe(59);
    expect(compositor.written).toBe(59);
    expect(errors).toEqual(['compositor_tick_failed']);
    compositor.stop();
    expect(clock.pending()).toBe(0);
  });

  it('keeps going when the background throws', () => {
    const clock = fakeClock();
    const encoder = fakeEncoder();
    const compositor = new Compositor({
      size,
      fps: 30,
      camera: fakeCamera(false),
      encoder,
      background: () => {
        throw new Error('bad screensaver');
      },
      plan: () => between,
      layer: () => noLayer,
      now: clock.now,
      schedule: clock.schedule,
    });
    compositor.start();
    clock.advance(99);
    compositor.stop();
    expect(encoder.writes).toHaveLength(3);
    expect(encoder.writes[0]!.frame[0]).toBe(16);
  });

  it('reuses the composed dead-time frame when background and overlay layer are unchanged', () => {
    const clock = fakeClock();
    const encoder = fakeEncoder();
    const layerA: OverlayLayer = {
      bounds: { x: 2, y: 2, width: 2, height: 2 },
      y: new Uint8Array([200, 200, 200, 200]),
      alpha: new Uint8Array([255, 255, 255, 255]),
      u: new Uint8Array([128]),
      v: new Uint8Array([128]),
      chromaAlpha: new Uint8Array([255]),
    };
    const layerB: OverlayLayer = {
      ...layerA,
      y: new Uint8Array([100, 100, 100, 100]),
    };
    let currentLayer = layerA;
    const seenReuse: (boolean | undefined)[] = [];
    let fills = 0;
    const compositor = new Compositor({
      size,
      fps: 30,
      camera: fakeCamera(false),
      encoder,
      background: (context, out) => {
        seenReuse.push(context.reuse);
        // Simulate 6 fps cadence: paint on frames 0 and 5, skip intermediate when reuse is allowed.
        const key = Math.floor(context.frame / 5) * 5;
        if (context.reuse && context.frame !== key) return false;
        fills++;
        out.fill(key === 0 ? 40 : 60);
        return true;
      },
      plan: () => between,
      layer: () => currentLayer,
      now: clock.now,
      schedule: clock.schedule,
    });
    compositor.start(); // frame 0: paint 40 + blend layerA (200)
    clock.advance(40); // frame 1: reuse
    clock.advance(30); // frame 2: reuse
    currentLayer = layerB;
    clock.advance(35); // frame 3: layer changed -> reuse=false -> repaint 40 + blend layerB (100)
    clock.advance(35); // frame 4: reuse with layerB
    clock.advance(35); // frame 5: new bucket -> paint 60 + blend layerB (100)
    compositor.stop();
    expect(seenReuse).toEqual([false, true, true, false, true, true]);
    expect(fills).toBe(3); // frames 0, 3, 5
    expect(encoder.writes.map((w) => w.frame[0])).toEqual([40, 40, 40, 40, 40, 60]);
    expect(encoder.writes.map((w) => w.frame[2 * 64 + 2])).toEqual([200, 200, 200, 100, 100, 100]);
  });
});
