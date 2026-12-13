// Self-service web account deletion at https://scorebug.live/account/delete.
//
// A person who doesn't have the app handy signs in with Apple or Google (reusing the same
// registered callbacks as /authorize and the app), reviews what will be removed, and confirms.
// Confirmation calls deleteAccountForPerson — the exact same immediate deletion as DELETE /v1/me.
// Server-rendered, no client JS.
import { createHmac, timingSafeEqual } from 'node:crypto';
import { Hono, type Context } from 'hono';
import { deleteCookie, getCookie, setCookie } from 'hono/cookie';
import { html } from 'hono/html';
import { canonical } from '../canonical-json.js';
import { deleteAccountForPerson } from './account.js';
import { appleCallbackUrl } from './agent-authorize.js';
import { appleLogo, googleLogo, render, warning } from './agent-pages.js';
import { AppleSignInError, type AppleSignIn } from './apple.js';
import { callbackUrl, SIGN_IN_SCOPES } from './auth-routes.js';
import type { Person, Provider } from './directory.js';
import type { AppEnv, Env } from './env.js';
import { GoogleOAuthError, type GoogleOAuth } from './google.js';
import { limited } from './http.js';
import { page } from './site.js';
import { randomToken, sha256Base64url, signState, STATE_TTL_MS, type OAuthState } from './state.js';
import { channels } from './youtube-routes.js';

export const DELETE_ACCOUNT_PATH = '/account/delete';
const START_PATH = '/account/delete/start';
const FLOW_COOKIE = '__Host-sb_del_flow';
const CONFIRM_COOKIE = '__Host-sb_del_confirm';
const COOKIE_MAX_AGE_S = Math.floor(STATE_TTL_MS / 1000);

const appleEnabled = (env: Env) => (env.APPLE_WEB_SERVICES_ID ?? '').trim() !== '';

export type DeleteGoogleState = Extract<OAuthState, { purpose: 'delete' }>;
export type DeleteAppleState = Extract<OAuthState, { purpose: 'delete_apple' }>;
export type DeleteGoogleCallback = (
  c: Context<AppEnv>,
  state: DeleteGoogleState | null,
) => Promise<Response>;
export type DeleteAppleCallback = (
  c: Context<AppEnv>,
  state: DeleteAppleState | null,
) => Promise<Response>;

type ConfirmPayload = { personId: string; nonce: string; exp: number };

const confirmMac = (secret: string, payload: string) =>
  createHmac('sha256', secret)
    .update(canonical(['delete-confirm', payload]))
    .digest('base64url');

function signConfirm(secret: string, data: ConfirmPayload): string {
  const payload = Buffer.from(JSON.stringify(data)).toString('base64url');
  return `${payload}.${confirmMac(secret, payload)}`;
}

function verifyConfirm(secret: string, raw: string, now: number): ConfirmPayload | null {
  const [payload, signature, extra] = raw.split('.');
  if (!payload || !signature || extra !== undefined) return null;
  const expected = Buffer.from(confirmMac(secret, payload));
  const given = Buffer.from(signature);
  if (expected.length !== given.length || !timingSafeEqual(expected, given)) return null;
  try {
    const parsed = JSON.parse(
      Buffer.from(payload, 'base64url').toString('utf8'),
    ) as Partial<ConfirmPayload>;
    if (
      typeof parsed.personId !== 'string' ||
      !parsed.personId ||
      typeof parsed.nonce !== 'string' ||
      !parsed.nonce ||
      typeof parsed.exp !== 'number' ||
      parsed.exp <= now
    )
      return null;
    return { personId: parsed.personId, nonce: parsed.nonce, exp: parsed.exp };
  } catch {
    return null;
  }
}

function safeEqual(a: string, b: string): boolean {
  const ab = Buffer.from(a);
  const bb = Buffer.from(b);
  return ab.length === bb.length && timingSafeEqual(ab, bb);
}

/** Sets or clears a cookie in a Headers bag (render() returns a fresh Response). */
function cookieHeader(
  name: string,
  value: string,
  opts: { maxAge: number; sameSite: 'Lax' | 'Strict' },
): string {
  return `${name}=${value}; Path=/; Max-Age=${opts.maxAge}; HttpOnly; Secure; SameSite=${opts.sameSite}`;
}

const clearFlowHeader = () => cookieHeader(FLOW_COOKIE, '', { maxAge: 0, sameSite: 'Lax' });
const clearConfirmHeader = () =>
  cookieHeader(CONFIRM_COOKIE, '', { maxAge: 0, sameSite: 'Strict' });

