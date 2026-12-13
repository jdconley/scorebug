import {
  SubscriptionProducts,
  type EntitlementView,
  type PlanTier,
  type SubscriptionStatus,
  type TeamPlanView,
  type VideoProfileName,
} from '@scorebug/protocol';
import { SLOT_STALE_MS } from './channels.js';
import type { Env } from './env.js';
import type { ContainerInstance } from './media-adapters.js';
import type { StoreKitNotification, StoreKitTransaction } from './storekit.js';

/** Free trial streams are capped at 6 hours instead of the 14-hour paid cap. */
export const TRIAL_MAX_STREAM_MS = 6 * 60 * 60 * 1000;
/** Default multi-team guardrails for personal Apple/Stripe plans. */
export const PERSONAL_MAX_CONCURRENT_STREAMS = 1;
export const PERSONAL_MAX_TEAMS = 3;
/** Default generous limits for admin-comped accounts and teams. */
export const COMP_DEFAULT_MAX_CONCURRENT_STREAMS = 10;
export const COMP_DEFAULT_MAX_TEAMS = 100;
/** Rolling window for counting distinct active teams covered by one subscriber. */
export const ACTIVE_TEAM_WINDOW_MS = 90 * 24 * 60 * 60 * 1000;

export type PlanKey =
  | 'hd_monthly'
  | 'hd_yearly'
  | 'pro_monthly'
  | 'pro_yearly'
  | 'club_hd_5'
  | 'club_pro_5'
  | 'club_pro_10';

export type PlanSpec = {
  planKey: PlanKey;
  tier: 'hd' | 'pro';
  maxConcurrentStreams: number;
  maxTeams: number;
  interval: 'month' | 'year';
  label: string;
  priceLabel: string;
};

export const PLAN_SPECS: Record<PlanKey, PlanSpec> = {
  hd_monthly: {
    planKey: 'hd_monthly',
    tier: 'hd',
    maxConcurrentStreams: PERSONAL_MAX_CONCURRENT_STREAMS,
    maxTeams: PERSONAL_MAX_TEAMS,
    interval: 'month',
    label: 'Team HD Monthly',
    priceLabel: '$9.99/mo',
  },
  hd_yearly: {
    planKey: 'hd_yearly',
    tier: 'hd',
    maxConcurrentStreams: PERSONAL_MAX_CONCURRENT_STREAMS,
    maxTeams: PERSONAL_MAX_TEAMS,
    interval: 'year',
    label: 'Team HD Yearly',
    priceLabel: '$69.99/yr',
  },
  pro_monthly: {
    planKey: 'pro_monthly',
    tier: 'pro',
    maxConcurrentStreams: PERSONAL_MAX_CONCURRENT_STREAMS,
    maxTeams: PERSONAL_MAX_TEAMS,
    interval: 'month',
    label: 'Team Pro Monthly',
    priceLabel: '$19.99/mo',
  },
  pro_yearly: {
    planKey: 'pro_yearly',
    tier: 'pro',
    maxConcurrentStreams: PERSONAL_MAX_CONCURRENT_STREAMS,
    maxTeams: PERSONAL_MAX_TEAMS,
    interval: 'year',
    label: 'Team Pro Yearly',
    priceLabel: '$129.99/yr',
  },
  club_hd_5: {
    planKey: 'club_hd_5',
    tier: 'hd',
    maxConcurrentStreams: 5,
    maxTeams: 10,
    interval: 'year',
    label: 'Club 5 HD',
    priceLabel: '$299/yr',
  },
  club_pro_5: {
    planKey: 'club_pro_5',
    tier: 'pro',
    maxConcurrentStreams: 5,
    maxTeams: 10,
    interval: 'year',
    label: 'Club 5 Pro',
    priceLabel: '$499/yr',
  },
  club_pro_10: {
    planKey: 'club_pro_10',
    tier: 'pro',
    maxConcurrentStreams: 10,
    maxTeams: 100,
    interval: 'year',
    label: 'Club 10 Pro',
    priceLabel: '$899/yr',
  },
};

