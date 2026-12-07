import type { OverlaySize, PixelRect } from '../scorebug/layout.js';

/**
 * A straight-alpha RGBA image turned into BT.709 limited-range YUVA planes, covering only the
 * tight, even-aligned bounds of its non-transparent pixels. `y`/`alpha` are bounds.width x
 * bounds.height; `u`/`v`/`chromaAlpha` are half that in each direction (4:2:0).
 */
export type OverlayLayer = {
  bounds: PixelRect | null;
  y: Uint8Array;
  u: Uint8Array;
  v: Uint8Array;
  alpha: Uint8Array;
  chromaAlpha: Uint8Array;
};

const empty = new Uint8Array(0);
const clamp = (value: number) => (value < 0 ? 0 : value > 255 ? 255 : Math.round(value));

function limitedYuv(r: number, g: number, b: number): [number, number, number] {
  const luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  const cb = (b - luma) / 1.8556;
  const cr = (r - luma) / 1.5748;
  return [
    clamp(16 + (219 * luma) / 255),
    clamp(128 + (224 * cb) / 255),
    clamp(128 + (224 * cr) / 255),
  ];
}

export function overlayLayer(rgba: Buffer, size: OverlaySize): OverlayLayer {
  const { width, height } = size;
  let minX = width;
  let minY = height;
  let maxX = -1;
  let maxY = -1;
  for (let row = 0; row < height; row++)
    for (let col = 0; col < width; col++) {
      if (rgba[(row * width + col) * 4 + 3] === 0) continue;
      if (col < minX) minX = col;
      if (col > maxX) maxX = col;
      if (row < minY) minY = row;
      if (row > maxY) maxY = row;
    }
  if (maxX < 0)
    return { bounds: null, y: empty, u: empty, v: empty, alpha: empty, chromaAlpha: empty };

  const x = minX & ~1;
  const y = minY & ~1;
  const bounds: PixelRect = {
    x,
    y,
    width: Math.min(width, (maxX + 2) & ~1) - x,
    height: Math.min(height, (maxY + 2) & ~1) - y,
  };
  const layer: OverlayLayer = {
    bounds,
    y: new Uint8Array(bounds.width * bounds.height),
    alpha: new Uint8Array(bounds.width * bounds.height),
    u: new Uint8Array((bounds.width >> 1) * (bounds.height >> 1)),
    v: new Uint8Array((bounds.width >> 1) * (bounds.height >> 1)),
    chromaAlpha: new Uint8Array((bounds.width >> 1) * (bounds.height >> 1)),
  };
  for (let row = 0; row < bounds.height; row++)
    for (let col = 0; col < bounds.width; col++) {
      const at = ((bounds.y + row) * width + bounds.x + col) * 4;
      layer.y[row * bounds.width + col] = limitedYuv(rgba[at]!, rgba[at + 1]!, rgba[at + 2]!)[0];
      layer.alpha[row * bounds.width + col] = rgba[at + 3]!;
    }
  const chromaWidth = bounds.width >> 1;
  for (let row = 0; row < bounds.height >> 1; row++)
    for (let col = 0; col < chromaWidth; col++) {
      // Alpha-weighted mean colour of the 2x2 block, so transparent pixels do not bleed in.
      let weight = 0;
      let r = 0;
      let g = 0;
      let b = 0;
      let alphaSum = 0;
      for (let dy = 0; dy < 2; dy++)
        for (let dx = 0; dx < 2; dx++) {
          const at = ((bounds.y + 2 * row + dy) * width + bounds.x + 2 * col + dx) * 4;
          const a = rgba[at + 3]!;
          weight += a;
          alphaSum += a;
          r += rgba[at]! * a;
          g += rgba[at + 1]! * a;
          b += rgba[at + 2]! * a;
        }
      const index = row * chromaWidth + col;
      layer.chromaAlpha[index] = Math.round(alphaSum / 4);
      if (weight === 0) {
        layer.u[index] = 128;
        layer.v[index] = 128;
      } else {
        const [, u, v] = limitedYuv(r / weight, g / weight, b / weight);
        layer.u[index] = u;
        layer.v[index] = v;
      }
    }
  return layer;
}

const mix = (base: number, top: number, alpha: number) =>
  base + Math.round(((top - base) * alpha) / 255);

/** Alpha-blend `layer` onto a planar yuv420p `frame` of `size`, in place. */
export function blend(frame: Buffer, size: OverlaySize, layer: OverlayLayer): void {
  const { bounds } = layer;
  if (!bounds) return;
  const lumaSize = size.width * size.height;
  const chromaWidth = size.width >> 1;
  const chromaPlane = chromaWidth * (size.height >> 1);
  for (let row = 0; row < bounds.height; row++) {
    const frameRow = (bounds.y + row) * size.width + bounds.x;
    const layerRow = row * bounds.width;
    for (let col = 0; col < bounds.width; col++) {
      const alpha = layer.alpha[layerRow + col]!;
      if (alpha === 0) continue;
      frame[frameRow + col] =
        alpha === 255
          ? layer.y[layerRow + col]!
          : mix(frame[frameRow + col]!, layer.y[layerRow + col]!, alpha);
    }
  }
  const layerChromaWidth = bounds.width >> 1;
  for (let row = 0; row < bounds.height >> 1; row++) {
    const frameRow = ((bounds.y >> 1) + row) * chromaWidth + (bounds.x >> 1);
    for (let col = 0; col < layerChromaWidth; col++) {
      const index = row * layerChromaWidth + col;
      const alpha = layer.chromaAlpha[index]!;
      if (alpha === 0) continue;
      const at = lumaSize + frameRow + col;
      frame[at] = mix(frame[at]!, layer.u[index]!, alpha);
      frame[at + chromaPlane] = mix(frame[at + chromaPlane]!, layer.v[index]!, alpha);
    }
  }
}
