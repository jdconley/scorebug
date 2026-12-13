import { DurableObject } from 'cloudflare:workers';
import { Hono } from 'hono';
import { createMiddleware } from 'hono/factory';
import { zValidator } from '@hono/zod-validator';
import { z } from 'zod';
import {
  normalizeInviteCode,
  type MatchSnapshot,
  type Teams,
  type VideoProfileName,
} from '@scorebug/protocol';
import { MatchStore } from '../matches-store.js';
import { RedeemGuard } from '../rate-limit.js';
import { inviteRedeemRoutes } from '../routes/invites.js';
import { matchesRoutes, type MatchAccess } from '../routes/matches.js';
import { durableObjectSql } from '../sql-durable.js';
import { cameraRoutes, workerRoutes } from './device-routes.js';
import type { Env } from './env.js';
import { durableContainer } from './durable-container.js';
import { mediaAdapters } from './media-adapters.js';
import { routeCodeHash } from './state.js';
import { TeamStream, TeamStreamError } from './team-stream.js';

/** Set only by the Worker, after it checked team membership. Stripped from client requests. */
export const MEMBER_HEADER = 'x-scorebug-member';
/** Set only by the Worker with MEMBER_HEADER: `owner` or `member`. Stripped from clients. */
export const ROLE_HEADER = 'x-scorebug-role';
/** Set by the Worker on every forwarded request: the team this object belongs to. */
export const TEAM_HEADER = 'x-scorebug-team';
export const MATCH_CODE_PURPOSE = 'route-code';
/** Set by the Worker from Cloudflare's client location: the broadcast title's date. */
export const TIMEZONE_HEADER = 'x-scorebug-timezone';
/** Set only by the Worker on /stream/start: resolved video profile, stream cap and trial flag. */
export const STREAM_PROFILE_HEADER = 'x-scorebug-video-profile';
export const STREAM_MAX_MS_HEADER = 'x-scorebug-max-stream-ms';
export const STREAM_TRIAL_HEADER = 'x-scorebug-trial';

/**
 * Trusted member access. The object is reachable only through the Worker, which overwrites
 * MEMBER_HEADER with the signed-in member (or removes it on match-token routes).
 */
export function memberAccess(env: Env, team: () => string | null): MatchAccess {
  const member = (header: string | undefined) =>
    header && /^[A-Za-z0-9_-]{1,128}$/.test(header) ? `member:${header}` : undefined;
  return {
    bootstrap: createMiddleware(async (c, next) => {
      if (!member(c.req.header(MEMBER_HEADER)))
        return c.json({ error: 'unauthorized', role: 'member' }, 401);
      await next();
    }),
    issuer: (c) => member(c.req.header(MEMBER_HEADER)),
    joinLink: (code) => `${env.PUBLIC_URL}/join/${code}`,
    onInvite: {
      async issued({ inviteId, code, gameId, expiresAt }) {
        const teamId = team();
        const normalized = normalizeInviteCode(code);
        if (!teamId || !normalized) throw new Error('match code routing needs a team and a code');
        // Codes are unique per team object only; across teams an expired row may hold the
        // same hash and is replaced. A live collision fails, and the caller revokes the code.
        const result = await env.DB.prepare(
          `INSERT INTO match_codes(code_hash,invite_id,team_id,game_id,expires_at) VALUES(?,?,?,?,?)
          ON CONFLICT(code_hash) DO UPDATE SET invite_id=excluded.invite_id, team_id=excluded.team_id,
            game_id=excluded.game_id, expires_at=excluded.expires_at WHERE match_codes.expires_at<=?`,
        )
          .bind(
            routeCodeHash(env.SERVER_SECRET, MATCH_CODE_PURPOSE, normalized),
            inviteId,
            teamId,
            gameId,
            Date.parse(expiresAt),
            Date.now(),
          )
          .run();
        if (result.meta.changes === 0) throw new Error('match code already routed by another team');
      },
      async revoked({ inviteId }) {
        await env.DB.prepare('DELETE FROM match_codes WHERE invite_id=?').bind(inviteId).run();
      },
    },
  };
}

