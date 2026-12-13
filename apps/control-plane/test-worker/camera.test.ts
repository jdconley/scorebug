import { env, runInDurableObject } from 'cloudflare:test';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import fixture from '../../../packages/protocol/fixtures/match-v1.json';
import streamFixture from '../../../packages/protocol/fixtures/team-stream-v1.json';
import type { StreamStatsReport } from '@scorebug/protocol';
import type { TeamObject } from '../src/worker/team-object.js';
import { workerResponse } from '../src/worker/worker-api.js';
import { resetFakes, type Fakes } from './fake-media.js';
import {
  harness,
  invite,
  liveReadyTeam,
  ownerWithTeam,
  signInAndJoin,
  type Harness,
} from './helpers.js';

type Json = Record<string, any>;
type Person = { token: string; teamId: string };
let h: Harness;
let fakes: Fakes;
beforeEach(() => {
  h = harness();
  fakes = resetFakes();
});
afterEach(() => {
  vi.restoreAllMocks();
});

const WORKER_AUTH = 'Bearer outbound-intercept-only-not-a-secret';
const body = async (response: Response) => (await response.json()) as Json;
const post = (who: Person, path: string, payload: unknown) =>
  h.json(`/v1/teams/${who.teamId}${path}`, payload, { headers: h.auth(who.token) });

async function claim(who: Person, deviceId: string, deviceName: string): Promise<Json> {
  const response = await post(who, '/camera', { deviceId, deviceName });
  expect(response.status).toBe(200);
  return body(response);
}
async function heartbeat(who: Person, payload: Json): Promise<Json> {
  const response = await post(who, '/camera/heartbeat', payload);
  expect(response.status).toBe(200);
  return body(response);
}
async function startStream(who: Person): Promise<Json> {
  const response = await post(who, '/stream/start', {});
  expect(response.status).toBe(200);
  return (await body(response)).stream;
}
async function schedule(who: Person): Promise<Json> {
  const response = await h.call(`/v1/teams/${who.teamId}/schedule`, { headers: h.auth(who.token) });
  expect(response.status).toBe(200);
  return body(response);
}
async function memberOf(owner: Person, email = 'parent@example.com'): Promise<Person> {
  const { code } = await invite(h, owner.token, owner.teamId);
  const member = await signInAndJoin(h, email, code);
  return { token: member.token, teamId: owner.teamId };
}

/** The container's control API, as its api.internal intercept calls it. */
async function worker(
  teamId: string,
  method: string,
  path: string,
  payload?: unknown,
  authorization = WORKER_AUTH,
): Promise<{ status: number; body: Json | null }> {
  const result = await env.TEAM.getByName(teamId).workerApi(
    method,
    path,
    authorization,
    payload === undefined ? '' : JSON.stringify(payload),
  );
  return { status: result.status, body: result.body ? (JSON.parse(result.body) as Json) : null };
}
const workerState = async (teamId: string) => {
  const result = await worker(teamId, 'GET', '/v1/worker/state');
  expect(result.status).toBe(200);
  return result.body!.state as Json | null;
};
const report = (streamId: string, over: Json = {}) => ({
  streamId,
  output: 'live',
  camera: 'connected',
  frames: 30,
  ...over,
});

const stats = (over: Json = {}) => ({
  publishingAttemptId: '0b6d8d1e-6a55-4c4e-9f2a-7f1c2b3a4d5e',
  rung: '1080p',
  thermal: 'nominal',
  rttMs: 42.5,
  sendRateMbps: 6.1,
  senderBufferMs: 120,
  sentPackets: 3000,
  retransmittedPackets: 12,
  droppedPackets: 0,
  queueDropped: 0,
  ...over,
});

