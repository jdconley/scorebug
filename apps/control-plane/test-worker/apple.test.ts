import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { appleSignIn, AppleSignInError } from '../src/worker/apple.js';
import { FakeApple, TEST_SIGN_IN_KEY, TEST_SIGN_IN_KEY_ID } from './fake-apple.js';
import { count, harness, ownerWithTeam, type Harness } from './helpers.js';

type Json = Record<string, any>;
const NONCE = 'raw-nonce-0123456789';

async function refusal(promise: Promise<unknown>): Promise<string> {
  try {
    await promise;
  } catch (error) {
    if (error instanceof AppleSignInError) return error.code;
    throw error;
  }
  return 'accepted';
}

describe('identity token verification', () => {
  let fake: FakeApple;
  const verify = (token: string, nonce = NONCE) =>
    appleSignIn(env, fake.fetch).verify(token, nonce, Date.now());
  beforeEach(() => {
    fake = new FakeApple();
  });

  it('accepts a valid token', async () => {
    expect(await verify(await fake.token(NONCE))).toEqual({
      provider: 'apple',
      subject: '001234.abcdef.1234',
      email: 'sam@privaterelay.appleid.com',
      emailVerified: true,
      name: null,
      picture: null,
    });
  });

  it('reads a boolean email_verified and a token with no email', async () => {
    const token = await fake.token(NONCE, { email: undefined, email_verified: undefined });
    expect(await verify(token)).toMatchObject({ email: null, emailVerified: false });
    const verified = await fake.token(NONCE, { email_verified: true });
    expect((await verify(verified)).emailVerified).toBe(true);
  });

  it('refuses a token for another app', async () => {
    expect(await refusal(verify(await fake.token(NONCE, { aud: 'com.example.other' })))).toBe(
      'audience',
    );
  });

  it('refuses an expired token', async () => {
    const exp = Math.floor(Date.now() / 1000) - 10;
    expect(await refusal(verify(await fake.token(NONCE, { exp })))).toBe('expired');
  });

  it('refuses a token from another issuer', async () => {
    const token = await fake.token(NONCE, { iss: 'https://accounts.google.com' });
    expect(await refusal(verify(token))).toBe('issuer');
  });

  it('refuses a token minted for another nonce', async () => {
    expect(await refusal(verify(await fake.token(NONCE), 'another-nonce-000000'))).toBe('nonce');
  });

  it('refuses a token signed by another key under a known kid', async () => {
    const other = new FakeApple();
    await other.token(NONCE); // makes its key
    const forged = await other.token(NONCE, {}, { kid: fake.kid });
    expect(await refusal(verify(forged))).toBe('signature');
  });

  it('refuses an unknown kid', async () => {
    expect(await refusal(verify(await fake.token(NONCE, {}, { kid: 'nope' })))).toBe('key');
  });

  it('refuses garbage', async () => {
    expect(await refusal(verify('not.a.jwt'))).toBe('format');
  });
});

describe('refresh tokens are best effort', () => {
  it('a broken Sign in with Apple key exchanges and revokes nothing, without throwing', async () => {
    const fake = new FakeApple();
    const broken = appleSignIn(
      { ...env, APPLE_SIGN_IN_KEY: 'not a key', APPLE_SIGN_IN_KEY_ID: TEST_SIGN_IN_KEY_ID },
      fake.fetch,
    );
    expect(await broken.exchange('code-1')).toBeNull();
    await broken.revoke('refresh-code-1');
    expect(fake.issued.size).toBe(0);
    expect(fake.revoked).toEqual([]);
  });

  it('a network failure at Apple exchanges and revokes nothing, without throwing', async () => {
    const fake = new FakeApple();
    const offline: typeof fetch = async (input, init) => {
      const url = new URL(input instanceof Request ? input.url : input.toString());
      if (url.pathname === '/auth/keys') return fake.fetch(input, init);
      throw new TypeError('network connection lost');
    };
    const apple = appleSignIn(
      { ...env, APPLE_SIGN_IN_KEY: TEST_SIGN_IN_KEY, APPLE_SIGN_IN_KEY_ID: TEST_SIGN_IN_KEY_ID },
      offline,
    );
    expect(await apple.exchange('code-1')).toBeNull();
    await apple.revoke('refresh-code-1');
  });
});

