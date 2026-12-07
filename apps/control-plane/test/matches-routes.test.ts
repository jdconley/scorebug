import { afterEach, expect, it } from 'vitest';
import type { MatchRules } from '@scorebug/protocol';
import { applyScoringOperation } from '../src/scoring.js';
import { createTestApp, MEMBER_TOKEN, phoneAuth } from './helpers.js';
const apps: ReturnType<typeof createTestApp>[] = [];
afterEach(() => {
  for (const item of apps.splice(0)) item.matches?.close();
});
const input = {
  id: 'native-game',
  deviceId: 'phone-a',
  teams: {
    home: { name: 'Home', shortName: 'H', color: '#112233' },
    away: { name: 'Away', shortName: 'A', color: '#445566' },
  },
  rules: { bestOf: 3, pointsToWin: 25, decidingPointsToWin: 15, winBy: 2, pointCap: null },
  start: true,
};
function setup() {
  const value = createTestApp();
  apps.push(value);
  return { ...value, token: MEMBER_TOKEN };
}
async function send(
  app: ReturnType<typeof createTestApp>['app'],
  method: string,
  path: string,
  body: unknown,
  token: string,
) {
  return app.request(path, {
    method,
    headers: { ...phoneAuth(token), 'content-type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}
const post = (
  app: ReturnType<typeof createTestApp>['app'],
  path: string,
  body: unknown,
  token: string,
) => send(app, 'POST', path, body, token);
it('creates a match and lists it on the schedule without returning secrets', async () => {
  const { app, token } = setup();
  const response = await post(app, '/v1/matches', input, token);
  expect(response.status).toBe(201);
  const body = await response.json();
  expect(body.snapshot.score.home).toBe(0);
  expect(body.snapshot.status).toBe('active');
  expect(body.credential.role).toBe('score');
  expect(body.credential.token).toHaveLength(43);
  const schedule = await app.request('/v1/matches/schedule', { headers: phoneAuth(token) });
  expect(schedule.status).toBe(200);
  const text = await schedule.text();
  expect(JSON.parse(text)).toMatchObject({
    matches: [{ id: 'native-game', status: 'active' }],
    stream: { state: 'off' },
    defaultRules: input.rules,
  });
  expect(text).not.toMatch(/passphrase|youtubeStreamKey|token/);
  expect(
    (await app.request('/v1/matches/schedule', { headers: phoneAuth(body.credential.token) }))
      .status,
  ).toBe(401);
});
it('creates upcoming matches with schedule details', async () => {
  const { app, token } = setup();
  const response = await post(
    app,
    '/v1/matches',
    {
      ...input,
      start: false,
      scheduledAt: '2026-12-07T09:00:00-08:00',
      tournament: '  Winter Classic ',
      court: 'Court 3',
    },
    token,
  );
  expect(response.status).toBe(201);
  expect((await response.json()).snapshot).toMatchObject({
    status: 'upcoming',
    startedAt: null,
    scheduledAt: '2026-12-07T17:00:00.000Z',
    tournament: 'Winter Classic',
    court: 'Court 3',
    order: 1,
  });
  for (const bad of [
    { court: '   ' },
    { tournament: 'x'.repeat(81) },
    { scheduledAt: '2026-12-07 09:00' },
    { start: undefined },
  ])
    expect((await post(app, '/v1/matches', { ...input, id: 'other', ...bad }, token)).status).toBe(
      400,
    );
});
it('edits, deletes and reorders upcoming matches only', async () => {
  const { app, token } = setup();
  const active = (await (await post(app, '/v1/matches', input, token)).json()).credential;
  const upcoming = { ...input, start: false };
  const first = (await (await post(app, '/v1/matches', { ...upcoming, id: 'up-1' }, token)).json())
    .credential;
  await post(app, '/v1/matches', { ...upcoming, id: 'up-2' }, token);

  const edited = await send(app, 'PATCH', '/v1/matches/up-1', { court: 'Court 1' }, token);
  expect(edited.status).toBe(200);
  expect((await edited.json()).snapshot).toMatchObject({ court: 'Court 1', revision: 1 });
  expect(
    (await send(app, 'PATCH', '/v1/matches/up-1', { court: 'Court 1' }, active.token)).status,
  ).toBe(401);
  expect((await send(app, 'PATCH', '/v1/matches/up-1', { status: 'ended' }, token)).status).toBe(
    400,
  );
  const started = await send(app, 'PATCH', '/v1/matches/native-game', { court: '1' }, token);
  expect(started.status).toBe(409);
  expect(await started.json()).toEqual({ error: 'match_started' });
  expect((await send(app, 'DELETE', '/v1/matches/native-game', undefined, token)).status).toBe(409);

  const reordered = await post(app, '/v1/matches/order', { ids: ['up-2', 'up-1'] }, token);
  expect(reordered.status).toBe(200);
  expect((await reordered.json()).matches.map((m: { id: string }) => m.id)).toEqual([
    'native-game',
    'up-2',
    'up-1',
  ]);
  const refused = await post(app, '/v1/matches/order', { ids: ['native-game'] }, token);
  expect(refused.status).toBe(409);
  expect((await refused.json()).error).toBe('invalid_order');

  expect((await send(app, 'DELETE', '/v1/matches/up-1', undefined, token)).status).toBe(204);
  const gone = await app.request('/v1/matches/up-1', { headers: phoneAuth(first.token) });
  expect(gone.status).toBe(404);
  expect((await send(app, 'DELETE', '/v1/matches/up-1', undefined, token)).status).toBe(404);
});
it('joins as a scorer only', async () => {
  const { app, token } = setup();
  await post(app, '/v1/matches', input, token);
  expect(
    (
      await post(
        app,
        '/v1/matches/native-game/join',
        { deviceId: 'camera', role: 'capture' },
        token,
      )
    ).status,
  ).toBe(400);
  const joined = await post(app, '/v1/matches/native-game/join', { deviceId: 'watch-b' }, token);
  expect(joined.status).toBe(200);
  expect((await joined.json()).credential).toMatchObject({ deviceId: 'watch-b' });
});
it('binds commands to scoped device credentials', async () => {
  const { app, token } = setup();
  const result = await (await post(app, '/v1/matches', input, token)).json();
  const cmd = {
    commandId: 'point-1',
    gameId: input.id,
    deviceId: input.deviceId,
    expectedRevision: 0,
    scorerEpoch: 1,
    issuedAt: new Date().toISOString(),
    operation: { type: 'award_point', side: 'home' },
  };
  const forged = await post(
    app,
    '/v1/matches/native-game/commands',
    { ...cmd, deviceId: 'other' },
    result.credential.token,
  );
  expect(forged.status).toBe(403);
  const applied = await post(app, '/v1/matches/native-game/commands', cmd, result.credential.token);
  expect(applied.status).toBe(200);
  expect((await applied.json()).snapshot.score.home).toBe(1);
  const duplicate = await post(
    app,
    '/v1/matches/native-game/commands',
    cmd,
    result.credential.token,
  );
  expect((await duplicate.json()).snapshot.score.home).toBe(1);
});
it('supports a second native scorer joining, taking over and querying its uncertain command', async () => {
  const { app, token } = setup();
  await post(app, '/v1/matches', input, token);
  const joined = await (
    await post(app, '/v1/matches/native-game/join', { deviceId: 'watch-b' }, token)
  ).json();
  const cmd = {
    commandId: 'takeover-1',
    gameId: input.id,
    deviceId: 'watch-b',
    expectedRevision: 0,
    scorerEpoch: 1,
    issuedAt: new Date().toISOString(),
    operation: { type: 'take_over' },
  };
  const result = await post(app, '/v1/matches/native-game/commands', cmd, joined.credential.token);
  expect(result.status).toBe(200);
  const queried = await app.request('/v1/matches/native-game/commands/takeover-1', {
    headers: phoneAuth(joined.credential.token),
  });
  expect(queried.status).toBe(200);
  expect((await queried.json()).snapshot.scorer.deviceId).toBe('watch-b');
});
it('rejects invalid rules and missing bootstrap authorization', async () => {
  const { app, token } = setup();
  expect((await post(app, '/v1/matches', input, 'invalid')).status).toBe(401);
  expect(
    (await post(app, '/v1/matches', { ...input, rules: { ...input.rules, pointCap: 5 } }, token))
      .status,
  ).toBe(400);
});
it('keeps creation and join credentials stable when a response is lost and retried', async () => {
  const { app, token } = setup();
  const first = await (await post(app, '/v1/matches', input, token)).json();
  const retry = await (await post(app, '/v1/matches', input, token)).json();
  expect(retry.credential).toEqual(first.credential);
  expect(
    (await app.request('/v1/matches/native-game', { headers: phoneAuth(first.credential.token) }))
      .status,
  ).toBe(200);
  const joined = await (
    await post(app, '/v1/matches/native-game/join', { deviceId: 'watch-b' }, token)
  ).json();
  const joinRetry = await (
    await post(app, '/v1/matches/native-game/join', { deviceId: 'watch-b' }, token)
  ).json();
  expect(joinRetry.credential).toEqual(joined.credential);
});
it('rejects match IDs reserved for schedule routes', async () => {
  const { app, token } = setup();
  for (const id of ['schedule', 'order'])
    expect((await post(app, '/v1/matches', { ...input, id }, token)).status).toBe(400);
});
it('sets the scorebug style on create and changes it with a scorer command', async () => {
  const { app, token } = setup();
  const defaulted = await (await post(app, '/v1/matches', input, token)).json();
  expect(defaulted.snapshot.scorebugStyle).toBe('bar');
  const cmd = {
    commandId: 'style-1',
    gameId: input.id,
    deviceId: input.deviceId,
    expectedRevision: 0,
    scorerEpoch: 1,
    issuedAt: new Date().toISOString(),
    operation: { type: 'set_scorebug_style', style: 'setCard' },
  };
  const changed = await post(
    app,
    '/v1/matches/native-game/commands',
    cmd,
    defaulted.credential.token,
  );
  expect(changed.status).toBe(200);
  const outcome = await changed.json();
  expect(outcome.snapshot.scorebugStyle).toBe('setCard');
  expect(outcome.snapshot.revision).toBe(1);
  expect(outcome.snapshot.canUndo).toBe(false);
  const invalid = await post(
    app,
    '/v1/matches/native-game/commands',
    { ...cmd, commandId: 'style-2', operation: { type: 'set_scorebug_style', style: 'giant' } },
    defaulted.credential.token,
  );
  expect(invalid.status).toBe(400);
});
it('accepts an explicit scorebug style on create and rejects unknown styles', async () => {
  const { app, token } = setup();
  expect((await post(app, '/v1/matches', { ...input, scorebugStyle: 'neon' }, token)).status).toBe(
    400,
  );
  const created = await (
    await post(app, '/v1/matches', { ...input, scorebugStyle: 'lowerThird' }, token)
  ).json();
  expect(created.snapshot.scorebugStyle).toBe('lowerThird');
});
it('takes a start time only when the match starts now', async () => {
  const { app, token } = setup();
  const startedAt = new Date(Date.now() - 600_000).toISOString();
  const started = await post(app, '/v1/matches', { ...input, startedAt }, token);
  expect(started.status).toBe(201);
  expect((await started.json()).snapshot.startedAt).toBe(startedAt);
  for (const bad of [
    { ...input, id: 'other', start: false, startedAt },
    { ...input, id: 'other', startedAt: 'yesterday' },
    { ...input, id: 'other', startedAt: null },
  ])
    expect((await post(app, '/v1/matches', bad, token)).status).toBe(400);
});
it('refuses unknown create fields', async () => {
  const { app, token } = setup();
  for (const extra of [{ destinationId: null }, { recordOnly: true }])
    expect((await post(app, '/v1/matches', { ...input, ...extra }, token)).status).toBe(400);
});
it('serves scoring state with history that undo restores, to match credentials only', async () => {
  const { app, token } = setup();
  const result = await (await post(app, '/v1/matches', input, token)).json();
  const cmd = {
    commandId: 'point-1',
    gameId: input.id,
    deviceId: input.deviceId,
    expectedRevision: 0,
    scorerEpoch: 1,
    issuedAt: new Date().toISOString(),
    operation: { type: 'award_point', side: 'home' },
  };
  await post(app, '/v1/matches/native-game/commands', cmd, result.credential.token);
  const read = await app.request('/v1/matches/native-game/scoring', {
    headers: phoneAuth(result.credential.token),
  });
  expect(read.status).toBe(200);
  const body = await read.json();
  expect(body.revision).toBe(1);
  expect(body.scoring.score.home).toBe(1);
  const undone = applyScoringOperation(body.scoring, input.rules as MatchRules, { type: 'undo' });
  expect(undone.score).toEqual(body.scoring.history.at(-1).score);
  expect(undone.score.home).toBe(0);
  const bad = await app.request('/v1/matches/native-game/scoring', {
    headers: phoneAuth('bogus'),
  });
  expect(bad.status).toBe(401);
});
