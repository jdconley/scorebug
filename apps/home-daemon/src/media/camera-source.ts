import type { Readable } from 'node:stream';
import type { Logger } from '../logger.js';
import { CAMERA_DELAY_MS, CameraBuffer } from './camera-buffer.js';
import { startProcess, type MediaProcess, type Spawn } from './process.js';

export type MediaSize = { width: number; height: number; fps: number };

/** FFmpeg arguments that decode the camera to raw yuv420p on stdout and s16le stereo on fd 3. */
export function buildDecoderArgs({
  url,
  width,
  height,
  fps,
}: { url: string } & MediaSize): string[] {
  return [
    ...['-hide_banner', '-nostdin', '-nostats', '-loglevel', 'error'],
    // Microseconds: a read that waits this long fails, so a silent camera costs a retry.
    ...['-rw_timeout', '8000000'],
    ...['-probesize', '2000000', '-analyzeduration', '2500000'],
    ...['-i', url],
    ...['-map', '0:v:0', '-vf'],
    `scale=${width}:${height}:force_original_aspect_ratio=decrease:out_color_matrix=bt709:out_range=tv,` +
      `pad=${width}:${height}:(ow-iw)/2:(oh-ih)/2,fps=${fps}:start_time=0,format=yuv420p`,
    ...['-f', 'rawvideo', 'pipe:1'],
    // Pad or trim to the same timeline as fps before discarding timestamps on the pipes.
    ...['-map', '0:a:0', '-af', 'aresample=48000:async=1:first_pts=0'],
    ...['-ac', '2', '-ar', '48000', '-f', 's16le', 'pipe:3'],
  ];
}

// Leave half a second after the reserve drains before discarding the timeline.
const FRAME_FRESH_MS = CAMERA_DELAY_MS + 500;
const MAX_HOLD_MS = 10_000;
const RESTART_MS = 1000;
/** Max backoff when no camera is publishing during dead time (between matches, camera hidden). */
const IDLE_RESTART_MAX_MS = 4000;
const URL_CHECK_MS = 250;

/**
 * Pulls the team's camera through a decoder FFmpeg. The URL is always given while the stream is
 * on, even with no phone publishing, so failures and silence just mean "absent": the decoder is
 * restarted after at least 1 s and any queued playout (at once when the URL changes).
 * The compositor never waits.
 */
export class CameraSource {
  private readonly url: () => string | null;
  private readonly active: () => boolean;
  private readonly size: MediaSize;
  private readonly ffmpegPath: string;
  private readonly spawn: Spawn | undefined;
  private readonly now: () => number;
  private readonly log: Logger | undefined;
  private readonly frameBytes: number;

  private running = false;
  private decoder: MediaProcess | undefined;
  /** The URL being decoded, or retried after the decoder exited. */
  private decoderUrl: string | null = null;
  private retry: ReturnType<typeof setTimeout> | undefined;
  private retryIdle = false;
  private emptyRetries = 0;
  private watch: ReturnType<typeof setInterval> | undefined;

  private assembling: Buffer;
  private filled = 0;
  private readonly buffer: CameraBuffer;
  private lastPlayedAt = -Infinity;
  private lastFrameAt = -Infinity;
  private decoded = 0;

  constructor(options: {
    url: () => string | null;
    size: MediaSize;
    /** Whether the camera is currently needed (match or showCamera); false allows retry backoff. */
    active?: () => boolean;
    ffmpegPath?: string;
    spawn?: Spawn;
    now?: () => number;
    log?: Logger;
  }) {
    this.url = options.url;
    this.active = options.active ?? (() => true);
    this.size = options.size;
    this.ffmpegPath = options.ffmpegPath ?? 'ffmpeg';
    this.spawn = options.spawn;
    this.now = options.now ?? (() => performance.now());
    this.log = options.log;
    this.frameBytes = (options.size.width * options.size.height * 3) / 2;
    this.assembling = Buffer.alloc(this.frameBytes);
    this.buffer = new CameraBuffer(this.size.fps);
  }

  /** True while a decoder is delivering frames (one within the freshness window). */
  get connected(): boolean {
    return (
      this.now() - this.lastFrameAt <= FRAME_FRESH_MS &&
      (this.decoder !== undefined || this.buffer.draining)
    );
  }

  get playoutStats() {
    return this.buffer.stats;
  }

  /** Frames decoded since start. */
  get frames(): number {
    return this.decoded;
  }

  start(): void {
    if (this.running) return;
    this.running = true;
    this.launch();
    this.watch = setInterval(() => this.checkUrl(), URL_CHECK_MS);
  }

