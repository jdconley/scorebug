import type { StreamContainer } from './media-adapters.js';
import { CONTAINER_TIMEOUT_MS } from './team-stream.js';

type Exports = Record<string, (options: { props: unknown }) => Fetcher>;

/** What `durableContainer` uses of the object's state: its container, exports and alarm. */
export type ContainerHost = {
  container?: Container;
  exports?: unknown;
  waitUntil(promise: Promise<unknown>): void;
  storage: { setAlarm(at: number): Promise<void> | void };
};

const SIGTERM = 15;
/** The worker closes its output (about 2 s to flush, 2 s more before FFmpeg is killed). */
export const STOP_GRACE_MS = 6000;
const POLL_MS = 100;

/**
 * The object's own container (`containers` in wrangler.jsonc), if the runtime has one. An
 * owner's End stream (or the sweep) stops it on purpose: SIGTERM, then destroy if it is still
 * running after `graceMs`. That exit logs `team_stream_stopped`; any other exit is a crash,
 * logged as `container_exited`, and brings the alarm forward to restart it.
 */
export function durableContainer(
  host: ContainerHost,
  team: () => string | null,
  graceMs = STOP_GRACE_MS,
): StreamContainer | null {
  const container = host.container;
  if (!container) return null;
  let stopping = false;
  return {
    get running() {
      return container.running;
    },
    async start(env, options) {
      const exports = host.exports as Exports;
      const image = container.images.base;
      if (!image) throw new Error('container_image_missing');
      // The only intercept: the container's control API. Stream (RTMPS) is direct, and
      // nothing in the container holds a credential for the team object.
      await container.interceptOutboundHttp(
        'api.internal',
        exports.WorkerApi!({ props: { teamId: team() } }),
      );
      stopping = false;
      const instance = options?.instance ?? 'standard-4';
      container.start({ image, instance, enableInternet: true, env });
      await container.setInactivityTimeout(CONTAINER_TIMEOUT_MS);
      const exited = container.monitor().then(
        () => {
          if (stopping) console.log('team_stream_stopped');
          else console.warn('container_exited', 'exit code: 0');
        },
        (error: unknown) => {
          if (stopping) console.log('team_stream_stopped', String(error));
          else console.warn('container_exited', String(error));
        },
      );
      host.waitUntil(
        exited.then(async () => {
          // A crash is restarted by the next alarm; bring it forward.
          if (!stopping) await host.storage.setAlarm(Date.now() + 1000);
        }),
      );
    },
    async stop() {
      if (!container.running) return;
      stopping = true;
      container.signal(SIGTERM);
      // Watch `running` rather than a monitor: this object may not have started it (it was
      // evicted and came back while the container ran).
      const deadline = Date.now() + graceMs;
      while (container.running && Date.now() < deadline)
        await new Promise((resolve) => setTimeout(resolve, POLL_MS));
      if (container.running) {
        console.warn('container_stop_timeout');
        await container.destroy();
      }
    },
    renew: (timeoutMs) => container.setInactivityTimeout(timeoutMs),
  };
}
