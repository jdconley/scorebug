import { describe, expect, it } from 'vitest';
import { deadTimeBackground } from '../src/media/dead-time.js';
import { inkFrame } from '../src/screensaver/source.js';

const size = { width: 64, height: 36, fps: 30 };
const bytes = size.width * size.height * 1.5;
const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));

describe('deadTimeBackground', () => {
  it('fills a full yuv420p frame at once, starting each period from ink', async () => {
    const background = deadTimeBackground(size);
    const out = Buffer.alloc(bytes, 0xff);
    background({ ...size, frame: 0, overlay: null }, out);
    expect(new Uint8Array(out)).toEqual(inkFrame(size));

    // The screensaver fades in as the render threads catch up; it never blocks the caller.
    let frame = 1;
    for (; frame < 300 && new Uint8Array(out).every((v, i) => v === inkFrame(size)[i]); frame++) {
      await wait(20);
      background({ ...size, frame, overlay: { x: 16, y: 24, width: 32, height: 8 } }, out);
    }
    expect(frame).toBeLessThan(300);
    for (let at = 0; at < size.width * size.height; at++) {
      expect(out[at]).toBeGreaterThanOrEqual(16);
      expect(out[at]).toBeLessThanOrEqual(235);
    }

    background({ ...size, frame: 0, overlay: null }, out);
    expect(new Uint8Array(out)).toEqual(inkFrame(size));
  }, 20_000);
});
