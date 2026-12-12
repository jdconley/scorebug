import { spawn } from 'node:child_process';
import { createServer, type Server } from 'node:http';
import { fileURLToPath } from 'node:url';
import { expect, it } from 'vitest';

type Worker = {
  output: () => string;
  stop: () => void;
  exit: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;
};

/** Runs src/index.ts against `controlPlaneUrl` with the env the team object sets. */
async function withWorker(controlPlaneUrl: string, check: (worker: Worker) => Promise<void>) {
  const child = spawn(
    process.execPath,
    [
      '--import',
      import.meta.resolve('tsx'),
      fileURLToPath(new URL('../src/index.ts', import.meta.url)),
    ],
    {
      env: {
        ...process.env,
        CONTROL_PLANE_URL: controlPlaneUrl,
        HOME_TOKEN: 'local-startup-test-token',
        VIDEO_PROFILE: '360p30',
        SCORE_DELAY_MS: '5000',
        LOG_LEVEL: 'info',
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    },
  );
  let output = '';
  const append = (chunk: Buffer) => {
    output = (output + chunk.toString()).slice(-32768);
  };
  child.stdout.on('data', append);
  child.stderr.on('data', append);
  const exit = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
    (resolve, reject) => {
      child.once('error', reject);
      child.once('close', (code, signal) => resolve({ code, signal }));
    },
  );
  try {
    await check({ output: () => output, stop: () => child.kill('SIGTERM'), exit });
  } finally {
    child.kill('SIGKILL');
    await exit;
  }
}

it('polls the team stream at startup and exits cleanly on SIGTERM', async () => {
  const requests: string[] = [];
  const server: Server = createServer((request, response) => {
    requests.push(`${request.method} ${request.url} ${request.headers.authorization}`);
    response.writeHead(200, { 'content-type': 'application/json' });
    response.end(JSON.stringify({ state: null, serverTime: new Date().toISOString() }));
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as { port: number }).port;
  try {
    await withWorker(`http://127.0.0.1:${port}/`, async (worker) => {
      await expect.poll(worker.output, { timeout: 5000 }).toContain('worker_started');
      await expect.poll(() => requests.length, { timeout: 3000 }).toBeGreaterThan(1);
      expect(worker.output()).toContain('"scoreDelayMs":6000');
      expect(requests[0]).toBe('GET /v1/worker/state Bearer local-startup-test-token');
      const stoppingAt = performance.now();
      worker.stop();
      expect(await worker.exit).toEqual({ code: 0, signal: null });
      expect(performance.now() - stoppingAt).toBeLessThan(1500);
      expect(worker.output()).not.toContain('control_unavailable');
    });
  } finally {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

it('says when the control plane is unreachable', async () => {
  await withWorker('http://127.0.0.1:9/', async (worker) => {
    await expect.poll(worker.output, { timeout: 5000 }).toContain('control_unavailable');
    expect(worker.output()).toContain('worker_started');
    worker.stop();
    expect(await worker.exit).toEqual({ code: 0, signal: null });
  });
});
