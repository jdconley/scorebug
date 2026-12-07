import type { Score, Teams } from './messages.js';
import type { ScorebugStyle } from './scorebug.js';

export type Side = 'home' | 'away';
export type MatchRules = {
  bestOf: 3 | 5;
  pointsToWin: number;
  decidingPointsToWin: number;
  winBy: number;
  pointCap: number | null;
};
export type SetResult = {
  set: number;
  home: number;
  away: number;
  winner: Side;
  overrideReason: string | null;
};
export type ScoringFrame = { score: Score; completedSets: SetResult[] };
export type ScoringState = ScoringFrame & {
  status: 'active' | 'ended';
  history: ScoringFrame[];
  endReason: string | null;
};
/** The stored scoring state with undo history, for a scorer rebuilding its offline view. */
export type ScoringStateResponse = { revision: number; scoring: ScoringState };
export type ScoringOperation =
  | { type: 'award_point'; side: Side }
  | { type: 'undo' }
  | { type: 'end_set'; winner?: Side | undefined; overrideReason?: string | undefined }
  | { type: 'end_match'; reason: string };
export type MatchOperation =
  | ScoringOperation
  | { type: 'take_over' }
  /**
   * Starts an upcoming match: from any scoring device, which takes the scorer seat. On an active
   * match only the scorer may send it; either way it puts the match on air.
   */
  | { type: 'start_match' }
  /** Presentation only: changes the broadcast graphic, never score or undo history. */
  | { type: 'set_scorebug_style'; style: ScorebugStyle };
export type MatchCommand = {
  commandId: string;
  gameId: string;
  deviceId: string;
  expectedRevision: number;
  scorerEpoch: number;
  issuedAt: string;
  operation: MatchOperation;
};
/** Upcoming until started (`start_match` or its first point), ended when scoring ends. */
export type MatchStatus = 'upcoming' | 'active' | 'ended';
export type MatchSnapshot = {
  id: string;
  createdAt: string;
  revision: number;
  teams: Teams;
  rules: MatchRules;
  score: Score;
  completedSets: SetResult[];
  status: MatchStatus;
  endReason: string | null;
  canUndo: boolean;
  scorer: { deviceId: string; epoch: number };
  scorebugStyle: ScorebugStyle;
  /**
   * Set point reached under the match rules: prompt the scorer to confirm with
   * `end_set`. Further points remain allowed and recompute this.
   */
  pendingSetEnd: { winner: Side } | null;
  scheduledAt: string | null;
  /** Position on the team's schedule; timed matches still sort by time first. */
  order: number;
  tournament: string | null;
  court: string | null;
  startedAt: string | null;
  endedAt: string | null;
};
export type CommandOutcome = {
  commandId: string;
  accepted: boolean;
  error: string | null;
  snapshot: MatchSnapshot;
};
export type MatchCredential = {
  gameId: string;
  deviceId: string;
  role: 'score';
  token: string;
};

/** A match's name everywhere it is shown: `<home> vs <away>`. */
export function matchTitle(match: { teams: Teams }): string {
  return `${match.teams.home.name} vs ${match.teams.away.name}`;
}
