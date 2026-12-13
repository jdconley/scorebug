import { randomInt } from 'node:crypto';
import { Worker } from 'node:worker_threads';
import type { PixelRect } from '../scorebug/layout.js';
import { INK } from './color.js';
import type { FrameSettings } from './frames.js';
import type { RenderRequest, RenderResult } from './worker.js';
import { yuv420pBytes } from './yuv.js';

/**
 * The compositor-facing side of the screensaver. Each call hands back the
 * frame due now, already painted by render threads a few frames ahead, so the
 * caller pays one memcpy. It never waits: if a frame isn't ready the newest
 * earlier one is shown again, and before anything is ready the frame is ink
 * (which is where every period's fade-in starts anyway).
 *
 * The threads start on the first call and stop after a few seconds without
 * one, so a stream showing its camera holds no render threads.
 */
export type ScreensaverSourceOptions = FrameSettings & {
  /** Render threads; frames are split round-robin. */
  threads?: number;
  /** Rendered steps requested ahead of the one being shown. */
  lookahead?: number;
  /** Screensaver paint rate (fps); intermediate output frames repeat the last YUV frame. */
  renderFps?: number;
  /** Seed for each new dead-time period. */
  seed?: () => number;
  /** Stop the threads after this long without a call. */
  idleMs?: number;
};

export type ScreensaverStats = {
  /** Frames copied out exactly on time. */
  shown: number;
  /** Frames that repeated an earlier one (or ink) because the due frame wasn't ready. */
  late: number;
  /** Slowest render of a single frame, in milliseconds. */
  slowest: number;
};

const LOOKAHEAD = 4;
const THREADS = 1;
const RENDER_FPS = 6;
const IDLE_MS = 5000;

/** A full yuv420p frame of the ink the fades begin and end on. */
export function inkFrame(size: { width: number; height: number }): Uint8Array {
  const frame = new Uint8Array(yuv420pBytes(size));
  const [r, g, b] = INK;
  const luma = size.width * size.height;
  frame.fill((47 * r + 157 * g + 16 * b + 4096 + 128) >> 8, 0, luma);
  frame.fill((-26 * r - 86 * g + 112 * b + 32768 + 128) >> 8, luma, luma + luma / 4);
  frame.fill((112 * r - 102 * g - 10 * b + 32768 + 128) >> 8, luma + luma / 4);
  return frame;
}

const sameRect = (a: PixelRect | null, b: PixelRect | null) =>
  a === b ||
  (!!a && !!b && a.x === b.x && a.y === b.y && a.width === b.width && a.height === b.height);

/** Render threads and the frames they have painted for the current period. */
type Crew = {
  workers: Worker[];
  free: ArrayBuffer[];
  ready: Map<number, ArrayBuffer>;
  held: { frame: number; buffer: ArrayBuffer } | undefined;
  seed: number;
  requested: number;
  showing: number;
};

export class ScreensaverSource {
  readonly bytes: number;
  /** Output frames per rendered screensaver frame (e.g. 5 for 6 fps at 30 fps output). */
  readonly step: number;
  readonly stats: ScreensaverStats = { shown: 0, late: 0, slowest: 0 };
  private readonly settings: FrameSettings;
  private readonly threads: number;
  private readonly lookahead: number;
  private readonly nextSeed: () => number;
  private readonly ink: Uint8Array;
  private readonly idle: NodeJS.Timeout;
  private crew: Crew | undefined;
  private overlay: PixelRect | null = null;
  private lastServed:
    { seed: number; frame: number | null; buffer: ArrayBuffer | null } | undefined;
  private closed = false;

  constructor(options: ScreensaverSourceOptions) {
    const renderFps = options.renderFps ?? RENDER_FPS;
    if (!(renderFps > 0)) throw new RangeError('screensaver_render_fps');
    this.bytes = yuv420pBytes(options.output);
    this.step = Math.max(1, Math.round(options.fps / renderFps));
    this.ink = inkFrame(options.output);
    this.threads = options.threads ?? THREADS;
    this.lookahead = options.lookahead ?? LOOKAHEAD;
    this.nextSeed = options.seed ?? (() => randomInt(0, 2 ** 31));
    this.settings = {
      output: options.output,
      fps: options.fps,
      ...(options.riffs ? { riffs: [...options.riffs] } : {}),
    };
    this.idle = setTimeout(() => this.rest(), options.idleMs ?? IDLE_MS);
    this.idle.unref();
  }

  /** True while render threads are running. */
  get awake(): boolean {
    return !!this.crew;
  }

