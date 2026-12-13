import { env } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import type { Env } from '../src/worker/env.js';
import fixture from '../../../packages/protocol/fixtures/match-v1.json';
import { connectAgent } from './agent-client.js';
import { count, harness, ownerWithTeam, type Harness } from './helpers.js';

const SAM = 'sam@example.com';
const TEAM = 'Coastline 14 Black';
const STARTED = 'That match has started. Only upcoming matches can change.';

type Client = Awaited<ReturnType<typeof connectAgent>>['client'];
type Listed = {
  id: string;
  status: string;
  home: string;
  away: string;
  scheduledAt: string | null;
  order: number;
  tournament: string | null;
  court: string | null;
  format: { bestOf: number; pointsToWin: number; decidingPointsToWin: number };
  score?: unknown;
};
type Added = {
  created: { id: string; home: string; away: string; scheduledAt: string | null }[];
  skipped: {
    existingId: string;
    home: string;
    away: string;
    scheduledAt: string | null;
    reason: string;
  }[];
};
type Snapshot = Record<string, any>;

/** Sam owns Coastline 14 Black (short name C14B, navy). */
async function samsTeam(h: Harness) {
  const sam = await h.signIn(SAM);
  const created = await h.json(
    '/v1/teams',
    { name: TEAM, shortName: 'C14B', color: '#1e3a8a' },
    { headers: h.auth(sam.token) },
  );
  expect(created.status).toBe(201);
  const { team } = (await created.json()) as { team: { id: string } };
  return { ...sam, teamId: team.id };
}

async function connected(h: Harness, scope?: string) {
  const sam = await samsTeam(h);
  const { client } = await connectAgent(h, SAM, scope === undefined ? {} : { scope });
  return { sam, client };
}

const call = (client: Client, name: string, args: Record<string, unknown>) =>
  client.callTool({ name, arguments: args });

const text = (result: Awaited<ReturnType<typeof call>>) =>
  (result.content as { type: string; text: string }[]).map((part) => part.text).join('\n');

async function schedule(h: Harness, token: string, teamId: string): Promise<Snapshot[]> {
  const response = await h.call(`/v1/teams/${teamId}/schedule`, { headers: h.auth(token) });
  expect(response.status).toBe(200);
  return ((await response.json()) as { matches: Snapshot[] }).matches;
}

async function listed(client: Client, args: Record<string, unknown> = { team: TEAM }) {
  const result = await call(client, 'list_matches', args);
  expect(result.isError, text(result)).toBeFalsy();
  return result.structuredContent as { team: { id: string; name: string }; matches: Listed[] };
}

/** A page's three matches for Coastline 14 Black, one written in -06:00. */
const PAGE = [
  { home: 'Coastline 14 Black', away: 'Mesa Elite 14', scheduledAt: '2026-12-12T10:00:00-07:00' },
  {
    home: 'Rocky Mtn 14 Gold',
    away: 'Coastline 14 Black',
    scheduledAt: '2026-12-12T08:00:00-06:00',
  },
  {
    home: 'Coastline 14 Black',
    away: 'Sandstorm 14',
    scheduledAt: '2026-12-12T18:00:00Z',
    court: 'Court 4',
  },
];

