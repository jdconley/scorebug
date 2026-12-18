import { env, runDurableObjectAlarm, runInDurableObject } from 'cloudflare:test';
import { beforeEach, expect, it, vi } from 'vitest';
import fixture from '../../../packages/protocol/fixtures/match-v1.json';
import { mediaAdapters } from '../src/worker/media-adapters.js';
import { teamInputName } from '../src/worker/stream.js';
import { sweep } from '../src/worker/sweep.js';
import type { TeamObject } from '../src/worker/team-object.js';
import { resetFakes, type Fakes } from './fake-media.js';
import {
  connectYouTube,
  count,
  harness,
  invite,
  liveReadyTeam,
  ownerWithTeam,
  setTeamChannel,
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

const HOUR = 60 * 60 * 1000;
const WORKER_AUTH = 'Bearer outbound-intercept-only-not-a-secret';
const team = (teamId: string) => env.TEAM.getByName(teamId);
const body = async (response: Response) => (await response.json()) as Json;

function streamCall(who: Person, path: string, method = 'POST', payload?: Json) {
  return h.call(`/v1/teams/${who.teamId}/stream${path}`, {
    method,
    headers: { ...h.auth(who.token), 'content-type': 'application/json' },
    body: JSON.stringify(payload ?? {}),
  });
}
const startStream = (who: Person) => streamCall(who, '/start');
const endStream = (who: Person) => streamCall(who, '/end');

async function schedule(who: Person): Promise<Json> {
  const response = await h.call(`/v1/teams/${who.teamId}/schedule`, { headers: h.auth(who.token) });
  expect(response.status).toBe(200);
  return body(response);
}
const streamOf = async (who: Person) => (await schedule(who)).stream as Json;

async function memberOf(owner: Person, email = 'parent@example.com'): Promise<Person> {
  const { code } = await invite(h, owner.token, owner.teamId);
  const member = await signInAndJoin(h, email, code);
  return { token: member.token, teamId: owner.teamId };
}

/** Moves the stream's clock: as if `ms` passed since it started. */
async function age(teamId: string, ms: number) {
  await runInDurableObject(team(teamId), async (_instance: TeamObject, state) => {
    const row = state.storage.sql
      .exec<{ data: string }>('SELECT data FROM team_stream WHERE id=1')
      .one();
    const data = JSON.parse(row.data) as Json;
    data.startedAt -= ms;
    data.endsAt -= ms;
    state.storage.sql.exec('UPDATE team_stream SET data=? WHERE id=1', JSON.stringify(data));
  });
}

const broadcasts = () => [...fakes.youtube.broadcasts.values()];
const inputNamed = (teamId: string, kind: 'camera' | 'view') =>
  [...fakes.stream.inputs].find(([, input]) => input.name === teamInputName(teamId, kind))?.[0];

// ----------------------------------------------------------------------- start

it('any member starts the stream; the container and YouTube follow', async () => {
  const owner = await liveReadyTeam(h);
  const member = await memberOf(owner);
  const started = await startStream(member);
  expect(started.status).toBe(200);
  const { stream } = await body(started);
  expect(stream).toMatchObject({
    id: expect.stringMatching(/^[0-9a-f-]{36}$/),
    state: 'starting',
    endingSoon: false,
    onAirMatchId: null,
    nextMatchId: null,
    showCameraBetweenMatches: false,
  });
  expect(Date.parse(stream.endsAt) - Date.parse(stream.startedAt)).toBe(14 * HOUR);

  // Two persistent inputs, named for the team.
  const camera = inputNamed(owner.teamId, 'camera');
  const view = inputNamed(owner.teamId, 'view');
  expect(camera).toBeDefined();
  expect(view).toBeDefined();
  // One broadcast, bound to the channel's stream, fed by a live output from the view input.
  expect(broadcasts()).toHaveLength(1);
  const [broadcast] = broadcasts();
  expect(broadcast!.boundTo).toMatch(/^stream-/);
  const info = fakes.youtube.streams.get(broadcast!.boundTo!)!;
  expect(fakes.stream.liveOutputs.get(view!)).toEqual([
    { uid: expect.any(String), url: info.rtmpsUrl, streamKey: info.streamKey },
  ]);
  expect(stream.youtube).toEqual({
    broadcastId: broadcast!.id,
    watchUrl: `https://www.youtube.com/watch?v=${broadcast!.id}`,
    channelTitle: 'Wildcats Volleyball',
    channelThumbnail: 'https://yt3.example/wildcats.jpg',
  });
  // The container, with no credential in its environment.
  expect(fakes.container.starts).toEqual([
    {
      CONTROL_PLANE_URL: 'http://api.internal/',
      HOME_TOKEN: 'outbound-intercept-only-not-a-secret',
      VIDEO_PROFILE: '1080p30',
      SCORE_DELAY_MS: '7000',
      LOG_LEVEL: 'info',
    },
  ]);
  expect(fakes.container.startInstances).toEqual(['standard-4']);
  expect(await count('live_slots')).toBe(1);

  const again = await startStream(owner);
  expect(again.status).toBe(409);
  expect(await body(again)).toEqual({ error: 'stream_live' });
  expect(fakes.container.starts).toHaveLength(1);
  expect(broadcasts()).toHaveLength(1);
});

it('without a YouTube channel the stream still starts', async () => {
  const owner = await ownerWithTeam(h);
  const started = await startStream(owner);
  expect(started.status).toBe(200);
  const { stream } = await body(started);
  expect(stream).toMatchObject({ state: 'starting', youtube: null });
  expect(fakes.stream.calls).not.toContain('addOutput');
  expect(fakes.youtube.calls).toEqual([]);
  expect(fakes.container.running).toBe(true);
  expect(fakes.stream.inputs.size).toBe(2);
});

it('a YouTube failure refuses the start and leaves nothing running', async () => {
  const owner = await liveReadyTeam(h);
  fakes.youtube.revoked.add('refresh-owner');
  const refused = await startStream(owner);
  expect(refused.status).toBe(409);
  expect(await body(refused)).toEqual({ error: 'youtube_needs_reconnect' });
  expect(fakes.container.starts).toEqual([]);
  expect(await count('live_slots')).toBe(0);
  expect(fakes.stream.calls).not.toContain('addOutput');
  expect((await streamOf(owner)).state).toBe('off');
  const view = await body(
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) }),
  );
  expect(view.youtube.status).toBe('needs_reconnect');
});

