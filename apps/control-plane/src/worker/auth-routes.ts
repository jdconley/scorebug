import { safeLabel } from '../routes/matches.js';
import { ageRoutes, eligible, enroll, enrollment } from './age-access.js';
import { Hono, type MiddlewareHandler } from 'hono';
import { createMiddleware } from 'hono/factory';
import { z } from 'zod';
import { deleteAccount } from './account.js';
import type { DeleteGoogleCallback } from './account-delete.js';
import type { BillingGoogleCallback } from './web-billing.js';
import { AttestationError, type DeviceAttestation } from './app-attest.js';
import { AppleSignInError, type AppleSignIn } from './apple.js';
import { personEntitlement } from './billing.js';
import { issueSession, linkIdentity } from './link.js';
import { APPLE_REFRESH_TOKEN, seal } from './secret-box.js';
import type { Person, VerifiedIdentity } from './directory.js';
import type { AppEnv, Env, PersonEnv } from './env.js';
import { GoogleOAuthError, type GoogleIdentity, type GoogleOAuth } from './google.js';
import { bearerToken, invalid, limited, readJson, serverTime } from './http.js';
import {
  CHALLENGE_PATTERN,
  normalizeEmail,
  sha256Base64url,
  signChallenge,
  signedStatePurpose,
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
export function requirePerson(
  mode: 'active' | 'adult' | 'account' = 'active',
): MiddlewareHandler<PersonEnv> {
  return createMiddleware<PersonEnv>(async (c, next) => {
    const person = await c.var.directory.sessionPerson(bearerToken(c));
    if (!person) return c.json({ error: 'unauthorized' }, 401);
    if (mode !== 'account' && !eligible(person))
      return c.json({ error: 'age_check_required' }, 403);
    if (mode === 'adult' && person.access !== 'adult')
      return c.json({ error: 'adult_required' }, 403);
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

export type SignInState = Extract<OAuthState, { purpose: 'app' | 'admin' }>;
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
/** An AI app's web sign-in through Google: the agent leg of the shared callback
 * (agent-authorize.ts). */
export type AgentCallback = (
  c: Parameters<MiddlewareHandler<AppEnv>>[0],
  state: Extract<OAuthState, { purpose: 'agent' }>,
) => Promise<Response>;

export function authRoutes(
  google: GoogleOAuth,
  attestation: DeviceAttestation,
  apple: AppleSignIn,
  admin?: AdminCallback,
  youtube?: YouTubeCallback,
  agent?: AgentCallback,
  deleteAccountGoogle?: DeleteGoogleCallback,
  billingGoogle?: BillingGoogleCallback,
) {
  const app = new Hono<AppEnv>();
  app.use('*', async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next());

  app.post('/device/challenge', (c) =>
    c.json({ challenge: signChallenge(c.env.SERVER_SECRET, c.var.directory.now()) }),
  );

  const deviceAccount = z
    .object({
      enrollment,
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
    const person = await enroll(dir, c.env.SERVER_SECRET, input.enrollment);
    if (!person) return c.json({ error: 'approval_required' }, 409);
    const token = await dir.createSession(person.id, input.deviceName ?? null);
    return c.json({ token, person, serverTime: serverTime() }, 201);
  });

  const appleBody = z
    .object({
      adultAcceptance: z.literal(true).optional(),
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
    const token = bearerToken(c);
    const current = await dir.sessionPerson(token);
    if (current && !eligible(current)) return c.json({ error: 'age_check_required' }, 403);
    const result = await linkIdentity(
      dir,
      current,
      identity,
      input.adultAcceptance ? 'adult' : 'existing',
    );
    if (!result.ok) return c.json({ error: result.error }, 409);
    // Only a sign-in that landed trades its code, so a refused one leaves nothing to revoke.
    const refreshToken = input.authorizationCode
      ? await apple.exchange(input.authorizationCode)
      : null;
    if (refreshToken)
      await dir.setRefreshToken(
        identity,
        await seal(c.env.SERVER_SECRET, APPLE_REFRESH_TOKEN, refreshToken),
      );
    return c.json(
      await issueSession(dir, result.person, input.deviceName ?? null, current ? token : ''),
    );
  });

  app.get('/google/start', (c) => {
    const challenge = c.req.query('challenge') ?? '';
    const purpose = c.req.query('purpose') ?? 'app';
    if (!CHALLENGE_PATTERN.test(challenge) || (purpose !== 'app' && purpose !== 'admin'))
      return invalid(c);
    const now = c.var.directory.now();
    const state = signState(c.env.SERVER_SECRET, {
      challenge,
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
    const rawState = c.req.query('state') ?? '';
    const verified = verifyState(c.env.SERVER_SECRET, rawState, c.var.directory.now());
    // One registered redirect URI serves sign-in, channel connections, agent sign-in and web delete.
    if (verified?.purpose === 'youtube')
      return youtube ? youtube(c, verified) : c.json({ error: 'invalid_request' }, 400);
    if (verified?.purpose === 'agent')
      return agent ? agent(c, verified) : c.json({ error: 'invalid_request' }, 400);
    if (verified?.purpose === 'delete')
      return deleteAccountGoogle
        ? deleteAccountGoogle(c, verified)
        : c.json({ error: 'invalid_request' }, 400);
    if (verified?.purpose === 'billing')
      return billingGoogle ? billingGoogle(c, verified) : c.json({ error: 'invalid_request' }, 400);
    if (verified?.purpose === 'delete_apple' || verified?.purpose === 'billing_apple')
      return c.json({ error: 'invalid_request' }, 400);
    const expiredPurpose = !verified ? signedStatePurpose(c.env.SERVER_SECRET, rawState) : null;
    if (expiredPurpose === 'delete')
      return deleteAccountGoogle
        ? deleteAccountGoogle(c, null)
        : c.json({ error: 'invalid_request' }, 400);
    if (expiredPurpose === 'billing')
      return billingGoogle ? billingGoogle(c, null) : c.json({ error: 'invalid_request' }, 400);
    const state = verified;
    const toApp = (status: SignInOutcome['status'], ticket?: string) => {
      const query = new URLSearchParams({ status });
      if (ticket) query.set('ticket', ticket);
      return c.redirect(`${c.env.APP_AUTH_REDIRECT}?${query}`, 302);
    };
    const fail = (status: 'cancelled' | 'error') =>
      state?.purpose === 'admin' && admin ? admin(c, state, { status }) : toApp(status);
    const error = c.req.query('error');
    if (error) return fail(error === 'access_denied' ? 'cancelled' : 'error');
    const code = c.req.query('code');
    if (!state || !code) return fail('error');
    let googleIdentity: GoogleIdentity;
    try {
      googleIdentity = (await google.exchange(code, callbackUrl(c.env))).identity;
    } catch (cause) {
      if (cause instanceof GoogleOAuthError) {
        console.warn('googleIdentityexchange_failed', cause.code);
        return fail('error');
      }
      throw cause;
    }
    if (!googleIdentity.emailVerified) return fail('error');
    const identity: VerifiedIdentity = {
      provider: 'google',
      subject: googleIdentity.sub,
      email: normalizeEmail(googleIdentity.email),
      emailVerified: true,
      name: googleIdentity.name,
      picture: googleIdentity.picture,
    };
    const dir = c.var.directory;
    if (state.purpose === 'admin' && admin) {
      // An admin sign-in stores nothing for an account that is not an admin.
      if (!isAdmin(c.env, identity.email)) return admin(c, state, { status: 'error' });
      const linked = await linkIdentity(dir, null, identity);
      return admin(
        c,
        state,
        linked.ok ? { status: 'ok', person: linked.person } : { status: 'error' },
      );
    }
    // The app redeems the ticket with its own session, which decides what the identity links to.
    return toApp('ok', await dir.createTicket(identity, state.challenge));
  });

  const redeem = z
    .object({
      adultAcceptance: z.literal(true).optional(),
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
    if (!identity) return c.json({ error: 'ticket_invalid' }, 401);
    const token = bearerToken(c);
    const current = await dir.sessionPerson(token);
    if (current && !eligible(current)) return c.json({ error: 'age_check_required' }, 403);
    const result = await linkIdentity(
      dir,
      current,
      identity,
      input.adultAcceptance ? 'adult' : 'existing',
    );
    if (!result.ok) return c.json({ error: result.error }, 409);
    return c.json(
      await issueSession(dir, result.person, input.deviceName ?? null, current ? token : ''),
    );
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
  app.use('*', requirePerson('account'));
  app.route('/', ageRoutes());
  app.get('/', async (c) => {
    const person = c.var.person;
    const [teams, identities, entitlement] = await Promise.all([
      eligible(person) ? c.var.directory.teamsFor(person.id) : [],
      c.var.directory.identities(person.id),
      personEntitlement(c.env.DB, person.id, c.var.directory.now()),
    ]);
    return c.json({
      person,
      identities,
      teams: teams.map(({ id, name, shortName, color, slug, role }) => ({
        id,
        name,
        shortName,
        color,
        slug,
        role,
      })),
      entitlement,
      serverTime: serverTime(),
    });
  });
  const rename = z
    .object({ name: z.string().trim().min(1).max(64).refine(safeLabel).nullable() })
    .strict();
  /** The name teammates see; device accounts start without one. */
  app.patch('/', requirePerson(), async (c) => {
    const input = await readJson(c, rename);
    if (!input) return invalid(c);
    const person = await c.var.directory.renamePerson(c.var.person.id, input.name);
    return c.json({ person, serverTime: serverTime() });
  });
  /** Deletes the account for good: see account.ts. */
  app.delete('/', async (c) => {
    await deleteAccount(c, google, apple);
    return c.body(null, 204);
  });
  return app;
}