type Seat = { session: string; credential: Json; snapshot: Json };
async function upcoming(owner: Person, id: string, over: Json = {}): Promise<Seat> {
  const created = await h.json(
    `/v1/teams/${owner.teamId}/matches`,
    { ...fixture.creation, id, deviceId: 'score-phone', start: false, ...over },
    { headers: h.auth(owner.token) },
  );
  expect(created.status).toBe(201);
  return { ...((await body(created)) as Seat), session: owner.token };
}
let commands = 0;
async function command(seat: Seat, operation: Json): Promise<void> {
  const response = await h.json(
    `/v1/matches/${seat.snapshot.id}/commands`,
    {
      commandId: `camera-command-${++commands}`,
      gameId: seat.snapshot.id,
      deviceId: seat.credential.deviceId,
      expectedRevision: seat.snapshot.revision,
      scorerEpoch: seat.snapshot.scorer.epoch,
      issuedAt: new Date().toISOString(),
      operation,
    },
    { headers: { ...h.auth(seat.credential.token), 'x-scorebug-session': seat.session } },
  );
  const outcome = await body(response);
  expect(outcome.accepted).toBe(true);
  seat.snapshot = outcome.snapshot;
}

// ---------------------------------------------------------------------- claim

it('a second claim moves the camera', async () => {
  const owner = await ownerWithTeam(h);
  const member = await memberOf(owner);
  await startStream(owner);

  const a = await claim(owner, 'phone-a', '  A phone ');
  expect(a).toMatchObject({
    role: 'camera',
    movedTo: null,
    epoch: 1,
    publishUrl: expect.stringMatching(/^srt:\/\//),
    teamName: 'Wildcats',
  });
  expect(a.stream.camera).toEqual({
    deviceId: 'phone-a',
    deviceName: 'A phone',
    epoch: 1,
    lastSeenAt: expect.any(String),
  });
  const b = await claim(member, 'phone-b', 'B phone');
  expect(b).toMatchObject({ role: 'camera', movedTo: null, epoch: 2 });
  expect(b.publishUrl).toBe(a.publishUrl);

  // A's next heartbeat hears it was moved, and gets no publish URL.
  const moved = await heartbeat(owner, { deviceId: 'phone-a', epoch: 1, stats: stats() });
  expect(moved).toMatchObject({ role: 'moved', movedTo: 'B phone', epoch: 2, publishUrl: null });
  expect(moved.stream.camera).toMatchObject({ deviceId: 'phone-b', epoch: 2 });
  // A's stats are not the camera's.
  expect((await schedule(owner)).stream.health).toMatchObject({ rung: null });

  const current = await heartbeat(member, { deviceId: 'phone-b', epoch: 2 });
  expect(current).toMatchObject({ role: 'camera', movedTo: null, epoch: 2 });
  expect(current.publishUrl).toBe(b.publishUrl);
  // The same epoch from another phone is not the camera either.
  expect(await heartbeat(owner, { deviceId: 'phone-a', epoch: 2 })).toMatchObject({
    role: 'moved',
    movedTo: 'B phone',
  });
});

it("a moved phone's heartbeat writes nothing", async () => {
  const owner = await ownerWithTeam(h);
  const member = await memberOf(owner);
  await claim(owner, 'phone-a', 'A phone');
  await claim(member, 'phone-b', 'B phone');
  await runInDurableObject(env.TEAM.getByName(owner.teamId), async (instance: TeamObject) => {
    const save = vi.spyOn(instance.stream as unknown as { save: () => void }, 'save');
    const moved = await instance.stream.heartbeat({
      deviceId: 'phone-a',
      epoch: 1,
      stats: stats() as StreamStatsReport,
    });
    expect(moved).toMatchObject({ role: 'moved', movedTo: 'B phone' });
    expect(save).not.toHaveBeenCalled();
    const current = await instance.stream.heartbeat({ deviceId: 'phone-b', epoch: 2 });
    expect(current.role).toBe('camera');
    expect(save).toHaveBeenCalledTimes(1);
  });
});

it('of two claims in flight, the one that arrived later wins', async () => {
  const owner = await ownerWithTeam(h);
  await runInDurableObject(env.TEAM.getByName(owner.teamId), async (instance: TeamObject) => {
    const stream = instance.stream as unknown as { teamName: () => Promise<string> };
    // The first claim's team name read is the slower one.
    vi.spyOn(stream, 'teamName')
      .mockImplementationOnce(
        () => new Promise((resolve) => setTimeout(() => resolve('Wildcats'), 50)),
      )
      .mockImplementationOnce(async () => 'Wildcats');
    const [a, b] = await Promise.all([
      instance.stream.claimCamera('phone-a', 'A phone'),
      instance.stream.claimCamera('phone-b', 'B phone'),
    ]);
    expect(b).toMatchObject({ role: 'camera', epoch: 2 });
    expect(a).toMatchObject({ role: 'moved', movedTo: 'B phone', epoch: 2 });
    expect(instance.stream.view().camera).toMatchObject({ deviceId: 'phone-b', epoch: 2 });
  });
});

it('a heartbeat before any claim is not the camera', async () => {
  const owner = await ownerWithTeam(h);
  expect(await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 })).toMatchObject({
    role: 'moved',
    movedTo: null,
    epoch: 0,
    publishUrl: null,
  });
});