it('a failed live output undoes the broadcast', async () => {
  const owner = await liveReadyTeam(h);
  fakes.stream.failAddOutput = true;
  const failed = await startStream(owner);
  expect(failed.status).toBe(409);
  expect(await body(failed)).toEqual({ error: 'stream_unavailable' });
  expect(broadcasts().map((b) => b.state)).toEqual(['deleted']);
  expect(fakes.container.starts).toEqual([]);
  expect(await count('live_slots')).toBe(0);
  expect((await streamOf(owner)).state).toBe('off');
});

it('with the service cap full, a start makes no YouTube calls', async () => {
  const owner = await liveReadyTeam(h);
  const now = Date.now();
  for (let i = 0; i < Number(env.LIVE_STREAM_CAP); i++)
    await env.DB.prepare('INSERT INTO live_slots VALUES(?,?,?,?)')
      .bind(`other-${i}`, 't', now, now)
      .run();
  const before = [...fakes.youtube.calls];
  const busy = await startStream(owner);
  expect(busy.status).toBe(409);
  expect(await body(busy)).toEqual({ error: 'busy' });
  expect(fakes.youtube.calls).toEqual(before);
  expect(fakes.stream.calls).not.toContain('addOutput');
  expect(fakes.container.starts).toEqual([]);
  expect((await streamOf(owner)).state).toBe('off');

  await env.DB.prepare("DELETE FROM live_slots WHERE stream_id='other-0'").run();
  expect((await startStream(owner)).status).toBe(200);
});

it('titles the broadcast from the next match’s tournament, else the team and date', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  expect(broadcasts()[0]!.title).toMatch(/^Wildcats · [A-Z][a-z]{2} \d{1,2}$/);
  await endStream(owner);
  await h.json(
    `/v1/teams/${owner.teamId}/matches`,
    { ...fixture.creation, id: 'game-1', deviceId: 'score-phone', start: false },
    { headers: h.auth(owner.token) },
  );
  await startStream(owner);
  expect(broadcasts()[1]!.title).toBe('Winter Classic · Wildcats');
});

