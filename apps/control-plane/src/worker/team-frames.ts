/** A preview is wanted for this long after the last ask. */
export const PREVIEW_WINDOW_MS = 10_000;
/** A frame older than this is not served. */
export const FRAME_STALE_MS = 10_000;
export const MAX_FRAME_BYTES = 60_000;

type Fps = 1 | 2;

/**
 * The camera phone's latest preview JPEG and who is looking. Memory only, one frame: a
 * restarted object simply has none until the next upload.
 */
export class TeamFrames {
  private frame: { bytes: Uint8Array; seq: number; receivedAt: number } | null = null;
  private seq = 0;
  private readonly askedAt: Record<Fps, number | null> = { 1: null, 2: null };

  constructor(private readonly now: () => number) {}

  put(frame: { bytes: Uint8Array; deviceId: string; epoch: number }): void {
    this.frame = { bytes: frame.bytes, seq: ++this.seq, receivedAt: this.now() };
  }

  /** The frame, unless it is stale. Sequence numbers keep counting across `clear`. */
  latest(): { bytes: Uint8Array; seq: number; receivedAt: number } | null {
    return this.frame && this.now() - this.frame.receivedAt <= FRAME_STALE_MS ? this.frame : null;
  }

  ageMs(frame: { receivedAt: number }): number {
    return Math.max(0, this.now() - frame.receivedAt);
  }

  ask(fps: Fps): void {
    this.askedAt[fps] = this.now();
  }

  /** The highest rate asked for inside the window. */
  wanted(): { fps: Fps } | null {
    const now = this.now();
    for (const fps of [2, 1] as const) {
      const at = this.askedAt[fps];
      if (at !== null && now - at <= PREVIEW_WINDOW_MS) return { fps };
    }
    return null;
  }

  clear(): void {
    this.frame = null;
  }
}
