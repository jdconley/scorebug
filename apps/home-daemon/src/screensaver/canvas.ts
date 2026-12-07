import type { Rgb } from './color.js';

/**
 * A tiny antialiased software rasterizer over an opaque RGBA frame.
 *
 * Every primitive touches only the pixels it covers (row spans, never whole
 * bounding boxes), so a frame costs a memcpy of its background plus the area
 * actually drawn. Coverage is analytic: a pixel center's distance to the
 * shape's edge, clamped to one pixel of falloff.
 */
export type Sprite = {
  width: number;
  height: number;
  /** Premultiplied RGBA, 0–255. */
  data: Uint8ClampedArray | Uint8Array;
};

const clamp01 = (value: number) => (value < 0 ? 0 : value > 1 ? 1 : value);

export class Canvas {
  readonly data: Uint8ClampedArray;

  constructor(
    readonly width: number,
    readonly height: number,
    data?: Uint8ClampedArray,
  ) {
    if (!Number.isInteger(width) || !Number.isInteger(height) || width < 1 || height < 1)
      throw new RangeError('screensaver_canvas_size');
    this.data = data ?? new Uint8ClampedArray(width * height * 4).fill(255);
    if (this.data.length !== width * height * 4) throw new RangeError('screensaver_canvas_data');
  }

  /** Copy another frame of the same size (backgrounds, cached layers). */
  copyFrom(source: Canvas | Uint8ClampedArray): void {
    this.data.set(source instanceof Canvas ? source.data : source);
  }

  /** Blend `color` into one pixel: alpha-over, or additive (light) when `add`. */
  private plot(index: number, color: Rgb, alpha: number, add: boolean): void {
    const data = this.data;
    if (add) {
      data[index] = data[index]! + color[0] * alpha;
      data[index + 1] = data[index + 1]! + color[1] * alpha;
      data[index + 2] = data[index + 2]! + color[2] * alpha;
    } else {
      data[index] = data[index]! + (color[0] - data[index]!) * alpha;
      data[index + 1] = data[index + 1]! + (color[1] - data[index + 1]!) * alpha;
      data[index + 2] = data[index + 2]! + (color[2] - data[index + 2]!) * alpha;
    }
  }

  /** Filled antialiased circle. */
  disc(cx: number, cy: number, radius: number, color: Rgb, alpha = 1, add = false): void {
    if (radius <= 0 || alpha <= 0) return;
    const reach = radius + 0.5;
    const top = Math.max(0, Math.floor(cy - reach));
    const bottom = Math.min(this.height - 1, Math.ceil(cy + reach));
    for (let y = top; y <= bottom; y++) {
      const dy = y + 0.5 - cy;
      const span = reach * reach - dy * dy;
      if (span <= 0) continue;
      const half = Math.sqrt(span);
      const left = Math.max(0, Math.floor(cx - half));
      const right = Math.min(this.width - 1, Math.ceil(cx + half));
      for (let x = left; x <= right; x++) {
        const dx = x + 0.5 - cx;
        const coverage = clamp01(radius - Math.sqrt(dx * dx + dy * dy) + 0.5);
        if (coverage > 0) this.plot((y * this.width + x) * 4, color, coverage * alpha, add);
      }
    }
  }

  /** Antialiased circle outline of stroke `width` centered on `radius`. */
  ring(
    cx: number,
    cy: number,
    radius: number,
    width: number,
    color: Rgb,
    alpha = 1,
    add = false,
  ): void {
    if (radius <= 0 || width <= 0 || alpha <= 0) return;
    const half = Math.max(width / 2, 0.5);
    const strength = alpha * Math.min(1, width);
    const outer = radius + half + 0.5;
    const inner = Math.max(0, radius - half - 0.5);
    const top = Math.max(0, Math.floor(cy - outer));
    const bottom = Math.min(this.height - 1, Math.ceil(cy + outer));
    for (let y = top; y <= bottom; y++) {
      const dy = y + 0.5 - cy;
      const outerSpan = outer * outer - dy * dy;
      if (outerSpan <= 0) continue;
      const outerHalf = Math.sqrt(outerSpan);
      const innerSpan = inner * inner - dy * dy;
      const innerHalf = innerSpan > 0 ? Math.sqrt(innerSpan) : -1;
      // Left arc, then right arc; a row through the hole skips the middle.
      const segments =
        innerHalf > 0
          ? [
              [cx - outerHalf, cx - innerHalf],
              [cx + innerHalf, cx + outerHalf],
            ]
          : [[cx - outerHalf, cx + outerHalf]];
      for (const [from, to] of segments) {
        const left = Math.max(0, Math.floor(from!));
        const right = Math.min(this.width - 1, Math.ceil(to!));
        for (let x = left; x <= right; x++) {
          const dx = x + 0.5 - cx;
          const coverage = clamp01(half - Math.abs(Math.sqrt(dx * dx + dy * dy) - radius) + 0.5);
          if (coverage > 0) this.plot((y * this.width + x) * 4, color, coverage * strength, add);
        }
      }
    }
  }

