import { describe, expect, it } from 'vitest';
import { Canvas } from '../src/screensaver/canvas.js';
import { INK, type Rgb } from '../src/screensaver/color.js';
import { ScreensaverFrames } from '../src/screensaver/frames.js';
import { inkFrame, ScreensaverSource } from '../src/screensaver/source.js';
import { YuvConverter, yuv420pBytes } from '../src/screensaver/yuv.js';

const solid = (size: { width: number; height: number }, color: Rgb) => {
  const canvas = new Canvas(size.width, size.height);
  for (let index = 0; index < canvas.data.length; index += 4) canvas.data.set(color, index);
  return canvas.data;
};
const OUTPUT = { width: 320, height: 180 };

describe('yuv420p conversion', () => {
  it.each([
    [
      [255, 255, 255],
      [235, 128, 128],
    ],
    [
      [0, 0, 0],
      [16, 128, 128],
    ],
    [
      [255, 0, 0],
      [63, 102, 240],
    ],
    [
      [0, 0, 255],
      [32, 240, 118],
    ],
  ] as const)('converts %j to BT.709 limited range %j', (color, [y, u, v]) => {
    const source = { width: 8, height: 4 };
    const output = { width: 16, height: 8 };
    const converter = new YuvConverter(source, output);
    const out = new Uint8Array(yuv420pBytes(output));
    converter.convert(solid(source, color as unknown as Rgb), out);
    expect(out.length).toBe(16 * 8 * 1.5);
    expect(new Set(out.subarray(0, 128))).toEqual(new Set([y]));
    expect(new Set(out.subarray(128, 160))).toEqual(new Set([u]));
    expect(new Set(out.subarray(160, 192))).toEqual(new Set([v]));
  });

  it('upscales luma smoothly and averages 2×2 blocks when halving', () => {
    const source = { width: 4, height: 2 };
    const rgba = solid(source, [0, 0, 0]);
    // One white column: luma 235 there, 16 elsewhere.
    for (let y = 0; y < 2; y++) rgba.set([255, 255, 255], (y * 4 + 1) * 4);
    const doubled = new Uint8Array(yuv420pBytes({ width: 8, height: 4 }));
    new YuvConverter(source, { width: 8, height: 4 }).convert(rgba, doubled);
    // Columns 0..7 of the first luma row: a ramp up to and down from the white column.
    expect([...doubled.subarray(0, 8)]).toEqual([16, 71, 180, 180, 71, 16, 16, 16]);
    const same = new Uint8Array(yuv420pBytes(source));
    new YuvConverter(source, source).convert(rgba, same);
    // Chroma is 2×1 here: the first sample averages the black and white columns.
    expect(same[8]).toBe(128);
    expect([...same.subarray(0, 4)]).toEqual([16, 235, 16, 16]);
  });

  it.each([2, 4])('upscales %i× like a center-aligned bilinear filter', (factor) => {
    const source = { width: 24, height: 10 };
    const rgba = solid(source, [0, 0, 0]);
    for (let index = 0; index < rgba.length; index += 4)
      rgba.set([(index * 37) % 256, (index * 11) % 256, (index * 5) % 256], index);
    const plane = new Uint8Array(yuv420pBytes(source));
    new YuvConverter(source, source).convert(rgba, plane);
    const output = { width: source.width * factor, height: source.height * factor };
    const scaled = new Uint8Array(yuv420pBytes(output));
    new YuvConverter(source, output).convert(rgba, scaled);
    const sample = (x: number, y: number) =>
      plane[
        Math.min(source.height - 1, Math.max(0, y)) * source.width +
          Math.min(source.width - 1, Math.max(0, x))
      ]!;
    for (let y = 0; y < output.height; y++)
      for (let x = 0; x < output.width; x++) {
        const sx = Math.min(source.width - 1, Math.max(0, (x + 0.5) / factor - 0.5));
        const sy = Math.min(source.height - 1, Math.max(0, (y + 0.5) / factor - 0.5));
        const x0 = Math.floor(sx);
        const y0 = Math.floor(sy);
        const fx = sx - x0;
        const fy = sy - y0;
        const want =
          (sample(x0, y0) * (1 - fx) + sample(x0 + 1, y0) * fx) * (1 - fy) +
          (sample(x0, y0 + 1) * (1 - fx) + sample(x0 + 1, y0 + 1) * fx) * fy;
        expect(Math.abs(scaled[y * output.width + x]! - want)).toBeLessThanOrEqual(1);
      }
  });

  it('matches the ink frame the fades start from', () => {
    const output = { width: 64, height: 36 };
    const converted = new Uint8Array(yuv420pBytes(output));
    new YuvConverter({ width: 32, height: 18 }, output).convert(
      solid({ width: 32, height: 18 }, INK),
      converted,
    );
    expect(inkFrame(output)).toEqual(converted);
  });
});

