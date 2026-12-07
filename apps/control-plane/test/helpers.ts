import { Hono, type Context } from 'hono';
import { createMiddleware } from 'hono/factory';
import { bearerToken } from '../src/auth.js';
import { MatchStore } from '../src/matches-store.js';
import { RedeemGuard } from '../src/rate-limit.js';
import { inviteRedeemRoutes } from '../src/routes/invites.js';
import { matchesRoutes, type MatchAccess } from '../src/routes/matches.js';
import { openNodeSqlite } from './sqlite.js';

export const SERVER_SECRET = 'server-secret-1234567890abcdef';
/** The bearer token the test access treats as a signed-in team member. */
export const MEMBER_TOKEN = 'member-token-1234567890abcdef';

/** Team-member access the way the TeamObject grants it, keyed on MEMBER_TOKEN. */
export function memberAccess(onInvite?: MatchAccess['onInvite']): MatchAccess {
  const member = (c: Context) => (bearerToken(c) === MEMBER_TOKEN ? 'member:test' : undefined);
  return {
    bootstrap: createMiddleware(async (c, next) => {
      if (!member(c)) return c.json({ error: 'unauthorized', role: 'member' }, 401);
      await next();
    }),
    issuer: member,
    joinLink: (code) => `https://scorebug.test/join/${code}`,
    ...(onInvite ? { onInvite } : {}),
  };
}

/** The match and invite routes, composed as the TeamObject composes them. */
export function createTestApp(options: { matches?: MatchStore; inviteGuard?: RedeemGuard } = {}) {
  const matches = options.matches ?? new MatchStore(openNodeSqlite(':memory:'), SERVER_SECRET);
  const inviteGuard = options.inviteGuard ?? new RedeemGuard();
  const app = new Hono();
  app.route('/v1/matches', matchesRoutes(matches, memberAccess()));
  app.route('/v1/invites', inviteRedeemRoutes(matches, inviteGuard));
  return { app, matches, inviteGuard };
}

export function phoneAuth(token: string) {
  return { authorization: `Bearer ${token}` };
}
