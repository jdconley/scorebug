import { mkdtempSync, rmSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { DatabaseSync } from 'node:sqlite';
import { join } from 'node:path';
import { afterEach, expect, it } from 'vitest';
import type { MatchCommand, MatchOperation } from '@scorebug/protocol';
import {
  MatchStore,
  QUEUED_COMMAND_MAX_AGE_MS,
  type MatchStoreOptions,
} from '../src/matches-store.js';
import { openNodeSqlite } from './sqlite.js';

const teams = {
  home: { name: 'Home', shortName: 'H', color: '#112233' },
  away: { name: 'Away', shortName: 'A', color: '#445566' },
};
const rules = {
  bestOf: 3 as const,
  pointsToWin: 25,
  decidingPointsToWin: 15,
  winBy: 2,
  pointCap: null,
};
const now = Date.parse('2026-09-14T01:00:00Z');
const stores: MatchStore[] = [];
const dirs: string[] = [];
afterEach(() => {
  for (const store of stores.splice(0)) store.close();
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});
function store(path = ':memory:') {
  const value = new MatchStore(openNodeSqlite(path), 'qa-credential-key-not-production', () => now);
  stores.push(value);
  return value;
}
function created(db: MatchStore) {
  db.create({ id: 'game-1', deviceId: 'phone-a', teams, rules, start: true });
  return db.issueCredential('game-1', 'phone-a');
}
function command(overrides: Partial<MatchCommand> = {}): MatchCommand {
  return {
    commandId: 'point-1',
    gameId: 'game-1',
    deviceId: 'phone-a',
    expectedRevision: 0,
    scorerEpoch: 1,
    issuedAt: new Date(now).toISOString(),
    operation: { type: 'award_point', side: 'home' },
    ...overrides,
  };
}

it('persists match, scorer, credential and applied command across a database reopen', () => {
  const dir = mkdtempSync(join(tmpdir(), 'scorebug-db-'));
  dirs.push(dir);
  const path = join(dir, 'matches.sqlite');
  const first = store(path);
  const credential = created(first);
  const result = first.execute(command());
  expect(result.accepted).toBe(true);
  first.close();
  const second = store(path);
  expect(second.get('game-1')?.score.home).toBe(1);
  expect(second.authenticate('game-1', credential.token)?.deviceId).toBe('phone-a');
  expect(second.execute(command())).toEqual(result);
  expect(second.get('game-1')?.revision).toBe(1);
  expect(readFileSync(path).includes(Buffer.from(credential.token))).toBe(false);
});
it('deduplicates before revision and expiry checks and returns the original receipt', () => {
  const db = store();
  created(db);
  const first = db.execute(command());
  db.execute(command({ commandId: 'point-2', expectedRevision: 1 }));
  expect(db.execute(command())).toEqual(first);
  expect(db.get('game-1')?.score.home).toBe(2);
  expect(db.receipt('game-1', 'phone-a', 'point-1')).toEqual(first);
});
it('rejects reuse of a command ID with changed content without overwriting its receipt', () => {
  const db = store();
  created(db);
  const first = db.execute(command());
  const second = db.execute(command({ operation: { type: 'award_point', side: 'away' } }));
  expect(second.error).toBe('command_id_reused');
  expect(db.receipt('game-1', 'phone-a', 'point-1')).toEqual(first);
});
it('serializes takeover against revision and rejects delayed commands from the old scorer', () => {
  const db = store();
  created(db);
  db.issueCredential('game-1', 'phone-b');
  db.issueCredential('game-1', 'watch-c');
  const takeover = db.execute(command({ deviceId: 'phone-b', operation: { type: 'take_over' } }));
  expect(takeover.accepted).toBe(true);
  expect(takeover.snapshot.scorer).toEqual({ deviceId: 'phone-b', epoch: 2 });
  expect(db.execute(command({ deviceId: 'watch-c', operation: { type: 'take_over' } })).error).toBe(
    'revision_conflict',
  );
  expect(db.execute(command({ commandId: 'late', expectedRevision: 1 })).error).toBe(
    'scorer_changed',
  );
  expect(
    db.execute(
      command({
        commandId: 'next-point',
        deviceId: 'phone-b',
        expectedRevision: 1,
        scorerEpoch: 2,
      }),
    ).accepted,
  ).toBe(true);
});
it('accepts queued commands up to 14 hours old and rejects older ones', () => {
  const db = store();
  created(db);
  const old = db.execute(command({ issuedAt: new Date(now - 14 * 3_600_000 - 1).toISOString() }));
  expect(old.error).toBe('command_expired');
  expect(db.get('game-1')?.revision).toBe(0);
  const hour = db.execute(
    command({ commandId: 'p2', issuedAt: new Date(now - 3_600_000).toISOString() }),
  );
  expect(hour.accepted).toBe(true);
  expect(db.get('game-1')?.revision).toBe(1);
});
it('returns the stored outcome for a resent command hours later without moving the revision', () => {
  let clock = now;
  const db = new MatchStore(
    openNodeSqlite(':memory:'),
    'qa-credential-key-not-production',
    () => clock,
  );
  stores.push(db);
  created(db);
  const first = db.execute(command());
  expect(first.accepted).toBe(true);
  clock += 13 * 3_600_000;
  const again = db.execute(command());
  expect(again).toEqual(first);
  expect(db.get('game-1')?.revision).toBe(1);
});
it('returns the stored scoring state including history', () => {
  const db = store();
  created(db);
  expect(db.scoring('nope')).toBeUndefined();
  db.execute(command());
  const state = db.scoring('game-1')!;
  expect(state.revision).toBe(1);
  expect(state.scoring.score.home).toBe(1);
  expect(state.scoring.history).toHaveLength(1);
});
it('makes retried creation idempotent and refuses a reused ID with other content', () => {
  const db = store();
  created(db);
  db.execute(command());
  expect(db.create({ id: 'game-1', deviceId: 'phone-a', teams, rules, start: true }).revision).toBe(
    1,
  );
  expect(() =>
    db.create({ id: 'game-1', deviceId: 'phone-a', teams, rules, start: false }),
  ).toThrow('match_id_reused');
});
it('starts an offline-created match when it began, clamped to the queued-command window', () => {
  const startOf = (id: string, startedAt: string) =>
    store().create({ id, deviceId: 'phone-a', teams, rules, start: true, startedAt });
  const tenMinutesAgo = new Date(now - 600_000).toISOString();
  const kept = startOf('a', tenMinutesAgo);
  expect(kept.startedAt).toBe(tenMinutesAgo);
  expect(kept.createdAt).toBe(new Date(now).toISOString());
  expect(startOf('b', new Date(now - 20 * 3_600_000).toISOString()).startedAt).toBe(
    new Date(now - QUEUED_COMMAND_MAX_AGE_MS).toISOString(),
  );
  expect(startOf('c', new Date(now + 3_600_000).toISOString()).startedAt).toBe(
    new Date(now).toISOString(),
  );
});
it('retries a create with a start time idempotently, and refuses a different start time', () => {
  const db = store();
  const body = {
    id: 'game-1',
    deviceId: 'phone-a',
    teams,
    rules,
    start: true,
    startedAt: new Date(now - 600_000).toISOString(),
  };
  const first = db.create(body);
  expect(db.create({ ...body })).toEqual(first);
  expect(() => db.create({ ...body, startedAt: new Date(now - 300_000).toISOString() })).toThrow(
    'match_id_reused',
  );
});
it('rolls back score and receipt together if the transaction cannot persist the outcome', () => {
  const dir = mkdtempSync(join(tmpdir(), 'scorebug-rollback-'));
  dirs.push(dir);
  const path = join(dir, 'matches.sqlite');
  const db = store(path);
  created(db);
  // A separate connection installs a failure at the durable receipt boundary.
  const { DatabaseSync } = require('node:sqlite');
  const probe = new DatabaseSync(path);
  probe.exec(
    "CREATE TRIGGER fail_receipt BEFORE INSERT ON commands BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;",
  );
  expect(() => db.execute(command())).toThrow('fixture failure');
  expect(db.get('game-1')?.score.home).toBe(0);
  expect(db.receipt('game-1', 'phone-a', 'point-1')).toBeUndefined();
  probe.close();
});
it('preserves a receipt after expiry and a later scorer takeover', () => {
  let clock = now;
  const db = new MatchStore(
    openNodeSqlite(':memory:'),
    'qa-credential-key-not-production',
    () => clock,
  );
  stores.push(db);
  created(db);
  const first = db.execute(command());
  db.issueCredential('game-1', 'phone-b');
  db.execute(
    command({
      commandId: 'takeover',
      deviceId: 'phone-b',
      expectedRevision: 1,
      operation: { type: 'take_over' },
    }),
  );
  clock += 60_000;
  expect(db.execute(command())).toEqual(first);
  expect(db.get('game-1')?.scorer.deviceId).toBe('phone-b');
});
it('uses the same scoped credential after reopening with the server key', () => {
  const dir = mkdtempSync(join(tmpdir(), 'scorebug-credential-'));
  dirs.push(dir);
  const path = join(dir, 'match.sqlite');
  const first = store(path);
  const credential = created(first);
  first.close();
  expect(store(path).issueCredential('game-1', 'phone-a')).toEqual(credential);
});
it('serializes conflicting takeovers through separate SQLite connections', () => {
  const dir = mkdtempSync(join(tmpdir(), 'scorebug-takeover-'));
  dirs.push(dir);
  const path = join(dir, 'match.sqlite');
  const first = store(path);
  created(first);
  first.issueCredential('game-1', 'phone-b');
  first.issueCredential('game-1', 'watch-c');
  const second = store(path);
  expect(
    first.execute(command({ deviceId: 'phone-b', operation: { type: 'take_over' } })).accepted,
  ).toBe(true);
  expect(
    second.execute(command({ deviceId: 'watch-c', operation: { type: 'take_over' } })).error,
  ).toBe('revision_conflict');
  expect(second.get('game-1')?.scorer.deviceId).toBe('phone-b');
});
it('matches the shared native/TypeScript JSON contract fixture', () => {
  const fixture = JSON.parse(
    readFileSync(
      new URL('../../../packages/protocol/fixtures/match-v1.json', import.meta.url),
      'utf8',
    ),
  );
  // The shared v1 fixture is mirrored byte-for-byte in the Swift test bundle and
  // carries the schedule fields, scorebugStyle and pendingSetEnd, which the Swift app decodes.
  const db = store();
  expect(db.create(fixture.creation)).toEqual(fixture.snapshot);
  db.issueCredential(fixture.creation.id, fixture.creation.deviceId);
  expect(db.execute(fixture.command)).toEqual(fixture.outcome);
});
it('keeps the scorebug style outside scoring history and requires the current scorer', () => {
  const db = store();
  created(db);
  expect(db.get('game-1')?.scorebugStyle).toBe('bar');
  db.execute(command());
  db.issueCredential('game-1', 'watch-b');
  expect(
    db.execute(
      command({
        commandId: 'style-other',
        deviceId: 'watch-b',
        expectedRevision: 1,
        operation: { type: 'set_scorebug_style', style: 'lowerThird' },
      }),
    ).error,
  ).toBe('scorer_changed');
  const styled = db.execute(
    command({
      commandId: 'style-1',
      expectedRevision: 1,
      operation: { type: 'set_scorebug_style', style: 'lowerThird' },
    }),
  );
  expect(styled.accepted).toBe(true);
  expect(styled.snapshot).toMatchObject({ scorebugStyle: 'lowerThird', revision: 2 });
  const undone = db.execute(
    command({ commandId: 'undo-1', expectedRevision: 2, operation: { type: 'undo' } }),
  );
  expect(undone.snapshot).toMatchObject({
    scorebugStyle: 'lowerThird',
    score: { home: 0 },
    canUndo: false,
  });
});
it('refuses a newer schema', () => {
  const db = openNodeSqlite(':memory:');
  db.exec('CREATE TABLE schema_meta(key TEXT PRIMARY KEY, value TEXT)');
  db.run("INSERT INTO schema_meta(key,value) VALUES('version','7')");
  expect(() => new MatchStore(db, 'qa-credential-key-not-production')).toThrow(
    'unsupported_database_version',
  );
});

it('records the schema version in schema_meta', () => {
  const db = openNodeSqlite(':memory:');
  const store = new MatchStore(db, 'qa-credential-key-not-production');
  expect(db.get('SELECT value FROM schema_meta WHERE key=?', 'version')).toEqual({ value: '6' });
  store.close();
});

// ---------------------------------------------------------------- schedule

type Applied = Parameters<NonNullable<MatchStoreOptions['onApplied']>>[0];
const HOUR = 60 * 60 * 1000;
const otherRules = {
  bestOf: 5 as const,
  pointsToWin: 21,
  decidingPointsToWin: 15,
  winBy: 2,
  pointCap: 30,
};
const creation = (id: string) => ({ id, deviceId: 'phone-a', teams, rules });
function scheduleStore() {
  const clock = { now };
  const applied: Applied[] = [];
  const db = new MatchStore(
    openNodeSqlite(':memory:'),
    'qa-credential-key-not-production',
    () => clock.now,
    { onApplied: (change) => applied.push(change) },
  );
  stores.push(db);
  let sequence = 0;
  const run = (gameId: string, operation: MatchOperation, deviceId = 'phone-a') => {
    const match = db.get(gameId)!;
    return db.execute({
      commandId: `c${++sequence}`,
      gameId,
      deviceId,
      expectedRevision: match.revision,
      scorerEpoch: match.scorer.epoch,
      issuedAt: new Date(clock.now).toISOString(),
      operation,
    });
  };
  return { db, clock, applied, run };
}

it('creates upcoming matches in order and starts one now', () => {
  const { db, applied } = scheduleStore();
  const a = db.create({
    ...creation('a'),
    start: false,
    scheduledAt: '2026-12-07T17:00:00.000Z',
    court: 'Court 3',
  });
  const b = db.create({ ...creation('b'), start: false });
  const c = db.create({ ...creation('c'), start: true });
  expect([a.status, b.status, c.status]).toEqual(['upcoming', 'upcoming', 'active']);
  expect([a.order, b.order, c.order]).toEqual([1, 2, 3]);
  expect(a).toMatchObject({
    scheduledAt: '2026-12-07T17:00:00.000Z',
    court: 'Court 3',
    tournament: null,
    startedAt: null,
    endedAt: null,
  });
  expect(c.startedAt).toBe(new Date(now).toISOString());
  expect(applied).toEqual([
    { match: c, operation: { type: 'start_match' }, started: true, ended: false },
  ]);
  expect(db.nextMatch(null)?.id).toBe('a'); // timed first
  expect(db.nextMatch('a')?.id).toBe('b');
});

it('several matches may be active at once', () => {
  const { db } = scheduleStore();
  db.create({ ...creation('a'), start: true });
  expect(() => db.create({ ...creation('c'), start: true })).not.toThrow();
  expect([db.get('a')?.status, db.get('c')?.status]).toEqual(['active', 'active']);
});

it('the first point starts an upcoming match', () => {
  const { db, applied, run } = scheduleStore();
  db.create({ ...creation('b'), start: false });
  db.issueCredential('b', 'phone-a');
  const outcome = run('b', { type: 'award_point', side: 'home' });
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot).toMatchObject({
    status: 'active',
    startedAt: new Date(now).toISOString(),
    score: { home: 1 },
  });
  expect(applied.at(-1)).toEqual({
    match: outcome.snapshot,
    operation: { type: 'award_point', side: 'home' },
    started: true,
    ended: false,
  });
});

