import { describe, expect, it } from 'vitest';
import { CameraBuffer } from '../src/media/camera-buffer.js';

const pcm = 6400; // one 30 fps tick, 48 kHz stereo
const video = (n: number) => Buffer.from([n & 255]);
const audio = (n: number) => Buffer.alloc(pcm, n & 255);

function feed(buffer: CameraBuffer, first: number, count: number) {
  for (let i = first; i < first + count; i++) {
    buffer.pushVideo(video(i));
    buffer.pushAudio(audio(i));
  }
}

describe('camera playout at 30 fps', () => {
  it('preserves every frame and its sound through an hour of irregular 33–2000 ms batches', () => {
    const buffer = new CameraBuffer(30);
    const batches = [1, 2, 5, 1, 3, 9, 12, 4, 15, 1, 6, 11, 18, 24, 27, 30, 38, 45, 54, 60];
    let sent = 0;
    let batch = 0;
    let release = 0;
    let latestRepeats = 0;
    for (let tick = 0; tick < 30 * 3600; tick++) {
      // Hold back already captured pictures, then release them together on the last tick.
      if (tick === release) {
        feed(buffer, sent, tick + 1 - sent);
        sent = tick + 1;
        release += tick < 60 ? 1 : batches[batch++ % batches.length]!;
      } else latestRepeats++;
      const actual = buffer.take();
      if (tick < 60) {
        expect(actual).toBeNull();
      } else {
        const expected = (tick - 60) & 255;
        if (actual?.frame[0] !== expected || !actual.audio.equals(audio(expected))) {
          throw new Error(`Media discontinuity on tick ${tick}`);
        }
      }
    }
    expect(latestRepeats).toBeGreaterThan(80_000);
    expect(buffer.stats).toMatchObject({
      repeated: 0,
      skipped: 0,
      audioShort: 0,
      startupTrimmed: 0,
    });
  });

  it('replays measured holds and jumps as decoder bursts without losing intermediate pictures', () => {
    // Last available source index on successive output ticks, inferred by matching the
    // Dec 11 YouTube replay to phone frames. Delivery within each tick is unknown.
    const traces = [
      [1, 3, 3, 3, 3, 3, 3, 3, 3, 4, 4, 8, 12, 15, 16, 18],
      [1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 4, 11, 13, 16, 16],
      [1, 2, 2, 2, 2, 2, 2, 3, 3, 3, 3, 5, 9, 15, 16, 16],
      [1, 4, 4, 4, 7, 7, 8, 9, 10, 11, 12, 14, 14, 15, 15, 17],
      [1, 2, 2, 2, 2, 2, 2, 2, 2, 4, 9, 10, 14, 16, 17, 17],
      [1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3, 7, 10, 12, 16],
    ];
    for (const trace of traces) {
      const buffer = new CameraBuffer(30);
      feed(buffer, 0, 60);
      expect(buffer.take()).toBeNull();
      let sent = 0;
      for (const [i, latest] of trace.entries()) {
        feed(buffer, 60 + sent, latest - sent);
        sent = latest;
        expect(buffer.take()?.frame[0]).toBe(i);
      }
      for (let i = 0; i < 60; i++) {
        feed(buffer, 60 + sent + i, 1);
        expect(buffer.take()?.frame[0]).toBe(i + 16);
      }
      expect(buffer.stats).toMatchObject({ repeated: 0, skipped: 0 });
    }
  });

  it('starts after FFmpeg has flushed its probe backlog across several ticks', () => {
    const buffer = new CameraBuffer(30);
    // Measured cumulative frame counts on FFmpeg 7.1 at 1080p30.
    feed(buffer, 0, 7);
    expect(buffer.take()).toBeNull();
    feed(buffer, 7, 12);
    expect(buffer.take()).toBeNull();
    feed(buffer, 19, 8);
    expect(buffer.take()).toBeNull();
    feed(buffer, 27, 1);
    expect(buffer.take()).toBeNull();
    feed(buffer, 28, 14);
    expect(buffer.take()).toBeNull();
    // Another second of queued media for the longer reserve.
    feed(buffer, 42, 30);
    expect(buffer.take()).toBeNull();
    feed(buffer, 72, 1);
    expect(buffer.take()?.frame[0]).toBe(12);
    expect(buffer.stats).toMatchObject({ buffered: 60, skipped: 0, startupTrimmed: 12 });
  });

  it('keeps matching PCM through a 1.75 s gap when the audio pipe trails video by ten ticks', () => {
    const buffer = new CameraBuffer(30);
    for (let i = 0; i < 70; i++) {
      buffer.pushVideo(video(i));
      if (i >= 10) buffer.pushAudio(audio(i - 10));
      if (i < 69) expect(buffer.take()).toBeNull();
    }
    for (let i = 0; i < 54; i++) {
      const media = buffer.take()!;
      expect(media.frame[0]).toBe(i);
      expect(media.audio.equals(audio(i))).toBe(true);
    }
    expect(buffer.stats.audioShort).toBe(0);
  });

  it('never blocks video indefinitely if sound stops during startup', () => {
    const buffer = new CameraBuffer(30);
    buffer.pushAudio(audio(1));
    for (let i = 1; i <= 61; i++) buffer.pushVideo(video(i));
    for (let i = 0; i < 15; i++) expect(buffer.take()).toBeNull();
    expect(buffer.take()?.audio.equals(audio(1))).toBe(true);
    const second = buffer.take()!;
    expect(second.frame[0]).toBe(2);
    expect(second.audio.equals(audio(0))).toBe(true);
  });

  it('bounds latency and reuses frame storage during startup and sustained overflow', () => {
    const buffer = new CameraBuffer(30);
    let spare: Buffer = video(0);
    const allocated = new Set<Buffer>([spare]);
    for (let i = 0; i < 1000; i++) {
      spare[0] = i;
      spare = buffer.pushVideo(spare);
      allocated.add(spare);
      if (i === 99) {
        expect(buffer.take()).toBeNull();
        expect(buffer.take()?.frame[0]).toBe(39);
      }
    }
    expect(allocated.size).toBe(78);
    expect(buffer.stats).toMatchObject({ buffered: 76, startupTrimmed: 39, skipped: 884 });
    buffer.pushAudio(Buffer.concat(Array.from({ length: 1000 }, (_, i) => audio(i))));
    for (let i = 924; i < 1000; i++) {
      const out = buffer.take()!;
      expect(out.frame[0]).toBe(i & 255);
      expect(out.audio.equals(audio(i))).toBe(true);
    }
  });

  it('holds with silence beyond the reserve and resumes on the next matching pair', () => {
    const buffer = new CameraBuffer(30);
    feed(buffer, 1, 61);
    expect(buffer.take()).toBeNull();
    for (let i = 1; i <= 61; i++) expect(buffer.take()?.frame[0]).toBe(i);
    buffer.pushAudio(audio(62));
    for (let i = 0; i < 4; i++) {
      const out = buffer.take()!;
      expect(out.frame[0]).toBe(61);
      expect(out.audio.equals(audio(0))).toBe(true);
    }
    buffer.pushVideo(video(62));
    expect(buffer.take()?.audio.equals(audio(62))).toBe(true);
    expect(buffer.stats.repeated).toBe(4);
  });

  it('assembles partial PCM samples, pads missing sound and discards late samples', () => {
    const buffer = new CameraBuffer(30);
    for (let i = 0; i < 61; i++) buffer.pushVideo(video(i));
    expect(buffer.take()).toBeNull();
    buffer.pushAudio(Buffer.from([1, 2, 3]));
    buffer.pushAudio(Buffer.from([4, 5, 6, 7]));
    const out = buffer.take()!;
    expect([...out.audio.subarray(0, 8)]).toEqual([1, 2, 3, 4, 0, 0, 0, 0]);
    buffer.pushAudio(Buffer.alloc(pcm - 7, 8));
    buffer.pushAudio(audio(9));
    expect(buffer.take()?.audio.equals(audio(9))).toBe(true);
    expect(buffer.stats.audioShort).toBe(1);
  });
});