export function planByKey(key: string | null | undefined): PlanSpec | null {
  if (!key || !(key in PLAN_SPECS)) return null;
  return PLAN_SPECS[key as PlanKey];
}

/** Container instance sizing per video profile (easy to tune if benchmarks favor standard-2). */
export function containerInstanceForProfile(profile: VideoProfileName): ContainerInstance {
  return profile === '720p30' ? 'standard-3' : 'standard-4';
}

export function defaultVideoProfile(env: Pick<Env, 'VIDEO_PROFILE'>): VideoProfileName {
  return env.VIDEO_PROFILE === '720p30' ? '720p30' : '1080p30';
}

export function isBillingEnforced(env: Pick<Env, 'BILLING_ENFORCED'>): boolean {
  return env.BILLING_ENFORCED === 'true';
}

const PRODUCT_TIERS: Record<string, 'hd' | 'pro'> = {
  [SubscriptionProducts.hdMonthly]: 'hd',
  [SubscriptionProducts.hdYearly]: 'hd',
  [SubscriptionProducts.proMonthly]: 'pro',
  [SubscriptionProducts.proYearly]: 'pro',
};

const PRODUCT_PLAN_KEYS: Record<string, PlanKey> = {
  [SubscriptionProducts.hdMonthly]: 'hd_monthly',
  [SubscriptionProducts.hdYearly]: 'hd_yearly',
  [SubscriptionProducts.proMonthly]: 'pro_monthly',
  [SubscriptionProducts.proYearly]: 'pro_yearly',
};

export function productTier(productId: string): 'hd' | 'pro' | null {
  return PRODUCT_TIERS[productId] ?? null;
}

export function productPlanKey(productId: string): PlanKey | null {
  return PRODUCT_PLAN_KEYS[productId] ?? null;
}

export function maxProfileForTier(tier: PlanTier): VideoProfileName | null {
  if (tier === 'pro') return '1080p30';
  if (tier === 'hd' || tier === 'trial') return '720p30';
  return null;
}

export type SubscriptionRow = {
  original_transaction_id: string;
  person_id: string | null;
  product_id: string;
  environment: 'Production' | 'Sandbox';
  status: SubscriptionStatus;
  expires_at: number | null;
  auto_renew: number;
  revoked_at: number | null;
  last_transaction_id: string;
  updated_at: number;
};

export type StripeSubscriptionStatus = 'active' | 'past_due' | 'canceled' | 'incomplete' | 'unpaid';

export type StripeSubscriptionRow = {
  id: string;
  person_id: string | null;
  customer_id: string;
  price_id: string;
  plan_key: string;
  tier: 'hd' | 'pro';
  max_concurrent_streams: number;
  max_teams: number;
  status: StripeSubscriptionStatus;
  current_period_end: number | null;
  cancel_at_period_end: number;
  updated_at: number;
};

export type PersonBillingFields = {
  comp_until: number | null;
  max_concurrent_streams: number | null;
  max_teams: number | null;
};

const iso = (ms: number | null) => (ms === null ? null : new Date(ms).toISOString());

export function effectiveStatus(row: SubscriptionRow, now: number): SubscriptionStatus {
  if (row.status === 'revoked' || row.revoked_at !== null) return 'revoked';
  if (row.status === 'expired') return 'expired';
  if (row.status === 'billing_retry') return 'billing_retry';
  if (
    (row.status === 'active' || row.status === 'grace') &&
    row.expires_at !== null &&
    row.expires_at <= now
  )
    return 'expired';
  return row.status;
}

export function isGrantingAccess(row: SubscriptionRow, now: number): boolean {
  const status = effectiveStatus(row, now);
  return status === 'active' || status === 'grace';
}

export function isStripeGrantingAccess(row: StripeSubscriptionRow, now: number): boolean {
  if (row.status !== 'active' && row.status !== 'past_due') return false;
  return row.current_period_end === null || row.current_period_end > now;
}