it('claims and heartbeats are checked', async () => {
  const owner = await ownerWithTeam(h);
  for (const payload of [
    { deviceId: 'phone-a', deviceName: '   ' },
    { deviceId: 'phone-a', deviceName: 'x'.repeat(61) },
    { deviceId: 'phone a', deviceName: 'A phone' },
    { deviceId: 'phone-a' },
    { deviceId: 'phone-a', deviceName: 'A phone', epoch: 9 },
  ])
    expect((await post(owner, '/camera', payload)).status).toBe(400);
  expect((await claim(owner, 'phone-a', 'x'.repeat(60))).role).toBe('camera');
  for (const payload of [
    { deviceId: 'phone-a', epoch: 1, stats: stats({ rung: '4k' }) },
    { deviceId: 'phone-a', epoch: 1, stats: { ...stats(), token: 'x' } },
    { deviceId: 'phone-a', epoch: -1 },
    { deviceId: 'phone-a' },
  ])
    expect((await post(owner, '/camera/heartbeat', payload)).status).toBe(400);
  // Only members of the team.
  const stranger = await ownerWithTeam(h, 'stranger@example.com', 'Others');
  const refused = await h.json(
    `/v1/teams/${owner.teamId}/camera`,
    { deviceId: 'phone-z', deviceName: 'Z' },
    { headers: h.auth(stranger.token) },
  );
  expect(refused.status).toBe(404);
  expect(
    (await h.json(`/v1/teams/${owner.teamId}/camera`, { deviceId: 'p', deviceName: 'P' })).status,
  ).toBe(401);
});

it('the camera gets a publish URL only while the stream runs', async () => {
  const owner = await ownerWithTeam(h);
  const off = await claim(owner, 'phone-a', 'A phone');
  expect(off).toMatchObject({ role: 'camera', publishUrl: null });
  expect(off.stream.state).toBe('off');
  await startStream(owner);
  const camera = [...fakes.stream.inputs].find(([, input]) => input.name.endsWith(':camera'))?.[0];
  const running = await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 });
  expect(running.publishUrl).toBe(
    `srt://live.cloudflare.example:778?passphrase=pub-${camera}&streamid=${camera}-publish`,
  );
  expect(running.stream.state).toBe('starting');
  await post(owner, '/stream/end', {});
  expect((await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 })).publishUrl).toBeNull();
});

// -------------------------------------------------------------------- health

