import { createHash } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { Canvas } from '../src/screensaver/canvas.js';
import { INK } from '../src/screensaver/color.js';
import { hash, random } from '../src/screensaver/random.js';
import { fold } from '../src/screensaver/riff.js';
import {
  aimAtCorner,
  bounceCount,
  cornerHits,
  lastBounce,
  positionAt,
  type Corner,
} from '../src/screensaver/riffs/bounce.js';
import { RIFFS } from '../src/screensaver/riffs/index.js';
import { layoutPipes } from '../src/screensaver/riffs/pipes.js';
import {
  FADE_SECONDS,
  riffForSlot,
  Screensaver,
  screensaverRenderSize,
} from '../src/screensaver/screensaver.js';

const digest = (frame: Uint8ClampedArray) =>
  createHash('sha256').update(frame).digest('hex').slice(0, 16);
const SIZE = { width: 320, height: 180 };

describe('seeded randomness', () => {
  it('hashes integer coordinates stably and spreads them', () => {
    expect(hash(1, 2, 3)).toBe(hash(1, 2, 3));
    expect(hash(1, 2, 3)).not.toBe(hash(1, 2, 4));
    const values = Array.from({ length: 2000 }, (_, index) => random(7, index));
    const mean = values.reduce((sum, value) => sum + value, 0) / values.length;
    expect(Math.min(...values)).toBeGreaterThanOrEqual(0);
    expect(Math.max(...values)).toBeLessThan(1);
    expect(mean).toBeGreaterThan(0.45);
    expect(mean).toBeLessThan(0.55);
  });
});

describe('fold', () => {
  it('reflects travel between 0 and the length, in both directions', () => {
    expect(fold(0, 10)).toBe(0);
    expect(fold(7, 10)).toBe(7);
    expect(fold(10, 10)).toBe(10);
    expect(fold(13, 10)).toBe(7);
    expect(fold(20, 10)).toBe(0);
    expect(fold(-3, 10)).toBe(3);
    expect(fold(-13, 10)).toBe(7);
  });
});

describe('bounce motion', () => {
  const corners: Corner[] = [0, 1, 2, 3];

  it.each(corners)('reaches corner %i exactly when aimed', (corner) => {
    const motion = aimAtCorner(1720, 880, 251.3, 183.7, 97.25, corner);
    const at = positionAt(motion, 97.25);
    expect(at.x).toBeCloseTo(corner & 1 ? 1720 : 0, 6);
    expect(at.y).toBeCloseTo(corner & 2 ? 880 : 0, 6);
    const hits = cornerHits(motion, 0, 100);
    expect(hits.map((hit) => hit.corner)).toContain(corner);
    const hit = hits.find((candidate) => Math.abs(candidate.time - 97.25) < 1e-6);
    expect(hit?.corner).toBe(corner);
  });

  it('stays inside the frame and counts every wall it touches', () => {
    const motion = aimAtCorner(1720, 880, 250, 180, 120, 3);
    let previous = positionAt(motion, 0);
    let reversals = 0;
    let direction = { x: 0, y: 0 };
    for (let frame = 1; frame <= 30 * 60; frame++) {
      const t = frame / 30;
      const now = positionAt(motion, t);
      expect(now.x).toBeGreaterThanOrEqual(0);
      expect(now.x).toBeLessThanOrEqual(1720);
      expect(now.y).toBeGreaterThanOrEqual(0);
      expect(now.y).toBeLessThanOrEqual(880);
      const moving = { x: Math.sign(now.x - previous.x), y: Math.sign(now.y - previous.y) };
      if (direction.x && moving.x && moving.x !== direction.x) reversals++;
      if (direction.y && moving.y && moving.y !== direction.y) reversals++;
      direction = { x: moving.x || direction.x, y: moving.y || direction.y };
      previous = now;
    }
    const counted = bounceCount(motion, 'x', 60) + bounceCount(motion, 'y', 60);
    // A wall touched within the frame before 60 s may not have shown its reversal yet.
    expect(Math.abs(counted - reversals)).toBeLessThanOrEqual(1);
  });

  it('times the latest wall hit at the wall', () => {
    const motion = aimAtCorner(1000, 600, 230, 170, 50, 0);
    for (const t of [3, 17.2, 44.9, 88]) {
      const x = lastBounce(motion, 'x', t)!;
      expect(x).toBeLessThanOrEqual(t);
      const position = positionAt(motion, x).x;
      expect(Math.min(position, 1000 - position)).toBeCloseTo(0, 6);
    }
    expect(lastBounce(aimAtCorner(1000, 600, 1, 1, 500, 0), 'x', 0.1)).toBeUndefined();
  });

  it('only calls a corner when both walls are hit together', () => {
    const motion = aimAtCorner(1720, 880, 250, 180, 120, 2);
    for (const hit of cornerHits(motion, 0, 600, 0.05)) {
      const at = positionAt(motion, hit.time);
      expect(Math.min(at.x, 1720 - at.x)).toBeLessThan(250 * 0.05 + 1e-6);
      expect(Math.min(at.y, 880 - at.y)).toBeLessThan(180 * 0.05 + 1e-6);
    }
    // Plenty of wall hits, very few of them corners.
    const walls = bounceCount(motion, 'x', 600) + bounceCount(motion, 'y', 600);
    expect(walls).toBeGreaterThan(100);
    expect(cornerHits(motion, 0, 600).length).toBeLessThan(6);
  });
});

