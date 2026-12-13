import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { count, harness, pkce, type Harness } from './helpers.js';

let h: Harness;
beforeEach(() => {
  h = harness();
});

it('full sign-in issues a session', async () => {
  const { verifier, challenge } = await pkce();
  const start = await h.call(`/v1/auth/google/start?challenge=${challenge}`);
  expect(start.status).toBe(302);
  const authorize = h.google.authorizeCalls.at(-1)!;
  expect(authorize.scopes).toEqual(['openid', 'email', 'profile']);
  expect(authorize.prompt).toBe('select_account');
  expect(authorize.redirectUri).toBe('https://scorebug.live/v1/auth/google/callback');

  const { redirect } = await h.callback('coach@example.com', { challenge });
  expect(`${redirect.protocol}//${redirect.host}`).toBe('scorebug://auth');
  expect(redirect.searchParams.get('status')).toBe('ok');
  const session = await h.json('/v1/auth/session', {
    adultAcceptance: true,
    ticket: redirect.searchParams.get('ticket'),
    verifier,
    deviceName: 'iPhone',
  });
  expect(session.status).toBe(200);
  const body = (await session.json()) as { token: string; person: { email: string } };
  expect(body.person.email).toBe('coach@example.com');
  expect(body.token).toMatch(/^[A-Za-z0-9_-]{43}$/);
  const stored = await env.DB.prepare('SELECT token_hash FROM sessions').first<{
    token_hash: string;
  }>();
  expect(stored?.token_hash).toMatch(/^[a-f0-9]{64}$/);
  expect(stored?.token_hash).not.toContain(body.token);

  const me = await h.call('/v1/me', { headers: h.auth(body.token) });
  expect(me.status).toBe(200);
  expect(me.headers.get('cache-control')).toBe('no-store');
  expect(await me.json()).toMatchObject({
    person: { email: 'coach@example.com' },
    teams: [],
  });
});

it('any verified Google account signs in; the person is made when the app redeems', async () => {
  const { redirect } = await h.callback('stranger@example.com');
  expect(redirect.searchParams.get('status')).toBe('ok');
  expect(redirect.searchParams.get('ticket')).toMatch(/^[A-Za-z0-9_-]{43}$/);
  expect(await count('people')).toBe(0);
  await h.signIn('stranger@example.com');
  expect(await count('people')).toBe(1);
});

it('stores mixed-case Google emails normalized', async () => {
  const { redirect } = await h.callback('  Parent@Example.COM');
  expect(redirect.searchParams.get('status')).toBe('ok');
  const { token } = await h.signIn('Parent@Example.com');
  const me = await h.call('/v1/me', { headers: h.auth(token) });
  expect(await me.json()).toMatchObject({ person: { email: 'parent@example.com' } });
});

it('rejects unverified email', async () => {
  const { redirect } = await h.callback('coach@example.com', { emailVerified: false });
  expect(redirect.toString()).toBe('scorebug://auth?status=error');
  expect(await count('people')).toBe(0);
  expect(await count('auth_tickets')).toBe(0);
});

it('cancelled consent redirects to app', async () => {
  const start = await h.call(`/v1/auth/google/start?challenge=${(await pkce()).challenge}`);
  const state = new URL(start.headers.get('location')!).searchParams.get('state')!;
  const response = await h.call(`/v1/auth/google/callback?error=access_denied&state=${state}`);
  expect(response.status).toBe(302);
  expect(response.headers.get('location')).toBe('scorebug://auth?status=cancelled');
});

it('tampered state is rejected', async () => {
  const start = await h.call(`/v1/auth/google/start?challenge=${(await pkce()).challenge}`);
  const state = new URL(start.headers.get('location')!).searchParams.get('state')!;
  const [payload, mac] = state.split('.');
  const tampered = `${payload!.slice(0, -2)}AA.${mac}`;
  const code = h.google.grant({ email: 'coach@example.com' });
  const response = await h.call(`/v1/auth/google/callback?code=${code}&state=${tampered}`);
  expect(response.headers.get('location')).toBe('scorebug://auth?status=error');
  expect(await count('people')).toBe(0);
});

it('start rejects a malformed challenge', async () => {
  const response = await h.call('/v1/auth/google/start?challenge=short');
  expect(response.status).toBe(400);
});

it('ticket is single use', async () => {
  const { verifier, challenge } = await pkce();
  const { redirect } = await h.callback('coach@example.com', { challenge });
  const ticket = redirect.searchParams.get('ticket');
  const first = await h.json('/v1/auth/session', {
    adultAcceptance: true,
    ticket,
    verifier,
    deviceName: 'iPhone',
  });
  expect(first.status).toBe(200);
  const second = await h.json('/v1/auth/session', {
    adultAcceptance: true,
    ticket,
    verifier,
    deviceName: 'iPhone',
  });
  expect(second.status).toBe(401);
  expect(await second.json()).toEqual({ error: 'ticket_invalid' });
});