it('start_match from another device takes the scorer seat of an upcoming match', () => {
  const { db, applied, run } = scheduleStore();
  db.create({ ...creation('b'), start: false });
  db.issueCredential('b', 'phone-2');
  const outcome = run('b', { type: 'start_match' }, 'phone-2');
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot).toMatchObject({
    status: 'active',
    scorer: { deviceId: 'phone-2', epoch: 2 },
  });
  expect(applied.at(-1)).toMatchObject({ operation: { type: 'start_match' }, started: true });
});

it('start_match on an active match needs the scorer', () => {
  const { db, applied, run } = scheduleStore();
  db.create({ ...creation('c'), start: true });
  db.issueCredential('c', 'phone-a');
  db.issueCredential('c', 'phone-2');
  expect(run('c', { type: 'start_match' }, 'phone-2').error).toBe('scorer_changed');
  const own = run('c', { type: 'start_match' });
  expect(own.accepted).toBe(true);
  expect(own.snapshot.scorer).toEqual({ deviceId: 'phone-a', epoch: 1 });
  expect(applied.at(-1)).toMatchObject({ operation: { type: 'start_match' }, started: false });
});

it('starting a second match takes the air', () => {
  const { db, applied, run } = scheduleStore();
  db.create({ ...creation('a'), start: true });
  db.create({ ...creation('b'), start: false });
  db.issueCredential('b', 'phone-a');
  const outcome = run('b', { type: 'start_match' });
  expect(outcome.accepted).toBe(true);
  expect(applied.at(-1)).toEqual({
    match: outcome.snapshot,
    operation: { type: 'start_match' },
    started: true,
    ended: false,
  });
  expect(db.get('a')?.status).toBe('active');
  expect(db.nextMatch('b')?.id).toBe('a');
});

