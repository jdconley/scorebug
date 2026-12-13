// The agent API's web pages: the consent page an AI app sends a person to, and the pages around
// it. Everything a client supplied (its name, domain, redirect host) is interpolated through
// hono's html``, which escapes it; never pass it through raw().
import type { ConsentDescription } from '@cloudflare/workers-oauth-provider';
import type { Context } from 'hono';
import { html } from 'hono/html';
import { page, type Body } from './site.js';

// No form-action: Chrome applies it to the redirect that follows the post, which goes to Google,
// Apple or the client's own host (claude.ai, localhost).
const CSP =
  "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; font-src 'self'; " +
  "base-uri 'none'; frame-ancestors 'none'";

const PAGE_HEADERS: Record<string, string> = {
  'Content-Type': 'text/html; charset=UTF-8',
  'Content-Security-Policy': CSP,
  'X-Frame-Options': 'DENY',
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Robots-Tag': 'noindex',
  'X-Content-Type-Options': 'nosniff',
};

/** A page response; `headers` (the OAuth library's cookies) are kept, ours win on conflict. */
export async function render(body: Body, status: 200 | 400, headers?: Headers) {
  const merged = new Headers(headers);
  for (const [name, value] of Object.entries(PAGE_HEADERS)) merged.set(name, value);
  return new Response(String(await body), { status, headers: merged });
}

const SCOPE_COPY: Record<string, string> = {
  'matches:read': 'See your teams and matches',
  'matches:write': 'Add, change and remove upcoming matches',
};

const tick = html`<svg viewBox="0 0 24 24" aria-hidden="true">
  <circle cx="12" cy="12" r="12" />
  <path
    d="M7 12.4l3.3 3.3L17.2 8.8"
    fill="none"
    stroke="#fff"
    stroke-width="2.4"
    stroke-linecap="round"
    stroke-linejoin="round"
  />
</svg>`;

export const warning = html`<svg viewBox="0 0 24 24" aria-hidden="true">
  <path
    d="M12 3 2 21h20L12 3z"
    fill="none"
    stroke="currentColor"
    stroke-width="2"
    stroke-linejoin="round"
  />
  <path d="M12 10v5" stroke="currentColor" stroke-width="2" stroke-linecap="round" />
  <circle cx="12" cy="18" r="1.2" fill="currentColor" />
</svg>`;

export const appleLogo = html`<svg viewBox="0 0 24 24" aria-hidden="true">
  <path
    fill="#000"
    d="M12.152 6.896c-.948 0-2.415-1.078-3.96-1.04-2.04.027-3.91 1.183-4.961 3.014-2.117 3.675-.546 9.103 1.519 12.09 1.013 1.454 2.208 3.09 3.792 3.039 1.52-.065 2.09-.987 3.935-.987 1.831 0 2.35.987 3.96.948 1.637-.026 2.676-1.48 3.676-2.948 1.156-1.688 1.636-3.325 1.662-3.415-.039-.013-3.182-1.221-3.22-4.857-.026-3.04 2.48-4.494 2.597-4.559-1.429-2.09-3.623-2.324-4.39-2.376-2-.156-3.675 1.09-4.61 1.09zM15.53 3.83c.843-1.012 1.4-2.427 1.245-3.83-1.207.052-2.662.805-3.532 1.818-.78.896-1.454 2.338-1.273 3.714 1.338.104 2.715-.688 3.559-1.701"
  />
</svg>`;

export const googleLogo = html`<svg viewBox="0 0 48 48" aria-hidden="true">
  <path
    fill="#EA4335"
    d="M24 9.5c3.54 0 6.71 1.22 9.21 3.6l6.85-6.85C35.9 2.38 30.47 0 24 0 14.62 0 6.51 5.38 2.56 13.22l7.98 6.19C12.43 13.72 17.74 9.5 24 9.5z"
  />
  <path
    fill="#4285F4"
    d="M46.98 24.55c0-1.57-.15-3.09-.38-4.55H24v9.02h12.94c-.58 2.96-2.26 5.48-4.78 7.18l7.73 6c4.51-4.18 7.09-10.36 7.09-17.65z"
  />
  <path
    fill="#FBBC05"
    d="M10.53 28.59c-.48-1.45-.76-2.99-.76-4.59s.27-3.14.76-4.59l-7.98-6.19C.92 16.46 0 20.12 0 24c0 3.88.92 7.54 2.56 10.78l7.97-6.19z"
  />
  <path
    fill="#34A853"
    d="M24 48c6.48 0 11.93-2.13 15.89-5.81l-7.73-6c-2.15 1.45-4.92 2.3-8.16 2.3-6.26 0-11.57-4.22-13.47-9.91l-7.98 6.19C6.51 42.62 14.62 48 24 48z"
  />
</svg>`;

