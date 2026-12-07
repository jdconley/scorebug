import type { PixelRect } from '../scorebug/layout.js';

export type DeadTimeContext = {
  width: number;
  height: number;
  fps: number;
  /** Frames since this dead-time period began (0 on its first frame). */
  frame: number;
  /** Where the Next card sits this frame, to draw around it; null when no card. */
  card: PixelRect | null;
};

/** Fills `out` (width*height*3/2 bytes, yuv420p planar, BT.709 limited range) with one frame. */
export type DeadTimeBackground = (context: DeadTimeContext, out: Buffer) => void;

const TOP = [0x10, 0x14, 0x1a] as const;
const BOTTOM = [0x05, 0x07, 0x0a] as const;
/** How much the corners darken, 0..1. */
const VIGNETTE = 0.45;
const BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];

/**
 * The background drawn whenever the camera is not shown: between matches (unless "Show camera
 * between matches" is on) and whenever no camera is connected.
 *
 * Contract: the compositor calls this once per stream with the output size, then calls the
 * returned function synchronously once per output frame while the camera is not shown. `frame`
 * is 0 on the first frame of each dead-time period and counts up; `card` is the Next card's
 * rect when one is drawn that frame, else null. The function must fill all of `out`
 * (yuv420p, BT.709 limited range) and must not keep `out`. Budget: synchronous, aim for at most
 * 8 ms per frame at 1080p (the compositor has 33 ms for the whole frame).
 *
 * Placeholder until part 3b: a slow vertical gradient #10141A → #05070A with a soft vignette,
 * computed once and copied each frame.
 */
export function deadTimeBackground(size: {
  width: number;
  height: number;
  fps: number;
}): DeadTimeBackground {
  const { width, height } = size;
  const lumaSize = width * height;
  const chromaWidth = width >> 1;
  const chromaHeight = height >> 1;
  const image = Buffer.alloc((lumaSize * 3) / 2);
  const clamp = (value: number) => (value < 0 ? 0 : value > 255 ? 255 : Math.round(value));
  /** Vignette brightness factor at (x, y) in pixel coordinates (pixel centres at +0.5). */
  const shade = (x: number, y: number) => {
    const dx = (x - width / 2) / (width / 2);
    const dy = (y - height / 2) / (height / 2);
    return 1 - VIGNETTE * Math.min(1, (dx * dx + dy * dy) / 2) ** 1.5;
  };
  /** BT.709 luma and colour differences (unscaled, 0..255 sRGB) of the gradient at row `y`. */
  const gradient = (y: number) => {
    const t = height > 1 ? y / height : 0;
    const [r, g, b] = [0, 1, 2].map((c) => TOP[c]! + (BOTTOM[c]! - TOP[c]!) * t) as [
      number,
      number,
      number,
    ];
    const luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    return { luma, cb: (b - luma) / 1.8556, cr: (r - luma) / 1.5748 };
  };
  // The vignette scales R, G and B alike, so it scales luma and both colour differences.
  // A 4x4 ordered dither keeps the dark ramp (about 16 luma steps, 3 chroma steps) from banding.
  for (let row = 0; row < height; row++) {
    const { luma } = gradient(row + 0.5);
    for (let col = 0; col < width; col++) {
      const dither = (BAYER[(row & 3) * 4 + (col & 3)]! + 0.5) / 16 - 0.5;
      image[row * width + col] = clamp(
        16 + (219 * luma * shade(col + 0.5, row + 0.5)) / 255 + dither,
      );
    }
  }
  const chromaPlane = chromaWidth * chromaHeight;
  for (let row = 0; row < chromaHeight; row++) {
    const { cb, cr } = gradient(2 * row + 1);
    for (let col = 0; col < chromaWidth; col++) {
      const factor = (224 * shade(2 * col + 1, 2 * row + 1)) / 255;
      const dither = (BAYER[(row & 3) * 4 + (col & 3)]! + 0.5) / 16 - 0.5;
      image[lumaSize + row * chromaWidth + col] = clamp(128 + cb * factor + dither);
      image[lumaSize + chromaPlane + row * chromaWidth + col] = clamp(128 + cr * factor - dither);
    }
  }
  return (_context, out) => {
    image.copy(out);
  };
}
