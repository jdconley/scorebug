/**
 * Holds each pushed value back by `delayMs` (the viewer-delay that keeps the scorebug in step
 * with a delayed camera). The first value is current at once; pushing a key already seen last
 * is a no-op, so a steady stream of identical state never restarts the clock.
 */
export class Delayed<T> {
  private readonly queue: { value: T; at: number }[] = [];
  private lastKey: string | undefined;

  constructor(
    private readonly delayMs: number,
    private readonly now: () => number,
  ) {}

  push(value: T, key: string): void {
    if (key === this.lastKey) return;
    this.lastKey = key;
    const at = this.queue.length === 0 ? this.now() : this.now() + this.delayMs;
    this.queue.push({ value, at });
  }

  current(): T | undefined {
    const time = this.now();
    while (this.queue.length > 1 && this.queue[1]!.at <= time) this.queue.shift();
    return this.queue[0]?.value;
  }
}