describe('add_matches and list_matches', () => {
  it('adds a page of matches, lists them by time in UTC, and skips them all on a repeat', async () => {
    const h = harness();
    const { client } = await connected(h);
    const first = await call(client, 'add_matches', {
      team: TEAM,
      tournament: 'Winter Classic',
      matches: PAGE,
    });
    expect(first.isError, text(first)).toBeFalsy();
    const added = first.structuredContent as Added;
    expect(added.skipped).toEqual([]);
    expect(added.created).toHaveLength(3);
    expect(new Set(added.created.map((m) => m.id)).size).toBe(3);
    expect(added.created.map((m) => m.scheduledAt)).toEqual([
      '2026-12-12T14:00:00.000Z',
      '2026-12-12T17:00:00.000Z',
      '2026-12-12T18:00:00.000Z',
    ]);
    expect(first.content).toEqual([{ type: 'text', text: JSON.stringify(added) }]);

    const { team, matches } = await listed(client);
    expect(team.name).toBe(TEAM);
    expect(matches.map((m) => [m.home, m.away, m.scheduledAt])).toEqual([
      ['Rocky Mtn 14 Gold', 'Coastline 14 Black', '2026-12-12T14:00:00.000Z'],
      ['Coastline 14 Black', 'Mesa Elite 14', '2026-12-12T17:00:00.000Z'],
      ['Coastline 14 Black', 'Sandstorm 14', '2026-12-12T18:00:00.000Z'],
    ]);
    expect(matches[2]).toMatchObject({
      status: 'upcoming',
      tournament: 'Winter Classic',
      court: 'Court 4',
      format: { bestOf: 3, pointsToWin: 25, decidingPointsToWin: 15 },
    });
    expect(matches[2]).not.toHaveProperty('score');

    const again = await call(client, 'add_matches', {
      team: TEAM,
      tournament: 'Winter Classic',
      matches: PAGE,
    });
    const repeat = again.structuredContent as Added;
    expect(repeat.created).toEqual([]);
    expect(repeat.skipped.map((s) => [s.existingId, s.reason])).toEqual(
      added.created.map((m) => [m.id, 'duplicate']),
    );
    expect((await listed(client)).matches).toHaveLength(3);
  });

  it('colours the team’s side with its colour and short name, the other side orange', async () => {
    const h = harness();
    const { sam, client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [
        {
          home: 'coastline  14 black',
          away: 'Coastline 14 Red',
          scheduledAt: '2026-12-12T08:00:00-07:00',
        },
        {
          home: 'Mesa Elite 14',
          away: 'Coastline 14 Black',
          scheduledAt: '2026-12-12T09:00:00-07:00',
        },
        // The page shortens the name, or adds the region, or uses the short name.
        { home: 'Coastline 14', away: 'Sandstorm', scheduledAt: '2026-12-12T10:00:00-07:00' },
        { home: 'Rays', away: 'Coastline 14 Black (SC)', scheduledAt: '2026-12-12T11:00:00-07:00' },
        { home: 'c14b', away: 'Suns', scheduledAt: '2026-12-12T12:00:00-07:00' },
        // Punctuation counts as a space.
        { home: 'Coastline 14 Black, SC', away: 'Sol', scheduledAt: '2026-12-12T13:00:00-07:00' },
        { home: 'Tide', away: 'Coastline 14 Black-SC', scheduledAt: '2026-12-12T14:00:00-07:00' },
      ],
    });
    expect(result.isError, text(result)).toBeFalsy();
    const [first, second, ...rest] = await schedule(h, sam.token, sam.teamId);
    expect(rest.map((m) => [m.teams.home.color, m.teams.away.color])).toEqual([
      ['#1e3a8a', '#f97316'],
      ['#f97316', '#1e3a8a'],
      ['#1e3a8a', '#f97316'],
      ['#1e3a8a', '#f97316'],
      ['#f97316', '#1e3a8a'],
    ]);
    expect(first!.teams).toEqual({
      home: { name: 'coastline  14 black', shortName: 'C14B', color: '#1e3a8a' },
      away: { name: 'Coastline 14 Red', shortName: 'Coastlin', color: '#f97316' },
    });
    expect(second!.teams).toEqual({
      home: { name: 'Mesa Elite 14', shortName: 'Mesa Eli', color: '#f97316' },
      away: { name: 'Coastline 14 Black', shortName: 'C14B', color: '#1e3a8a' },
    });
  });

  it('gives the other side blue when the team itself is orange', async () => {
    const h = harness();
    const owner = await h.signIn(SAM);
    await h.json('/v1/teams', { name: 'Suns', color: '#F97316' }, { headers: h.auth(owner.token) });
    const { client } = await connectAgent(h, SAM);
    await call(client, 'add_matches', {
      team: 'Suns',
      matches: [{ home: 'Suns', away: 'Rays', scheduledAt: '2026-12-12T08:00:00-07:00' }],
    });
    const { teams } = (await call(client, 'list_teams', {})).structuredContent as {
      teams: { id: string }[];
    };
    const [match] = await schedule(h, owner.token, teams[0]!.id);
    expect(match!.teams.away.color).toBe('#2563eb');
  });

  it('takes the side with the team’s exact name when a club-mate looks like the team too', async () => {
    const h = harness();
    const club = await ownerWithTeam(h, SAM, 'Coastline 14');
    const { client } = await connectAgent(h, SAM);
    const exact = await call(client, 'add_matches', {
      team: 'Coastline 14',
      matches: [
        {
          home: 'Coastline 14 Red',
          away: 'coastline 14',
          scheduledAt: '2026-12-12T08:00:00-07:00',
        },
      ],
    });
    expect(exact.isError, text(exact)).toBeFalsy();
    const [match] = await schedule(h, club.token, club.teamId);
    expect([match!.teams.home.color, match!.teams.away.color]).toEqual(['#f97316', '#2563EB']);
    const loose = await call(client, 'add_matches', {
      team: 'Coastline 14',
      matches: [
        {
          home: 'Coastline 14 Black',
          away: 'Coastline 14 Red',
          scheduledAt: '2026-12-12T09:00:00-07:00',
        },
      ],
    });
    expect(loose.isError).toBe(true);
    expect(text(loose)).toBe(
      'Coastline 14 Black vs Coastline 14 Red: Both teams look like Coastline 14. Use exactly "Coastline 14" for its side.\nNo matches were added.',
    );
  });

  it('refuses the whole call when a match has neither or both sides as the team', async () => {
    const h = harness();
    const { client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [
        {
          home: 'Coastline 14 Black',
          away: 'Mesa Elite 14',
          scheduledAt: '2026-12-12T08:00:00-07:00',
        },
        {
          home: 'Coastline 14 Red',
          away: 'Mesa Elite 14',
          scheduledAt: '2026-12-12T09:00:00-07:00',
        },
        {
          home: 'Coastline 14 Black',
          away: 'COASTLINE 14 BLACK',
          scheduledAt: '2026-12-12T10:00:00-07:00',
        },
      ],
    });
    expect(result.isError).toBe(true);
    expect(text(result)).toContain(
      "Coastline 14 Red vs Mesa Elite 14: Neither team is Coastline 14 Black. Use the team's name for its side.",
    );
    expect(text(result)).toContain('Coastline 14 Black vs COASTLINE 14 BLACK: Both teams');
    expect(text(result)).toContain('No matches were added.');
    expect((await listed(client)).matches).toEqual([]);
    expect(await count('match_index')).toBe(0);
  });

  it('adds untimed matches in the page’s order of play, after the timed ones', async () => {
    const h = harness();
    const { client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      tournament: 'Pool B',
      matches: [
        { home: TEAM, away: 'Third', order: 3 },
        { home: TEAM, away: 'First', order: 1 },
        { home: TEAM, away: 'Timed', scheduledAt: '2026-12-12T08:00:00-07:00' },
        { home: TEAM, away: 'Unordered' },
        { home: TEAM, away: 'Second', order: 2 },
      ],
    });
    expect(result.isError, text(result)).toBeFalsy();
    const { matches } = await listed(client);
    expect(matches.map((m) => m.away)).toEqual(['Timed', 'First', 'Second', 'Third', 'Unordered']);
  });

  it('skips a reversed pairing, a duplicate within the call, and an untimed match of the same event', async () => {
    const h = harness();
    const { client } = await connected(h);
    const first = (
      await call(client, 'add_matches', {
        team: TEAM,
        tournament: 'Pool B',
        matches: [
          { home: TEAM, away: 'Mesa Elite 14', scheduledAt: '2026-12-12T08:00:00-07:00' },
          { home: TEAM, away: 'Sandstorm 14' },
        ],
      })
    ).structuredContent as Added;
    const [timed, untimed] = first.created;
    const second = await call(client, 'add_matches', {
      team: TEAM,
      tournament: 'pool b',
      matches: [
        // Same pairing reversed, same instant written in another offset.
        { home: 'mesa elite 14', away: TEAM, scheduledAt: '2026-12-12T09:00:00-06:00' },
        // Untimed, same teams, same event (case aside).
        { home: 'Sandstorm  14', away: TEAM },
        // New, then the same again within this call.
        { home: TEAM, away: 'Rocky Mtn 14', scheduledAt: '2026-12-13T08:00:00-07:00' },
        { home: 'Rocky Mtn 14', away: TEAM, scheduledAt: '2026-12-13T15:00:00Z' },
      ],
    });
    const added = second.structuredContent as Added;
    expect(added.created.map((m) => m.away)).toEqual(['Rocky Mtn 14']);
    const rocky = added.created[0]!.id;
    expect(added.skipped).toEqual([
      {
        existingId: timed!.id,
        home: 'mesa elite 14',
        away: TEAM,
        scheduledAt: '2026-12-12T15:00:00.000Z',
        reason: 'duplicate',
      },
      {
        existingId: rocky,
        home: 'Rocky Mtn 14',
        away: TEAM,
        scheduledAt: '2026-12-13T15:00:00.000Z',
        reason: 'duplicate',
      },
      {
        existingId: untimed!.id,
        home: 'Sandstorm  14',
        away: TEAM,
        scheduledAt: null,
        reason: 'duplicate',
      },
    ]);
    // An untimed match of another event is not a duplicate.
    const other = await call(client, 'add_matches', {
      team: TEAM,
      tournament: 'Pool C',
      matches: [{ home: TEAM, away: 'Sandstorm 14' }],
    });
    expect((other.structuredContent as Added).created).toHaveLength(1);
  });

  it('ranks the team’s full name over its short name over a loose match', async () => {
    const h = harness();
    const owner = await h.signIn(SAM);
    const created = await h.json(
      '/v1/teams',
      { name: TEAM, shortName: 'COAST', color: '#1e3a8a' },
      { headers: h.auth(owner.token) },
    );
    const { team } = (await created.json()) as { team: { id: string } };
    const { client } = await connectAgent(h, SAM);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [
        // A "Coast" club: the full name beats the short name.
        { home: TEAM, away: 'Coast', scheduledAt: '2026-12-12T08:00:00-07:00' },
        // The short name beats a club-mate's loose match.
        { home: 'coast', away: 'Coastline 14 Red', scheduledAt: '2026-12-12T09:00:00-07:00' },
      ],
    });
    expect(result.isError, text(result)).toBeFalsy();
    const matches = await schedule(h, owner.token, team.id);
    expect(matches.map((m) => [m.teams.home.color, m.teams.away.color])).toEqual([
      ['#1e3a8a', '#f97316'],
      ['#1e3a8a', '#f97316'],
    ]);
  });

  it('ignores accents and apostrophes in names', async () => {
    const h = harness();
    const owner = await h.signIn(SAM);
    for (const name of ["St. Mary's 14", 'Élan 14'])
      await h.json('/v1/teams', { name, color: '#1e3a8a' }, { headers: h.auth(owner.token) });
    const { client } = await connectAgent(h, SAM);
    for (const [team, side] of [
      ["St. Mary's 14", 'St Marys 14'],
      ['Élan 14', 'Elan 14'],
    ] as const) {
      const result = await call(client, 'add_matches', {
        team,
        matches: [{ home: 'Rays', away: side, scheduledAt: '2026-12-12T08:00:00-07:00' }],
      });
      expect(result.isError, text(result)).toBeFalsy();
      const { matches } = await listed(client, { team });
      expect(matches.map((m) => m.away)).toEqual([side]);
    }
  });

  it('skips a re-run that spells the team differently', async () => {
    const h = harness();
    const { client } = await connected(h);
    const at = '2026-12-12T08:00:00-07:00';
    const first = (
      await call(client, 'add_matches', {
        team: TEAM,
        matches: [{ home: TEAM, away: 'Mesa Storm 14 Red', scheduledAt: at }],
      })
    ).structuredContent as Added;
    const again = await call(client, 'add_matches', {
      team: TEAM,
      matches: [{ home: 'Coastline 14 Black (SC)', away: 'Mesa Storm 14 Red', scheduledAt: at }],
    });
    expect(again.structuredContent).toEqual({
      created: [],
      skipped: [
        {
          existingId: first.created[0]!.id,
          home: 'Coastline 14 Black (SC)',
          away: 'Mesa Storm 14 Red',
          scheduledAt: '2026-12-12T15:00:00.000Z',
          reason: 'duplicate',
        },
      ],
    });
  });

  it('skips a match at a time the team already plays as time_taken', async () => {
    const h = harness();
    const { client } = await connected(h);
    const first = (
      await call(client, 'add_matches', {
        team: TEAM,
        matches: [
          { home: TEAM, away: 'Mesa Storm 14 Red', scheduledAt: '2026-12-12T08:00:00-07:00' },
        ],
      })
    ).structuredContent as Added;
    const again = (
      await call(client, 'add_matches', {
        team: TEAM,
        matches: [
          // The page moved Mesa's slot to another opponent.
          { home: TEAM, away: 'Sonoran Elite 14', scheduledAt: '2026-12-12T15:00:00Z' },
          // Two new matches at one time: the second can't happen.
          { home: TEAM, away: 'Ironwood 14 Gold', scheduledAt: '2026-12-12T10:00:00-07:00' },
          { home: 'Tucson Heat 14', away: TEAM, scheduledAt: '2026-12-12T10:00:00-07:00' },
        ],
      })
    ).structuredContent as Added;
    expect(again.created.map((m) => m.away)).toEqual(['Ironwood 14 Gold']);
    expect(again.skipped.map((m) => [m.existingId, m.reason])).toEqual([
      [first.created[0]!.id, 'time_taken'],
      [again.created[0]!.id, 'time_taken'],
    ]);
  });

  it('skips an untimed match whose opponent and event are spelled differently', async () => {
    const h = harness();
    const { client } = await connected(h);
    const first = (
      await call(client, 'add_matches', {
        team: TEAM,
        tournament: 'Pool B',
        matches: [{ home: TEAM, away: "St. Mary's 14" }],
      })
    ).structuredContent as Added;
    const again = (
      await call(client, 'add_matches', {
        team: TEAM,
        tournament: 'pool-b',
        matches: [{ home: 'St Marys 14', away: 'Coastline 14 Black, SC' }],
      })
    ).structuredContent as Added;
    expect(again.created).toEqual([]);
    expect(again.skipped.map((m) => [m.existingId, m.reason])).toEqual([
      [first.created[0]!.id, 'duplicate'],
    ]);
  });

  it('skips an untimed match with no event when the same one has no event either', async () => {
    const h = harness();
    const { client } = await connected(h);
    const page = {
      team: TEAM,
      matches: [
        { home: TEAM, away: 'Sandstorm 14' },
        { home: 'Sandstorm 14', away: TEAM },
      ],
    };
    const first = (await call(client, 'add_matches', page)).structuredContent as Added;
    expect(first.created).toHaveLength(1);
    expect(first.skipped.map((s) => s.existingId)).toEqual([first.created[0]!.id]);
    const again = (await call(client, 'add_matches', page)).structuredContent as Added;
    expect(again.created).toEqual([]);
    expect(again.skipped).toHaveLength(2);
  });

  it('refuses a time without a UTC offset, naming the offset', async () => {
    const h = harness();
    const { client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [{ home: TEAM, away: 'Mesa Elite 14', scheduledAt: '2026-12-13T08:00:00' }],
    });
    expect(result.isError).toBe(true);
    expect(text(result)).toContain("needs the venue's UTC offset");
    expect(text(result)).toContain('2026-12-12T08:00:00-07:00');
    expect(await count('match_index')).toBe(0);
  });

  it('names the field Scorebug refused, and says what was added before it', async () => {
    const h = harness();
    const { client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [
        { home: TEAM, away: 'Mesa Elite 14', scheduledAt: '2026-12-12T08:00:00-07:00' },
        {
          home: TEAM,
          away: 'Sandstorm 14',
          scheduledAt: '2026-12-12T09:00:00-07:00',
          court: 'x'.repeat(81),
        },
      ],
    });
    expect(result.isError).toBe(true);
    expect(text(result)).toBe(
      'Scorebug refused Coastline 14 Black vs Sandstorm 14: check its court. The matches before it were added; calling again skips them.',
    );
    expect((await listed(client)).matches.map((m) => m.away)).toEqual(['Mesa Elite 14']);
    expect(await count('match_index')).toBe(1);
  });

  it('takes at most 50 matches a call', async () => {
    const h = harness();
    const { client } = await connected(h);
    const matches = Array.from({ length: 51 }, (_, i) => ({ home: TEAM, away: `Team ${i}` }));
    const result = await call(client, 'add_matches', { team: TEAM, matches });
    expect(result.isError).toBe(true);
    expect(await count('match_index')).toBe(0);
  });

  it('sets the format over the team’s last rules', async () => {
    const h = harness();
    const { client } = await connected(h);
    const result = await call(client, 'add_matches', {
      team: TEAM,
      matches: [
        {
          home: TEAM,
          // A one-letter name inside the team's is still the opponent: whole words only.
          away: 'A',
          scheduledAt: '2026-12-12T08:00:00-07:00',
          format: { bestOf: 5, pointsToWin: 21 },
        },
      ],
    });
    expect(result.isError, text(result)).toBeFalsy();
    const { matches } = await listed(client);
    expect(matches[0]!.format).toEqual({ bestOf: 5, pointsToWin: 21, decidingPointsToWin: 15 });
  });

  it('refuses a team the person is not on', async () => {
    const h = harness();
    const { client } = await connected(h);
    const other = await ownerWithTeam(h, 'other@example.com', 'Sharks');
    for (const name of ['add_matches', 'list_matches']) {
      const result = await call(client, name, {
        team: other.teamId,
        ...(name === 'add_matches' ? { matches: [{ home: 'Sharks', away: 'Rays' }] } : {}),
      });
      expect(result.isError).toBe(true);
      expect(text(result)).toBe(
        `No team named or with ID "${other.teamId}" on your account. Call list_teams.`,
      );
    }
    expect(await count('match_index')).toBe(0);
  });

  it('a match the agent adds is the same on the app’s schedule as one the app adds', async () => {
    const h = harness();
    const { sam, client } = await connected(h);
    const added = (
      await call(client, 'add_matches', {
        team: TEAM,
        tournament: 'Winter Classic',
        matches: [
          {
            home: TEAM,
            away: 'Mesa Elite 14',
            scheduledAt: '2026-12-12T08:00:00-07:00',
            court: 'Court 2',
          },
        ],
      })
    ).structuredContent as Added;
    const fromApp = await h.json(
      `/v1/teams/${sam.teamId}/matches`,
      {
        id: 'app-made',
        deviceId: 'phone-a',
        teams: {
          home: { name: TEAM, shortName: 'C14B', color: '#1e3a8a' },
          away: { name: 'Mesa Elite 14', color: '#f97316' },
        },
        rules: fixture.creation.rules,
        start: false,
        scheduledAt: '2026-12-12T08:00:00-07:00',
        tournament: 'Winter Classic',
        court: 'Court 2',
      },
      { headers: h.auth(sam.token) },
    );
    expect(fromApp.status).toBe(201);
    const matches = await schedule(h, sam.token, sam.teamId);
    const agentMade = matches.find((m) => m.id === added.created[0]!.id)!;
    const appMade = matches.find((m) => m.id === 'app-made')!;
    const comparable = ({ id: _id, createdAt: _c, order: _o, scorer, ...rest }: Snapshot) => ({
      ...rest,
      scorer: { ...scorer, deviceId: 'device' },
    });
    expect(comparable(agentMade)).toEqual(comparable(appMade));
    expect(agentMade.scorer).toEqual({ deviceId: 'agent', epoch: 1 });
    expect(agentMade.status).toBe('upcoming');
  });

  it('lists ended matches only when asked, with scores for started ones', async () => {
    const h = harness();
    const { sam, client } = await connected(h);
    const live = await h.json(
      `/v1/teams/${sam.teamId}/matches`,
      { ...fixture.creation, id: 'live-1' },
      { headers: h.auth(sam.token) },
    );
    const { credential } = (await live.json()) as { credential: { token: string } };
    const point = await h.json(
      '/v1/matches/live-1/commands',
      { ...fixture.command, gameId: 'live-1', issuedAt: new Date().toISOString() },
      { headers: { ...h.auth(credential.token), 'x-scorebug-session': sam.token } },
    );
    expect(point.status).toBe(200);
    const ended = await h.json(
      `/v1/teams/${sam.teamId}/matches`,
      { ...fixture.creation, id: 'ended-1', deviceId: 'phone-b' },
      { headers: h.auth(sam.token) },
    );
    const endedCredential = ((await ended.json()) as { credential: { token: string } }).credential;
    const end = await h.json(
      '/v1/matches/ended-1/commands',
      {
        ...fixture.command,
        commandId: 'end',
        gameId: 'ended-1',
        deviceId: 'phone-b',
        issuedAt: new Date().toISOString(),
        operation: { type: 'end_match', reason: 'Rain' },
      },
      { headers: { ...h.auth(endedCredential.token), 'x-scorebug-session': sam.token } },
    );
    expect(end.status).toBe(200);

    const now = await listed(client);
    expect(now.matches.map((m) => [m.id, m.status])).toEqual([['live-1', 'active']]);
    expect(now.matches[0]!.score).toEqual({
      sets: { home: 0, away: 0 },
      points: { home: 1, away: 0 },
    });
    const all = await listed(client, { team: TEAM, include_ended: true });
    expect(all.matches.map((m) => [m.id, m.status])).toEqual([
      ['live-1', 'active'],
      ['ended-1', 'ended'],
    ]);
    expect(all.matches[1]!.score).toEqual({ sets: { home: 0, away: 0 } });
  });
});

