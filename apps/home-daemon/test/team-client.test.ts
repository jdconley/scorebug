import { createServer, type IncomingMessage, type Server } from 'node:http';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import type { WorkerStatusReport, WorkerTeamState } from '@scorebug/protocol';
import { TeamClient } from '../src/team-client.js';

const token = 'test-only-worker-token';

const state: WorkerTeamState = {
  streamId: '5f0c3c43-9a43-4a39-9f55-0b7f6d1c2b10',
  cameraUrl: 'rtmps://live.cloudflare.com:443/live/camera-playback',
  publishUrl: 'rtmps://live.cloudflare.com:443/live/view-secret-key',
  scene: {
    kind: 'match',
    revision: 4,
    overlay: {
      style: 'bar',
      label: null,
      bestOf: 3,
      teams: {
        home: { name: 'Spikers', shortName: 'SPK', color: '#1D4ED8' },
        away: { name: 'Diggers', shortName: 'DIG', color: '#F97316' },
      },
      score: { home: 12, away: 9, set: 2, homeSets: 1, awaySets: 0 },
      completedSets: [{ set: 1, home: 25, away: 20, winner: 'home' }],
      serving: null,
    },
  },
  serverTime: '2026-12-07T15:00:00.000Z',
};

type Seen = { method: string; url: string; authorization: string | undefined; body: string };

describe('TeamClient', () => {
  let server: Server;
  let base: string;
  let seen: Seen[];
  let answer: { status: number; body?: unknown };

  beforeEach(async () => {
    seen = [];
    answer = { status: 200, body: { state: null, serverTime: state.serverTime } };
    server = createServer((request: IncomingMessage, response) => {
      let body = '';
      request.setEncoding('utf8');
      request.on('data', (chunk: string) => (body += chunk));
      request.on('end', () => {
        seen.push({
          method: request.method!,
          url: request.url!,
          authorization: request.headers.authorization,
          body,
        });
        if (answer.body === undefined) {
          response.writeHead(answer.status).end();
          return;
        }
        response.writeHead(answer.status, { 'content-type': 'application/json' });
        response.end(JSON.stringify(answer.body));
      });
    });
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    base = `http://127.0.0.1:${(server.address() as { port: number }).port}/`;
  });

  afterEach(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });

  it('reads the team stream with the bearer token', async () => {
    answer = { status: 200, body: { state, serverTime: state.serverTime } };
    expect(await new TeamClient(base, token).state()).toEqual(state);
    expect(seen).toEqual([
      { method: 'GET', url: '/v1/worker/state', authorization: `Bearer ${token}`, body: '' },
    ]);
  });

  it('reads a between-matches scene with no camera', async () => {
    const between: WorkerTeamState = {
      ...state,
      cameraUrl: null,
      scene: {
        kind: 'between',
        showCamera: false,
        card: {
          kind: 'next',
          title: 'Spikers vs Blockers',
          scheduledAt: '2026-12-07T16:00:00.000Z',
          detail: 'Court 3 · Winter Classic',
        },
      },
    };
    answer = { status: 200, body: { state: between, serverTime: state.serverTime } };
    expect(await new TeamClient(base, token).state()).toEqual(between);
  });

  it('maps a null state', async () => {
    expect(await new TeamClient(base, token).state()).toBeNull();
  });

  it('refuses an http publish URL', async () => {
    answer = {
      status: 200,
      body: { state: { ...state, publishUrl: 'http://example.com/live/key' }, serverTime: '' },
    };
    const error = await new TeamClient(base, token).state().catch((caught: Error) => caught);
    expect(error).toBeInstanceOf(Error);
    // Never echo a URL: it carries a stream key.
    expect((error as Error).message).toBe('worker_state_invalid');
  });

  it('refuses a camera URL that is not RTMPS', async () => {
    answer = {
      status: 200,
      body: { state: { ...state, cameraUrl: 'srt://example.com:778' }, serverTime: '' },
    };
    await expect(new TeamClient(base, token).state()).rejects.toThrow('worker_state_invalid');
  });

  it('fails on an error answer', async () => {
    answer = { status: 401, body: { error: 'unauthorized' } };
    await expect(new TeamClient(base, token).state()).rejects.toThrow('worker_state_401');
  });

  it('posts status reports', async () => {
    answer = { status: 204 };
    const report: WorkerStatusReport = {
      streamId: state.streamId,
      output: 'live',
      camera: 'connected',
      frames: 900,
    };
    await new TeamClient(base, token).status(report);
    expect(seen).toHaveLength(1);
    expect(seen[0]).toMatchObject({
      method: 'POST',
      url: '/v1/worker/status',
      authorization: `Bearer ${token}`,
    });
    expect(JSON.parse(seen[0]!.body)).toEqual(report);
  });

  it('fails when a status report is refused', async () => {
    answer = { status: 400, body: { error: 'invalid' } };
    await expect(
      new TeamClient(base, token).status({
        streamId: state.streamId,
        output: 'starting',
        camera: 'absent',
        frames: 0,
      }),
    ).rejects.toThrow('worker_status_400');
  });

  it('resolves routes against a base without a trailing slash', async () => {
    await new TeamClient(base.slice(0, -1), token).state();
    expect(seen[0]!.url).toBe('/v1/worker/state');
  });
});
