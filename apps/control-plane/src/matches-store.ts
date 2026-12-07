import {
  createHash,
  createHmac,
  randomBytes,
  randomInt,
  randomUUID,
  timingSafeEqual,
} from 'node:crypto';
import type {
  CommandOutcome,
  InviteRedeemRequest,
  MatchCommand,
  MatchInvite,
  MatchCredential,
  MatchOperation,
  MatchRules,
  MatchSnapshot,
  MatchStatus,
  ScorebugStyle,
  ScoringState,
  ScoringStateResponse,
  Teams,
} from '@scorebug/protocol';
import {
  DEFAULT_SCOREBUG_STYLE,
  INVITE_CODE_ALPHABET,
  INVITE_CODE_LENGTH,
  normalizeInviteCode,
} from '@scorebug/protocol';
import { canonical } from './canonical-json.js';
import type { SqlDb } from './sql.js';
import {
  applyScoringOperation,
  initialScoringState,
  pendingSetEnd,
  ScoringError,
} from './scoring.js';

export type CreateMatch = {
  id: string;
  deviceId: string;
  teams: Teams;
  rules: MatchRules;
  scorebugStyle?: ScorebugStyle | undefined;
  /** Start it now (the creator scores it) rather than add it to the schedule as upcoming. */
  start: boolean;
  /**
   * When an offline-created match really started (ISO, UTC). Only with `start`; kept within
   * [now - QUEUED_COMMAND_MAX_AGE_MS, now]. Absent: the server's now.
   */
  startedAt?: string | undefined;
  scheduledAt?: string | null | undefined;
  tournament?: string | null | undefined;
  court?: string | null | undefined;
};
/** What may change while a match is upcoming. */
export type MatchEdit = {
  teams?: Teams | undefined;
  rules?: MatchRules | undefined;
  scheduledAt?: string | null | undefined;
  tournament?: string | null | undefined;
  court?: string | null | undefined;
};
/** An accepted operation (or a create that starts its match), seen inside its transaction. */
export type MatchChange = {
  match: MatchSnapshot;
  operation: MatchOperation;
  /** The operation made an upcoming match active. */
  started: boolean;
  /** The operation ended the match. */
  ended: boolean;
};
/** A database written by a newer schema is refused rather than misread. */
const SCHEMA_VERSION = 6;
/** Offline scoring queues commands until the network returns; the team stream's 14 h safety cap bounds it. */
export const QUEUED_COMMAND_MAX_AGE_MS = 14 * 60 * 60 * 1000;

/** A reported start time, kept within what a queued command could honestly claim. */
function startedAtFor(reported: string | undefined, now: number): string {
  const at = reported === undefined ? now : Date.parse(reported);
  return new Date(Math.min(now, Math.max(now - QUEUED_COMMAND_MAX_AGE_MS, at))).toISOString();
}
export const INVITE_TTL_MS = 6 * 60 * 60 * 1000;
/** The schedule keeps ended matches this long. */
const ENDED_KEPT_MS = 24 * 60 * 60 * 1000;
/** Match rows are JSON documents; the snapshot derives scoring state from `scoring`. */
type StoredMatch = Omit<
  MatchSnapshot,
  'score' | 'completedSets' | 'canUndo' | 'endReason' | 'status' | 'pendingSetEnd'
> & {
  scoring: ScoringState;
  creationRequest: string;
};
type InviteRow = {
  id: string;
  game_id: string;
  code_hash: string;
  created_at: number;
  expires_at: number;
  revoked_at: number | null;
};
export type MatchStoreOptions = {
  /** Called inside the command's transaction, so whatever it writes commits with it. */
  onApplied?: (change: MatchChange) => void;
};
export class MatchStoreError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}
const digest = (token: string) => createHash('sha256').update(token).digest('hex');
const matchesDigest = (stored: string, token: string) =>
  /^[a-f0-9]{64}$/.test(stored) &&
  timingSafeEqual(Buffer.from(stored, 'hex'), Buffer.from(digest(token), 'hex'));
