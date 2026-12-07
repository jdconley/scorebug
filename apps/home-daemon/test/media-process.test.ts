import type { ChildProcess } from 'node:child_process';
import { describe, expect, it } from 'vitest';
import { startProcess } from '../src/media/process.js';
import { fakeSpawn } from './fake-ffmpeg.js';

describe('startProcess', () => {
  it('gives the reason when FFmpeg cannot be started', async () => {
    const process = startProcess('/nonexistent/scorebug-ffmpeg', [], ['ignore', 'pipe', 'pipe']);
    expect(await process.exited).toEqual({ code: null, signal: null });
    expect(process.done).toBe(true);
    expect(process.reason()).toMatch(/ENOENT/);
  });

  it('redacts URLs in a start failure', async () => {
    const { spawn, children } = fakeSpawn();
    const process = startProcess('ffmpeg', [], ['pipe', 'pipe', 'pipe'], spawn);
    (children[0] as unknown as ChildProcess).emit(
      'error',
      new Error('spawn failed for rtmps://live.example/live/secret-key'),
    );
    await process.exited;
    expect(process.reason()).toBe('spawn failed for <url>');
  });
});
