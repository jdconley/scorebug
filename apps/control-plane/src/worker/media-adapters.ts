import type { Env } from './env.js';
import { realStream, type StreamApi } from './stream.js';
import { realYouTube, type YouTubeApi } from './youtube.js';

export type ContainerInstance = 'standard-2' | 'standard-3' | 'standard-4';
export type ContainerStartOptions = { instance?: ContainerInstance };

/** The team stream's container, behind an interface so tests need no Docker. */
export interface StreamContainer {
  readonly running: boolean;
  /** Registers the api.internal intercept and starts the worker with `env`. */
  start(env: Record<string, string>, options?: ContainerStartOptions): Promise<void>;
  /** Stops it on purpose: SIGTERM so the worker ends its output cleanly, then destroy. */
  stop(): Promise<void>;
  /** Without a renewal the platform stops the container after this long. */
  renew(timeoutMs: number): Promise<void>;
}

export type MediaAdapters = {
  youtube: YouTubeApi;
  stream: StreamApi;
  /** Null when the runtime has no container; then a stream cannot start. */
  container?: (ctx: DurableObjectState, teamId: () => string | null) => StreamContainer | null;
};

let override: ((env: Env) => MediaAdapters) | undefined;

/** Tests only: replace every adapter (Worker and team objects run in one isolate there). */
export function setMediaAdaptersForTests(factory: ((env: Env) => MediaAdapters) | undefined) {
  override = factory;
}

export function mediaAdapters(env: Env): MediaAdapters {
  return override ? override(env) : { youtube: realYouTube(env), stream: realStream(env) };
}