export function stripeEffectiveStatus(row: StripeSubscriptionRow, now: number): SubscriptionStatus {
  if (row.status === 'canceled' || row.status === 'incomplete') return 'expired';
  if (row.status === 'unpaid') return 'billing_retry';
  if (row.current_period_end !== null && row.current_period_end <= now)
    return row.status === 'past_due' ? 'billing_retry' : 'expired';
  return row.status === 'past_due' ? 'grace' : 'active';
}

const TIER_RANK: Record<'hd' | 'pro', number> = { hd: 1, pro: 2 };

type ActiveGrant = {
  tier: 'hd' | 'pro';
  source: 'apple' | 'stripe' | 'comp';
  status: SubscriptionStatus;
  productId: string | null;
  planKey: string | null;
  expiresAt: number | null;
  willRenew: boolean;
  autoRenew: boolean;
  maxConcurrentStreams: number;
  maxTeams: number;
  updatedAt: number;
};

function compareGrants(a: ActiveGrant, b: ActiveGrant): number {
  const tierDiff = TIER_RANK[b.tier] - TIER_RANK[a.tier];
  if (tierDiff !== 0) return tierDiff;
  if (b.maxConcurrentStreams !== a.maxConcurrentStreams)
    return b.maxConcurrentStreams - a.maxConcurrentStreams;
  if (b.maxTeams !== a.maxTeams) return b.maxTeams - a.maxTeams;
  const aExp = a.expiresAt ?? Number.MAX_SAFE_INTEGER;
  const bExp = b.expiresAt ?? Number.MAX_SAFE_INTEGER;
  if (bExp !== aExp) return bExp - aExp;
  return b.updatedAt - a.updatedAt;
}

export function entitlementFromSources(
  person: PersonBillingFields | null,
  appleRows: SubscriptionRow[],
  stripeRows: StripeSubscriptionRow[],
  now: number,
): EntitlementView {
  const grants: ActiveGrant[] = [];

  if (person?.comp_until != null && person.comp_until > now) {
    grants.push({
      tier: 'pro',
      source: 'comp',
      status: 'active',
      productId: null,
      planKey: 'comp',
      expiresAt: person.comp_until,
      willRenew: false,
      autoRenew: false,
      maxConcurrentStreams: person.max_concurrent_streams ?? COMP_DEFAULT_MAX_CONCURRENT_STREAMS,
      maxTeams: person.max_teams ?? COMP_DEFAULT_MAX_TEAMS,
      updatedAt: person.comp_until,
    });
  }

  const knownApple = appleRows.filter((row) => productTier(row.product_id) !== null);
  for (const row of knownApple) {
    if (!isGrantingAccess(row, now)) continue;
    const renewing = row.auto_renew === 1;
    grants.push({
      tier: productTier(row.product_id)!,
      source: 'apple',
      status: effectiveStatus(row, now),
      productId: row.product_id,
      planKey: productPlanKey(row.product_id),
      expiresAt: row.expires_at,
      willRenew: renewing,
      autoRenew: renewing,
      maxConcurrentStreams: PERSONAL_MAX_CONCURRENT_STREAMS,
      maxTeams: PERSONAL_MAX_TEAMS,
      updatedAt: row.updated_at,
    });
  }

  for (const row of stripeRows) {
    if (!isStripeGrantingAccess(row, now)) continue;
    const renewing = row.status === 'active' && row.cancel_at_period_end === 0;
    grants.push({
      tier: row.tier,
      source: 'stripe',
      status: stripeEffectiveStatus(row, now),
      productId: row.price_id,
      planKey: row.plan_key,
      expiresAt: row.current_period_end,
      willRenew: renewing,
      autoRenew: renewing,
      maxConcurrentStreams: row.max_concurrent_streams,
      maxTeams: row.max_teams,
      updatedAt: row.updated_at,
    });
  }

  if (grants.length > 0) {
    grants.sort(compareGrants);
    const best = grants[0]!;
    const maxConcurrentStreams = Math.max(
      ...grants.map((g) => g.maxConcurrentStreams),
      person?.max_concurrent_streams ?? 0,
    );
    const maxTeams = Math.max(...grants.map((g) => g.maxTeams), person?.max_teams ?? 0);
    return {
      active: true,
      tier: best.tier,
      status: best.status,
      productId: best.productId,
      expiresAt: iso(best.expiresAt),
      willRenew: best.willRenew,
      autoRenew: best.autoRenew,
      source: best.source,
      maxVideoProfile: maxProfileForTier(best.tier),
      maxConcurrentStreams,
      maxTeams,
      planKey: best.planKey,
    };
  }

  const inactive: {
    status: SubscriptionStatus;
    productId: string | null;
    expiresAt: number | null;
    updatedAt: number;
  }[] = [
    ...knownApple.map((row) => ({
      status: effectiveStatus(row, now),
      productId: row.product_id,
      expiresAt: row.expires_at,
      updatedAt: row.updated_at,
    })),
    ...stripeRows.map((row) => ({
      status: stripeEffectiveStatus(row, now),
      productId: row.price_id,
      expiresAt: row.current_period_end,
      updatedAt: row.updated_at,
    })),
  ];

  if (inactive.length > 0) {
    inactive.sort((a, b) => b.updatedAt - a.updatedAt);
    const latest = inactive[0]!;
    return {
      active: false,
      tier: 'free',
      status: latest.status,
      productId: latest.productId,
      expiresAt: iso(latest.expiresAt),
      willRenew: false,
      autoRenew: false,
      source: null,
      maxVideoProfile: null,
    };
  }

  return {
    active: false,
    tier: 'free',
    status: null,
    productId: null,
    expiresAt: null,
    willRenew: false,
    autoRenew: false,
    source: null,
    maxVideoProfile: null,
  };
}

