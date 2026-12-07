import { Canvas } from './canvas.js';
import { INK, mix, type Rgb } from './color.js';
import { hash } from './random.js';

/** The art's design grid is 1080 lines tall, like the scorebug's. */
export const DESIGN_HEIGHT = 1080;

export type RiffContext = {
  width: number;
  height: number;
  /** Pixels per design unit. */
  scale: number;
  /** Frame width in design units (1920 at 16:9). */
  designWidth: number;
  seed: number;
  /** Accent colors to draw with (see ACCENTS). */
  palette: readonly Rgb[];
  /** Seconds this riff is on screen before the next one fades in. */
  duration: number;
};

/** One screensaver. `draw` paints a whole frame for `t` seconds into the riff. */
export type Riff = { draw(canvas: Canvas, t: number): void };

export type RiffDefinition = {
  name: string;
  create(context: RiffContext): Riff;
};

/**
 * Position of something bouncing between 0 and `length`, given its unfolded
 * travel `u` (a triangle wave). Reflection without simulation: the frame at
 * any time is computed directly.
 */
export function fold(u: number, length: number): number {
  const period = 2 * length;
  const m = ((u % period) + period) % period;
  return m <= length ? m : period - m;
}

export const clamp01 = (value: number) => (value < 0 ? 0 : value > 1 ? 1 : value);
export const smoothstep = (value: number) => {
  const t = clamp01(value);
  return t * t * (3 - 2 * t);
};
export const easeOutCubic = (value: number) => 1 - (1 - clamp01(value)) ** 3;

/** Overshoots past 1 then settles: a pop-in. */
export const easeOutBack = (value: number) => {
  const t = clamp01(value);
  const c = 1.9;
  return 1 + (c + 1) * (t - 1) ** 3 + c * (t - 1) ** 2;
};

export type Light = { x: number; y: number; radius: number; color: Rgb; strength: number };

/** A 64×64 tile of dither offsets in [-0.75, 0.75], tiled across backdrops. */
const DITHER = Float32Array.from(
  { length: 64 * 64 },
  (_, index) => (hash(0xd17, index) & 3) / 2 - 0.75,
);

/**
 * A riff's static background: a vertical ink gradient, soft colored lights,
 * and a vignette, dithered by ±1 so 8-bit encodes don't band. Built once per
 * riff, so it is written to stay a few milliseconds at the render size.
 */
export function backdrop(
  width: number,
  height: number,
  top: Rgb,
  bottom: Rgb,
  lights: readonly Light[] = [],
  seed = 0,
): Canvas {
  // Accumulate light in floats, then shade and quantize in one pass.
  const light = new Float32Array(width * height * 3);
  for (const { x: lx, y: ly, radius, color, strength } of lights) {
    const top = Math.max(0, Math.floor(ly - radius));
    const bottom = Math.min(height - 1, Math.ceil(ly + radius));
    const inverse = 1 / (radius * radius);
    for (let y = top; y <= bottom; y++) {
      const dy = y - ly;
      const half = Math.sqrt(Math.max(0, radius * radius - dy * dy));
      const left = Math.max(0, Math.floor(lx - half));
      const right = Math.min(width - 1, Math.ceil(lx + half));
      for (let x = left; x <= right; x++) {
        const dx = x - lx;
        const falloff = 1 - (dx * dx + dy * dy) * inverse;
        if (falloff <= 0) continue;
        const amount = falloff * falloff * strength;
        const index = (y * width + x) * 3;
        light[index] = light[index]! + color[0] * amount;
        light[index + 1] = light[index + 1]! + color[1] * amount;
        light[index + 2] = light[index + 2]! + color[2] * amount;
      }
    }
  }
  const canvas = new Canvas(width, height);
  const data = canvas.data;
  const cx = width / 2;
  const cy = height / 2;
  const inverseCorner = 1 / (cx * cx + cy * cy);
  const shift = seed & 63;
  for (let y = 0; y < height; y++) {
    const t = y / Math.max(1, height - 1);
    const r0 = top[0] + (bottom[0] - top[0]) * t;
    const g0 = top[1] + (bottom[1] - top[1]) * t;
    const b0 = top[2] + (bottom[2] - top[2]) * t;
    const dy = y - cy;
    const ditherRow = ((y + shift) & 63) * 64;
    for (let x = 0; x < width; x++) {
      const dx = x - cx;
      const vignette = 1 - 0.45 * (dx * dx + dy * dy) * inverseCorner;
      const dither = DITHER[ditherRow + ((x + shift) & 63)]!;
      const at = y * width + x;
      data[at * 4] = (r0 + light[at * 3]!) * vignette + dither;
      data[at * 4 + 1] = (g0 + light[at * 3 + 1]!) * vignette + dither;
      data[at * 4 + 2] = (b0 + light[at * 3 + 2]!) * vignette + dither;
    }
  }
  return canvas;
}

/** The default ink backdrop most riffs sit on. */
export function inkBackdrop(context: RiffContext, lights: readonly Light[] = []): Canvas {
  return backdrop(
    context.width,
    context.height,
    mix(INK, [24, 28, 36], 0.6),
    INK,
    lights,
    context.seed,
  );
}
