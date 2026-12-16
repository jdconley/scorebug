// Zero-dependency Stripe REST client and webhook verifier using fetch() + WebCrypto HMAC-SHA256.
import {
  planByKey,
  type PlanKey,
  type PlanSpec,
  type StripeSubscriptionRow,
  type StripeSubscriptionStatus,
} from './billing.js';
import type { Env } from './env.js';

const STRIPE_API_BASE = 'https://api.stripe.com/v1';
/** Stripe recommends a 5-minute tolerance window on webhook timestamps. */
export const STRIPE_WEBHOOK_TOLERANCE_MS = 5 * 60 * 1000;

export type StripePriceEnvKey =
  | 'STRIPE_PRICE_HD_MONTHLY'
  | 'STRIPE_PRICE_HD_YEARLY'
  | 'STRIPE_PRICE_PRO_MONTHLY'
  | 'STRIPE_PRICE_PRO_YEARLY'
  | 'STRIPE_PRICE_CLUB_HD_5'
  | 'STRIPE_PRICE_CLUB_PRO_5'
  | 'STRIPE_PRICE_CLUB_PRO_10';

export const STRIPE_PRICE_ENV_KEYS: Record<PlanKey, StripePriceEnvKey> = {
  hd_monthly: 'STRIPE_PRICE_HD_MONTHLY',
  hd_yearly: 'STRIPE_PRICE_HD_YEARLY',
  pro_monthly: 'STRIPE_PRICE_PRO_MONTHLY',
  pro_yearly: 'STRIPE_PRICE_PRO_YEARLY',
  club_hd_5: 'STRIPE_PRICE_CLUB_HD_5',
  club_pro_5: 'STRIPE_PRICE_CLUB_PRO_5',
  club_pro_10: 'STRIPE_PRICE_CLUB_PRO_10',
};

export type StripePriceEnv = Pick<Env, StripePriceEnvKey>;

export function priceIdForPlan(env: Partial<StripePriceEnv>, planKey: PlanKey): string | null {
  const value = env[STRIPE_PRICE_ENV_KEYS[planKey]]?.trim();
  return value ? value : null;
}

export function planForPriceId(env: Partial<StripePriceEnv>, priceId: string): PlanSpec | null {
  if (!priceId) return null;
  for (const [key, envKey] of Object.entries(STRIPE_PRICE_ENV_KEYS) as [
    PlanKey,
    StripePriceEnvKey,
  ][]) {
    if (env[envKey]?.trim() === priceId) return planByKey(key);
  }
  return null;
}

export function isStripeSecretConfigured(env: Pick<Env, 'STRIPE_SECRET_KEY'>): boolean {
  return (env.STRIPE_SECRET_KEY ?? '').trim() !== '';
}

export function isStripeCheckoutConfigured(
  env: Partial<Pick<Env, 'STRIPE_SECRET_KEY'> & StripePriceEnv>,
): boolean {
  if (!isStripeSecretConfigured(env)) return false;
  return (Object.keys(STRIPE_PRICE_ENV_KEYS) as PlanKey[]).some(
    (key) => priceIdForPlan(env, key) !== null,
  );
}

export class StripeError extends Error {
  constructor(
    readonly code:
      | 'not_configured'
      | 'api_error'
      | 'bad_response'
      | 'missing_secret'
      | 'bad_header'
      | 'timestamp_expired'
      | 'invalid_signature'
      | 'bad_payload',
    message?: string,
  ) {
    super(message ?? code);
  }
}

export type StripeCheckoutSessionInput = {
  priceId: string;
  personId: string;
  planKey: PlanKey;
  customerId?: string | null;
  customerEmail?: string | null;
  successUrl: string;
  cancelUrl: string;
};

export type StripePortalSessionInput = {
  customerId: string;
  returnUrl: string;
};

export type StripeWebhookEvent = {
  id: string;
  type: string;
  data: { object: Record<string, unknown> };
};

