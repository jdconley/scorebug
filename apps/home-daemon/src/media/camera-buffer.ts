/** At 30 fps this covers 30 missing ticks, with six more slots for decoder bursts. */
export const CAMERA_DELAY_MS = 1000;
const HEADROOM_MS = 200;
const PCM_BYTES_PER_SECOND = 48_000 * 4; // stereo s16le

export function pcmFrameBytes(fps: number): number {
  return Math.round(48_000 / fps) * 4;
}

/**
 * The decoder normalizes both tracks to time zero. Raw pipes have no PTS, so video
 * frame n and the PCM interval starting at n / fps share an implicit media clock.
 * Only the compositor advances it, even when several frames arrive in one read.
 */
export class CameraBuffer {
  private readonly startDepth: number;
  private readonly capacity: number;
  private readonly maxBurstTicks: number;
  private readonly slots: Buffer[] = [];
  private readonly audio = Buffer.alloc(2 * PCM_BYTES_PER_SECOND);
  private readonly audioBytes: number;
  private audioEnd = 0;
  private received = 0;
  private next = 0;
  private playing = false;
  private previousReceived = 0;
  private burstTicks = 0;
  private held: Buffer | null = null;
  private repeats = 0;
  private skipped = 0;
  private startupTrimmed = 0;
  private audioShort = 0;

  constructor(fps: number) {
    this.startDepth = 1 + Math.ceil((fps * CAMERA_DELAY_MS) / 1000);
    this.capacity = this.startDepth + Math.ceil((fps * HEADROOM_MS) / 1000);
    this.maxBurstTicks = Math.ceil(fps / 2);
    this.audioBytes = pcmFrameBytes(fps);
  }

  get stats() {
    return {
      buffered: this.received - this.next,
      repeated: this.repeats,
      skipped: this.skipped,
      startupTrimmed: this.startupTrimmed,
      audioShort: this.audioShort,
    };
  }

  get draining(): boolean {
    return this.playing && this.next < this.received;
  }

  /** A new decoder starts a new timeline. Keep allocated slots and lifetime counters. */
  reset(): void {
    this.received = this.audioEnd = 0;
    this.reprime();
  }

  /** Same decoder after a long silence: discard stale pictures but keep its media clock. */
  reprime(): void {
    this.next = this.previousReceived = this.received;
    this.burstTicks = 0;
    this.playing = false;
    this.held = null;
  }

  /** Exchange a complete frame for a free assembly buffer without copying pixels. */
  pushVideo(frame: Buffer): Buffer {
    if (this.received - this.next === this.capacity) {
      this.next++;
      if (this.playing) this.skipped++;
      else this.startupTrimmed++;
    }
    const slot = this.received++ % this.capacity;
    const spare = this.slots[slot] ?? Buffer.allocUnsafe(frame.length);
    this.slots[slot] = frame;
    return spare;
  }

  /** Index by absolute byte offset, including chunks ending in the middle of a sample. */
  pushAudio(chunk: Buffer): void {
    this.audioEnd += chunk.length;
    const data = chunk.subarray(-this.audio.length);
    const offset = (this.audioEnd - data.length) % this.audio.length;
    const copied = data.copy(this.audio, offset);
    if (copied < data.length) data.copy(this.audio, 0, copied);
  }

  /** One tick. The frame is borrowed until the next decoder write. */
  take(): { frame: Buffer; audio: Buffer } | null {
    const depth = this.received - this.next;
    if (!this.playing) {
      const arrivals = this.received - this.previousReceived;
      this.previousReceived = this.received;
      if (depth < this.startDepth) return null;
      // FFmpeg drains its probe backlog across multiple ticks. Picking an origin
      // mid-burst can overflow the queue on the very next tick. Wait for normal
      // pacing (allow one extra arrival at a tick boundary), for at most 500 ms.
      if (arrivals > 2 && this.burstTicks++ < this.maxBurstTicks) return null;
      this.startupTrimmed += depth - this.startDepth;
      this.next = this.received - this.startDepth;
      this.playing = true;
    }
    const audio = Buffer.alloc(this.audioBytes);
    if (depth === 0) {
      // Don't advance sound past a missing picture or replay the previous sound.
      this.repeats++;
      return { frame: this.held!, audio };
    }
    const index = this.next++;
    this.held = this.slots[index % this.capacity]!;
    const start = index * this.audioBytes;
    const from = Math.max(start, this.audioEnd - this.audio.length);
    const end = Math.min(start + this.audioBytes, this.audioEnd);
    // Leave silence for missing or overwritten samples. Late audio never slides forward.
    const first = Math.ceil(from / 4) * 4;
    const count = Math.max(0, Math.floor(end / 4) * 4 - first);
    if (count < audio.length) this.audioShort++;
    if (count > 0) {
      const at = first % this.audio.length;
      const copied = this.audio.copy(audio, first - start, at, at + count);
      if (copied < count) this.audio.copy(audio, first - start + copied, 0, count - copied);
    }
    return { frame: this.held, audio };
  }
}