describe('update_match and remove_match', () => {
  async function oneMatch(h: Harness) {
    const { sam, client } = await connected(h);
    const added = (
      await call(client, 'add_matches', {
        team: TEAM,
        tournament: 'Winter Classic',
        matches: [
          {
            home: TEAM,
            away: 'Mesa Elite 14',
            scheduledAt: '2026-12-12T08:00:00-07:00',
            court: 'Court 2',
          },
        ],
      })
    ).structuredContent as Added;
    return { sam, client, id: added.created[0]!.id };
  }

  it('changes an upcoming match and returns it', async () => {
    const h = harness();
    const { sam, client, id } = await oneMatch(h);
    const result = await call(client, 'update_match', {
      match: id,
      away: 'Rocky Mtn 14',
      scheduledAt: '2026-12-12T09:30:00-07:00',
      court: null,
      format: { bestOf: 5 },
    });
    expect(result.isError, text(result)).toBeFalsy();
    expect(result.structuredContent).toMatchObject({
      id,
      status: 'upcoming',
      home: TEAM,
      away: 'Rocky Mtn 14',
      scheduledAt: '2026-12-12T16:30:00.000Z',
      court: null,
      tournament: 'Winter Classic',
      format: { bestOf: 5, pointsToWin: 25, decidingPointsToWin: 15 },
    });
    const [match] = await schedule(h, sam.token, sam.teamId);
    expect(match!.teams).toEqual({
      home: { name: TEAM, shortName: 'C14B', color: '#1e3a8a' },
      away: { name: 'Rocky Mtn 14', shortName: 'Rocky Mt', color: '#f97316' },
    });
  });

  it('refuses a rename that leaves neither side the team', async () => {
    const h = harness();
    const { client, id } = await oneMatch(h);
    const result = await call(client, 'update_match', { match: id, home: 'Coastline 14 Red' });
    expect(result.isError).toBe(true);
    expect(text(result)).toContain('Neither team is Coastline 14 Black.');
  });

  it('removes an upcoming match and frees its ID', async () => {
    const h = harness();
    const { client, id } = await oneMatch(h);
    const result = await call(client, 'remove_match', { match: id });
    expect(result.isError, text(result)).toBeFalsy();
    expect(result.structuredContent).toEqual({ removed: id });
    expect((await listed(client)).matches).toEqual([]);
    expect(await count('match_index')).toBe(0);
  });

  it('refuses to change or remove a match that has started', async () => {
    const h = harness();
    const { sam, client } = await connected(h);
    const live = await h.json(
      `/v1/teams/${sam.teamId}/matches`,
      { ...fixture.creation, id: 'live-1' },
      { headers: h.auth(sam.token) },
    );
    expect(live.status).toBe(201);
    for (const [name, args] of [
      ['update_match', { match: 'live-1', court: 'Court 9' }],
      // A rename is refused as started, not for its names.
      ['update_match', { match: 'live-1', home: 'Rays' }],
      ['remove_match', { match: 'live-1' }],
    ] as const) {
      const result = await call(client, name, args);
      expect(result.isError).toBe(true);
      expect(text(result)).toBe(STARTED);
    }
    expect(await count('match_index')).toBe(1);
  });

  it('says not found for another team’s match or an unknown ID', async () => {
    const h = harness();
    const { client } = await connected(h);
    const other = await ownerWithTeam(h, 'other@example.com', 'Sharks');
    const theirs = await h.json(
      `/v1/teams/${other.teamId}/matches`,
      { ...fixture.creation, id: 'their-match', start: false },
      { headers: h.auth(other.token) },
    );
    expect(theirs.status).toBe(201);
    const messages = new Set<string>();
    for (const match of ['their-match', 'no-such-match'])
      for (const [name, args] of [
        ['update_match', { match, court: 'Court 9' }],
        ['remove_match', { match }],
      ] as const) {
        const result = await call(client, name, args);
        expect(result.isError).toBe(true);
        messages.add(text(result).replace(match, '<id>'));
      }
    expect(messages.size).toBe(1);
    expect([...messages]).toEqual(['No match "<id>" on your teams.']);
    expect(await count('match_index')).toBe(1);
  });
});

