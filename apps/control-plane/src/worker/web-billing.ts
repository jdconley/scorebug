// Public pricing page (/pricing), web billing dashboard (/billing), and Stripe webhook (/v1/stripe/webhook).
// Server-rendered, zero client JS required (uses a pure CSS Yearly/Monthly toggle on /pricing).
import { createHmac, timingSafeEqual } from 'node:crypto';
import { Hono, type Context } from 'hono';
import { deleteCookie, getCookie, setCookie } from 'hono/cookie';
import { html, raw } from 'hono/html';
import type { EntitlementView, TeamPlanView } from '@scorebug/protocol';
import { canonical } from '../canonical-json.js';
import { appleCallbackUrl } from './agent-authorize.js';
import { appleLogo, googleLogo, warning } from './agent-pages.js';
import { AppleSignInError, type AppleSignIn } from './apple.js';
import { callbackUrl, SIGN_IN_SCOPES } from './auth-routes.js';
import {
  isBillingEnforced,
  personEntitlement,
  planByKey,
  resolveTeamPlan,
  type PlanKey,
} from './billing.js';
import type { Person, Provider } from './directory.js';
import type { AppEnv, Env } from './env.js';
import { GoogleOAuthError, type GoogleOAuth } from './google.js';
import { limited } from './http.js';
import { CONTACT_EMAIL, GITHUB_URL, HEAD, TOKENS, type Body } from './site.js';
import { randomToken, sha256Base64url, signState, STATE_TTL_MS, type OAuthState } from './state.js';
import {
  applyStripeWebhookEvent,
  isStripeCheckoutConfigured,
  isStripeSecretConfigured,
  priceIdForPlan,
  StripeError,
  type StripeClient,
} from './stripe.js';

export const PRICING_PATH = '/pricing';
export const BILLING_PATH = '/billing';
const START_PATH = '/billing/start';
const CHECKOUT_PATH = '/billing/checkout';
const PORTAL_PATH = '/billing/portal';
const SIGN_OUT_PATH = '/billing/sign-out';

export const BILLING_COOKIE = 'sb_billing';
const FLOW_COOKIE = 'sb_billing_flow';
const FLOW_MAX_AGE_S = Math.floor(STATE_TTL_MS / 1000);
const SESSION_MAX_AGE_S = 12 * 60 * 60;

const appleEnabled = (env: Env) => (env.APPLE_WEB_SERVICES_ID ?? '').trim() !== '';

export type BillingGoogleState = Extract<OAuthState, { purpose: 'billing' }>;
export type BillingAppleState = Extract<OAuthState, { purpose: 'billing_apple' }>;
export type BillingGoogleCallback = (
  c: Context<AppEnv>,
  state: BillingGoogleState | null,
) => Promise<Response>;
export type BillingAppleCallback = (
  c: Context<AppEnv>,
  state: BillingAppleState | null,
) => Promise<Response>;

type BillingSessionPayload = { personId: string; nonce: string; exp: number };

const sessionMac = (secret: string, payload: string) =>
  createHmac('sha256', secret)
    .update(canonical(['billing-session', payload]))
    .digest('base64url');

export function signBillingSession(secret: string, data: BillingSessionPayload): string {
  const payload = Buffer.from(JSON.stringify(data)).toString('base64url');
  return `${payload}.${sessionMac(secret, payload)}`;
}