  /** Additive soft light: intensity × (1 − d²/r²)², no hard edge. */
  glow(cx: number, cy: number, radius: number, color: Rgb, intensity: number): void {
    if (radius <= 0 || intensity <= 0) return;
    const top = Math.max(0, Math.floor(cy - radius));
    const bottom = Math.min(this.height - 1, Math.ceil(cy + radius));
    const inverse = 1 / (radius * radius);
    const data = this.data;
    for (let y = top; y <= bottom; y++) {
      const dy = y + 0.5 - cy;
      const span = radius * radius - dy * dy;
      if (span <= 0) continue;
      const half = Math.sqrt(span);
      const left = Math.max(0, Math.floor(cx - half));
      const right = Math.min(this.width - 1, Math.ceil(cx + half));
      for (let x = left; x <= right; x++) {
        const dx = x + 0.5 - cx;
        const falloff = 1 - (dx * dx + dy * dy) * inverse;
        if (falloff <= 0) continue;
        const amount = falloff * falloff * intensity;
        const index = (y * this.width + x) * 4;
        data[index] = data[index]! + color[0] * amount;
        data[index + 1] = data[index + 1]! + color[1] * amount;
        data[index + 2] = data[index + 2]! + color[2] * amount;
      }
    }
  }

  /**
   * Visit the pixel rows a capsule (segment with radius `reach`) can touch,
   * as [left, right] spans clipped to the frame.
   */
  spans(
    x0: number,
    y0: number,
    x1: number,
    y1: number,
    reach: number,
    visit: (y: number, left: number, right: number) => void,
  ): void {
    const minX = Math.max(0, Math.floor(Math.min(x0, x1) - reach));
    const maxX = Math.min(this.width - 1, Math.ceil(Math.max(x0, x1) + reach));
    const top = Math.max(0, Math.floor(Math.min(y0, y1) - reach));
    const bottom = Math.min(this.height - 1, Math.ceil(Math.max(y0, y1) + reach));
    if (minX > maxX || top > bottom) return;
    const dx = x1 - x0;
    const dy = y1 - y0;
    const length = Math.hypot(dx, dy);
    // Rows cross the thick segment in an interval of half-width reach·len/|dy|.
    const steep = Math.abs(dy) > 1e-6;
    const halfWidth = steep ? (reach * length) / Math.abs(dy) + 1 : Infinity;
    for (let y = top; y <= bottom; y++) {
      let left = minX;
      let right = maxX;
      if (steep) {
        const rowY = y + 0.5;
        // Clamp to the segment's own rows so the end caps keep their full width.
        const along = Math.min(Math.max(rowY, Math.min(y0, y1)), Math.max(y0, y1));
        const center = x0 + ((along - y0) * dx) / dy;
        left = Math.max(minX, Math.floor(center - halfWidth));
        right = Math.min(maxX, Math.ceil(center + halfWidth));
      }
      if (left <= right) visit(y, left, right);
    }
  }

