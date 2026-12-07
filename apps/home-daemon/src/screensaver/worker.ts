import { parentPort, workerData } from 'node:worker_threads';
import type { PixelRect } from '../scorebug/layout.js';
import { ScreensaverFrames, type FrameSettings } from './frames.js';

/**
 * A render thread: paints the frames the main thread asks for into the
 * buffers it lends, and hands them back. Frames are pure functions of
 * (seed, frame, overlay), so several threads can each paint every Nth frame.
 */
export type RenderRequest = {
  seed: number;
  frame: number;
  overlay: PixelRect | null;
  buffer: ArrayBuffer;
};
export type RenderResult = {
  seed: number;
  frame: number;
  buffer: ArrayBuffer;
  /** Milliseconds spent painting this frame. */
  spent: number;
};

const frames = new ScreensaverFrames(workerData as FrameSettings);
parentPort!.on('message', (request: RenderRequest) => {
  const began = performance.now();
  frames.draw(request.seed, request.frame, request.overlay, new Uint8Array(request.buffer));
  const result: RenderResult = {
    seed: request.seed,
    frame: request.frame,
    buffer: request.buffer,
    spent: performance.now() - began,
  };
  parentPort!.postMessage(result, [request.buffer]);
});