it('ending a match reports it and stamps endedAt', () => {
  const { db, clock, applied, run } = scheduleStore();
  db.create({ ...creation('a'), start: true });
  db.issueCredential('a', 'phone-a');
  clock.now += HOUR;
  const outcome = run('a', { type: 'end_match', reason: 'forfeit' });
  expect(outcome.snapshot).toMatchObject({
    status: 'ended',
    endedAt: new Date(clock.now).toISOString(),
  });
  expect(applied.at(-1)).toMatchObject({ started: false, ended: true });
  expect(db.nextMatch(null)).toBeUndefined();
});

function runAt(
  h: ReturnType<typeof scheduleStore>,
  gameId: string,
  operation: MatchOperation,
  issuedAt: number,
) {
  const match = h.db.get(gameId)!;
  return h.db.execute({
    commandId: `q${issuedAt}-${operation.type}`,
    gameId,
    deviceId: 'phone-a',
    expectedRevision: match.revision,
    scorerEpoch: match.scorer.epoch,
    issuedAt: new Date(issuedAt).toISOString(),
    operation,
  });
}

it('a match ended offline is stamped with when the command was issued', () => {
  const h = scheduleStore();
  h.db.create({ ...creation('a'), start: true });
  h.db.issueCredential('a', 'phone-a');
  h.clock.now += HOUR;
  const issued = h.clock.now - 3 * 60_000;
  const outcome = runAt(h, 'a', { type: 'end_match', reason: 'done' }, issued);
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot.endedAt).toBe(new Date(issued).toISOString());
  expect(h.applied.at(-1)?.match.endedAt).toBe(new Date(issued).toISOString());
});

