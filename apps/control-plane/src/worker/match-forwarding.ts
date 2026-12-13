import { Hono, type Context, type MiddlewareHandler } from 'hono';
import { z } from 'zod';
import { normalizeInviteCode, VIDEO_PROFILES, type VideoProfileName } from '@scorebug/protocol';
import { eligible } from './age-access.js';
import { requirePerson } from './auth-routes.js';
import {
  checkSubscriberLimits,
  defaultVideoProfile,
  isBillingEnforced,
  PERSONAL_MAX_CONCURRENT_STREAMS,
  PERSONAL_MAX_TEAMS,
  resolveTeamPlan,
  resolveTeamPlanAccess,
  TRIAL_MAX_STREAM_MS,
} from './billing.js';
import type { AppEnv, Env, PersonEnv } from './env.js';
import { bearerToken, invalid, limited, readJson } from './http.js';
import { routeCodeHash } from './state.js';
import {
  MATCH_CODE_PURPOSE,
  MEMBER_HEADER,
  ROLE_HEADER,
  STREAM_MAX_MS_HEADER,
  STREAM_PROFILE_HEADER,
  STREAM_TRIAL_HEADER,
  TEAM_HEADER,
  TIMEZONE_HEADER,
} from './team-object.js';
import { MAX_STREAM_MS } from './team-stream.js';
import { requireMember, type TeamEnv, type TeamRole } from './team-routes.js';

const MATCH_ID = /^[A-Za-z0-9_-]{1,128}$/;
/** Path segments under /v1/matches in the team object that are routes, not match IDs. */
const RESERVED_IDS = new Set(['schedule', 'order']);
/** The base URL of a request the Worker makes up itself, with no client request behind it. */
const TEAM_OBJECT_ORIGIN = 'https://team.internal';

/** A signed-in team member, as the Worker vouches for them to the team object. */
export type Member = { id: string; role: TeamRole };

/**
 * Forward to the team's object. With `from` (a client's request) it carries that request's URL,
 * headers, body and Cloudflare time zone; without it, a fresh request carries only `body` as
 * JSON. MEMBER_HEADER and ROLE_HEADER are always replaced (or removed).
 */
async function forward(
  env: Env,
  teamId: string,
  from: Request | null,
  init: {
    member: Member | null;
    method?: string;
    path?: string;
    body?: BodyInit;
    headers?: Record<string, string>;
  },
): Promise<Response> {
  const url = new URL(from?.url ?? TEAM_OBJECT_ORIGIN);
  if (init.path !== undefined) url.pathname = init.path;
  const method = init.method ?? from?.method ?? 'GET';
  const headers = new Headers(from?.headers);
  headers.delete('x-scorebug-session');
  headers.delete(MEMBER_HEADER);
  headers.delete(ROLE_HEADER);
  headers.delete(STREAM_PROFILE_HEADER);
  headers.delete(STREAM_MAX_MS_HEADER);
  headers.delete(STREAM_TRIAL_HEADER);
  if (init.member) {
    headers.set(MEMBER_HEADER, init.member.id);
    headers.set(ROLE_HEADER, init.member.role);
  }
  headers.set(TEAM_HEADER, teamId);
  if (init.headers) {
    for (const [k, v] of Object.entries(init.headers)) headers.set(k, v);
  }
  // Cloudflare's guess from the client IP; the team object dates broadcast titles with it.
  headers.delete(TIMEZONE_HEADER);
  const timeZone = (from as { cf?: { timezone?: unknown } } | null)?.cf?.timezone;
  if (typeof timeZone === 'string' && /^[A-Za-z0-9_+\-/]{1,64}$/.test(timeZone))
    headers.set(TIMEZONE_HEADER, timeZone);
  const hasBody = method !== 'GET' && method !== 'HEAD';
  if (hasBody && !from) headers.set('content-type', 'application/json');
  const body = hasBody ? (init.body ?? (from ? await from.arrayBuffer() : undefined)) : undefined;
  const forwarded = new Request(url, {
    method,
    headers,
    ...(body === undefined ? {} : { body }),
  });
  return env.TEAM.getByName(teamId).fetch(forwarded);
}

/** The team a match ID is claimed by, from D1. */
export async function teamOf(env: Env, gameId: string): Promise<string | null> {
  if (!MATCH_ID.test(gameId)) return null;
  const row = await env.DB.prepare('SELECT team_id FROM match_index WHERE game_id=?')
    .bind(gameId)
    .first<{ team_id: string }>();
  return row?.team_id ?? null;
}

/** A member's request to the team object's schedule. */
export type TeamMatchRequest = {
  method: string;
  /** Under the team object's /v1/matches: `''` to create, `/schedule`, `/<id>`, … */
  path: string;
  /** JSON. Read from `from` when absent. */
  body?: string;
  /** The client request this comes from. The agent tools leave it out, so nothing of theirs
   * (their bearer token, their headers) reaches the team object. */
  from?: Request;
};

