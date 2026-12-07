import {
  matchTitle,
  scorebugOverlay,
  type MatchSnapshot,
  type NextCard,
  type TeamScene,
  type WorkerStatusReport,
  type WorkerTeamState,
} from '@scorebug/protocol';
import type { MatchStore } from '../matches-store.js';
import type { StreamRow } from './team-stream.js';

/** Between matches: the next match, else the team. */
export function nextCard(next: MatchSnapshot | undefined, teamName: string): NextCard {
  if (!next) return { kind: 'team', name: teamName };
  return {
    kind: 'next',
    title: matchTitle(next),
    scheduledAt: next.scheduledAt,
    detail: [next.court, next.tournament].filter(Boolean).join(' · ') || null,
  };
}

/** The on-air match's scorebug, else the between-matches card. */
export function teamScene(
  row: Pick<StreamRow, 'onAirMatchId' | 'showCamera'>,
  store: MatchStore,
  teamName: string,
): TeamScene {
  const onAir = row.onAirMatchId ? store.get(row.onAirMatchId) : undefined;
  if (onAir) return { kind: 'match', revision: onAir.revision, overlay: scorebugOverlay(onAir) };
  return {
    kind: 'between',
    showCamera: row.showCamera,
    card: nextCard(store.nextMatch(row.onAirMatchId), teamName),
  };
}

/** What the container composes and where; null unless the stream is starting or live. */
export function workerTeamState(
  row: StreamRow,
  store: MatchStore,
  now: number,
): WorkerTeamState | null {
  const view = row.inputs.view;
  if ((row.state !== 'starting' && row.state !== 'live') || !row.streamId || !view) return null;
  return {
    streamId: row.streamId,
    cameraUrl: row.inputs.camera?.readUrl ?? null,
    publishUrl: view.ingestUrl,
    scene: teamScene(row, store, row.teamName ?? 'Scorebug'),
    serverTime: new Date(now).toISOString(),
  };
}

/**
 * The container's status for the running stream (any other stream's is ignored). Its first
 * live output makes a starting stream live. True when that happened.
 */
export function recordWorkerStatus(
  row: Pick<StreamRow, 'state' | 'streamId' | 'workerStatus'>,
  report: WorkerStatusReport,
  now: number,
): boolean {
  if ((row.state !== 'starting' && row.state !== 'live') || report.streamId !== row.streamId)
    return false;
  row.workerStatus = { report, at: now };
  if (row.state !== 'starting' || report.output !== 'live') return false;
  row.state = 'live';
  return true;
}