function statusOf(match: StoredMatch): MatchStatus {
  if (match.scoring.status === 'ended') return 'ended';
  return match.startedAt === null ? 'upcoming' : 'active';
}
function snapshot(match: StoredMatch): MatchSnapshot {
  const status = statusOf(match);
  return {
    id: match.id,
    createdAt: match.createdAt,
    revision: match.revision,
    teams: match.teams,
    rules: match.rules,
    score: match.scoring.score,
    completedSets: match.scoring.completedSets,
    status,
    endReason: match.scoring.endReason,
    canUndo: status === 'active' && match.scoring.history.length > 0,
    scorer: match.scorer,
    scorebugStyle: match.scorebugStyle,
    pendingSetEnd: pendingSetEnd(match.scoring, match.rules),
    scheduledAt: match.scheduledAt,
    order: match.order,
    tournament: match.tournament,
    court: match.court,
    startedAt: match.startedAt,
    endedAt: match.endedAt,
  };
}
/** Next-match order: by time (untimed last), then schedule order, then creation. */
function nextFirst(a: MatchSnapshot, b: MatchSnapshot): number {
  const time = (match: MatchSnapshot) =>
    match.scheduledAt === null ? Infinity : Date.parse(match.scheduledAt);
  return time(a) - time(b) || a.order - b.order || a.createdAt.localeCompare(b.createdAt);
}