describe('rotation', () => {
  it('plays every riff once per round, never the same one twice in a row', () => {
    const count = 5;
    let previous = -1;
    for (let slot = 0; slot < 400; slot++) {
      const riff = riffForSlot(42, slot, count);
      expect(riff).not.toBe(previous);
      previous = riff;
    }
    for (let round = 0; round < 40; round++) {
      const played = Array.from({ length: count }, (_, index) =>
        riffForSlot(42, round * count + index, count),
      );
      expect(new Set(played).size).toBe(count);
    }
  });

  it('is seeded: the same seed repeats the order, another seed changes it', () => {
    const order = (seed: number) =>
      Array.from({ length: 12 }, (_, slot) => riffForSlot(seed, slot, 4)).join();
    expect(order(9)).toBe(order(9));
    expect(new Set([1, 2, 3, 4, 5, 6].map(order)).size).toBeGreaterThan(1);
  });

  it('dips through ink between riffs', () => {
    const screensaver = new Screensaver({ ...SIZE, seed: 3, slotSeconds: 20 });
    const ink = new Canvas(SIZE.width, SIZE.height);
    for (let index = 0; index < ink.data.length; index += 4) ink.data.set(INK, index);
    expect(digest(screensaver.render(0))).toBe(digest(ink.data));
    expect(digest(screensaver.render(20))).toBe(digest(ink.data));
    expect(digest(screensaver.render(20 - 1e-9))).toBe(digest(ink.data));
    expect(digest(screensaver.render(10))).not.toBe(digest(ink.data));
    expect(screensaver.riffAt(19.9).slot).toBe(0);
    expect(screensaver.riffAt(20 + FADE_SECONDS).slot).toBe(1);
    expect(screensaver.riffAt(20).name).not.toBe(screensaver.riffAt(19).name);
  });
});

describe('frames', () => {
  it('renders opaque RGBA at the render size', () => {
    const frame = new Screensaver({ ...SIZE, seed: 1 }).render(12.5);
    expect(frame.length).toBe(SIZE.width * SIZE.height * 4);
    for (let index = 3; index < frame.length; index += 4) expect(frame[index]).toBe(255);
  });

  it('renders at most 540 lines, always even', () => {
    expect(screensaverRenderSize({ width: 1920, height: 1080 })).toEqual({
      width: 960,
      height: 540,
    });
    expect(screensaverRenderSize({ width: 3840, height: 2160 })).toEqual({
      width: 960,
      height: 540,
    });
    expect(screensaverRenderSize({ width: 1280, height: 720 })).toEqual({
      width: 960,
      height: 540,
    });
    expect(screensaverRenderSize({ width: 960, height: 540 })).toEqual({ width: 960, height: 540 });
    expect(screensaverRenderSize({ width: 426, height: 240 })).toEqual({ width: 426, height: 240 });
  });

  it.each(RIFFS.map((riff) => riff.name))(
    '%s: the same seed and time give the same frame, in any order',
    (name) => {
      const riffs = RIFFS.filter((riff) => riff.name === name);
      const times = [3.2, 47.9, 121.4, 8.1];
      const fresh = times.map((t) =>
        digest(new Screensaver({ ...SIZE, seed: 77, riffs }).render(t)),
      );
      const reused = new Screensaver({ ...SIZE, seed: 77, riffs });
      expect(times.map((t) => digest(reused.render(t)))).toEqual(fresh);
      // Something actually moves, and another seed paints something else.
      expect(new Set(fresh).size).toBe(times.length);
      expect(digest(new Screensaver({ ...SIZE, seed: 78, riffs }).render(47.9))).not.toBe(fresh[1]);
    },
  );
});

describe('pipes layout', () => {
  it('connects each pipe piece to the next without crossing itself', () => {
    const pieces = layoutPipes(5, 0, 6);
    expect(pieces.length).toBeGreaterThan(300);
    const nodes = new Set<string>();
    const key = (node: { x: number; y: number; z: number }) => `${node.x},${node.y},${node.z}`;
    pieces.forEach((piece, index) => {
      const length =
        Math.abs(piece.to.x - piece.from.x) +
        Math.abs(piece.to.y - piece.from.y) +
        Math.abs(piece.to.z - piece.from.z);
      expect(length).toBe(1);
      if (index && !pieces[index - 1]!.cap)
        expect(key(pieces[index - 1]!.to)).toBe(key(piece.from));
      expect(nodes.has(key(piece.to))).toBe(false);
      nodes.add(key(piece.to));
    });
    expect(layoutPipes(5, 0, 6)).toEqual(pieces);
    expect(layoutPipes(5, 1, 6)).not.toEqual(pieces);
  });
});
