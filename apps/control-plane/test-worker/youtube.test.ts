import { env as workerEnv } from 'cloudflare:test';
import { beforeEach, expect, it } from 'vitest';
import { mediaAdapters } from '../src/worker/media-adapters.js';
import { sweep } from '../src/worker/sweep.js';
import { realYouTube } from '../src/worker/youtube.js';
import { resetFakes, type Fakes } from './fake-media.js';
import {
  connectYouTube,
  harness,
  invite,
  liveReadyTeam,
  ownerWithTeam,
  signInAndJoin,
  type Harness,
} from './helpers.js';

const env = { GOOGLE_CLIENT_ID: 'id', GOOGLE_CLIENT_SECRET: 'secret' };

function recorder(...bodies: unknown[]) {
  const calls: { url: string; body: any }[] = [];
  const fetcher = (async (url: URL, init: RequestInit) => {
    calls.push({ url: String(url), body: init.body ? JSON.parse(init.body as string) : null });
    return new Response(JSON.stringify(bodies.shift() ?? {}));
  }) as unknown as typeof fetch;
  return { fetcher, calls };
}

it('creates embeddable broadcasts', async () => {
  const { fetcher, calls } = recorder({ id: 'b1' });
  const broadcast = await realYouTube(env, fetcher).createBroadcast('access', {
    title: 'Wildcats',
    scheduledStartTime: '2026-12-07T10:00:00.000Z',
  });
  expect(broadcast.id).toBe('b1');
  expect(calls[0]!.body.contentDetails.enableEmbed).toBe(true);
});

it('maps a live stream to its RTMPS address and key', async () => {
  const { fetcher } = recorder({
    id: 's1',
    cdn: {
      ingestionInfo: {
        rtmpsIngestionAddress: 'rtmps://a.rtmps.youtube.com:443/live2',
        streamName: 'abcd-1234',
      },
    },
  });
  await expect(realYouTube(env, fetcher).createStream('access')).resolves.toEqual({
    id: 's1',
    ingestUrl: 'rtmps://a.rtmps.youtube.com:443/live2/abcd-1234',
    rtmpsUrl: 'rtmps://a.rtmps.youtube.com:443/live2',
    streamKey: 'abcd-1234',
  });
});

// ------------------------------------------------------------------- connections

type Json = Record<string, any>;
let h: Harness;
let fakes: Fakes;
beforeEach(() => {
  h = harness();
  fakes = resetFakes();
});
const body = async (response: Response) => (await response.json()) as Json;

it('connects a channel with incremental, offline consent on the existing redirect URI', async () => {
  const owner = await ownerWithTeam(h);
  const { url, redirect, claimed } = await connectYouTube(h, owner.token, {
    refreshToken: 'refresh-abc',
  });
  expect(url.searchParams.get('scope')).toBe('https://www.googleapis.com/auth/youtube');
  expect(url.searchParams.get('access_type')).toBe('offline');
  expect(url.searchParams.get('prompt')).toBe('select_account consent');
  expect(url.searchParams.get('redirect_uri')).toBe(
    'https://scorebug.live/v1/auth/google/callback',
  );
  expect(redirect.protocol).toBe('scorebug:');
  expect(redirect.searchParams.get('purpose')).toBe('youtube');
  expect(redirect.searchParams.get('status')).toBe('ok');
  expect(claimed.status).toBe(201);
  expect((await body(claimed)).connection).toMatchObject({
    channelId: 'UC-wildcats',
    channelTitle: 'Wildcats Volleyball',
    channelThumbnail: 'https://yt3.example/wildcats.jpg',
    status: 'ready',
  });
  expect(fakes.youtube.calls).toContain('createStream');
  const row = await workerEnv.DB.prepare('SELECT * FROM youtube_connections').first<Json>();
  expect(JSON.stringify(row)).not.toContain('refresh-abc');
  expect(JSON.stringify(row)).not.toContain('key-stream');
  const list = await h.call('/v1/youtube/connections', { headers: h.auth(owner.token) });
  expect((await body(list)).connections).toHaveLength(1);
});

it('only the person who started a connection can claim it, once', async () => {
  const owner = await ownerWithTeam(h);
  const other = await h.signIn('other@example.com');
  const started = await body(
    await h.json('/v1/youtube/connect', {}, { headers: h.auth(owner.token) }),
  );
  const state = new URL(started.url).searchParams.get('state')!;
  const code = h.google.youtubeGrant();
  const callback = await h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  const ticket = new URL(callback.headers.get('location')!).searchParams.get('ticket');
  const stolen = await h.json(
    '/v1/youtube/connections',
    { ticket },
    { headers: h.auth(other.token) },
  );
  expect(stolen.status).toBe(404);
  const mine = await h.json(
    '/v1/youtube/connections',
    { ticket },
    { headers: h.auth(owner.token) },
  );
  expect(mine.status).toBe(201);
  const again = await h.json(
    '/v1/youtube/connections',
    { ticket },
    { headers: h.auth(owner.token) },
  );
  expect(again.status).toBe(404);
});

it('reports a declined YouTube box and a cancelled consent to the app', async () => {
  const owner = await ownerWithTeam(h);
  const started = await body(
    await h.json('/v1/youtube/connect', {}, { headers: h.auth(owner.token) }),
  );
  const state = new URL(started.url).searchParams.get('state')!;
  const code = h.google.youtubeGrant({ youtube: false });
  const denied = await h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  expect(denied.headers.get('location')).toBe(
    'scorebug://auth?purpose=youtube&status=scope_denied',
  );
  const cancelled = await h.call(
    `/v1/auth/google/callback?${new URLSearchParams({ error: 'access_denied', state })}`,
  );
  expect(cancelled.headers.get('location')).toBe(
    'scorebug://auth?purpose=youtube&status=cancelled',
  );
});