  async stop(): Promise<void> {
    this.running = false;
    clearInterval(this.watch);
    clearTimeout(this.retry);
    this.retry = undefined;
    this.retryIdle = false;
    this.emptyRetries = 0;
    const decoder = this.decoder;
    this.detach();
    this.decoderUrl = null;
    await decoder?.stop();
  }

  /** Called exactly once per output tick, including when the scene hides the camera. */
  takeFrame() {
    if (!this.connected) return null;
    const queued = this.buffer.buffered;
    const media = this.buffer.take();
    if (media && queued > 0) this.lastPlayedAt = this.now();
    return media;
  }

  /** Match-only fallback. Repeats and failed retries cannot extend the hold. */
  holdFrame(): Buffer | null {
    if (this.now() - this.lastPlayedAt >= MAX_HOLD_MS) return null;
    return this.buffer.holdFrame();
  }

  private checkUrl(): void {
    const url = this.url();
    if (url !== this.decoderUrl) {
      const old = this.decoder;
      this.detach();
      void old?.stop();
      clearTimeout(this.retry);
      this.retry = undefined;
      this.retryIdle = false;
      this.emptyRetries = 0;
      this.launch();
      return;
    }
    // Wake immediately from a slow dead-time backoff when a match starts or showCamera turns on.
    if (this.retry && this.retryIdle && this.active()) {
      clearTimeout(this.retry);
      this.retry = undefined;
      this.retryIdle = false;
      this.emptyRetries = 0;
      this.launch();
    }
  }

  private launch(): void {
    if (!this.running || this.decoder || this.retry) return;
    const url = this.url();
    // A retry can fire before the URL watcher notices a source change.
    if (url !== this.decoderUrl) this.lastPlayedAt = -Infinity;
    this.decoderUrl = url;
    if (url === null) return;
    const decoder = startProcess(
      this.ffmpegPath,
      buildDecoderArgs({ url, ...this.size }),
      ['ignore', 'pipe', 'pipe', 'pipe'],
      this.spawn,
    );
    this.decoder = decoder;
    this.resetMedia();
    (decoder.child.stdout as Readable | null)?.on('data', (chunk: Buffer) => {
      if (this.decoder === decoder) this.onVideo(chunk);
    });
    (decoder.child.stdio[3] as Readable | null | undefined)?.on('data', (chunk: Buffer) => {
      if (this.decoder === decoder) this.buffer.pushAudio(chunk);
    });
    const framesAtStart = this.decoded;
    void decoder.exited.then((exit) => {
      if (this.decoder !== decoder) return;
      // With no phone publishing this repeats every few seconds all day: only a loss is news.
      const frames = this.decoded - framesAtStart;
      this.log?.[frames > 0 ? 'info' : 'debug']('camera_decoder_exited', {
        ...exit,
        frames,
        reason: decoder.reason(),
      });
      // Drain already primed frames before the retry. URL changes and stop still flush immediately.
      this.decoder = undefined;
      if (!this.running) return;
      if (frames > 0) this.emptyRetries = 0;
      else this.emptyRetries++;
      const isActive = this.active();
      const restartMs = isActive
        ? RESTART_MS
        : Math.min(IDLE_RESTART_MAX_MS, RESTART_MS * 2 ** Math.max(0, this.emptyRetries - 1));
      const drainMs = this.buffer.draining ? (1000 * this.buffer.buffered) / this.size.fps : 0;
      this.retryIdle = !isActive && restartMs > RESTART_MS;
      this.retry = setTimeout(
        () => {
          this.retry = undefined;
          this.retryIdle = false;
          this.launch();
        },
        Math.max(restartMs, drainMs),
      );
    });
  }

  /** Forgets the current decoder; its late output and exit are ignored. */
  private detach(): void {
    this.decoder = undefined;
    this.lastPlayedAt = -Infinity;
    this.resetMedia();
  }

  private resetMedia(): void {
    this.filled = 0;
    this.lastFrameAt = -Infinity;
    this.buffer.reset();
  }

  private onVideo(chunk: Buffer): void {
    let offset = 0;
    while (offset < chunk.length) {
      const take = Math.min(this.frameBytes - this.filled, chunk.length - offset);
      chunk.copy(this.assembling, this.filled, offset, offset + take);
      this.filled += take;
      offset += take;
      if (this.filled === this.frameBytes) {
        const now = this.now();
        if (now - this.lastFrameAt > FRAME_FRESH_MS) this.buffer.reprime();
        this.assembling = this.buffer.pushVideo(this.assembling);
        this.filled = 0;
        this.lastFrameAt = now;
        this.decoded++;
      }
    }
  }
}