describe('POST /v1/auth/apple', () => {
  let h: Harness;
  beforeEach(() => {
    h = harness();
  });

  const signIn = async (token: string | null, claims: Record<string, unknown> = {}, extra = {}) =>
    h.json(
      '/v1/auth/apple',
      {
        adultAcceptance: true,
        identityToken: await h.apple.token(NONCE, claims),
        nonce: NONCE,
        deviceName: 'Test iPhone',
        ...extra,
      },
      token ? { headers: h.auth(token) } : {},
    );
  const me = async (token: string) =>
    (await (await h.call('/v1/me', { headers: h.auth(token) })).json()) as Json;

  it('links Apple to the device account, which keeps its teams', async () => {
    const device = await h.device();
    const team = await h.json('/v1/teams', { name: 'Eagles' }, { headers: h.auth(device.token) });
    const response = await signIn(device.token, {}, { givenName: 'Sam', familyName: 'Lee' });
    expect(response.status).toBe(200);
    const body = (await response.json()) as Json;
    expect(body.person).toMatchObject({
      id: device.personId,
      name: 'Sam Lee',
      email: 'sam@privaterelay.appleid.com',
    });
    expect(body.token).not.toBe(device.token);
    expect((await h.call('/v1/me', { headers: h.auth(device.token) })).status).toBe(401);
    const after = await me(body.token);
    expect(after.identities).toEqual([
      { provider: 'apple', email: 'sam@privaterelay.appleid.com' },
    ]);
    expect(after.teams.map((t: Json) => t.id)).toEqual([((await team.json()) as Json).team.id]);
  });

  it('with no session, signs in to a new account', async () => {
    const response = await signIn(null);
    expect(response.status).toBe(200);
    expect(await count('identities')).toBe(1);
  });

  it('a second phone signs in to the same person and its device teams move over', async () => {
    const first = await h.device();
    const linked = (await (await signIn(first.token)).json()) as Json;
    const second = await h.device();
    const team = await h.json('/v1/teams', { name: 'Hawks' }, { headers: h.auth(second.token) });
    const response = await signIn(second.token);
    const body = (await response.json()) as Json;
    expect(body.person.id).toBe(linked.person.id);
    expect((await me(body.token)).teams.map((t: Json) => t.id)).toEqual([
      ((await team.json()) as Json).team.id,
    ]);
    expect((await me(linked.token)).person.id).toBe(linked.person.id);
    expect(await count('people')).toBe(1);
  });

  it('a signed-in Google account cannot take an Apple ID that is already used', async () => {
    await signIn(null);
    const google = await h.signIn('sam@example.com');
    const response = await signIn(google.token);
    expect(response.status).toBe(409);
    expect(await response.json()).toEqual({ error: 'identity_in_use' });
  });

  it('a refused link trades no authorization code', async () => {
    await signIn(null);
    const google = await h.signIn('sam@example.com');
    const response = await signIn(google.token, {}, { authorizationCode: 'code-2' });
    expect(response.status).toBe(409);
    expect(h.apple.issued.has('code-2')).toBe(false);
    expect(h.apple.revoked).toEqual([]);
  });

  it('an invalid token creates nothing', async () => {
    const device = await h.device();
    const response = await signIn(device.token, { aud: 'com.example.other' });
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual({ error: 'apple_token_invalid' });
    expect(await count('identities')).toBe(0);
    expect((await me(device.token)).person.id).toBe(device.personId);
  });

  it('keeps the refresh token from the authorization code, and account deletion revokes it', async () => {
    const response = await signIn(null, {}, { authorizationCode: 'code-1' });
    const { token } = (await response.json()) as Json;
    expect(h.apple.issued.get('code-1')).toBe('refresh-code-1');
    const stored = await env.DB.prepare('SELECT refresh_token_enc FROM identities').first<Json>();
    expect(stored?.refresh_token_enc).toBeTruthy();
    expect(stored?.refresh_token_enc).not.toContain('refresh-code-1');
    expect((await h.call('/v1/me', { method: 'DELETE', headers: h.auth(token) })).status).toBe(204);
    expect(h.apple.revoked).toEqual(['refresh-code-1']);
  });

  it('a code Apple refuses still signs in', async () => {
    const response = await signIn(null, {}, { authorizationCode: 'bad' });
    expect(response.status).toBe(200);
  });

  it('a stale session token does not block signing in', async () => {
    const owner = await ownerWithTeam(h);
    await h.call('/v1/auth/session', { method: 'DELETE', headers: h.auth(owner.token) });
    expect((await signIn(owner.token)).status).toBe(200);
  });
});