it('heartbeat stats feed health on match reads and the schedule', async () => {
  const owner = await ownerWithTeam(h);
  const seat = await upcoming(owner, 'game-1');
  expect((await schedule(owner)).stream.health).toBeNull();
  const stream = await startStream(owner);
  await claim(owner, 'phone-a', 'A phone');
  // Nothing heard yet.
  expect((await schedule(owner)).stream.health).toEqual({
    status: 'offline',
    rung: null,
    backlogMs: null,
    updatedAt: null,
  });

  const log = vi.spyOn(console, 'log');
  await heartbeat(owner, { deviceId: 'phone-a', epoch: 1, stats: stats() });
  const line = log.mock.calls
    .map(([first]) => String(first))
    .find((text) => text.includes('"stream_stats"'));
  expect(JSON.parse(line!)).toEqual({
    event: 'stream_stats',
    teamId: owner.teamId,
    streamId: stream.id,
    deviceId: 'phone-a',
    ...stats(),
  });
  // No container report yet.
  expect((await schedule(owner)).stream.health).toMatchObject({
    status: 'offline',
    rung: '1080p',
    backlogMs: 120,
  });

  expect((await worker(owner.teamId, 'POST', '/v1/worker/status', report(stream.id))).status).toBe(
    204,
  );
  const health = (await schedule(owner)).stream.health;
  expect(health).toMatchObject({ status: 'good', rung: '1080p', backlogMs: 120 });
  expect(Date.parse(health.updatedAt)).toBeGreaterThan(Date.now() - 10_000);
  const read = await h.call('/v1/matches/game-1', {
    headers: { ...h.auth(seat.credential.token), 'x-scorebug-session': seat.session },
  });
  expect((await body(read)).stream.health.status).toBe('good');

  // New drops since the previous report: poor. The same count again: good.
  await heartbeat(owner, { deviceId: 'phone-a', epoch: 1, stats: stats({ droppedPackets: 4 }) });
  expect((await schedule(owner)).stream.health.status).toBe('poor');
  await heartbeat(owner, { deviceId: 'phone-a', epoch: 1, stats: stats({ droppedPackets: 4 }) });
  expect((await schedule(owner)).stream.health.status).toBe('good');
  // A new publishing attempt starts its counters again: its first drops are not "new".
  await heartbeat(owner, {
    deviceId: 'phone-a',
    epoch: 1,
    stats: stats({
      publishingAttemptId: '1c7e9e2f-7b66-4d5f-8a3b-8e2d3c4b5e6f',
      droppedPackets: 9,
    }),
  });
  expect((await schedule(owner)).stream.health.status).toBe('good');

  // The container lost the camera.
  await worker(owner.teamId, 'POST', '/v1/worker/status', report(stream.id, { camera: 'absent' }));
  expect((await schedule(owner)).stream.health.status).toBe('offline');
  // Off: no health.
  await post(owner, '/stream/end', {});
  expect((await schedule(owner)).stream.health).toBeNull();
});

it('the camera hears on-air and next matches by title', async () => {
  const owner = await ownerWithTeam(h);
  const a = await upcoming(owner, 'a', { scheduledAt: '2026-12-07T17:00:00.000Z' });
  await upcoming(owner, 'b', {
    scheduledAt: '2026-12-07T18:00:00.000Z',
    teams: {
      ...fixture.creation.teams,
      away: { ...fixture.creation.teams.away, name: 'Blockers' },
    },
  });
  const idle = await claim(owner, 'phone-a', 'A phone');
  expect(idle.onAir).toBeNull();
  expect(idle.next).toEqual({
    matchId: 'a',
    title: 'Spikers vs Diggers',
    scheduledAt: '2026-12-07T17:00:00.000Z',
  });
  await command(a, { type: 'start_match' });
  const state = await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 });
  expect(state.onAir).toEqual({ matchId: 'a', title: 'Spikers vs Diggers' });
  expect(state.next).toEqual({
    matchId: 'b',
    title: 'Spikers vs Blockers',
    scheduledAt: '2026-12-07T18:00:00.000Z',
  });
  expect(state.stream.onAirMatchId).toBe('a');
  expect(Date.parse(state.serverTime)).not.toBeNaN();
});

// ----------------------------------------------------------------- container

