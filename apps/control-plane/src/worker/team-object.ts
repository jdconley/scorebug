import { DurableObject } from 'cloudflare:workers';
import { Hono } from 'hono';
import { createMiddleware } from 'hono/factory';
import { zValidator } from '@hono/zod-validator';
import { z } from 'zod';
import { normalizeInviteCode } from '@scorebug/protocol';
import { MatchStore } from '../matches-store.js';
import { RedeemGuard } from '../rate-limit.js';
import { inviteRedeemRoutes } from '../routes/invites.js';
import { matchesRoutes, type MatchAccess } from '../routes/matches.js';
import { durableObjectSql } from '../sql-durable.js';
import type { Env } from './env.js';
import { mediaAdapters, type StreamContainer } from './media-adapters.js';
import { routeCodeHash } from './state.js';
import { CONTAINER_TIMEOUT_MS, TeamStream, TeamStreamError, WORKER_TOKEN } from './team-stream.js';

/** Set only by the Worker, after it checked team membership. Stripped from client requests. */
export const MEMBER_HEADER = 'x-scorebug-member';
/** Set only by the Worker with MEMBER_HEADER: `owner` or `member`. Stripped from clients. */
export const ROLE_HEADER = 'x-scorebug-role';
/** Set by the Worker on every forwarded request: the team this object belongs to. */
export const TEAM_HEADER = 'x-scorebug-team';
export const MATCH_CODE_PURPOSE = 'route-code';
/** Set by the Worker from Cloudflare's client location: the broadcast title's date. */
export const TIMEZONE_HEADER = 'x-scorebug-timezone';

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
    const result = await stream.start(c.req.header(TIMEZONE_HEADER) ?? null);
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

type Exports = Record<string, (options: { props: unknown }) => Fetcher>;

/** The object's own container (`containers` in wrangler.jsonc), if the runtime has one. */
function durableContainer(
  ctx: DurableObjectState,
  team: () => string | null,
): StreamContainer | null {
  const container = ctx.container;
  if (!container) return null;
  return {
    get running() {
      return container.running;
    },
    async start(env) {
      const exports = (ctx as unknown as { exports: Exports }).exports;
      const image = container.images.base;
      if (!image) throw new Error('container_image_missing');
      // The only intercept: the container's control API. Stream (RTMPS) is direct, and
      // nothing in the container holds a credential for the team object.
      await container.interceptOutboundHttp(
        'api.internal',
        exports.WorkerApi!({ props: { teamId: team() } }),
      );
      container.start({ image, instance: 'standard-4', enableInternet: true, env });
      await container.setInactivityTimeout(CONTAINER_TIMEOUT_MS);
      ctx.waitUntil(
        container
          .monitor()
          .catch((error: unknown) => console.warn('container_exited', String(error)))
          // A crash is restarted by the next alarm; bring it forward.
          .finally(() => ctx.storage.setAlarm(Date.now() + 1000)),
      );
    },
    async destroy() {
      if (container.running) await container.destroy();
    },
    renew: (timeoutMs) => container.setInactivityTimeout(timeoutMs),
  };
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
    app.route('/v1/invites', inviteRedeemRoutes(this.store, new RedeemGuard()));
    app.notFound((c) => c.json({ error: 'not_found' }, 404));
    this.app = app;

    this.workerApp = new Hono();
    this.workerApp.use('*', async (c, next) => {
      if (c.req.header('authorization') !== `Bearer ${WORKER_TOKEN}`)
        return c.json({ error: 'unauthorized' }, 401);
      await next();
    });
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
