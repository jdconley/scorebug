// The agent API's /authorize: one consent page whose approve buttons are "Continue with Apple"
// and "Continue with Google", and the sign-in legs behind them. The OAuth library keeps the
// authorization request server-side and binds each step to this browser with a cookie; we only
// ever recover it from storage (finishUpstream), never from the form or the callback URL.
//
// Web sign-in finds a person and never creates one: an AI app connects to an account someone
// already made in the Scorebug app.
import {
  AuthorizationError,
  authorizationErrorRedirect,
  CimdFetchError,
  type AuthRequest,
  type ResumedUpstream,
} from '@cloudflare/workers-oauth-provider';
import { Hono, type Context } from 'hono';
import type { DeleteAppleCallback } from './account-delete.js';
import type { BillingAppleCallback } from './web-billing.js';
import { AGENT_SCOPES, agentLimit, agentOAuth, type AgentProps } from './agent-oauth.js';
import { consentPage, errorPage, noAccountPage, render, type ErrorKind } from './agent-pages.js';
import { AppleSignInError, type AppleSignIn } from './apple.js';
import { callbackUrl, SIGN_IN_SCOPES, type AgentCallback } from './auth-routes.js';
import type { AppEnv, Env } from './env.js';
import { GoogleOAuthError, type GoogleOAuth } from './google.js';
import { signedStatePurpose, signState, STATE_TTL_MS, verifyState } from './state.js';

type Provider = 'apple' | 'google';
/** Saved with the approved request by beginUpstream, so a callback finishes only its own leg. */
type Upstream = { provider: Provider };

export const appleCallbackUrl = (env: Env) => `${env.PUBLIC_URL}/oauth/apple/callback`;
const appleEnabled = (env: Env) => (env.APPLE_WEB_SERVICES_ID ?? '').trim() !== '';

/** The agent scopes the client asked for, or both when it asked for none of them. */
export function grantedScopes(requested: readonly string[]): string[] {
  const granted = AGENT_SCOPES.filter((scope) => requested.includes(scope));
  return granted.length ? granted : [...AGENT_SCOPES];
}

function redirect(location: string, headers = new Headers()) {
  headers.set('Location', location);
  return new Response(null, { status: 302, headers });
}

/**
 * Expected failures: a redirect back to the client only when the library validated it
 * (`redirectTo`), otherwise our page. `kind` is what an AuthorizationError without a redirect
 * means here. Anything else is a bug or an outage: rethrown, it becomes a 500.
 */
function failure(c: Context<AppEnv>, error: unknown, kind: ErrorKind, headers?: Headers) {
  if (error instanceof AuthorizationError && error.redirectTo) return redirect(error.redirectTo);
  if (error instanceof CimdFetchError) {
    console.warn('agent_client_metadata_failed', error.metadataUrl, error.detail);
    return render(errorPage(c, 'unverifiable'), 400, headers);
  }
  if (error instanceof AuthorizationError) {
    console.warn('agent_authorize_refused', error.code, error.description);
    // The library's wording for a client_id it doesn't know.
    const unregistered = kind === 'invalid' && error.description === 'Invalid client_id';
    return render(errorPage(c, unregistered ? 'unregistered' : kind), 400, headers);
  }
  throw error;
}

/** After either sign-in: the person who linked this identity in the app, or a page saying
 * there is none. Clears the upstream cookie either way. */
async function finish(
  c: Context<AppEnv>,
  resumed: ResumedUpstream<Upstream>,
  provider: Provider,
  subject: string,
) {
  const { helpers } = agentOAuth(c.env);
  const personId = await c.var.directory.identityOwner(provider, subject);
  if (!personId || (await c.var.directory.person(personId))?.access !== 'adult') {
    const { clientName } = await helpers.describeConsent(resumed.request);
    return render(
      noAccountPage(c, {
        provider,
        clientName,
        back: authorizationErrorRedirect(resumed.request, 'access_denied'),
      }),
      200,
      resumed.headers,
    );
  }
  const { redirectTo } = await helpers.completeAuthorization({
    request: resumed.request,
    userId: personId,
    metadata: {},
    scope: resumed.request.scope,
    props: { personId } satisfies AgentProps,
  });
  return redirect(redirectTo, resumed.headers);
}

/** The client's redirect URI with an error, for a sign-in that ended without an identity. */
const toClient = (
  resumed: ResumedUpstream<Upstream>,
  code: 'access_denied' | 'server_error',
  description?: string,
) => redirect(authorizationErrorRedirect(resumed.request, code, description), resumed.headers);

/** The `agent` leg of the shared Google callback (auth-routes.ts). The signed state carries the
 * library's upstream state, which finishUpstream reads from the URL. */
