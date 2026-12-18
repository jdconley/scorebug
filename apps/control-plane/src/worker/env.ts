import type { Directory, Person } from './directory.js';
import type { AlertObject } from './alerts.js';
import type { TeamObject } from './team-object.js';

/** Bindings from wrangler.jsonc, plus the secrets set with `wrangler secret put`. */
export interface Env {
  DB: D1Database;
  /** The agent API's OAuth server storage: clients, grants and tokens (hashed). */
  OAUTH_KV: KVNamespace;
  /** Files in public/ (fonts and icons). Cloudflare serves them before the Worker runs. */
  ASSETS: Fetcher;
  TEAM: DurableObjectNamespace<TeamObject>;
  /** The one object that emails the owner about problems, and rate-limits it. */
  ALERTS: DurableObjectNamespace<AlertObject>;
  /** Sends from ALERT_FROM (alerts.ts) to verified Email Routing destinations only. */
  EMAIL: SendEmail;
  /** 20 requests / 60 s per client IP: /v1/auth/*. */
  AUTH_LIMIT: RateLimit;
  /** 10 requests / 60 s per client IP: match code redemption and team invite accept. */
  REDEEM_LIMIT: RateLimit;
  /** https://scorebug.live */
  PUBLIC_URL: string;
  /** scorebug://auth */
  APP_AUTH_REDIRECT: string;
  /** The app's App Store page. Empty until it's live: the site then says "Coming soon". */
  APP_STORE_URL: string;
  /** Comma-separated emails that may open /admin. A secret, so no address is committed. */
  ADMIN_EMAILS: string;
  /** Where owner alerts go: a verified Email Routing destination. A secret, so no address is
   * committed. Without it alerts are only logged. */
  ALERT_EMAIL?: string;
  /** `<team ID>.<bundle ID>` of the iPhone app: App Attest's app ID and, after the dot, the
   * audience of Sign in with Apple identity tokens. */
  APPLE_APP_ID: string;
  /** Optional secrets: a Sign in with Apple key (.p8 PEM) and its ID. With them, linking Apple
   * keeps a refresh token and account deletion revokes it; without them both are skipped. */
  APPLE_SIGN_IN_KEY_ID?: string;
  APPLE_SIGN_IN_KEY?: string;
  /** The Sign in with Apple Services ID for scorebug.live's web sign-in. Empty hides Apple there. */
  APPLE_WEB_SERVICES_ID: string;
  GOOGLE_CLIENT_ID: string;
  GOOGLE_CLIENT_SECRET: string;
  /** At least 32 characters: HMAC key for OAuth state, route codes and match credentials,
   * and the root of the key that encrypts YouTube tokens in D1. */
  SERVER_SECRET: string;
  /** Cloudflare account that owns the Stream live inputs (a var, not a secret). */
  CF_ACCOUNT_ID: string;
  /** Stream:Edit API token. A secret. */
  STREAM_API_TOKEN: string;
  /** Service-wide live cap: concurrent team streams across every team, to bound the bill. */
  LIVE_STREAM_CAP: string;
  /** Hold score changes this long in the team stream container (Stream intake delay). */
  SCORE_DELAY_MS: string;
  /** The team stream container's video profile: 1080p30, or 720p30 as the fallback. */
  VIDEO_PROFILE: string;
  /** When "true", enforce Team Streaming plans (trial, HD, Pro, comp) on stream start. */
  BILLING_ENFORCED?: string;
  /** Optional Stripe secrets, Portal configuration, and Price IDs for web checkout on scorebug.live. */
  STRIPE_SECRET_KEY?: string;
  STRIPE_WEBHOOK_SECRET?: string;
  STRIPE_PORTAL_CONFIGURATION_ID?: string;
  STRIPE_PRICE_HD_MONTHLY?: string;
  STRIPE_PRICE_HD_YEARLY?: string;
  STRIPE_PRICE_PRO_MONTHLY?: string;
  STRIPE_PRICE_PRO_YEARLY?: string;
  STRIPE_PRICE_CLUB_HD_5?: string;
  STRIPE_PRICE_CLUB_PRO_5?: string;
  STRIPE_PRICE_CLUB_PRO_10?: string;
}

export type AppEnv = { Bindings: Env; Variables: { directory: Directory } };
export type PersonEnv = { Bindings: Env; Variables: { directory: Directory; person: Person } };
