import type { ChildProcess, SpawnOptions } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';

/** A stand-in for an FFmpeg child: stdout and fd 3 are readable or writable as the caller sets up. */
export type FakeChild = EventEmitter & {
  pid: number;
  args: string[];
  stdin: Writable;
  stdout: PassThrough;
  stdio: [Writable, PassThrough, null, PassThrough | Writable];
  signals: NodeJS.Signals[];
  exitCode: number | null;
  signalCode: NodeJS.Signals | null;
  kill: (signal?: NodeJS.Signals) => boolean;
  exit: (code: number | null, signal?: NodeJS.Signals | null) => void;
};

/** A writable that accepts its first chunk and then never finishes writing, like a stuck pipe. */
export function stuckWritable(): Writable {
  return new Writable({ write: () => undefined });
}

let nextPid = 1000;

/** `spawn` replacement recording every child it starts; `kill` exits the child on the next tick. */
export function fakeSpawn(options: { stdin?: () => Writable; fd3?: 'read' | 'write' } = {}) {
  const children: FakeChild[] = [];
  const spawn = (_command: string, args: readonly string[], _options: SpawnOptions) => {
    const child = new EventEmitter() as FakeChild;
    child.pid = nextPid++;
    child.args = [...args];
    child.stdin = options.stdin?.() ?? new PassThrough().resume();
    child.stdout = new PassThrough();
    const fd3 = options.fd3 === 'write' ? new PassThrough().resume() : new PassThrough();
    child.stdio = [child.stdin, child.stdout, null, fd3];
    child.signals = [];
    child.exitCode = null;
    child.signalCode = null;
    child.exit = (code, signal = null) => {
      if (child.exitCode !== null || child.signalCode !== null) return;
      child.exitCode = code;
      child.signalCode = signal;
      child.emit('exit', code, signal);
    };
    child.kill = (signal = 'SIGTERM') => {
      child.signals.push(signal);
      process.nextTick(() => child.exit(null, signal));
      return true;
    };
    children.push(child);
    return child as unknown as ChildProcess;
  };
  return { spawn, children };
}