export function entitlementFromRows(rows: SubscriptionRow[], now: number): EntitlementView {
  return entitlementFromSources(null, rows, [], now);
}

export async function personEntitlement(
  db: D1Database,
  personId: string,
  now: number,
): Promise<EntitlementView> {
  const [personRow, appleSubs, stripeSubs] = await Promise.all([
    db
      .prepare('SELECT comp_until, max_concurrent_streams, max_teams FROM people WHERE id=?')
      .bind(personId)
      .first<PersonBillingFields>(),
    db
      .prepare('SELECT * FROM subscriptions WHERE person_id=?')
      .bind(personId)
      .all<SubscriptionRow>(),
    db
      .prepare('SELECT * FROM stripe_subscriptions WHERE person_id=?')
      .bind(personId)
      .all<StripeSubscriptionRow>(),
  ]);
  return entitlementFromSources(personRow ?? null, appleSubs.results, stripeSubs.results, now);
}

export type ResolvedTeamPlan = {
  plan: TeamPlanView;
  /** The owner whose entitlement covers this team, when covered by an owner comp or subscription. */
  coveringOwnerId: string | null;
};

/**
 * Resolves a team's effective plan and covering owner:
 * 1. Active `teams.comp_until > now` (source `'comp'`, tier `'pro'`, no subscriber cap).
 * 2. Team owners' active entitlements (user comp, Apple, or Stripe) — picks best covering owner.
 * 3. Free trial (`teams.trial_used_at === null`).
 * 4. Otherwise `'free'`.
 */