/** Synchronous transactions serialize all commands, including competing processes. */
export class MatchStore {
  /** Keys code hashes, so a copied database does not reveal short codes. */
  private readonly codeKey: Buffer;
  constructor(
    private readonly db: SqlDb,
    private readonly credentialKey: string,
    private readonly now: () => number = Date.now,
    private readonly options: MatchStoreOptions = {},
  ) {
    try {
      if (credentialKey.length < 16) throw new MatchStoreError('credential_key_too_short');
      // Durable Objects reject PRAGMA user_version, so the version lives in a table.
      db.exec('CREATE TABLE IF NOT EXISTS schema_meta(key TEXT PRIMARY KEY, value TEXT)');
      const version = db.get<{ value: string }>(
        "SELECT value FROM schema_meta WHERE key='version'",
      );
      const stored = Number(version?.value ?? 0);
      if (stored > SCHEMA_VERSION) throw new MatchStoreError('unsupported_database_version');
      this.transaction(() => {
        this.db.exec(`
          CREATE TABLE IF NOT EXISTS matches(id TEXT PRIMARY KEY, status TEXT NOT NULL, data TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS credentials(game_id TEXT NOT NULL REFERENCES matches(id), device_id TEXT NOT NULL,
            role TEXT NOT NULL, token_hash TEXT NOT NULL UNIQUE, PRIMARY KEY(game_id, device_id, role));
          CREATE TABLE IF NOT EXISTS commands(game_id TEXT NOT NULL REFERENCES matches(id), device_id TEXT NOT NULL,
            command_id TEXT NOT NULL, request TEXT NOT NULL, outcome TEXT NOT NULL, PRIMARY KEY(game_id, device_id, command_id));
          CREATE TABLE IF NOT EXISTS server_keys(name TEXT PRIMARY KEY, value TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS match_invites(id TEXT PRIMARY KEY, game_id TEXT NOT NULL REFERENCES matches(id),
            code_hash TEXT NOT NULL UNIQUE, created_by TEXT NOT NULL, created_at INTEGER NOT NULL,
            expires_at INTEGER NOT NULL, revoked_at INTEGER);
          CREATE TABLE IF NOT EXISTS invite_redemptions(game_id TEXT NOT NULL REFERENCES matches(id), device_id TEXT NOT NULL,
            invite_id TEXT NOT NULL REFERENCES match_invites(id), redeemed_at INTEGER NOT NULL, PRIMARY KEY(game_id,device_id));
        `);
        if (stored < 6) this.migrateToSchedule();
        this.setMeta('version', String(SCHEMA_VERSION));
        this.db.run(
          "INSERT OR IGNORE INTO server_keys(name,value) VALUES('hmac',?)",
          randomBytes(32).toString('base64url'),
        );
      });
      const key = db.get<{ value: string }>("SELECT value FROM server_keys WHERE name='hmac'")!;
      this.codeKey = Buffer.from(key.value, 'base64url');
    } catch (error) {
      db.close();
      throw error;
    }
  }
  close(): void {
    this.db.close();
  }
  /**
   * Version 6: matches form a schedule (upcoming, active, ended) and several may be active.
   * Per-match media (broadcasts, recordings, capture credentials, the team object's hosted
   * media) is gone. Existing matches were started when created and keep their creation order.
   */
  private migrateToSchedule(): void {
    this.db.exec(`
      DROP INDEX IF EXISTS one_active_match;
      DROP TABLE IF EXISTS recordings;
      DROP TABLE IF EXISTS media_broadcasts;
      DROP TABLE IF EXISTS media_commands;
      DROP TABLE IF EXISTS hosted_media;
    `);
    this.db.run("DELETE FROM credentials WHERE role<>'score'");
    const rows = this.db.all<{ id: string; data: string }>(
      'SELECT id,data FROM matches ORDER BY rowid',
    );
    rows.forEach((row, index) => {
      const { broadcast, output, ...old } = JSON.parse(row.data) as StoredMatch & {
        broadcast?: unknown;
        output?: unknown;
      };
      // An ended match ended with its last accepted command.
      const last = this.db.get<{ at: string }>(
        `SELECT json_extract(request,'$.issuedAt') AS at FROM commands
          WHERE game_id=? AND json_extract(outcome,'$.accepted') ORDER BY rowid DESC LIMIT 1`,
        row.id,
      );
      const endedAt = last ? new Date(last.at).toISOString() : old.createdAt;
      this.save({
        ...old,
        scheduledAt: null,
        order: index + 1,
        tournament: null,
        court: null,
        startedAt: old.createdAt,
        endedAt: old.scoring.status === 'ended' ? endedAt : null,
      });
    });
  }
  private setMeta(key: string, value: string): void {
    this.db.run(
      'INSERT INTO schema_meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      key,
      value,
    );
  }
  private transaction<T>(body: () => T): T {
    return this.db.transaction(body);
  }
  private codeHash(purpose: string, code: string): string {
    return createHmac('sha256', this.codeKey)
      .update(canonical([purpose, code]))
      .digest('hex');
  }
  private find(id: string): StoredMatch | undefined {
    const row = this.db.get<{ data: string }>('SELECT data FROM matches WHERE id=?', id);
    return row ? (JSON.parse(row.data) as StoredMatch) : undefined;
  }
  private load(id: string): StoredMatch {
    const match = this.find(id);
    if (!match) throw new MatchStoreError('match_not_found');
    return match;
  }
  private save(match: StoredMatch): void {
    this.db.run(
      'UPDATE matches SET status=?,data=? WHERE id=?',
      statusOf(match),
      JSON.stringify(match),
      match.id,
    );
  }
  private snapshots(where: string, ...params: string[]): MatchSnapshot[] {
    return this.db
      .all<{ data: string }>(`SELECT data FROM matches WHERE ${where}`, ...params)
      .map((row) => snapshot(JSON.parse(row.data) as StoredMatch));
  }
  /** The highest schedule position, leaving out the given matches. */
  private lastOrder(excluding: string[] = []): number {
    const row = this.db.get<{ last: number | null }>(
      `SELECT MAX(json_extract(data,'$.order')) AS last FROM matches
        WHERE id NOT IN (${excluding.map(() => '?').join(',')})`,
      ...excluding,
    );
    return row?.last ?? 0;
  }
  get(id: string): MatchSnapshot | undefined {
    const match = this.find(id);
    return match ? snapshot(match) : undefined;
  }
  /** Every match not ended, next first, then those ended in the last day, newest first. */
  schedule(now: number): MatchSnapshot[] {
    const ended = this.snapshots(
      "status='ended' AND json_extract(data,'$.endedAt')>=?",
      new Date(now - ENDED_KEPT_MS).toISOString(),
    ).sort((a, b) => b.endedAt!.localeCompare(a.endedAt!));
    return [...this.snapshots("status<>'ended'").sort(nextFirst), ...ended];
  }
  /** The match to play next: the first one not ended, other than `excluding` (the on-air one). */
  nextMatch(excluding: string | null): MatchSnapshot | undefined {
    return this.snapshots("status<>'ended'")
      .filter((match) => match.id !== excluding)
      .sort(nextFirst)[0];
  }
  /** The rules of the most recently created match: the format a new match starts from. */
  defaultRules(): MatchRules | null {
    const row = this.db.get<{ value: string }>(
      "SELECT value FROM schema_meta WHERE key='default_rules'",
    );
    return row ? (JSON.parse(row.value) as MatchRules) : null;
  }
  /** Full scoring state, with undo history, so an offline scorer can keep undoing locally. */
  scoring(id: string): ScoringStateResponse | undefined {
    const match = this.find(id);
    return match ? { revision: match.revision, scoring: match.scoring } : undefined;
  }
  create(input: CreateMatch): MatchSnapshot {
    return this.transaction(() => {
      const existing = this.find(input.id);
      if (existing) {
        if (existing.creationRequest !== canonical(input))
          throw new MatchStoreError('match_id_reused');
        return snapshot(existing);
      }
      const createdAt = new Date(this.now()).toISOString();
      const match: StoredMatch = {
        id: input.id,
        createdAt,
        teams: input.teams,
        rules: input.rules,
        revision: 0,
        scoring: initialScoringState(),
        scorer: { deviceId: input.deviceId, epoch: 1 },
        scorebugStyle: input.scorebugStyle ?? DEFAULT_SCOREBUG_STYLE,
        scheduledAt: input.scheduledAt ?? null,
        order: this.lastOrder() + 1,
        tournament: input.tournament ?? null,
        court: input.court ?? null,
        startedAt: input.start ? startedAtFor(input.startedAt, this.now()) : null,
        endedAt: null,
        creationRequest: canonical(input),
      };
      this.db.run(
        'INSERT INTO matches(id,status,data) VALUES(?,?,?)',
        match.id,
        statusOf(match),
        JSON.stringify(match),
      );
      this.setMeta('default_rules', JSON.stringify(input.rules));
      const created = snapshot(match);
      if (input.start)
        this.options.onApplied?.({
          match: created,
          operation: { type: 'start_match' },
          started: true,
          ended: false,
        });
      return created;
    });
  }
  /** Teams, rules and schedule details change only while the match is upcoming. */
  update(id: string, change: MatchEdit): MatchSnapshot {
    return this.transaction(() => {
      const match = this.load(id);
      if (statusOf(match) !== 'upcoming') throw new MatchStoreError('match_started');
      if (change.teams !== undefined) match.teams = change.teams;
      if (change.rules !== undefined) match.rules = change.rules;
      if (change.scheduledAt !== undefined) match.scheduledAt = change.scheduledAt;
      if (change.tournament !== undefined) match.tournament = change.tournament;
      if (change.court !== undefined) match.court = change.court;
      match.revision++;
      this.save(match);
      return snapshot(match);
    });
  }
  /** Deletes an upcoming match with its credentials, invites and command receipts. */
  remove(id: string): void {
    this.transaction(() => {
      if (statusOf(this.load(id)) !== 'upcoming') throw new MatchStoreError('match_started');
      this.db.run('DELETE FROM invite_redemptions WHERE game_id=?', id);
      this.db.run('DELETE FROM match_invites WHERE game_id=?', id);
      this.db.run('DELETE FROM credentials WHERE game_id=?', id);
      this.db.run('DELETE FROM commands WHERE game_id=?', id);
      this.db.run('DELETE FROM matches WHERE id=?', id);
    });
  }
  /** Puts these upcoming matches in this sequence, after every other match. */
  reorder(ids: string[]): void {
    this.transaction(() => {
      const matches = ids.map((id) => this.find(id));
      if (
        new Set(ids).size !== ids.length ||
        matches.some((match) => !match || statusOf(match) !== 'upcoming')
      )
        throw new MatchStoreError('invalid_order');
      const after = this.lastOrder(ids);
      matches.forEach((match, index) => {
        match!.order = after + 1 + index;
        match!.revision++;
        this.save(match!);
      });
    });
  }
  /** A scoring credential, the only kind there is. */
  issueCredential(gameId: string, deviceId: string): MatchCredential {
    return this.transaction(() => {
      this.load(gameId);
      return this.issueCredentialWithinTransaction(gameId, deviceId);
    });
  }
  private credential(gameId: string, deviceId: string): MatchCredential {
    // Deterministic per match and device, so a retried create or join gets the same token.
    const token = createHmac('sha256', this.credentialKey)
      .update(canonical(['scorebug-scoped-credential-v1', gameId, deviceId, 'score']))
      .digest('base64url');
    return { gameId, deviceId, role: 'score', token };
  }
  private issueCredentialWithinTransaction(gameId: string, deviceId: string): MatchCredential {
    const credential = this.credential(gameId, deviceId);
    this.db.run(
      `INSERT INTO credentials(game_id,device_id,role,token_hash) VALUES(?,?,'score',?)
        ON CONFLICT(game_id,device_id,role) DO UPDATE SET token_hash=excluded.token_hash`,
      gameId,
      deviceId,
      digest(credential.token),
    );
    return credential;
  }
  // ---------------------------------------------------------------- invites

