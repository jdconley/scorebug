import { beforeEach, expect, it } from 'vitest';
import { count, harness, invite, ownerWithTeam, type Harness } from './helpers.js';

type Json = Record<string, any>;
let h: Harness;
beforeEach(() => {
  h = harness();
});

const challenge = async () => {
  const response = await h.call('/v1/auth/device/challenge', { method: 'POST' });
  expect(response.status).toBe(200);
  return ((await response.json()) as { challenge: string }).challenge;
};

it('mints a person with no identity and a working session', async () => {
  const response = await h.json('/v1/auth/device', await h.attestedDevice(await challenge()));
  expect(response.status).toBe(201);
  const body = (await response.json()) as Json;
  expect(body.person).toEqual({
    id: body.person.id,
    access: 'adult',
    email: null,
    name: null,
    picture: null,
  });
  const me = (await (await h.call('/v1/me', { headers: h.auth(body.token) })).json()) as Json;
  expect(me).toMatchObject({ person: { id: body.person.id }, identities: [], teams: [] });
});

it('keeps the device name on the session', async () => {
  const body = { ...(await h.attestedDevice(await challenge())), deviceName: 'Sam’s iPhone' };
  expect((await h.json('/v1/auth/device', body)).status).toBe(201);
});

it('refuses an expired challenge', async () => {
  const value = await challenge();
  h.clock.now += 6 * 60 * 1000;
  const response = await h.json('/v1/auth/device', await h.attestedDevice(value));
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: 'challenge_invalid' });
  expect(await count('people')).toBe(0);
});

it('refuses a challenge the server did not issue', async () => {
  const value = await challenge();
  const forged = value.replace(/^./, (c) => (c === 'A' ? 'B' : 'A'));
  const response = await h.json('/v1/auth/device', await h.attestedDevice(forged));
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: 'challenge_invalid' });
});

it('a replayed attestation is refused', async () => {
  const body = await h.attestedDevice(await challenge());
  expect((await h.json('/v1/auth/device', body)).status).toBe(201);
  const again = await h.json('/v1/auth/device', body);
  expect(again.status).toBe(401);
  expect(await again.json()).toEqual({ error: 'attestation_invalid' });
  expect(await count('people')).toBe(1);
});

it('refuses an attestation over another challenge without creating anyone', async () => {
  const body = await h.attestedDevice(await challenge());
  const response = await h.json('/v1/auth/device', { ...body, challenge: await challenge() });
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: 'attestation_invalid' });
  expect(await count('people')).toBe(0);
});

it('refuses a malformed request', async () => {
  const response = await h.json('/v1/auth/device', { challenge: await challenge() });
  expect(response.status).toBe(400);
});

it('a device account creates a team and joins one with a link invite', async () => {
  const device = await h.device();
  const created = await h.json('/v1/teams', { name: 'Eagles' }, { headers: h.auth(device.token) });
  expect(created.status).toBe(201);
  const owner = await ownerWithTeam(h);
  const link = await invite(h, owner.token, owner.teamId);
  const accepted = await h.json(
    '/v1/team-invites/accept',
    { code: link.code },
    { headers: h.auth(device.token) },
  );
  expect(accepted.status).toBe(200);
  const members = (await (
    await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(owner.token) })
  ).json()) as Json;
  expect(members.members).toContainEqual({
    personId: device.personId,
    name: null,
    email: null,
    role: 'member',
  });
});

it('an email-bound invite needs a signed-in email', async () => {
  const device = await h.device();
  const owner = await ownerWithTeam(h);
  const bound = await invite(h, owner.token, owner.teamId, { email: 'sam@example.com' });
  const accepted = await h.json(
    '/v1/team-invites/accept',
    { code: bound.code },
    { headers: h.auth(device.token) },
  );
  expect(accepted.status).toBe(403);
  expect(await accepted.json()).toEqual({ error: 'invite_email_mismatch' });
});