const PATH = '/authorize';

/** The consent page. Its approve buttons are the sign-in: Continue with Apple or Google. */
export function consentPage(
  c: Context,
  p: { details: ConsentDescription; scopes: readonly string[]; handle: string; apple: boolean },
) {
  const { details } = p;
  const name = details.clientName;
  return page(
    c,
    {
      title: `Connect ${name} · Scorebug Live`,
      description: `${name} wants to use your Scorebug account.`,
      path: PATH,
    },
    html`<section class="card">
      <h1><span class="verb">Connect</span> <span class="client">${name}</span></h1>
      <p class="lede">${name} wants to use your Scorebug account.</p>
      <ul class="scopes">
        ${p.scopes.map((scope) => html`<li>${tick}<span>${SCOPE_COPY[scope] ?? scope}</span></li>`)}
      </ul>
      <p class="footnote">Matches that have started are never changed.</p>
      <div class="origin">
        <p>
          ${
            details.clientDomain
              ? html`Published by <strong>${details.clientDomain}</strong>.`
              : html`This app registered itself, so its name isn't verified.`
          }
        </p>
        <p>Access goes to <strong>${details.redirectHost}</strong>.</p>
      </div>
      ${
        details.redirectIsLoopback
          ? html`<p class="callout" role="note">
              ${warning}<span
                >This sends access to an app on your computer. Continue only if you just started
                connecting it.</span
              >
            </p>`
          : ''
      }
      <form method="post" action="${PATH}">
        <input type="hidden" name="handle" value="${p.handle}" />
        ${
          p.apple
            ? html`<button class="button apple" type="submit" name="decision" value="apple">
                ${appleLogo}Continue with Apple
              </button>`
            : ''
        }
        <button class="button google" type="submit" name="decision" value="google">
          ${googleLogo}Continue with Google
        </button>
        <p class="hint">
          ${
            p.apple
              ? 'Sign in with the Apple or Google account you use in the Scorebug app.'
              : 'Sign in with the Google account you use in the Scorebug app. Signed in with Apple only? Add Google in the app.'
          }
        </p>
        <button class="cancel" type="submit" name="decision" value="cancel">Cancel</button>
      </form>
    </section>`,
  );
}

/** The person signed in with an Apple ID or Google account no Scorebug account uses. */
export function noAccountPage(
  c: Context,
  p: { provider: 'apple' | 'google'; clientName: string; back: string },
) {
  const account = p.provider === 'apple' ? 'Apple ID' : 'Google account';
  return page(
    c,
    {
      title: 'No Scorebug account · Scorebug Live',
      description: 'Sign in with this account in the Scorebug app first.',
      path: PATH,
    },
    html`<section class="card">
      <h1>No Scorebug account</h1>
      <p class="lede">
        No Scorebug account uses this ${account}. In the Scorebug app, open Settings and sign in
        with it first, then connect again.
      </p>
      <div class="actions">
        <a class="button secondary" href="${p.back}">Back to ${p.clientName}</a>
      </div>
    </section>`,
  );
}

export type ErrorKind = 'expired' | 'invalid' | 'unregistered' | 'unverifiable';

const ERROR_COPY: Record<ErrorKind, { heading: string; message: string }> = {
  expired: {
    heading: 'Start again',
    message: 'This link has expired or was already used. Start again from your AI app.',
  },
  invalid: {
    heading: 'Start again',
    message: "This link isn't complete. Start again from your AI app.",
  },
  unregistered: {
    heading: 'Unknown app',
    message: "This app isn't registered with Scorebug. Start again from your AI app.",
  },
  unverifiable: {
    heading: "Can't check this app",
    message: "Scorebug couldn't read this app's details. Start again from your AI app.",
  },
};

export function errorPage(c: Context, kind: ErrorKind) {
  const copy = ERROR_COPY[kind];
  return page(
    c,
    { title: `${copy.heading} · Scorebug Live`, description: copy.message, path: PATH },
    html`<section class="card">
      <h1>${copy.heading}</h1>
      <p class="lede">${copy.message}</p>
    </section>`,
  );
}
