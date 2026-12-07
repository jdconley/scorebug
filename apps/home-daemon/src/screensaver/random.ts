/**
 * Stateless, seeded randomness. Every screensaver frame is a pure function of
 * (seed, time), so values come from hashing integer coordinates rather than
 * from a generator whose state depends on how many frames came before.
 */

/** 32-bit integer hash of any number of integers (lowbias32 finalizer per word). */
export function hash(...values: number[]): number {
  let h = 0x9e3779b9;
  for (const value of values) {
    h = Math.imul(h ^ (value | 0), 0x85ebca6b);
    h ^= h >>> 15;
    h = Math.imul(h, 0x2c1b3c6d);
    h ^= h >>> 12;
    h = Math.imul(h, 0x297a2d39);
    h ^= h >>> 15;
  }
  return h >>> 0;
}

/** Uniform in [0, 1) from integer coordinates. */
export function random(...values: number[]): number {
  return hash(...values) / 4294967296;
}

/** Uniform in [min, max) from integer coordinates. */
export function range(min: number, max: number, ...values: number[]): number {
  return min + (max - min) * random(...values);
}

/** Integer in [0, count) from integer coordinates. */
export function pick(count: number, ...values: number[]): number {
  return Math.floor(random(...values) * count);
}

/** A sequential generator for one-off setup (layouts, paths), seeded from integers. */
export function generator(...values: number[]): () => number {
  let state = hash(...values);
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Any string (a team id, a date) as a 32-bit seed. */
export function seedFrom(text: string): number {
  let h = 0x811c9dc5;
  for (let index = 0; index < text.length; index++)
    h = Math.imul(h ^ text.charCodeAt(index), 0x01000193);
  return h >>> 0;
}