// --------------------------------------------------------------- owner controls

it('only an owner ends, extends or changes the camera setting', async () => {
  const owner = await liveReadyTeam(h);
  const member = await memberOf(owner);
  expect((await startStream(member)).status).toBe(200);
  for (const [path, method, payload] of [
    ['/end', 'POST', {}],
    ['/extend', 'POST', {}],
    ['', 'PATCH', { showCameraBetweenMatches: true }],
  ] as const) {
    const refused = await streamCall(member, path, method, payload);
    expect(refused.status).toBe(403);
    expect(await body(refused)).toEqual({ error: 'owner_required' });
  }
  // A client cannot claim the role itself.
  const spoofed = await h.call(`/v1/teams/${owner.teamId}/stream/end`, {
    method: 'POST',
    headers: { ...h.auth(member.token), 'x-scorebug-role': 'owner' },
  });
  expect(spoofed.status).toBe(403);
  expect((await streamOf(owner)).state).toBe('starting');

  const changed = await streamCall(owner, '', 'PATCH', { showCameraBetweenMatches: true });
  expect(changed.status).toBe(200);
  expect((await body(changed)).stream.showCameraBetweenMatches).toBe(true);
  expect((await streamCall(owner, '', 'PATCH', { showCameraBetweenMatches: 'yes' })).status).toBe(
    400,
  );
});

it('ending completes the broadcast, removes the output and keeps the inputs', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  // YouTube went live once video arrived.
  broadcasts()[0]!.state = 'live';
  const ended = await endStream(owner);
  expect(ended.status).toBe(200);
  expect((await body(ended)).stream).toMatchObject({
    id: null,
    state: 'off',
    startedAt: null,
    endsAt: null,
    youtube: null,
  });
  expect(broadcasts()[0]!.state).toBe('complete');
  expect(fakes.stream.calls).toContain('deleteOutput');
  expect(fakes.stream.liveOutputs.get(inputNamed(owner.teamId, 'view')!)).toEqual([]);
  expect(fakes.container.running).toBe(false);
  expect(fakes.container.stops).toBe(1);
  expect(await count('live_slots')).toBe(0);
  expect(fakes.stream.inputs.size).toBe(2);
  expect(fakes.stream.deleted).toEqual([]);

  // The next start reuses the same inputs.
  const inputs = [...fakes.stream.inputs.keys()];
  expect((await startStream(owner)).status).toBe(200);
  expect([...fakes.stream.inputs.keys()]).toEqual(inputs);
  expect(fakes.stream.calls.filter((call) => call === 'createInput')).toHaveLength(2);
  // Ending a stream that is off changes nothing.
  await endStream(owner);
  expect((await endStream(owner)).status).toBe(200);
});

it('a failed output removal at end leaves exactly one output after a restart', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.failDeleteOutput = true;
  expect((await endStream(owner)).status).toBe(200);
  expect((await streamOf(owner)).state).toBe('off');
  expect(fakes.stream.liveOutputs.get(view)).toHaveLength(1);
  fakes.stream.failDeleteOutput = false;
  expect((await startStream(owner)).status).toBe(200);
  const [broadcast] = broadcasts().slice(-1);
  const info = fakes.youtube.streams.get(broadcast!.boundTo!)!;
  expect(fakes.stream.liveOutputs.get(view)).toEqual([
    { uid: expect.any(String), url: info.rtmpsUrl, streamKey: info.streamKey },
  ]);
});

it('a container that fails to stop still releases the slot and completes the broadcast', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  broadcasts()[0]!.state = 'live';
  fakes.container.failStop = true;
  expect((await endStream(owner)).status).toBe(200);
  expect((await streamOf(owner)).state).toBe('off');
  expect(await count('live_slots')).toBe(0);
  expect(broadcasts()[0]!.state).toBe('complete');
  expect(fakes.stream.liveOutputs.get(inputNamed(owner.teamId, 'view')!)).toEqual([]);
});