it('the container reads its scene', async () => {
  const owner = await ownerWithTeam(h);
  expect(await workerState(owner.teamId)).toBeNull();
  // The intercept's bearer is still required.
  expect(
    (await worker(owner.teamId, 'GET', '/v1/worker/state', undefined, 'Bearer x')).status,
  ).toBe(401);

  const stream = await startStream(owner);
  const inputs = [...fakes.stream.inputs];
  const uid = (kind: string) => inputs.find(([, input]) => input.name.endsWith(`:${kind}`))![0];
  // Nothing scheduled: the team's card.
  const empty = await workerState(owner.teamId);
  expect(empty).toEqual({
    streamId: stream.id,
    cameraUrl: `rtmps://live.cloudflare.example:443/live/play-${uid('camera')}`,
    publishUrl: `rtmps://live.cloudflare.example:443/live/ingest-${uid('view')}`,
    scene: { kind: 'between', showCamera: false, card: { kind: 'team', name: 'Wildcats' } },
    serverTime: expect.any(String),
  });

  const seat = await upcoming(owner, 'game-1', {
    scheduledAt: '2026-12-07T17:00:00.000Z',
    tournament: null,
  });
  expect((await workerState(owner.teamId))!.scene).toEqual({
    kind: 'between',
    showCamera: false,
    card: {
      kind: 'next',
      title: 'Spikers vs Diggers',
      scheduledAt: '2026-12-07T17:00:00.000Z',
      detail: 'Court 3',
    },
  });
  await upcoming(owner, 'game-2', { scheduledAt: '2026-12-07T19:00:00.000Z', court: null });

  // Owners choose to show the camera between matches.
  await h.call(`/v1/teams/${owner.teamId}/stream`, {
    method: 'PATCH',
    headers: { ...h.auth(owner.token), 'content-type': 'application/json' },
    body: JSON.stringify({ showCameraBetweenMatches: true }),
  });
  expect((await workerState(owner.teamId))!.scene).toMatchObject({
    kind: 'between',
    showCamera: true,
  });

  await command(seat, { type: 'start_match' });
  const onAir = (await workerState(owner.teamId))!.scene;
  expect(onAir).toMatchObject({
    kind: 'match',
    revision: seat.snapshot.revision,
    overlay: { style: 'bar', bestOf: 3, teams: { home: { name: 'Spikers' } } },
  });
  await command(seat, { type: 'award_point', side: 'home' });
  expect((await workerState(owner.teamId))!.scene).toMatchObject({
    kind: 'match',
    revision: seat.snapshot.revision,
    overlay: { score: { home: 1, away: 0 } },
  });
  await command(seat, { type: 'end_match', reason: 'Done' });
  // The next match's detail: the tournament alone when there is no court.
  expect((await workerState(owner.teamId))!.scene).toMatchObject({
    kind: 'between',
    card: { kind: 'next', detail: 'Winter Classic' },
  });

  await post(owner, '/stream/end', {});
  expect(await workerState(owner.teamId)).toBeNull();
});

it('the first live report makes the stream live', async () => {
  const owner = await ownerWithTeam(h);
  const stream = await startStream(owner);
  expect(stream.state).toBe('starting');
  // Another stream's report, and a report that isn't live yet, change nothing.
  await worker(owner.teamId, 'POST', '/v1/worker/status', report('other-stream'));
  await worker(
    owner.teamId,
    'POST',
    '/v1/worker/status',
    report(stream.id, { output: 'starting' }),
  );
  expect((await schedule(owner)).stream.state).toBe('starting');
  expect(
    (await worker(owner.teamId, 'POST', '/v1/worker/status', { ...report(stream.id), frames: -1 }))
      .status,
  ).toBe(400);

  await worker(owner.teamId, 'POST', '/v1/worker/status', report(stream.id));
  expect((await schedule(owner)).stream.state).toBe('live');
  // A retrying output stays live; health shows it.
  await worker(
    owner.teamId,
    'POST',
    '/v1/worker/status',
    report(stream.id, { output: 'retrying' }),
  );
  expect((await schedule(owner)).stream.state).toBe('live');

  // Reports for an ended stream are ignored.
  await post(owner, '/stream/end', {});
  const ignored = await env.TEAM.getByName(owner.teamId).workerApi(
    'POST',
    '/v1/worker/status',
    WORKER_AUTH,
    JSON.stringify(report(stream.id)),
  );
  expect(ignored.status).toBe(204);
  // The container hears a 204 with no body (an empty one makes workerd warn on every report).
  const response = workerResponse(ignored);
  expect(response.status).toBe(204);
  expect(response.body).toBeNull();
  expect((await schedule(owner)).stream).toMatchObject({ state: 'off', health: null });
});

// ------------------------------------------------------------------ contract

/** The same keys at every level; null on either side matches anything. */
function sameShape(actual: unknown, expected: unknown, path = '$'): void {
  if (actual === null || expected === null) return;
  if (typeof expected !== 'object') {
    expect(typeof actual, path).toBe(typeof expected);
    return;
  }
  if (Array.isArray(expected)) {
    expect(Array.isArray(actual), path).toBe(true);
    const list = actual as unknown[];
    if (expected.length && list.length) sameShape(list[0], expected[0], `${path}[0]`);
    return;
  }
  const a = actual as Json;
  const e = expected as Json;
  const OPTIONAL_ADDITIVE_KEYS = new Set(['videoProfile', 'maxVideoHeight', 'plan']);
  const actualKeys = Object.keys(a).filter((k) => k in e || !OPTIONAL_ADDITIVE_KEYS.has(k));
  expect(actualKeys.sort(), path).toEqual(Object.keys(e).sort());
  for (const key of Object.keys(e)) sameShape(a[key], e[key], `${path}.${key}`);
}

