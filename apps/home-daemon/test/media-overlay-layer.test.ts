import { describe, expect, it } from 'vitest';
import { blend, overlayLayer } from '../src/media/overlay-layer.js';

const size = { width: 16, height: 16 };
const yuvFrame = (y: number) => {
  const frame = Buffer.alloc((16 * 16 * 3) / 2);
  frame.fill(y, 0, 256);
  frame.fill(128, 256);
  return frame;
};
const whiteBox = (alpha: number, x = 4, y = 4, w = 4, h = 4) => {
  const rgba = Buffer.alloc(16 * 16 * 4);
  for (let row = y; row < y + h; row++)
    for (let col = x; col < x + w; col++) rgba.set([255, 255, 255, alpha], (row * 16 + col) * 4);
  return rgba;
};

describe('overlayLayer and blend', () => {
  it('blends an opaque white box exactly and leaves the rest', () => {
    const frame = yuvFrame(16);
    const layer = overlayLayer(whiteBox(255), size);
    expect(layer.bounds).toEqual({ x: 4, y: 4, width: 4, height: 4 });
    blend(frame, size, layer);
    expect(frame[4 * 16 + 4]).toBe(235);
    expect(frame[7 * 16 + 7]).toBe(235);
    expect(frame[3 * 16 + 4]).toBe(16);
    expect(frame[8 * 16 + 8]).toBe(16);
    expect(frame[0]).toBe(16);
    // chroma stays neutral for white, inside and outside
    expect(frame.subarray(256).every((value) => value === 128)).toBe(true);
  });
  it('half alpha mixes halfway', () => {
    const frame = yuvFrame(16);
    blend(frame, size, overlayLayer(whiteBox(128), size));
    expect(Math.abs(frame[5 * 16 + 5]! - 126)).toBeLessThanOrEqual(1);
  });
  it('has no bounds for a transparent image', () => {
    const layer = overlayLayer(Buffer.alloc(16 * 16 * 4), size);
    expect(layer.bounds).toBeNull();
    const frame = yuvFrame(50);
    const before = Buffer.from(frame);
    blend(frame, size, layer);
    expect(frame.equals(before)).toBe(true);
  });
  it('aligns odd bounds outward to even pixels', () => {
    const layer = overlayLayer(whiteBox(255, 5, 5, 3, 3), size);
    expect(layer.bounds).toEqual({ x: 4, y: 4, width: 4, height: 4 });
    expect(layer.y.length).toBe(16);
    expect(layer.u.length).toBe(4);
    expect(layer.chromaAlpha.length).toBe(4);
  });
  it('converts primaries with BT.709 limited range', () => {
    const rgba = Buffer.alloc(16 * 16 * 4);
    for (let i = 0; i < 4; i++)
      for (let j = 0; j < 4; j++) rgba.set([255, 0, 0, 255], (j * 16 + i) * 4);
    const layer = overlayLayer(rgba, size);
    expect(layer.y[0]).toBe(63);
    expect(layer.u[0]).toBe(102);
    expect(layer.v[0]).toBe(240);
  });
});