/**
 * A member's schedule operations on a team: what /v1/teams/:teamId/matches and …/schedule do,
 * for the app's routes and the agent tools alike. The member has already been checked.
 */
export function teamMatches(env: Env, now: () => number) {
  const bad = () => Response.json({ error: 'invalid_request' }, { status: 400 });

  /**
   * Creating a match claims its client-chosen ID for the team in D1 first, so another team can
   * never route to it. A retry by the same team continues; a claim this request made is
   * released again if the team object refuses the create.
   */
  async function create(teamId: string, member: Member, req: TeamMatchRequest) {
    const text = req.body ?? (req.from ? await req.from.text() : '');
    let id: unknown;
    try {
      id = (JSON.parse(text) as { id?: unknown }).id;
    } catch {
      return bad();
    }
    if (typeof id !== 'string' || !MATCH_ID.test(id) || RESERVED_IDS.has(id)) return bad();
    const claim = await env.DB.prepare(
      'INSERT INTO match_index(game_id,team_id,created_at) VALUES(?,?,?) ON CONFLICT(game_id) DO NOTHING',
    )
      .bind(id, teamId, now())
      .run();
    const claimed = claim.meta.changes > 0;
    if (!claimed && (await teamOf(env, id)) !== teamId)
      return Response.json({ error: 'match_id_taken' }, { status: 409 });
    const response = await forward(env, teamId, req.from ?? null, {
      member,
      method: 'POST',
      path: '/v1/matches',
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
        await env.DB.prepare('DELETE FROM match_index WHERE game_id=? AND team_id=?')
          .bind(id, teamId)
          .run();
    }
    return response;
  }

  /** A deleted match frees its ID and its join codes in D1. */
  async function remove(teamId: string, member: Member, gameId: string, from: Request | null) {
    const response = await forward(env, teamId, from, {
      member,
      method: 'DELETE',
      path: `/v1/matches/${gameId}`,
    });
    if (response.status === 204)
      await env.DB.batch([
        env.DB.prepare('DELETE FROM match_codes WHERE game_id=? AND team_id=?').bind(
          gameId,
          teamId,
        ),
        env.DB.prepare('DELETE FROM match_index WHERE game_id=? AND team_id=?').bind(
          gameId,
          teamId,
        ),
      ]);
    return response;
  }

  return {
    request(teamId: string, member: Member, req: TeamMatchRequest): Promise<Response> {
      if (req.method === 'POST' && (req.path === '' || req.path === '/'))
        return create(teamId, member, req);
      const one = req.path.match(/^\/([^/]+)$/)?.[1];
      if (req.method === 'DELETE' && one) return remove(teamId, member, one, req.from ?? null);
      return forward(env, teamId, req.from ?? null, {
        member,
        method: req.method,
        path: `/v1/matches${req.path}`,
        ...(req.body === undefined ? {} : { body: req.body }),
      });
    },
  };
}

const signedInMember = [
  requirePerson() as unknown as MiddlewareHandler<TeamEnv>,
  requireMember(),
] as const;
const memberOf = (c: Context<TeamEnv>): Member => ({ id: c.var.person.id, role: c.var.role });

/** Mounted before /v1/teams so member match routes reach the team object. */
export function matchForwardingRoutes() {
  const app = new Hono<AppEnv>();

  const member = new Hono<TeamEnv>();
  member.use('*', ...signedInMember);
  member.all('/*', async (c) => {
    const teamId = c.var.team.id;
    const path = new URL(c.req.url).pathname.slice(`/v1/teams/${teamId}/matches`.length);
    // Teens may claim the scorer seat on a scheduled match, but may not
    // publish labels, invite other scorers or change the schedule.
    if (
      c.var.person.access === 'teen' &&
      !(c.req.method === 'POST' && /^\/[a-zA-Z0-9_-]+\/join$/.test(path))
    )
      return c.json({ error: 'adult_required' }, 403);
    return teamMatches(c.env, c.var.directory.now).request(teamId, memberOf(c), {
      method: c.req.method,
      path,
      from: c.req.raw,
    });
  });
  app.route('/v1/teams/:teamId/matches', member);

  // The scoped credential grants match access. Recheck the separate app session on
  // every operation so withdrawing consent also stops previously issued credentials.
  const byMatch = async (c: Context<AppEnv>) => {
    const teamId = await teamOf(c.env, c.req.param('id') ?? '');
    if (!teamId) return c.json({ error: 'match_not_found' }, 404);
    const person = await c.var.directory.sessionPerson(c.req.header('x-scorebug-session') ?? '');
    if (!person) return c.json({ error: 'unauthorized' }, 401);
    if (!eligible(person)) return c.json({ error: 'age_check_required' }, 403);
    if (await c.var.directory.paused(teamId)) return c.json({ error: 'team_paused' }, 403);
    return forward(c.env, teamId, c.req.raw, { member: null });
  };
  app.all('/v1/matches/:id', byMatch);
  app.all('/v1/matches/:id/*', byMatch);

  // A code lets an eligible person score without joining the team.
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
    const person = await c.var.directory.sessionPerson(bearerToken(c));
    if (!person) return c.json({ error: 'unauthorized' }, 401);
    if (!eligible(person)) return c.json({ error: 'age_check_required' }, 403);
    if (await c.var.directory.paused(row.team_id)) return c.json({ error: 'team_paused' }, 403);
    return forward(c.env, row.team_id, c.req.raw, { member: null, body: text });
  });
  return app;
}

