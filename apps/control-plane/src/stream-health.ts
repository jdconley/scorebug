import type { StreamHealth, StreamStatsReport, WorkerStatusReport } from '@scorebug/protocol';

/** A report older than this is not current. */
export const HEALTH_FRESH_MS = 10_000;
/** Send backlog (unacknowledged video) that makes a stream fair, then poor. */
export const FAIR_BACKLOG_MS = 500;
export const POOR_BACKLOG_MS = 1500;

export type HealthInput = {
  /** The camera phone's latest stats and when they arrived. */
  stats: { report: StreamStatsReport; at: number } | null;
  /** Dropped packets in the camera's previous report of the same publishing attempt. */
  previousDropped: number | null;
  /** The container's latest status and when it arrived. */
  worker: { report: WorkerStatusReport; at: number } | null;
  now: number;
};

/**
 * How viewers are getting the stream, from the camera's stats and the container's status:
 * offline without both (fresh) or when the container has no camera; poor when the output is
 * not live, the camera is at its lowest rung, video backs up 1.5 s or is being dropped; fair
 * at 540p or a 0.5 s backlog; else good.
 */
export function streamHealth({ stats, previousDropped, worker, now }: HealthInput): StreamHealth {
  const fresh = <T extends { at: number }>(entry: T | null) =>
    entry && now - entry.at <= HEALTH_FRESH_MS ? entry : null;
  const camera = fresh(stats)?.report ?? null;
  const container = fresh(worker)?.report ?? null;
  const newest = Math.max(stats?.at ?? -Infinity, worker?.at ?? -Infinity);
  const summary = (status: StreamHealth['status']): StreamHealth => ({
    status,
    rung: camera?.rung ?? null,
    backlogMs: camera?.senderBufferMs ?? null,
    updatedAt: Number.isFinite(newest) ? new Date(newest).toISOString() : null,
  });
  if (!camera || !container || container.camera !== 'connected') return summary('offline');
  const dropping = previousDropped !== null && camera.droppedPackets > previousDropped;
  if (
    container.output !== 'live' ||
    camera.rung === '360p' ||
    camera.senderBufferMs >= POOR_BACKLOG_MS ||
    dropping
  )
    return summary('poor');
  if (camera.rung === '540p' || camera.senderBufferMs >= FAIR_BACKLOG_MS) return summary('fair');
  return summary('good');
}
