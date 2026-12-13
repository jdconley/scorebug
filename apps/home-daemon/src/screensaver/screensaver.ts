import { Canvas } from './canvas.js';
import { ACCENTS, INK } from './color.js';
import { generator } from './random.js';
import { DESIGN_HEIGHT, smoothstep, type Riff, type RiffDefinition } from './riff.js';
import { RIFFS } from './riffs/index.js';

/**
 * The dead-time screensaver: our riffs on classic screensavers, one at a time,
 * shuffled and rotated every few minutes with a dip through ink between them.
 *
 * `render(t)` is a pure function of the options and `t` (seconds since dead
 * time began): the same seed and time always give the same frame, whatever
 * was rendered before.
 */
export type ScreensaverOptions = {
  /** The render size (see screensaverRenderSize); FFmpeg scales it to the output. */
  width: number;
  height: number;
  seed: number;
  riffs?: readonly RiffDefinition[];
  /** Seconds each riff stays on screen. */
  slotSeconds?: number;
};

export const SLOT_SECONDS = 180;
/** Fade out over the end of one slot and in over the start of the next. */
export const FADE_SECONDS = 0.8;

/**
 * Riffs render at a reduced size and are upscaled during the yuv420p
 * conversion: the art is soft light on ink, so half-resolution holds up after
 * the encode and keeps a frame to a few milliseconds of one core. For 720p and
 * 1080p, exact half-resolution (640×360 and 960×540) equals the chroma size
 * (zero-copy identity) and hits the packed 2× fast path in PlaneScaler for
 * luma; smaller outputs (<=540 lines) render at full size.
 */
export function screensaverRenderSize(output: { width: number; height: number }): {
  width: number;
  height: number;
} {
  if (
    output.height > 540 &&
    output.height <= 1080 &&
    output.width % 4 === 0 &&
    output.height % 4 === 0
  ) {
    return { width: output.width / 2, height: output.height / 2 };
  }
  const height = Math.min(output.height, 540);
  const width = 2 * Math.round((output.width * height) / output.height / 2);
  return { width, height: 2 * Math.round(height / 2) };
}

/** Riff index for a slot: a fresh shuffle of all riffs per round, never the same twice in a row. */
export function riffForSlot(seed: number, slot: number, count: number): number {
  if (count < 1) throw new RangeError('screensaver_no_riffs');
  const round = Math.floor(slot / count);
  const order = shuffle(seed, round, count);
  // Swapping only the first two keeps every round's last riff stable for the next round's check.
  if (round > 0 && count > 2 && order[0] === shuffle(seed, round - 1, count)[count - 1])
    [order[0], order[1]] = [order[1]!, order[0]!];
  return order[slot % count]!;
}

function shuffle(seed: number, round: number, count: number): number[] {
  const next = generator(seed, 0x5c7, round);
  const order = Array.from({ length: count }, (_, index) => index);
  for (let index = count - 1; index > 0; index--) {
    const other = Math.floor(next() * (index + 1));
    [order[index], order[other]] = [order[other]!, order[index]!];
  }
  return order;
}

export class Screensaver {
  readonly width: number;
  readonly height: number;
  private readonly riffs: readonly RiffDefinition[];
  private readonly slotSeconds: number;
  private readonly canvas: Canvas;
  private readonly ink: Canvas;
  private readonly palette;
  private readonly instances = new Map<number, Riff>();

  constructor(private readonly options: ScreensaverOptions) {
    this.width = options.width;
    this.height = options.height;
    this.riffs = options.riffs ?? RIFFS;
    if (!this.riffs.length) throw new RangeError('screensaver_no_riffs');
    this.slotSeconds = options.slotSeconds ?? SLOT_SECONDS;
    if (!(this.slotSeconds >= 4 * FADE_SECONDS)) throw new RangeError('screensaver_slot');
    this.canvas = new Canvas(this.width, this.height);
    this.ink = new Canvas(this.width, this.height);
    for (let index = 0; index < this.ink.data.length; index += 4) this.ink.data.set(INK, index);
    this.palette = ACCENTS;
  }

  /** Which riff is on screen at `t`. */
  riffAt(t: number): { slot: number; name: string; local: number } {
    const slot = Math.floor(Math.max(0, t) / this.slotSeconds);
    return {
      slot,
      name: this.riffs[riffForSlot(this.options.seed, slot, this.riffs.length)]!.name,
      local: Math.max(0, t) - slot * this.slotSeconds,
    };
  }

  /** The frame at `t` seconds, opaque RGBA at the render size. Reused between calls. */
  render(t: number): Uint8ClampedArray {
    const { slot, local } = this.riffAt(t);
    this.riff(slot).draw(this.canvas, local);
    const fadeIn = 1 - smoothstep(local / FADE_SECONDS);
    const fadeOut = smoothstep((local - (this.slotSeconds - FADE_SECONDS)) / FADE_SECONDS);
    const dip = Math.max(fadeIn, fadeOut);
    if (dip > 0) this.canvas.crossfade(this.ink, dip);
    return this.canvas.data;
  }

  private riff(slot: number): Riff {
    let riff = this.instances.get(slot);
    if (!riff) {
      // Only the current slot is ever drawn: drop older riffs and their caches.
      this.instances.clear();
      const definition = this.riffs[riffForSlot(this.options.seed, slot, this.riffs.length)]!;
      const scale = this.height / DESIGN_HEIGHT;
      riff = definition.create({
        width: this.width,
        height: this.height,
        scale,
        designWidth: this.width / scale,
        seed: Math.floor(generator(this.options.seed, slot)() * 4294967296),
        palette: this.palette,
        duration: this.slotSeconds,
      });
      this.instances.set(slot, riff);
    }
    return riff;
  }
}
