import { env } from 'cloudflare:test';
import { beforeEach, expect, it } from 'vitest';
import fixture from '../../../packages/protocol/fixtures/match-v1.json';
import { Directory } from '../src/worker/directory.js';
import { freshIp, harness, invite, ownerWithTeam, type Harness, count } from './helpers.js';

let h: Harness;
beforeEach(() => {
  h = harness();
});
const post = (token: string, path: string, body: unknown = {}) =>
  h.json('/v1/' + path, body, { headers: h.auth(token) });
const get = (token: string, path: string) => h.call('/v1/' + path, { headers: h.auth(token) });
const remove = (token: string, path: string) =>
  h.call('/v1/' + path, { method: 'DELETE', headers: h.auth(token) });
const permit = async (token: string) => {
  const response = await post(token, 'me/approvals/code', { guardianConsent: true });
  expect(response.status).toBe(201);
  return ((await response.json()) as { code: string }).code;
};
async function device(enrollment: unknown) {
  const { challenge } = (await (
    await h.call('/v1/auth/device/challenge', { method: 'POST' })
  ).json()) as { challenge: string };
  return h.json(
    '/v1/auth/device',
    { ...(await h.attestedDevice(challenge)), enrollment },
    { headers: { 'cf-connecting-ip': freshIp() } },
  );
}
const teen = (code: string) => ({ band: 'teen', code, accept: true });
async function approved(parent: string) {
  const response = await device(teen(await permit(parent)));
  expect(response.status).toBe(201);
  return (await response.json()) as { token: string; person: { id: string; access: string } };
}
it('requires an age band and agreement before device registration and a linked adult to approve', async () => {
  for (const input of [
    undefined,
    { band: 'child', accept: true },
    { band: 'adult', accept: false },
    { band: 'teen', accept: true },
  ])
    expect((await device(input)).status).toBe(400);
  expect(await count('people')).toBe(0);
  const adult = await h.device();
  expect((await post(adult.token, 'me/approvals/code', { guardianConsent: true })).status).toBe(
    403,
  );
  const parent = await h.signIn('parent@example.com');
  expect((await post(parent.token, 'me/approvals/code', {})).status).toBe(400);
  const expired = await permit(parent.token);
  h.clock.now += 16 * 60000;
  expect((await device(teen(expired))).status).toBe(409);
  const cancelled = await permit(parent.token);
  expect((await remove(parent.token, 'me/approvals/code')).status).toBe(204);
  expect((await device(teen(cancelled))).status).toBe(409);
  const code = await permit(parent.token);
  expect((await device(teen(code))).status).toBe(201);
  expect((await device(teen(code))).status).toBe(409);
  expect(await count('people')).toBe(3);
});
it('lets approved teens join and score but never administer, film, broadcast, approve or self-upgrade', async () => {
  const owner = await ownerWithTeam(h);
  const child = await approved(owner.token);
  expect(child.person.access).toBe('teen');
  const { token } = child;
  const path = 'teams/' + owner.teamId;
  const { code } = await invite(h, owner.token, owner.teamId);
  expect((await post(token, 'team-invites/accept', { code })).status).toBe(200);
  expect((await get(token, path + '/schedule')).status).toBe(200);
  for (const endpoint of [
    'teams',
    path + '/matches',
    path + '/schedule/order',
    path + '/invites',
    path + '/stream/start',
    path + '/stream/end',
    path + '/camera',
    path + '/camera/heartbeat',
    'youtube/connect',
    'youtube/connections',
    'me/approvals/code',
  ])
    expect((await post(token, endpoint)).status, endpoint).toBe(403);
  expect((await post(token, 'me/access', { band: 'adult', accept: true })).status).toBe(409);
  const match = await post(owner.token, path + '/matches', { ...fixture.creation, id: 'age-game' });
  expect(match.status).toBe(201);
  expect((await post(token, path + '/matches/age-game/join', { deviceId: 'member' })).status).toBe(
    200,
  );
  const join = await post(owner.token, path + '/matches/age-game/invites');
  const body = { code: ((await join.json()) as { code: string }).code, deviceId: 'second' };
  expect((await h.json('/v1/invites/redeem', body)).status).toBe(401);
  const result = await post(token, 'invites/redeem', body);
  expect(result.status).toBe(200);
  const { credential } = (await result.json()) as { credential: { token: string } };
  const score = () =>
    h.call('/v1/matches/age-game/scoring', {
      headers: { ...h.auth(credential.token), 'x-scorebug-session': token },
    });
  expect((await score()).status).toBe(200);
  const approvals = 'me/approvals/teens';
  expect(await (await get(owner.token, approvals)).json()).toMatchObject({
    teens: [{ id: child.person.id }],
  });
  const revoke = approvals + '/' + child.person.id;
  expect((await remove((await h.signIn('other@example.com')).token, revoke)).status).toBe(404);
  expect((await remove(owner.token, revoke)).status).toBe(204);
  expect((await score()).status).toBe(403);
  expect((await get(token, path + '/schedule')).status).toBe(403);
  expect(await (await get(token, 'me')).json()).toMatchObject({
    person: { access: 'revoked' },
    teams: [],
  });
  expect((await post(token, 'me/access', { band: 'adult', accept: true })).status).toBe(409);
  expect((await post(token, 'me/access', teen(await permit(owner.token)))).status).toBe(200);
  expect((await score()).status).toBe(200);
});
it('holds old accounts for enrollment and preserves deletion access even after withdrawal', async () => {
  const dir = new Directory(env.DB);
  const person = await dir.createDevicePerson();
  const token = await dir.createSession(person.id, null);
  expect((await post(token, 'teams', { name: 'Wildcats' })).status).toBe(403);
  const parent = await h.signIn('parent@example.com');
  expect((await post(token, 'me/access', teen(await permit(parent.token)))).status).toBe(200);
  expect((await remove(parent.token, 'me')).status).toBe(204);
  expect((await dir.person(person.id))?.access).toBe('revoked');
  expect((await remove(token, 'me')).status).toBe(204);
});
it('does not promote a teen on owner deletion or merge an adult identity into a teen account', async () => {
  const owner = await ownerWithTeam(h);
  const parent = await h.signIn('parent@example.com');
  const child = await approved(parent.token);
  const { code } = await invite(h, owner.token, owner.teamId);
  await post(child.token, 'team-invites/accept', { code });
  await expect(h.signIn('owner@example.com', { token: child.token })).rejects.toThrow('409');
  expect((await remove(owner.token, 'me')).status).toBe(204);
  expect(await new Directory(env.DB).paused(owner.teamId)).toBe(true);
  expect(await new Directory(env.DB).membership(owner.teamId, child.person.id)).toBe('member');
});
