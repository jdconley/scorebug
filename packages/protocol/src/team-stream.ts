import type { TeamPlanView, VideoProfileName } from './billing.js';
import type { MatchRules, MatchSnapshot } from './matches.js';
import type { ScorebugOverlay } from './scorebug.js';

/** One stream per team, all day: off, starting (container coming up), live, or ending. */
export type StreamState = 'off' | 'starting' | 'live' | 'ending';
export type StreamRung = '360p' | '540p' | '720p' | '1080p';

/** How viewers are getting the stream; null while the stream is off. */
export type StreamHealth = {
  status: 'good' | 'fair' | 'poor' | 'offline';
  rung: StreamRung | null;
  backlogMs: number | null;
  updatedAt: string | null;
};

/** The team's camera phone: the latest claim wins. */
export type TeamCamera = {
  deviceId: string;
  deviceName: string;
  epoch: number;
  lastSeenAt: string | null;
};

/** The stream's YouTube broadcast, while it has one. */
export type StreamYouTube = {
  broadcastId: string;
  watchUrl: string;
  channelTitle: string;
  channelThumbnail: string | null;
};

export type TeamStreamView = {
  id: string | null;
  state: StreamState;
  startedAt: string | null;
  endsAt: string | null;
  /** Within 30 minutes of `endsAt`: owners can extend. */
  endingSoon: boolean;
  onAirMatchId: string | null;
  nextMatchId: string | null;
  showCameraBetweenMatches: boolean;
  camera: TeamCamera | null;
  health: StreamHealth | null;
  youtube: StreamYouTube | null;
  /** A still of the live video (360 px high); null unless the stream is live. */
  posterUrl: string | null;
  /** The active stream's video profile, when starting or live. */
  videoProfile?: VideoProfileName;
};

export type ScheduleResponse = {
  matches: MatchSnapshot[];
  stream: TeamStreamView;
  defaultRules: MatchRules | null;
  plan?: TeamPlanView;
  serverTime: string;
};

/**
 * The camera phone's live stream health, sent with its heartbeats while it publishes. Packet
 * counters are cumulative for one publishing attempt (one SRT connection).
 */
export type StreamStatsReport = {
  publishingAttemptId: string;
  rung: StreamRung;
  thermal: 'nominal' | 'fair' | 'serious' | 'critical';
  rttMs: number;
  sendRateMbps: number;
  /** Video sent but not yet acknowledged, in milliseconds. */
  senderBufferMs: number;
  sentPackets: number;
  retransmittedPackets: number;
  /** Video the phone gave up on: it reaches viewers damaged. */
  droppedPackets: number;
  /** Camera samples the hand-off queue dropped before the encoder. */
  queueDropped: number;
};

export type CameraHeartbeat = { deviceId: string; epoch: number; stats?: StreamStatsReport };

export type CameraState = {
  role: 'camera' | 'moved';
  /** The phone that took over, when `role` is moved. */
  movedTo: string | null;
  epoch: number;
  /** Only for the current camera while the stream is starting or live. */
  publishUrl: string | null;
  onAir: { matchId: string; title: string } | null;
  next: { matchId: string; title: string; scheduledAt: string | null } | null;
  teamName: string;
  stream: TeamStreamView;
  /** Set while a team device asked for a preview in the last 10 s: upload a frame at this rate. */
  preview: { fps: 1 | 2 } | null;
  /** Maximum video height (720 or 1080) for the active stream, when running. */
  maxVideoHeight?: number;
  serverTime: string;
};

/** What the container shows below the scorebug between matches. */
export type NextCard =
  | { kind: 'next'; title: string; scheduledAt: string | null; detail: string | null }
  | { kind: 'team'; name: string };

export type TeamScene =
  | { kind: 'match'; revision: number; overlay: ScorebugOverlay }
  | { kind: 'between'; showCamera: boolean; card: NextCard };

/** The container's view of its team stream (through the api.internal intercept). */
export type WorkerTeamState = {
  streamId: string;
  cameraUrl: string | null;
  publishUrl: string;
  scene: TeamScene;
  serverTime: string;
};

export type WorkerStatusReport = {
  streamId: string;
  output: 'starting' | 'live' | 'retrying';
  camera: 'connected' | 'absent';
  frames: number;
};
