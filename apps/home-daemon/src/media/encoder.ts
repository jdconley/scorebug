import type { Readable, Writable } from 'node:stream';
import type { Logger } from '../logger.js';
import type { MediaSize } from './camera-source.js';
import { startProcess, type MediaProcess, type Spawn } from './process.js';

const rawInput = ['-probesize', '32', '-analyzeduration', '0'];

/** FFmpeg arguments that encode raw yuv420p (stdin) and s16le stereo (fd 3) to H.264/AAC FLV. */
export function buildEncoderArgs({
  publishUrl,
  width,
  height,
  fps,
  bitrateKbps,
}: { publishUrl: string; bitrateKbps: number } & MediaSize): string[] {
  return [
    ...['-hide_banner', '-nostats', '-loglevel', 'error'],
    ...['-progress', 'pipe:1', '-stats_period', '0.5'],
    // The raw inputs are fully described: without this FFmpeg 7 analyzes seconds of sound
    // before it starts, while the writer stops at a second queued, and never starts.
    ...rawInput,
    ...['-f', 'rawvideo', '-pix_fmt', 'yuv420p', '-s', `${width}x${height}`, '-r', `${fps}`],
    ...['-i', 'pipe:0'],
    ...rawInput,
    ...['-f', 's16le', '-ar', '48000', '-ac', '2', '-i', 'pipe:3'],
    ...['-map', '0:v:0', '-map', '1:a:0'],
    ...['-c:v', 'libx264', '-preset', 'veryfast', '-tune', 'zerolatency'],
    ...[
      '-b:v',
      `${bitrateKbps}k`,
      '-maxrate',
      `${bitrateKbps}k`,
      '-bufsize',
      `${2 * bitrateKbps}k`,
    ],
    ...['-g', `${2 * fps}`, '-pix_fmt', 'yuv420p'],
    ...['-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709'],
    ...['-color_range', 'tv'],
    ...['-c:a', 'aac', '-b:a', '128k', '-ar', '44100'],
    ...['-f', 'flv', publishUrl],
  ];
}

export type EncoderState = 'starting' | 'live' | 'retrying';

const RESTART_MS = 2000;
const STALL_MS = 15_000;
const WATCHDOG_MS = 1000;
/** Graceful end on stop: time to flush after the inputs close, before SIGTERM. */
const FLUSH_MS = 2000;
const POOL_SIZE = 4;

/**
 * The one output encoder of a team stream. It runs from stream start to end: camera and scene
 * changes never restart it; only its own exit (2 s later) or 15 s without progress do.
 */
export class Encoder {
  private readonly publishUrl: string;
  private readonly size: MediaSize;
  private readonly bitrateKbps: number;
  private readonly ffmpegPath: string;
  private readonly spawn: Spawn | undefined;
  private readonly now: () => number;
  private readonly log: Logger | undefined;
  private readonly frameBytes: number;

  private running = false;
  private encoder: MediaProcess | undefined;
  private restart: ReturnType<typeof setTimeout> | undefined;
  private watchdog: ReturnType<typeof setInterval> | undefined;
  private lastProgressAt = 0;
  private earlierFrames = 0;
  private currentFrames = 0;
  private readonly pool: Buffer[] = [];

  state: EncoderState = 'starting';
  /** Frames refused because the encoder was gone or a second of them was already queued. */
  dropped = 0;

  constructor(options: {
    publishUrl: string;
    size: MediaSize;
    bitrateKbps: number;
    ffmpegPath?: string;
    spawn?: Spawn;
    now?: () => number;
    log?: Logger;
  }) {
    this.publishUrl = options.publishUrl;
    this.size = options.size;
    this.bitrateKbps = options.bitrateKbps;
    this.ffmpegPath = options.ffmpegPath ?? 'ffmpeg';
    this.spawn = options.spawn;
    this.now = options.now ?? (() => performance.now());
    this.log = options.log;
    this.frameBytes = (options.size.width * options.size.height * 3) / 2;
  }

