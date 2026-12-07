/**
 * The camera phone's live stream health, sent with its heartbeats while it publishes. Packet
 * counters are cumulative for one publishing attempt (one SRT connection).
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