export async function resolveTeamPlanAccess(
  db: D1Database,
  teamId: string,
  now: number,
  enforced: boolean,
): Promise<ResolvedTeamPlan> {
  const [teamRow, ownerRows, appleSubs, stripeSubs] = await Promise.all([
    db
      .prepare('SELECT comp_until, trial_used_at FROM teams WHERE id=?')
      .bind(teamId)
      .first<{ comp_until: number | null; trial_used_at: number | null }>(),
    db
      .prepare(
        `SELECT p.id, p.comp_until, p.max_concurrent_streams, p.max_teams
        FROM memberships m JOIN people p ON p.id=m.person_id
        WHERE m.team_id=? AND m.role='owner'`,
      )
      .bind(teamId)
      .all<PersonBillingFields & { id: string }>(),
    db
      .prepare(
        `SELECT s.* FROM subscriptions s
        JOIN memberships m ON m.person_id=s.person_id
        WHERE m.team_id=? AND m.role='owner'`,
      )
      .bind(teamId)
      .all<SubscriptionRow>(),
    db
      .prepare(
        `SELECT s.* FROM stripe_subscriptions s
        JOIN memberships m ON m.person_id=s.person_id
        WHERE m.team_id=? AND m.role='owner'`,
      )
      .bind(teamId)
      .all<StripeSubscriptionRow>(),
  ]);

  const compUntilMs = teamRow?.comp_until ?? null;
  const compActive = compUntilMs !== null && compUntilMs > now;
  const trialAvailable = (teamRow?.trial_used_at ?? null) === null;

  if (compActive) {
    return {
      coveringOwnerId: null,
      plan: {
        tier: 'pro',
        source: 'comp',
        maxVideoProfile: '1080p30',
        canStream: true,
        trialAvailable,
        compUntil: iso(compUntilMs),
        expiresAt: iso(compUntilMs),
        maxConcurrentStreams: COMP_DEFAULT_MAX_CONCURRENT_STREAMS,
        maxTeams: COMP_DEFAULT_MAX_TEAMS,
        planKey: 'comp',
      },
    };
  }

  const appleByOwner = new Map<string, SubscriptionRow[]>();
  for (const row of appleSubs.results) {
    if (!row.person_id) continue;
    const list = appleByOwner.get(row.person_id) ?? [];
    list.push(row);
    appleByOwner.set(row.person_id, list);
  }
  const stripeByOwner = new Map<string, StripeSubscriptionRow[]>();
  for (const row of stripeSubs.results) {
    if (!row.person_id) continue;
    const list = stripeByOwner.get(row.person_id) ?? [];
    list.push(row);
    stripeByOwner.set(row.person_id, list);
  }

  const ownerEntitlements = ownerRows.results.map((owner) => ({
    ownerId: owner.id,
    entitlement: entitlementFromSources(
      owner,
      appleByOwner.get(owner.id) ?? [],
      stripeByOwner.get(owner.id) ?? [],
      now,
    ),
  }));

  const activeOwners = ownerEntitlements.filter(
    (entry): entry is { ownerId: string; entitlement: EntitlementView & { tier: 'hd' | 'pro' } } =>
      entry.entitlement.active &&
      (entry.entitlement.tier === 'hd' || entry.entitlement.tier === 'pro'),
  );

  if (activeOwners.length > 0) {
    activeOwners.sort((a, b) => {
      const tierDiff = TIER_RANK[b.entitlement.tier] - TIER_RANK[a.entitlement.tier];
      if (tierDiff !== 0) return tierDiff;
      const streamDiff =
        (b.entitlement.maxConcurrentStreams ?? PERSONAL_MAX_CONCURRENT_STREAMS) -
        (a.entitlement.maxConcurrentStreams ?? PERSONAL_MAX_CONCURRENT_STREAMS);
      if (streamDiff !== 0) return streamDiff;
      const teamDiff =
        (b.entitlement.maxTeams ?? PERSONAL_MAX_TEAMS) -
        (a.entitlement.maxTeams ?? PERSONAL_MAX_TEAMS);
      if (teamDiff !== 0) return teamDiff;
      const aExp = a.entitlement.expiresAt
        ? Date.parse(a.entitlement.expiresAt)
        : Number.MAX_SAFE_INTEGER;
      const bExp = b.entitlement.expiresAt
        ? Date.parse(b.entitlement.expiresAt)
        : Number.MAX_SAFE_INTEGER;
      return bExp - aExp;
    });
    const best = activeOwners[0]!;
    if (best.entitlement.source === 'comp') {
      return {
        coveringOwnerId: best.ownerId,
        plan: {
          tier: 'pro',
          source: 'comp',
          maxVideoProfile: '1080p30',
          canStream: true,
          trialAvailable,
          compUntil: best.entitlement.expiresAt,
          expiresAt: best.entitlement.expiresAt,
          maxConcurrentStreams:
            best.entitlement.maxConcurrentStreams ?? COMP_DEFAULT_MAX_CONCURRENT_STREAMS,
          maxTeams: best.entitlement.maxTeams ?? COMP_DEFAULT_MAX_TEAMS,
          planKey: 'comp',
        },
      };
    }
    return {
      coveringOwnerId: best.ownerId,
      plan: {
        tier: best.entitlement.tier,
        source: 'subscription',
        maxVideoProfile: maxProfileForTier(best.entitlement.tier),
        canStream: true,
        trialAvailable,
        compUntil: null,
        expiresAt: best.entitlement.expiresAt,
        maxConcurrentStreams:
          best.entitlement.maxConcurrentStreams ?? PERSONAL_MAX_CONCURRENT_STREAMS,
        maxTeams: best.entitlement.maxTeams ?? PERSONAL_MAX_TEAMS,
        planKey: best.entitlement.planKey ?? null,
      },
    };
  }

  if (trialAvailable) {
    return {
      coveringOwnerId: null,
      plan: {
        tier: 'trial',
        source: 'trial',
        maxVideoProfile: '720p30',
        canStream: true,
        trialAvailable: true,
        compUntil: null,
        expiresAt: null,
      },
    };
  }

  const latestExpired =
    ownerEntitlements
      .map((entry) => entry.entitlement.expiresAt)
      .filter((value): value is string => value !== null)
      .sort()
      .at(-1) ?? null;

  return {
    coveringOwnerId: null,
    plan: {
      tier: 'free',
      source: 'free',
      maxVideoProfile: null,
      canStream: !enforced,
      trialAvailable: false,
      compUntil: null,
      expiresAt: latestExpired,
    },
  };
}