export interface StripeClient {
  createCheckoutSession(input: StripeCheckoutSessionInput): Promise<{ id: string; url: string }>;
  createPortalSession(input: StripePortalSessionInput): Promise<{ url: string }>;
  verifyWebhook(
    rawBody: string,
    sigHeader: string,
    secret: string,
    now: number,
  ): Promise<StripeWebhookEvent>;
}

const encoder = new TextEncoder();

async function hmacSha256Hex(secret: string, message: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, encoder.encode(message));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

function constantTimeEqual(a: string, b: string): boolean {
  const ab = encoder.encode(a);
  const bb = encoder.encode(b);
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) diff |= ab[i]! ^ bb[i]!;
  return diff === 0;
}

/**
 * Verifies a Stripe webhook `Stripe-Signature` header (`t=...,v1=...`) using WebCrypto HMAC-SHA256
 * with a ±5-minute timestamp tolerance and constant-time comparison.
 */
export async function verifyStripeWebhook(
  rawBody: string,
  sigHeader: string,
  secret: string,
  now: number,
): Promise<StripeWebhookEvent> {
  const trimmedSecret = secret.trim();
  if (!trimmedSecret) throw new StripeError('missing_secret');
  if (!sigHeader) throw new StripeError('bad_header');

  let timestampSec: number | null = null;
  const v1Signatures: string[] = [];
  for (const part of sigHeader.split(',')) {
    const eq = part.indexOf('=');
    if (eq <= 0) continue;
    const key = part.slice(0, eq).trim();
    const val = part.slice(eq + 1).trim();
    if (key === 't' && /^\d{1,15}$/.test(val)) {
      timestampSec = Number(val);
    } else if (key === 'v1' && /^[0-9a-fA-F]{64}$/.test(val)) {
      v1Signatures.push(val.toLowerCase());
    }
  }

  if (timestampSec === null || v1Signatures.length === 0) throw new StripeError('bad_header');
  if (Math.abs(now - timestampSec * 1000) > STRIPE_WEBHOOK_TOLERANCE_MS)
    throw new StripeError('timestamp_expired');

  const expected = await hmacSha256Hex(trimmedSecret, `${timestampSec}.${rawBody}`);
  if (!v1Signatures.some((candidate) => constantTimeEqual(candidate, expected)))
    throw new StripeError('invalid_signature');

  let parsed: unknown;
  try {
    parsed = JSON.parse(rawBody);
  } catch {
    throw new StripeError('bad_payload');
  }
  if (!parsed || typeof parsed !== 'object') throw new StripeError('bad_payload');
  const event = parsed as { id?: unknown; type?: unknown; data?: { object?: unknown } };
  if (
    typeof event.id !== 'string' ||
    !event.id ||
    typeof event.type !== 'string' ||
    !event.type ||
    !event.data ||
    typeof event.data !== 'object' ||
    !event.data.object ||
    typeof event.data.object !== 'object'
  )
    throw new StripeError('bad_payload');

  return {
    id: event.id,
    type: event.type,
    data: { object: event.data.object as Record<string, unknown> },
  };
}

