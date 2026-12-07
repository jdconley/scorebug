import type { PixelRect } from '../scorebug/layout.js';
import { RIFFS } from './riffs/index.js';
import { Screensaver, screensaverRenderSize } from './screensaver.js';
import { YuvConverter, type Size } from './yuv.js';

export type FrameSettings = {
  output: Size;
  fps: number;
  /** Limit the rotation to these riffs by name (review and benchmark runs). */
  riffs?: readonly string[];
};

/** How far around the overlay the art is dimmed, as a share of the output height. */
const CALM_MARGIN = 0.06;
const CALM_DEPTH = 0.42;

/**
 * Renders one dead-time period's frames as yuv420p at the output size:
 * screensaver art at the render size, a calm pool under the overlay (the Next
 * card or the scorebug), then conversion and upscaling. Deterministic for
 * (seed, frame, overlay).
 */
export class ScreensaverFrames {
  readonly render: Size;
  private readonly converter: YuvConverter;
  private screensaver: Screensaver;
  private seed: number;

  constructor(private readonly settings: FrameSettings) {
    this.render = screensaverRenderSize(settings.output);
    this.converter = new YuvConverter(this.render, settings.output);
    this.seed = 0;
    this.screensaver = this.create(0);
  }

  get bytes(): number {
    return this.converter.bytes;
  }

  private create(seed: number): Screensaver {
    return new Screensaver({
      ...this.render,
      seed,
      ...(this.settings.riffs
        ? { riffs: RIFFS.filter((riff) => this.settings.riffs!.includes(riff.name)) }
        : {}),
    });
  }

  /** Fills `out` with frame `frame` of the period seeded by `seed`. */
  draw(seed: number, frame: number, overlay: PixelRect | null, out: Uint8Array): void {
    if (seed !== this.seed) {
      this.seed = seed;
      this.screensaver = this.create(seed);
    }
    const rgba = this.screensaver.render(frame / this.settings.fps);
    if (overlay) this.calm(rgba, overlay);
    this.converter.convert(rgba, out);
  }

  /** Dims the art under and around the overlay so its edges never fight busy light. */
  private calm(rgba: Uint8ClampedArray, overlay: PixelRect): void {
    const { width, height } = this.render;
    const ratio = height / this.settings.output.height;
    const margin = CALM_MARGIN * height;
    const x0 = overlay.x * ratio;
    const y0 = overlay.y * ratio;
    const x1 = (overlay.x + overlay.width) * ratio;
    const y1 = (overlay.y + overlay.height) * ratio;
    const left = Math.max(0, Math.floor(x0 - margin));
    const right = Math.min(width - 1, Math.ceil(x1 + margin));
    const top = Math.max(0, Math.floor(y0 - margin));
    const bottom = Math.min(height - 1, Math.ceil(y1 + margin));
    for (let y = top; y <= bottom; y++) {
      const dy = Math.max(0, y0 - y - 0.5, y + 0.5 - y1);
      for (let x = left; x <= right; x++) {
        const dx = Math.max(0, x0 - x - 0.5, x + 0.5 - x1);
        const distance = Math.sqrt(dx * dx + dy * dy) / margin;
        if (distance >= 1) continue;
        const soft = 1 - distance * distance * (3 - 2 * distance);
        const keep = 1 - CALM_DEPTH * soft;
        const at = (y * width + x) * 4;
        rgba[at] = rgba[at]! * keep;
        rgba[at + 1] = rgba[at + 1]! * keep;
        rgba[at + 2] = rgba[at + 2]! * keep;
      }
    }
  }
}
