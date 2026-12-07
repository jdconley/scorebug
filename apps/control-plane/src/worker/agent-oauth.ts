import {
  OAuthAuthorizationServer,
  OAuthResourceServer,
  type OAuthHelpers,
  type OAuthResourceContext,
} from '@cloudflare/workers-oauth-provider';
import { Hono, type Context, type Handler, type MiddlewareHandler } from 'hono';
import type { AppEnv, Env } from './env.js';
import { limited } from './http.js';

// The agent API: an OAuth 2.1 authorization server (with dynamic registration and client
// metadata documents, as MCP clients expect) and the one resource it protects, /mcp.
// Tokens, grants and clients live in OAUTH_KV.

/** What an agent may ask for. Separate grants: matches:read gives the read tools, matches:write
 * the write tools; /mcp advertises both but the MCP server decides per tool. */
export const AGENT_SCOPES = ['matches:read', 'matches:write'] as const;

/** What a grant carries to /mcp: the person who approved the agent. */
export type AgentProps = { personId: string };

/** The /mcp handler, called only with a valid token for the /mcp resource. */
export type McpFetch = (
  request: Request,
  env: Env,
  ctx: OAuthResourceContext<AgentProps>,
) => Promise<Response>;

const DAY = 24 * 60 * 60;

/** AUTH_LIMIT per client IP, in a bucket per route group: registration, the consent page and
 * form, the Apple callback. Not the token endpoint: hosted clients (claude.ai) call it from
 * egress IPs every user shares, and code/refresh-token secrecy and PKCE already guard it. */
export const agentLimit =
  (group: 'register' | 'authorize' | 'apple'): MiddlewareHandler<AppEnv> =>
  async (c, next) =>
    (await limited(c, c.env.AUTH_LIMIT, `agent-${group}`)) ?? next();

type AgentOAuth = { server: OAuthAuthorizationServer<Env>; resource: string };
const servers = new Map<string, AgentOAuth>();

/** The authorization server for this deployment's PUBLIC_URL (built once per URL). */
export function agentOAuth(env: Env): AgentOAuth & { helpers: OAuthHelpers } {
  let built = servers.get(env.PUBLIC_URL);
  if (!built) {
    const resource = `${env.PUBLIC_URL}/mcp`;
    const server = new OAuthAuthorizationServer<Env>({
      issuer: env.PUBLIC_URL,
      resources: [resource],
      authorizeEndpoint: '/authorize',
      tokenEndpoint: '/oauth/token',
      clientRegistrationEndpoint: '/oauth/register',
      clientIdMetadataDocumentEnabled: true,
      scopesSupported: [...AGENT_SCOPES, 'offline_access'],
      // A new grant lasts a year; each refresh moves its expiry to 90 days out, so a connection
      // lives while the agent keeps using it and lapses after 90 idle days.
      refreshTokenTTL: 365 * DAY,
      refreshTokenIdleTTL: 90 * DAY,
    });
    built = { server, resource };
    servers.set(env.PUBLIC_URL, built);
  }
  return { ...built, helpers: built.server.getOAuthApi(env) };
}

/** Discovery documents, the token and registration endpoints, and the protected /mcp. */
export function agentOAuthRoutes(mcp: McpFetch): Hono<AppEnv> {
  const app = new Hono<AppEnv>();
  const resourceServer = (env: Env) => {
    const { server, resource } = agentOAuth(env);
    return new OAuthResourceServer<Env, AgentProps>({
      resourceMetadata: {
        resource,
        authorization_servers: [env.PUBLIC_URL],
        resource_name: 'Scorebug',
      },
      requiredScopes: [...AGENT_SCOPES],
      validateToken: (requestEnv) => (audience, token) =>
        server.validateToken<AgentProps>(audience, token, requestEnv),
      handler: { fetch: mcp },
    });
  };
  // Hono types its execution context narrowly; at runtime it is the Worker's own.
  const workerCtx = (c: Context<AppEnv>) => c.executionCtx as ExecutionContext;
  const authorizationServer: Handler<AppEnv> = (c) =>
    agentOAuth(c.env).server.fetch(c.req.raw, c.env, workerCtx(c));
  const resource: Handler<AppEnv> = (c) =>
    resourceServer(c.env).fetch(c.req.raw, c.env, workerCtx(c));

  app.use('/oauth/register', agentLimit('register'));
  app.all('/.well-known/oauth-authorization-server', authorizationServer);
  app.all('/oauth/*', authorizationServer);
  app.all('/.well-known/oauth-protected-resource/mcp', resource);
  app.all('/mcp', resource);
  app.all('/mcp/*', resource);
  return app;
}

const PURGE_CURSOR = 'purge-cursor';

/** Cron: sweep expired or orphaned grants and tokens a batch at a time, resuming where the
 * last run stopped. */
export async function purgeAgentOAuth(env: Env) {
  const cursor = (await env.OAUTH_KV.get(PURGE_CURSOR)) ?? undefined;
  let result;
  try {
    result = await agentOAuth(env).server.purgeExpiredData(env, {
      batchSize: 100,
      ...(cursor ? { cursor } : {}),
    });
  } catch (error) {
    // A stale or broken cursor would fail every run: drop it, so the next one starts over.
    console.error('agent_oauth_purge_failed', String(error));
    await env.OAUTH_KV.delete(PURGE_CURSOR);
    return null;
  }
  if (result.cursor) await env.OAUTH_KV.put(PURGE_CURSOR, result.cursor);
  else await env.OAUTH_KV.delete(PURGE_CURSOR);
  return result;
}

/** Disconnects every agent a person approved: revokes each grant, which ends its tokens too. */
export async function revokeAgentGrants(env: Env, personId: string, pageSize = 100) {
  const { helpers } = agentOAuth(env);
  let cursor: string | undefined;
  do {
    // Revoking removes the grant from the listing, so page by cursor and not by offset.
    const page = await helpers.listUserGrants(personId, {
      limit: pageSize,
      ...(cursor ? { cursor } : {}),
    });
    for (const grant of page.items) await helpers.revokeGrant(grant.id, personId);
    cursor = page.cursor;
  } while (cursor);
}