  /** Frames encoded since start, across restarts (from FFmpeg's progress reports). */
  get frames(): number {
    return this.earlierFrames + this.currentFrames;
  }

  get pid(): number | undefined {
    return this.encoder?.pid;
  }

  start(): void {
    if (this.running) return;
    this.running = true;
    this.launch();
    this.watchdog = setInterval(() => this.checkStall(), WATCHDOG_MS);
  }

  /** Closes the inputs so FFmpeg finishes the stream, then SIGTERM (SIGKILL 2 s later). */
  async stop(): Promise<void> {
    this.running = false;
    clearInterval(this.watchdog);
    clearTimeout(this.restart);
    const encoder = this.encoder;
    if (!encoder) return;
    if (!encoder.done) {
      (encoder.child.stdin as Writable | null)?.end();
      (encoder.child.stdio[3] as Writable | null | undefined)?.end();
      let timer: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([
        encoder.exited,
        new Promise((resolve) => (timer = setTimeout(resolve, FLUSH_MS))),
      ]);
      clearTimeout(timer);
    }
    await encoder.stop();
  }

  /**
   * Queues one frame (copied) and its sound (`audio` is handed over and must not be changed
   * afterwards). Drops both when the encoder is gone or more than a second is queued.
   */
  write(frame: Buffer, audio: Buffer): void {
    const encoder = this.encoder;
    const video = encoder?.child.stdin as Writable | null | undefined;
    const sound = encoder?.child.stdio[3] as Writable | null | undefined;
    if (
      !encoder ||
      encoder.done ||
      !video ||
      !sound ||
      !video.writable ||
      video.writableLength >= this.size.fps * this.frameBytes ||
      sound.writableLength >= this.size.fps * audio.length
    ) {
      this.dropped++;
      return;
    }
    const copy = this.pool.pop() ?? Buffer.allocUnsafe(frame.length);
    frame.copy(copy);
    video.write(copy, () => {
      if (this.pool.length < POOL_SIZE && copy.length === this.frameBytes) this.pool.push(copy);
    });
    sound.write(audio);
  }

  private launch(): void {
    const encoder = startProcess(
      this.ffmpegPath,
      buildEncoderArgs({
        publishUrl: this.publishUrl,
        bitrateKbps: this.bitrateKbps,
        ...this.size,
      }),
      ['pipe', 'pipe', 'pipe', 'pipe'],
      this.spawn,
    );
    this.encoder = encoder;
    this.state = 'starting';
    this.currentFrames = 0;
    this.lastProgressAt = this.now();
    const stdout = encoder.child.stdout as Readable | null;
    stdout?.setEncoding('utf8');
    let pending = '';
    stdout?.on('data', (text: string) => {
      const lines = (pending + text).split('\n');
      pending = lines.pop()!.slice(0, 200);
      for (const line of lines) this.onProgress(encoder, line);
    });
    void encoder.exited.then((exit) => {
      if (this.encoder !== encoder) return;
      // After stop() the exit is expected; only an encoder that dies on its own is news.
      if (this.running)
        this.log?.warn('encoder_exited', {
          ...exit,
          frames: this.currentFrames,
          reason: encoder.reason(),
        });
      this.earlierFrames += this.currentFrames;
      this.currentFrames = 0;
      if (!this.running) return;
      this.state = 'retrying';
      this.restart = setTimeout(() => {
        this.restart = undefined;
        if (this.running) this.launch();
      }, RESTART_MS);
    });
  }

  private onProgress(encoder: MediaProcess, line: string): void {
    if (this.encoder !== encoder || !line.startsWith('frame=')) return;
    const frames = Number(line.slice('frame='.length).trim());
    if (!Number.isSafeInteger(frames) || frames <= this.currentFrames) return;
    this.currentFrames = frames;
    this.lastProgressAt = this.now();
    this.state = 'live';
  }

  private checkStall(): void {
    const encoder = this.encoder;
    if (!encoder || encoder.done || this.now() - this.lastProgressAt <= STALL_MS) return;
    this.log?.warn('encoder_stalled', { frames: this.currentFrames });
    void encoder.stop();
  }
}
