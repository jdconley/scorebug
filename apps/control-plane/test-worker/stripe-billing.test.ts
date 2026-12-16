import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import { createWorkerApp } from '../src/worker/app.js';
import {
  realStripe,
  StripeError,
  verifyStripeWebhook,
  type StripeCheckoutSessionInput,
  type StripeClient,
  type StripePortalSessionInput,
} from '../src/worker/stripe.js';
import { browser } from './agent-client.js';
import { FakeGoogle } from './fake-google.js';
import { resetFakes } from './fake-media.js';
import { harness, ownerWithTeam, type Harness } from './helpers.js';

type Json = Record<string, any>;
const DAY = 24 * 60 * 60 * 1000;
const WEBHOOK_SECRET = 'whsec_test_scorebug_secret_0123456789';
const SERVICES_ID = 'live.scorebug.web';
const ORIGIN = 'https://scorebug.live';

const STRIPE_ENV = {
  BILLING_ENFORCED: 'true',
  APPLE_WEB_SERVICES_ID: SERVICES_ID,
  STRIPE_SECRET_KEY: 'sk_test_scorebug_123',
  STRIPE_WEBHOOK_SECRET: WEBHOOK_SECRET,
  STRIPE_PRICE_HD_MONTHLY: 'price_hd_mo',
  STRIPE_PRICE_HD_YEARLY: 'price_hd_yr',
  STRIPE_PRICE_PRO_MONTHLY: 'price_pro_mo',
  STRIPE_PRICE_PRO_YEARLY: 'price_pro_yr',
  STRIPE_PRICE_CLUB_HD_5: 'price_club_hd_5',
  STRIPE_PRICE_CLUB_PRO_5: 'price_club_pro_5',
  STRIPE_PRICE_CLUB_PRO_10: 'price_club_pro_10',
};

async function signWebhook(payload: string, secret: string, timestampSec: number): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, enc.encode(`${timestampSec}.${payload}`));
  const hex = [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, '0')).join('');
  return `t=${timestampSec},v1=${hex}`;
}

function makeFakeStripe() {
  const checkoutCalls: StripeCheckoutSessionInput[] = [];
  const portalCalls: StripePortalSessionInput[] = [];
  const client: StripeClient = {
    async createCheckoutSession(input) {
      checkoutCalls.push(input);
      return {
        id: `cs_test_${checkoutCalls.length}`,
        url: `https://checkout.stripe.com/c/pay/cs_test_${checkoutCalls.length}`,
      };
    },
    async createPortalSession(input) {
      portalCalls.push(input);
      return {
        url: `https://billing.stripe.com/p/session/bps_test_${portalCalls.length}`,
      };
    },
    verifyWebhook: verifyStripeWebhook,
  };
  return { client, checkoutCalls, portalCalls };
}

async function createTeen(h: Harness, parentToken: string) {
  const codeResp = await h.json(
    '/v1/me/approvals/code',
    { guardianConsent: true },
    { headers: h.auth(parentToken) },
  );
  expect(codeResp.status).toBe(201);
  const { code } = (await codeResp.json()) as { code: string };
  const issued = await h.call('/v1/auth/device/challenge', { method: 'POST' });
  const { challenge } = (await issued.json()) as { challenge: string };
  const attested = await h.attestedDevice(challenge);
  const response = await h.json('/v1/auth/device', {
    ...attested,
    enrollment: { band: 'teen', accept: true, code },
    deviceName: 'Teen iPhone',
  });
  expect(response.status).toBe(201);
  const data = (await response.json()) as { token: string; person: { id: string } };
  // Link Google identity so the teen can sign in on the web.
  const linked = await h.signIn('teen@example.com', { token: data.token });
  return { token: linked.token, personId: linked.personId, email: 'teen@example.com' };
}

async function webSignInGoogle(h: Harness, email: string) {
  const b = browser(h);
  const start = await b.go('/billing/start', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
    body: new URLSearchParams({ provider: 'google' }),
  });
  expect(start.status).toBe(302);
  const toGoogle = new URL(start.headers.get('location')!);
  const state = toGoogle.searchParams.get('state')!;
  const code = h.google.grant({ email });
  const cb = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  return { b, cb };
}

