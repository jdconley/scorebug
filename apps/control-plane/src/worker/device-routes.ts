import { Hono } from 'hono';
import { zValidator } from '@hono/zod-validator';
import { z } from 'zod';
import type { CameraHeartbeat, StreamStatsReport, WorkerStatusReport } from '@scorebug/protocol';
import type { MatchAccess } from '../routes/matches.js';
import { MAX_FRAME_BYTES } from './team-frames.js';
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
const frameQuery = z.object({ deviceId, epoch: z.coerce.number().pipe(epoch) });
const previewQuery = z.object({ fps: z.enum(['1', '2']).transform((v) => Number(v) as 1 | 2) });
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
  // The camera uploads its latest preview JPEG; any member's device fetches it. Never log bytes.
  app.put('/frame', zValidator('query', frameQuery), async (c) => {
    const phone = c.req.valid('query');
    if (!stream.isCurrentCamera(phone.deviceId, phone.epoch))
      return c.json({ error: 'not_camera' }, 409);
    if (Number(c.req.header('content-length') ?? 0) > MAX_FRAME_BYTES)
      return c.json({ error: 'invalid_frame' }, 400);
    const bytes = new Uint8Array(await c.req.arrayBuffer());
    if (
      bytes.length < 2 ||
      bytes.length > MAX_FRAME_BYTES ||
      bytes[0] !== 0xff ||
      bytes[1] !== 0xd8
    )
      return c.json({ error: 'invalid_frame' }, 400);
    stream.frames.put({ bytes, ...phone });
    return c.json({ preview: stream.frames.wanted() });
  });
  app.get('/frame', zValidator('query', previewQuery), (c) => {
    stream.frames.ask(c.req.valid('query').fps);
    const frame = stream.frames.latest();
    if (!frame) return c.body(null, 204);
    const etag = `"${frame.seq}"`;
    c.header('ETag', etag);
    if (c.req.header('if-none-match') === etag) return c.body(null, 304);
    c.header('Content-Type', 'image/jpeg');
    c.header('X-Frame-Age-Ms', String(stream.frames.ageMs(frame)));
    return c.body(frame.bytes as Uint8Array<ArrayBuffer>);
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