/** Resolves a team's effective plan from its owners' entitlements, admin comp, and trial status. */
export async function resolveTeamPlan(
  db: D1Database,
  teamId: string,
  now: number,
  enforced: boolean,
): Promise<TeamPlanView> {
  return (await resolveTeamPlanAccess(db, teamId, now, enforced)).plan;
}

/**
 * Checks subscriber-level concurrent stream cap and 90-day active team cap for `coveringOwnerId`.
 * Teams with their own active `teams.comp_until > now` do not count toward the subscriber's caps.
 */
export async function checkSubscriberLimits(
  db: D1Database,
  coveringOwnerId: string,
  teamId: string,
  maxConcurrentStreams: number,
  maxTeams: number,
  now: number,
): Promise<'stream_limit_reached' | 'team_limit_reached' | null> {
  const [liveOther, activeOtherTeams] = await Promise.all([
    db
      .prepare(
        `SELECT COUNT(DISTINCT ls.team_id) AS n
        FROM live_slots ls
        JOIN memberships m ON m.team_id=ls.team_id AND m.person_id=?1 AND m.role='owner'
        JOIN teams t ON t.id=ls.team_id
        WHERE ls.team_id<>?2
          AND ls.renewed_at>?3
          AND (t.comp_until IS NULL OR t.comp_until<=?4)`,
      )
      .bind(coveringOwnerId, teamId, now - SLOT_STALE_MS, now)
      .first<{ n: number }>(),
    db
      .prepare(
        `SELECT COUNT(*) AS n
        FROM teams t
        JOIN memberships m ON m.team_id=t.id AND m.person_id=?1 AND m.role='owner'
        WHERE t.id<>?2
          AND t.last_streamed_at IS NOT NULL
          AND t.last_streamed_at>?3
          AND (t.comp_until IS NULL OR t.comp_until<=?4)`,
      )
      .bind(coveringOwnerId, teamId, now - ACTIVE_TEAM_WINDOW_MS, now)
      .first<{ n: number }>(),
  ]);

  if ((liveOther?.n ?? 0) >= maxConcurrentStreams) return 'stream_limit_reached';
  if ((activeOtherTeams?.n ?? 0) >= maxTeams) return 'team_limit_reached';
  return null;
}