it('the sweep removes a leftover output while the stream is off', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.failDeleteOutput = true;
  await endStream(owner);
  expect(fakes.stream.liveOutputs.get(view)).toHaveLength(1);
  fakes.stream.failDeleteOutput = false;
  const result = await sweep(env, mediaAdapters(env));
  expect(result.failedTeams).toBe(0);
  expect(fakes.stream.liveOutputs.get(view)).toEqual([]);
  expect(fakes.stream.inputs.has(view)).toBe(true);
});

it('the cap ends a forgotten stream', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  broadcasts()[0]!.state = 'live';
  const started = await streamOf(owner);
  const extendOff = async () => {
    const response = await streamCall(owner, '/extend');
    return { status: response.status, body: await body(response) };
  };

  await age(owner.teamId, 13.5 * HOUR);
  await runDurableObjectAlarm(team(owner.teamId));
  const warned = await streamOf(owner);
  expect(warned).toMatchObject({ state: 'starting', endingSoon: true });

  const extended = (await extendOff()).body.stream;
  expect(Date.parse(extended.endsAt)).toBe(Date.parse(warned.endsAt) + 2 * HOUR);
  expect(extended.endingSoon).toBe(false);
  expect(extended.startedAt).toBe(warned.startedAt);
  expect(Date.parse(started.endsAt) - Date.parse(warned.endsAt)).toBe(13.5 * HOUR);

  await age(owner.teamId, 2.5 * HOUR + 1);
  await runDurableObjectAlarm(team(owner.teamId));
  expect((await streamOf(owner)).state).toBe('off');
  expect(broadcasts()[0]!.state).toBe('complete');
  expect(fakes.stream.liveOutputs.get(inputNamed(owner.teamId, 'view')!)).toEqual([]);
  expect(fakes.container.running).toBe(false);
  expect(await count('live_slots')).toBe(0);
  expect(fakes.stream.inputs.size).toBe(2);
  // Nothing left to extend.
  expect(await extendOff()).toEqual({ status: 409, body: { error: 'stream_off' } });
});

it('the alarm restarts a crashed container while live', async () => {
  const owner = await ownerWithTeam(h);
  await startStream(owner);
  await runDurableObjectAlarm(team(owner.teamId));
  expect(fakes.container.renews).toBe(1);
  fakes.container.running = false;
  await runDurableObjectAlarm(team(owner.teamId));
  expect(fakes.container.running).toBe(true);
  expect(fakes.container.starts).toHaveLength(2);
  // Off: the alarm leaves the container alone and stops rescheduling.
  await endStream(owner);
  await fireCleanup(owner.teamId);
  expect(await runDurableObjectAlarm(team(owner.teamId))).toBe(false);
  expect(fakes.container.starts).toHaveLength(2);
});

// --------------------------------------------------------------------- on air

