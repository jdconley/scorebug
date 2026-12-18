import { randomUUID } from 'node:crypto';
import type {
  CameraHeartbeat,
  CameraState,
  StreamState,
  StreamStatsReport,
  TeamCamera,
  TeamStreamView,
  VideoProfileName,
  WorkerStatusReport,
  WorkerTeamState,
} from '@scorebug/protocol';
import type { MatchChange, MatchStore } from '../matches-store.js';
import type { SqlDb } from '../sql.js';
import { streamHealth } from '../stream-health.js';
import { raiseAlert } from './alerts.js';
import { containerInstanceForProfile, defaultVideoProfile } from './billing.js';
import { Channels } from './channels.js';
import type { Env } from './env.js';
import type { MediaAdapters, StreamContainer } from './media-adapters.js';
import { posterUrl, StreamError, teamInputName, type InputKind, type LiveInput } from './stream.js';
import { cameraState, claimCamera, isCamera, recordHeartbeat } from './team-camera.js';
import { TeamFrames } from './team-frames.js';
import { recordWorkerStatus, workerTeamState } from './team-scene.js';
import { YouTubeError, type LiveStreamInfo } from './youtube.js';

/**
 * Not a secret. The container reaches the team object only at http://api.internal/, through
 * an outbound intercept registered for this team's container, so it holds no credential. The
 * container's config still requires a bearer value.
 */
export const WORKER_TOKEN = 'outbound-intercept-only-not-a-secret';

/** Safety cap from stream start; owners get a warning before it and can extend it. */
export const MAX_STREAM_MS = 14 * 60 * 60 * 1000;
export const WARNING_MS = 30 * 60 * 1000;
export const EXTEND_MS = 2 * 60 * 60 * 1000;
export const ALARM_MS = 30 * 1000;
/** The container reports every 2 s. Not live this long after the start, or silent this long
 * while live, means the stream is stuck. */
export const STALLED_MS = 5 * 60 * 1000;
/** The platform stops a container the team object stops renewing (every alarm) after this. */
export const CONTAINER_TIMEOUT_MS = 5 * 60 * 1000;
/**
 * Stream refuses to delete a recording for ~20 s after its broadcast ends. The cleanup runs
 * this long after an end, and again (up to RECORDINGS_TRIES in all) while any are pending.
 */
export const RECORDINGS_DELAY_MS = 2 * 60 * 1000;
export const RECORDINGS_TRIES = 3;

export type StartRefusal =
  | 'stream_live'
  | 'busy'
  | 'container_unavailable'
  | 'stream_unavailable'
  | 'youtube_needs_reconnect'
  | 'youtube_live_disabled'
  | 'youtube_unavailable'
  | 'stream_limit_reached'
  | 'team_limit_reached';
/** Refusals that are our fault or a provider's, not the team's to fix: the owner hears. */
const FAILED_STARTS: Partial<Record<StartRefusal, string>> = {
  container_unavailable: 'The container runtime was not available.',
  stream_unavailable: 'Cloudflare Stream refused or did not answer.',
  youtube_unavailable: 'YouTube refused or did not answer.',
};
export type StartResult = { ok: true } | { ok: false; error: StartRefusal };
/** Why a stream ended: its owner ended it, it hit the cap, or its team was deleted. */
export type EndReason = 'owner' | 'time_limit' | 'team_deleted';

export class TeamStreamError extends Error {
  constructor(readonly code: 'stream_off') {
    super(code);
  }
}

type StreamBroadcast = {
  id: string;
  watchUrl: string;
  connectionId: string;
  channelTitle: string;
  channelThumbnail: string | null;
};

export type StreamStartOptions = {
  timeZone: string | null;
  videoProfile?: VideoProfileName;
  maxStreamMs?: number;
  trial?: boolean;
};