  /** Antialiased round-capped line of `width` pixels. */
  line(
    x0: number,
    y0: number,
    x1: number,
    y1: number,
    width: number,
    color: Rgb,
    alpha = 1,
    add = false,
  ): void {
    if (width <= 0 || alpha <= 0) return;
    const radius = width / 2;
    const dx = x1 - x0;
    const dy = y1 - y0;
    const lengthSquared = dx * dx + dy * dy || 1e-9;
    // Hairlines keep a one-pixel footprint and fade by width instead of vanishing.
    const coreRadius = Math.max(radius, 0.5);
    const strength = alpha * Math.min(1, width);
    this.spans(x0, y0, x1, y1, coreRadius + 0.5, (y, left, right) => {
      const py = y + 0.5 - y0;
      for (let x = left; x <= right; x++) {
        const px = x + 0.5 - x0;
        const t = clamp01((px * dx + py * dy) / lengthSquared);
        const ex = px - t * dx;
        const ey = py - t * dy;
        const coverage = clamp01(coreRadius - Math.sqrt(ex * ex + ey * ey) + 0.5);
        if (coverage > 0) this.plot((y * this.width + x) * 4, color, coverage * strength, add);
      }
    });
  }

  /**
   * Draw a premultiplied sprite centered at (cx, cy), rotated by `angle` radians
   * and scaled by `scale`, with bilinear sampling. `tint` multiplies its color.
   */
  sprite(
    image: Sprite,
    cx: number,
    cy: number,
    scale = 1,
    angle = 0,
    alpha = 1,
    add = false,
  ): void {
    if (scale <= 0 || alpha <= 0) return;
    const cos = Math.cos(angle);
    const sin = Math.sin(angle);
    const halfW = (image.width * scale) / 2;
    const halfH = (image.height * scale) / 2;
    const extentX = Math.abs(halfW * cos) + Math.abs(halfH * sin);
    const extentY = Math.abs(halfW * sin) + Math.abs(halfH * cos);
    const left = Math.max(0, Math.floor(cx - extentX));
    const right = Math.min(this.width - 1, Math.ceil(cx + extentX));
    const top = Math.max(0, Math.floor(cy - extentY));
    const bottom = Math.min(this.height - 1, Math.ceil(cy + extentY));
    const inverse = 1 / scale;
    const source = image.data;
    const sw = image.width;
    const sh = image.height;
    const data = this.data;
    for (let y = top; y <= bottom; y++) {
      const ry = y + 0.5 - cy;
      for (let x = left; x <= right; x++) {
        const rx = x + 0.5 - cx;
        // Inverse rotation into sprite space (texel centers at +0.5).
        const u = (rx * cos + ry * sin) * inverse + sw / 2 - 0.5;
        const v = (-rx * sin + ry * cos) * inverse + sh / 2 - 0.5;
        if (u <= -1 || v <= -1 || u >= sw || v >= sh) continue;
        const u0 = Math.floor(u);
        const v0 = Math.floor(v);
        const fu = u - u0;
        const fv = v - v0;
        let r = 0;
        let g = 0;
        let b = 0;
        let a = 0;
        for (let corner = 0; corner < 4; corner++) {
          const su = u0 + (corner & 1);
          const sv = v0 + (corner >> 1);
          if (su < 0 || sv < 0 || su >= sw || sv >= sh) continue;
          const weight = (corner & 1 ? fu : 1 - fu) * (corner >> 1 ? fv : 1 - fv);
          const texel = (sv * sw + su) * 4;
          r += source[texel]! * weight;
          g += source[texel + 1]! * weight;
          b += source[texel + 2]! * weight;
          a += source[texel + 3]! * weight;
        }
        if (a <= 0.5) continue;
        const index = (y * this.width + x) * 4;
        const keep = add ? 1 : 1 - (a / 255) * alpha;
        data[index] = data[index]! * keep + r * alpha;
        data[index + 1] = data[index + 1]! * keep + g * alpha;
        data[index + 2] = data[index + 2]! * keep + b * alpha;
      }
    }
  }

  /** In place: this = this·(1 − t) + other·t (transitions). */
  crossfade(other: Canvas, t: number): void {
    const a = this.data;
    const b = other.data;
    const amount = clamp01(t);
    if (amount === 0) return;
    if (amount === 1) {
      a.set(b);
      return;
    }
    for (let index = 0; index < a.length; index += 4) {
      a[index] = a[index]! + (b[index]! - a[index]!) * amount;
      a[index + 1] = a[index + 1]! + (b[index + 1]! - a[index + 1]!) * amount;
      a[index + 2] = a[index + 2]! + (b[index + 2]! - a[index + 2]!) * amount;
    }
  }
}
