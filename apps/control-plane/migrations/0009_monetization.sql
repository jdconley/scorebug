-- App Store StoreKit 2 subscriptions, keyed by Apple's originalTransactionId.
-- Deleting a person unlinks their subscriptions (person_id -> NULL) so transaction
-- history and App Store notifications remain intact while preventing account hijacking.
CREATE TABLE subscriptions(
  original_transaction_id TEXT PRIMARY KEY,
  person_id TEXT REFERENCES people(id) ON DELETE SET NULL,
  product_id TEXT NOT NULL,
  environment TEXT NOT NULL CHECK(environment IN ('Production','Sandbox')),
  status TEXT NOT NULL CHECK(status IN ('active','grace','billing_retry','expired','revoked')),
  expires_at INTEGER,
  auto_renew INTEGER NOT NULL DEFAULT 1,
  revoked_at INTEGER,
  last_transaction_id TEXT NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE INDEX subscriptions_person ON subscriptions(person_id);

-- Admin complimentary Pro access (epoch ms), one-time free trial stream marker, and rolling active-team tracking.
ALTER TABLE teams ADD COLUMN comp_until INTEGER;
ALTER TABLE teams ADD COLUMN trial_used_at INTEGER;
ALTER TABLE teams ADD COLUMN last_streamed_at INTEGER;

-- User-level comp, custom stream/team limits, and Stripe customer linkage.
ALTER TABLE people ADD COLUMN comp_until INTEGER;
ALTER TABLE people ADD COLUMN max_concurrent_streams INTEGER;
ALTER TABLE people ADD COLUMN max_teams INTEGER;
ALTER TABLE people ADD COLUMN stripe_customer_id TEXT;

-- Stripe web subscriptions (personal and multi-court Club Packs).
-- Deleting a person unlinks their subscriptions (person_id -> NULL).
CREATE TABLE stripe_subscriptions(
  id TEXT PRIMARY KEY,
  person_id TEXT REFERENCES people(id) ON DELETE SET NULL,
  customer_id TEXT NOT NULL,
  price_id TEXT NOT NULL,
  plan_key TEXT NOT NULL,
  tier TEXT NOT NULL CHECK(tier IN ('hd','pro')),
  max_concurrent_streams INTEGER NOT NULL DEFAULT 1,
  max_teams INTEGER NOT NULL DEFAULT 3,
  status TEXT NOT NULL CHECK(status IN ('active','past_due','canceled','incomplete','unpaid')),
  current_period_end INTEGER,
  cancel_at_period_end INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL
);
CREATE INDEX stripe_subscriptions_person ON stripe_subscriptions(person_id);
CREATE INDEX stripe_subscriptions_customer ON stripe_subscriptions(customer_id);