/** The team's one stream row. Times are epoch milliseconds. */
export type StreamRow = {
  streamId: string | null;
  state: StreamState;
  startedAt: number | null;
  endsAt: number | null;
  /** The active stream's video profile, kept across crash restarts. */
  videoProfile: VideoProfileName | null;
  /** The team's current match; kept while the stream is off, for rollover and naming. */
  onAirMatchId: string | null;
  showCamera: boolean;
  teamName: string | null;
  /** Persistent Stream inputs: created on first use, deleted only with the team. */
  inputs: { camera: LiveInput | null; view: LiveInput | null };
  broadcast: StreamBroadcast | null;
  /** The Stream live output from the view input to the broadcast's YouTube stream. */
  outputUid: string | null;
  /** The team camera claim; survives the stream starting and ending. */
  camera: TeamCamera | null;
  /** The camera's latest stats, received at `at`. */
  stats: { report: StreamStatsReport; at: number } | null;
  /** Dropped packets in the report before `stats`, when it was the same publishing attempt. */
  previousDropped: number | null;
  /** The container's latest status for this stream, received at `at`. */
  workerStatus: { report: WorkerStatusReport; at: number } | null;
  /**
   * The view input's recordings are deleted once the alarm passes `dueAt`; `attempts` have run.
   * Kept across stream starts: a new stream's recording is in progress and gets skipped.
   */
  recordings: { dueAt: number; attempts: number } | null;
};

const OFF: Pick<
  StreamRow,
  | 'streamId'
  | 'state'
  | 'startedAt'
  | 'endsAt'
  | 'videoProfile'
  | 'broadcast'
  | 'outputUid'
  | 'stats'
  | 'previousDropped'
  | 'workerStatus'
> = {
  streamId: null,
  state: 'off',
  startedAt: null,
  endsAt: null,
  videoProfile: null,
  broadcast: null,
  outputUid: null,
  stats: null,
  previousDropped: null,
  workerStatus: null,
};

/** Operations that score; on an active match they take the air only when nothing is on air. */
const SCORING = new Set(['award_point', 'undo', 'end_set', 'end_match']);

export type TeamStreamDeps = {
  sql: SqlDb;
  store: MatchStore;
  env: Env;
  adapters: MediaAdapters;
  container: StreamContainer | null;
  team: () => string | null;
  setAlarm: (at: number) => void;
  now?: () => number;
};

/** `<tournament> · <Team>`, else `<Team> · <Mon D>` in the viewer's time zone. */
export function broadcastTitle(
  teamName: string,
  tournament: string | null | undefined,
  timeZone: string | null,
  at: number,
): string {
  if (tournament) return `${tournament} · ${teamName}`;
  const day = (zone: string) =>
    new Intl.DateTimeFormat('en-US', { month: 'short', day: 'numeric', timeZone: zone }).format(at);
  let date: string;
  try {
    date = day(timeZone ?? 'UTC');
  } catch {
    date = day('UTC');
  }
  return `${teamName} · ${date}`;
}

/** Runs bodies one at a time, in order. */
class Lock {
  private tail: Promise<unknown> = Promise.resolve();
  run<T>(body: () => Promise<T>): Promise<T> {
    const result = this.tail.then(body, body);
    this.tail = result.catch(() => undefined);
    return result;
  }
}

const iso = (ms: number | null) => (ms === null ? null : new Date(ms).toISOString());

/**
 * A team's one stream, all day: two persistent Stream inputs (the camera phone's and the
 * container's composed view), one container while the stream runs, and a YouTube broadcast
 * fed by a Stream live output when the team has a channel. Lives in the TeamObject; its row
 * shares the object's SQLite with the match store.
 */
export class TeamStream {
  private readonly now: () => number;
  /** The camera's latest preview frame and who asked for it: memory only. */
  readonly frames = new TeamFrames(() => this.now());
  /** Start, end, the alarm and teardown: one at a time, across their network calls. */
  private readonly lock = new Lock();
  private readonly inputsLock = new Lock();

  constructor(private readonly deps: TeamStreamDeps) {
    this.now = deps.now ?? Date.now;
    deps.sql.exec(
      'CREATE TABLE IF NOT EXISTS team_stream(id INTEGER PRIMARY KEY CHECK(id=1), data TEXT NOT NULL)',
    );
  }

  // -------------------------------------------------------------------- row