it('a queued start before the match existed is clamped to its creation', () => {
  const h = scheduleStore();
  h.clock.now += HOUR;
  h.db.create({ ...creation('b'), start: false });
  h.db.issueCredential('b', 'phone-a');
  h.clock.now += HOUR;
  const outcome = runAt(h, 'b', { type: 'start_match' }, h.clock.now - 2 * HOUR);
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot.startedAt).toBe(new Date(now + HOUR).toISOString());
});

it('a queued first point stamps startedAt with its issue time', () => {
  const h = scheduleStore();
  h.db.create({ ...creation('b'), start: false });
  h.db.issueCredential('b', 'phone-a');
  h.clock.now += HOUR;
  const issued = h.clock.now - 10 * 60_000;
  const outcome = runAt(h, 'b', { type: 'award_point', side: 'home' }, issued);
  expect(outcome.snapshot.startedAt).toBe(new Date(issued).toISOString());
});

it('an issuedAt up to 5 s in the future is clamped to now', () => {
  const h = scheduleStore();
  h.db.create({ ...creation('a'), start: true });
  h.db.issueCredential('a', 'phone-a');
  h.clock.now += HOUR;
  const outcome = runAt(h, 'a', { type: 'end_match', reason: 'done' }, h.clock.now + 4000);
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot.endedAt).toBe(new Date(h.clock.now).toISOString());
});