type Seat = { session: string; credential: Json; snapshot: Json };
let commands = 0;
async function command(seat: Seat, operation: Json): Promise<Json> {
  const response = await h.json(
    `/v1/matches/${seat.snapshot.id}/commands`,
    {
      commandId: `command-${++commands}`,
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
  return outcome;
}
async function upcoming(owner: Person, id: string, scheduledAt: string | null): Promise<Seat> {
  const created = await h.json(
    `/v1/teams/${owner.teamId}/matches`,
    { ...fixture.creation, id, deviceId: 'score-phone', start: false, scheduledAt },
    { headers: h.auth(owner.token) },
  );
  expect(created.status).toBe(201);
  return { ...((await body(created)) as Seat), session: owner.token };
}

it('start match and the first point put a match on air; match end clears it', async () => {
  const owner = await ownerWithTeam(h);
  const a = await upcoming(owner, 'a', '2026-12-07T17:00:00Z');
  const b = await upcoming(owner, 'b', '2026-12-07T18:00:00Z');
  expect(await streamOf(owner)).toMatchObject({ onAirMatchId: null, nextMatchId: 'a' });

  const started = await command(a, { type: 'start_match' });
  expect(started.stream).toMatchObject({ onAirMatchId: 'a', nextMatchId: 'b' });
  const ended = await command(a, { type: 'end_match', reason: 'Done' });
  expect(ended.stream).toMatchObject({ onAirMatchId: null, nextMatchId: 'b' });
  const point = await command(b, { type: 'award_point', side: 'home' });
  expect(point.stream).toMatchObject({ onAirMatchId: 'b', nextMatchId: null });
  expect(await streamOf(owner)).toMatchObject({ state: 'off', onAirMatchId: 'b' });
});

it('a point on an active match takes the air only when nothing is on air', async () => {
  const owner = await ownerWithTeam(h);
  const a = await upcoming(owner, 'a', null);
  const b = await upcoming(owner, 'b', null);
  await command(a, { type: 'start_match' });
  expect((await command(b, { type: 'start_match' })).stream.onAirMatchId).toBe('b');
  expect((await command(a, { type: 'award_point', side: 'home' })).stream.onAirMatchId).toBe('b');
  expect((await command(b, { type: 'end_match', reason: 'Done' })).stream.onAirMatchId).toBeNull();
  // A style change is not scoring.
  const styled = await command(a, { type: 'set_scorebug_style', style: 'setCard' });
  expect(styled.stream.onAirMatchId).toBeNull();
  expect((await command(a, { type: 'award_point', side: 'home' })).stream.onAirMatchId).toBe('a');
});

it('match reads carry the team stream', async () => {
  const owner = await ownerWithTeam(h);
  const seat = await upcoming(owner, 'game-1', null);
  const read = await h.call('/v1/matches/game-1', {
    headers: { ...h.auth(seat.credential.token), 'x-scorebug-session': seat.session },
  });
  expect((await body(read)).stream).toMatchObject({ state: 'off', nextMatchId: 'game-1' });
  await startStream(owner);
  const live = await h.call('/v1/matches/game-1', {
    headers: { ...h.auth(seat.credential.token), 'x-scorebug-session': seat.session },
  });
  expect((await body(live)).stream.state).toBe('starting');
});

// ------------------------------------------------------- deletion and the sweep

const deleteAccount = (token: string) =>
  h.call('/v1/me', { method: 'DELETE', headers: h.auth(token) });

it('deleting the team ends the stream and deletes both inputs', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  broadcasts()[0]!.state = 'live';
  expect((await deleteAccount(owner.token)).status).toBe(204);
  expect(fakes.container.running).toBe(false);
  expect(fakes.stream.inputs.size).toBe(0);
  expect(fakes.stream.deleted).toHaveLength(2);
  expect(broadcasts()[0]!.state).toBe('complete');
  expect(h.google.revoked).toEqual(['refresh-owner']);
  for (const table of ['youtube_connections', 'youtube_grants', 'live_slots', 'teams', 'people'])
    expect(await count(table)).toBe(0);
});

it("a team that stays drops the deleted owner's channel and keeps streaming", async () => {
  const owner = await liveReadyTeam(h);
  const member = await memberOf(owner);
  await startStream(owner);
  expect((await deleteAccount(owner.token)).status).toBe(204);
  expect(fakes.youtube.calls).toContain('endBroadcast');
  expect(fakes.stream.liveOutputs.get(inputNamed(owner.teamId, 'view')!)).toEqual([]);
  const stream = await streamOf(member);
  expect(stream).toMatchObject({ state: 'starting', youtube: null });
  expect(fakes.container.running).toBe(true);
  // The new owner ends it; nothing is left for YouTube.
  expect((await endStream(member)).status).toBe(200);
  expect(fakes.youtube.calls.filter((call) => call === 'endBroadcast')).toHaveLength(1);
  // A new channel makes the next stream's broadcast.
  const { claimed } = await connectYouTube(h, member.token, { refreshToken: 'refresh-parent' });
  const { connection } = await body(claimed);
  await setTeamChannel(h, member.token, owner.teamId, connection.id);
  expect((await body(await startStream(member))).stream.youtube).not.toBeNull();
  expect(broadcasts()).toHaveLength(2);
});

it('a failed Google revoke does not stop the deletion', async () => {
  const owner = await liveReadyTeam(h);
  h.google.revokeFails = true;
  expect((await deleteAccount(owner.token)).status).toBe(204);
  expect(await count('youtube_connections')).toBe(0);
});

it('the daily sweep keeps the team’s inputs and deletes leftovers', async () => {
  const owner = await ownerWithTeam(h);
  await startStream(owner);
  const old = Date.now() - 2 * HOUR;
  const leftover = fakes.stream.add(`scorebug:${owner.teamId}:old-game`, old);
  const stranger = fakes.stream.add('not-scorebug', old);
  for (const input of fakes.stream.inputs.values()) input.createdAt = old;
  const result = await sweep(env, mediaAdapters(env));
  expect(result).toMatchObject({ deletedInputs: 1, failedTeams: 0 });
  expect(fakes.stream.deleted).toEqual([leftover]);
  expect(fakes.stream.inputs.has(stranger)).toBe(true);
  expect(inputNamed(owner.teamId, 'camera')).toBeDefined();
  expect(inputNamed(owner.teamId, 'view')).toBeDefined();
  expect(fakes.container.running).toBe(true);
});

// ------------------------------------------------------------- viewing and recordings

it('the view input records and the camera input does not', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  expect(fakes.stream.created).toEqual([
    { name: teamInputName(owner.teamId, 'camera'), record: false },
    { name: teamInputName(owner.teamId, 'view'), record: true },
  ]);
  expect(fakes.stream.recordingSets).toEqual([]);
});