/**
 * Upserts a client-synced StoreKit 2 transaction for `personId`.
 * Refuses to hijack an `original_transaction_id` currently owned by another active account.
 */
export async function syncSignedTransaction(
  db: D1Database,
  personId: string,
  tx: StoreKitTransaction,
  now: number,
): Promise<'ok' | 'ignored' | 'in_use'> {
  if (productTier(tx.productId) === null) return 'ignored';

  const existing = await db
    .prepare('SELECT * FROM subscriptions WHERE original_transaction_id=?')
    .bind(tx.originalTransactionId)
    .first<SubscriptionRow>();

  if (existing && existing.person_id !== null && existing.person_id !== personId) return 'in_use';

  let status: SubscriptionStatus;
  let expiresAt: number | null = tx.expiresDate ?? null;
  let autoRenew = 1;
  let revokedAt: number | null = null;

  if (tx.revocationDate !== undefined) {
    status = 'revoked';
    revokedAt = tx.revocationDate;
    autoRenew = 0;
  } else if (
    existing &&
    existing.status === 'revoked' &&
    existing.last_transaction_id === tx.transactionId
  ) {
    status = 'revoked';
    revokedAt = existing.revoked_at;
    autoRenew = 0;
    expiresAt = existing.expires_at;
  } else if (
    existing &&
    existing.status === 'grace' &&
    existing.last_transaction_id === tx.transactionId &&
    existing.expires_at !== null &&
    existing.expires_at > now
  ) {
    status = 'grace';
    autoRenew = existing.auto_renew;
    expiresAt = Math.max(existing.expires_at, tx.expiresDate ?? 0);
  } else if (tx.expiresDate !== undefined && tx.expiresDate <= now) {
    status = 'expired';
    autoRenew = 0;
  } else {
    status = 'active';
    autoRenew =
      existing && existing.last_transaction_id === tx.transactionId ? existing.auto_renew : 1;
  }

  await db
    .prepare(
      `INSERT INTO subscriptions(
        original_transaction_id, person_id, product_id, environment, status,
        expires_at, auto_renew, revoked_at, last_transaction_id, updated_at
      ) VALUES(?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(original_transaction_id) DO UPDATE SET
        person_id=excluded.person_id,
        product_id=excluded.product_id,
        environment=excluded.environment,
        status=excluded.status,
        expires_at=excluded.expires_at,
        auto_renew=excluded.auto_renew,
        revoked_at=excluded.revoked_at,
        last_transaction_id=excluded.last_transaction_id,
        updated_at=excluded.updated_at`,
    )
    .bind(
      tx.originalTransactionId,
      personId,
      tx.productId,
      tx.environment,
      status,
      expiresAt,
      autoRenew,
      revokedAt,
      tx.transactionId,
      now,
    )
    .run();

  return 'ok';
}