async function webSignInApple(h: Harness, sub: string) {
  const b = browser(h);
  const start = await b.go('/billing/start', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
    body: new URLSearchParams({ provider: 'apple' }),
  });
  expect(start.status).toBe(302);
  const toApple = new URL(start.headers.get('location')!);
  const state = toApple.searchParams.get('state')!;
  const code = await h.apple.webCode({ aud: SERVICES_ID, sub });
  const cb = await b.go(`/oauth/apple/callback?${new URLSearchParams({ code, state })}`);
  return { b, cb };
}

const body = async (response: Response) => (await response.json()) as Json;

let h: Harness;
let fakeStripe: ReturnType<typeof makeFakeStripe>;

beforeEach(() => {
  resetFakes();
  fakeStripe = makeFakeStripe();
  h = harness({
    env: STRIPE_ENV,
    stripe: fakeStripe.client,
  });
});

// ------------------------------------------------------------ HMAC-SHA256 verifyStripeWebhook

describe('verifyStripeWebhook & realStripe', () => {
  it('verifies valid HMAC-SHA256 signatures and rejects invalid, tampered, or expired headers', async () => {
    const now = Date.UTC(2026, 11, 13, 12, 0, 0);
    const ts = Math.floor(now / 1000);
    const raw = JSON.stringify({
      id: 'evt_1',
      type: 'invoice.paid',
      data: { object: { id: 'in_1' } },
    });
    const sig = await signWebhook(raw, WEBHOOK_SECRET, ts);

    const verified = await verifyStripeWebhook(raw, sig, WEBHOOK_SECRET, now);
    expect(verified.id).toBe('evt_1');
    expect(verified.type).toBe('invoice.paid');

    // Supports multiple v1 signatures (e.g. during secret rotation).
    const rotated = `t=${ts},v1=${'0'.repeat(64)},${sig.split(',')[1]}`;
    expect((await verifyStripeWebhook(raw, rotated, WEBHOOK_SECRET, now)).id).toBe('evt_1');

    const codeOf = async (p: Promise<unknown>) => {
      try {
        await p;
        return 'ok';
      } catch (e) {
        if (e instanceof StripeError) return e.code;
        throw e;
      }
    };

    // Wrong signature / tampered body.
    expect(await codeOf(verifyStripeWebhook(`${raw} `, sig, WEBHOOK_SECRET, now))).toBe(
      'invalid_signature',
    );
    expect(await codeOf(verifyStripeWebhook(raw, sig, 'whsec_wrong', now))).toBe(
      'invalid_signature',
    );

    // Expired timestamp (> 5 min old or > 5 min in future).
    const oldSig = await signWebhook(raw, WEBHOOK_SECRET, ts - 301);
    expect(await codeOf(verifyStripeWebhook(raw, oldSig, WEBHOOK_SECRET, now))).toBe(
      'timestamp_expired',
    );
    const futureSig = await signWebhook(raw, WEBHOOK_SECRET, ts + 301);
    expect(await codeOf(verifyStripeWebhook(raw, futureSig, WEBHOOK_SECRET, now))).toBe(
      'timestamp_expired',
    );

    // Malformed header & missing secret.
    expect(await codeOf(verifyStripeWebhook(raw, 'garbage', WEBHOOK_SECRET, now))).toBe(
      'bad_header',
    );
    expect(await codeOf(verifyStripeWebhook(raw, sig, '', now))).toBe('missing_secret');
  });

  it('realStripe sends form-encoded Checkout and Portal requests with Bearer auth', async () => {
    const requests: { url: string; auth: string | null; body: string }[] = [];
    const client = realStripe(
      {
        STRIPE_SECRET_KEY: 'sk_live_test',
        STRIPE_PORTAL_CONFIGURATION_ID: 'bpc_scorebug_test',
      },
      (async (input: RequestInfo | URL, init?: RequestInit) => {
        const headers = new Headers(init?.headers);
        requests.push({
          url: String(input),
          auth: headers.get('authorization'),
          body: String(init?.body ?? ''),
        });
        if (String(input).endsWith('/checkout/sessions'))
          return Response.json({ id: 'cs_1', url: 'https://checkout.stripe.com/cs_1' });
        return Response.json({ url: 'https://billing.stripe.com/bps_1' });
      }) as typeof fetch,
    );

    const checkout = await client.createCheckoutSession({
      priceId: 'price_pro_yr',
      personId: 'person-1',
      planKey: 'pro_yearly',
      customerEmail: 'coach@example.com',
      successUrl: 'https://scorebug.live/billing?checkout=success',
      cancelUrl: 'https://scorebug.live/billing?checkout=cancel',
    });
    expect(checkout).toEqual({ id: 'cs_1', url: 'https://checkout.stripe.com/cs_1' });
    expect(requests[0]!.url).toBe('https://api.stripe.com/v1/checkout/sessions');
    expect(requests[0]!.auth).toBe('Bearer sk_live_test');
    const checkoutForm = new URLSearchParams(requests[0]!.body);
    expect(checkoutForm.get('line_items[0][price]')).toBe('price_pro_yr');
    expect(checkoutForm.get('client_reference_id')).toBe('person-1');
    expect(checkoutForm.get('subscription_data[metadata][plan_key]')).toBe('pro_yearly');
    expect(checkoutForm.get('customer_email')).toBe('coach@example.com');

    const portal = await client.createPortalSession({
      customerId: 'cus_123',
      returnUrl: 'https://scorebug.live/billing',
    });
    expect(portal).toEqual({ url: 'https://billing.stripe.com/bps_1' });
    expect(requests[1]!.url).toBe('https://api.stripe.com/v1/billing_portal/sessions');
    const portalForm = new URLSearchParams(requests[1]!.body);
    expect(portalForm.get('customer')).toBe('cus_123');
    expect(portalForm.get('return_url')).toBe('https://scorebug.live/billing');
    expect(portalForm.get('configuration')).toBe('bpc_scorebug_test');
  });
});

