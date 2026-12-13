import { afterEach, expect, it, vi } from 'vitest';
import { durableContainer, type ContainerHost } from '../src/worker/durable-container.js';

afterEach(() => {
  vi.restoreAllMocks();
});

/** A container whose worker exits on SIGTERM (or ignores it), or crashes. */
class FakeRuntimeContainer {
  running = false;
  readonly signals: number[] = [];
  readonly startCalls: Record<string, unknown>[] = [];
  destroys = 0;
  exitOnSigterm = true;
  private exit?: { resolve: () => void; reject: (error: Error) => void };
  readonly images = { base: 'scorebug/worker:test' };
  start(options: Record<string, unknown>) {
    this.startCalls.push(options);
    this.running = true;
  }
  monitor(): Promise<void> {
    return new Promise((resolve, reject) => {
      this.exit = { resolve, reject };
    });
  }
  signal(signo: number) {
    this.signals.push(signo);
    if (signo === 15 && this.exitOnSigterm) setTimeout(() => this.exitWith(0), 20);
  }
  async destroy() {
    this.destroys++;
    this.exitWith(137);
  }
  exitWith(code: number) {
    this.running = false;
    if (code === 0) this.exit?.resolve();
    else this.exit?.reject(new Error(`Container exited with unexpected exit code: ${code}`));
  }
  async interceptOutboundHttp() {}
  async setInactivityTimeout() {}
}

function host(container: FakeRuntimeContainer) {
  const waits: Promise<unknown>[] = [];
  const alarms: number[] = [];
  const value: ContainerHost = {
    container: container as unknown as Container,
    exports: { WorkerApi: () => ({}) as Fetcher },
    waitUntil: (promise) => void waits.push(promise),
    storage: { setAlarm: (at) => void alarms.push(at) },
  };
  return { value, waits, alarms };
}

it('End stream stops the container with SIGTERM and logs it as stopped, not a crash', async () => {
  const container = new FakeRuntimeContainer();
  const { value, waits, alarms } = host(container);
  const log = vi.spyOn(console, 'log');
  const warn = vi.spyOn(console, 'warn');
  const stream = durableContainer(value, () => 'team-1')!;
  await stream.start({});
  expect(stream.running).toBe(true);
  await stream.stop();
  await Promise.all(waits);
  expect(container.signals).toEqual([15]);
  expect(container.destroys).toBe(0);
  expect(stream.running).toBe(false);
  expect(log).toHaveBeenCalledWith('team_stream_stopped');
  expect(warn).not.toHaveBeenCalled();
  expect(alarms).toEqual([]);
});

it('a worker that ignores SIGTERM is destroyed after the grace period, still as a stop', async () => {
  const container = new FakeRuntimeContainer();
  container.exitOnSigterm = false;
  const { value, waits, alarms } = host(container);
  const log = vi.spyOn(console, 'log');
  const warn = vi.spyOn(console, 'warn');
  const stream = durableContainer(value, () => 'team-1', 200)!;
  await stream.start({});
  await stream.stop();
  await Promise.all(waits);
  expect(container.destroys).toBe(1);
  expect(warn).toHaveBeenCalledWith('container_stop_timeout');
  expect(warn).not.toHaveBeenCalledWith('container_exited', expect.anything());
  expect(log).toHaveBeenCalledWith('team_stream_stopped', expect.stringContaining('137'));
  expect(alarms).toEqual([]);
});

it('a crash is logged as one and brings the alarm forward', async () => {
  const container = new FakeRuntimeContainer();
  const { value, waits, alarms } = host(container);
  const log = vi.spyOn(console, 'log');
  const warn = vi.spyOn(console, 'warn');
  const stream = durableContainer(value, () => 'team-1')!;
  await stream.start({});
  container.exitWith(137);
  await Promise.all(waits);
  expect(warn).toHaveBeenCalledWith('container_exited', expect.stringContaining('137'));
  expect(log).not.toHaveBeenCalledWith('team_stream_stopped', expect.anything());
  expect(alarms).toHaveLength(1);
  // Stopping a container that already exited does nothing.
  await stream.stop();
  expect(container.signals).toEqual([]);
});

it('threads the requested container instance size and defaults to standard-4', async () => {
  const container = new FakeRuntimeContainer();
  const { value, waits } = host(container);
  const stream = durableContainer(value, () => 'team-1')!;
  await stream.start({ VIDEO_PROFILE: '720p30' }, { instance: 'standard-3' });
  expect(container.startCalls[0]).toMatchObject({
    instance: 'standard-3',
    env: { VIDEO_PROFILE: '720p30' },
  });
  await stream.stop();
  await Promise.all(waits);

  await stream.start({ VIDEO_PROFILE: '1080p30' });
  expect(container.startCalls[1]).toMatchObject({
    instance: 'standard-4',
    env: { VIDEO_PROFILE: '1080p30' },
  });
  await stream.stop();
  await Promise.all(waits);
});
