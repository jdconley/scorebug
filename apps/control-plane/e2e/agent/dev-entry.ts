// The Worker for the agent end-to-end check (README.md): the real app, routes, OAuth server, MCP
// server, Durable Objects and local D1/KV, with one stand-in. Google sign-in goes straight back to
// the callback and signs in as E2E_EMAIL, so a scripted client or an AI agent can connect without a
// real Google account. Local only: `wrangler dev e2e/agent/dev-entry.ts`, never deployed.
import { createWorkerApp } from '../../src/worker/app.js';
import type { Env } from '../../src/worker/env.js';
import type { GoogleOAuth } from '../../src/worker/google.js';

export { TeamObject } from '../../src/worker/team-object.js';
export { WorkerApi } from '../../src/worker/worker-api.js';

type E2EEnv = Env & { E2E_EMAIL?: string };

function standInGoogle(email: string): GoogleOAuth {
  const identity = {
    sub: `e2e-${email}`,
    email,
    emailVerified: true,
    name: 'E2E Coach',
    picture: null,
  };
  return {
    authorizeUrl: ({ state, redirectUri }) =>
      `${redirectUri}?${new URLSearchParams({ state, code: 'e2e' })}`,
    exchange: async () => ({
      identity,
      refreshToken: null,
      scopes: ['openid', 'email', 'profile'],
    }),
    exchangeForRefreshToken: async () => ({ refreshToken: null, scopes: [] }),
    revoke: async () => {},
  };
}

export default {
  fetch(request, env, ctx) {
    const google = standInGoogle(env.E2E_EMAIL ?? 'coach@example.com');
    return createWorkerApp({ env, google }).fetch(request, env, ctx);
  },
} satisfies ExportedHandler<E2EEnv>;
