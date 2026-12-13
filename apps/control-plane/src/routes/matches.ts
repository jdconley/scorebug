import { Hono, type Context, type MiddlewareHandler } from 'hono';
import { createMiddleware } from 'hono/factory';
import { zValidator } from '@hono/zod-validator';
import { z } from 'zod';
import {
  SCOREBUG_STYLES,
  type MatchCredential,
  type ScheduleResponse,
  type TeamStreamView,
} from '@scorebug/protocol';
import { inviteRoutes } from './invites.js';
import { defaultShortName } from '../scoring.js';
import { MatchStore, MatchStoreError } from '../matches-store.js';

const id = z
  .string()
  .min(1)
  .max(128)
  .regex(/^[A-Za-z0-9_-]+$/);
// Screen public scoreboard labels before they can appear on a watch page.
export function safeLabel(value: string) {
  const text = value.normalize('NFKC').replace(/[\u200B-\u200F\u202A-\u202E\u2060-\u206F]/gu, '');
  return !/(?:https?:\/\/|www\.|\b(?:porn|xxx|nudes|fuck|shit|bitch|rape|kill yourself)\b)/iu.test(
    text,
  );
}
export const teamName = z.string().trim().min(1).max(80).refine(safeLabel);
// Scorebug label: at most 8 characters (code points); defaults from the name.
export const teamShortName = z
  .string()
  .trim()
  .min(1)
  .refine(safeLabel)
  .refine((value) => Array.from(value).length <= 8, {
    message: 'Short name must be at most 8 characters',
  });