describe('what the team object sees', () => {
  it('gets the member, never the agent’s bearer token or headers', async () => {
    const seen: Request[] = [];
    const TEAM_OBJECTS = {
      getByName: (name: string) => ({
        fetch: (request: Request) => {
          seen.push(request.clone());
          return env.TEAM.getByName(name).fetch(request);
        },
      }),
    } as unknown as Env['TEAM'];
    const h = harness({ env: { TEAM: TEAM_OBJECTS } });
    const { sam, client } = await connected(h);
    seen.length = 0;
    const added = await call(client, 'add_matches', {
      team: TEAM,
      matches: [{ home: TEAM, away: 'Mesa Elite 14', scheduledAt: '2026-12-12T08:00:00-07:00' }],
    });
    expect(added.isError, text(added)).toBeFalsy();
    const { id } = (added.structuredContent as Added).created[0]!;
    await call(client, 'update_match', { match: id, court: 'Court 9' });
    await call(client, 'remove_match', { match: id });
    expect(seen.map((r) => `${r.method} ${new URL(r.url).pathname}`)).toEqual([
      'GET /v1/matches/schedule',
      'POST /v1/matches',
      'GET /v1/matches/schedule',
      `PATCH /v1/matches/${id}`,
      `DELETE /v1/matches/${id}`,
    ]);
    for (const request of seen) {
      expect(request.headers.get('authorization')).toBeNull();
      expect(request.headers.get('x-scorebug-member')).toBe(sam.personId);
      expect(request.headers.get('x-scorebug-role')).toBe('owner');
      expect([...request.headers.keys()].sort()).toEqual(
        request.method === 'GET'
          ? ['x-scorebug-member', 'x-scorebug-role', 'x-scorebug-team']
          : ['content-type', 'x-scorebug-member', 'x-scorebug-role', 'x-scorebug-team'],
      );
    }
  });
});