it('ticket needs the matching verifier', async () => {
  const { challenge } = await pkce();
  const other = await pkce();
  const { redirect } = await h.callback('coach@example.com', { challenge });
  const response = await h.json('/v1/auth/session', {
    adultAcceptance: true,
    ticket: redirect.searchParams.get('ticket'),
    verifier: other.verifier,
    deviceName: 'iPhone',
  });
  expect(response.status).toBe(401);
  expect(await response.json()).toEqual({ error: 'ticket_invalid' });
});

it('ticket expires after 2 minutes', async () => {
  const { verifier, challenge } = await pkce();
  const { redirect } = await h.callback('coach@example.com', { challenge });
  h.clock.now += 121_000;
  const response = await h.json('/v1/auth/session', {
    adultAcceptance: true,
    ticket: redirect.searchParams.get('ticket'),
    verifier,
    deviceName: 'iPhone',
  });
  expect(response.status).toBe(401);
});

it('sign out revokes the token', async () => {
  const { token } = await h.signIn('coach@example.com');
  const out = await h.call('/v1/auth/session', { method: 'DELETE', headers: h.auth(token) });
  expect(out.status).toBe(204);
  const me = await h.call('/v1/me', { headers: h.auth(token) });
  expect(me.status).toBe(401);
});

it('me needs a session', async () => {
  expect((await h.call('/v1/me')).status).toBe(401);
  expect((await h.call('/v1/me', { headers: h.auth('nope') })).status).toBe(401);
});

it('a returning person keeps one people row', async () => {
  const first = await h.signIn('coach@example.com');
  const second = await h.signIn('coach@example.com');
  expect(second.personId).toBe(first.personId);
  expect(await count('people')).toBe(1);
});

it('auth routes are rate limited per client IP', async () => {
  const headers = { 'cf-connecting-ip': '203.0.113.77' };
  const statuses: number[] = [];
  for (let i = 0; i < 25; i++)
    statuses.push((await h.call('/v1/auth/google/start?challenge=x', { headers })).status);
  expect(statuses).toContain(429);
});

describe('linking Google', () => {
  type Json = Record<string, any>;
  const me = async (token: string) =>
    (await (await h.call('/v1/me', { headers: h.auth(token) })).json()) as Json;

  it('signing in with Google on a device account links Google to it', async () => {
    const device = await h.device();
    const signedIn = await h.signIn('sam@example.com', { token: device.token });
    expect(signedIn.personId).toBe(device.personId);
    expect((await me(signedIn.token)).identities).toEqual([
      { provider: 'google', email: 'sam@example.com' },
    ]);
    expect((await h.call('/v1/me', { headers: h.auth(device.token) })).status).toBe(401);
  });

  it("signing in to an existing Google account moves the device's teams to it", async () => {
    const account = await h.signIn('sam@example.com');
    const device = await h.device();
    const team = await h.json('/v1/teams', { name: 'Eagles' }, { headers: h.auth(device.token) });
    const signedIn = await h.signIn('sam@example.com', { token: device.token });
    expect(signedIn.personId).toBe(account.personId);
    expect((await me(account.token)).teams.map((t: Json) => t.id)).toEqual([
      ((await team.json()) as Json).team.id,
    ]);
  });

  it('a signed-in account cannot take a Google account someone else uses', async () => {
    await h.signIn('sam@example.com');
    const other = await h.signIn('alex@example.com');
    const { verifier, challenge } = await pkce();
    const { redirect } = await h.callback('sam@example.com', { challenge });
    const response = await h.json(
      '/v1/auth/session',
      { ticket: redirect.searchParams.get('ticket'), verifier },
      { headers: h.auth(other.token) },
    );
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: 'identity_in_use' });
  });
});

describe('PATCH /v1/me', () => {
  const rename = (token: string, body: unknown) =>
    h.json('/v1/me', body, { method: 'PATCH', headers: h.auth(token) });

  it('sets and clears the name', async () => {
    const device = await h.device();
    const named = await rename(device.token, { name: '  Sam Lee ' });
    expect(named.status).toBe(200);
    expect(((await named.json()) as { person: { name: string } }).person.name).toBe('Sam Lee');
    const cleared = await rename(device.token, { name: null });
    expect(((await cleared.json()) as { person: { name: null } }).person.name).toBeNull();
  });

  it('refuses an empty or long name', async () => {
    const device = await h.device();
    expect((await rename(device.token, { name: '   ' })).status).toBe(400);
    expect((await rename(device.token, { name: 'x'.repeat(65) })).status).toBe(400);
  });

  it('needs a session', async () => {
    expect((await h.json('/v1/me', { name: 'Sam' }, { method: 'PATCH' })).status).toBe(401);
  });
});