/** A match as the public team page shows it: never its score (HLS runs behind the score). */
export type PublicMatch = {
  id: string;
  teams: Teams;
  scheduledAt: string | null;
  startedAt: string | null;
  court: string | null;
  tournament: string | null;
};
/** What anyone with the team's link sees: scorebug.live/<slug>. */
export type PublicTeamState = {
  live: boolean;
  /** The YouTube broadcast, only while live. */
  youtubeVideoId: string | null;
  /** The view input's HLS manifest and a 720 still of it, only while live. */
  hlsUrl: string | null;
  posterUrl: string | null;
  /** The match on court, only while live. */
  onAir: PublicMatch | null;
  /** Not started yet (never ended, on air or being scored), next first, at most 10. */
  upcoming: PublicMatch[];
};
const UPCOMING_SHOWN = 10;

const publicMatch = (match: MatchSnapshot): PublicMatch => ({
  id: match.id,
  teams: match.teams,
  scheduledAt: match.scheduledAt,
  startedAt: match.startedAt,
  court: match.court,
  tournament: match.tournament,
});

/** /v1/stream: any member starts it; only an owner ends, extends or changes it. */
function streamRoutes(stream: TeamStream, access: MatchAccess): Hono {
  const app = new Hono();
  const owner = createMiddleware(async (c, next) => {
    if (c.req.header(ROLE_HEADER) !== 'owner') return c.json({ error: 'owner_required' }, 403);
    await next();
  });
  const current = () => ({ stream: stream.view(), serverTime: new Date().toISOString() });
  app.use('*', access.bootstrap, async (c, next) => {
    c.header('Cache-Control', 'no-store');
    await next();
  });
  app.post('/start', async (c) => {
    const rawProfile = c.req.header(STREAM_PROFILE_HEADER);
    const videoProfile: VideoProfileName | undefined =
      rawProfile === '720p30' || rawProfile === '1080p30' ? rawProfile : undefined;
    const rawMaxMs = c.req.header(STREAM_MAX_MS_HEADER);
    const parsedMaxMs = rawMaxMs ? Number.parseInt(rawMaxMs, 10) : Number.NaN;
    const maxStreamMs =
      Number.isSafeInteger(parsedMaxMs) && parsedMaxMs > 0 ? parsedMaxMs : undefined;
    const trial = c.req.header(STREAM_TRIAL_HEADER) === '1';
    const result = await stream.start({
      timeZone: c.req.header(TIMEZONE_HEADER) ?? null,
      ...(videoProfile ? { videoProfile } : {}),
      ...(maxStreamMs !== undefined ? { maxStreamMs } : {}),
      ...(trial ? { trial } : {}),
    });
    return result.ok ? c.json(current()) : c.json({ error: result.error }, 409);
  });
  app.post('/end', owner, async (c) => {
    await stream.end('owner');
    return c.json(current());
  });
  app.post('/extend', owner, (c) => {
    try {
      stream.extend();
    } catch (error) {
      if (error instanceof TeamStreamError) return c.json({ error: error.code }, 409);
      throw error;
    }
    return c.json(current());
  });
  app.patch(
    '/',
    owner,
    zValidator('json', z.object({ showCameraBetweenMatches: z.boolean() }).strict()),
    (c) => {
      stream.setShowCamera(c.req.valid('json').showCameraBetweenMatches);
      return c.json(current());
    },
  );
  return app;
}