  private load(): StreamRow {
    const row = this.deps.sql.get<{ data: string }>('SELECT data FROM team_stream WHERE id=1');
    if (row) {
      const parsed = JSON.parse(row.data) as StreamRow;
      return { ...parsed, videoProfile: parsed.videoProfile ?? null };
    }
    return {
      ...OFF,
      onAirMatchId: null,
      showCamera: false,
      teamName: null,
      inputs: { camera: null, view: null },
      camera: null,
      recordings: null,
    };
  }
  private save(row: StreamRow): void {
    this.deps.sql.run(
      `INSERT INTO team_stream(id,data) VALUES(1,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data`,
      JSON.stringify(row),
    );
  }
  /** Read, change and write synchronously, so no other request's change is lost. */
  private update(change: (row: StreamRow) => void): StreamRow {
    const row = this.load();
    change(row);
    this.save(row);
    return row;
  }

  private get channels(): Channels {
    return new Channels(this.deps.env.DB, this.deps.env.SERVER_SECRET, this.now);
  }
  private get team(): string {
    const team = this.deps.team();
    if (!team) throw new Error('team_unknown');
    return team;
  }
  private get cap(): number {
    const cap = Number.parseInt(this.deps.env.LIVE_STREAM_CAP ?? '5', 10);
    return Number.isSafeInteger(cap) && cap >= 0 ? cap : 5;
  }

  // ------------------------------------------------------------------- view

  view(): TeamStreamView {
    const row = this.load();
    const running = row.state === 'starting' || row.state === 'live';
    return {
      id: row.streamId,
      state: row.state,
      startedAt: iso(row.startedAt),
      endsAt: iso(row.endsAt),
      endingSoon: running && row.endsAt !== null && row.endsAt - this.now() <= WARNING_MS,
      onAirMatchId: row.onAirMatchId,
      nextMatchId: this.deps.store.nextMatch(row.onAirMatchId)?.id ?? null,
      showCameraBetweenMatches: row.showCamera,
      camera: row.camera,
      health: running
        ? streamHealth({
            stats: row.stats,
            previousDropped: row.previousDropped,
            worker: row.workerStatus,
            now: this.now(),
          })
        : null,
      youtube: row.broadcast
        ? {
            broadcastId: row.broadcast.id,
            watchUrl: row.broadcast.watchUrl,
            channelTitle: row.broadcast.channelTitle,
            channelThumbnail: row.broadcast.channelThumbnail,
          }
        : null,
      posterUrl:
        row.state === 'live' && row.inputs.view?.playbackUrl
          ? posterUrl(row.inputs.view.playbackUrl, 360)
          : null,
      ...(running && row.videoProfile ? { videoProfile: row.videoProfile } : {}),
    };
  }

  // ----------------------------------------------------------------- on air

  /**
   * The store's `onApplied`, inside the command's transaction. Starting a match (or scoring
   * its first point) puts it on air; scoring an active match does only when nothing is on air;
   * a match that ends leaves the air.
   */
  applyMatchChange({ match, operation, started, ended }: MatchChange): void {
    const row = this.load();
    let onAir = row.onAirMatchId;
    if (
      operation.type === 'start_match' ||
      started ||
      (onAir === null && SCORING.has(operation.type))
    )
      onAir = match.id;
    if (ended && onAir === match.id) onAir = null;
    if (onAir === row.onAirMatchId) return;
    row.onAirMatchId = onAir;
    this.save(row);
  }

  // ----------------------------------------------------------------- camera

  /**
   * Any member's phone takes over the camera: epoch + 1; the old camera hears `moved`. The
   * claim is taken as it arrives, before any await, so the later of two claims always wins.
   */
  async claimCamera(deviceId: string, deviceName: string): Promise<CameraState> {
    const { epoch } = this.update((next) => {
      claimCamera(next, deviceId, deviceName, this.now());
    }).camera!;
    this.frames.clear();
    console.log('camera_claimed', epoch);
    const teamName = await this.teamName();
    const row = this.update((next) => {
      next.teamName = teamName;
    });
    // A claim that arrived meanwhile has the camera now: this phone hears `moved`.
    return this.cameraState(row, { deviceId, epoch }, teamName);
  }

  /**
   * Every 2 s from the camera phone, with its stats while it publishes. Only the current
   * camera's heartbeat is written; a moved phone's changes nothing.
   */
  async heartbeat(heartbeat: CameraHeartbeat): Promise<CameraState> {
    const row = this.load();
    const current = recordHeartbeat(row, heartbeat, this.now());
    if (current) this.save(row);
    if (current && heartbeat.stats)
      console.log(
        JSON.stringify({
          event: 'stream_stats',
          teamId: this.deps.team(),
          streamId: row.streamId,
          deviceId: heartbeat.deviceId,
          ...heartbeat.stats,
        }),
      );
    return this.cameraState(row, heartbeat, row.teamName ?? (await this.teamName()));
  }

