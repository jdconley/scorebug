import type { Readable } from 'node:stream';
import type { Logger } from '../logger.js';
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
    ...['-rw_timeout', '4000000'],
    ...['-probesize', '2000000', '-analyzeduration', '2500000'],
    ...['-i', url],
    ...['-map', '0:v:0', '-vf'],
    `scale=${width}:${height}:force_original_aspect_ratio=decrease:out_color_matrix=bt709:out_range=tv,` +
      `pad=${width}:${height}:(ow-iw)/2:(oh-ih)/2,fps=${fps},format=yuv420p`,
    ...['-f', 'rawvideo', 'pipe:1'],
    ...['-map', '0:a:0', '-ac', '2', '-ar', '48000', '-f', 's16le', 'pipe:3'],
  ];
}

/** 48 kHz, 2 channels, 2 bytes per sample. */
const BYTES_PER_SECOND = 48_000 * 4;
/** Sound held for the compositor; older sound is dropped. */
const AUDIO_CAPACITY = BYTES_PER_SECOND / 2;
/**
 * Video is always the latest frame, so sound must not lag behind it: when the buffer never drops
 * below this level for a whole window of takes (2 s at 30 fps), the excess is dropped. This undoes
 * a decoder's start-up burst and clock drift without cutting into ordinary network jitter.
 */
const AUDIO_TARGET = BYTES_PER_SECOND / 10;
const AUDIO_WINDOW_TAKES = 60;
const FRAME_FRESH_MS = 1000;
const RESTART_MS = 1000;
const URL_CHECK_MS = 250;

/**
 * Pulls the team's camera through a decoder FFmpeg. The URL is always given while the stream is
 * on, even with no phone publishing, so failures and silence just mean "absent": the decoder is
 * restarted 1 s after it exits (and at once when the URL changes), and the compositor never waits.
 */
export class CameraSource {
  private readonly url: () => string | null;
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
  private watch: ReturnType<typeof setInterval> | undefined;

  private assembling: Buffer;
  private filled = 0;
  private latest: Buffer;
  private hasFrame = false;
  private lastFrameAt = -Infinity;
  private decoded = 0;

  // Sound ring buffer, whole 4-byte samples only.
  private readonly ring = Buffer.alloc(AUDIO_CAPACITY);
  private ringStart = 0;
  private ringLength = 0;
  private readonly partial = Buffer.alloc(4);
  private partialLength = 0;
  private lowestLevel = Infinity;
  private takes = 0;

  constructor(options: {
    url: () => string | null;
    size: MediaSize;
    ffmpegPath?: string;
    spawn?: Spawn;
    now?: () => number;
    log?: Logger;
  }) {
    this.url = options.url;
    this.size = options.size;
    this.ffmpegPath = options.ffmpegPath ?? 'ffmpeg';
    this.spawn = options.spawn;
    this.now = options.now ?? (() => performance.now());
    this.log = options.log;
    this.frameBytes = (options.size.width * options.size.height * 3) / 2;
    this.assembling = Buffer.alloc(this.frameBytes);
    this.latest = Buffer.alloc(this.frameBytes);
  }

  /** True while a decoder is delivering frames (one within the last second). */
  get connected(): boolean {
    return this.latestFrame() !== null;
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
    const decoder = this.decoder;
    this.detach();
    this.decoderUrl = null;
    await decoder?.stop();
  }

  /** The newest whole frame (owned by the source; copy it before the next tick), or null. */
  latestFrame(): Buffer | null {
    if (!this.hasFrame || this.now() - this.lastFrameAt > FRAME_FRESH_MS) return null;
    return this.latest;
  }

  /**
   * `bytes` of camera sound (whole samples), padded with silence when not enough is buffered.
   * Call once per output frame.
   */
  takeAudio(bytes: number): Buffer {
    this.trimAudioLag();
    const out = Buffer.alloc(bytes);
    let count = Math.min(this.ringLength, bytes) & ~3;
    let written = 0;
    while (count > 0) {
      const run = Math.min(count, AUDIO_CAPACITY - this.ringStart);
      this.ring.copy(out, written, this.ringStart, this.ringStart + run);
      written += run;
      count -= run;
      this.ringStart = (this.ringStart + run) % AUDIO_CAPACITY;
      this.ringLength -= run;
    }
    this.lowestLevel = Math.min(this.lowestLevel, this.ringLength);
    return out;
  }