const startStreamBody = z
  .object({
    videoProfile: z.enum(VIDEO_PROFILES).optional(),
  })
  .strict();

/**
 * The schedule, the team stream and the camera, mounted before /v1/teams. The team object
 * enforces owner-only routes from ROLE_HEADER.
 */
export function teamStreamRoutes() {
  const app = new Hono<AppEnv>();
  const team = new Hono<TeamEnv>();
  const schedule = { '/schedule': '/schedule', '/schedule/order': '/order' } as const;
  for (const [path, matchesPath] of Object.entries(schedule))
    team.all(`/v1/teams/:teamId${path}`, ...signedInMember, async (c) => {
      if (c.req.method !== 'GET' && c.var.person.access !== 'adult')
        return c.json({ error: 'adult_required' }, 403);
      const response = await teamMatches(c.env, c.var.directory.now).request(
        c.var.team.id,
        memberOf(c),
        {
          method: c.req.method,
          path: matchesPath,
          from: c.req.raw,
        },
      );
      if (path === '/schedule' && c.req.method === 'GET' && response.status === 200) {
        const body = (await response.json()) as Record<string, unknown>;
        const plan = await resolveTeamPlan(
          c.env.DB,
          c.var.team.id,
          c.var.directory.now(),
          isBillingEnforced(c.env),
        );
        return c.json({ ...body, plan });
      }
      return response;
    });
  team.post('/v1/teams/:teamId/stream/start', ...signedInMember, async (c) => {
    if (c.var.person.access !== 'adult') return c.json({ error: 'adult_required' }, 403);
    const input = await readJson(c, startStreamBody, true);
    if (!input) return invalid(c);
    const teamId = c.var.team.id;
    let videoProfile: VideoProfileName;
    let maxStreamMs: number;
    let trial = false;
    if (isBillingEnforced(c.env)) {
      const now = c.var.directory.now();
      const { plan, coveringOwnerId } = await resolveTeamPlanAccess(c.env.DB, teamId, now, true);
      if (plan.tier === 'free') return c.json({ error: 'subscription_required' }, 409);
      if (input.videoProfile === '1080p30' && plan.maxVideoProfile !== '1080p30')
        return c.json({ error: 'upgrade_required' }, 409);
      if (plan.source === 'subscription' && coveringOwnerId) {
        const refusal = await checkSubscriberLimits(
          c.env.DB,
          coveringOwnerId,
          teamId,
          plan.maxConcurrentStreams ?? PERSONAL_MAX_CONCURRENT_STREAMS,
          plan.maxTeams ?? PERSONAL_MAX_TEAMS,
          now,
        );
        if (refusal) return c.json({ error: refusal }, 409);
      }
      videoProfile = input.videoProfile ?? plan.maxVideoProfile!;
      maxStreamMs = plan.tier === 'trial' ? TRIAL_MAX_STREAM_MS : MAX_STREAM_MS;
      trial = plan.tier === 'trial';
    } else {
      videoProfile = input.videoProfile ?? defaultVideoProfile(c.env);
      maxStreamMs = MAX_STREAM_MS;
    }
    return forward(c.env, teamId, c.req.raw, {
      path: '/v1/stream/start',
      member: memberOf(c),
      body: '',
      headers: {
        [STREAM_PROFILE_HEADER]: videoProfile,
        [STREAM_MAX_MS_HEADER]: String(maxStreamMs),
        ...(trial ? { [STREAM_TRIAL_HEADER]: '1' } : {}),
      },
    });
  });
  for (const path of ['/stream', '/stream/*', '/camera', '/camera/*'])
    team.all(`/v1/teams/:teamId${path}`, ...signedInMember, async (c) => {
      const teamId = c.var.team.id;
      if (c.req.method !== 'GET' && c.var.person.access !== 'adult')
        return c.json({ error: 'adult_required' }, 403);
      const rest = new URL(c.req.url).pathname.slice(`/v1/teams/${teamId}`.length);
      return forward(c.env, teamId, c.req.raw, { path: `/v1${rest}`, member: memberOf(c) });
    });
  app.route('/', team);
  return app;
}

export type { PersonEnv };
