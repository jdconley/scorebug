import { Hono } from 'hono';
import { zValidator } from '@hono/zod-validator';
import { z } from 'zod';
import type { CameraHeartbeat, StreamStatsReport, WorkerStatusReport } from '@scorebug/protocol';
import type { MatchAccess } from '../routes/matches.js';
import { WORKER_TOKEN, type TeamStream } from './team-stream.js';

/** The routes the stream's two devices call: the camera phone and the container. */

const deviceId = z.string().regex(/^[A-Za-z0-9_-]{1,128}$/);
const epoch = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const count = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const measure = z.number().nonnegative().max(1_000_000);
const streamStats = z
  .object({
    publishingAttemptId: z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/),
    rung: z.enum(['360p', '540p', '720p', '1080p']),
    thermal: z.enum(['nominal', 'fair', 'serious', 'critical']),
    rttMs: measure,
    sendRateMbps: measure,
    senderBufferMs: count,
    sentPackets: count,
    retransmittedPackets: count,
    droppedPackets: count,
    queueDropped: count,
  })
  .strict() satisfies z.ZodType<StreamStatsReport>;
const heartbeat = z.object({ deviceId, epoch, stats: streamStats.optional() }).strict();
const claim = z.object({ deviceId, deviceName: z.string().trim().min(1).max(60) }).strict();
const workerStatus = z
  .object({
    streamId: z.string().min(1).max(128),
    output: z.enum(['starting', 'live', 'retrying']),
    camera: z.enum(['connected', 'absent']),
    frames: count,
  })
  .strict() satisfies z.ZodType<WorkerStatusReport>;

/** /v1/camera: any member's phone claims the camera (the take-over) and sends heartbeats. */
export function cameraRoutes(stream: TeamStream, access: MatchAccess): Hono {
  const app = new Hono();
  app.use('*', access.bootstrap, async (c, next) => {
    c.header('Cache-Control', 'no-store');
    await next();
  });
  app.post('/', zValidator('json', claim), async (c) => {
    const { deviceId, deviceName } = c.req.valid('json');
    return c.json(await stream.claimCamera(deviceId, deviceName));
  });
  app.post('/heartbeat', zValidator('json', heartbeat), async (c) => {
    const { stats, ...phone } = c.req.valid('json');
    const body: CameraHeartbeat = stats ? { ...phone, stats } : phone;
    return c.json(await stream.heartbeat(body));
  });
  return app;
}

/**
 * /v1/worker: the container's control API, reached only through its api.internal intercept.
 * The bearer is not a secret (see WORKER_TOKEN) but is still required.
 */
export function workerRoutes(stream: TeamStream): Hono {
  const app = new Hono();
  app.use('*', async (c, next) => {
    if (c.req.header('authorization') !== `Bearer ${WORKER_TOKEN}`)
      return c.json({ error: 'unauthorized' }, 401);
    await next();
  });
  app.get('/state', (c) =>
    c.json({ state: stream.workerState(), serverTime: new Date().toISOString() }),
  );
  app.post('/status', zValidator('json', workerStatus), (c) => {
    stream.workerStatus(c.req.valid('json'));
    return c.body(null, 204);
  });
  return app;
}