it('flags a channel without live streaming at setup, and a re-check fixes it', async () => {
  const owner = await ownerWithTeam(h);
  fakes.youtube.liveEnabledNow = false;
  const { claimed } = await connectYouTube(h, owner.token);
  const { connection } = await body(claimed);
  expect(connection.status).toBe('live_disabled');
  expect(fakes.youtube.calls).not.toContain('createStream');
  fakes.youtube.liveEnabledNow = true;
  const checked = await h.json(
    `/v1/youtube/connections/${connection.id}/check`,
    {},
    { headers: h.auth(owner.token) },
  );
  expect((await body(checked)).connection.status).toBe('ready');
  expect(fakes.youtube.calls).toContain('createStream');
});

it('owners pick one of their own connections as the team channel; members see it', async () => {
  const owner = await liveReadyTeam(h);
  const { code } = await invite(h, owner.token, owner.teamId);
  const member = await signInAndJoin(h, 'parent@example.com', code);
  const view = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(member.token) }),
  );
  expect(view.youtube).toEqual({
    connectionId: owner.connectionId,
    channelTitle: 'Wildcats Volleyball',
    channelThumbnail: 'https://yt3.example/wildcats.jpg',
    status: 'ready',
    connectedBy: owner.personId,
  });
  const put = (token: string, connectionId: string | null) =>
    h.call(`/v1/teams/${owner.teamId}/youtube`, {
      method: 'PUT',
      headers: { ...h.auth(token), 'content-type': 'application/json' },
      body: JSON.stringify({ connectionId }),
    });
  expect((await put(member.token, null)).status).toBe(403);
  const theirs = await body((await connectYouTube(h, member.token)).claimed);
  expect((await put(owner.token, theirs.connection.id)).status).toBe(404);
  const cleared = await put(owner.token, null);
  expect((await body(cleared)).youtube).toBeNull();
});

it('deleting a connection revokes its Google refresh token and unbinds the team', async () => {
  const owner = await liveReadyTeam(h);
  const removed = await h.call(`/v1/youtube/connections/${owner.connectionId}`, {
    method: 'DELETE',
    headers: h.auth(owner.token),
  });
  expect(removed.status).toBe(204);
  expect(h.google.revoked).toHaveLength(1);
  expect(
    await workerEnv.DB.prepare('SELECT COUNT(*) AS n FROM youtube_connections').first<{
      n: number;
    }>(),
  ).toEqual({ n: 0 });
  const view = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(view.youtube).toBeNull();
});

it('deleting a connection still succeeds when Google revoke fails', async () => {
  const owner = await liveReadyTeam(h);
  h.google.revokeFails = true;
  const removed = await h.call(`/v1/youtube/connections/${owner.connectionId}`, {
    method: 'DELETE',
    headers: h.auth(owner.token),
  });
  expect(removed.status).toBe(204);
  expect(
    await workerEnv.DB.prepare('SELECT COUNT(*) AS n FROM youtube_connections').first<{
      n: number;
    }>(),
  ).toEqual({ n: 0 });
});

it('daily sweep deletes externally revoked YouTube connections and expired grants while keeping active ones', async () => {
  const revokedOwner = await ownerWithTeam(h, 'revoked@example.com');
  const revokedClaim = await connectYouTube(h, revokedOwner.token, {
    refreshToken: 'refresh-revoked',
  });
  const revokedId = (await body(revokedClaim.claimed)).connection.id as string;
  await h.call(`/v1/teams/${revokedOwner.teamId}/youtube`, {
    method: 'PUT',
    headers: { ...h.auth(revokedOwner.token), 'content-type': 'application/json' },
    body: JSON.stringify({ connectionId: revokedId }),
  });

  const activeOwner = await ownerWithTeam(h, 'active@example.com');
  const activeClaim = await connectYouTube(h, activeOwner.token, {
    refreshToken: 'refresh-active',
  });
  const activeId = (await body(activeClaim.claimed)).connection.id as string;

  // Create an unclaimed grant that expires before the sweep runs.
  const started = await body(
    await h.json('/v1/youtube/connect', {}, { headers: h.auth(activeOwner.token) }),
  );
  const state = new URL(started.url).searchParams.get('state')!;
  const code = h.google.youtubeGrant({ refreshToken: 'refresh-unclaimed' });
  await h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);

  // User revokes Scorebug at myaccount.google.com/permissions.
  fakes.youtube.revoked.add('refresh-revoked');

  const result = await sweep(workerEnv, mediaAdapters(workerEnv), h.clock.now + 15 * 60 * 1000);
  expect(result.revokedConnections).toBe(1);
  expect(result.expiredGrants).toBe(1);

  const remaining = await workerEnv.DB.prepare('SELECT id FROM youtube_connections').all<{
    id: string;
  }>();
  expect(remaining.results.map((r) => r.id)).toEqual([activeId]);
  const teamView = await body(
    await h.call(`/v1/teams/${revokedOwner.teamId}`, { headers: h.auth(revokedOwner.token) }),
  );
  expect(teamView.youtube).toBeNull();
});
