import { Hono, type MiddlewareHandler } from 'hono';
import { z } from 'zod';
import { requirePerson } from './auth-routes.js';
import { applyAppleNotification, personEntitlement, syncSignedTransaction } from './billing.js';
import type { AppEnv, PersonEnv } from './env.js';
import { invalid, limited, readJson, serverTime } from './http.js';
import { StoreKitError, type StoreKitTransaction, type StoreKitVerifier } from './storekit.js';

const syncBody = z
  .object({
    signedTransactions: z.array(z.string().min(1).max(32_768)).max(20),
  })
  .strict();

const notificationBody = z
  .object({
    signedPayload: z.string().min(1).max(65_536),
  })
  .strict();

/** Mounted at /v1/me/subscription: verifies and syncs the caller's StoreKit 2 transactions. */
export function subscriptionRoutes(verifier: StoreKitVerifier) {
  const app = new Hono<PersonEnv>();

  app.post(
    '/sync',
    async (c, next) => (await limited(c, c.env.AUTH_LIMIT, 'auth')) ?? next(),
    requirePerson('adult') as unknown as MiddlewareHandler<PersonEnv>,
    async (c) => {
      const input = await readJson(c, syncBody);
      if (!input) return invalid(c);
      const now = c.var.directory.now();
      const verified: StoreKitTransaction[] = [];
      for (const jws of input.signedTransactions) {
        try {
          verified.push(await verifier.verifyTransaction(jws, now));
        } catch (cause) {
          if (!(cause instanceof StoreKitError)) throw cause;
          console.warn('storekit_transaction_refused', cause.code);
          return c.json({ error: 'invalid_transaction' }, 400);
        }
      }
      for (const tx of verified) {
        const result = await syncSignedTransaction(c.env.DB, c.var.person.id, tx, now);
        if (result === 'in_use') return c.json({ error: 'subscription_in_use' }, 409);
      }
      const entitlement = await personEntitlement(c.env.DB, c.var.person.id, now);
      return c.json({ entitlement, serverTime: serverTime() });
    },
  );

  return app;
}

/** Mounted at /v1/apple: receives App Store Server Notifications v2 webhooks. */
export function appleNotificationRoutes(verifier: StoreKitVerifier) {
  const app = new Hono<AppEnv>();

  app.post('/notifications', async (c) => {
    const input = await readJson(c, notificationBody);
    if (!input) return invalid(c);
    const now = c.var.directory.now();
    try {
      const notification = await verifier.verifyNotification(input.signedPayload, now);
      await applyAppleNotification(c.env.DB, notification, now);
    } catch (cause) {
      if (!(cause instanceof StoreKitError)) throw cause;
      console.warn('storekit_notification_refused', cause.code);
      return c.json({ error: 'invalid_notification' }, 400);
    }
    return c.json({ ok: true });
  });

  return app;
}