it('endedAt is never before startedAt', () => {
  const h = scheduleStore();
  h.db.create({ ...creation('a'), start: false });
  h.db.issueCredential('a', 'phone-a');
  h.clock.now += HOUR;
  const startIssued = h.clock.now - 10 * 60_000;
  runAt(h, 'a', { type: 'start_match' }, startIssued);
  // A queued end issued before the queued start (device clock wobble) is clamped up to it.
  const outcome = runAt(h, 'a', { type: 'end_match', reason: 'done' }, startIssued - 60_000);
  expect(outcome.accepted).toBe(true);
  expect(outcome.snapshot.startedAt).toBe(new Date(startIssued).toISOString());
  expect(outcome.snapshot.endedAt).toBe(new Date(startIssued).toISOString());
});

it('edits, reorders and deletes only upcoming matches', () => {
  const { db, run } = scheduleStore();
  db.create({ ...creation('a'), start: false, scheduledAt: '2026-12-07T17:00:00.000Z' });
  db.create({ ...creation('b'), start: false });
  db.create({ ...creation('c'), start: true });
  const edited = db.update('b', {
    court: '2',
    tournament: 'Winter Classic',
    rules: otherRules,
    teams: { home: teams.away, away: teams.home },
  });
  expect(edited).toMatchObject({
    court: '2',
    tournament: 'Winter Classic',
    rules: otherRules,
    teams: { home: { name: 'Away' } },
    revision: 1,
  });
  expect(db.update('b', { scheduledAt: '2026-12-07T19:00:00.000Z' })).toMatchObject({
    court: '2',
    scheduledAt: '2026-12-07T19:00:00.000Z',
  });
  db.update('b', { scheduledAt: null });
  expect(() => db.update('c', { court: '1' })).toThrow('match_started');
  expect(() => db.remove('c')).toThrow('match_started');
  expect(() => db.update('missing', { court: '1' })).toThrow('match_not_found');

  db.reorder(['b', 'a']);
  const [a, b, c] = ['a', 'b', 'c'].map((id) => db.get(id)!);
  expect(b!.order).toBeGreaterThan(c!.order);
  expect(a!.order).toBeGreaterThan(b!.order);
  expect(db.nextMatch(null)?.id).toBe('a'); // still first: timed matches sort by time
  expect(db.nextMatch('a')?.id).toBe('c');
  for (const ids of [['c'], ['b', 'b'], ['missing']])
    expect(() => db.reorder(ids)).toThrow('invalid_order');

  // Deleting drops the match with its credentials, invites and command receipts.
  db.issueCredential('b', 'phone-a');
  const credential = db.issueCredential('b', 'phone-2');
  db.issueInvite('b', 'member:test');
  expect(run('b', { type: 'set_scorebug_style', style: 'setCard' }).accepted).toBe(true);
  db.remove('b');
  expect(db.get('b')).toBeUndefined();
  expect(db.authenticate('b', credential.token)).toBeUndefined();
  expect(db.receipt('b', 'phone-a', 'c1')).toBeUndefined();
  expect(() => db.listInvites('b')).toThrow('match_not_found');
  expect(db.create({ ...creation('b'), start: false }).revision).toBe(0);
});

