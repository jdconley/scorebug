import { createExecutionContext, env } from 'cloudflare:test';
import { appleAttestation, type DeviceAttestation } from '../src/worker/app-attest.js';
import { appleSignIn } from '../src/worker/apple.js';
import { createWorkerApp } from '../src/worker/app.js';
import type { Env } from '../src/worker/env.js';
import type { StoreKitVerifier } from '../src/worker/storekit.js';
import type { StripeClient } from '../src/worker/stripe.js';
import { base64, sha256, testAttestationCA } from './fake-attest.js';
import { FakeApple, TEST_SIGN_IN_KEY, TEST_SIGN_IN_KEY_ID } from './fake-apple.js';
import { FakeGoogle } from './fake-google.js';

const ORIGIN = 'https://scorebug.live';

export function b64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
}
export async function pkce(): Promise<{ verifier: string; challenge: string }> {
  const verifier = b64url(crypto.getRandomValues(new Uint8Array(32)));
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier));
  return { verifier, challenge: b64url(new Uint8Array(digest)) };
}

/** The Origin a browser sends when a form on `page` posts back to this site. */
export const formOrigin = (page: Response) =>
  page.headers.get('referrer-policy') === 'no-referrer' ? 'null' : ORIGIN;

let ipCounter = 0;
/** A fresh client IP per call, so the per-IP rate limits do not leak between tests. */
export const freshIp = () => `198.51.100.${(ipCounter++ % 250) + 1}`;

export type Harness = ReturnType<typeof harness>;

/** One stand-in App Attest CA for the whole run: making P-384 keys takes a moment. */
let attestCA: ReturnType<typeof testAttestationCA> | undefined;
const ca = () => (attestCA ??= testAttestationCA());
/** The real verifier, trusting the stand-in CA instead of Apple's root. */
export const testAttestation: DeviceAttestation = {
  async verify(p) {
    return appleAttestation(env.APPLE_APP_ID, (await ca()).rootPem).verify(p);
  },
};

/** `env` overrides apply to the Worker's bindings, e.g. `{ APPLE_WEB_SERVICES_ID: '…' }`. */
export function harness(
  opts: { env?: Partial<Env>; storekitVerifier?: StoreKitVerifier; stripe?: StripeClient } = {},
) {
  const google = new FakeGoogle();
  const clock = { now: Date.now() };
  const apple = new FakeApple();
  const workerEnv = { ...env, BILLING_ENFORCED: 'false', ...opts.env };
  const appleEnv = {
    ...workerEnv,
    APPLE_SIGN_IN_KEY: TEST_SIGN_IN_KEY,
    APPLE_SIGN_IN_KEY_ID: TEST_SIGN_IN_KEY_ID,
  };
  const app = createWorkerApp({
    env: workerEnv,
    google,
    attestation: testAttestation,
    apple: appleSignIn(appleEnv, apple.fetch),
    ...(opts.storekitVerifier ? { storekitVerifier: opts.storekitVerifier } : {}),
    ...(opts.stripe ? { stripe: opts.stripe } : {}),
    now: () => clock.now,
  });
  const ip = freshIp();
  const call = (path: string, init: RequestInit = {}) => {
    const headers = new Headers(init.headers);
    if (!headers.has('cf-connecting-ip')) headers.set('cf-connecting-ip', ip);
    return app.fetch(
      new Request(new URL(path, ORIGIN), { ...init, headers, redirect: 'manual' }),
      workerEnv,
      createExecutionContext(),
    );
  };
  const json = (path: string, body: unknown, init: RequestInit = {}) =>
    call(path, {
      method: 'POST',
      ...init,
      headers: { 'content-type': 'application/json', ...(init.headers ?? {}) },
      body: JSON.stringify(body),
    });
  const auth = (token: string) => ({ authorization: `Bearer ${token}` });

  /** Runs start → Google → callback and returns the app redirect. */
  async function callback(
    email: string,
    opts: { emailVerified?: boolean; sub?: string; challenge?: string } = {},
  ) {
    const challenge = opts.challenge ?? (await pkce()).challenge;
    const query = new URLSearchParams({ challenge });
    const start = await call(`/v1/auth/google/start?${query}`);
    if (start.status !== 302) throw new Error(`start returned ${start.status}`);
    const state = new URL(start.headers.get('location')!).searchParams.get('state')!;
    const code = google.grant({
      email,
      ...(opts.emailVerified === undefined ? {} : { emailVerified: opts.emailVerified }),
      ...(opts.sub === undefined ? {} : { sub: opts.sub }),
    });
    const response = await call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
    const location = response.headers.get('location') ?? '';
    return { response, location, redirect: new URL(location), state };
  }

  /** Full sign-in, from the phone holding `token` if given. Throws unless it ends with a
   * session token. */
  async function signIn(email: string, opts: { sub?: string; token?: string } = {}) {
    const { verifier, challenge } = await pkce();
    const { redirect } = await callback(email, {
      challenge,
      ...(opts.sub === undefined ? {} : { sub: opts.sub }),
    });
    if (redirect.searchParams.get('status') !== 'ok')
      throw new Error(`sign-in for ${email}: ${redirect.toString()}`);
    const response = await json(
      '/v1/auth/session',
      {
        adultAcceptance: true,
        ticket: redirect.searchParams.get('ticket'),
        verifier,
        deviceName: 'Test iPhone',
      },
      opts.token ? { headers: auth(opts.token) } : {},
    );
    if (response.status !== 200) throw new Error(`session: ${response.status}`);
    const body = (await response.json()) as { token: string; person: { id: string } };
    return { token: body.token, personId: body.person.id };
  }

  /** The body a phone posts to /v1/auth/device for `challenge`. */
  async function attestedDevice(challenge: string) {
    const clientDataHash = await sha256(new TextEncoder().encode(challenge));
    const { keyId, attestation } = await (
      await ca()
    ).attest({ appId: env.APPLE_APP_ID, clientDataHash });
    return {
      challenge,
      keyId,
      attestation: base64(attestation),
      enrollment: { band: 'adult', accept: true },
    };
  }

  /** A fresh device account, as a first launch makes one. */
  async function device(deviceName = 'Test iPhone') {
    const issued = await call('/v1/auth/device/challenge', { method: 'POST' });
    const { challenge } = (await issued.json()) as { challenge: string };
    const response = await json('/v1/auth/device', {
      ...(await attestedDevice(challenge)),
      deviceName,
    });
    if (response.status !== 201) throw new Error(`device: ${response.status}`);
    const body = (await response.json()) as { token: string; person: { id: string } };
    return { token: body.token, personId: body.person.id };
  }

  return { app, google, apple, clock, call, json, auth, callback, signIn, attestedDevice, device };
}