/** One per team, named by the team ID: the team's schedule, scoring and team stream. */
export class TeamObject extends DurableObject<Env> {
  private readonly app: Hono;
  /** The container's control API (http://api.internal/ through its intercept). */
  private readonly workerApp: Hono;
  readonly store: MatchStore;
  readonly stream: TeamStream;
  /** This object's team: its name, else what the Worker said (one object is one team). */
  private team: string | null;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.team = ctx.id.name ?? null;
    const adapters = mediaAdapters(env);
    const sql = durableObjectSql(ctx.storage);
    let stream: TeamStream | undefined;
    this.store = new MatchStore(sql, env.SERVER_SECRET, Date.now, {
      onApplied: (change) => stream?.applyMatchChange(change),
    });
    const team = () => this.team;
    stream = this.stream = new TeamStream({
      sql,
      store: this.store,
      env,
      adapters,
      container: adapters.container ? adapters.container(ctx, team) : durableContainer(ctx, team),
      team,
      setAlarm: (at) => void ctx.storage.setAlarm(at),
    });
    const access = memberAccess(env, team);
    const app = new Hono();
    app.route(
      '/v1/matches',
      matchesRoutes(this.store, access, () => this.stream.view()),
    );
    app.route('/v1/stream', streamRoutes(this.stream, access));
    app.route('/v1/camera', cameraRoutes(this.stream, access));
    app.route('/v1/invites', inviteRedeemRoutes(this.store, new RedeemGuard()));
    app.notFound((c) => c.json({ error: 'not_found' }, 404));
    this.app = app;

    this.workerApp = new Hono();
    this.workerApp.route('/v1/worker', workerRoutes(this.stream));
    this.workerApp.notFound((c) => c.json({ error: 'not_found' }, 404));
  }

  override async fetch(request: Request): Promise<Response> {
    this.team ??= request.headers.get(TEAM_HEADER);
    return this.app.fetch(request);
  }

  /** The stream container's control API, reached only through its api.internal intercept. */
  async workerApi(
    method: string,
    path: string,
    authorization: string,
    body: string,
  ): Promise<{ status: number; body: string }> {
    const request = new Request(new URL(path, 'http://api.internal'), {
      method,
      headers: { authorization, 'content-type': 'application/json' },
      ...(method === 'GET' || method === 'HEAD' ? {} : { body }),
    });
    const response = await this.workerApp.fetch(request);
    return { status: response.status, body: await response.text() };
  }

  override async alarm(): Promise<void> {
    await this.stream.alarm();
  }

  /** The public team page's view of the stream and schedule. */
  async publicState(teamId: string): Promise<PublicTeamState> {
    this.team ??= teamId;
    const stream = this.stream.view();
    const live = stream.state === 'live';
    const playback = live ? this.stream.viewPlayback() : null;
    const onAir = live && stream.onAirMatchId ? this.store.get(stream.onAirMatchId) : undefined;
    const upcoming = this.store
      .schedule(Date.now())
      .filter((match) => match.status === 'upcoming')
      .slice(0, UPCOMING_SHOWN);
    return {
      live,
      youtubeVideoId: live ? (stream.youtube?.broadcastId ?? null) : null,
      hlsUrl: playback?.hlsUrl ?? null,
      posterUrl: playback?.posterUrl ?? null,
      onAir: onAir && onAir.status !== 'ended' ? publicMatch(onAir) : null,
      upcoming: upcoming.map(publicMatch),
    };
  }

  /** An authenticated moderator has paused this team. End its broadcast without erasing its matches. */
  async stopForReview(teamId: string): Promise<void> {
    this.team ??= teamId;
    await this.stream.end('owner');
  }

  /** Account deletion: a stream broadcasting to one of these YouTube connections drops it. */
  async releaseConnections(teamId: string, connectionIds: string[]): Promise<void> {
    this.team ??= teamId;
    await this.stream.releaseConnections(connectionIds);
  }

  /** The team is being deleted: end its stream, delete its inputs, then drop all storage. */
  async erase(teamId: string): Promise<void> {
    this.team ??= teamId;
    await this.stream.erase();
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
  }

  /** The daily sweep: guards, an orphaned container, and the Stream inputs the team keeps. */
  async sweep(teamId: string): Promise<{ inputs: string[] }> {
    this.team ??= teamId;
    return this.stream.sweep();
  }
}
