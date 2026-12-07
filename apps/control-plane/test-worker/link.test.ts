import { env } from 'cloudflare:test';
import { expect, it } from 'vitest';
import { Directory, type VerifiedIdentity } from '../src/worker/directory.js';
import { linkIdentity } from '../src/worker/link.js';
import { count } from './helpers.js';

const dir = () => new Directory(env.DB);
const identity = (overrides: Partial<VerifiedIdentity> = {}): VerifiedIdentity => ({
  provider: 'apple',
  subject: 'apple-1',
  email: 'sam@example.com',
  emailVerified: true,
  name: 'Sam',
  picture: null,
  ...overrides,
});
const teamOf = async (d: Directory, personId: string, name = 'Eagles') =>
  (await d.createTeam(personId, { name, shortName: name, color: '#2563EB' })).id;
const connection = (id: string, personId: string, channelId: string) =>
  env.DB.prepare(
    `INSERT INTO youtube_connections(id,person_id,channel_id,channel_title,refresh_token_enc,status,created_at,updated_at)
    VALUES(?,?,?,'Channel','enc','ready',1,1)`,
  )
    .bind(id, personId, channelId)
    .run();

/** A person who signed in with Apple on another phone. */
async function existing(d: Directory) {
  const person = await d.createDevicePerson();
  await d.addIdentity(person.id, identity());
  return person;
}

it('links a new identity to the device person', async () => {
  const d = dir();
  const device = await d.createDevicePerson();
  const result = await linkIdentity(d, device, identity());
  expect(result).toEqual({
    ok: true,
    person: { id: device.id, email: 'sam@example.com', name: 'Sam', picture: null },
  });
  expect(await d.identities(device.id)).toEqual([{ provider: 'apple', email: 'sam@example.com' }]);
});

it('with no current person, a new identity makes one', async () => {
  const d = dir();
  const result = await linkIdentity(d, null, identity());
  expect(result.ok && (await d.identityOwner('apple', 'apple-1'))).toBe(
    result.ok && result.person.id,
  );
});

it('an identity the current person already has signs them in again', async () => {
  const d = dir();
  const person = await existing(d);
  expect(await linkIdentity(d, person, identity())).toMatchObject({
    ok: true,
    person: { id: person.id },
  });
});

it("signs in to the identity's person and moves the device person's teams", async () => {
  const d = dir();
  const account = await existing(d);
  const device = await d.createDevicePerson();
  const teamId = await teamOf(d, device.id);
  const result = await linkIdentity(d, device, identity());
  expect(result).toMatchObject({ ok: true, person: { id: account.id } });
  expect(await d.membership(teamId, account.id)).toBe('owner');
  expect(await d.person(device.id)).toBeNull();
});

it('merge keeps the higher role on a team both are on', async () => {
  const d = dir();
  const account = await existing(d);
  const device = await d.createDevicePerson();
  const teamId = await teamOf(d, device.id);
  await d.join(teamId, account.id);
  await linkIdentity(d, device, identity());
  expect(await d.members(teamId)).toEqual([
    { personId: account.id, name: 'Sam', email: 'sam@example.com', role: 'owner' },
  ]);
});

it('merge keeps an existing owner role when the device was only a member', async () => {
  const d = dir();
  const account = await existing(d);
  const teamId = await teamOf(d, account.id);
  const device = await d.createDevicePerson();
  await d.join(teamId, device.id);
  await linkIdentity(d, device, identity());
  expect(await d.membership(teamId, account.id)).toBe('owner');
  expect(await d.members(teamId)).toHaveLength(1);
});

it('merge moves an owned team that has other members', async () => {
  const d = dir();
  const account = await existing(d);
  const helper = await d.createDevicePerson();
  const device = await d.createDevicePerson();
  const teamId = await teamOf(d, device.id);
  await d.join(teamId, helper.id);
  await linkIdentity(d, device, identity());
  expect((await d.members(teamId)).map((m) => [m.personId, m.role])).toEqual([
    [account.id, 'owner'],
    [helper.id, 'member'],
  ]);
});

it("merge moves YouTube connections and folds a duplicate channel into the account's", async () => {
  const d = dir();
  const account = await existing(d);
  const device = await d.createDevicePerson();
  const teamId = await teamOf(d, device.id);
  await connection('c-account', account.id, 'UC-shared');
  await connection('c-device-shared', device.id, 'UC-shared');
  await connection('c-device-own', device.id, 'UC-own');
  await env.DB.prepare("UPDATE teams SET youtube_connection_id='c-device-shared' WHERE id=?")
    .bind(teamId)
    .run();
  await linkIdentity(d, device, identity());
  const { results } = await env.DB.prepare(
    'SELECT id, person_id FROM youtube_connections ORDER BY id',
  ).all();
  expect(results).toEqual([
    { id: 'c-account', person_id: account.id },
    { id: 'c-device-own', person_id: account.id },
  ]);
  const team = await env.DB.prepare('SELECT youtube_connection_id FROM teams WHERE id=?')
    .bind(teamId)
    .first();
  expect(team).toEqual({ youtube_connection_id: 'c-account' });
});

it("merge ends the device person's sessions", async () => {
  const d = dir();
  await existing(d);
  const device = await d.createDevicePerson();
  const token = await d.createSession(device.id, 'iPhone');
  await linkIdentity(d, device, identity());
  expect(await d.sessionPerson(token)).toBeNull();
  expect(await count('people')).toBe(1);
});

it('refuses an identity that belongs to someone else when the current person has one', async () => {
  const d = dir();
  await existing(d);
  const other = await d.createDevicePerson();
  await d.addIdentity(other.id, identity({ provider: 'google', subject: 'g-1' }));
  expect(await linkIdentity(d, other, identity())).toEqual({
    ok: false,
    error: 'identity_in_use',
  });
});

it('refuses a second identity from the same provider', async () => {
  const d = dir();
  const person = await existing(d);
  expect(await linkIdentity(d, person, identity({ subject: 'apple-2' }))).toEqual({
    ok: false,
    error: 'provider_linked',
  });
});

it('a verified email joins the teams invited by that email', async () => {
  const d = dir();
  const owner = await d.createDevicePerson();
  const teamId = await teamOf(d, owner.id);
  const now = Date.now();
  await d.insertInvite({
    id: 'inv-1',
    team_id: teamId,
    code_hash: 'hash-1',
    email: 'sam@example.com',
    created_by: owner.id,
    created_at: now,
    expires_at: now + 60_000,
  });
  const device = await d.createDevicePerson();
  await linkIdentity(d, device, identity());
  expect(await d.membership(teamId, device.id)).toBe('member');
  await linkIdentity(
    d,
    null,
    identity({ provider: 'google', subject: 'g-2', emailVerified: false }),
  );
  expect(await d.members(teamId)).toHaveLength(2);
});
