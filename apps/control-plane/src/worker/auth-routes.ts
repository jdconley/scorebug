import { Hono, type MiddlewareHandler } from 'hono';
import { createMiddleware } from 'hono/factory';
import { z } from 'zod';
import { deleteAccount } from './account.js';
import { AttestationError, type DeviceAttestation } from './app-attest.js';
import { AppleSignInError, type AppleSignIn } from './apple.js';
import { issueSession, linkIdentity } from './link.js';
import { APPLE_REFRESH_TOKEN, seal } from './secret-box.js';
import type { Person, VerifiedIdentity } from './directory.js';
import type { AppEnv, Env, PersonEnv } from './env.js';
import { GoogleOAuthError, type GoogleIdentity, type GoogleOAuth } from './google.js';
import { bearerToken, invalid, limited, readJson, serverTime } from './http.js';
import {
  CHALLENGE_PATTERN,
  normalizeEmail,
  normalizeTeamInviteCode,
  routeCodeHash,
  sha256Base64url,
  signChallenge,
  signState,
  STATE_TTL_MS,
  verifyChallenge,
  VERIFIER_PATTERN,
  verifyState,
  type OAuthState,
} from './state.js';

export type { Person };
export const SIGN_IN_SCOPES = ['openid', 'email', 'profile'];

/** Bearer session token → `c.var.person`, else 401. */
export function requirePerson(): MiddlewareHandler<PersonEnv> {
  return createMiddleware<PersonEnv>(async (c, next) => {
    const person = await c.var.directory.sessionPerson(bearerToken(c));
    if (!person) return c.json({ error: 'unauthorized' }, 401);
    c.set('person', person);
    await next();
  });
}

/** ADMIN_EMAILS, a comma-separated Worker secret, compared normalized. */
export const isAdmin = (env: Env, email: string | null) =>
  email !== null &&
  (env.ADMIN_EMAILS ?? '')
    .split(',')
    .map(normalizeEmail)
    .filter(Boolean)
    .includes(normalizeEmail(email));

export const callbackUrl = (env: Env) => `${env.PUBLIC_URL}/v1/auth/google/callback`;

export type SignInOutcome = { status: 'ok'; person: Person } | { status: 'cancelled' | 'error' };

export type SignInState = Exclude<OAuthState, { purpose: 'youtube' }>;
/** What the callback does with a signed-in admin browser; set up by the admin page. */
export type AdminCallback = (
  c: Parameters<MiddlewareHandler<AppEnv>>[0],
  state: SignInState,
  outcome: SignInOutcome,
) => Promise<Response>;
/** The YouTube channel connection leg of the shared callback (youtube-routes.ts). */
export type YouTubeCallback = (
  c: Parameters<MiddlewareHandler<AppEnv>>[0],
  state: Extract<OAuthState, { purpose: 'youtube' }>,
) => Promise<Response>;

/**
 * Signs in a Google-verified identity: stores the person and accepts every live invite bound
 * to its email, plus `invite` when it is a live team invite this person may accept. An admin
 * sign-in stores nothing for an account that is not an admin.
 */
async function admit(
  c: Parameters<MiddlewareHandler<AppEnv>>[0],
  identity: GoogleIdentity,
  invite: string | null,
  admin: boolean,
): Promise<Person | null> {
  if (!identity.emailVerified) return null;
  const dir = c.var.directory;
  const email = normalizeEmail(identity.email);
  if (admin && !isAdmin(c.env, email)) return null;
  const code = invite ? normalizeTeamInviteCode(invite) : null;
  const [emailInvites, linkRow] = await Promise.all([
    dir.emailInvites(email),
    code ? dir.liveInviteByHash(routeCodeHash(c.env.SERVER_SECRET, 'team-invite', code)) : null,
  ]);
  const link = linkRow && (linkRow.email === null || linkRow.email === email) ? linkRow : null;
  const owner = await dir.identityOwner('google', identity.sub);
  const person = owner
    ? (await dir.person(owner))!
    : await dir.addIdentity((await dir.createDevicePerson()).id, {
        provider: 'google',
        subject: identity.sub,
        email,
        emailVerified: true,
        name: identity.name,
        picture: identity.picture,
      });
  const teams = new Set([...emailInvites, ...(link ? [link] : [])].map((row) => row.team_id));
  for (const teamId of teams) await dir.join(teamId, person.id);
  return person;
}

