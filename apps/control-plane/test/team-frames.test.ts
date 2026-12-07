import { expect, it } from 'vitest';
import { TeamFrames } from '../src/worker/team-frames.js';

function frames() {
  const clock = { now: 1_000_000 };
  return { clock, frames: new TeamFrames(() => clock.now) };
}
const jpeg = (n = 4) => new Uint8Array([0xff, 0xd8, ...new Array(n).fill(1), 0xff, 0xd9]);
const put = (f: TeamFrames) => f.put({ bytes: jpeg(), deviceId: 'phone-a', epoch: 1 });

it('wants nothing at first', () => {
  expect(frames().frames.wanted()).toBeNull();
});

it('wants the rate last asked, and the higher of two asks inside the window', () => {
  const { frames: f, clock } = frames();
  f.ask(1);
  expect(f.wanted()).toEqual({ fps: 1 });
  f.ask(2);
  expect(f.wanted()).toEqual({ fps: 2 });
  clock.now += 5_000;
  f.ask(1);
  expect(f.wanted()).toEqual({ fps: 2 });
});

it('stops wanting 10 s and 1 ms after the last ask', () => {
  const { frames: f, clock } = frames();
  f.ask(2);
  clock.now += 10_000;
  expect(f.wanted()).toEqual({ fps: 2 });
  clock.now += 1;
  expect(f.wanted()).toBeNull();
});

it('numbers frames from 1 and keeps the bytes and time received', () => {
  const { frames: f, clock } = frames();
  expect(f.latest()).toBeNull();
  put(f);
  expect(f.latest()).toMatchObject({ seq: 1, receivedAt: clock.now });
  expect([...f.latest()!.bytes]).toEqual([...jpeg()]);
  put(f);
  expect(f.latest()!.seq).toBe(2);
});

it('has no latest frame 10 001 ms after the put', () => {
  const { frames: f, clock } = frames();
  put(f);
  clock.now += 10_000;
  expect(f.latest()).not.toBeNull();
  clock.now += 1;
  expect(f.latest()).toBeNull();
});

it('clear empties it', () => {
  const { frames: f } = frames();
  put(f);
  f.clear();
  expect(f.latest()).toBeNull();
});