it('schedule keeps today: non-ended plus ended in the last 24 h', () => {
  const { db, clock, run } = scheduleStore();
  db.create({ ...creation('a'), start: false });
  db.create({ ...creation('b'), start: false, scheduledAt: '2026-09-14T03:00:00.000Z' });
  db.create({ ...creation('c'), start: true });
  db.create({ ...creation('d'), start: true });
  db.issueCredential('c', 'phone-a');
  db.issueCredential('d', 'phone-a');
  run('c', { type: 'end_match', reason: 'done' });
  clock.now += HOUR;
  run('d', { type: 'end_match', reason: 'done' });
  expect(db.schedule(clock.now).map((match) => match.id)).toEqual(['b', 'a', 'd', 'c']);
  clock.now += 24 * HOUR - 1;
  expect(db.schedule(clock.now).map((match) => match.id)).toEqual(['b', 'a', 'd']);
  clock.now += 2;
  expect(db.schedule(clock.now).map((match) => match.id)).toEqual(['b', 'a']);
});

it('the default format is the last created match’s rules', () => {
  const { db } = scheduleStore();
  expect(db.defaultRules()).toBeNull();
  db.create({ ...creation('a'), start: false });
  expect(db.defaultRules()).toEqual(rules);
  db.create({ ...creation('b'), start: false, rules: otherRules });
  expect(db.defaultRules()).toEqual(otherRules);
  db.create({ ...creation('a'), start: false }); // a retry is not a new match
  expect(db.defaultRules()).toEqual(otherRules);
});