it('the shared team stream fixture matches what the server sends', async () => {
  const owner = await liveReadyTeam(h);
  const a = await upcoming(owner, 'a', { scheduledAt: '2026-12-07T17:00:00.000Z' });
  await upcoming(owner, 'b', { scheduledAt: '2026-12-07T18:00:00.000Z' });
  const stream = await startStream(owner);
  await claim(owner, 'phone-a', 'Court cam');
  sameShape(await workerState(owner.teamId), streamFixture.workerStateBetween);
  await command(a, { type: 'start_match' });
  await worker(owner.teamId, 'POST', '/v1/worker/status', report(stream.id));
  const camera = await heartbeat(owner, { deviceId: 'phone-a', epoch: 1, stats: stats() });

  sameShape(camera, streamFixture.cameraState);
  sameShape(await schedule(owner), streamFixture.schedule);
  sameShape(await workerState(owner.teamId), streamFixture.workerState);
  sameShape(streamFixture.workerStatus, report(stream.id));
  sameShape(streamFixture.heartbeat, { deviceId: 'phone-a', epoch: 1, stats: stats() });
  await claim(owner, 'phone-b', 'Bleachers');
  sameShape(await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 }), streamFixture.cameraMoved);
  expect(streamFixture.cameraState).toMatchObject({
    role: 'camera',
    stream: { state: 'live', health: { status: 'good' } },
  });
});

// ------------------------------------------------------------------ frames

const jpeg = (size = 1024) => {
  const bytes = new Uint8Array(size).map((_, i) => (i * 7 + 3) & 0xff);
  bytes.set([0xff, 0xd8]);
  bytes.set([0xff, 0xd9], size - 2);
  return bytes;
};
const putFrame = (who: Person, deviceId: string, epoch: number, bytes: BodyInit = jpeg()) =>
  h.call(`/v1/teams/${who.teamId}/camera/frame?deviceId=${deviceId}&epoch=${epoch}`, {
    method: 'PUT',
    headers: { ...h.auth(who.token), 'content-type': 'image/jpeg' },
    body: bytes,
  });
const getFrame = (who: Person, fps: number, headers: Record<string, string> = {}) =>
  h.call(`/v1/teams/${who.teamId}/camera/frame?fps=${fps}`, {
    headers: { ...h.auth(who.token), ...headers },
  });

it('serves the latest frame only while someone asks, and the camera hears of the ask', async () => {
  const owner = await ownerWithTeam(h);
  const member = await memberOf(owner);
  await claim(owner, 'phone-a', 'A phone');
  expect((await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 })).preview).toBeNull();

  expect((await getFrame(member, 2)).status).toBe(204);
  expect((await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 })).preview).toEqual({ fps: 2 });

  const sent = jpeg();
  const stored = await putFrame(owner, 'phone-a', 1, sent);
  expect(stored.status).toBe(200);
  expect(await body(stored)).toEqual({ preview: { fps: 2 } });

  const got = await getFrame(member, 1);
  expect(got.status).toBe(200);
  expect(got.headers.get('content-type')).toBe('image/jpeg');
  expect(got.headers.get('cache-control')).toBe('no-store');
  expect(got.headers.get('x-frame-age-ms')).toMatch(/^\d+$/);
  expect([...new Uint8Array(await got.arrayBuffer())]).toEqual([...sent]);
  const etag = got.headers.get('etag')!;
  expect(etag).toMatch(/^"\d+"$/);
  expect((await getFrame(member, 1, { 'if-none-match': etag })).status).toBe(304);
  expect((await getFrame(member, 1, { 'if-none-match': `W/${etag}` })).status).toBe(304);
  expect((await getFrame(member, 1, { 'if-none-match': `"0", ${etag}` })).status).toBe(304);
  await putFrame(owner, 'phone-a', 1);
  expect((await getFrame(member, 1, { 'if-none-match': etag })).status).toBe(200);
});