export const teamColor = z.string().regex(/^#[0-9a-fA-F]{6}$/);
const team = z
  .object({
    name: teamName,
    shortName: teamShortName.optional(),
    color: teamColor,
  })
  .strict()
  .transform(({ shortName, ...value }) => ({
    ...value,
    shortName: shortName ?? defaultShortName(value.name),
  }));
const rules = z
  .object({
    bestOf: z.union([z.literal(3), z.literal(5)]),
    pointsToWin: z.number().int().min(1).max(99),
    decidingPointsToWin: z.number().int().min(1).max(99),
    winBy: z.number().int().min(1).max(10),
    pointCap: z.number().int().max(199).nullable(),
  })
  .strict()
  .refine(
    (value) =>
      value.pointCap === null ||
      value.pointCap >= Math.max(value.pointsToWin, value.decidingPointsToWin),
    { message: 'Point cap must be at least both set targets' },
  );
const teams = z.object({ home: team, away: team }).strict();
/** Stored in UTC so times sort as written. */
const scheduledAt = z.iso
  .datetime({ offset: true })
  .transform((value) => new Date(value).toISOString())
  .nullable();
const startedAt = z.iso
  .datetime({ offset: true })
  .transform((value) => new Date(value).toISOString());
const detail = teamName.nullable();
/** Path segments under /v1/matches that are routes, not match IDs. */
const RESERVED_IDS = new Set(['schedule', 'order']);
const create = z
  .object({
    id: id.refine((value) => !RESERVED_IDS.has(value), { message: 'Reserved match ID' }),
    deviceId: id,
    teams,
    rules,
    scorebugStyle: z.enum(SCOREBUG_STYLES).optional(),
    /** Start it now rather than add it to the schedule. */
    start: z.boolean(),
    /** When it really started, for a match scored offline; only with `start`. */
    startedAt: startedAt.optional(),
    scheduledAt: scheduledAt.optional(),
    tournament: detail.optional(),
    court: detail.optional(),
  })
  .strict()
  .refine((value) => value.start || value.startedAt === undefined, {
    message: 'startedAt needs start: true',
    path: ['startedAt'],
  });
const edit = z
  .object({
    teams: teams.optional(),
    rules: rules.optional(),
    scheduledAt: scheduledAt.optional(),
    tournament: detail.optional(),
    court: detail.optional(),
  })
  .strict();
const operation = z.discriminatedUnion('type', [
  z.object({ type: z.literal('award_point'), side: z.enum(['home', 'away']) }).strict(),
  z.object({ type: z.literal('undo') }).strict(),
  z
    .object({
      type: z.literal('end_set'),
      winner: z.enum(['home', 'away']).optional(),
      overrideReason: z.string().trim().min(1).max(500).optional(),
    })
    .strict(),
  z.object({ type: z.literal('end_match'), reason: z.string().trim().min(1).max(500) }).strict(),
  z.object({ type: z.literal('take_over') }).strict(),
  z.object({ type: z.literal('start_match') }).strict(),
  z.object({ type: z.literal('set_scorebug_style'), style: z.enum(SCOREBUG_STYLES) }).strict(),
]);
const command = z
  .object({
    commandId: id,
    gameId: id,
    deviceId: id,
    expectedRevision: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
    scorerEpoch: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
    issuedAt: z.iso.datetime(),
    operation,
  })
  .strict();
type Env = { Variables: { credential: Omit<MatchCredential, 'token'> } };

/**
 * Who may manage the schedule and join a match (bootstrap), who may mint join codes, and what
 * a join link looks like. The TeamObject trusts the team member the Worker vouches for.
 */
export type MatchAccess = {
  /** Guards create, edit, delete, order, schedule and join; 401 if absent. */
  bootstrap: MiddlewareHandler;
  /** Invite issuer for member-level callers, else undefined. */
  issuer(c: Context): string | undefined;
  joinLink(code: string): string;
  /** Called after a join code is minted or revoked, so it can be routed elsewhere. */
  onInvite?: {
    issued(i: { inviteId: string; code: string; gameId: string; expiresAt: string }): Promise<void>;
    revoked(i: { inviteId: string; gameId: string }): Promise<void>;
  };
};

/** `stream` is the team stream as it stands: schedule and match reads carry it. */
export function matchesRoutes(
  store: MatchStore,
  access: MatchAccess,
  stream: () => TeamStreamView,
) {
  const app = new Hono<Env>();
  app.use('*', async (c, next) => {
    c.header('Cache-Control', 'no-store');
    await next();
  });
  const bootstrap = access.bootstrap;
  const scoped = createMiddleware<Env>(async (c, next) => {
    const token = c.req.header('authorization')?.match(/^Bearer (.+)$/i)?.[1] ?? '';
    const gameId = c.req.param('id') ?? '';
    // A deleted match is gone, not forbidden.
    if (!store.get(gameId)) return c.json({ error: 'match_not_found' }, 404);
    const credential = store.authenticate(gameId, token);
    if (!credential) return c.json({ error: 'unauthorized' }, 401);
    c.set('credential', credential);
    await next();
  });
  const schedule = (): ScheduleResponse => ({
    matches: store.schedule(Date.now()),
    stream: stream(),
    defaultRules: store.defaultRules(),
    serverTime: new Date().toISOString(),
  });
  app.post('/', bootstrap, zValidator('json', create), (c) => {
    const body = c.req.valid('json');
    const snapshot = store.create(body);
    const credential = store.issueCredential(snapshot.id, body.deviceId);
    return c.json({ snapshot, credential, serverTime: new Date().toISOString() }, 201);
  });
  app.get('/schedule', bootstrap, (c) => c.json(schedule()));
  app.post(
    '/order',
    bootstrap,
    zValidator('json', z.object({ ids: z.array(id).max(200) }).strict()),
    (c) => {
      store.reorder(c.req.valid('json').ids);
      return c.json(schedule());
    },
  );
  app.patch('/:id', bootstrap, zValidator('json', edit), (c) =>
    c.json({
      snapshot: store.update(c.req.param('id'), c.req.valid('json')),
      serverTime: new Date().toISOString(),
    }),
  );
  app.delete('/:id', bootstrap, (c) => {
    store.remove(c.req.param('id'));
    return c.body(null, 204);
  });
  app.post('/:id/join', bootstrap, zValidator('json', z.object({ deviceId: id }).strict()), (c) => {
    const credential = store.issueCredential(c.req.param('id'), c.req.valid('json').deviceId);
    return c.json({
      credential,
      snapshot: store.get(credential.gameId),
      serverTime: new Date().toISOString(),
    });
  });
  app.get('/:id', scoped, (c) =>
    c.json({
      snapshot: store.get(c.req.param('id')),
      stream: stream(),
      serverTime: new Date().toISOString(),
    }),
  );
  app.get('/:id/scoring', scoped, (c) => {
    const state = store.scoring(c.req.param('id'));
    return state ? c.json(state) : c.json({ error: 'match_not_found' }, 404);
  });
  app.post('/:id/commands', scoped, zValidator('json', command), (c) => {
    const body = c.req.valid('json');
    const credential = c.get('credential');
    if (body.deviceId !== credential.deviceId || body.gameId !== credential.gameId)
      return c.json({ error: 'forbidden' }, 403);
    const outcome = store.execute(body);
    return c.json({ ...outcome, stream: stream() }, outcome.accepted ? 200 : 409);
  });
  app.get('/:id/commands/:commandId', scoped, (c) => {
    const credential = c.get('credential');
    const outcome = store.receipt(credential.gameId, credential.deviceId, c.req.param('commandId'));
    return outcome
      ? c.json({ ...outcome, stream: stream() })
      : c.json({ error: 'command_not_found' }, 404);
  });
  app.route('/:id/invites', inviteRoutes(store, access));
  app.onError((error, c) => {
    if (error instanceof MatchStoreError)
      return c.json({ error: error.code }, error.code === 'match_not_found' ? 404 : 409);
    throw error;
  });
  return app;
}