function signInCard(c: Context<AppEnv>, notice?: string) {
  const apple = appleEnabled(c.env);
  return page(
    c,
    {
      title: 'Delete your account · Scorebug Live',
      description: 'Permanently delete your Scorebug account and stored YouTube connections.',
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<section class="card">
      <h1>Delete your account</h1>
      <p class="lede">
        Sign in to permanently delete your Scorebug account, solo teams, and YouTube connections
        right away.
      </p>
      ${notice ? html`<p class="callout" role="note">${warning}<span>${notice}</span></p>` : ''}
      <form method="post" action="${START_PATH}">
        ${
          apple
            ? html`<button class="button apple" type="submit" name="provider" value="apple">
                ${appleLogo}Continue with Apple
              </button>`
            : ''
        }
        <button class="button google" type="submit" name="provider" value="google">
          ${googleLogo}Continue with Google
        </button>
        <p class="hint">
          ${
            apple
              ? 'Sign in with the Apple or Google account you use in the Scorebug app.'
              : 'Sign in with the Google account you use in the Scorebug app.'
          }
          Using Scorebug without signing in? Open Settings, then Delete account in the app.
        </p>
      </form>
    </section>`,
  );
}

function noAccountCard(c: Context<AppEnv>, provider: Provider) {
  const account = provider === 'apple' ? 'Apple ID' : 'Google account';
  return page(
    c,
    {
      title: 'No Scorebug account · Scorebug Live',
      description: 'No Scorebug account uses this sign-in.',
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<section class="card">
      <h1>No Scorebug account</h1>
      <p class="lede">
        No Scorebug account uses this ${account}. Nothing is stored for it on Scorebug.
      </p>
      <div class="actions">
        <a class="button secondary" href="${DELETE_ACCOUNT_PATH}">Try another account</a>
      </div>
    </section>`,
  );
}

function problemCard(c: Context<AppEnv>, heading: string, message: string) {
  return page(
    c,
    {
      title: `${heading} · Scorebug Live`,
      description: message,
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<section class="card">
      <h1>${heading}</h1>
      <p class="lede">${message}</p>
      <div class="actions">
        <a class="button secondary" href="${DELETE_ACCOUNT_PATH}">Start again</a>
      </div>
    </section>`,
  );
}

function deletedCard(c: Context<AppEnv>) {
  return page(
    c,
    {
      title: 'Account deleted · Scorebug Live',
      description: 'Your Scorebug account and stored data have been deleted.',
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<section class="card">
      <h1>Account deleted</h1>
      <p class="lede">
        Your Scorebug account has been deleted. You've been signed out on every device, any YouTube
        connections and Sign in with Apple access have been revoked and removed, and teams only you
        were on have been deleted.
      </p>
      <p class="footnote">Recordings saved on your iPhone stay on your iPhone.</p>
      <div class="actions">
        <a class="button secondary" href="/">Back to Scorebug Live</a>
      </div>
    </section>`,
  );
}

async function confirmCard(c: Context<AppEnv>, person: Person, nonce: string) {
  const dir = c.var.directory;
  const store = channels(c, dir.now);
  const [teams, memberships, connections, identities] = await Promise.all([
    dir.teamsFor(person.id),
    dir.membershipsWithCounts(person.id),
    store.connections(person.id),
    dir.identities(person.id),
  ]);
  const counts = new Map(memberships.map((m) => [m.teamId, m.members]));
  const soloTeams = teams.filter((t) => (counts.get(t.id) ?? 0) === 1);
  const sharedTeams = teams.filter((t) => (counts.get(t.id) ?? 0) > 1);
  const accountLabel =
    person.email ??
    identities.find((i) => i.email)?.email ??
    person.name ??
    'your Scorebug account';

  const joinNames = (names: string[]) =>
    names.length <= 3
      ? names.join(', ')
      : `${names.slice(0, 3).join(', ')} and ${names.length - 3} more`;

  return page(
    c,
    {
      title: 'Confirm account deletion · Scorebug Live',
      description: 'Confirm permanent deletion of your Scorebug account.',
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<section class="card">
      <h1><span class="verb">Confirm deletion</span></h1>
      <p class="lede">
        Signed in as <strong>${accountLabel}</strong>. Deleting your account happens right away.
      </p>
      <ul class="summary">
        <li>
          <strong>Account &amp; sign-ins:</strong> Your Scorebug account, sessions on every device,
          Sign in with Apple access, and connected AI agents will be removed.
        </li>
        ${
          connections.length > 0
            ? html`<li>
                <strong>YouTube (${connections.length}):</strong>
                ${joinNames(connections.map((conn) => conn.channelTitle))} — Scorebug's access is
                revoked, stored tokens and channel data are deleted, and any live match streaming to
                it stops.
              </li>`
            : html`<li><strong>YouTube:</strong> No YouTube channels are currently connected.</li>`
        }
        ${
          soloTeams.length > 0
            ? html`<li>
                <strong>Teams deleted (${soloTeams.length}):</strong>
                ${joinNames(soloTeams.map((t) => t.name))} — deleted along with their matches.
              </li>`
            : ''
        }
        ${
          sharedTeams.length > 0
            ? html`<li>
                <strong>Teams you'll leave (${sharedTeams.length}):</strong>
                ${joinNames(sharedTeams.map((t) => t.name))} — these teams keep going without you
                (if you're the only owner, the longest-standing eligible adult becomes owner, or the
                team is paused if none is eligible). Any teen permissions you granted end.
              </li>`
            : ''
        }
      </ul>
      <p class="callout" role="note">
        ${warning}<span
          >This can't be undone. Recordings already saved on your iPhone stay on your iPhone.</span
        >
      </p>
      <form method="post" action="${DELETE_ACCOUNT_PATH}">
        <input type="hidden" name="confirm" value="${nonce}" />
        <button class="button danger" type="submit" name="decision" value="delete">
          Delete my account
        </button>
        <button class="cancel" type="submit" name="decision" value="cancel">Cancel</button>
      </form>
    </section>`,
  );
}

/** Shared OAuth callback finisher: binds the signed-in identity to a SameSite=Strict cookie. */
async function finishSignIn(c: Context<AppEnv>, provider: Provider, subject: string) {
  const headers = new Headers();
  headers.append('Set-Cookie', clearFlowHeader());
  const personId = await c.var.directory.identityOwner(provider, subject);
  if (!personId) return render(noAccountCard(c, provider), 200, headers);
  const token = signConfirm(c.env.SERVER_SECRET, {
    personId,
    nonce: randomToken(),
    exp: c.var.directory.now() + STATE_TTL_MS,
  });
  headers.append(
    'Set-Cookie',
    cookieHeader(CONFIRM_COOKIE, token, { maxAge: COOKIE_MAX_AGE_S, sameSite: 'Strict' }),
  );
  // Same-origin meta refresh so the SameSite=Strict confirmation cookie rides the GET.
  const body = page(
    c,
    {
      title: 'Continue · Scorebug Live',
      description: 'Continue to confirm account deletion.',
      path: DELETE_ACCOUNT_PATH,
      noindex: true,
    },
    html`<meta http-equiv="refresh" content="0;url=${DELETE_ACCOUNT_PATH}" />
      <section class="card">
        <h1>One more step</h1>
        <p class="lede">Review what will be deleted before confirming.</p>
        <div class="actions">
          <a class="button" href="${DELETE_ACCOUNT_PATH}">Continue</a>
        </div>
      </section>`,
  );
  return render(body, 200, headers);
}

function checkFlowCookie(c: Context<AppEnv>, state: DeleteGoogleState | DeleteAppleState | null) {
  const verifier = getCookie(c, FLOW_COOKIE) ?? '';
  if (!state || !verifier || sha256Base64url(verifier) !== state.challenge) return false;
  return true;
}

/** The `delete` leg of /v1/auth/google/callback. */
export const deleteAccountGoogleCallback =
  (google: GoogleOAuth): DeleteGoogleCallback =>
  async (c, state) => {
    const clear = new Headers([['Set-Cookie', clearFlowHeader()]]);
    const error = c.req.query('error');
    if (error === 'access_denied') {
      return render(signInCard(c, 'Sign-in was cancelled. No changes were made.'), 200, clear);
    }
    if (!checkFlowCookie(c, state)) {
      return render(
        problemCard(
          c,
          'Start again',
          'This sign-in link expired or came from another browser. Start again to delete your account.',
        ),
        400,
        clear,
      );
    }
    const code = c.req.query('code');
    if (error || !code) {
      return render(
        problemCard(c, 'Sign-in failed', "Google sign-in didn't finish. Please try again."),
        400,
        clear,
      );
    }
    let identity;
    try {
      identity = (await google.exchange(code, callbackUrl(c.env))).identity;
    } catch (cause) {
      if (!(cause instanceof GoogleOAuthError)) throw cause;
      console.warn('delete_google_exchange_failed', cause.code);
      return render(
        problemCard(c, 'Sign-in failed', "Google sign-in didn't finish. Please try again."),
        400,
        clear,
      );
    }
    if (!identity.emailVerified) {
      return render(
        problemCard(
          c,
          'Sign-in failed',
          'This Google account has no verified email address. Try signing in with the account you use in Scorebug.',
        ),
        400,
        clear,
      );
    }
    return finishSignIn(c, 'google', identity.sub);
  };

/** The `delete_apple` leg of /oauth/apple/callback. */
export const deleteAccountAppleCallback =
  (apple: AppleSignIn): DeleteAppleCallback =>
  async (c, state) => {
    const clear = new Headers([['Set-Cookie', clearFlowHeader()]]);
    const error = c.req.query('error');
    if (error === 'user_cancelled_authorize' || error === 'access_denied') {
      return render(signInCard(c, 'Sign-in was cancelled. No changes were made.'), 200, clear);
    }
    if (!checkFlowCookie(c, state)) {
      return render(
        problemCard(
          c,
          'Start again',
          'This sign-in link expired or came from another browser. Start again to delete your account.',
        ),
        400,
        clear,
      );
    }
    const code = c.req.query('code');
    if (error || !code) {
      return render(
        problemCard(c, 'Sign-in failed', "Sign in with Apple didn't finish. Please try again."),
        400,
        clear,
      );
    }
    let subject: string;
    try {
      subject = (await apple.exchangeWeb(code, appleCallbackUrl(c.env), c.var.directory.now()))
        .subject;
    } catch (cause) {
      if (!(cause instanceof AppleSignInError)) throw cause;
      console.warn('delete_apple_exchange_failed', cause.code);
      return render(
        problemCard(c, 'Sign-in failed', "Sign in with Apple didn't finish. Please try again."),
        400,
        clear,
      );
    }
    return finishSignIn(c, 'apple', subject);
  };

/** Mounted at `/` (handles /account/delete and /account/delete/start). */
export function accountDeleteRoutes(google: GoogleOAuth, apple: AppleSignIn) {
  const app = new Hono<AppEnv>();

  app.get(DELETE_ACCOUNT_PATH, async (c) => {
    const raw = getCookie(c, CONFIRM_COOKIE) ?? '';
    if (raw) {
      const confirmed = verifyConfirm(c.env.SERVER_SECRET, raw, c.var.directory.now());
      if (confirmed) {
        const person = await c.var.directory.person(confirmed.personId);
        if (person) return render(confirmCard(c, person, confirmed.nonce), 200);
      }
      return render(signInCard(c), 200, new Headers([['Set-Cookie', clearConfirmHeader()]]));
    }
    return render(signInCard(c), 200);
  });

  app.post(
    START_PATH,
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    async (c) => {
      const form = await c.req.parseBody();
      const provider = form.provider;
      if (provider !== 'google' && !(provider === 'apple' && appleEnabled(c.env))) {
        return render(
          problemCard(c, 'Start again', 'Pick Apple or Google to verify your account.'),
          400,
        );
      }
      const verifier = randomToken();
      const challenge = sha256Base64url(verifier);
      const exp = c.var.directory.now() + STATE_TTL_MS;
      const location =
        provider === 'google'
          ? google.authorizeUrl({
              state: signState(c.env.SERVER_SECRET, { purpose: 'delete', challenge, exp }),
              scopes: SIGN_IN_SCOPES,
              redirectUri: callbackUrl(c.env),
              prompt: 'select_account',
            })
          : apple.webAuthorizeUrl({
              state: signState(c.env.SERVER_SECRET, { purpose: 'delete_apple', challenge, exp }),
              redirectUri: appleCallbackUrl(c.env),
            });
      if (!location) throw new Error('web Sign in with Apple is not configured');
      setCookie(c, FLOW_COOKIE, verifier, {
        secure: true,
        httpOnly: true,
        sameSite: 'Lax',
        path: '/',
        maxAge: COOKIE_MAX_AGE_S,
      });
      deleteCookie(c, CONFIRM_COOKIE, { path: '/', secure: true });
      return c.redirect(location, 302);
    },
  );

  app.post(
    DELETE_ACCOUNT_PATH,
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    async (c) => {
      const form = await c.req.parseBody();
      const decision = form.decision;
      const clear = new Headers([['Set-Cookie', clearConfirmHeader()]]);
      if (decision === 'cancel') {
        clear.set('Location', DELETE_ACCOUNT_PATH);
        return new Response(null, { status: 302, headers: clear });
      }
      const raw = getCookie(c, CONFIRM_COOKIE) ?? '';
      const confirm = typeof form.confirm === 'string' ? form.confirm : '';
      const payload = verifyConfirm(c.env.SERVER_SECRET, raw, c.var.directory.now());
      if (decision !== 'delete' || !payload || !safeEqual(confirm, payload.nonce)) {
        return render(
          problemCard(
            c,
            'Start again',
            'This confirmation expired or was already used. Sign in again to delete your account.',
          ),
          400,
          clear,
        );
      }
      const person = await c.var.directory.person(payload.personId);
      if (person) await deleteAccountForPerson(c.env, c.var.directory, person, google, apple);
      return render(deletedCard(c), 200, clear);
    },
  );

  return app;
}