describe('ScreensaverFrames', () => {
  it('paints the same frame for the same seed, frame and overlay', () => {
    const a = new ScreensaverFrames({ output: OUTPUT, fps: 30 });
    const b = new ScreensaverFrames({ output: OUTPUT, fps: 30 });
    const first = new Uint8Array(a.bytes);
    const second = new Uint8Array(b.bytes);
    a.draw(5, 900, null, first);
    b.draw(9, 10, null, second);
    b.draw(5, 900, null, second);
    expect(second).toEqual(first);
  });

  it('dims the art around the overlay', () => {
    const frames = new ScreensaverFrames({ output: OUTPUT, fps: 30 });
    const card = { x: 80, y: 127, width: 160, height: 33 };
    const plain = new Uint8Array(frames.bytes);
    const calm = new Uint8Array(frames.bytes);
    // Pick a lively frame: the sum of luma under the card must drop.
    frames.draw(3, 1500, null, plain);
    frames.draw(3, 1500, card, calm);
    const luma = (frame: Uint8Array) => {
      let sum = 0;
      for (let y = card.y; y < card.y + card.height; y++)
        for (let x = card.x; x < card.x + card.width; x++) sum += frame[y * OUTPUT.width + x]! - 16;
      return sum;
    };
    expect(luma(calm)).toBeLessThan(luma(plain) * 0.7);
    // Far from the card nothing changes.
    expect(calm.subarray(0, OUTPUT.width * 40)).toEqual(plain.subarray(0, OUTPUT.width * 40));
  });
});

describe('ScreensaverSource', () => {
  it('never waits: ink first, then the painted cadence frames, restarting at frame 0', async () => {
    const seeds = [101, 202];
    const source = new ScreensaverSource({
      output: OUTPUT,
      fps: 30,
      seed: () => seeds.shift()!,
    });
    try {
      expect(source.step).toBe(5);
      const out = new Uint8Array(source.bytes);
      expect(source.fill(0, null, out)).toBe(true);
      expect(out).toEqual(inkFrame(OUTPUT));
      const expected = new ScreensaverFrames({ output: OUTPUT, fps: 30 });
      const want = new Uint8Array(expected.bytes);
      // Give the thread time to start and paint ahead.
      let frame = 1;
      for (; frame < 400 && source.stats.shown < 10; frame++) {
        await new Promise((done) => setTimeout(done, 20));
        source.fill(frame, null, out);
      }
      expect(source.stats.shown).toBeGreaterThanOrEqual(10);
      const shownKey = Math.floor((frame - 1) / source.step) * source.step;
      expected.draw(101, shownKey, null, want);
      expect(out).toEqual(want);
      // Intermediate frame in the same cadence bucket can be reused without rewriting `out`.
      const bucketBase = shownKey + source.step;
      let ready = false;
      for (let attempt = 0; attempt < 50 && !ready; attempt++) {
        await new Promise((done) => setTimeout(done, 20));
        source.fill(bucketBase, null, out, false);
        expected.draw(101, bucketBase, null, want);
        ready = out.every((byte, idx) => byte === want[idx]);
      }
      expect(ready).toBe(true);
      const sentinel = new Uint8Array(source.bytes).fill(42);
      expect(source.fill(bucketBase + 1, null, sentinel, true)).toBe(false);
      expect(sentinel[0]).toBe(42);
      // Without reuse, the cached YUV buffer is copied into `out`.
      expect(source.fill(bucketBase + 2, null, sentinel, false)).toBe(true);
      expect(sentinel).toEqual(want);
      // A new dead-time period: new seed, starts over from ink.
      expect(source.fill(0, null, out, true)).toBe(true);
      expect(out).toEqual(inkFrame(OUTPUT));
      for (let index = 1; index < 400 && source.stats.shown < 25; index++) {
        await new Promise((done) => setTimeout(done, 20));
        source.fill(index, null, out);
        frame = index;
      }
      expected.draw(202, Math.floor(frame / source.step) * source.step, null, want);
      expect(out).toEqual(want);
    } finally {
      source.close();
    }
  }, 20_000);

  it('stops its threads when idle and starts them again on the next call', async () => {
    const source = new ScreensaverSource({ output: OUTPUT, fps: 30, idleMs: 100 });
    try {
      const out = new Uint8Array(source.bytes);
      expect(source.awake).toBe(false);
      source.fill(0, null, out);
      expect(source.awake).toBe(true);
      await new Promise((done) => setTimeout(done, 300));
      expect(source.awake).toBe(false);
      source.fill(0, null, out);
      expect(source.awake).toBe(true);
      for (let frame = 1; frame < 400 && source.stats.shown < 5; frame++) {
        await new Promise((done) => setTimeout(done, 20));
        source.fill(frame, null, out);
      }
      expect(source.stats.shown).toBeGreaterThanOrEqual(5);
    } finally {
      source.close();
    }
    expect(source.awake).toBe(false);
  }, 20_000);
});