  /** Whether this phone and epoch are the team's current camera. */
  isCurrentCamera(deviceId: string, epoch: number): boolean {
    return isCamera(this.load(), deviceId, epoch);
  }

  private cameraState(
    row: StreamRow,
    phone: { deviceId: string; epoch: number },
    teamName: string,
  ): CameraState {
    return cameraState(row, phone, {
      store: this.deps.store,
      teamName,
      stream: this.view(),
      preview: this.frames.wanted(),
      now: this.now(),
    });
  }

  // -------------------------------------------------------------- container

  /** The container's stream: where to read and push, and what to show. Null unless running. */
  workerState(): WorkerTeamState | null {
    return workerTeamState(this.load(), this.deps.store, this.now());
  }

  /** The container's status. Ignored unless it is this stream's; the first live one goes live. */
  workerStatus(report: WorkerStatusReport): void {
    // Off, or another stream's container: nothing to record.
    if (report.streamId !== this.load().streamId) return;
    let live = false;
    this.update((next) => {
      live = recordWorkerStatus(next, report, this.now());
    });
    if (live) console.log('team_stream_live', report.streamId);
  }

  // ----------------------------------------------------------------- inputs

  /** The team's camera and view inputs, created on first use and kept in the row. */
  ensureInputs(): Promise<{ camera: LiveInput; view: LiveInput }> {
    return this.inputsLock.run(async () => ({
      camera: await this.ensureInput('camera'),
      view: await this.ensureInput('view'),
    }));
  }

  /** What the team page plays: the view input's HLS manifest and a still of it. */
  viewPlayback(): { hlsUrl: string; posterUrl: string } | null {
    const playbackUrl = this.load().inputs.view?.playbackUrl;
    const poster = playbackUrl ? posterUrl(playbackUrl, 720) : null;
    return playbackUrl && poster ? { hlsUrl: playbackUrl, posterUrl: poster } : null;
  }

  private async ensureInput(kind: InputKind): Promise<LiveInput> {
    const stream = this.deps.adapters.stream;
    const stored = this.load().inputs[kind];
    // Still there? Someone may have deleted it in the dashboard.
    const current = stored ? await stream.input(stored.uid) : null;
    if (stored && !current) console.warn('stream_input_missing', kind, stored.uid);
    let input =
      current ??
      (await stream.createInput(teamInputName(this.team, kind), { record: kind === 'view' }));
    // Viewers play the view input's recording as they watch: it must record.
    if (kind === 'view' && !input.recording)
      input = (await stream.setRecording(input.uid, true)) ?? { ...input, recording: true };
    this.update((row) => {
      row.inputs[kind] = input;
    });
    return input;
  }

  // ------------------------------------------------------------------ start

  /**
   * Any member starts the stream. Needs no camera and no YouTube; with a team channel it
   * makes the stream's broadcast and the live output that feeds it. A refusal undoes
   * everything it made.
   */
  start(options: StreamStartOptions | string | null): Promise<StartResult> {
    const normalized: StreamStartOptions =
      typeof options === 'string' || options === null ? { timeZone: options } : options;
    return this.lock.run(() => this.startNow(normalized));
  }