// ------------------------------------------------------------ Stripe webhook lifecycle

describe('POST /v1/stripe/webhook lifecycle', () => {
  async function postWebhook(event: Json, sigOverride?: string) {
    const raw = JSON.stringify(event);
    const sig =
      sigOverride ?? (await signWebhook(raw, WEBHOOK_SECRET, Math.floor(h.clock.now / 1000)));
    return h.call('/v1/stripe/webhook', {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'stripe-signature': sig },
      body: raw,
    });
  }

  it('rejects bad signatures and returns 503 when STRIPE_WEBHOOK_SECRET is unset', async () => {
    const bad = await postWebhook(
      { id: 'evt_bad', type: 'invoice.paid', data: { object: {} } },
      't=123,v1=' + 'a'.repeat(64),
    );
    expect(bad.status).toBe(400);
    expect(await body(bad)).toEqual({ error: 'invalid_signature' });

    const unconfigured = harness({ env: { STRIPE_WEBHOOK_SECRET: '' } });
    const resp = await unconfigured.call('/v1/stripe/webhook', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: '{}',
    });
    expect(resp.status).toBe(503);
    expect(await body(resp)).toEqual({ error: 'stripe_not_configured' });
  });

  it('processes checkout -> active -> past_due -> paid -> canceled and updates entitlement & stream access', async () => {
    const owner = await ownerWithTeam(h, 'stripe-owner@example.com', 'Stripe Spikers');
    // Consume trial so stream access depends on Stripe subscription.
    await env.DB.prepare('UPDATE teams SET trial_used_at=? WHERE id=?')
      .bind(h.clock.now - DAY, owner.teamId)
      .run();

    const start = () =>
      h.json(`/v1/teams/${owner.teamId}/stream/start`, {}, { headers: h.auth(owner.token) });
    const end = () =>
      h.json(`/v1/teams/${owner.teamId}/stream/end`, {}, { headers: h.auth(owner.token) });
    const me = async () =>
      (await body(await h.call('/v1/me', { headers: h.auth(owner.token) }))).entitlement;

    expect((await start()).status).toBe(409);

    // 1. checkout.session.completed links stripe_customer_id and activates initial plan.
    expect(
      (
        await postWebhook({
          id: 'evt_checkout',
          type: 'checkout.session.completed',
          data: {
            object: {
              id: 'cs_1',
              customer: 'cus_stripe_1',
              subscription: 'sub_stripe_1',
              client_reference_id: owner.personId,
              payment_status: 'paid',
              status: 'complete',
              metadata: { person_id: owner.personId, plan_key: 'pro_yearly' },
            },
          },
        })
      ).status,
    ).toBe(200);

    expect(await me()).toMatchObject({
      active: true,
      tier: 'pro',
      source: 'stripe',
      planKey: 'pro_yearly',
      maxConcurrentStreams: 1,
      maxTeams: 3,
      maxVideoProfile: '1080p30',
    });

    // 2. customer.subscription.updated upgrades to Club 5 Pro with period end.
    const periodEndSec = Math.floor((h.clock.now + 365 * DAY) / 1000);
    expect(
      (
        await postWebhook({
          id: 'evt_sub_updated',
          type: 'customer.subscription.updated',
          data: {
            object: {
              id: 'sub_stripe_1',
              customer: 'cus_stripe_1',
              status: 'active',
              current_period_end: periodEndSec,
              cancel_at_period_end: false,
              items: { data: [{ price: { id: 'price_club_pro_5' } }] },
              metadata: { person_id: owner.personId, plan_key: 'club_pro_5' },
            },
          },
        })
      ).status,
    ).toBe(200);

    expect(await me()).toMatchObject({
      active: true,
      tier: 'pro',
      status: 'active',
      source: 'stripe',
      planKey: 'club_pro_5',
      maxConcurrentStreams: 5,
      maxTeams: 10,
      willRenew: true,
    });
    expect((await start()).status).toBe(200);
    expect((await end()).status).toBe(200);

    // 3. invoice.payment_failed -> past_due (still grants grace access while period not ended).
    expect(
      (
        await postWebhook({
          id: 'evt_inv_failed',
          type: 'invoice.payment_failed',
          data: { object: { id: 'in_fail', subscription: 'sub_stripe_1' } },
        })
      ).status,
    ).toBe(200);

    expect(await me()).toMatchObject({
      active: true,
      tier: 'pro',
      status: 'grace',
      source: 'stripe',
    });

    // 4. invoice.paid restores active status and extends period end.
    const extendedEndSec = Math.floor((h.clock.now + 730 * DAY) / 1000);
    expect(
      (
        await postWebhook({
          id: 'evt_inv_paid',
          type: 'invoice.paid',
          data: {
            object: {
              id: 'in_paid',
              subscription: 'sub_stripe_1',
              lines: { data: [{ period: { end: extendedEndSec } }] },
            },
          },
        })
      ).status,
    ).toBe(200);

    expect(await me()).toMatchObject({
      active: true,
      status: 'active',
      expiresAt: new Date(extendedEndSec * 1000).toISOString(),
    });

    // 5. customer.subscription.deleted -> canceled, revokes access immediately.
    expect(
      (
        await postWebhook({
          id: 'evt_sub_del',
          type: 'customer.subscription.deleted',
          data: {
            object: {
              id: 'sub_stripe_1',
              customer: 'cus_stripe_1',
              status: 'canceled',
              current_period_end: extendedEndSec,
              cancel_at_period_end: false,
              items: { data: [{ price: { id: 'price_club_pro_5' } }] },
            },
          },
        })
      ).status,
    ).toBe(200);

    expect(await me()).toMatchObject({
      active: false,
      tier: 'free',
      status: 'expired',
      source: null,
    });
    expect((await start()).status).toBe(409);
  });

  it('migrates stripe_subscriptions and comp_until on account merge and unlinks on delete', async () => {
    const existing = await h.signIn('stripe-merge@example.com');
    const dev = await h.device('Second iPhone');
    const compUntil = h.clock.now + 200 * DAY;

    await env.DB.prepare(
      'UPDATE people SET comp_until=?, max_concurrent_streams=?, max_teams=?, stripe_customer_id=? WHERE id=?',
    )
      .bind(compUntil, 8, 25, 'cus_merge_1', dev.personId)
      .run();
    await env.DB.prepare(
      `INSERT INTO stripe_subscriptions(
        id, person_id, customer_id, price_id, plan_key, tier,
        max_concurrent_streams, max_teams, status, current_period_end,
        cancel_at_period_end, updated_at
      ) VALUES('sub_merge_1', ?, 'cus_merge_1', 'price_pro_yr', 'pro_yearly', 'pro', 1, 3, 'active', ?, 0, ?)`,
    )
      .bind(dev.personId, h.clock.now + 365 * DAY, h.clock.now)
      .run();

    // Merge dev into existing.
    const merged = await h.signIn('stripe-merge@example.com', { token: dev.token });
    expect(merged.personId).toBe(existing.personId);

    const personRow = await env.DB.prepare(
      'SELECT comp_until, max_concurrent_streams, max_teams, stripe_customer_id FROM people WHERE id=?',
    )
      .bind(existing.personId)
      .first<{
        comp_until: number | null;
        max_concurrent_streams: number | null;
        max_teams: number | null;
        stripe_customer_id: string | null;
      }>();
    expect(personRow).toEqual({
      comp_until: compUntil,
      max_concurrent_streams: 8,
      max_teams: 25,
      stripe_customer_id: 'cus_merge_1',
    });

    const subAfterMerge = await env.DB.prepare(
      'SELECT person_id FROM stripe_subscriptions WHERE id=?',
    )
      .bind('sub_merge_1')
      .first<{ person_id: string | null }>();
    expect(subAfterMerge?.person_id).toBe(existing.personId);

    // Delete account -> stripe_subscriptions row stays with person_id = NULL.
    expect(
      (await h.call('/v1/me', { method: 'DELETE', headers: h.auth(merged.token) })).status,
    ).toBe(204);
    const subAfterDelete = await env.DB.prepare(
      'SELECT person_id, status FROM stripe_subscriptions WHERE id=?',
    )
      .bind('sub_merge_1')
      .first<{ person_id: string | null; status: string }>();
    expect(subAfterDelete).toEqual({ person_id: null, status: 'active' });
  });
});