  /**
   * Copies frame `frame` of the current period into `out`. Frame 0 begins a
   * new period with a new seed. `overlay` is where the Next card or the
   * scorebug sits, to keep the art calm under it, or null.
   *
   * Returns `false` when `reuse` is true and the served picture is identical to
   * the previous call (leaving `out` untouched); returns `true` when `out` was
   * written.
   */
  fill(frame: number, overlay: PixelRect | null, out: Uint8Array, reuse = false): boolean {
    if (out.length < this.bytes) throw new RangeError('screensaver_frame_buffer');
    if (this.closed) {
      const unchanged = this.lastServed?.seed === -1 && this.lastServed.frame === null;
      this.lastServed = { seed: -1, frame: null, buffer: null };
      if (reuse && unchanged) return false;
      out.set(this.ink, 0);
      return true;
    }
    this.idle.refresh();
    const crew = (this.crew ??= this.wake());
    if (frame === 0 || !crew.seed) this.begin(crew);
    // Frames already painted for the old place are fine to show briefly; new requests carry the new one.
    if (!sameRect(overlay, this.overlay)) this.overlay = overlay ? { ...overlay } : null;
    const due = Math.floor(frame / this.step) * this.step;
    crew.showing = due;
    crew.requested = Math.max(crew.requested, due);

    // Newest cadence frame not after `due`; older ones go back to the pool.
    let best: number | undefined;
    for (const ready of crew.ready.keys())
      if (ready <= due && (best === undefined || ready > best)) best = ready;
    if (best !== undefined) {
      if (crew.held) crew.free.push(crew.held.buffer);
      crew.held = { frame: best, buffer: crew.ready.get(best)! };
      for (const [ready, buffer] of [...crew.ready])
        if (ready <= best) {
          crew.ready.delete(ready);
          if (ready !== best) crew.free.push(buffer);
        }
    }
    this.request(crew, due + this.lookahead * this.step);
    if (crew.held?.frame === due) this.stats.shown++;
    else this.stats.late++;

    const currentFrame = crew.held ? crew.held.frame : null;
    const currentBuffer = crew.held ? crew.held.buffer : null;
    const unchanged =
      this.lastServed !== undefined &&
      this.lastServed.seed === crew.seed &&
      this.lastServed.frame === currentFrame &&
      this.lastServed.buffer === currentBuffer;
    this.lastServed = { seed: crew.seed, frame: currentFrame, buffer: currentBuffer };
    if (reuse && unchanged) return false;
    if (crew.held) out.set(new Uint8Array(crew.held.buffer), 0);
    else out.set(this.ink, 0);
    return true;
  }

  close(): void {
    this.closed = true;
    clearTimeout(this.idle);
    this.rest();
  }

  private wake(): Crew {
    const crew: Crew = {
      workers: [],
      free: Array.from({ length: this.lookahead + 2 }, () => new ArrayBuffer(this.bytes)),
      ready: new Map(),
      held: undefined,
      seed: 0,
      requested: 0,
      showing: 0,
    };
    crew.workers = Array.from({ length: this.threads }, () => {
      const worker = spawnWorker(this.settings);
      worker.unref();
      worker.on('message', (result: RenderResult) => this.receive(crew, result));
      return worker;
    });
    return crew;
  }

  /** Stops the threads; the next call starts them again. */
  private rest() {
    const crew = this.crew;
    if (!crew) return;
    this.crew = undefined;
    this.lastServed = undefined;
    for (const worker of crew.workers) void worker.terminate();
  }

  private begin(crew: Crew) {
    crew.seed = this.nextSeed() || 1;
    for (const buffer of crew.ready.values()) crew.free.push(buffer);
    crew.ready.clear();
    if (crew.held) crew.free.push(crew.held.buffer);
    crew.held = undefined;
    crew.requested = 0;
    crew.showing = 0;
    this.lastServed = undefined;
  }

  /** Lends free buffers to the threads for every cadence frame up to `through`. */
  private request(crew: Crew, through: number) {
    while (crew.requested <= through && crew.free.length) {
      const frame = crew.requested;
      crew.requested += this.step;
      const request: RenderRequest = {
        seed: crew.seed,
        frame,
        overlay: this.overlay,
        buffer: crew.free.pop()!,
      };
      const slot = Math.floor(frame / this.step);
      crew.workers[slot % crew.workers.length]!.postMessage(request, [request.buffer]);
    }
  }

  private receive(crew: Crew, result: RenderResult) {
    if (this.crew !== crew) return;
    this.stats.slowest = Math.max(this.stats.slowest, result.spent);
    if (result.seed !== crew.seed || result.frame < (crew.held?.frame ?? 0)) {
      crew.free.push(result.buffer);
      this.request(crew, crew.showing + this.lookahead * this.step);
      return;
    }
    crew.ready.set(result.frame, result.buffer);
  }
}

/**
 * The compiled worker in production; the TypeScript source (through tsx) under tests and scripts.
 * Its flags are set here rather than inherited, which could be anything (`--input-type`, say).
 */
function spawnWorker(settings: FrameSettings): Worker {
  const fromSource = import.meta.url.endsWith('.ts');
  return new Worker(new URL(fromSource ? './worker.ts' : './worker.js', import.meta.url), {
    workerData: settings,
    execArgv: fromSource ? ['--import', 'tsx'] : [],
  });
}