export async function count(table: string): Promise<number> {
  const row = await env.DB.prepare(`SELECT COUNT(*) AS n FROM ${table}`).first<{ n: number }>();
  return row?.n ?? 0;
}

type Json = Record<string, unknown>;
/** A signed-in owner with a team, for tests that need one. */
export async function ownerWithTeam(h: Harness, email = 'owner@example.com', name = 'Wildcats') {
  const owner = await h.signIn(email);
  const created = await h.json('/v1/teams', { name }, { headers: h.auth(owner.token) });
  if (created.status !== 201) throw new Error(`create team: ${created.status}`);
  const { team } = (await created.json()) as { team: { id: string } };
  return { ...owner, teamId: team.id };
}

export async function invite(h: Harness, token: string, teamId: string, body: Json = {}) {
  const response = await h.json(`/v1/teams/${teamId}/invites`, body, { headers: h.auth(token) });
  if (response.status !== 201) throw new Error(`invite: ${response.status}`);
  return (await response.json()) as { invite: { id: string }; code: string; link: string };
}

/** Signs in, then accepts a team invite code (whether or not it still works). */
export async function signInAndJoin(h: Harness, email: string, code: string) {
  const person = await h.signIn(email);
  await h.json('/v1/team-invites/accept', { code }, { headers: h.auth(person.token) });
  return person;
}

/** Connect flow: /connect → Google → callback → claim the ticket. */
export async function connectYouTube(
  h: Harness,
  token: string,
  opts: { refreshToken?: string } = {},
) {
  const started = await h.json('/v1/youtube/connect', {}, { headers: h.auth(token) });
  if (started.status !== 200) throw new Error(`connect: ${started.status}`);
  const { url } = (await started.json()) as { url: string };
  const state = new URL(url).searchParams.get('state')!;
  const code = h.google.youtubeGrant(
    opts.refreshToken === undefined ? {} : { refreshToken: opts.refreshToken },
  );
  const callback = await h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  const redirect = new URL(callback.headers.get('location')!);
  const ticket = redirect.searchParams.get('ticket');
  const claimed = await h.json('/v1/youtube/connections', { ticket }, { headers: h.auth(token) });
  return { url: new URL(url), redirect, claimed };
}

/** Sets (or clears) the team's YouTube channel as its owner. */
export function setTeamChannel(
  h: Harness,
  token: string,
  teamId: string,
  connectionId: string | null,
) {
  return h.call(`/v1/teams/${teamId}/youtube`, {
    method: 'PUT',
    headers: { ...h.auth(token), 'content-type': 'application/json' },
    body: JSON.stringify({ connectionId }),
  });
}

/** An owner whose team streams to a connected channel (refresh token `refresh-owner`). */
export async function liveReadyTeam(h: Harness) {
  const owner = await ownerWithTeam(h);
  const { claimed } = await connectYouTube(h, owner.token, { refreshToken: 'refresh-owner' });
  const { connection } = (await claimed.json()) as { connection: { id: string } };
  const set = await setTeamChannel(h, owner.token, owner.teamId, connection.id);
  if (set.status !== 200) throw new Error(`team channel: ${set.status}`);
  return { ...owner, connectionId: connection.id };
}