export function authRoutes(
  google: GoogleOAuth,
  attestation: DeviceAttestation,
  apple: AppleSignIn,
  admin?: AdminCallback,
  youtube?: YouTubeCallback,
) {
  const app = new Hono<AppEnv>();
  app.use('*', async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next());

  app.post('/device/challenge', (c) =>
    c.json({ challenge: signChallenge(c.env.SERVER_SECRET, c.var.directory.now()) }),
  );

  const deviceAccount = z
    .object({
      challenge: z.string().max(128),
      keyId: z.string().regex(/^[A-Za-z0-9+/]{43}=$/),
      attestation: z.base64().max(16_384),
      deviceName: z.string().trim().min(1).max(64).optional(),
    })
    .strict();
  /** First launch: a person with no identity, for a phone App Attest vouches for. */
  app.post('/device', async (c) => {
    const input = await readJson(c, deviceAccount);
    if (!input) return invalid(c);
    const dir = c.var.directory;
    if (!verifyChallenge(c.env.SERVER_SECRET, input.challenge, dir.now()))
      return c.json({ error: 'challenge_invalid' }, 401);
    try {
      await attestation.verify({
        keyId: input.keyId,
        attestation: Uint8Array.from(atob(input.attestation), (ch) => ch.charCodeAt(0)),
        clientDataHash: new Uint8Array(
          await crypto.subtle.digest('SHA-256', new TextEncoder().encode(input.challenge)),
        ),
        now: dir.now(),
      });
    } catch (cause) {
      if (!(cause instanceof AttestationError)) throw cause;
      console.warn('device_attestation_refused', cause.code);
      return c.json({ error: 'attestation_invalid' }, 401);
    }
    if (!(await dir.claimAttestKey(input.keyId)))
      return c.json({ error: 'attestation_invalid' }, 401);
    const person = await dir.createDevicePerson();
    const token = await dir.createSession(person.id, input.deviceName ?? null);
    return c.json({ token, person, serverTime: serverTime() }, 201);
  });

  const appleBody = z
    .object({
      identityToken: z.string().min(1).max(8192),
      nonce: z.string().min(16).max(128),
      authorizationCode: z.string().min(1).max(512).optional(),
      givenName: z.string().trim().max(64).optional(),
      familyName: z.string().trim().max(64).optional(),
      deviceName: z.string().trim().min(1).max(64).optional(),
    })
    .strict();
  /** Native Sign in with Apple. With a session, links to (or merges away) that person. */
  app.post('/apple', async (c) => {
    const input = await readJson(c, appleBody);
    if (!input) return invalid(c);
    const dir = c.var.directory;
    let identity: VerifiedIdentity;
    try {
      identity = await apple.verify(input.identityToken, input.nonce, dir.now());
    } catch (cause) {
      if (!(cause instanceof AppleSignInError)) throw cause;
      console.warn('apple_token_refused', cause.code);
      return c.json({ error: 'apple_token_invalid' }, 401);
    }
    const name = [input.givenName, input.familyName].filter(Boolean).join(' ');
    if (name) identity = { ...identity, name };
    const refreshToken = input.authorizationCode
      ? await apple.exchange(input.authorizationCode)
      : null;
    const token = bearerToken(c);
    const current = await dir.sessionPerson(token);
    const result = await linkIdentity(
      dir,
      current,
      identity,
      refreshToken ? await seal(c.env.SERVER_SECRET, APPLE_REFRESH_TOKEN, refreshToken) : null,
    );
    if (!result.ok) {
      if (refreshToken) await apple.revoke(refreshToken);
      return c.json({ error: result.error }, 409);
    }
    return c.json(
      await issueSession(dir, result.person, input.deviceName ?? null, current ? token : ''),
    );
  });

  app.get('/google/start', (c) => {
    const challenge = c.req.query('challenge') ?? '';
    const invite = c.req.query('invite') ?? null;
    const purpose = c.req.query('purpose') ?? 'app';
    if (
      !CHALLENGE_PATTERN.test(challenge) ||
      (purpose !== 'app' && purpose !== 'admin') ||
      (invite !== null && invite.length > 32)
    )
      return invalid(c);
    const now = c.var.directory.now();
    const state = signState(c.env.SERVER_SECRET, {
      challenge,
      invite,
      purpose,
      exp: now + STATE_TTL_MS,
    });
    return c.redirect(
      google.authorizeUrl({
        state,
        scopes: SIGN_IN_SCOPES,
        redirectUri: callbackUrl(c.env),
        prompt: 'select_account',
      }),
      302,
    );
  });

  app.get('/google/callback', async (c) => {
    const verified = verifyState(
      c.env.SERVER_SECRET,
      c.req.query('state') ?? '',
      c.var.directory.now(),
    );
    // One registered redirect URI serves sign-in and channel connections.
    if (verified?.purpose === 'youtube')
      return youtube ? youtube(c, verified) : c.json({ error: 'invalid_request' }, 400);
    const state = verified;
    let ticketIdentity: VerifiedIdentity | null = null;
    const toApp = (outcome: SignInOutcome, ticket?: string) => {
      const query = new URLSearchParams({ status: outcome.status });
      if (ticket) query.set('ticket', ticket);
      return c.redirect(`${c.env.APP_AUTH_REDIRECT}?${query}`, 302);
    };
    const finish = async (outcome: SignInOutcome) => {
      if (state?.purpose === 'admin' && admin) return admin(c, state, outcome);
      if (outcome.status !== 'ok' || !state || !ticketIdentity) return toApp(outcome);
      return toApp(outcome, await c.var.directory.createTicket(ticketIdentity, state.challenge));
    };
    const error = c.req.query('error');
    if (error) return finish({ status: error === 'access_denied' ? 'cancelled' : 'error' });
    const code = c.req.query('code');
    if (!state || !code) return finish({ status: 'error' });
    let identity: GoogleIdentity;
    try {
      identity = (await google.exchange(code, callbackUrl(c.env))).identity;
    } catch (cause) {
      if (cause instanceof GoogleOAuthError) {
        console.warn('google_exchange_failed', cause.code);
        return finish({ status: 'error' });
      }
      throw cause;
    }
    ticketIdentity = {
      provider: 'google',
      subject: identity.sub,
      email: identity.email,
      emailVerified: identity.emailVerified,
      name: identity.name,
      picture: identity.picture,
    };
    const person = await admit(c, identity, state.invite, state.purpose === 'admin');
    return finish(person ? { status: 'ok', person } : { status: 'error' });
  });

  const redeem = z
    .object({
      ticket: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
      verifier: z.string().regex(VERIFIER_PATTERN),
      deviceName: z.string().trim().min(1).max(64).optional(),
    })
    .strict();
  app.post('/session', async (c) => {
    const input = await readJson(c, redeem);
    if (!input) return invalid(c);
    const dir = c.var.directory;
    const identity = await dir.redeemTicket(input.ticket, sha256Base64url(input.verifier));
    const personId = identity ? await dir.identityOwner(identity.provider, identity.subject) : null;
    const person = personId ? await dir.person(personId) : null;
    if (!person) return c.json({ error: 'ticket_invalid' }, 401);
    const token = await dir.createSession(person.id, input.deviceName ?? null);
    return c.json({ token, person, serverTime: serverTime() });
  });

  app.delete('/session', async (c) => {
    const token = bearerToken(c);
    if (!(await c.var.directory.sessionPerson(token)))
      return c.json({ error: 'unauthorized' }, 401);
    await c.var.directory.revokeSession(token);
    return c.body(null, 204);
  });
  return app;
}

export function meRoutes(google: GoogleOAuth, apple: AppleSignIn) {
  const app = new Hono<PersonEnv>();
  app.get('/', requirePerson(), async (c) => {
    const person = c.var.person;
    const [teams, identities] = await Promise.all([
      c.var.directory.teamsFor(person.id),
      c.var.directory.identities(person.id),
    ]);
    return c.json({
      person,
      identities,
      teams: teams.map(({ id, name, shortName, color, role }) => ({
        id,
        name,
        shortName,
        color,
        role,
      })),
      serverTime: serverTime(),
    });
  });
  /** Deletes the account for good: see account.ts. */
  app.delete('/', requirePerson(), async (c) => {
    await deleteAccount(c, google, apple);
    return c.body(null, 204);
  });
  return app;
}
