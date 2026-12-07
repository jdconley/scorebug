import { Hono, type Context, type MiddlewareHandler } from 'hono';
import { normalizeInviteCode } from '@scorebug/protocol';
import { requirePerson } from './auth-routes.js';
import type { AppEnv, Env, PersonEnv } from './env.js';
import { invalid, limited } from './http.js';
import { routeCodeHash } from './state.js';
import {
  MATCH_CODE_PURPOSE,
  MEMBER_HEADER,
  ROLE_HEADER,
  TEAM_HEADER,
  TIMEZONE_HEADER,
} from './team-object.js';
import { requireMember, type TeamEnv, type TeamRole } from './team-routes.js';

const MATCH_ID = /^[A-Za-z0-9_-]{1,128}$/;
/** Path segments under /v1/matches in the team object that are routes, not match IDs. */
const RESERVED_IDS = new Set(['schedule', 'order']);

type Member = { id: string; role: TeamRole };

/** Forward to the team's object. MEMBER_HEADER and ROLE_HEADER are always replaced (or removed). */
async function forward(
  env: Env,
  request: Request,
  teamId: string,
  init: { path?: string; member?: Member | null; body?: string } = {},
): Promise<Response> {
  const url = new URL(request.url);
  if (init.path !== undefined) url.pathname = init.path;
  const headers = new Headers(request.headers);
  headers.delete(MEMBER_HEADER);
  headers.delete(ROLE_HEADER);
  if (init.member) {
    headers.set(MEMBER_HEADER, init.member.id);
    headers.set(ROLE_HEADER, init.member.role);
  }
  headers.set(TEAM_HEADER, teamId);
  // Cloudflare's guess from the client IP; the team object dates broadcast titles with it.
  headers.delete(TIMEZONE_HEADER);
  const timeZone = (request as { cf?: { timezone?: unknown } }).cf?.timezone;
  if (typeof timeZone === 'string' && /^[A-Za-z0-9_+\-/]{1,64}$/.test(timeZone))
    headers.set(TIMEZONE_HEADER, timeZone);
  const hasBody = request.method !== 'GET' && request.method !== 'HEAD';
  const forwarded = new Request(url, {
    method: request.method,
    headers,
    ...(hasBody ? { body: init.body ?? (await request.text()) } : {}),
  });
  return env.TEAM.getByName(teamId).fetch(forwarded);
}

async function teamOf(env: Env, gameId: string): Promise<string | null> {
  if (!MATCH_ID.test(gameId)) return null;
  const row = await env.DB.prepare('SELECT team_id FROM match_index WHERE game_id=?')
    .bind(gameId)
    .first<{ team_id: string }>();
  return row?.team_id ?? null;
}

/**
 * Creating a match claims its client-chosen ID for the team in D1 first, so another team can
 * never route to it. A retry by the same team continues; a claim this request made is
 * released again if the team object refuses the create.
 */
async function create(c: Context<TeamEnv>, member: Member): Promise<Response> {
  const text = await c.req.text();
  let id: unknown;
  try {
    id = (JSON.parse(text) as { id?: unknown }).id;
  } catch {
    return invalid(c);
  }
  if (typeof id !== 'string' || !MATCH_ID.test(id) || RESERVED_IDS.has(id)) return invalid(c);
  const teamId = c.var.team.id;
  const claim = await c.env.DB.prepare(
    'INSERT INTO match_index(game_id,team_id,created_at) VALUES(?,?,?) ON CONFLICT(game_id) DO NOTHING',
  )
    .bind(id, teamId, c.var.directory.now())
    .run();
  const claimed = claim.meta.changes > 0;
  if (!claimed && (await teamOf(c.env, id)) !== teamId)
    return c.json({ error: 'match_id_taken' }, 409);
  const response = await forward(c.env, c.req.raw, teamId, {
    path: '/v1/matches',
    member,
    body: text,
  });
  // Release the claim only when the match does not exist: match_id_reused means a concurrent
  // create of the same ID (without this request's claim) made it.
  if (claimed && response.status !== 201) {
    const body = (await response
      .clone()
      .json()
      .catch(() => null)) as { error?: unknown } | null;
    if (body?.error !== 'match_id_reused')
      await c.env.DB.prepare('DELETE FROM match_index WHERE game_id=? AND team_id=?')
        .bind(id, teamId)
        .run();
  }
  return response;
}

