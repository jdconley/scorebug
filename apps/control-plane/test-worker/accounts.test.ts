import { env } from 'cloudflare:test';
import { expect, it } from 'vitest';
import { Directory, type VerifiedIdentity } from '../src/worker/directory.js';

const dir = () => new Directory(env.DB);
const apple = (overrides: Partial<VerifiedIdentity> = {}): VerifiedIdentity => ({
  provider: 'apple',
  subject: 'apple-sub-1',
  email: 'jd@privaterelay.appleid.com',
  emailVerified: true,
  name: 'JD',
  picture: null,
  ...overrides,
});

it('a device person has no email and no identities', async () => {
  const person = await dir().createDevicePerson();
  expect(person).toEqual({ id: person.id, email: null, name: null, picture: null });
  expect(await dir().identities(person.id)).toEqual([]);
});

it('addIdentity fills empty fields and never overwrites the email', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  const linked = await d.addIdentity(person.id, apple());
  expect(linked).toMatchObject({ email: 'jd@privaterelay.appleid.com', name: 'JD' });
  const again = await d.addIdentity(
    person.id,
    apple({ provider: 'google', subject: 'g-1', email: 'jd@example.com', name: 'Other' }),
  );
  expect(again).toMatchObject({ email: 'jd@privaterelay.appleid.com', name: 'JD' });
  expect(await d.identities(person.id)).toEqual([
    { provider: 'apple', email: 'jd@privaterelay.appleid.com' },
    { provider: 'google', email: 'jd@example.com' },
  ]);
});

it('an unverified email is not kept as the contact email', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  expect((await d.addIdentity(person.id, apple({ emailVerified: false }))).email).toBeNull();
});

it('identityOwner finds the person an identity belongs to', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  expect(await d.identityOwner('apple', 'apple-sub-1')).toBeNull();
  await d.addIdentity(person.id, apple());
  expect(await d.identityOwner('apple', 'apple-sub-1')).toBe(person.id);
  expect(await d.identityOwner('google', 'apple-sub-1')).toBeNull();
});

it('one identity per provider per person', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  await d.addIdentity(person.id, apple());
  await expect(d.addIdentity(person.id, apple({ subject: 'apple-sub-2' }))).rejects.toThrow();
});

it('claimAttestKey is single use', async () => {
  const d = dir();
  expect(await d.claimAttestKey('key-1')).toBe(true);
  expect(await d.claimAttestKey('key-1')).toBe(false);
  expect(await d.claimAttestKey('key-2')).toBe(true);
});

it('a ticket carries an identity, once, for its challenge', async () => {
  const d = dir();
  const ticket = await d.createTicket(apple({ provider: 'google', subject: 'g-1' }), 'challenge-a');
  expect(await d.redeemTicket(ticket, 'challenge-b')).toBeNull();
  expect(await d.redeemTicket(ticket, 'challenge-a')).toMatchObject({
    provider: 'google',
    subject: 'g-1',
  });
  expect(await d.redeemTicket(ticket, 'challenge-a')).toBeNull();
});

it('renamePerson sets and clears the name', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  expect((await d.renamePerson(person.id, 'Sam')).name).toBe('Sam');
  expect((await d.renamePerson(person.id, null)).name).toBeNull();
});

it('deletePerson removes the identities too', async () => {
  const d = dir();
  const person = await d.createDevicePerson();
  await d.addIdentity(person.id, apple());
  await d.deletePerson((await d.person(person.id))!, []);
  expect(await d.identityOwner('apple', 'apple-sub-1')).toBeNull();
});