export function verifyBillingSession(
  secret: string,
  rawCookie: string,
  now: number,
): BillingSessionPayload | null {
  if (!secret || secret.length < 32) return null;
  const [payload, signature, extra] = rawCookie.split('.');
  if (!payload || !signature || extra !== undefined) return null;
  const expected = Buffer.from(sessionMac(secret, payload));
  const given = Buffer.from(signature);
  if (expected.length !== given.length || !timingSafeEqual(expected, given)) return null;
  try {
    const parsed = JSON.parse(
      Buffer.from(payload, 'base64url').toString('utf8'),
    ) as Partial<BillingSessionPayload>;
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

function cookieHeader(
  name: string,
  value: string,
  opts: { maxAge: number; sameSite?: 'Lax' | 'Strict' },
): string {
  return `${name}=${value}; Path=/; Max-Age=${opts.maxAge}; HttpOnly; Secure; SameSite=${opts.sameSite ?? 'Lax'}`;
}

const clearFlowHeader = () => cookieHeader(FLOW_COOKIE, '', { maxAge: 0, sameSite: 'Lax' });
const clearSessionHeader = () => cookieHeader(BILLING_COOKIE, '', { maxAge: 0, sameSite: 'Lax' });

// No form-action restriction: Chrome applies form-action to 303 redirect destinations
// (checkout.stripe.com, billing.stripe.com, accounts.google.com, appleid.apple.com).
const BILLING_CSP =
  "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; font-src 'self'; " +
  "base-uri 'none'; frame-ancestors 'none'";

const PRIVATE_HEADERS: Record<string, string> = {
  'Content-Type': 'text/html; charset=UTF-8',
  'Content-Security-Policy': BILLING_CSP,
  'X-Frame-Options': 'DENY',
  'Cache-Control': 'no-store',
  // Not no-referrer: browsers then post this page's forms with `Origin: null`, which we refuse.
  'Referrer-Policy': 'same-origin',
  'X-Robots-Tag': 'noindex',
  'X-Content-Type-Options': 'nosniff',
};

const PRICING_HEADERS: Record<string, string> = {
  'Content-Type': 'text/html; charset=UTF-8',
  'Content-Security-Policy': BILLING_CSP,
  'X-Frame-Options': 'DENY',
  'Cache-Control': 'public, max-age=300',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'X-Content-Type-Options': 'nosniff',
};

async function renderHtml(
  body: Body,
  status: 200 | 400 | 403 | 503,
  baseHeaders: Record<string, string>,
  extraHeaders?: Headers,
) {
  const merged = new Headers(extraHeaders);
  for (const [k, v] of Object.entries(baseHeaders)) merged.set(k, v);
  return new Response(String(await body), { status, headers: merged });
}

const BILLING_STYLE = raw(`${TOKENS}
  :root { --green: #22c55e; --green-soft: rgba(34, 197, 94, 0.14); --green-line: rgba(34, 197, 94, 0.4); }
  a { color: var(--link); text-underline-offset: 2px; }
  .wrap { max-width: 1040px; margin: 0 auto; padding: 0 20px; }
  header.site { border-bottom: 1px solid var(--line); }
  header.site .wrap { display: flex; align-items: center; justify-content: space-between; gap: 16px; height: 64px; }
  .brand { display: flex; align-items: center; gap: 10px; color: var(--text); text-decoration: none;
    font: 700 26px/1 var(--display); letter-spacing: 0.04em; text-transform: uppercase; }
  .brand b { color: var(--live); }
  .brand img { width: 34px; height: 34px; border-radius: 8px; }
  header.site nav { display: flex; align-items: center; gap: 18px; }
  header.site nav a { color: var(--muted); text-decoration: none; font: 600 15px/1 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
  header.site nav a:hover, header.site nav a[aria-current="page"] { color: var(--text); }
  main { padding: 36px 0 64px; }
  h1, h2, h3 { font-family: var(--display); font-weight: 700; line-height: 1.05; letter-spacing: 0.02em; margin: 0; }
  h1 { font-size: clamp(38px, 8vw, 60px); text-transform: uppercase; margin-bottom: 12px; }
  h2 { font-size: 32px; text-transform: uppercase; margin: 44px 0 14px; }
  h3 { font-size: 24px; text-transform: uppercase; margin: 0 0 8px; }
  p { margin: 0 0 14px; }
  .lede { font-size: 19px; color: var(--muted); max-width: 680px; margin-bottom: 24px; }
  .muted { color: var(--secondary); }
  .hero { margin-bottom: 28px; }

  /* Pure CSS Yearly/Monthly billing cycle toggle */
  .cycle-input { position: absolute; opacity: 0; pointer-events: none; }
  .cycle-toggle { display: inline-flex; gap: 4px; padding: 4px; border-radius: 14px;
    background: var(--surface); border: 1px solid var(--line); margin-bottom: 24px; }
  .cycle-toggle label { cursor: pointer; padding: 9px 18px; border-radius: 10px; font-weight: 600;
    font-size: 15px; color: var(--secondary); user-select: none; }
  .cycle-badge { display: inline-block; margin-left: 6px; padding: 2px 7px; border-radius: 999px;
    background: var(--green-soft); color: var(--green); font-size: 12px; font-weight: 700; }
  #cycle-yearly:checked ~ .cycle-toggle label[for="cycle-yearly"],
  #cycle-monthly:checked ~ .cycle-toggle label[for="cycle-monthly"] {
    background: var(--raised); color: var(--text); box-shadow: inset 0 0 0 1px var(--line);
  }
  #cycle-yearly:checked ~ .pricing-grid .monthly-opt { display: none; }
  #cycle-monthly:checked ~ .pricing-grid .yearly-opt { display: none; }

  .pricing-grid { display: grid; gap: 18px; grid-template-columns: 1fr; align-items: stretch; }
  @media (min-width: 780px) { .pricing-grid { grid-template-columns: repeat(3, 1fr); } }
  .tier-card { display: flex; flex-direction: column; padding: 26px 24px; background: var(--surface);
    border: 1px solid var(--line); border-radius: 20px; position: relative; }
  .tier-card.featured { border-color: var(--green-line); box-shadow: 0 0 0 1px var(--green-line); }
  .pill { display: inline-flex; align-self: flex-start; padding: 4px 10px; border-radius: 999px;
    font-size: 12px; font-weight: 700; letter-spacing: 0.06em; text-transform: uppercase;
    margin-bottom: 12px; background: var(--raised); color: var(--muted); border: 1px solid var(--line); }
  .pill.green { background: var(--green-soft); color: var(--green); border-color: var(--green-line); }
  .price-line { display: flex; align-items: baseline; gap: 6px; margin: 10px 0 4px; }
  .price-amount { font: 700 44px/1 var(--display); letter-spacing: 0.01em; color: var(--text); }
  .price-period { font-size: 15px; color: var(--secondary); }
  .price-alt { font-size: 14px; color: var(--secondary); margin: 0 0 16px; min-height: 20px; }
  .features { list-style: none; padding: 0; margin: 0 0 22px; display: grid; gap: 9px; flex: 1; }
  .features li { display: flex; gap: 10px; align-items: flex-start; font-size: 15px; color: var(--muted); line-height: 1.4; }
  .features li::before { content: "✓"; color: var(--green); font-weight: 800; flex: none; }

  .button { display: inline-flex; align-items: center; justify-content: center; gap: 10px;
    width: 100%; min-height: 50px; padding: 0 18px; border-radius: 14px; border: 0; cursor: pointer;
    background: var(--green); color: #05130a; text-decoration: none;
    font: 700 20px/1 var(--display); letter-spacing: 0.06em; text-transform: uppercase; }
  .button:hover { filter: brightness(1.06); }
  .button.secondary { background: var(--raised); color: var(--text); border: 1px solid var(--line); }
  .button.apple { background: #fff; color: #000; }
  .button.google { background: var(--raised); color: var(--text); border: 1px solid var(--line); }
  .button svg { width: 20px; height: 20px; flex: none; }
  .tier-card form { margin: 0; }
  .btn-stack { display: grid; gap: 8px; }

  .banner { display: flex; gap: 12px; align-items: flex-start; padding: 14px 16px; border-radius: 14px;
    margin: 0 0 22px; font-size: 15px; line-height: 1.45; }
  .banner.success { background: var(--green-soft); border: 1px solid var(--green-line); color: #bbf7d0; }
  .banner.warn { background: rgba(249, 115, 22, 0.1); border: 1px solid rgba(249, 115, 22, 0.35); color: #fdba74; }
  .banner svg { width: 20px; height: 20px; flex: none; margin-top: 2px; }

  .auth-card { max-width: 480px; margin: 12px auto 0; padding: 30px 26px; background: var(--surface);
    border: 1px solid var(--line); border-radius: 22px; }
  .auth-card h1 { font-size: clamp(34px, 8vw, 44px); margin-bottom: 10px; }
  .auth-card form { display: grid; gap: 10px; }
  .hint { margin: 8px 0 0; font-size: 14px; color: var(--secondary); text-align: center; }

  .dash-header { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: flex-start;
    gap: 14px; margin-bottom: 24px; }
  .dash-header form { margin: 0; }
  .dash-header .button { width: auto; min-height: 42px; font-size: 16px; padding: 0 16px; }
  .panel { background: var(--surface); border: 1px solid var(--line); border-radius: 18px;
    padding: 22px 24px; margin-bottom: 20px; }
  .panel h2 { margin: 0 0 12px; font-size: 26px; }
  .stat-row { display: grid; gap: 14px; grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
    margin: 14px 0 18px; }
  .stat { background: var(--raised); border: 1px solid var(--line); border-radius: 14px; padding: 14px 16px; }
  .stat-label { font-size: 12px; text-transform: uppercase; letter-spacing: 0.08em; color: var(--secondary); margin-bottom: 4px; }
  .stat-val { font: 700 26px/1.1 var(--display); color: var(--text); }
  .portal-row { display: flex; flex-wrap: wrap; gap: 12px; align-items: center; }
  .portal-row form { margin: 0; }
  .portal-row .button { width: auto; min-height: 44px; font-size: 17px; padding: 0 20px; }

  .team-list { list-style: none; padding: 0; margin: 0; display: grid; gap: 10px; }
  .team-list li { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 10px;
    padding: 12px 14px; background: var(--raised); border: 1px solid var(--line); border-radius: 12px; }
  .team-name { font-weight: 600; color: var(--text); }
  .team-slug { font-size: 14px; color: var(--secondary); margin-left: 8px; }
  .note-box { padding: 14px 16px; border-radius: 14px; background: var(--raised);
    border: 1px solid var(--line); color: var(--muted); font-size: 15px; }

  footer.site { border-top: 1px solid var(--line); padding: 24px 0 40px; color: var(--secondary); font-size: 15px; }
  footer.site nav { display: flex; flex-wrap: wrap; gap: 6px 20px; margin-bottom: 10px; }
  footer.site nav a { color: var(--muted); }
  :focus-visible { outline: 3px solid var(--link); outline-offset: 3px; }
`);

function billingPage(
  c: Context,
  opts: { title: string; description: string; path: string; noindex?: boolean },
  body: Body,
) {
  const canonicalUrl = `${c.env.PUBLIC_URL}${opts.path}`;
  return html`<!doctype html>
    <html lang="en">
      <head>
        ${HEAD}
        <title>${opts.title}</title>
        <meta name="description" content="${opts.description}" />
        ${
          opts.noindex
            ? html`<meta name="robots" content="noindex, nofollow" />`
            : html`<link rel="canonical" href="${canonicalUrl}" />`
        }
        <meta property="og:site_name" content="Scorebug Live" />
        <meta property="og:title" content="${opts.title}" />
        <meta property="og:description" content="${opts.description}" />
        <style>
          ${BILLING_STYLE}
        </style>
      </head>
      <body>
        <header class="site">
          <div class="wrap">
            <a class="brand" href="/"
              ><img src="/icon-192.png" alt="" width="34" height="34" /><span
                >Scorebug <b>Live</b></span
              ></a
            >
            <nav aria-label="Primary">
              <a href="/pricing" aria-current="${opts.path === PRICING_PATH ? 'page' : 'false'}"
                >Pricing</a
              >
              <a href="/billing" aria-current="${opts.path === BILLING_PATH ? 'page' : 'false'}"
                >Billing</a
              >
              <a href="${GITHUB_URL}">GitHub</a>
            </nav>
          </div>
        </header>
        <main><div class="wrap">${body}</div></main>
        <footer class="site">
          <div class="wrap">
            <nav>
              <a href="/">Home</a><a href="/pricing">Pricing</a><a href="/billing">Billing</a
              ><a href="/support">Support</a><a href="/privacy">Privacy policy</a
              ><a href="/terms">Terms</a><a href="${GITHUB_URL}">GitHub</a
              ><a href="mailto:${CONTACT_EMAIL}">Contact</a>
            </nav>
            <div>© 2026 Conley Chaos LLC</div>
          </div>
        </footer>
      </body>
    </html>`;
}

function checkoutButton(planKey: PlanKey, label: string, configured: boolean, primary = false) {
  return html`<form method="post" action="${CHECKOUT_PATH}">
    <input type="hidden" name="plan" value="${planKey}" />
    <button class="button ${primary ? '' : 'secondary'}" type="submit">
      ${configured ? label : `${label} (Setup pending)`}
    </button>
  </form>`;
}

function pricingContent(c: Context<AppEnv>, configured: boolean) {
  const appStoreUrl = c.env.APP_STORE_URL?.trim();
  return html`<div class="hero">
      <h1>Simple team &amp; club pricing</h1>
      <p class="lede">
        Stream every match of a tournament day on one pass, and every family watches free. Scoring,
        schedules, Apple Watch and saving matches to Photos cost nothing. Available in the United
        States (USD).
      </p>
      ${
        !configured
          ? html`<div class="banner warn" role="note">
              ${warning}<span
                >Online checkout is being configured. You can also subscribe directly in the
                Scorebug Live iOS app.</span
              >
            </div>`
          : ''
      }
    </div>

    <input class="cycle-input" type="radio" name="billing_cycle" id="cycle-yearly" checked />
    <input class="cycle-input" type="radio" name="billing_cycle" id="cycle-monthly" />
    <div class="cycle-toggle" role="group" aria-label="Billing interval">
      <label for="cycle-yearly">Yearly <span class="cycle-badge">Save ~40%</span></label>
      <label for="cycle-monthly">Monthly</label>
    </div>

    <div class="pricing-grid">
      <article class="tier-card">
        <span class="pill">Free forever</span>
        <h3>Free</h3>
        <div class="price-line">
          <span class="price-amount">$0</span>
          <span class="price-period">/ forever</span>
        </div>
        <p class="price-alt">Includes 1 free 720p trial stream per team</p>
        <ul class="features">
          <li>Live scorebug scoring &amp; match schedules</li>
          <li>Apple Watch remote scoring</li>
          <li>Every match saved to Photos</li>
          <li>One watch link, all season</li>
          <li>1 free 720p trial stream (up to 6 hours)</li>
        </ul>
        ${
          appStoreUrl
            ? html`<a class="button secondary" href="${appStoreUrl}">Download the app</a>`
            : html`<a class="button secondary" href="/">Get Scorebug Live</a>`
        }
      </article>

      <article class="tier-card">
        <span class="pill">720p HD</span>
        <h3>Team HD</h3>
        <div class="yearly-opt">
          <div class="price-line">
            <span class="price-amount">$69.99</span>
            <span class="price-period">/ year</span>
          </div>
          <p class="price-alt">Or $9.99/mo billed monthly</p>
        </div>
        <div class="monthly-opt">
          <div class="price-line">
            <span class="price-amount">$9.99</span>
            <span class="price-period">/ month</span>
          </div>
          <p class="price-alt">Or $69.99/yr billed yearly</p>
        </div>
        <ul class="features">
          <li>All-day 720p30 streams, up to 14 hours</li>
          <li>Covers up to 3 teams (rolling 90 days)</li>
          <li>1 live stream at a time</li>
          <li>Optional YouTube Live simulcast</li>
          <li>Families &amp; fans watch free</li>
        </ul>
        <div class="yearly-opt">
          ${checkoutButton('hd_yearly', 'Choose Team HD Yearly', configured)}
        </div>
        <div class="monthly-opt">
          ${checkoutButton('hd_monthly', 'Choose Team HD Monthly', configured)}
        </div>
      </article>

      <article class="tier-card featured">
        <span class="pill green">1080p Full HD · Most Popular</span>
        <h3>Team Pro</h3>
        <div class="yearly-opt">
          <div class="price-line">
            <span class="price-amount">$129.99</span>
            <span class="price-period">/ year</span>
          </div>
          <p class="price-alt">Or $19.99/mo billed monthly</p>
        </div>
        <div class="monthly-opt">
          <div class="price-line">
            <span class="price-amount">$19.99</span>
            <span class="price-period">/ month</span>
          </div>
          <p class="price-alt">Or $129.99/yr billed yearly</p>
        </div>
        <ul class="features">
          <li>All-day 1080p30 streams, up to 14 hours</li>
          <li>Covers up to 3 teams (rolling 90 days)</li>
          <li>1 live stream at a time</li>
          <li>Optional YouTube Live simulcast</li>
          <li>Families &amp; fans watch free</li>
        </ul>
        <div class="yearly-opt">
          ${checkoutButton('pro_yearly', 'Choose Team Pro Yearly', configured, true)}
        </div>
        <div class="monthly-opt">
          ${checkoutButton('pro_monthly', 'Choose Team Pro Monthly', configured, true)}
        </div>
      </article>
    </div>

    <h2>Club Packs (Multi-Court)</h2>
    <p class="lede">
      Stream multiple courts simultaneously across your club under one annual subscription.
    </p>
    <div class="pricing-grid">
      <article class="tier-card">
        <span class="pill">720p · 5 Courts</span>
        <h3>Club 5 HD</h3>
        <div class="price-line">
          <span class="price-amount">$299</span>
          <span class="price-period">/ year</span>
        </div>
        <p class="price-alt">Built for small clubs &amp; multi-team programs</p>
        <ul class="features">
          <li>All-day 720p30 streams, up to 14 hours</li>
          <li>Up to 5 concurrent live streams</li>
          <li>Up to 10 active teams</li>
          <li>Families &amp; fans watch free</li>
        </ul>
        ${checkoutButton('club_hd_5', 'Choose Club 5 HD', configured)}
      </article>

      <article class="tier-card featured">
        <span class="pill green">1080p · 5 Courts</span>
        <h3>Club 5 Pro</h3>
        <div class="price-line">
          <span class="price-amount">$499</span>
          <span class="price-period">/ year</span>
        </div>
        <p class="price-alt">Full 1080p across 5 simultaneous courts</p>
        <ul class="features">
          <li>All-day 1080p30 streams, up to 14 hours</li>
          <li>Up to 5 concurrent live streams</li>
          <li>Up to 10 active teams</li>
          <li>Families &amp; fans watch free</li>
        </ul>
        ${checkoutButton('club_pro_5', 'Choose Club 5 Pro', configured, true)}
      </article>

      <article class="tier-card">
        <span class="pill">1080p · 10 Courts</span>
        <h3>Club 10 Pro</h3>
        <div class="price-line">
          <span class="price-amount">$899</span>
          <span class="price-period">/ year</span>
        </div>
        <p class="price-alt">Full tournament &amp; club-wide coverage</p>
        <ul class="features">
          <li>All-day 1080p30 streams, up to 14 hours</li>
          <li>Up to 10 concurrent live streams</li>
          <li>Unlimited teams (up to 100 active)</li>
          <li>Families &amp; fans watch free</li>
        </ul>
        ${checkoutButton('club_pro_10', 'Choose Club 10 Pro', configured)}
      </article>
    </div>`;
}

function signInCard(c: Context<AppEnv>, notice?: string, selectedPlan?: string) {
  const apple = appleEnabled(c.env);
  return billingPage(
    c,
    {
      title: 'Billing sign-in · Scorebug Live',
      description: 'Sign in to manage your Scorebug Live streaming plan and invoices.',
      path: BILLING_PATH,
      noindex: true,
    },
    html`<section class="auth-card">
      <h1>Manage billing</h1>
      <p class="lede">
        Sign in with the adult Scorebug account you use in the app to subscribe or manage your plan.
      </p>
      ${notice ? html`<div class="banner warn" role="note">${warning}<span>${notice}</span></div>` : ''}
      <form method="post" action="${START_PATH}">
        ${selectedPlan ? html`<input type="hidden" name="plan" value="${selectedPlan}" />` : ''}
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
          Don't have an account yet? Sign in inside the Scorebug Live iOS app first.
        </p>
      </form>
    </section>`,
  );
}

function noAccountCard(c: Context<AppEnv>, provider: Provider) {
  const account = provider === 'apple' ? 'Apple ID' : 'Google account';
  return billingPage(
    c,
    {
      title: 'No Scorebug account · Scorebug Live',
      description: 'No Scorebug account uses this sign-in.',
      path: BILLING_PATH,
      noindex: true,
    },
    html`<section class="auth-card">
      <h1>No Scorebug account</h1>
      <p class="lede">
        No Scorebug account uses this ${account}. Sign in inside the Scorebug Live app first, then
        return here to manage billing.
      </p>
      <a class="button secondary" href="${BILLING_PATH}">Try another account</a>
    </section>`,
  );
}

function adultRequiredCard(c: Context<AppEnv>) {
  return billingPage(
    c,
    {
      title: 'Adult account required · Scorebug Live',
      description: 'Billing is available to adult Scorebug accounts only.',
      path: BILLING_PATH,
      noindex: true,
    },
    html`<section class="auth-card">
      <h1>Adult account required</h1>
      <p class="lede">
        Subscriptions and billing can only be managed by an adult account (18+). Ask a parent or
        team owner to manage streaming plans for your team.
      </p>
      <form method="post" action="${SIGN_OUT_PATH}">
        <button class="button secondary" type="submit">Sign out</button>
      </form>
    </section>`,
  );
}

function problemCard(c: Context<AppEnv>, heading: string, message: string) {
  return billingPage(
    c,
    {
      title: `${heading} · Scorebug Live`,
      description: message,
      path: BILLING_PATH,
      noindex: true,
    },
    html`<section class="auth-card">
      <h1>${heading}</h1>
      <p class="lede">${message}</p>
      <a class="button secondary" href="${BILLING_PATH}">Back to billing</a>
    </section>`,
  );
}

function formatPlanName(entitlement: EntitlementView): string {
  if (!entitlement.active) return 'Free';
  if (entitlement.source === 'comp') return 'Pro (Admin Comp)';
  const spec = planByKey(entitlement.planKey);
  if (spec) return spec.label;
  return entitlement.tier === 'pro' ? 'Team Pro' : 'Team HD';
}

function formatSourceName(entitlement: EntitlementView): string {
  if (!entitlement.active) return 'None';
  if (entitlement.source === 'stripe') return 'Stripe (Web)';
  if (entitlement.source === 'apple') return 'Apple App Store';
  if (entitlement.source === 'comp') return 'Admin Comp';
  return 'Free';
}

function formatTeamStatus(plan: TeamPlanView): string {
  if (plan.source === 'comp')
    return `Pro · Comp${plan.compUntil ? ` until ${plan.compUntil.slice(0, 10)}` : ''}`;
  if (plan.source === 'subscription')
    return `${plan.tier === 'pro' ? 'Pro (1080p)' : 'HD (720p)'} · Active`;
  if (plan.source === 'trial') return 'Free · 1 trial stream available';
  return 'Free · Subscription required';
}

function dashboardPage(
  c: Context<AppEnv>,
  opts: {
    person: Person;
    entitlement: EntitlementView;
    stripeCustomerId: string | null;
    teams: { id: string; name: string; slug: string; plan: TeamPlanView }[];
    checkoutStatus?: 'success' | 'cancel' | undefined;
    configured: boolean;
  },
) {
  const { person, entitlement, stripeCustomerId, teams, checkoutStatus, configured } = opts;
  const accountLabel = person.email ?? person.name ?? 'Scorebug account';
  const streamsText = entitlement.active
    ? `${entitlement.maxConcurrentStreams ?? 1} concurrent`
    : '1 trial stream / team';
  const teamsText = entitlement.active
    ? (entitlement.maxTeams ?? 3) >= 100
      ? 'Unlimited (100+)'
      : `Up to ${entitlement.maxTeams ?? 3} teams`
    : '—';

  return billingPage(
    c,
    {
      title: 'Billing · Scorebug Live',
      description: 'Manage your Scorebug Live streaming subscription and teams.',
      path: BILLING_PATH,
      noindex: true,
    },
    html`<div class="dash-header">
        <div>
          <h1>Billing &amp; plans</h1>
          <p class="muted">Signed in as <strong>${accountLabel}</strong></p>
        </div>
        <form method="post" action="${SIGN_OUT_PATH}">
          <button class="button secondary" type="submit">Sign out</button>
        </form>
      </div>

      ${
        checkoutStatus === 'success'
          ? html`<div class="banner success" role="status">
              <span
                ><strong>Subscription confirmed!</strong> Your plan is updating now. If it takes a
                few seconds to appear below, refresh this page.</span
              >
            </div>`
          : checkoutStatus === 'cancel'
            ? html`<div class="banner warn" role="note">
                ${warning}<span>Checkout was cancelled. No charges were made.</span>
              </div>`
            : ''
      }

      <section class="panel">
        <h2>Current plan</h2>
        <div class="stat-row">
          <div class="stat">
            <div class="stat-label">Plan</div>
            <div class="stat-val">${formatPlanName(entitlement)}</div>
          </div>
          <div class="stat">
            <div class="stat-label">Billing source</div>
            <div class="stat-val">${formatSourceName(entitlement)}</div>
          </div>
          <div class="stat">
            <div class="stat-label">Live stream cap</div>
            <div class="stat-val">${streamsText}</div>
          </div>
          <div class="stat">
            <div class="stat-label">90-day team cap</div>
            <div class="stat-val">${teamsText}</div>
          </div>
        </div>
        ${
          entitlement.expiresAt
            ? html`<p class="muted">
                ${entitlement.willRenew ? 'Renews' : 'Active until'}
                ${entitlement.expiresAt.slice(0, 10)}.
              </p>`
            : ''
        }
        <div class="portal-row">
          ${
            stripeCustomerId
              ? html`<form method="post" action="${PORTAL_PATH}">
                  <button class="button" type="submit">Manage billing &amp; invoices</button>
                </form>`
              : ''
          }
          ${
            entitlement.source === 'apple'
              ? html`<p class="muted">
                  Your Apple subscription is managed in iPhone Settings → Apple Account →
                  Subscriptions.
                </p>`
              : ''
          }
        </div>
      </section>

      <section class="panel">
        <h2>Your owned teams (${teams.length})</h2>
        ${
          teams.length === 0
            ? html`<p class="muted">
                You don't own any teams yet. Create one in the Scorebug Live app.
              </p>`
            : html`<ul class="team-list">
                ${teams.map(
                  (team) =>
                    html`<li>
                      <div>
                        <span class="team-name">${team.name}</span>
                        <a class="team-slug" href="/${team.slug}">scorebug.live/${team.slug}</a>
                      </div>
                      <span class="pill ${team.plan.tier === 'pro' ? 'green' : ''}">
                        ${formatTeamStatus(team.plan)}
                      </span>
                    </li>`,
                )}
              </ul>`
        }
      </section>

      <section class="panel">
        <h2>Available plans</h2>
        ${
          !configured
            ? html`<p class="note-box">
                Online checkout is being configured. Check back soon, or subscribe inside the
                Scorebug Live iOS app.
              </p>`
            : html`<div class="pricing-grid">
                <article class="tier-card">
                  <span class="pill">720p HD</span>
                  <h3>Team HD</h3>
                  <p class="price-alt">$9.99/mo or $69.99/yr · 1 stream · up to 3 teams</p>
                  <div class="btn-stack">
                    ${checkoutButton('hd_yearly', 'Team HD Yearly ($69.99/yr)', true)}
                    ${checkoutButton('hd_monthly', 'Team HD Monthly ($9.99/mo)', true)}
                  </div>
                </article>
                <article class="tier-card featured">
                  <span class="pill green">1080p Full HD</span>
                  <h3>Team Pro</h3>
                  <p class="price-alt">$19.99/mo or $129.99/yr · 1 stream · up to 3 teams</p>
                  <div class="btn-stack">
                    ${checkoutButton('pro_yearly', 'Team Pro Yearly ($129.99/yr)', true, true)}
                    ${checkoutButton('pro_monthly', 'Team Pro Monthly ($19.99/mo)', true)}
                  </div>
                </article>
                <article class="tier-card">
                  <span class="pill">Multi-Court</span>
                  <h3>Club Packs</h3>
                  <p class="price-alt">5–10 concurrent streams · 10 to unlimited teams</p>
                  <div class="btn-stack">
                    ${checkoutButton('club_hd_5', 'Club 5 HD ($299/yr)', true)}
                    ${checkoutButton('club_pro_5', 'Club 5 Pro ($499/yr)', true)}
                    ${checkoutButton('club_pro_10', 'Club 10 Pro ($899/yr)', true)}
                  </div>
                </article>
              </div>`
        }
      </section>`,
  );
}

function checkOrigin(c: Context<AppEnv>): boolean {
  const origin = c.req.header('origin');
  if (!origin) return true;
  return origin === new URL(c.env.PUBLIC_URL).origin;
}

function checkFlowCookie(
  c: Context<AppEnv>,
  state: BillingGoogleState | BillingAppleState | null,
): boolean {
  const verifier = getCookie(c, FLOW_COOKIE) ?? '';
  return Boolean(state && verifier && sha256Base64url(verifier) === state.challenge);
}

async function finishBillingSignIn(c: Context<AppEnv>, provider: Provider, subject: string) {
  const headers = new Headers();
  headers.append('Set-Cookie', clearFlowHeader());
  const personId = await c.var.directory.identityOwner(provider, subject);
  if (!personId) return renderHtml(noAccountCard(c, provider), 200, PRIVATE_HEADERS, headers);
  const token = signBillingSession(c.env.SERVER_SECRET, {
    personId,
    nonce: randomToken(),
    exp: c.var.directory.now() + SESSION_MAX_AGE_S * 1000,
  });
  headers.append(
    'Set-Cookie',
    cookieHeader(BILLING_COOKIE, token, { maxAge: SESSION_MAX_AGE_S, sameSite: 'Lax' }),
  );
  const body = billingPage(
    c,
    {
      title: 'Signed in · Scorebug Live',
      description: 'Continue to billing.',
      path: BILLING_PATH,
      noindex: true,
    },
    html`<meta http-equiv="refresh" content="0;url=${BILLING_PATH}" />
      <section class="auth-card">
        <h1>Signed in</h1>
        <p class="lede">Taking you to your Scorebug billing dashboard.</p>
        <a class="button" href="${BILLING_PATH}">Continue to billing</a>
      </section>`,
  );
  return renderHtml(body, 200, PRIVATE_HEADERS, headers);
}

/** The `billing` leg of /v1/auth/google/callback. */
export const billingGoogleCallback =
  (google: GoogleOAuth): BillingGoogleCallback =>
  async (c, state) => {
    const clear = new Headers([['Set-Cookie', clearFlowHeader()]]);
    const error = c.req.query('error');
    if (error === 'access_denied') {
      return renderHtml(
        signInCard(c, 'Sign-in was cancelled. No changes were made.'),
        200,
        PRIVATE_HEADERS,
        clear,
      );
    }
    if (!checkFlowCookie(c, state)) {
      return renderHtml(
        problemCard(
          c,
          'Start again',
          'This sign-in link expired or came from another browser. Start again to open billing.',
        ),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    const code = c.req.query('code');
    if (error || !code) {
      return renderHtml(
        problemCard(c, 'Sign-in failed', "Google sign-in didn't finish. Please try again."),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    let identity;
    try {
      identity = (await google.exchange(code, callbackUrl(c.env))).identity;
    } catch (cause) {
      if (!(cause instanceof GoogleOAuthError)) throw cause;
      console.warn('billing_google_exchange_failed', cause.code);
      return renderHtml(
        problemCard(c, 'Sign-in failed', "Google sign-in didn't finish. Please try again."),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    if (!identity.emailVerified) {
      return renderHtml(
        problemCard(
          c,
          'Sign-in failed',
          'This Google account has no verified email address. Try the account you use in Scorebug.',
        ),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    return finishBillingSignIn(c, 'google', identity.sub);
  };

/** The `billing_apple` leg of /oauth/apple/callback. */
export const billingAppleCallback =
  (apple: AppleSignIn): BillingAppleCallback =>
  async (c, state) => {
    const clear = new Headers([['Set-Cookie', clearFlowHeader()]]);
    const error = c.req.query('error');
    if (error === 'user_cancelled_authorize' || error === 'access_denied') {
      return renderHtml(
        signInCard(c, 'Sign-in was cancelled. No changes were made.'),
        200,
        PRIVATE_HEADERS,
        clear,
      );
    }
    if (!checkFlowCookie(c, state)) {
      return renderHtml(
        problemCard(
          c,
          'Start again',
          'This sign-in link expired or came from another browser. Start again to open billing.',
        ),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    const code = c.req.query('code');
    if (error || !code) {
      return renderHtml(
        problemCard(c, 'Sign-in failed', "Sign in with Apple didn't finish. Please try again."),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    let subject: string;
    try {
      subject = (await apple.exchangeWeb(code, appleCallbackUrl(c.env), c.var.directory.now()))
        .subject;
    } catch (cause) {
      if (!(cause instanceof AppleSignInError)) throw cause;
      console.warn('billing_apple_exchange_failed', cause.code);
      return renderHtml(
        problemCard(c, 'Sign-in failed', "Sign in with Apple didn't finish. Please try again."),
        400,
        PRIVATE_HEADERS,
        clear,
      );
    }
    return finishBillingSignIn(c, 'apple', subject);
  };

/** Public pricing page — stays up even if secrets are missing. */
export function pricingRoutes() {
  const app = new Hono<AppEnv>();
  app.get(PRICING_PATH, async (c) => {
    const configured = isStripeCheckoutConfigured(c.env);
    return renderHtml(
      billingPage(
        c,
        {
          title: 'Pricing · Scorebug Live',
          description:
            'Team HD, Team Pro, and multi-court Club Packs for volleyball live streaming on Scorebug Live.',
          path: PRICING_PATH,
        },
        pricingContent(c, configured),
      ),
      200,
      PRICING_HEADERS,
    );
  });
  return app;
}

async function sessionPersonFromCookie(c: Context<AppEnv>): Promise<Person | null> {
  const rawCookie = getCookie(c, BILLING_COOKIE) ?? '';
  if (!rawCookie) return null;
  const session = verifyBillingSession(c.env.SERVER_SECRET, rawCookie, c.var.directory.now());
  if (!session) return null;
  return c.var.directory.person(session.personId);
}

/** Mounted at `/`: /billing, /billing/start, /billing/checkout, /billing/portal, /billing/sign-out. */
export function webBillingRoutes(google: GoogleOAuth, apple: AppleSignIn, stripe: StripeClient) {
  const app = new Hono<AppEnv>();

  app.get(BILLING_PATH, async (c) => {
    const rawCookie = getCookie(c, BILLING_COOKIE) ?? '';
    const planParam = c.req.query('plan') ?? '';
    const selectedPlan = planByKey(planParam)?.planKey;
    if (rawCookie) {
      const person = await sessionPersonFromCookie(c);
      if (!person) {
        return renderHtml(
          signInCard(c, undefined, selectedPlan),
          200,
          PRIVATE_HEADERS,
          new Headers([['Set-Cookie', clearSessionHeader()]]),
        );
      }
      if (person.access !== 'adult') {
        return renderHtml(adultRequiredCard(c), 403, PRIVATE_HEADERS);
      }
      const now = c.var.directory.now();
      const enforced = isBillingEnforced(c.env);
      const [entitlement, personRow, allTeams] = await Promise.all([
        personEntitlement(c.env.DB, person.id, now),
        c.env.DB.prepare('SELECT stripe_customer_id FROM people WHERE id=?')
          .bind(person.id)
          .first<{ stripe_customer_id: string | null }>(),
        c.var.directory.teamsFor(person.id),
      ]);
      const owned = allTeams.filter((t) => t.role === 'owner');
      const teams = await Promise.all(
        owned.map(async (team) => ({
          id: team.id,
          name: team.name,
          slug: team.slug,
          plan: await resolveTeamPlan(c.env.DB, team.id, now, enforced),
        })),
      );
      const checkoutQuery = c.req.query('checkout');
      const checkoutStatus =
        checkoutQuery === 'success' || checkoutQuery === 'cancel' ? checkoutQuery : undefined;
      return renderHtml(
        dashboardPage(c, {
          person,
          entitlement,
          stripeCustomerId: personRow?.stripe_customer_id ?? null,
          teams,
          checkoutStatus,
          configured: isStripeCheckoutConfigured(c.env),
        }),
        200,
        PRIVATE_HEADERS,
      );
    }
    return renderHtml(signInCard(c, undefined, selectedPlan), 200, PRIVATE_HEADERS);
  });

  app.post(
    START_PATH,
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    async (c) => {
      if (!checkOrigin(c))
        return renderHtml(
          problemCard(c, 'Blocked request', 'Start sign-in from scorebug.live.'),
          403,
          PRIVATE_HEADERS,
        );
      const form = await c.req.parseBody();
      const provider = form.provider;
      if (provider !== 'google' && !(provider === 'apple' && appleEnabled(c.env))) {
        return renderHtml(
          problemCard(c, 'Start again', 'Pick Apple or Google to sign in to billing.'),
          400,
          PRIVATE_HEADERS,
        );
      }
      const verifier = randomToken();
      const challenge = sha256Base64url(verifier);
      const exp = c.var.directory.now() + STATE_TTL_MS;
      const location =
        provider === 'google'
          ? google.authorizeUrl({
              state: signState(c.env.SERVER_SECRET, { purpose: 'billing', challenge, exp }),
              scopes: SIGN_IN_SCOPES,
              redirectUri: callbackUrl(c.env),
              prompt: 'select_account',
            })
          : apple.webAuthorizeUrl({
              state: signState(c.env.SERVER_SECRET, { purpose: 'billing_apple', challenge, exp }),
              redirectUri: appleCallbackUrl(c.env),
            });
      if (!location) throw new Error('web Sign in with Apple is not configured');
      setCookie(c, FLOW_COOKIE, verifier, {
        secure: true,
        httpOnly: true,
        sameSite: 'Lax',
        path: '/',
        maxAge: FLOW_MAX_AGE_S,
      });
      deleteCookie(c, BILLING_COOKIE, { path: '/', secure: true });
      return c.redirect(location, 302);
    },
  );

  app.post(
    CHECKOUT_PATH,
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    async (c) => {
      if (!checkOrigin(c))
        return renderHtml(
          problemCard(c, 'Blocked request', 'Start checkout from scorebug.live.'),
          403,
          PRIVATE_HEADERS,
        );
      const form = await c.req.parseBody();
      const planRaw = typeof form.plan === 'string' ? form.plan : '';
      const spec = planByKey(planRaw);
      const person = await sessionPersonFromCookie(c);
      if (!person) {
        const query = spec ? `?plan=${encodeURIComponent(spec.planKey)}` : '';
        return c.redirect(`${BILLING_PATH}${query}`, 303);
      }
      if (person.access !== 'adult') {
        return renderHtml(adultRequiredCard(c), 403, PRIVATE_HEADERS);
      }
      if (!spec) {
        return renderHtml(
          problemCard(c, 'Unknown plan', 'Choose a plan from the pricing page.'),
          400,
          PRIVATE_HEADERS,
        );
      }
      const priceId = priceIdForPlan(c.env, spec.planKey);
      if (!isStripeSecretConfigured(c.env) || !priceId) {
        return renderHtml(
          problemCard(
            c,
            'Online checkout is being configured',
            'Web checkout is not yet enabled for this plan. You can subscribe directly in the Scorebug Live iOS app or check back soon.',
          ),
          503,
          PRIVATE_HEADERS,
        );
      }
      const personRow = await c.env.DB.prepare('SELECT stripe_customer_id FROM people WHERE id=?')
        .bind(person.id)
        .first<{ stripe_customer_id: string | null }>();
      try {
        const session = await stripe.createCheckoutSession({
          priceId,
          personId: person.id,
          planKey: spec.planKey,
          customerId: personRow?.stripe_customer_id ?? null,
          customerEmail: person.email,
          successUrl: `${c.env.PUBLIC_URL}${BILLING_PATH}?checkout=success`,
          cancelUrl: `${c.env.PUBLIC_URL}${BILLING_PATH}?checkout=cancel`,
        });
        return c.redirect(session.url, 303);
      } catch (cause) {
        if (!(cause instanceof StripeError)) throw cause;
        console.error('stripe_checkout_failed', cause.code, cause.message);
        return renderHtml(
          problemCard(
            c,
            'Checkout unavailable',
            "We couldn't start Stripe Checkout right now. Please try again in a moment.",
          ),
          503,
          PRIVATE_HEADERS,
        );
      }
    },
  );

  app.post(
    PORTAL_PATH,
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    async (c) => {
      if (!checkOrigin(c))
        return renderHtml(
          problemCard(c, 'Blocked request', 'Open the billing portal from scorebug.live.'),
          403,
          PRIVATE_HEADERS,
        );
      const person = await sessionPersonFromCookie(c);
      if (!person) return c.redirect(BILLING_PATH, 303);
      if (person.access !== 'adult') {
        return renderHtml(adultRequiredCard(c), 403, PRIVATE_HEADERS);
      }
      const personRow = await c.env.DB.prepare('SELECT stripe_customer_id FROM people WHERE id=?')
        .bind(person.id)
        .first<{ stripe_customer_id: string | null }>();
      if (!personRow?.stripe_customer_id) return c.redirect(BILLING_PATH, 303);
      if (!isStripeSecretConfigured(c.env)) {
        return renderHtml(
          problemCard(
            c,
            'Online checkout is being configured',
            'The Stripe billing portal is not yet configured on this server.',
          ),
          503,
          PRIVATE_HEADERS,
        );
      }
      try {
        const portal = await stripe.createPortalSession({
          customerId: personRow.stripe_customer_id,
          returnUrl: `${c.env.PUBLIC_URL}${BILLING_PATH}`,
        });
        return c.redirect(portal.url, 303);
      } catch (cause) {
        if (!(cause instanceof StripeError)) throw cause;
        console.error('stripe_portal_failed', cause.code, cause.message);
        return renderHtml(
          problemCard(
            c,
            'Billing portal unavailable',
            "We couldn't open the Stripe billing portal right now. Please try again in a moment.",
          ),
          503,
          PRIVATE_HEADERS,
        );
      }
    },
  );

  app.post(SIGN_OUT_PATH, async (c) => {
    if (!checkOrigin(c))
      return renderHtml(
        problemCard(c, 'Blocked request', 'Sign out from scorebug.live.'),
        403,
        PRIVATE_HEADERS,
      );
    const headers = new Headers([
      ['Set-Cookie', clearSessionHeader()],
      ['Location', BILLING_PATH],
    ]);
    return new Response(null, { status: 303, headers });
  });

  return app;
}

/** Mounted at /v1/stripe: receives signed Stripe webhooks. */
export function stripeWebhookRoutes(stripe: StripeClient) {
  const app = new Hono<AppEnv>();

  app.post('/webhook', async (c) => {
    const secret = c.env.STRIPE_WEBHOOK_SECRET?.trim();
    if (!secret) return c.json({ error: 'stripe_not_configured' }, 503);
    const rawBody = await c.req.text();
    const sigHeader = c.req.header('stripe-signature') ?? '';
    const now = c.var.directory.now();
    try {
      const event = await stripe.verifyWebhook(rawBody, sigHeader, secret, now);
      await applyStripeWebhookEvent(c.env.DB, c.env, event, now);
    } catch (cause) {
      if (!(cause instanceof StripeError)) throw cause;
      console.warn('stripe_webhook_refused', cause.code);
      return c.json({ error: 'invalid_signature' }, 400);
    }
    return c.json({ received: true });
  });

  return app;
}