  private async startNow(options: StreamStartOptions): Promise<StartResult> {
    if (this.load().state !== 'off') return { ok: false, error: 'stream_live' };
    if (!this.deps.container) {
      this.alertFailedStart('container_unavailable');
      return { ok: false, error: 'container_unavailable' };
    }
    const videoProfile = options.videoProfile ?? defaultVideoProfile(this.deps.env);
    const maxStreamMs = options.maxStreamMs ?? MAX_STREAM_MS;
    const undo: (() => Promise<void>)[] = [];
    const unwind = async () => {
      for (const step of undo.reverse())
        await step().catch((cause: unknown) => console.error('stream_undo_failed', String(cause)));
    };
    const refuse = async (error: StartRefusal): Promise<StartResult> => {
      await unwind();
      console.warn('team_stream_refused', error);
      this.alertFailedStart(error);
      return { ok: false, error };
    };
    try {
      let inputs: { camera: LiveInput; view: LiveInput };
      try {
        inputs = await this.ensureInputs();
        // An output an earlier end failed to remove would push to the channel twice.
        const stream = this.deps.adapters.stream;
        for (const output of await stream.outputs(inputs.view.uid))
          await stream.deleteOutput(inputs.view.uid, output.uid);
      } catch (error) {
        if (error instanceof StreamError) return await refuse('stream_unavailable');
        throw error;
      }
      // Full service: refuse before touching YouTube. claimSlot below is the real gate.
      if ((await this.channels.liveCount()) >= this.cap) return await refuse('busy');
      const now = this.now();
      const streamId = randomUUID();
      const teamName = await this.teamName();
      const store = this.deps.store;
      const onAir = this.load().onAirMatchId;
      const match = (onAir ? store.get(onAir) : undefined) ?? store.nextMatch(onAir);
      const title = broadcastTitle(teamName, match?.tournament, options.timeZone, now);
      const youtube = await this.openBroadcast(title, now);
      if ('refusal' in youtube) return await refuse(youtube.refusal);
      let outputUid: string | null = null;
      if (youtube.broadcast) {
        const broadcast = youtube.broadcast;
        undo.push(() => this.endBroadcast(broadcast));
        try {
          outputUid = await this.deps.adapters.stream.addOutput(
            inputs.view.uid,
            youtube.stream.rtmpsUrl,
            youtube.stream.streamKey,
          );
        } catch (error) {
          if (error instanceof StreamError) return await refuse('stream_unavailable');
          throw error;
        }
        const output = outputUid;
        undo.push(() => this.removeOutput(inputs.view.uid, output));
      }
      if (!(await this.channels.claimSlot(streamId, this.team, this.cap)))
        return await refuse('busy');
      undo.push(() => this.channels.releaseSlot(streamId));
      if (options.trial) {
        await this.deps.env.DB.prepare(
          'UPDATE teams SET trial_used_at=coalesce(trial_used_at,?), last_streamed_at=? WHERE id=?',
        )
          .bind(now, now, this.team)
          .run();
      } else {
        await this.deps.env.DB.prepare('UPDATE teams SET last_streamed_at=? WHERE id=?')
          .bind(now, this.team)
          .run();
      }
      this.update((row) => {
        Object.assign(row, OFF, {
          streamId,
          state: 'starting',
          startedAt: now,
          endsAt: now + maxStreamMs,
          videoProfile,
          teamName,
          broadcast: youtube.broadcast,
          outputUid,
        });
      });
      // Started: from here the alarm and end clean up, not the refusal path.
      undo.length = 0;
      this.deps.setAlarm(now + ALARM_MS);
      await this.startContainer();
      console.log(
        'team_stream_started',
        streamId,
        videoProfile,
        youtube.broadcast ? 'youtube' : 'view_only',
      );
      return { ok: true };
    } catch (error) {
      await unwind();
      this.alert('stream failed to start', 'It stopped with an unexpected error.');
      throw error;
    }
  }

  /** Tell the service's owner about this team's stream, at most hourly for one `key`. */
  private alert(problem: string, detail: string, key = `stream:${this.deps.team()}`): void {
    const { env } = this.deps;
    const describe = async () => {
      const name = await this.teamName().catch(() => 'unknown team');
      return {
        key,
        subject: `${problem}: ${name}`,
        text: `${detail}\n\nTeam: ${name}\n${env.PUBLIC_URL}/admin#team-${this.deps.team()}`,
      };
    };
    raiseAlert(env, describe());
  }
  private alertFailedStart(error: StartRefusal): void {
    const detail = FAILED_STARTS[error];
    if (detail) this.alert('stream failed to start', detail);
    if (error === 'busy')
      this.alert(
        'stream refused, service full',
        `All ${this.cap} live streams (LIVE_STREAM_CAP) are in use, so this team could not start.`,
        'busy',
      );
  }

  private async teamName(): Promise<string> {
    const row = await this.deps.env.DB.prepare('SELECT name FROM teams WHERE id=?')
      .bind(this.team)
      .first<{ name: string }>();
    return row?.name ?? this.load().teamName ?? 'Scorebug';
  }

