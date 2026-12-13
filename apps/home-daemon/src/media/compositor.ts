import type { Logger } from '../logger.js';
import type { OverlaySize } from '../scorebug/layout.js';
import { pcmFrameBytes } from './camera-buffer.js';
import type { DeadTimeBackground } from './dead-time.js';
import { blend, type OverlayLayer } from './overlay-layer.js';
import type { FramePlan } from './scene.js';

/** What the compositor needs from the camera source. */
export type CompositorCamera = {
  holdFrame?(): Buffer | null;
  takeFrame(): { frame: Buffer; audio: Buffer } | null;
};

/** What the compositor needs from the encoder. */
export type CompositorEncoder = {
  write(frame: Buffer, audio: Buffer): void;
};

/** Runs `run` after `delayMs`; returns a cancel function. */
export type Schedule = (run: () => void, delayMs: number) => () => void;

const MAX_CATCH_UP = 5;

const defaultSchedule: Schedule = (run, delayMs) => {
  const timer = setTimeout(run, delayMs);
  return () => clearTimeout(timer);
};

/**
 * The output clock: builds every frame of the team stream (camera or dead-time background,
 * then the overlay layer) with its sound (camera or silence) and hands it to the encoder.
 * Frame k falls due `k / fps` seconds after start; each tick writes the frames due since the
 * last one, at most 5 at once (older ones are skipped after a stall).
 */
export class Compositor {
  private readonly size: OverlaySize;
  private readonly fps: number;
  private readonly camera: CompositorCamera;
  private readonly encoder: CompositorEncoder;
  private readonly background: DeadTimeBackground;
  private readonly plan: () => FramePlan;
  private readonly layer: () => OverlayLayer;
  private readonly now: () => number;
  private readonly schedule: Schedule;
  private readonly log: Logger | undefined;

  private readonly frame: Buffer;
  private readonly silence: Buffer;
  private running = false;
  private cancel: (() => void) | undefined;
  private startedAt = 0;
  private next = 0;
  /** Frames into the current dead-time period, or -1 while the camera is shown. */
  private deadFrame = -1;
  /** Overlay layer already blended onto `this.frame` during the current dead-time period. */
  private lastDeadLayer: OverlayLayer | undefined;
  private failing = false;
  private tickFailing = false;
  /** Frames handed to the encoder since start. */
  written = 0;
  /** Frames never written because the clock fell more than 5 frames behind. */
  skipped = 0;

  constructor(options: {
    size: OverlaySize;
    fps: number;
    camera: CompositorCamera;
    encoder: CompositorEncoder;
    background: DeadTimeBackground;
    plan: () => FramePlan;
    layer: () => OverlayLayer;
    now?: () => number;
    schedule?: Schedule;
    log?: Logger;
  }) {
    this.size = options.size;
    this.fps = options.fps;
    this.camera = options.camera;
    this.encoder = options.encoder;
    this.background = options.background;
    this.plan = options.plan;
    this.layer = options.layer;
    this.now = options.now ?? (() => performance.now());
    this.schedule = options.schedule ?? defaultSchedule;
    this.log = options.log;
    this.frame = Buffer.alloc((options.size.width * options.size.height * 3) / 2);
    this.silence = Buffer.alloc(pcmFrameBytes(options.fps));
  }

  start(): void {
    if (this.running) return;
    this.running = true;
    this.startedAt = this.now();
    this.next = 0;
    this.deadFrame = -1;
    this.lastDeadLayer = undefined;
    this.tick();
  }

  stop(): void {
    this.running = false;
    this.cancel?.();
    this.cancel = undefined;
  }

  private tick(): void {
    this.cancel = undefined;
    if (!this.running) return;
    try {
      const elapsed = this.now() - this.startedAt;
      const due = Math.floor((elapsed * this.fps) / 1000 + 1e-9) + 1;
      if (due - this.next > MAX_CATCH_UP) {
        this.skipped += due - MAX_CATCH_UP - this.next;
        this.next = due - MAX_CATCH_UP;
      }
      for (; this.next < due; this.next++) {
        try {
          this.compose();
          this.tickFailing = false;
        } catch (error) {
          // That frame is lost (the encoder refused it); the next one is still due on time.
          this.tickFailed(error);
        }
      }
    } catch (error) {
      this.tickFailed(error);
    } finally {
      // Nothing may stop the output clock.
      if (this.running) {
        const wait = this.startedAt + (this.next * 1000) / this.fps - this.now();
        this.cancel = this.schedule(() => this.tick(), Math.max(0, wait));
      }
    }
  }

  private tickFailed(error: unknown): void {
    if (!this.tickFailing) this.log?.error('compositor_tick_failed', { error: String(error) });
    this.tickFailing = true;
  }

  private compose(): void {
    const frame = this.frame;
    let audio = this.silence;
    try {
      const plan = this.plan();
      const layer = this.layer();
      const camera = this.camera.takeFrame();
      const live = plan.background === 'camera' ? camera : null;
      const picture =
        live?.frame ?? (plan.overlay.kind === 'scorebug' ? this.camera.holdFrame?.() : null);
      if (picture) {
        picture.copy(frame);
        this.deadFrame = -1;
        this.lastDeadLayer = undefined;
        if (live && plan.audio === 'camera') audio = live.audio;
        blend(frame, this.size, layer);
      } else {
        this.deadFrame++;
        const { width, height } = this.size;
        const overlay = layer.bounds;
        const reuse = this.deadFrame > 0 && this.lastDeadLayer === layer;
        const updated = this.background(
          { width, height, fps: this.fps, frame: this.deadFrame, overlay, reuse },
          frame,
        );
        if (updated !== false || !reuse) {
          blend(frame, this.size, layer);
        }
        this.lastDeadLayer = layer;
      }
      this.failing = false;
    } catch (error) {
      // A broken background or layer must not stop the output: send black until it recovers.
      if (!this.failing) this.log?.error('compositor_frame_failed', { error: String(error) });
      this.failing = true;
      this.lastDeadLayer = undefined;
      const luma = this.size.width * this.size.height;
      frame.fill(16, 0, luma);
      frame.fill(128, luma);
      audio = this.silence;
    }
    this.encoder.write(frame, audio);
    this.written++;
  }
}
