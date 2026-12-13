import { matchTitle, type CameraHeartbeat, type CameraState } from '@scorebug/protocol';
import type { MatchStore } from '../matches-store.js';
import type { StreamRow } from './team-stream.js';

/** The team camera claim: the latest phone to claim it is the camera. */
type CameraRow = Pick<StreamRow, 'camera' | 'stats' | 'previousDropped'>;

/**
 * Take-over: this phone becomes the team's camera with the next epoch. The previous camera's
 * stats go with it.
 */
export function claimCamera(row: CameraRow, deviceId: string, deviceName: string, now: number) {
  row.camera = {
    deviceId,
    deviceName,
    epoch: (row.camera?.epoch ?? 0) + 1,
    lastSeenAt: new Date(now).toISOString(),
  };
  row.stats = null;
  row.previousDropped = null;
}

export function isCamera(row: Pick<StreamRow, 'camera'>, deviceId: string, epoch: number): boolean {
  return row.camera?.deviceId === deviceId && row.camera.epoch === epoch;
}

/**
 * The current camera's heartbeat: it was seen now, and its stats (if it publishes) are the
 * stream's latest. Drops are compared within one publishing attempt only, whose counters
 * start again at zero. False, with nothing changed, for any other phone.
 */
export function recordHeartbeat(row: CameraRow, heartbeat: CameraHeartbeat, now: number): boolean {
  if (!row.camera || !isCamera(row, heartbeat.deviceId, heartbeat.epoch)) return false;
  row.camera.lastSeenAt = new Date(now).toISOString();
  if (heartbeat.stats) {
    const previous = row.stats?.report;
    row.previousDropped =
      previous?.publishingAttemptId === heartbeat.stats.publishingAttemptId
        ? previous.droppedPackets
        : null;
    row.stats = { report: heartbeat.stats, at: now };
  }
  return true;
}

/**
 * What a phone hears from the camera routes: whether it is still the camera, where to
 * publish (the camera only, while the stream runs), and what is on air and next.
 */
export function cameraState(
  row: Pick<StreamRow, 'camera' | 'state' | 'inputs' | 'onAirMatchId' | 'videoProfile'>,
  phone: { deviceId: string; epoch: number },
  context: {
    store: MatchStore;
    teamName: string;
    stream: CameraState['stream'];
    preview: CameraState['preview'];
    now: number;
  },
): CameraState {
  const camera = isCamera(row, phone.deviceId, phone.epoch);
  const running = row.state === 'starting' || row.state === 'live';
  const onAir = row.onAirMatchId ? context.store.get(row.onAirMatchId) : undefined;
  const next = context.store.nextMatch(row.onAirMatchId);
  const maxVideoHeight =
    running && row.videoProfile ? (row.videoProfile === '720p30' ? 720 : 1080) : undefined;
  return {
    role: camera ? 'camera' : 'moved',
    movedTo: camera ? null : (row.camera?.deviceName ?? null),
    epoch: row.camera?.epoch ?? 0,
    publishUrl: camera && running ? (row.inputs.camera?.publishUrl ?? null) : null,
    onAir: onAir ? { matchId: onAir.id, title: matchTitle(onAir) } : null,
    next: next
      ? { matchId: next.id, title: matchTitle(next), scheduledAt: next.scheduledAt }
      : null,
    teamName: context.teamName,
    stream: context.stream,
    preview: context.preview,
    ...(maxVideoHeight !== undefined ? { maxVideoHeight } : {}),
    serverTime: new Date(context.now).toISOString(),
  };
}