it('a new claim clears the frame and the old camera can no longer upload', async () => {
  const owner = await ownerWithTeam(h);
  const member = await memberOf(owner);
  expect((await claim(owner, 'phone-a', 'A phone')).preview).toBeNull();
  await getFrame(member, 1);
  expect((await putFrame(owner, 'phone-a', 1)).status).toBe(200);
  expect((await getFrame(member, 1)).status).toBe(200);

  expect((await claim(member, 'phone-b', 'B phone')).preview).toEqual({ fps: 1 });
  const old = await putFrame(owner, 'phone-a', 1);
  expect(old.status).toBe(409);
  expect(await body(old)).toEqual({ error: 'not_camera' });
  expect((await getFrame(member, 1)).status).toBe(204);
});

it('refuses anything but a JPEG of at most 60 000 bytes', async () => {
  const owner = await ownerWithTeam(h);
  await claim(owner, 'phone-a', 'A phone');
  const png = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);
  for (const bad of [png, new Uint8Array(0), jpeg(60_001)]) {
    const response = await putFrame(owner, 'phone-a', 1, bad);
    expect(response.status).toBe(400);
    expect(await body(response)).toMatchObject({ error: 'invalid_frame' });
  }
  expect((await putFrame(owner, 'phone-a', 1, jpeg(60_000))).status).toBe(200);
});

it('keeps frames from non-members', async () => {
  const owner = await ownerWithTeam(h);
  const other = await ownerWithTeam(h, 'stranger@example.com');
  const stranger = { token: other.token, teamId: owner.teamId };
  for (const response of [await getFrame(stranger, 1), await putFrame(stranger, 'phone-a', 1)]) {
    expect(response.status).toBe(404);
    expect(await body(response)).toEqual({ error: 'team_not_found' });
  }
});

it('stops asking for a preview 10 s after the last ask', async () => {
  const owner = await ownerWithTeam(h);
  await claim(owner, 'phone-a', 'A phone');
  await getFrame(owner, 1);
  const at = Date.now();
  await runInDurableObject(env.TEAM.getByName(owner.teamId), (instance: TeamObject) => {
    (instance.stream as unknown as { now: () => number }).now = () => at + 10_001;
  });
  expect((await heartbeat(owner, { deviceId: 'phone-a', epoch: 1 })).preview).toBeNull();
});

it('refuses a frame whose camera was replaced while it uploaded', async () => {
  const owner = await ownerWithTeam(h);
  const member = await memberOf(owner);
  await claim(owner, 'phone-a', 'A phone');
  await getFrame(owner, 1);
  await runInDurableObject(env.TEAM.getByName(owner.teamId), async (instance: TeamObject) => {
    const stream = instance.stream;
    const check = stream.isCurrentCamera.bind(stream);
    // Phone B's claim lands right after the route's first check, before the frame is stored.
    vi.spyOn(stream, 'isCurrentCamera').mockImplementationOnce((deviceId, epoch) => {
      const current = check(deviceId, epoch);
      void stream.claimCamera('phone-b', 'B phone');
      return current;
    });
    const response = await putFrame(owner, 'phone-a', 1);
    expect(response.status).toBe(409);
    expect(await body(response)).toEqual({ error: 'not_camera' });
  });
  expect((await getFrame(member, 1)).status).toBe(204);
});

it('caps a frame sent without a Content-Length', async () => {
  const owner = await ownerWithTeam(h);
  await claim(owner, 'phone-a', 'A phone');
  const chunked = (size: number) =>
    new ReadableStream({
      start(controller) {
        controller.enqueue(jpeg(size));
        controller.close();
      },
    });
  const send = (size: number) =>
    h.call(`/v1/teams/${owner.teamId}/camera/frame?deviceId=phone-a&epoch=1`, {
      method: 'PUT',
      headers: h.auth(owner.token),
      body: chunked(size),
      duplex: 'half',
    } as RequestInit);
  expect((await send(60_001)).status).toBe(400);
  expect((await send(60_000)).status).toBe(200);
});