/** A deleted match frees its ID and its join codes in D1. */
async function remove(c: Context<TeamEnv>, member: Member, gameId: string): Promise<Response> {
  const teamId = c.var.team.id;
  const response = await forward(c.env, c.req.raw, teamId, {
    path: `/v1/matches/${gameId}`,
    member,
  });
  if (response.status === 204)
    await c.env.DB.batch([
      c.env.DB.prepare('DELETE FROM match_codes WHERE game_id=? AND team_id=?').bind(
        gameId,
        teamId,
      ),
      c.env.DB.prepare('DELETE FROM match_index WHERE game_id=? AND team_id=?').bind(
        gameId,
        teamId,
      ),
    ]);
  return response;
}

const signedInMember = [
  requirePerson() as unknown as MiddlewareHandler<TeamEnv>,
  requireMember(),
] as const;
const memberOf = (c: Context<TeamEnv>): Member => ({ id: c.var.person.id, role: c.var.role });

/** Mounted before /v1/teams so member match routes reach the team object. */
export function matchForwardingRoutes() {
  const app = new Hono<AppEnv>();

  const teamMatches = new Hono<TeamEnv>();
  teamMatches.use('*', ...signedInMember);
  teamMatches.all('/*', async (c) => {
    const member = memberOf(c);
    const teamId = c.var.team.id;
    const prefix = `/v1/teams/${teamId}/matches`;
    const rest = new URL(c.req.url).pathname.slice(prefix.length);
    if (c.req.method === 'POST' && (rest === '' || rest === '/')) return create(c, member);
    const one = rest.match(/^\/([^/]+)$/)?.[1];
    if (c.req.method === 'DELETE' && one) return remove(c, member, one);
    return forward(c.env, c.req.raw, teamId, { path: `/v1/matches${rest}`, member });
  });
  app.route('/v1/teams/:teamId/matches', teamMatches);

  // Match-token routes: the credential is checked by the team object; no member identity.
  const byMatch = async (c: Context<AppEnv>) => {
    const teamId = await teamOf(c.env, c.req.param('id') ?? '');
    if (!teamId) return c.json({ error: 'match_not_found' }, 404);
    return forward(c.env, c.req.raw, teamId, { member: null });
  };
  app.all('/v1/matches/:id', byMatch);
  app.all('/v1/matches/:id/*', byMatch);

  // Match join codes: no account needed, the code is the capability.
  app.post('/v1/invites/redeem', async (c) => {
    const rateLimited = await limited(c, c.env.REDEEM_LIMIT, 'redeem');
    if (rateLimited) return rateLimited;
    const text = await c.req.text();
    let code: unknown;
    try {
      code = (JSON.parse(text) as { code?: unknown }).code;
    } catch {
      return invalid(c);
    }
    const normalized = typeof code === 'string' ? normalizeInviteCode(code) : null;
    const row = normalized
      ? await c.env.DB.prepare('SELECT team_id FROM match_codes WHERE code_hash=? AND expires_at>?')
          .bind(
            routeCodeHash(c.env.SERVER_SECRET, MATCH_CODE_PURPOSE, normalized),
            c.var.directory.now(),
          )
          .first<{ team_id: string }>()
      : null;
    if (!row) return c.json({ error: 'invite_invalid' }, 404);
    return forward(c.env, c.req.raw, row.team_id, { member: null, body: text });
  });
  return app;
}

/** Worker path under /v1/teams/:teamId → the team object's path. */
function streamPath(rest: string): string {
  if (rest === '/schedule') return '/v1/matches/schedule';
  if (rest === '/schedule/order') return '/v1/matches/order';
  return `/v1${rest}`;
}

/**
 * The schedule, the team stream and the camera, mounted before /v1/teams. The team object
 * enforces owner-only routes from ROLE_HEADER.
 */
export function teamStreamRoutes() {
  const app = new Hono<AppEnv>();
  const team = new Hono<TeamEnv>();
  for (const path of [
    '/schedule',
    '/schedule/order',
    '/stream',
    '/stream/*',
    '/camera',
    '/camera/*',
  ])
    team.all(`/v1/teams/:teamId${path}`, ...signedInMember, (c) => {
      const teamId = c.var.team.id;
      const rest = new URL(c.req.url).pathname.slice(`/v1/teams/${teamId}`.length);
      return forward(c.env, c.req.raw, teamId, { path: streamPath(rest), member: memberOf(c) });
    });
  app.route('/', team);
  return app;
}

export type { PersonEnv };