/** Real Stripe client backed by `fetch()` and `verifyStripeWebhook`. */
export function realStripe(
  env: Pick<Env, 'STRIPE_SECRET_KEY' | 'STRIPE_PORTAL_CONFIGURATION_ID'>,
  fetchImpl: typeof fetch = fetch,
): StripeClient {
  async function postForm<T>(path: string, params: URLSearchParams): Promise<T> {
    const secretKey = env.STRIPE_SECRET_KEY?.trim();
    if (!secretKey) throw new StripeError('not_configured');
    const response = await fetchImpl(`${STRIPE_API_BASE}${path}`, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${secretKey}`,
        'content-type': 'application/x-www-form-urlencoded',
      },
      body: params.toString(),
    });
    if (!response.ok) {
      const detail = await response.text().catch(() => '');
      throw new StripeError('api_error', `Stripe ${path} returned ${response.status}: ${detail}`);
    }
    return (await response.json()) as T;
  }

  return {
    async createCheckoutSession(input) {
      const params = new URLSearchParams({
        mode: 'subscription',
        locale: 'en',
        'line_items[0][price]': input.priceId,
        'line_items[0][quantity]': '1',
        success_url: input.successUrl,
        cancel_url: input.cancelUrl,
        client_reference_id: input.personId,
        'metadata[person_id]': input.personId,
        'metadata[plan_key]': input.planKey,
        'subscription_data[metadata][person_id]': input.personId,
        'subscription_data[metadata][plan_key]': input.planKey,
        allow_promotion_codes: 'true',
      });
      if (input.customerId) {
        params.set('customer', input.customerId);
      } else if (input.customerEmail) {
        params.set('customer_email', input.customerEmail);
      }
      const data = await postForm<{ id?: unknown; url?: unknown }>('/checkout/sessions', params);
      if (typeof data.id !== 'string' || typeof data.url !== 'string' || !data.url)
        throw new StripeError('bad_response');
      return { id: data.id, url: data.url };
    },

    async createPortalSession(input) {
      const params = new URLSearchParams({
        customer: input.customerId,
        return_url: input.returnUrl,
        locale: 'en',
      });
      const configuration = env.STRIPE_PORTAL_CONFIGURATION_ID?.trim();
      if (configuration) params.set('configuration', configuration);
      const data = await postForm<{ url?: unknown }>('/billing_portal/sessions', params);
      if (typeof data.url !== 'string' || !data.url) throw new StripeError('bad_response');
      return { url: data.url };
    },

    verifyWebhook: verifyStripeWebhook,
  };
}

// ------------------------------------------------------------ Webhook event handling

type JsonObject = Record<string, unknown>;

const asObject = (value: unknown): JsonObject | null =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as JsonObject) : null;

const asString = (value: unknown): string | null =>
  typeof value === 'string' && value.length > 0 ? value : null;

const asNumber = (value: unknown): number | null =>
  typeof value === 'number' && Number.isFinite(value) ? value : null;

function extractId(value: unknown): string | null {
  const str = asString(value);
  if (str) return str;
  const obj = asObject(value);
  return obj ? asString(obj.id) : null;
}

function normalizeStripeStatus(raw: unknown): StripeSubscriptionStatus {
  switch (raw) {
    case 'active':
    case 'trialing':
      return 'active';
    case 'past_due':
      return 'past_due';
    case 'unpaid':
      return 'unpaid';
    case 'incomplete':
      return 'incomplete';
    default:
      return 'canceled';
  }
}

async function resolvePersonId(
  db: D1Database,
  existingPersonId: string | null,
  candidatePersonId: string | null,
  customerId: string | null,
): Promise<string | null> {
  if (existingPersonId) return existingPersonId;
  if (candidatePersonId) {
    const found = await db
      .prepare('SELECT id FROM people WHERE id=?')
      .bind(candidatePersonId)
      .first<{ id: string }>();
    if (found) return found.id;
  }
  if (customerId) {
    const found = await db
      .prepare('SELECT id FROM people WHERE stripe_customer_id=?')
      .bind(customerId)
      .first<{ id: string }>();
    if (found) return found.id;
  }
  return null;
}

async function linkCustomerToPerson(
  db: D1Database,
  personId: string | null,
  customerId: string | null,
): Promise<void> {
  if (!personId || !customerId) return;
  await db
    .prepare('UPDATE people SET stripe_customer_id=coalesce(stripe_customer_id,?) WHERE id=?')
    .bind(customerId, personId)
    .run();
}

function extractSubscriptionDetails(sub: JsonObject) {
  const items = asObject(sub.items);
  const firstItem = Array.isArray(items?.data) ? asObject(items.data[0]) : null;
  const price = asObject(firstItem?.price) ?? asObject(sub.plan);
  const priceId = asString(price?.id);
  const periodEndSec = asNumber(sub.current_period_end) ?? asNumber(firstItem?.current_period_end);
  const metadata = asObject(sub.metadata);
  return {
    id: asString(sub.id),
    customerId: extractId(sub.customer),
    priceId,
    periodEndMs: periodEndSec !== null ? periodEndSec * 1000 : null,
    cancelAtPeriodEnd: sub.cancel_at_period_end === true ? 1 : 0,
    metadataPersonId: asString(metadata?.person_id),
    metadataPlanKey: asString(metadata?.plan_key),
    rawStatus: sub.status,
  };
}

async function upsertSubscriptionObject(
  db: D1Database,
  env: Partial<StripePriceEnv>,
  subObj: JsonObject,
  now: number,
  forcedStatus?: StripeSubscriptionStatus,
): Promise<void> {
  const details = extractSubscriptionDetails(subObj);
  if (!details.id || !details.customerId) return;

  const existing = await db
    .prepare('SELECT * FROM stripe_subscriptions WHERE id=?')
    .bind(details.id)
    .first<StripeSubscriptionRow>();

  const spec =
    (details.priceId ? planForPriceId(env, details.priceId) : null) ??
    planByKey(details.metadataPlanKey) ??
    planByKey(existing?.plan_key);
  if (!spec) return;

  const personId = await resolvePersonId(
    db,
    existing?.person_id ?? null,
    details.metadataPersonId,
    details.customerId,
  );
  await linkCustomerToPerson(db, personId, details.customerId);

  const status = forcedStatus ?? normalizeStripeStatus(details.rawStatus);
  const priceId = details.priceId ?? existing?.price_id ?? spec.planKey;
  const periodEnd = details.periodEndMs ?? existing?.current_period_end ?? null;

  await db
    .prepare(
      `INSERT INTO stripe_subscriptions(
        id, person_id, customer_id, price_id, plan_key, tier,
        max_concurrent_streams, max_teams, status, current_period_end,
        cancel_at_period_end, updated_at
      ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET
        person_id=coalesce(excluded.person_id, stripe_subscriptions.person_id),
        customer_id=excluded.customer_id,
        price_id=excluded.price_id,
        plan_key=excluded.plan_key,
        tier=excluded.tier,
        max_concurrent_streams=excluded.max_concurrent_streams,
        max_teams=excluded.max_teams,
        status=excluded.status,
        current_period_end=coalesce(excluded.current_period_end, stripe_subscriptions.current_period_end),
        cancel_at_period_end=excluded.cancel_at_period_end,
        updated_at=excluded.updated_at`,
    )
    .bind(
      details.id,
      personId,
      details.customerId,
      priceId,
      spec.planKey,
      spec.tier,
      spec.maxConcurrentStreams,
      spec.maxTeams,
      status,
      periodEnd,
      details.cancelAtPeriodEnd,
      now,
    )
    .run();
}

function invoiceSubscriptionId(obj: JsonObject): string | null {
  const direct = extractId(obj.subscription);
  if (direct) return direct;
  const parent = asObject(obj.parent);
  const subDetails = asObject(parent?.subscription_details);
  return extractId(subDetails?.subscription);
}

/** Applies a verified Stripe webhook event to `people` and `stripe_subscriptions`. */
export async function applyStripeWebhookEvent(
  db: D1Database,
  env: Partial<StripePriceEnv>,
  event: StripeWebhookEvent,
  now: number,
): Promise<void> {
  const obj = event.data.object;

  if (event.type === 'checkout.session.completed') {
    const customerId = extractId(obj.customer);
    const metadata = asObject(obj.metadata);
    const candidatePersonId = asString(metadata?.person_id) ?? asString(obj.client_reference_id);
    const personId = await resolvePersonId(db, null, candidatePersonId, customerId);
    if (personId && customerId) {
      await db
        .prepare('UPDATE people SET stripe_customer_id=? WHERE id=?')
        .bind(customerId, personId)
        .run();
    }
    const expandedSub = asObject(obj.subscription);
    if (expandedSub) {
      const mergedSub: JsonObject = {
        ...expandedSub,
        metadata: {
          ...(asObject(expandedSub.metadata) ?? {}),
          ...(personId ? { person_id: personId } : {}),
          ...(asString(metadata?.plan_key) ? { plan_key: metadata!.plan_key } : {}),
        },
      };
      await upsertSubscriptionObject(db, env, mergedSub, now);
      return;
    }
    const subId = asString(obj.subscription);
    if (subId && customerId) {
      const existing = await db
        .prepare('SELECT id, person_id FROM stripe_subscriptions WHERE id=?')
        .bind(subId)
        .first<{ id: string; person_id: string | null }>();
      if (existing) {
        if (personId && !existing.person_id) {
          await db
            .prepare('UPDATE stripe_subscriptions SET person_id=?, updated_at=? WHERE id=?')
            .bind(personId, now, subId)
            .run();
        }
        return;
      }
      const spec =
        (asString(metadata?.price_id) ? planForPriceId(env, metadata!.price_id as string) : null) ??
        planByKey(asString(metadata?.plan_key));
      if (spec) {
        const status: StripeSubscriptionStatus =
          obj.payment_status === 'paid' || obj.status === 'complete' ? 'active' : 'incomplete';
        const priceId =
          asString(metadata?.price_id) ?? priceIdForPlan(env, spec.planKey) ?? spec.planKey;
        await db
          .prepare(
            `INSERT INTO stripe_subscriptions(
              id, person_id, customer_id, price_id, plan_key, tier,
              max_concurrent_streams, max_teams, status, current_period_end,
              cancel_at_period_end, updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?,0,?)
            ON CONFLICT(id) DO UPDATE SET
              person_id=coalesce(excluded.person_id, stripe_subscriptions.person_id),
              updated_at=excluded.updated_at`,
          )
          .bind(
            subId,
            personId,
            customerId,
            priceId,
            spec.planKey,
            spec.tier,
            spec.maxConcurrentStreams,
            spec.maxTeams,
            status,
            null,
            now,
          )
          .run();
      }
    }
    return;
  }

  if (
    event.type === 'customer.subscription.created' ||
    event.type === 'customer.subscription.updated'
  ) {
    await upsertSubscriptionObject(db, env, obj, now);
    return;
  }

  if (event.type === 'customer.subscription.deleted') {
    await upsertSubscriptionObject(db, env, obj, now, 'canceled');
    return;
  }

  if (event.type === 'invoice.payment_failed') {
    const subId = invoiceSubscriptionId(obj);
    if (!subId) return;
    await db
      .prepare("UPDATE stripe_subscriptions SET status='past_due', updated_at=? WHERE id=?")
      .bind(now, subId)
      .run();
    return;
  }

  if (event.type === 'invoice.paid') {
    const subId = invoiceSubscriptionId(obj);
    if (!subId) return;
    const lines = asObject(obj.lines);
    const firstLine = Array.isArray(lines?.data) ? asObject(lines.data[0]) : null;
    const period = asObject(firstLine?.period);
    const periodEndSec = asNumber(period?.end);
    if (periodEndSec !== null) {
      const periodEndMs = periodEndSec * 1000;
      await db
        .prepare(
          `UPDATE stripe_subscriptions
          SET status='active',
            current_period_end=CASE
              WHEN current_period_end IS NULL OR current_period_end<?1 THEN ?1
              ELSE current_period_end
            END,
            updated_at=?2
          WHERE id=?3`,
        )
        .bind(periodEndMs, now, subId)
        .run();
    } else {
      await db
        .prepare("UPDATE stripe_subscriptions SET status='active', updated_at=? WHERE id=?")
        .bind(now, subId)
        .run();
    }
  }
}
