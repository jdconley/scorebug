import { describe, expect, it } from 'vitest';
import { deadTimeBackground } from '../src/media/dead-time.js';

const size = { width: 64, height: 36, fps: 30 };
const luma = (frame: Buffer, x: number, y: number) => frame[y * size.width + x]!;

describe('deadTimeBackground', () => {
  it('fills a full yuv420p frame', () => {
    const frame = Buffer.alloc(size.width * size.height * 1.5, 0xff);
    deadTimeBackground(size)({ ...size, frame: 0, card: null }, frame);
    expect(frame.length).toBe(size.width * size.height * 1.5);
    for (let at = 0; at < size.width * size.height; at++) {
      expect(frame[at]).toBeGreaterThanOrEqual(16);
      expect(frame[at]).toBeLessThanOrEqual(235);
    }
    for (let at = size.width * size.height; at < frame.length; at++) {
      expect(frame[at]).toBeGreaterThanOrEqual(16);
      expect(frame[at]).toBeLessThanOrEqual(240);
    }
  });

  it('darkens from top to bottom and toward the corners', () => {
    const frame = Buffer.alloc(size.width * size.height * 1.5);
    deadTimeBackground(size)({ ...size, frame: 0, card: null }, frame);
    expect(luma(frame, 32, 0)).toBeGreaterThan(luma(frame, 32, 35));
    expect(luma(frame, 32, 18)).toBeGreaterThan(luma(frame, 0, 18));
    expect(luma(frame, 32, 0)).toBeGreaterThan(luma(frame, 0, 0));
  });

  it('draws the same placeholder on every frame of a period', () => {
    const background = deadTimeBackground(size);
    const first = Buffer.alloc(size.width * size.height * 1.5);
    const later = Buffer.alloc(size.width * size.height * 1.5);
    background({ ...size, frame: 0, card: null }, first);
    background({ ...size, frame: 90, card: { x: 16, y: 24, width: 32, height: 8 } }, later);
    expect(later.equals(first)).toBe(true);
  });
});