// ------------------------------------------------------------ Public pricing & web billing

describe('GET /pricing & web /billing dashboard', () => {
  it('renders /pricing with all tiers, Club Packs, and top nav link from /', async () => {
    const home = await h.call('/');
    expect(home.status).toBe(200);
    expect(await home.text()).toContain('href="/pricing"');

    const pricing = await h.call('/pricing');
    expect(pricing.status).toBe(200);
    expect(pricing.headers.get('content-type')).toContain('text/html');
    const html = await pricing.text();
    expect(html).toContain('Free');
    expect(html).toContain('$0');
    expect(html).toContain('Team HD');
    expect(html).toContain('$9.99');
    expect(html).toContain('$69.99');
    expect(html).toContain('Team Pro');
    expect(html).toContain('$19.99');
    expect(html).toContain('$129.99');
    expect(html).toContain('Club 5 HD');
    expect(html).toContain('$299');
    expect(html).toContain('Club 5 Pro');
    expect(html).toContain('$499');
    expect(html).toContain('Club 10 Pro');
    expect(html).toContain('$899');
    expect(html).toContain('action="/billing/checkout"');

    // Stays up even when SERVER_SECRET is missing.
    const weak = { ...env, SERVER_SECRET: '' };
    const weakApp = createWorkerApp({ env: weak, google: new FakeGoogle() });
    expect((await weakApp.fetch(new Request('https://scorebug.live/pricing'), weak)).status).toBe(
      200,
    );
  });

  it('redirects signed-out checkout to /billing, signs in with Google, runs Checkout & Portal, and signs out', async () => {
    const owner = await ownerWithTeam(h, 'web-buyer@example.com', 'Web Wildcats');

    // Signed-out POST /billing/checkout redirects to /billing?plan=...
    const signedOutCheckout = await h.call('/billing/checkout', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
      body: new URLSearchParams({ plan: 'club_pro_5' }),
    });
    expect(signedOutCheckout.status).toBe(303);
    expect(signedOutCheckout.headers.get('location')).toBe('/billing?plan=club_pro_5');

    // GET /billing signed-out shows Apple and Google buttons.
    const signInPage = await h.call('/billing?plan=club_pro_5');
    expect(signInPage.status).toBe(200);
    const signInHtml = await signInPage.text();
    expect(signInHtml).toContain('Continue with Apple');
    expect(signInHtml).toContain('Continue with Google');

    // Sign in with Google.
    const { b, cb } = await webSignInGoogle(h, 'web-buyer@example.com');
    expect(cb.status).toBe(200);
    expect(cb.headers.getSetCookie().join('\n')).toContain('sb_billing=');

    // GET /billing dashboard shows user, owned team, and success/cancel banners.
    const dash = await b.go('/billing?checkout=success');
    expect(dash.status).toBe(200);
    const dashHtml = await dash.text();
    expect(dashHtml).toContain('web-buyer@example.com');
    expect(dashHtml).toContain('Web Wildcats');
    expect(dashHtml).toContain('Subscription confirmed!');
    expect(dashHtml).not.toContain('Manage billing &amp; invoices');

    const cancelDash = await b.go('/billing?checkout=cancel');
    expect(await cancelDash.text()).toContain('Checkout was cancelled');

    // POST /billing/checkout redirects 303 to Stripe Checkout session URL.
    const checkoutResp = await b.go('/billing/checkout', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
      body: new URLSearchParams({ plan: 'club_pro_5' }),
    });
    expect(checkoutResp.status).toBe(303);
    expect(checkoutResp.headers.get('location')).toBe(
      'https://checkout.stripe.com/c/pay/cs_test_1',
    );
    expect(fakeStripe.checkoutCalls[0]).toMatchObject({
      priceId: 'price_club_pro_5',
      personId: owner.personId,
      planKey: 'club_pro_5',
      customerEmail: 'web-buyer@example.com',
    });

    // Once stripe_customer_id is stored, dashboard shows portal button and POST /billing/portal redirects.
    await env.DB.prepare('UPDATE people SET stripe_customer_id=? WHERE id=?')
      .bind('cus_web_1', owner.personId)
      .run();
    const dashWithPortal = await b.go('/billing');
    expect(await dashWithPortal.text()).toContain('Manage billing &amp; invoices');

    const portalResp = await b.go('/billing/portal', {
      method: 'POST',
      headers: { origin: ORIGIN },
    });
    expect(portalResp.status).toBe(303);
    expect(portalResp.headers.get('location')).toBe(
      'https://billing.stripe.com/p/session/bps_test_1',
    );
    expect(fakeStripe.portalCalls[0]).toEqual({
      customerId: 'cus_web_1',
      returnUrl: 'https://scorebug.live/billing',
    });

    // POST /billing/sign-out clears session cookie.
    const signOutResp = await b.go('/billing/sign-out', {
      method: 'POST',
      headers: { origin: ORIGIN },
    });
    expect(signOutResp.status).toBe(303);
    expect(signOutResp.headers.get('location')).toBe('/billing');
    const afterSignOut = await b.go('/billing');
    expect(await afterSignOut.text()).toContain('Continue with Google');
  });

  it('supports Sign in with Apple on /billing and shows graceful setup-pending state when Stripe is unconfigured', async () => {
    const unconfigured = harness({
      env: {
        APPLE_WEB_SERVICES_ID: SERVICES_ID,
        STRIPE_SECRET_KEY: '',
        STRIPE_PRICE_PRO_YEARLY: '',
      },
    });
    const nonce = 'billing-apple-nonce-0123456789';
    const appleSub = '001234.billing.apple';
    const appSignIn = await unconfigured.json('/v1/auth/apple', {
      adultAcceptance: true,
      identityToken: await unconfigured.apple.token(nonce, { sub: appleSub }),
      nonce,
    });
    expect(appSignIn.status).toBe(200);

    const { b, cb } = await webSignInApple(unconfigured, appleSub);
    expect(cb.status).toBe(200);

    const dash = await b.go('/billing');
    expect(dash.status).toBe(200);
    expect(await dash.text()).toContain('Online checkout is being configured');

    const checkoutResp = await b.go('/billing/checkout', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
      body: new URLSearchParams({ plan: 'pro_yearly' }),
    });
    expect(checkoutResp.status).toBe(503);
    expect(await checkoutResp.text()).toContain('Online checkout is being configured');
  });

  it('blocks teen accounts on /billing, /billing/checkout, and /billing/portal', async () => {
    const parent = await ownerWithTeam(h, 'parent-billing@example.com');
    const teen = await createTeen(h, parent.token);

    const { b, cb } = await webSignInGoogle(h, teen.email);
    expect(cb.status).toBe(200);

    const billingResp = await b.go('/billing');
    expect(billingResp.status).toBe(403);
    expect(await billingResp.text()).toContain('Adult account required');

    const checkoutResp = await b.go('/billing/checkout', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded', origin: ORIGIN },
      body: new URLSearchParams({ plan: 'pro_yearly' }),
    });
    expect(checkoutResp.status).toBe(403);
    expect(await checkoutResp.text()).toContain('Adult account required');

    const portalResp = await b.go('/billing/portal', {
      method: 'POST',
      headers: { origin: ORIGIN },
    });
    expect(portalResp.status).toBe(403);
    expect(await portalResp.text()).toContain('Adult account required');
  });
});