it('migrates a version 5 database', () => {
  const sql = openNodeSqlite(':memory:');
  sql.exec(`
    CREATE TABLE schema_meta(key TEXT PRIMARY KEY, value TEXT);
    CREATE TABLE matches(id TEXT PRIMARY KEY, status TEXT NOT NULL, data TEXT NOT NULL);
    CREATE UNIQUE INDEX one_active_match ON matches(status) WHERE status='active';
    CREATE TABLE credentials(game_id TEXT NOT NULL REFERENCES matches(id), device_id TEXT NOT NULL,
      role TEXT NOT NULL, token_hash TEXT NOT NULL UNIQUE, PRIMARY KEY(game_id, device_id, role));
    CREATE TABLE commands(game_id TEXT NOT NULL REFERENCES matches(id), device_id TEXT NOT NULL,
      command_id TEXT NOT NULL, request TEXT NOT NULL, outcome TEXT NOT NULL, PRIMARY KEY(game_id, device_id, command_id));
    CREATE TABLE recordings(game_id TEXT NOT NULL REFERENCES matches(id), recording_id TEXT NOT NULL,
      device_id TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY(game_id, recording_id));
    CREATE TABLE media_broadcasts(game_id TEXT PRIMARY KEY REFERENCES matches(id), data TEXT NOT NULL);
    CREATE TABLE media_commands(game_id TEXT NOT NULL REFERENCES matches(id), command_id TEXT NOT NULL,
      request TEXT NOT NULL, outcome TEXT NOT NULL, PRIMARY KEY(game_id, command_id));
    CREATE TABLE hosted_media(game_id TEXT PRIMARY KEY, data TEXT NOT NULL);
  `);
  sql.run("INSERT INTO schema_meta(key,value) VALUES('version','5')");
  const scoring = (status: 'active' | 'ended') => ({
    score: { home: 0, away: 0, set: 1, homeSets: 0, awaySets: 0 },
    completedSets: [],
    history: [],
    status,
    endReason: status === 'ended' ? 'done' : null,
  });
  const v5 = (id: string, createdAt: string, status: 'active' | 'ended') => ({
    id,
    createdAt,
    teams,
    rules,
    revision: status === 'ended' ? 1 : 0,
    scoring: scoring(status),
    scorer: { deviceId: 'phone-a', epoch: 1 },
    broadcast: { desired: 'stopped', generation: 0 },
    scorebugStyle: 'bar',
    output: { recordOnly: false },
    creationRequest: '{}',
  });
  sql.run(
    'INSERT INTO matches(id,status,data) VALUES(?,?,?)',
    'old',
    'ended',
    JSON.stringify(v5('old', '2026-09-13T01:00:00.000Z', 'ended')),
  );
  sql.run(
    'INSERT INTO matches(id,status,data) VALUES(?,?,?)',
    'live',
    'active',
    JSON.stringify(v5('live', '2026-09-14T00:30:00.000Z', 'active')),
  );
  const ended = (issuedAt: string, accepted: boolean) => [
    JSON.stringify({ issuedAt }),
    JSON.stringify({ accepted }),
  ];
  sql.run(
    'INSERT INTO commands(game_id,device_id,command_id,request,outcome) VALUES(?,?,?,?,?)',
    'old',
    'phone-a',
    'end',
    ...ended('2026-09-13T02:00:00.000Z', true),
  );
  sql.run(
    'INSERT INTO commands(game_id,device_id,command_id,request,outcome) VALUES(?,?,?,?,?)',
    'old',
    'phone-a',
    'late',
    ...ended('2026-09-13T02:05:00.000Z', false),
  );
  sql.run(
    "INSERT INTO credentials(game_id,device_id,role,token_hash) VALUES('live','camera','capture','x')",
  );
  sql.run("INSERT INTO recordings VALUES('live','r1','camera','{}')");

  const db = new MatchStore(sql, 'qa-credential-key-not-production', () => now);
  stores.push(db);
  const live = db.get('live')!;
  expect(live).toMatchObject({
    status: 'active',
    startedAt: '2026-09-14T00:30:00.000Z',
    endedAt: null,
    order: 2,
    scheduledAt: null,
    tournament: null,
    court: null,
  });
  expect(Object.keys(live)).not.toContain('broadcast');
  expect(Object.keys(live)).not.toContain('output');
  expect(db.get('old')).toMatchObject({
    status: 'ended',
    order: 1,
    startedAt: '2026-09-13T01:00:00.000Z',
    endedAt: '2026-09-13T02:00:00.000Z',
  });
  expect(
    sql.get(
      "SELECT 1 FROM sqlite_master WHERE name IN ('recordings','media_broadcasts','media_commands','hosted_media','one_active_match')",
    ),
  ).toBeUndefined();
  expect(sql.get("SELECT 1 FROM credentials WHERE role='capture'")).toBeUndefined();
  expect(sql.get('SELECT value FROM schema_meta WHERE key=?', 'version')).toEqual({ value: '6' });
  expect(db.create({ ...creation('next'), start: true })).toMatchObject({
    status: 'active',
    order: 3,
  });
});
