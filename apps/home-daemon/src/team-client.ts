import { z } from 'zod';
import {
  SCOREBUG_STYLES,
  type ScorebugOverlay,
  type TeamScene,
  type WorkerStatusReport,
  type WorkerTeamState,
} from '@scorebug/protocol';

const REQUEST_TIMEOUT_MS = 2000;

const score = z.number().int().min(0).max(999);
const side = z.enum(['home', 'away']);
const team = z.object({
  name: z.string().min(1).max(256),
  shortName: z.string().min(1).max(64),
  color: z.string().max(32),
});
const overlay = z.object({
  style: z.enum(SCOREBUG_STYLES),
  label: z.string().max(256).nullable(),
  bestOf: z.union([z.literal(3), z.literal(5)]),
  teams: z.object({ home: team, away: team }),
  score: z.object({
    home: score,
    away: score,
    set: score.min(1),
    homeSets: score,
    awaySets: score,
  }),
  completedSets: z
    .array(z.object({ set: score.min(1), home: score, away: score, winner: side }))
    .max(5),
  serving: side.nullable(),
}) satisfies z.ZodType<ScorebugOverlay>;
const text = z.string().min(1).max(256);
const scene = z.discriminatedUnion('kind', [
  z.object({
    kind: z.literal('match'),
    revision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
    overlay,
  }),
  z.object({
    kind: z.literal('between'),
    showCamera: z.boolean(),
    card: z.discriminatedUnion('kind', [
      z.object({
        kind: z.literal('next'),
        title: text,
        scheduledAt: z.string().max(64).nullable(),
        detail: text.nullable(),
      }),
      z.object({ kind: z.literal('team'), name: text }),
    ]),
  }),
]) satisfies z.ZodType<TeamScene>;
/** Cloudflare Stream RTMPS only: the camera's playback and the view input's ingest. */
const rtmps = z
  .string()
  .max(4096)
  .url()
  .refine((value) => new URL(value).protocol === 'rtmps:');
const stateResponse = z.object({
  state: z
    .object({
      streamId: z.string().min(1).max(128),
      cameraUrl: rtmps.nullable(),
      publishUrl: rtmps,
      scene,
      serverTime: z.string().max(64),
    })
    .nullable() satisfies z.ZodType<WorkerTeamState | null>,
});

/**
 * The container's control API on the team object (`/v1/worker/*`, reached through the
 * api.internal intercept). Errors never carry a URL: the state holds stream keys.
 */
export class TeamClient {
  private readonly base: URL;

  constructor(
    base: string,
    private readonly token: string,
  ) {
    this.base = new URL(base.endsWith('/') ? base : `${base}/`);
  }

  /** The stream to run, or null when the team's stream is not starting or live. */
  async state(): Promise<WorkerTeamState | null> {
    const response = await this.request('v1/worker/state');
    if (!response.ok) {
      await response.body?.cancel();
      throw new Error(`worker_state_${response.status}`);
    }
    const parsed = stateResponse.safeParse(await response.json().catch(() => undefined));
    if (!parsed.success) throw new Error('worker_state_invalid');
    return parsed.data.state;
  }

  async status(report: WorkerStatusReport): Promise<void> {
    const response = await this.request('v1/worker/status', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(report),
    });
    await response.body?.cancel();
    if (!response.ok) throw new Error(`worker_status_${response.status}`);
  }

  private request(path: string, init: RequestInit = {}): Promise<Response> {
    return fetch(new URL(path, this.base), {
      ...init,
      headers: { ...init.headers, authorization: `Bearer ${this.token}` },
      signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
    });
  }
}