  /**
   * The stream's broadcast on the team channel, bound to the channel's YouTube stream. No
   * broadcast when the team has no channel; a refusal when the channel cannot go live.
   */
  private async openBroadcast(
    title: string,
    now: number,
  ): Promise<
    | { refusal: StartRefusal }
    | { broadcast: null }
    | { broadcast: StreamBroadcast; stream: LiveStreamInfo }
  > {
    const channels = this.channels;
    const team = await channels.teamChannel(this.team);
    if (!team) return { broadcast: null };
    const { connection } = team;
    if (connection.status === 'needs_reconnect') return { refusal: 'youtube_needs_reconnect' };
    if (!team.refreshToken) {
      await channels.setStatus(connection.id, 'needs_reconnect');
      return { refusal: 'youtube_needs_reconnect' };
    }
    const youtube = this.deps.adapters.youtube;
    try {
      const token = await youtube.accessToken(team.refreshToken);
      let stream =
        connection.stream_id && team.ingestUrl
          ? await youtube.stream(token, connection.stream_id)
          : null;
      if (!stream) {
        // Deleted in YouTube Studio, or connected before live streaming was enabled.
        if (!(await youtube.liveEnabled(token))) {
          await channels.setStatus(connection.id, 'live_disabled');
          return { refusal: 'youtube_live_disabled' };
        }
        stream = await youtube.createStream(token);
        await channels.setStream(connection.id, stream);
      } else if (connection.status !== 'ready') {
        await channels.setStatus(connection.id, 'ready');
      }
      const created = await youtube.createBroadcast(token, {
        title,
        scheduledStartTime: new Date(now).toISOString(),
      });
      const broadcast: StreamBroadcast = {
        id: created.id,
        watchUrl: created.watchUrl,
        connectionId: connection.id,
        channelTitle: connection.channel_title,
        channelThumbnail: connection.channel_thumbnail,
      };
      try {
        await youtube.bind(token, broadcast.id, stream.id);
      } catch (error) {
        await this.endBroadcast(broadcast);
        throw error;
      }
      return { broadcast, stream };
    } catch (error) {
      if (!(error instanceof YouTubeError)) throw error;
      console.warn('youtube_start_failed', error.code, error.reason ?? '');
      if (error.code === 'invalid_grant') {
        await channels.setStatus(connection.id, 'needs_reconnect');
        return { refusal: 'youtube_needs_reconnect' };
      }
      if (error.code === 'live_streaming_not_enabled') {
        await channels.setStatus(connection.id, 'live_disabled');
        return { refusal: 'youtube_live_disabled' };
      }
      return { refusal: 'youtube_unavailable' };
    }
  }

  private containerEnv(videoProfile: VideoProfileName): Record<string, string> {
    const env = this.deps.env;
    return {
      CONTROL_PLANE_URL: 'http://api.internal/',
      HOME_TOKEN: WORKER_TOKEN,
      VIDEO_PROFILE: videoProfile,
      SCORE_DELAY_MS: env.SCORE_DELAY_MS || '7000',
      LOG_LEVEL: 'info',
    };
  }

  private async startContainer(): Promise<void> {
    const container = this.deps.container;
    if (!container || container.running) return;
    const videoProfile = this.load().videoProfile ?? defaultVideoProfile(this.deps.env);
    try {
      await container.start(this.containerEnv(videoProfile), {
        instance: containerInstanceForProfile(videoProfile),
      });
    } catch (error) {
      // The alarm tries again; the row says it should be running.
      console.error('container_start_failed', String(error));
      this.alert('stream container did not start', 'It is tried again every 30 seconds.');
    }
  }

  // ------------------------------------------------------------ owner controls

  /** Owners only. Ends the stream; the persistent inputs stay. Off already: nothing to do. */
  end(reason: EndReason): Promise<void> {
    return this.lock.run(() => this.endNow(reason));
  }