/** Applies a verified App Store Server Notification v2 to the `subscriptions` table. */
export async function applyAppleNotification(
  db: D1Database,
  notification: StoreKitNotification,
  now: number,
): Promise<void> {
  const tx = notification.transaction;
  if (!tx || productTier(tx.productId) === null) return;

  const existing = await db
    .prepare('SELECT * FROM subscriptions WHERE original_transaction_id=?')
    .bind(tx.originalTransactionId)
    .first<SubscriptionRow>();

  let personId: string | null = existing?.person_id ?? null;
  if (!existing && tx.appAccountToken) {
    const found = await db
      .prepare('SELECT id FROM people WHERE id=?')
      .bind(tx.appAccountToken)
      .first<{ id: string }>();
    personId = found?.id ?? null;
  }

  const renewal = notification.renewalInfo;
  const type = notification.notificationType;
  const subtype = notification.subtype;

  let status: SubscriptionStatus = existing?.status ?? 'active';
  let expiresAt: number | null = tx.expiresDate ?? existing?.expires_at ?? null;
  let autoRenew: number = renewal?.autoRenewStatus ?? existing?.auto_renew ?? 1;
  let revokedAt: number | null = existing?.revoked_at ?? null;

  if (type === 'REVOKE' || type === 'REFUND' || tx.revocationDate !== undefined) {
    status = 'revoked';
    revokedAt = tx.revocationDate ?? now;
    autoRenew = 0;
  } else if (
    type === 'SUBSCRIBED' ||
    type === 'DID_RENEW' ||
    type === 'OFFER_REDEEMED' ||
    type === 'RENEWAL_EXTENDED' ||
    type === 'RENEWAL_EXTENSION' ||
    type === 'REFUND_REVERSED'
  ) {
    status = expiresAt !== null && expiresAt <= now ? 'expired' : 'active';
    revokedAt = null;
    autoRenew = renewal?.autoRenewStatus ?? 1;
  } else if (type === 'DID_CHANGE_RENEWAL_STATUS') {
    autoRenew =
      subtype === 'AUTO_RENEW_DISABLED'
        ? 0
        : subtype === 'AUTO_RENEW_ENABLED'
          ? 1
          : (renewal?.autoRenewStatus ?? existing?.auto_renew ?? 1);
    if (status !== 'revoked')
      status = expiresAt !== null && expiresAt <= now ? 'expired' : 'active';
  } else if (type === 'DID_CHANGE_RENEWAL_PREF') {
    autoRenew = renewal?.autoRenewStatus ?? existing?.auto_renew ?? 1;
    if (status !== 'revoked')
      status = expiresAt !== null && expiresAt <= now ? 'expired' : 'active';
  } else if (type === 'DID_FAIL_TO_RENEW') {
    if (subtype === 'GRACE_PERIOD') {
      status = 'grace';
      const graceEnd = Math.max(tx.expiresDate ?? 0, renewal?.gracePeriodExpiresDate ?? 0);
      expiresAt = graceEnd > 0 ? graceEnd : expiresAt;
      autoRenew = renewal?.autoRenewStatus ?? 1;
    } else {
      status = 'billing_retry';
      autoRenew = renewal?.autoRenewStatus ?? 1;
    }
    revokedAt = null;
  } else if (type === 'GRACE_PERIOD_EXPIRED') {
    status = renewal?.isInBillingRetryPeriod ? 'billing_retry' : 'expired';
    autoRenew = renewal?.autoRenewStatus ?? 0;
    revokedAt = null;
  } else if (type === 'EXPIRED') {
    status = 'expired';
    autoRenew = 0;
    revokedAt = null;
  }

  await db
    .prepare(
      `INSERT INTO subscriptions(
        original_transaction_id, person_id, product_id, environment, status,
        expires_at, auto_renew, revoked_at, last_transaction_id, updated_at
      ) VALUES(?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(original_transaction_id) DO UPDATE SET
        product_id=excluded.product_id,
        environment=excluded.environment,
        status=excluded.status,
        expires_at=excluded.expires_at,
        auto_renew=excluded.auto_renew,
        revoked_at=excluded.revoked_at,
        last_transaction_id=excluded.last_transaction_id,
        updated_at=excluded.updated_at`,
    )
    .bind(
      tx.originalTransactionId,
      personId,
      tx.productId,
      tx.environment,
      status,
      expiresAt,
      autoRenew,
      revokedAt,
      tx.transactionId,
      now,
    )
    .run();
}
