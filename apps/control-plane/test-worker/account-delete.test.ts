import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { agentOAuth } from '../src/worker/agent-oauth.js';
import { STATE_TTL_MS } from '../src/worker/state.js';
import { browser, connectAgent } from './agent-client.js';
import { resetFakes } from './fake-media.js';
import {
  connectYouTube,
  count,
  harness,
  invite,
  ownerWithTeam,
  signInAndJoin,
  type Harness,
} from './helpers.js';

const SERVICES_ID = 'live.scorebug.web';
const APPLE_SUB = '001234.delete.5678';

const text = async (response: Response) =>
  (await response.text()).replace(/\s+/g, ' ').replace(/&#39;/g, "'");

function confirmNonce(html: string): string {
  const match = html.match(/name="confirm" value="([^"]+)"/);
  expect(match).not.toBeNull();
  return match![1]!;
}

async function startAndSignInWithGoogle(
  h: Harness,
  email: string,
  opts: { dropCookie?: boolean; expireBeforeCallback?: boolean; cancel?: boolean } = {},
) {
  const b = browser(h);
  const start = await b.go('/account/delete/start', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ provider: 'google' }),
  });
  expect(start.status).toBe(302);
  const toGoogle = new URL(start.headers.get('location')!);
  const state = toGoogle.searchParams.get('state')!;
  if (opts.dropCookie) b.cookies.clear();
  if (opts.expireBeforeCallback) h.clock.now += STATE_TTL_MS + 1000;
  const query = opts.cancel
    ? new URLSearchParams({ error: 'access_denied', state })
    : new URLSearchParams({ code: h.google.grant({ email }), state });
  const callback = await b.go(`/v1/auth/google/callback?${query}`);
  return { b, callback };
}

async function startAndSignInWithApple(
  h: Harness,
  sub: string,
  opts: { dropCookie?: boolean; expireBeforeCallback?: boolean; cancel?: boolean } = {},
) {
  const b = browser(h);
  const start = await b.go('/account/delete/start', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ provider: 'apple' }),
  });
  expect(start.status).toBe(302);
  const toApple = new URL(start.headers.get('location')!);
  const state = toApple.searchParams.get('state')!;
  if (opts.dropCookie) b.cookies.clear();
  if (opts.expireBeforeCallback) h.clock.now += STATE_TTL_MS + 1000;
  const query = opts.cancel
    ? new URLSearchParams({ error: 'user_cancelled_authorize', state })
    : new URLSearchParams({
        code: await h.apple.webCode({ aud: SERVICES_ID, sub }),
        state,
      });
  const callback = await b.go(`/oauth/apple/callback?${query}`);
  return { b, callback };
}

let h: Harness;
beforeEach(() => {
  resetFakes();
  h = harness({ env: { APPLE_WEB_SERVICES_ID: SERVICES_ID } });
});

describe('GET /account/delete', () => {
  it('renders the sign-in page with Apple and Google and strict security headers', async () => {
    const response = await h.call('/account/delete');
    expect(response.status).toBe(200);
    expect(response.headers.get('x-frame-options')).toBe('DENY');
    expect(response.headers.get('cache-control')).toBe('no-store');
    expect(response.headers.get('referrer-policy')).toBe('no-referrer');
    expect(response.headers.get('x-robots-tag')).toBe('noindex');
    const page = await text(response);
    expect(page).toContain('Delete your account');
    expect(page).toContain('Continue with Apple');
    expect(page).toContain('Continue with Google');
  });

  it('hides Apple when APPLE_WEB_SERVICES_ID is not configured', async () => {
    const noApple = harness({ env: { APPLE_WEB_SERVICES_ID: '' } });
    const page = await text(await noApple.call('/account/delete'));
    expect(page).toContain('Continue with Google');
    expect(page).not.toContain('Continue with Apple');
  });
});