  private async endNow(reason: EndReason): Promise<void> {
    const row = this.load();
    if (row.state === 'off') return;
    this.update((next) => {
      next.state = 'ending';
    });
    // Every step runs even when one before it failed: a failure is logged and the end carries on.
    const step = async (name: string, body: () => Promise<void>) => {
      try {
        await body();
      } catch (error) {
        console.error('team_stream_end_failed', name, String(error));
      }
    };
    const container = this.deps.container;
    await step('container', async () => {
      if (container?.running) await container.stop();
    });
    const view = row.inputs.view;
    if (row.outputUid && view)
      await step('output', () => this.removeOutput(view.uid, row.outputUid!));
    if (row.broadcast) {
      const broadcast = row.broadcast;
      await step('broadcast', () => this.endBroadcast(broadcast));
    }
    if (row.streamId) {
      const streamId = row.streamId;
      await step('slot', () => this.channels.releaseSlot(streamId));
    }
    // The recording only exists to play while live. Stream will not delete it until it has
    // finished, so the alarm does that a little later.
    const dueAt = this.now() + RECORDINGS_DELAY_MS;
    this.update((next) => {
      Object.assign(next, OFF);
      next.recordings = { dueAt, attempts: 0 };
    });
    this.deps.setAlarm(dueAt);
    console.log('team_stream_ended', row.streamId, reason);
  }

  /** Owners only: `endsAt` moves to two hours past the later of itself and now. */
  extend(): void {
    const state = this.load().state;
    if (state !== 'starting' && state !== 'live') throw new TeamStreamError('stream_off');
    const now = this.now();
    this.update((row) => {
      row.endsAt = Math.max(row.endsAt ?? now, now) + EXTEND_MS;
    });
  }

  /** Owners only: "Show camera between matches". */
  setShowCamera(on: boolean): void {
    this.update((row) => {
      row.showCamera = on;
    });
  }

  // ---------------------------------------------------------------- outputs

  /** Returns how many recordings Stream would not delete yet. */
  private async deleteRecordings(inputUid: string): Promise<number> {
    const { deleted, pending } = await this.deps.adapters.stream.deleteRecordings(inputUid);
    if (deleted > 0) console.log('stream_recordings_deleted', deleted);
    return pending;
  }

  /** The alarm's cleanup: delete the recordings once due; retry while some are in progress. */
  private async cleanRecordings(): Promise<void> {
    const due = this.load().recordings;
    const view = this.load().inputs.view;
    if (!due) return;
    if (this.now() < due.dueAt) {
      // An early alarm must not drop the cleanup. While live, the guard's own alarm replaces this.
      this.deps.setAlarm(due.dueAt);
      return;
    }
    const attempts = due.attempts + 1;
    let pending = 0;
    if (view) {
      try {
        pending = await this.deleteRecordings(view.uid);
      } catch (error) {
        console.error('recordings_cleanup_failed', String(error));
        pending = 1;
      }
    }
    const retry = pending > 0 && attempts < RECORDINGS_TRIES;
    if (pending > 0 && !retry) console.error('recordings_pending', this.team);
    const dueAt = this.now() + RECORDINGS_DELAY_MS;
    this.update((row) => {
      row.recordings = retry ? { dueAt, attempts } : null;
    });
    if (retry) this.deps.setAlarm(dueAt);
  }

  private async removeOutput(inputUid: string, outputUid: string): Promise<void> {
    try {
      await this.deps.adapters.stream.deleteOutput(inputUid, outputUid);
    } catch (error) {
      // The next start and the daily sweep remove outputs left on the view input.
      console.error('stream_output_delete_failed', String(error));
    }
  }

  private async endBroadcast(broadcast: StreamBroadcast): Promise<void> {
    const channels = this.channels;
    const connection = await channels.connection(broadcast.connectionId);
    const refreshToken = connection ? await channels.refreshToken(connection) : null;
    if (!connection || !refreshToken) {
      console.error('youtube_end_skipped', broadcast.id);
      return;
    }
    try {
      const youtube = this.deps.adapters.youtube;
      await youtube.endBroadcast(await youtube.accessToken(refreshToken), broadcast.id);
    } catch (error) {
      if (!(error instanceof YouTubeError)) throw error;
      console.error('youtube_end_failed', error.code, broadcast.id);
      if (error.code === 'invalid_grant')
        await channels.setStatus(connection.id, 'needs_reconnect');
    }
  }

  // ----------------------------------------------------------------- guards

