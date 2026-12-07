import type { PixelRect } from '../scorebug/layout.js';
import { ScreensaverSource } from '../screensaver/source.js';

export type DeadTimeContext = {
  width: number;
  height: number;
  fps: number;
  /** Frames since this dead-time period began (0 on its first frame). */
  frame: number;
  /** Where the overlay (Next card or scorebug) sits this frame, to keep the art calm under it. */
  overlay: PixelRect | null;
};

/** Fills `out` (width*height*3/2 bytes, yuv420p planar, BT.709 limited range) with one frame. */
export type DeadTimeBackground = (context: DeadTimeContext, out: Buffer) => void;

/**
 * The background drawn whenever the camera is not shown: between matches (unless "Show camera
 * between matches" is on) and whenever no camera is connected. It is the screensaver: riffs on
 * classic screensavers, a new one every few minutes, each period starting from ink with a new
 * seed.
 *
 * Contract: the compositor calls this once per stream with the output size, then calls the
 * returned function synchronously once per output frame while the camera is not shown. `frame`
 * is 0 on the first frame of each dead-time period and counts up. The function fills all of
 * `out` and never blocks: render threads paint ahead and the call copies the frame due.
 */
export function deadTimeBackground(size: {
  width: number;
  height: number;
  fps: number;
}): DeadTimeBackground {
  const source = new ScreensaverSource({
    output: { width: size.width, height: size.height },
    fps: size.fps,
  });
  return (context, out) => source.fill(context.frame, context.overlay, out);
}
