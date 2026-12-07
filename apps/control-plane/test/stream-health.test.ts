import { expect, it } from 'vitest';
import type { StreamStatsReport, WorkerStatusReport } from '@scorebug/protocol';
import { streamHealth } from '../src/stream-health.js';

const now = Date.parse('2026-12-07T18:00:00.000Z');
const base: StreamStatsReport = {
  publishingAttemptId: '0b6d8d1e-6a55-4c4e-9f2a-7f1c2b3a4d5e',
  rung: '1080p',
  thermal: 'nominal',
  rttMs: 40,
  sendRateMbps: 6,
  senderBufferMs: 100,
  sentPackets: 1000,
  retransmittedPackets: 3,
  droppedPackets: 0,
  queueDropped: 0,
};
const stats = (over: Partial<StreamStatsReport> = {}, at = now - 1000) => ({
  report: { ...base, rung: '1080p' as const, senderBufferMs: 100, droppedPackets: 0, ...over },
  at,
});
const worker = (over: Partial<WorkerStatusReport> = {}, at = now - 1000) => ({
  report: {
    streamId: 's',
    output: 'live' as const,
    camera: 'connected' as const,
    frames: 9,
    ...over,
  },
  at,
});
const status = (input: Partial<Parameters<typeof streamHealth>[0]>) =>
  streamHealth({ stats: stats(), previousDropped: 0, worker: worker(), now, ...input }).status;

it('is good on a clean 1080p stream', () => {
  expect(streamHealth({ stats: stats(), previousDropped: 0, worker: worker(), now }).status).toBe(
    'good',
  );
  expect(status({ stats: stats({ rung: '720p', senderBufferMs: 499 }) })).toBe('good');
  // No earlier report to compare with: drops so far are not new.
  expect(status({ stats: stats({ droppedPackets: 4 }), previousDropped: null })).toBe('good');
});

it('is fair at 540p or a 500 ms backlog', () => {
  expect(status({ stats: stats({ rung: '540p' }) })).toBe('fair');
  expect(status({ stats: stats({ senderBufferMs: 500 }) })).toBe('fair');
  expect(status({ stats: stats({ senderBufferMs: 1499 }) })).toBe('fair');
});

it('is poor at 360p, 1500 ms, new drops, or no output', () => {
  expect(status({ stats: stats({ rung: '360p' }) })).toBe('poor');
  expect(status({ stats: stats({ senderBufferMs: 1500 }) })).toBe('poor');
  expect(status({ stats: stats({ droppedPackets: 3 }), previousDropped: 2 })).toBe('poor');
  expect(status({ stats: stats({ droppedPackets: 2 }), previousDropped: 2 })).toBe('good');
  expect(status({ worker: worker({ output: 'starting' }) })).toBe('poor');
  expect(status({ worker: worker({ output: 'retrying' }) })).toBe('poor');
});

it('is offline without fresh stats or camera at the container', () => {
  expect(status({ stats: stats({}, now - 11_000) })).toBe('offline');
  expect(status({ stats: stats({}, now - 10_000) })).toBe('good');
  expect(status({ stats: null })).toBe('offline');
  expect(status({ worker: worker({ camera: 'absent' }) })).toBe('offline');
  expect(status({ worker: null })).toBe('offline');
  expect(status({ worker: worker({}, now - 11_000) })).toBe('offline');
});

it('reports rung, backlog and the newest report time', () => {
  expect(streamHealth({ stats: stats(), previousDropped: 0, worker: worker(), now })).toEqual({
    status: 'good',
    rung: '1080p',
    backlogMs: 100,
    updatedAt: new Date(now - 1000).toISOString(),
  });
  expect(
    streamHealth({
      stats: stats({ rung: '540p', senderBufferMs: 700 }, now - 4000),
      previousDropped: 0,
      worker: worker({}, now - 2000),
      now,
    }),
  ).toEqual({
    status: 'fair',
    rung: '540p',
    backlogMs: 700,
    updatedAt: new Date(now - 2000).toISOString(),
  });
  // Nothing heard yet.
  expect(streamHealth({ stats: null, previousDropped: null, worker: null, now })).toEqual({
    status: 'offline',
    rung: null,
    backlogMs: null,
    updatedAt: null,
  });
  // Stale stats are not current: no rung or backlog to show.
  expect(
    streamHealth({ stats: stats({}, now - 60_000), previousDropped: 0, worker: worker(), now }),
  ).toEqual({
    status: 'offline',
    rung: null,
    backlogMs: null,
    updatedAt: new Date(now - 1000).toISOString(),
  });
});