it('a view input that does not record is switched on at the next start', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  await endStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  const camera = inputNamed(owner.teamId, 'camera')!;
  fakes.stream.inputs.get(view)!.recording = false;
  await startStream(owner);
  expect(fakes.stream.recordingSets).toEqual([{ uid: view, record: true }]);
  expect(fakes.stream.inputs.get(view)!.recording).toBe(true);
  expect(fakes.stream.inputs.get(camera)!.recording).toBe(false);
});

/** The stored recordings cleanup: when it is due and how many tries it has had. */
async function cleanup(teamId: string, change?: (due: Json) => void): Promise<Json | null> {
  return runInDurableObject(team(teamId), async (_instance: TeamObject, state) => {
    const row = state.storage.sql
      .exec<{ data: string }>('SELECT data FROM team_stream WHERE id=1')
      .one();
    const data = JSON.parse(row.data) as Json;
    if (change && data.recordings) {
      change(data.recordings);
      state.storage.sql.exec('UPDATE team_stream SET data=? WHERE id=1', JSON.stringify(data));
    }
    return data.recordings ?? null;
  });
}
const fireCleanup = async (teamId: string) => {
  await cleanup(teamId, (due) => (due.dueAt = 0));
  return runDurableObjectAlarm(team(teamId));
};

it('ending schedules the recordings cleanup two minutes out instead of deleting at once', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.recordings.set(view, ['v1']);
  const before = Date.now();
  await endStream(owner);
  expect(fakes.stream.calls).not.toContain('deleteRecordings');
  const due = await cleanup(owner.teamId);
  expect(due).toMatchObject({ attempts: 0 });
  expect(due!.dueAt).toBeGreaterThanOrEqual(before + 2 * 60 * 1000);
  expect(due!.dueAt).toBeLessThan(Date.now() + 2 * 60 * 1000 + 1000);
});

it('the alarm deletes the recordings once the stream has stopped, then stops', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.recordings.set(view, ['v1', 'v2']);
  await endStream(owner);
  expect(fakes.stream.deletedRecordings).toEqual([]);
  expect(await fireCleanup(owner.teamId)).toBe(true);
  expect(fakes.stream.deletedRecordings).toEqual(['v1', 'v2']);
  expect(fakes.stream.containerRunningAtDelete).toEqual([false]);
  expect(await cleanup(owner.teamId)).toBeNull();
  expect(await runDurableObjectAlarm(team(owner.teamId))).toBe(false);
});

it('recordings still in progress reschedule the cleanup, three tries in all', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  await endStream(owner);
  fakes.stream.pendingRecordings = 1;
  const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
  // Each retry is its own alarm.
  expect(await fireCleanup(owner.teamId)).toBe(true);
  expect(await cleanup(owner.teamId)).toMatchObject({ attempts: 1 });
  expect(await fireCleanup(owner.teamId)).toBe(true);
  expect(await cleanup(owner.teamId)).toMatchObject({ attempts: 2 });
  expect(await fireCleanup(owner.teamId)).toBe(true);
  expect(await cleanup(owner.teamId)).toBeNull();
  expect(fakes.stream.calls.filter((call) => call === 'deleteRecordings')).toHaveLength(3);
  expect(errors.mock.calls.some(([first]) => first === 'recordings_pending')).toBe(true);
  errors.mockRestore();
});