describe('web account deletion with Google', () => {
  it('deletes the account, solo teams, YouTube connections, and AI agent grants immediately', async () => {
    const owner = await ownerWithTeam(h, 'coach@example.com', 'Wildcats <b>');
    const { claimed } = await connectYouTube(h, owner.token, { refreshToken: 'refresh-yt-1' });
    expect(claimed.status).toBe(201);
    await connectAgent(h, 'coach@example.com');
    expect((await agentOAuth(env).helpers.listUserGrants(owner.personId)).items).toHaveLength(1);

    const { b, callback } = await startAndSignInWithGoogle(h, 'coach@example.com');
    expect(callback.status).toBe(200);
    expect(callback.headers.getSetCookie().join('\n')).toContain('__Host-sb_del_confirm=');
    expect(callback.headers.getSetCookie().join('\n')).toContain('SameSite=Strict');

    const confirmPage = await b.go('/account/delete');
    expect(confirmPage.status).toBe(200);
    const confirmHtml = await text(confirmPage);
    expect(confirmHtml).toContain('coach@example.com');
    expect(confirmHtml).toContain('Wildcats &lt;b&gt;');
    expect(confirmHtml).not.toContain('Wildcats <b>');
    expect(confirmHtml).toContain('Wildcats Volleyball');
    expect(confirmHtml).toContain('Delete my account');

    const nonce = confirmNonce(confirmHtml);
    const deleted = await b.go('/account/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ decision: 'delete', confirm: nonce }),
    });
    expect(deleted.status).toBe(200);
    expect(await text(deleted)).toContain('Account deleted');

    // Everything is gone right away: sessions, DB rows, YouTube tokens, AI agent grants.
    expect((await h.call('/v1/me', { headers: h.auth(owner.token) })).status).toBe(401);
    expect(await count('people')).toBe(0);
    expect(await count('teams')).toBe(0);
    expect(await count('youtube_connections')).toBe(0);
    expect(h.google.revoked).toContain('refresh-yt-1');
    expect((await agentOAuth(env).helpers.listUserGrants(owner.personId)).items).toEqual([]);
  });

  it('hands over shared teams to the longest-standing member', async () => {
    const owner = await ownerWithTeam(h, 'owner@example.com', 'Shared Team');
    const { code } = await invite(h, owner.token, owner.teamId);
    const member = await signInAndJoin(h, 'member@example.com', code);

    const { b } = await startAndSignInWithGoogle(h, 'owner@example.com');
    const confirmHtml = await text(await b.go('/account/delete'));
    expect(confirmHtml).toContain("Teams you'll leave (1)");
    expect(confirmHtml).toContain('Shared Team');

    const deleted = await b.go('/account/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ decision: 'delete', confirm: confirmNonce(confirmHtml) }),
    });
    expect(deleted.status).toBe(200);
    const detail = (await (
      await h.call(`/v1/teams/${owner.teamId}`, { headers: h.auth(member.token) })
    ).json()) as { role: string };
    expect(detail.role).toBe('owner');
  });

  it('shows a clean message when no Scorebug account matches and stores nothing', async () => {
    const { callback } = await startAndSignInWithGoogle(h, 'nobody@example.com');
    expect(callback.status).toBe(200);
    const page = await text(callback);
    expect(page).toContain('No Scorebug account');
    expect(await count('people')).toBe(0);
  });

  it('handles cancel cleanly without deleting anything', async () => {
    const owner = await ownerWithTeam(h, 'keep@example.com');
    const { b } = await startAndSignInWithGoogle(h, 'keep@example.com');
    const confirmHtml = await text(await b.go('/account/delete'));
    expect(confirmHtml).toContain('Delete my account');

    const cancelled = await b.go('/account/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ decision: 'cancel', confirm: confirmNonce(confirmHtml) }),
    });
    expect(cancelled.status).toBe(302);
    expect(cancelled.headers.get('location')).toBe('/account/delete');
    expect((await h.call('/v1/me', { headers: h.auth(owner.token) })).status).toBe(200);
  });

  it('rejects a callback without the flow cookie or with an expired state', async () => {
    await ownerWithTeam(h, 'coach@example.com');
    const missing = await startAndSignInWithGoogle(h, 'coach@example.com', { dropCookie: true });
    expect(missing.callback.status).toBe(400);
    expect(await text(missing.callback)).toContain('Start again');

    const expired = await startAndSignInWithGoogle(h, 'coach@example.com', {
      expireBeforeCallback: true,
    });
    expect(expired.callback.status).toBe(400);
    expect(await text(expired.callback)).toContain('Start again');
    expect(await count('people')).toBe(1);
  });

  it('rejects POST /account/delete without a matching CSRF nonce', async () => {
    await ownerWithTeam(h, 'coach@example.com');
    const { b } = await startAndSignInWithGoogle(h, 'coach@example.com');
    const bad = await b.go('/account/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ decision: 'delete', confirm: 'wrong-nonce' }),
    });
    expect(bad.status).toBe(400);
    expect(await count('people')).toBe(1);
  });

  it('handles Google sign-in cancellation gracefully', async () => {
    const { callback } = await startAndSignInWithGoogle(h, 'coach@example.com', { cancel: true });
    expect(callback.status).toBe(200);
    expect(await text(callback)).toContain('Sign-in was cancelled');
  });
});

describe('web account deletion with Apple', () => {
  it('deletes an Apple-linked account and revokes its Sign in with Apple refresh token', async () => {
    const nonce = 'raw-nonce-0123456789';
    const created = await h.json('/v1/auth/apple', {
      adultAcceptance: true,
      identityToken: await h.apple.token(nonce, {
        sub: APPLE_SUB,
        email: 'apple@privaterelay.example',
      }),
      nonce,
      authorizationCode: 'code-1',
    });
    expect(created.status).toBe(200);
    const { token } = (await created.json()) as { token: string };

    const { b, callback } = await startAndSignInWithApple(h, APPLE_SUB);
    expect(callback.status).toBe(200);
    const confirmHtml = await text(await b.go('/account/delete'));
    expect(confirmHtml).toContain('apple@privaterelay.example');

    const deleted = await b.go('/account/delete', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ decision: 'delete', confirm: confirmNonce(confirmHtml) }),
    });
    expect(deleted.status).toBe(200);
    expect(await text(deleted)).toContain('Account deleted');
    expect((await h.call('/v1/me', { headers: h.auth(token) })).status).toBe(401);
    expect(await count('people')).toBe(0);
    expect(h.apple.revoked).toHaveLength(1);
  });

  it('routes expired Apple delete state back to the delete-account error page', async () => {
    const { callback } = await startAndSignInWithApple(h, APPLE_SUB, {
      expireBeforeCallback: true,
    });
    expect(callback.status).toBe(400);
    const page = await text(callback);
    expect(page).toContain('Start again');
    expect(page).toContain('href="/account/delete"');
  });

  it('handles Apple sign-in cancellation gracefully', async () => {
    const { callback } = await startAndSignInWithApple(h, APPLE_SUB, { cancel: true });
    expect(callback.status).toBe(200);
    expect(await text(callback)).toContain('Sign-in was cancelled');
  });
});
