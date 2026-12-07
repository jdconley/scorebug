import { spawn as nodeSpawn, type ChildProcess, type SpawnOptions } from 'node:child_process';

/** `child_process.spawn`, injectable for tests. */
export type Spawn = (
  command: string,
  args: readonly string[],
  options: SpawnOptions,
) => ChildProcess;

export type Exit = { code: number | null; signal: NodeJS.Signals | null };

export type MediaProcess = {
  readonly child: ChildProcess;
  readonly pid: number | undefined;
  /** Settles once, when the process exits or fails to start. */
  readonly exited: Promise<Exit>;
  /** Whether the process has exited. */
  readonly done: boolean;
  /** The last few stderr lines with every URL replaced, safe to log. */
  reason(): string | null;
  /** SIGTERM, then SIGKILL if it is still running 2 s later. Resolves on exit. */
  stop(): Promise<Exit>;
};

const KILL_AFTER_MS = 2000;
const URL = /[a-z][a-z0-9+.-]*:\/\/\S+/gi;

/** Replaces URLs (which carry stream keys) so FFmpeg's messages can be logged. */
export const redact = (line: string) => line.replace(URL, '<url>');

/**
 * Spawns FFmpeg. Never logs `args`: they hold stream keys. With `stdio[2] === 'pipe'`, keeps
 * only the last 4 lines of stderr, at most 200 characters each.
 */
export function startProcess(
  command: string,
  args: readonly string[],
  stdio: SpawnOptions['stdio'],
  spawn: Spawn = nodeSpawn,
): MediaProcess {
  const child = spawn(command, args, { stdio });
  const tail: string[] = [];
  let pending = '';
  child.stderr?.setEncoding('utf8');
  child.stderr?.on('data', (text: string) => {
    const lines = (pending + text).split('\n');
    pending = lines.pop()!.slice(0, 200);
    for (const line of lines) {
      if (!line.trim()) continue;
      tail.push(line.slice(0, 200));
      if (tail.length > 4) tail.shift();
    }
  });
  let done = false;
  let killTimer: ReturnType<typeof setTimeout> | undefined;
  const exited = new Promise<Exit>((resolve) => {
    const finish = (exit: Exit) => {
      if (done) return;
      done = true;
      clearTimeout(killTimer);
      resolve(exit);
    };
    child.once('exit', (code, signal) => finish({ code, signal }));
    // A spawn failure (ENOENT, EACCES) has no stderr: its message is the reason.
    child.once('error', (error: Error) => {
      tail.push(error.message.slice(0, 200));
      if (tail.length > 4) tail.shift();
      finish({ code: null, signal: null });
    });
  });
  // Pipes to a dead process raise EPIPE/ECONNRESET; exit handling covers it.
  for (const stream of child.stdio) stream?.on('error', () => undefined);
  return {
    child,
    get pid() {
      return child.pid;
    },
    exited,
    get done() {
      return done;
    },
    reason: () => (tail.length === 0 ? null : redact(tail.join(' | '))),
    stop: () => {
      if (!done && !killTimer) {
        child.kill('SIGTERM');
        killTimer = setTimeout(() => {
          if (!done) child.kill('SIGKILL');
        }, KILL_AFTER_MS);
      }
      return exited;
    },
  };
}