  private inviteView(row: InviteRow): MatchInvite {
    const { count } = this.db.get(
      'SELECT COUNT(*) AS count FROM invite_redemptions WHERE invite_id=?',
      row.id,
    ) as { count: number };
    return {
      id: row.id,
      gameId: row.game_id,
      createdAt: new Date(row.created_at).toISOString(),
      expiresAt: new Date(row.expires_at).toISOString(),
      revokedAt: row.revoked_at === null ? null : new Date(row.revoked_at).toISOString(),
      redemptions: count,
    };
  }
  /** Multi-use until revoked, expired or the match ends. Returns the only copy of the code. */
  issueInvite(
    gameId: string,
    createdBy: string,
    ttlMs = INVITE_TTL_MS,
  ): { invite: MatchInvite; code: string } {
    if (!Number.isSafeInteger(ttlMs) || ttlMs < 60_000 || ttlMs > 24 * 60 * 60 * 1000)
      throw new MatchStoreError('invalid_ttl');
    return this.transaction(() => {
      if (this.load(gameId).scoring.status !== 'active') throw new MatchStoreError('match_ended');
      const now = this.now();
      const { count } = this.db.get(
        'SELECT COUNT(*) AS count FROM match_invites WHERE game_id=? AND revoked_at IS NULL AND expires_at>?',
        gameId,
        now,
      ) as { count: number };
      if (count >= 16) throw new MatchStoreError('invite_limit');
      for (let attempt = 0; attempt < 8; attempt++) {
        let code = '';
        for (let i = 0; i < INVITE_CODE_LENGTH; i++)
          code += INVITE_CODE_ALPHABET[randomInt(INVITE_CODE_ALPHABET.length)];
        const hash = this.codeHash('match-invite', code);
        if (this.db.get('SELECT 1 FROM match_invites WHERE code_hash=?', hash)) continue;
        const id = randomUUID();
        this.db.run(
          'INSERT INTO match_invites(id,game_id,code_hash,created_by,created_at,expires_at) VALUES(?,?,?,?,?,?)',
          id,
          gameId,
          hash,
          createdBy,
          now,
          now + ttlMs,
        );
        return { invite: this.inviteView(this.inviteRow(gameId, id)!), code };
      }
      throw new MatchStoreError('invite_code_exhausted');
    });
  }
  private inviteRow(gameId: string, inviteId: string): InviteRow | undefined {
    return this.db.get('SELECT * FROM match_invites WHERE game_id=? AND id=?', gameId, inviteId) as
      InviteRow | undefined;
  }
  listInvites(gameId: string): MatchInvite[] {
    return this.transaction(() => {
      this.load(gameId);
      return (
        this.db.all(
          'SELECT * FROM match_invites WHERE game_id=? ORDER BY created_at, rowid',
          gameId,
        ) as InviteRow[]
      ).map((row) => this.inviteView(row));
    });
  }
  /** Also removes the scoring credentials handed out through this invite. */
  revokeInvite(gameId: string, inviteId: string): MatchInvite {
    return this.transaction(() => {
      const row = this.inviteRow(gameId, inviteId);
      if (!row) throw new MatchStoreError('invite_not_found');
      if (row.revoked_at === null) {
        this.db.run('UPDATE match_invites SET revoked_at=? WHERE id=?', this.now(), inviteId);
        this.db.run(
          `DELETE FROM credentials WHERE game_id=? AND role='score' AND device_id IN
            (SELECT device_id FROM invite_redemptions WHERE invite_id=?)`,
          gameId,
          inviteId,
        );
      }
      return this.inviteView(this.inviteRow(gameId, inviteId)!);
    });
  }
  /** Unauthenticated: the code is the capability. Returns a per-match `score` credential. */
  redeemInvite(input: InviteRedeemRequest): {
    credential: MatchCredential;
    snapshot: MatchSnapshot;
  } {
    return this.transaction(() => {
      const code = normalizeInviteCode(input.code);
      if (!code) throw new MatchStoreError('invite_invalid');
      const hash = this.codeHash('match-invite', code);
      const row = this.db.get('SELECT * FROM match_invites WHERE code_hash=?', hash) as
        InviteRow | undefined;
      if (!row || !timingSafeEqual(Buffer.from(row.code_hash), Buffer.from(hash)))
        throw new MatchStoreError('invite_invalid');
      if (row.revoked_at !== null) throw new MatchStoreError('invite_revoked');
      if (this.now() >= row.expires_at) throw new MatchStoreError('invite_expired');
      if (this.load(row.game_id).scoring.status !== 'active')
        throw new MatchStoreError('match_ended');
      const redeemed = this.db.get(
        'SELECT 1 FROM invite_redemptions WHERE game_id=? AND device_id=?',
        row.game_id,
        input.deviceId,
      );
      // Invite device IDs must not alias the owner's or another device's existing credentials.
      if (
        !redeemed &&
        this.db.get(
          'SELECT 1 FROM credentials WHERE game_id=? AND device_id=?',
          row.game_id,
          input.deviceId,
        )
      )
        throw new MatchStoreError('device_id_taken');
      const credential = this.issueCredentialWithinTransaction(row.game_id, input.deviceId);
      this.db.run(
        `INSERT INTO invite_redemptions(game_id,device_id,invite_id,redeemed_at) VALUES(?,?,?,?)
          ON CONFLICT(game_id,device_id) DO UPDATE SET invite_id=excluded.invite_id`,
        row.game_id,
        input.deviceId,
        row.id,
        this.now(),
      );
      return { credential, snapshot: snapshot(this.load(row.game_id)) };
    });
  }
  authenticate(gameId: string, token: string): Omit<MatchCredential, 'token'> | undefined {
    const row = this.db.get<{ device_id: string }>(
      "SELECT device_id FROM credentials WHERE game_id=? AND role='score' AND token_hash=?",
      gameId,
      digest(token),
    );
    return row ? { gameId, deviceId: row.device_id, role: 'score' } : undefined;
  }
  receipt(gameId: string, deviceId: string, commandId: string): CommandOutcome | undefined {
    const row = this.db.get(
      'SELECT outcome FROM commands WHERE game_id=? AND device_id=? AND command_id=?',
      gameId,
      deviceId,
      commandId,
    ) as { outcome: string } | undefined;
    return row ? (JSON.parse(row.outcome) as CommandOutcome) : undefined;
  }
  execute(command: MatchCommand): CommandOutcome {
    return this.transaction(() => {
      const match = this.load(command.gameId);
      const request = canonical(command);
      const existing = this.db.get(
        'SELECT request,outcome FROM commands WHERE game_id=? AND device_id=? AND command_id=?',
        command.gameId,
        command.deviceId,
        command.commandId,
      ) as { request: string; outcome: string } | undefined;
      if (existing)
        return existing.request === request
          ? (JSON.parse(existing.outcome) as CommandOutcome)
          : {
              commandId: command.commandId,
              accepted: false,
              error: 'command_id_reused',
              snapshot: snapshot(match),
            };
      const operation = command.operation;
      const status = statusOf(match);
      // Taking the seat: a take-over, or starting an upcoming match from any scoring device.
      const seat =
        operation.type === 'take_over' ||
        (operation.type === 'start_match' && status === 'upcoming');
      let error: string | null = null;
      let started = false;
      let ended = false;
      const canScore = this.db.get(
        "SELECT 1 FROM credentials WHERE game_id=? AND device_id=? AND role='score'",
        command.gameId,
        command.deviceId,
      );
      const age = this.now() - Date.parse(command.issuedAt);
      if (!canScore) error = 'scoring_access_required';
      else if (match.scoring.status === 'ended') error = 'match_ended';
      else if (!Number.isFinite(age) || age < -5000) error = 'clock_skew';
      else if (age > QUEUED_COMMAND_MAX_AGE_MS) error = 'command_expired';
      else if (command.expectedRevision !== match.revision) error = 'revision_conflict';
      else if (
        command.scorerEpoch !== match.scorer.epoch ||
        (!seat && command.deviceId !== match.scorer.deviceId)
      )
        error = 'scorer_changed';
      else {
        try {
          if (seat) match.scorer = { deviceId: command.deviceId, epoch: match.scorer.epoch + 1 };
          if (operation.type === 'set_scorebug_style')
            // Presentation only: outside scoring history, so undo never reverts it.
            match.scorebugStyle = operation.style;
          else if (operation.type !== 'take_over' && operation.type !== 'start_match')
            match.scoring = applyScoringOperation(match.scoring, match.rules, operation);
          // Starting it, or scoring its first point, makes an upcoming match active.
          // Stamped with when the command was issued (a queued one keeps when it happened), kept
          // within [floor, now]: never before the match existed / started, never in the future.
          const stamp = (floor: string) =>
            new Date(
              Math.min(this.now(), Math.max(Date.parse(floor), Date.parse(command.issuedAt))),
            ).toISOString();
          started =
            status === 'upcoming' &&
            operation.type !== 'take_over' &&
            operation.type !== 'set_scorebug_style';
          if (started) match.startedAt = stamp(match.createdAt);
          ended = match.scoring.status === 'ended';
          if (ended) match.endedAt = stamp(match.startedAt ?? match.createdAt);
          match.revision++;
          this.save(match);
        } catch (cause) {
          if (cause instanceof ScoringError) error = cause.code;
          else throw cause;
        }
      }
      const outcome: CommandOutcome = {
        commandId: command.commandId,
        accepted: error === null,
        error,
        snapshot: snapshot(match),
      };
      this.db.run(
        'INSERT INTO commands(game_id,device_id,command_id,request,outcome) VALUES(?,?,?,?,?)',
        command.gameId,
        command.deviceId,
        command.commandId,
        request,
        JSON.stringify(outcome),
      );
      if (outcome.accepted)
        this.options.onApplied?.({ match: outcome.snapshot, operation, started, ended });
      return outcome;
    });
  }
}
