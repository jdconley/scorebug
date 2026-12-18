import { Hono } from 'hono';
import { routePath } from 'hono/route';
import {
  accountDeleteRoutes,
  deleteAccountAppleCallback,
  deleteAccountGoogleCallback,
} from './account-delete.js';
import { adminCallback, adminRoutes } from './admin-page.js';
import { raiseAlert } from './alerts.js';
import { agentAuthorizeRoutes, agentGoogleCallback } from './agent-authorize.js';
import { agentMcp } from './agent-mcp.js';
import { agentOAuthRoutes } from './agent-oauth.js';
import { appleAttestation, type DeviceAttestation } from './app-attest.js';
import { appleSignIn, type AppleSignIn } from './apple.js';
import { authRoutes, callbackUrl, meRoutes } from './auth-routes.js';
import { appleNotificationRoutes, subscriptionRoutes } from './billing-routes.js';
import { Directory } from './directory.js';
import type { AppEnv, Env } from './env.js';
import type { GoogleOAuth } from './google.js';
import { matchForwardingRoutes, teamStreamRoutes } from './match-forwarding.js';
import { mediaAdapters } from './media-adapters.js';
import { safetyRoutes } from './safety.js';
import { siteRoutes } from './site.js';
import { appleStoreKitVerifier, type StoreKitVerifier } from './storekit.js';
import { realStripe, type StripeClient } from './stripe.js';
import { teamPageRoutes } from './team-page.js';
import { teamInviteRoutes, teamRoutes } from './team-routes.js';
import {
  billingAppleCallback,
  billingGoogleCallback,
  pricingRoutes,
  stripeWebhookRoutes,
  webBillingRoutes,
} from './web-billing.js';
import type { YouTubeApi } from './youtube.js';
import { youtubeCallback, youtubeRoutes } from './youtube-routes.js';

export type WorkerDeps = {
  env: Env;
  google: GoogleOAuth;
  /** Defaults to the real (or test-overridden) adapter for the request's env. */
  youtube?: YouTubeApi;
  /** App Attest verification; defaults to Apple's root and the app's APPLE_APP_ID. */
  attestation?: DeviceAttestation;
  /** Sign in with Apple; defaults to appleid.apple.com. */
  apple?: AppleSignIn;
  /** StoreKit 2 JWS verification; defaults to Apple Root CA - G3 and the app's bundle ID. */
  storekitVerifier?: StoreKitVerifier;
  /** Stripe REST API & webhook verification; defaults to api.stripe.com via fetch(). */
  stripe?: StripeClient;
  now?: () => number;
};

export function createWorkerApp(deps: WorkerDeps): Hono<AppEnv> {
  const now = deps.now ?? Date.now;
  const apple = deps.apple ?? appleSignIn(deps.env);
  const bundleId = deps.env.APPLE_APP_ID.slice(deps.env.APPLE_APP_ID.indexOf('.') + 1);
  const storekitVerifier = deps.storekitVerifier ?? appleStoreKitVerifier(bundleId);
  const stripe = deps.stripe ?? realStripe(deps.env);
  const app = new Hono<AppEnv>();
  app.use('*', async (c, next) => {
    c.set('directory', new Directory(c.env.DB, now));
    await next();
    if (c.res.headers.get('content-type')?.startsWith('application/json'))
      c.header('Cache-Control', 'no-store');
    // The route's pattern, not the path: paths carry invite codes and team names.
    if (c.res.status >= 500)
      raiseAlert(c.env, {
        key: 'server_error',
        subject: `server error ${c.res.status}`,
        text: `${c.req.method} ${routePath(c, -1)} answered ${c.res.status}.\n\nThe Worker logs in the Cloudflare dashboard have the error (try "unhandled_error").`,
      });
  });
  app.get('/healthz', (c) => c.json({ ok: true }));
  // Public pages need no secrets, so they stay up even if the server is misconfigured.
  app.route('/', siteRoutes());
  app.route('/', pricingRoutes());
  app.route('/', safetyRoutes());
  // Every signature and keyed hash depends on it; refuse to run on a weak or missing one.
  app.use('*', async (c, next) => {
    if ((c.env.SERVER_SECRET ?? '').length < 32) {
      console.error('server_misconfigured', 'SERVER_SECRET must be at least 32 characters');
      return c.json({ error: 'server_misconfigured' }, 503);
    }
    await next();
  });
  // Before agentOAuthRoutes, whose /oauth/* would otherwise take the Apple callback.
  app.route(
    '/',
    agentAuthorizeRoutes(
      deps.google,
      apple,
      deleteAccountAppleCallback(apple),
      billingAppleCallback(apple),
    ),
  );
  app.route('/', accountDeleteRoutes(deps.google, apple));
  app.route('/', webBillingRoutes(deps.google, apple, stripe));
  app.route('/', agentOAuthRoutes(agentMcp({ now })));
  app.route(
    '/v1/auth',
    authRoutes(
      deps.google,
      deps.attestation ?? appleAttestation(deps.env.APPLE_APP_ID),
      apple,
      adminCallback,
      youtubeCallback(deps.google, callbackUrl),
      agentGoogleCallback(deps.google),
      deleteAccountGoogleCallback(deps.google),
      billingGoogleCallback(deps.google),
    ),
  );
  app.route(
    '/v1/youtube',
    youtubeRoutes(deps.google, () => deps.youtube ?? mediaAdapters(deps.env).youtube, callbackUrl),
  );
  app.route('/admin', adminRoutes());
  app.route('/v1/apple', appleNotificationRoutes(storekitVerifier));
  app.route('/v1/stripe', stripeWebhookRoutes(stripe));
  app.route('/v1/me/subscription', subscriptionRoutes(storekitVerifier));
  app.route('/v1/me', meRoutes(deps.google, apple));
  app.route('/', matchForwardingRoutes());
  app.route('/', teamStreamRoutes());
  app.route('/v1/teams', teamRoutes());
  app.route('/v1/team-invites', teamInviteRoutes());
  // scorebug.live/<slug>: last, so it never shadows the site, the API or another route.
  app.route('/', teamPageRoutes());
  app.notFound((c) => c.json({ error: 'not_found' }, 404));
  app.onError((error, c) => {
    console.error('unhandled_error', String(error));
    return c.json({ error: 'internal' }, 500);
  });
  return app;
}