describe('scopes', () => {
  it('a read-only token has no write tools', async () => {
    const h = harness();
    const { client } = await connected(h, 'matches:read');
    const { tools } = await client.listTools();
    expect(tools.map((tool) => tool.name).sort()).toEqual(['list_matches', 'list_teams']);
  });

  it('a write-only token adds matches but cannot list them', async () => {
    const h = harness();
    const { sam, client } = await connected(h, 'matches:write');
    const { tools } = await client.listTools();
    expect(tools.map((tool) => tool.name).sort()).toEqual([
      'add_matches',
      'remove_match',
      'update_match',
    ]);
    const added = await call(client, 'add_matches', {
      team: TEAM,
      matches: [{ home: TEAM, away: 'Mesa Elite 14', scheduledAt: '2026-12-12T08:00:00-07:00' }],
    });
    expect(added.isError, text(added)).toBeFalsy();
    expect(await schedule(h, sam.token, sam.teamId)).toHaveLength(1);
    const refused = await client
      .callTool({ name: 'list_matches', arguments: { team: TEAM } })
      .catch((error: unknown) => ({
        isError: true,
        content: [{ type: 'text', text: String(error) }],
      }));
    expect(refused.isError).toBe(true);
    // With no list_teams to call, an unknown team sends the agent to the user.
    const unknown = await call(client, 'add_matches', {
      team: 'Coastline',
      matches: [{ home: 'Coastline', away: 'Mesa Elite 14' }],
    });
    expect(text(unknown)).toBe(
      'No team named or with ID "Coastline" on your account. Ask the user for the team\'s exact name in Scorebug.',
    );
  });

  it('describes the tools for the agent', async () => {
    const h = harness();
    const { client } = await connected(h);
    const { tools } = await client.listTools();
    const byName = Object.fromEntries(tools.map((tool) => [tool.name, tool]));
    expect(byName.add_matches!.description).toBe(
      "Add upcoming matches to a team's schedule. Use it after reading a tournament schedule page: find the matches the user's team plays (match on team name, club name or division), and for each give home and away team names as the page shows them, the start time as ISO 8601 with the venue's UTC offset (look up the venue's time zone; tournament pages show local time), the court, and the order of play when there is no time. Put the event name in `tournament`. Safe to repeat: matches already scheduled with the same teams and time are skipped. A match at a time the team already plays is skipped as time_taken; use update_match to change that match instead.",
    );
    expect(byName.update_match!.description).toContain(
      'Use it to move a match to a new time or court, or to give an untimed match its time.',
    );
    expect(byName.add_matches!.annotations).toMatchObject({
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: true,
    });
    expect(byName.list_matches!.annotations).toMatchObject({ readOnlyHint: true });
    expect(byName.remove_match!.annotations).toMatchObject({ destructiveHint: true });
    for (const name of ['update_match', 'remove_match'])
      expect(byName[name]!.description).toContain(
        "Only upcoming matches; a match that has started can't be changed.",
      );
  });
});