export const agentGoogleCallback =
  (google: GoogleOAuth): AgentCallback =>
  async (c, state) => {
    const url = new URL(c.req.url);
    url.searchParams.set('state', state.upstream);
    // A copy with the library's state, keeping the headers (the binding cookie).
    const upstream = new Request(url, c.req.raw);
    let resumed: ResumedUpstream<Upstream>;
    try {
      resumed = await agentOAuth(c.env).helpers.finishUpstream<Upstream>(upstream);
    } catch (error) {
      return failure(c, error, 'expired');
    }
    if (resumed.data?.provider !== 'google')
      return render(errorPage(c, 'expired'), 400, resumed.headers);
    if (c.req.query('error')) return toClient(resumed, 'access_denied');
    const code = c.req.query('code');
    if (!code) return toClient(resumed, 'server_error', 'Google sent no code');
    let identity;
    try {
      identity = (await google.exchange(code, callbackUrl(c.env))).identity;
    } catch (error) {
      if (!(error instanceof GoogleOAuthError)) throw error;
      console.warn('agent_google_exchange_failed', error.code);
      return toClient(resumed, 'server_error', 'Google sign-in failed');
    }
    if (!identity.emailVerified)
      return toClient(resumed, 'access_denied', 'This Google account has no verified email');
    try {
      return await finish(c, resumed, 'google', identity.sub);
    } catch (error) {
      return failure(c, error, 'expired', resumed.headers);
    }
  };

/** GET/POST /authorize and the Apple callback. Mount before agentOAuthRoutes (/oauth/*). */
export function agentAuthorizeRoutes(
  google: GoogleOAuth,
  apple: AppleSignIn,
  deleteAccountApple?: DeleteAppleCallback,
  billingApple?: BillingAppleCallback,
) {
  const app = new Hono<AppEnv>();

  // GET too: every page view writes a consent transaction to KV.
  app.get('/authorize', agentLimit('authorize'), async (c) => {
    const { helpers } = agentOAuth(c.env);
    try {
      const request = await helpers.parseAuthRequest(c.req.raw);
      // describeConsent first: a failed client lookup leaves nothing in KV.
      const details = await helpers.describeConsent(request);
      const consent = await helpers.beginConsent(request);
      return render(
        consentPage(c, {
          details,
          scopes: grantedScopes(request.scope),
          handle: consent.handle,
          apple: appleEnabled(c.env),
        }),
        200,
        consent.headers,
      );
    } catch (error) {
      return failure(c, error, 'invalid');
    }
  });

  app.post('/authorize', agentLimit('authorize'), async (c) => {
    const form = await c.req.parseBody();
    const handle = typeof form.handle === 'string' ? form.handle : '';
    const decision = form.decision;
    const { helpers } = agentOAuth(c.env);
    try {
      if (decision === 'cancel') {
        const denied = await helpers.denyConsent(c.req.raw, handle);
        return new Response(null, { status: 302, headers: denied.headers });
      }
      if (decision !== 'google' && !(decision === 'apple' && appleEnabled(c.env)))
        return render(errorPage(c, 'expired'), 400);
      const approved = await helpers.approveConsent(c.req.raw, handle);
      // The scopes the page showed, from the stored request, not the form. Not via
      // approveConsent's `scope`: the stored request is only readable by consuming the handle.
      const request: AuthRequest = {
        ...approved.request,
        scope: grantedScopes(approved.request.scope),
      };
      const { state, headers } = await helpers.beginUpstream(request, {
        data: { provider: decision } satisfies Upstream,
        headers: approved.headers,
      });
      const location =
        decision === 'google'
          ? google.authorizeUrl({
              state: signState(c.env.SERVER_SECRET, {
                purpose: 'agent',
                upstream: state,
                exp: c.var.directory.now() + STATE_TTL_MS,
              }),
              scopes: SIGN_IN_SCOPES,
              redirectUri: callbackUrl(c.env),
              prompt: 'select_account',
            })
          : apple.webAuthorizeUrl({ state, redirectUri: appleCallbackUrl(c.env) });
      if (!location) throw new Error('web Sign in with Apple is not configured');
      return redirect(location, headers);
    } catch (error) {
      return failure(c, error, 'expired');
    }
  });

  app.get('/oauth/apple/callback', agentLimit('apple'), async (c) => {
    const rawState = c.req.query('state') ?? '';
    const verified = verifyState(c.env.SERVER_SECRET, rawState, c.var.directory.now());
    if (verified?.purpose === 'delete_apple' && deleteAccountApple)
      return deleteAccountApple(c, verified);
    if (verified?.purpose === 'billing_apple' && billingApple) return billingApple(c, verified);
    const expiredPurpose = !verified ? signedStatePurpose(c.env.SERVER_SECRET, rawState) : null;
    if (expiredPurpose === 'delete_apple' && deleteAccountApple) return deleteAccountApple(c, null);
    if (expiredPurpose === 'billing_apple' && billingApple) return billingApple(c, null);
    let resumed: ResumedUpstream<Upstream>;
    try {
      resumed = await agentOAuth(c.env).helpers.finishUpstream<Upstream>(c.req.raw);
    } catch (error) {
      return failure(c, error, 'expired');
    }
    if (resumed.data?.provider !== 'apple')
      return render(errorPage(c, 'expired'), 400, resumed.headers);
    if (c.req.query('error')) return toClient(resumed, 'access_denied');
    const code = c.req.query('code');
    if (!code) return toClient(resumed, 'server_error', 'Apple sent no code');
    let subject: string;
    try {
      subject = (await apple.exchangeWeb(code, appleCallbackUrl(c.env), c.var.directory.now()))
        .subject;
    } catch (error) {
      if (!(error instanceof AppleSignInError)) throw error;
      console.warn('agent_apple_exchange_failed', error.code);
      return toClient(resumed, 'server_error', 'Sign in with Apple failed');
    }
    try {
      return await finish(c, resumed, 'apple', subject);
    } catch (error) {
      return failure(c, error, 'expired', resumed.headers);
    }
  });

  return app;
}