  private trimAudioLag(): void {
    if (++this.takes < AUDIO_WINDOW_TAKES) return;
    const excess = (this.lowestLevel - AUDIO_TARGET) & ~3;
    if (excess > 0 && excess <= this.ringLength) {
      this.ringStart = (this.ringStart + excess) % AUDIO_CAPACITY;
      this.ringLength -= excess;
    }
    this.takes = 0;
    this.lowestLevel = Infinity;
  }

  private checkUrl(): void {
    const url = this.url();
    if (url === this.decoderUrl) return;
    if (this.decoder) {
      const old = this.decoder;
      this.detach();
      void old.stop();
    }
    clearTimeout(this.retry);
    this.retry = undefined;
    this.launch();
  }

  private launch(): void {
    if (!this.running || this.decoder || this.retry) return;
    const url = this.url();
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
      if (this.decoder === decoder) this.onAudio(chunk);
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
      this.detach();
      if (!this.running) return;
      this.retry = setTimeout(() => {
        this.retry = undefined;
        this.launch();
      }, RESTART_MS);
    });
  }

  /** Forgets the current decoder; its late output and exit are ignored. */
  private detach(): void {
    this.decoder = undefined;
    this.resetMedia();
  }

  private resetMedia(): void {
    this.filled = 0;
    this.hasFrame = false;
    this.ringLength = 0;
    this.partialLength = 0;
    this.lowestLevel = Infinity;
    this.takes = 0;
  }

  /** Copies stdout into one reusable frame buffer; a full one becomes the latest frame. */
  private onVideo(chunk: Buffer): void {
    let offset = 0;
    while (offset < chunk.length) {
      const take = Math.min(this.frameBytes - this.filled, chunk.length - offset);
      chunk.copy(this.assembling, this.filled, offset, offset + take);
      this.filled += take;
      offset += take;
      if (this.filled === this.frameBytes) {
        [this.latest, this.assembling] = [this.assembling, this.latest];
        this.filled = 0;
        this.hasFrame = true;
        this.lastFrameAt = this.now();
        this.decoded++;
      }
    }
  }

  private onAudio(chunk: Buffer): void {
    let offset = 0;
    if (this.partialLength > 0) {
      const take = Math.min(4 - this.partialLength, chunk.length);
      chunk.copy(this.partial, this.partialLength, 0, take);
      this.partialLength += take;
      offset = take;
      if (this.partialLength < 4) return;
      this.partialLength = 0;
      this.pushAudio(this.partial);
    }
    const whole = (chunk.length - offset) & ~3;
    if (whole > 0) this.pushAudio(chunk.subarray(offset, offset + whole));
    offset += whole;
    this.partialLength = chunk.length - offset;
    chunk.copy(this.partial, 0, offset);
  }

  private pushAudio(samples: Buffer): void {
    let data = samples;
    if (data.length >= AUDIO_CAPACITY) {
      data = data.subarray(data.length - AUDIO_CAPACITY);
      this.ringStart = 0;
      this.ringLength = 0;
    }
    const overflow = this.ringLength + data.length - AUDIO_CAPACITY;
    if (overflow > 0) {
      this.ringStart = (this.ringStart + overflow) % AUDIO_CAPACITY;
      this.ringLength -= overflow;
    }
    let at = (this.ringStart + this.ringLength) % AUDIO_CAPACITY;
    let offset = 0;
    while (offset < data.length) {
      const run = Math.min(data.length - offset, AUDIO_CAPACITY - at);
      data.copy(this.ring, at, offset, offset + run);
      offset += run;
      at = (at + run) % AUDIO_CAPACITY;
    }
    this.ringLength += data.length;
  }
}
