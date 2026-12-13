import { env } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { verifyState } from '../src/worker/state.js';
import {
  authorizeRequest,
  browser,
  consentHandle,
  exchangeCode,
  ORIGIN,
  type AuthorizeRequest,
} from './agent-client.js';
import { count, harness, type Harness } from './helpers.js';

const SERVICES_ID = 'live.scorebug.web';
const APPLE_SUB = '001234.web.5678';
const withApple = () => harness({ env: { APPLE_WEB_SERVICES_ID: SERVICES_ID } });

/** A page's HTML with whitespace runs collapsed, as a browser shows its text. */
const text = async (response: Response) =>
  (await response.text()).replace(/\s+/g, ' ').replace(/&#39;/g, "'");

/** Opens the consent page in a fresh browser. */
async function consent(h: Harness, opts: Parameters<typeof authorizeRequest>[1] = {}) {
  const request = await authorizeRequest(h, opts);
  const b = browser(h);
  const response = await b.go(request.path);
  const page = await text(response);
  return { request, b, response, page };
}

/** Consent → Continue with Google → Google signs in `email` → our callback. */
async function viaGoogle(h: Harness, email: string, opts: { sub?: string } = {}) {
  const { request, b, page } = await consent(h);
  const toGoogle = await b.decide(consentHandle(page), 'google');
  const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
  const code = h.google.grant({ email, ...(opts.sub ? { sub: opts.sub } : {}) });
  const callback = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  return { request, b, toGoogle, state, callback };
}

/** The client's redirect URI with the response's parameters, checked to be the client's. */
function atClient(response: Response, request: AuthorizeRequest) {
  expect(response.status).toBe(302);
  const location = new URL(response.headers.get('location')!);
  expect(`${location.origin}${location.pathname}`).toBe(request.redirectUri);
  return location.searchParams;
}

/** Signs in to the app with Apple, linking APPLE_SUB to a new person. */
async function appleAccount(h: Harness) {
  const nonce = 'raw-nonce-0123456789';
  const response = await h.json('/v1/auth/apple', {
    adultAcceptance: true,
    identityToken: await h.apple.token(nonce, { sub: APPLE_SUB }),
    nonce,
  });
  expect(response.status).toBe(200);
  return ((await response.json()) as { person: { id: string } }).person.id;
}

describe('GET /authorize', () => {
  it('asks for consent, naming the client, where access goes and what it allows', async () => {
    const h = withApple();
    const { response, page } = await consent(h, { name: 'Claude' });
    expect(response.status).toBe(200);
    expect(response.headers.get('content-type')).toMatch(/^text\/html/);
    expect(page).toContain('Connect Claude');
    expect(page).toContain('Claude wants to use your Scorebug account.');
    expect(page).toContain('claude.ai');
    expect(page).toContain('See your teams and matches');
    expect(page).toContain('Add, change and remove upcoming matches');
    expect(page).toContain('Matches that have started are never changed.');
    expect(page).toContain("This app registered itself, so its name isn't verified.");
    expect(page).toContain('Continue with Apple');
    expect(page).toContain('Continue with Google');
    expect(page).toContain('Cancel');
    expect(page).not.toContain('an app on your computer');
  });

  it('cannot be framed, cached, indexed or leak its URL', async () => {
    const h = withApple();
    const { response } = await consent(h);
    expect(response.headers.get('x-frame-options')).toBe('DENY');
    expect(response.headers.get('cache-control')).toBe('no-store');
    expect(response.headers.get('referrer-policy')).toBe('no-referrer');
    expect(response.headers.get('x-robots-tag')).toBe('noindex');
    const csp = response.headers.get('content-security-policy') ?? '';
    expect(csp).toContain("default-src 'none'");
    expect(csp).toContain("frame-ancestors 'none'");
    // Chrome applies form-action to the redirect after the post: Google, Apple or the client.
    expect(csp).not.toContain('form-action');
    expect(response.headers.getSetCookie().join('\n')).toMatch(/^__Host-/m);
  });

  it('offers only Google when web Sign in with Apple is not configured', async () => {
    const h = harness({ env: { APPLE_WEB_SERVICES_ID: '' } });
    const { page } = await consent(h);
    expect(page).toContain('Continue with Google');
    expect(page).not.toContain('Continue with Apple');
    expect(page).toContain('Signed in with Apple only? Add Google in the app.');
  });

  it('escapes the client name', async () => {
    const h = withApple();
    const { page } = await consent(h, { name: '<script>alert(1)</script>' });
    expect(page).not.toContain('<script>alert(1)</script>');
    expect(page).toContain('&lt;script&gt;alert(1)&lt;/script&gt;');
  });

  it('warns when access goes to an app on this computer', async () => {
    const h = withApple();
    const { page } = await consent(h, { redirectUri: 'http://localhost:33418/callback' });
    expect(page).toContain('localhost');
    expect(page).toContain(
      'This sends access to an app on your computer. Continue only if you just started connecting it.',
    );
  });

  it('renders an unknown client_id as a page, never a redirect', async () => {
    const h = withApple();
    const { path } = await authorizeRequest(h, { clientId: 'no-such-client' });
    const response = await h.call(path);
    expect(response.status).toBe(400);
    expect(response.headers.get('location')).toBeNull();
    expect(response.headers.get('content-type')).toMatch(/^text\/html/);
    expect(await text(response)).toContain(
      "This app isn't registered with Scorebug. Start again from your AI app.",
    );
  });

  it('sends a validated request that fails a later check back to the client', async () => {
    const h = withApple();
    const request = await authorizeRequest(h);
    const path = request.path.replace(/&code_challenge=[^&]+&code_challenge_method=S256/, '');
    const params = atClient(await h.call(path), request);
    expect(params.get('error')).toBe('invalid_request');
    expect(params.get('state')).toBe(request.state);
  });
});

describe('POST /authorize', () => {
  it('Cancel sends access_denied back to the client', async () => {
    const h = withApple();
    const { request, b, page } = await consent(h);
    const params = atClient(await b.decide(consentHandle(page), 'cancel'), request);
    expect(params.get('error')).toBe('access_denied');
    expect(params.get('state')).toBe(request.state);
    expect(params.get('iss')).toBe(ORIGIN);
  });

  it('refuses a missing or forged handle with a page', async () => {
    const h = withApple();
    const { b } = await consent(h);
    for (const handle of ['', 'forged-handle']) {
      const response = await b.decide(handle, 'google');
      expect(response.status).toBe(400);
      expect(response.headers.get('location')).toBeNull();
      expect(await text(response)).toContain(
        'This link has expired or was already used. Start again from your AI app.',
      );
    }
  });

  it('refuses a handle posted from another browser', async () => {
    const h = withApple();
    const { page } = await consent(h);
    const response = await browser(h).decide(consentHandle(page), 'google');
    expect(response.status).toBe(400);
  });

  it('Continue with Google sends the browser to Google with a signed agent state', async () => {
    const h = withApple();
    const { b, page } = await consent(h);
    const response = await b.decide(consentHandle(page), 'google');
    expect(response.status).toBe(302);
    const location = new URL(response.headers.get('location')!);
    expect(location.searchParams.get('prompt')).toBe('select_account');
    expect(location.searchParams.get('scope')).toBe('openid email profile');
    expect(location.searchParams.get('redirect_uri')).toBe(`${ORIGIN}/v1/auth/google/callback`);
    const state = verifyState(env.SERVER_SECRET, location.searchParams.get('state')!, Date.now());
    expect(state).toMatchObject({ purpose: 'agent', upstream: expect.any(String) });
    expect(response.headers.getSetCookie().some((c) => c.startsWith('__Host-'))).toBe(true);
  });

  it('a handle works once', async () => {
    const h = withApple();
    const { b, page } = await consent(h);
    const handle = consentHandle(page);
    expect((await b.decide(handle, 'google')).status).toBe(302);
    expect((await b.decide(handle, 'google')).status).toBe(400);
  });
});

describe('the Google sign-in leg', () => {
  it('connects a person who signed in with Google in the app', async () => {
    const h = withApple();
    await h.signIn('sam@example.com');
    const { request, callback } = await viaGoogle(h, 'sam@example.com');
    const params = atClient(callback, request);
    expect(params.get('state')).toBe(request.state);
    expect(params.get('iss')).toBe(ORIGIN);
    const exchanged = await exchangeCode(h, request, params.get('code')!);
    expect(exchanged.status).toBe(200);
    const tokens = (await exchanged.json()) as { access_token: string; scope: string };
    expect(tokens.scope).toBe('matches:read matches:write');
    const mcp = await h.json(
      '/mcp',
      { jsonrpc: '2.0', id: 1, method: 'ping' },
      {
        headers: { ...h.auth(tokens.access_token), accept: 'application/json, text/event-stream' },
      },
    );
    expect(mcp.status).toBe(200);
  });

  it('grants only the agent scopes the client asked for', async () => {
    const h = withApple();
    await h.signIn('sam@example.com');
    const { request, b, page } = await consent(h, { scope: 'matches:read offline_access' });
    expect(page).toContain('See your teams and matches');
    expect(page).not.toContain('Add, change and remove upcoming matches');
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const code = h.google.grant({ email: 'sam@example.com' });
    const callback = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
    const exchanged = await exchangeCode(h, request, atClient(callback, request).get('code')!);
    expect(((await exchanged.json()) as { scope: string }).scope).toBe('matches:read');
  });

  it('grants both agent scopes when the client asks for none', async () => {
    const h = withApple();
    await h.signIn('sam@example.com');
    const { request, b, page } = await consent(h, { scope: '' });
    expect(page).toContain('See your teams and matches');
    expect(page).toContain('Add, change and remove upcoming matches');
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const code = h.google.grant({ email: 'sam@example.com' });
    const callback = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
    const exchanged = await exchangeCode(h, request, atClient(callback, request).get('code')!);
    expect(((await exchanged.json()) as { scope: string }).scope).toBe(
      'matches:read matches:write',
    );
  });

  it('never creates an account: an unknown Google account gets a page', async () => {
    const h = withApple();
    const [people, identities] = [await count('people'), await count('identities')];
    const { request, callback } = await viaGoogle(h, 'stranger@example.com');
    expect(callback.status).toBe(200);
    const page = await text(callback);
    expect(page).toContain('No Scorebug account');
    expect(page).toContain(
      'No Scorebug account uses this Google account. In the Scorebug app, open Settings and sign in with it first, then connect again.',
    );
    expect(page).toContain('Back to Claude');
    const href = /href="([^"]*error=access_denied[^"]*)"/.exec(page)?.[1];
    expect(href).toBeDefined();
    const back = new URL(href!.replace(/&amp;/g, '&'));
    expect(`${back.origin}${back.pathname}`).toBe(request.redirectUri);
    expect(back.searchParams.get('state')).toBe(request.state);
    expect(await count('people')).toBe(people);
    expect(await count('identities')).toBe(identities);
  });

  it('answers access_denied when the person declines at Google', async () => {
    const h = withApple();
    const { request, b, page } = await consent(h);
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const callback = await b.go(
      `/v1/auth/google/callback?${new URLSearchParams({ error: 'access_denied', state })}`,
    );
    const params = atClient(callback, request);
    expect(params.get('error')).toBe('access_denied');
    expect(params.get('state')).toBe(request.state);
  });

  it('refuses a callback in a browser that did not start it', async () => {
    const h = withApple();
    await h.signIn('sam@example.com');
    const { b, page } = await consent(h);
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const code = h.google.grant({ email: 'sam@example.com' });
    const response = await h.call(
      `/v1/auth/google/callback?${new URLSearchParams({ code, state })}`,
    );
    expect(response.status).toBe(400);
    expect(response.headers.get('location')).toBeNull();
    expect(await text(response)).toContain('Start again from your AI app.');
  });

  it('refuses an unverified Google email', async () => {
    const h = withApple();
    await h.signIn('sam@example.com');
    const { request, b, page } = await consent(h);
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const code = h.google.grant({ email: 'sam@example.com', emailVerified: false });
    const callback = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
    expect(atClient(callback, request).get('error')).toBe('access_denied');
  });
});

describe('the Apple sign-in leg', () => {
  it('Continue with Apple sends the browser to Apple', async () => {
    const h = withApple();
    const { b, page } = await consent(h);
    const response = await b.decide(consentHandle(page), 'apple');
    expect(response.status).toBe(302);
    const location = new URL(response.headers.get('location')!);
    expect(`${location.origin}${location.pathname}`).toBe(
      'https://appleid.apple.com/auth/authorize',
    );
    expect(location.searchParams.get('client_id')).toBe(SERVICES_ID);
    expect(location.searchParams.get('redirect_uri')).toBe(`${ORIGIN}/oauth/apple/callback`);
    expect(location.searchParams.get('response_type')).toBe('code');
    expect(location.searchParams.get('response_mode')).toBe('query');
    expect(location.searchParams.has('scope')).toBe(false);
    expect(location.searchParams.get('state')).toEqual(expect.any(String));
    expect(response.headers.getSetCookie().some((c) => c.startsWith('__Host-'))).toBe(true);
  });

  it('is refused when web Sign in with Apple is not configured', async () => {
    const h = harness({ env: { APPLE_WEB_SERVICES_ID: '' } });
    const { b, page } = await consent(h);
    const response = await b.decide(consentHandle(page), 'apple');
    expect(response.status).toBe(400);
    expect(response.headers.get('location')).toBeNull();
  });

  it('connects a person who signed in with Apple in the app', async () => {
    const h = withApple();
    await appleAccount(h);
    const { request, b, page } = await consent(h);
    const toApple = await b.decide(consentHandle(page), 'apple');
    const state = new URL(toApple.headers.get('location')!).searchParams.get('state')!;
    const code = await h.apple.webCode({ aud: SERVICES_ID, sub: APPLE_SUB });
    const callback = await b.go(`/oauth/apple/callback?${new URLSearchParams({ code, state })}`);
    const params = atClient(callback, request);
    expect(params.get('state')).toBe(request.state);
    expect(params.get('code')).toEqual(expect.any(String));
    const [exchange] = h.apple.webTokenRequests;
    expect(exchange?.get('client_id')).toBe(SERVICES_ID);
    expect(exchange?.get('redirect_uri')).toBe(`${ORIGIN}/oauth/apple/callback`);
    expect(exchange?.get('grant_type')).toBe('authorization_code');
    const secret = exchange?.get('client_secret') ?? '';
    const claims = JSON.parse(atob(secret.split('.')[1]!.replace(/-/g, '+').replace(/_/g, '/')));
    expect(claims.sub).toBe(SERVICES_ID);
    const exchanged = await exchangeCode(h, request, params.get('code')!);
    expect(exchanged.status).toBe(200);
  });

  it('refuses an id_token for another audience', async () => {
    const h = withApple();
    await appleAccount(h);
    const { request, b, page } = await consent(h);
    const toApple = await b.decide(consentHandle(page), 'apple');
    const state = new URL(toApple.headers.get('location')!).searchParams.get('state')!;
    const code = await h.apple.webCode({ aud: 'live.scorebug.app', sub: APPLE_SUB });
    const callback = await b.go(`/oauth/apple/callback?${new URLSearchParams({ code, state })}`);
    expect(atClient(callback, request).has('code')).toBe(false);
  });

  it('never creates an account: an unknown Apple ID gets a page', async () => {
    const h = withApple();
    const people = await count('people');
    const { b, page } = await consent(h);
    const toApple = await b.decide(consentHandle(page), 'apple');
    const state = new URL(toApple.headers.get('location')!).searchParams.get('state')!;
    const code = await h.apple.webCode({ aud: SERVICES_ID, sub: 'nobody' });
    const callback = await b.go(`/oauth/apple/callback?${new URLSearchParams({ code, state })}`);
    expect(callback.status).toBe(200);
    expect(await text(callback)).toContain('No Scorebug account uses this Apple ID.');
    expect(await count('people')).toBe(people);
  });

  it('answers access_denied when the person cancels at Apple', async () => {
    const h = withApple();
    const { request, b, page } = await consent(h);
    const toApple = await b.decide(consentHandle(page), 'apple');
    const state = new URL(toApple.headers.get('location')!).searchParams.get('state')!;
    const callback = await b.go(
      `/oauth/apple/callback?${new URLSearchParams({ error: 'user_cancelled_authorize', state })}`,
    );
    expect(atClient(callback, request).get('error')).toBe('access_denied');
  });

  it('refuses a Google state at the Apple callback', async () => {
    const h = withApple();
    const { b, page } = await consent(h);
    const toGoogle = await b.decide(consentHandle(page), 'google');
    const signed = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
    const state = verifyState(env.SERVER_SECRET, signed, Date.now());
    const upstream = state?.purpose === 'agent' ? state.upstream : '';
    const code = await h.apple.webCode({ aud: SERVICES_ID, sub: APPLE_SUB });
    const callback = await b.go(
      `/oauth/apple/callback?${new URLSearchParams({ code, state: upstream })}`,
    );
    expect(callback.status).toBe(400);
  });
});

describe('rate limits', () => {
  const statuses = async (call: () => Response | Promise<Response>) => {
    const seen: number[] = [];
    for (let i = 0; i < 25; i++) seen.push((await call()).status);
    return seen;
  };
  const from = (ip: string) => ({ 'cf-connecting-ip': ip });

  it('limits registration, the consent page and form, and the Apple callback per client IP', async () => {
    const h = withApple();
    const { path } = await authorizeRequest(h);
    for (const call of [
      () => h.json('/oauth/register', {}, { headers: from('203.0.113.81') }),
      () => h.call(path, { headers: from('203.0.113.82') }),
      () =>
        h.call('/authorize', {
          method: 'POST',
          headers: from('203.0.113.83'),
          body: new URLSearchParams({ handle: 'x', decision: 'cancel' }),
        }),
      () => h.call('/oauth/apple/callback?state=x&code=y', { headers: from('203.0.113.84') }),
    ])
      expect(await statuses(call)).toContain(429);
  });

  it('never limits the token endpoint: hosted clients share egress IPs', async () => {
    const h = withApple();
    const seen = await statuses(() =>
      h.call('/oauth/token', {
        method: 'POST',
        headers: from('203.0.113.85'),
        body: new URLSearchParams({ grant_type: 'authorization_code' }),
      }),
    );
    expect(seen).not.toContain(429);
  });
});