it('an alarm before the cleanup is due re-arms it', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.recordings.set(view, ['v1']);
  await endStream(owner);
  // Too early: nothing is deleted, but the cleanup is still scheduled.
  expect(await runDurableObjectAlarm(team(owner.teamId))).toBe(true);
  expect(fakes.stream.deletedRecordings).toEqual([]);
  expect(await fireCleanup(owner.teamId)).toBe(true);
  expect(fakes.stream.deletedRecordings).toEqual(['v1']);
});

it('a failing recordings cleanup is logged and the alarm still completes', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  await endStream(owner);
  fakes.stream.failDeleteRecordings = true;
  const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
  await expect(fireCleanup(owner.teamId)).resolves.toBe(true);
  expect(errors.mock.calls.some(([first]) => first === 'recordings_cleanup_failed')).toBe(true);
  expect(await cleanup(owner.teamId)).toMatchObject({ attempts: 1 });
  errors.mockRestore();
});

it('a failure in the recordings cleanup does not stop the end', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  fakes.stream.failDeleteRecordings = true;
  expect((await endStream(owner)).status).toBe(200);
  expect((await streamOf(owner)).state).toBe('off');
  expect(fakes.container.running).toBe(false);
});

it('the sweep deletes recordings while the stream is off', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  await endStream(owner);
  const view = inputNamed(owner.teamId, 'view')!;
  fakes.stream.recordings.set(view, ['left']);
  await sweep(env, mediaAdapters(env));
  expect(fakes.stream.deletedRecordings).toEqual(['left']);
});

it('the stream view has a poster only while live', async () => {
  const owner = await liveReadyTeam(h);
  const started = await body(await startStream(owner));
  expect((await streamOf(owner)).posterUrl).toBeNull();
  const status = await team(owner.teamId).workerApi(
    'POST',
    '/v1/worker/status',
    WORKER_AUTH,
    JSON.stringify({ streamId: started.stream.id, output: 'live', camera: 'absent', frames: 1 }),
  );
  expect(status.status).toBe(204);
  const view = inputNamed(owner.teamId, 'view')!;
  expect(await streamOf(owner)).toMatchObject({
    state: 'live',
    posterUrl: `https://customer-x.cloudflarestream.example/${view}/thumbnails/thumbnail.jpg?height=360`,
  });
  await endStream(owner);
  expect((await streamOf(owner)).posterUrl).toBeNull();
});

it('a failed recordings delete in the sweep is logged and the sweep still returns', async () => {
  const owner = await liveReadyTeam(h);
  await startStream(owner);
  await endStream(owner);
  fakes.stream.failDeleteRecordings = true;
  const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
  const result = await sweep(env, mediaAdapters(env));
  expect(result).toMatchObject({ failedTeams: 0 });
  expect(errors.mock.calls.some(([first]) => first === 'sweep_recordings_failed')).toBe(true);
  errors.mockRestore();
});

it('the team page plays the view input once live, with a 720 poster', async () => {
  const owner = await liveReadyTeam(h);
  const playback = () =>
    runInDurableObject(team(owner.teamId), async (instance: TeamObject) =>
      instance.stream.viewPlayback(),
    );
  expect(await playback()).toBeNull();
  const started = await body(await startStream(owner));
  await team(owner.teamId).workerApi(
    'POST',
    '/v1/worker/status',
    WORKER_AUTH,
    JSON.stringify({ streamId: started.stream.id, output: 'live', camera: 'absent', frames: 1 }),
  );
  const view = inputNamed(owner.teamId, 'view')!;
  const base = `https://customer-x.cloudflarestream.example/${view}`;
  expect(await playback()).toEqual({
    hlsUrl: `${base}/manifest/video.m3u8`,
    posterUrl: `${base}/thumbnails/thumbnail.jpg?height=720`,
  });
});