  /**
   * Every 30 s while the stream is not off (and once more to clean up its recordings): end it at `endsAt`, renew the container (or
   * restart it after a crash) and the live slot, and finish an end that was interrupted.
   */
  alarm(): Promise<void> {
    return this.lock.run(() => this.alarmNow());
  }

  private async alarmNow(): Promise<void> {
    await this.cleanRecordings();
    const row = this.load();
    const now = this.now();
    if (row.state === 'off') return;
    const capped = row.endsAt !== null && now >= row.endsAt;
    if (row.state === 'ending' || capped) {
      if (capped) console.error('team_stream_time_limit', row.streamId);
      await this.endNow(capped ? 'time_limit' : 'owner');
      return;
    }
    this.deps.setAlarm(now + ALARM_MS);
    const container = this.deps.container;
    if (container && !container.running) {
      console.warn('container_restart', row.streamId);
      this.alert('stream died and is restarting', 'Its container exited while the stream was on.');
      await this.startContainer();
    } else {
      await container?.renew(CONTAINER_TIMEOUT_MS);
      const heard = row.state === 'starting' ? row.startedAt : (row.workerStatus?.at ?? null);
      if (heard !== null && now - heard >= STALLED_MS) {
        console.error('team_stream_stalled', row.streamId, row.state);
        this.alert(
          row.state === 'starting' ? 'stream never went live' : 'stream went silent',
          `Its container is running but has ${row.state === 'starting' ? 'had no live output since the start' : 'not reported'} for ${STALLED_MS / 60_000} minutes or more.`,
        );
      }
    }
    if (row.streamId && !(await this.channels.claimSlot(row.streamId, this.team, this.cap)))
      console.error('team_stream_slot_lost', row.streamId);
  }

  /**
   * These YouTube connections are going away (their owner deleted the account). The stream
   * keeps running to its view input; its broadcast ends while the token still works and the
   * live output goes.
   */
  releaseConnections(connectionIds: string[]): Promise<void> {
    return this.lock.run(async () => {
      const row = this.load();
      if (!row.broadcast || !connectionIds.includes(row.broadcast.connectionId)) return;
      if (row.outputUid && row.inputs.view)
        await this.removeOutput(row.inputs.view.uid, row.outputUid);
      await this.endBroadcast(row.broadcast);
      this.update((next) => {
        next.broadcast = null;
        next.outputUid = null;
      });
      console.log('team_stream_channel_released', row.streamId);
    });
  }

  /** The team is being deleted: end the stream and delete both persistent inputs. */
  erase(): Promise<void> {
    return this.lock.run(async () => {
      await this.endNow('team_deleted');
      const { inputs } = this.load();
      for (const input of [inputs.camera, inputs.view]) {
        if (!input) continue;
        try {
          await this.deps.adapters.stream.deleteInput(input.uid);
        } catch (error) {
          // The daily sweep deletes it: no team keeps it any more.
          console.error('stream_delete_failed', String(error));
        }
      }
      this.update((row) => {
        row.inputs = { camera: null, view: null };
      });
    });
  }

  /**
   * Daily sweep: run the guards; while off, stop a container and remove outputs nothing
   * wants; name the inputs kept.
   */
  async sweep(): Promise<{ inputs: string[] }> {
    await this.alarm();
    await this.lock.run(async () => {
      const { state, inputs } = this.load();
      if (state !== 'off') return;
      const container = this.deps.container;
      if (container?.running) {
        console.error('sweep_orphan_container', this.deps.team() ?? 'unknown');
        await container
          .stop()
          .catch((error: unknown) => console.error('sweep_container_failed', String(error)));
      }
      // An output a failed end left on the idle view input.
      if (inputs.view) {
        const view = inputs.view;
        for (const output of await this.deps.adapters.stream.outputs(view.uid)) {
          console.error('sweep_orphan_output', view.uid, output.uid);
          await this.removeOutput(view.uid, output.uid);
        }
        // Recordings a failed end left behind.
        await this.deleteRecordings(view.uid).catch((error: unknown) =>
          console.error('sweep_recordings_failed', String(error)),
        );
      }
    });
    const { inputs } = this.load();
    return { inputs: [inputs.camera, inputs.view].flatMap((input) => (input ? [input.uid] : [])) };
  }
}
