/** A local recording survives changes to scoring and broadcasting. */
export type RecordingStatus = 'recording' | 'stopped' | 'interrupted';
export type RecordingAssociation = {
  gameId: string;
  recordingId: string;
  deviceId: string;
  startedAt: string;
  updatedAt: string;
  status: RecordingStatus;
  sequence: number;
};
export type RecordingReport = {
  recordingId: string;
  sequence: number;
  status: RecordingStatus;
  startedAt: string;
};
/**
 * The capture phone's live stream health, sent every few seconds while it streams. The server
 * only logs it: it is for diagnosing a stream afterwards and never changes match or media state.
 * Packet counters are cumulative for one publishing attempt (one SRT connection).
 */
export type StreamStatsReport = {
  publishingAttemptId: string;
  rung: '360p' | '540p' | '720p' | '1080p';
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
export type BroadcastSelection = {
  workerId: string;
  outputId: string;
  captureDeviceId: string;
  recordingId: string;
};
export type MediaBroadcast = {
  desired: 'running' | 'stopped';
  generation: number;
  selection: BroadcastSelection | null;
};
export type MediaSnapshot = {
  gameId: string;
  recordings: RecordingAssociation[];
  broadcast: MediaBroadcast;
};
/** What a start command selects; the server fills in its worker and output. */
export type BroadcastSelectionRequest = Pick<BroadcastSelection, 'captureDeviceId' | 'recordingId'>;
export type BroadcastOperation =
  { type: 'start'; selection: BroadcastSelectionRequest } | { type: 'stop' };
export type BroadcastCommand = {
  commandId: string;
  gameId: string;
  expectedGeneration: number;
  issuedAt: string;
  operation: BroadcastOperation;
};
export type BroadcastOutcome = {
  commandId: string;
  accepted: boolean;
  error: string | null;
  snapshot: MediaSnapshot;
};
