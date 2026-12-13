/** Supported streaming video profiles. */
export const VIDEO_PROFILES = ['720p30', '1080p30'] as const;
export type VideoProfileName = (typeof VIDEO_PROFILES)[number];

/** Team streaming plan tier. */
export type PlanTier = 'free' | 'trial' | 'hd' | 'pro';

/** StoreKit 2 auto-renewable subscription product IDs. */
export const SubscriptionProducts = {
  hdMonthly: 'live.scorebug.app.team.hd.monthly',
  hdYearly: 'live.scorebug.app.team.hd.yearly',
  proMonthly: 'live.scorebug.app.team.pro.monthly',
  proYearly: 'live.scorebug.app.team.pro.yearly',
} as const;

export type SubscriptionProductId =
  (typeof SubscriptionProducts)[keyof typeof SubscriptionProducts];

export type SubscriptionStatus = 'active' | 'grace' | 'billing_retry' | 'expired' | 'revoked';

/** A person's subscription or complimentary entitlement (Apple, Stripe, or admin comp). */
export type EntitlementView = {
  active: boolean;
  tier: 'free' | 'hd' | 'pro';
  status: SubscriptionStatus | null;
  productId: string | null;
  expiresAt: string | null;
  willRenew: boolean;
  autoRenew: boolean;
  source: 'apple' | 'stripe' | 'comp' | null;
  maxVideoProfile: VideoProfileName | null;
  maxConcurrentStreams?: number | null;
  maxTeams?: number | null;
  planKey?: string | null;
};

/** A team's effective streaming plan (from an owner's subscription, admin comp, or free trial). */
export type TeamPlanView = {
  tier: PlanTier;
  source: 'subscription' | 'comp' | 'trial' | 'free';
  maxVideoProfile: VideoProfileName | null;
  canStream: boolean;
  trialAvailable: boolean;
  compUntil: string | null;
  expiresAt: string | null;
  maxConcurrentStreams?: number | null;
  maxTeams?: number | null;
  planKey?: string | null;
};
