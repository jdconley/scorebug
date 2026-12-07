import { randomUUID } from 'node:crypto';
import type { McpServer } from '@modelcontextprotocol/server';
import type { MatchRules, MatchSnapshot, ScheduleResponse, Team } from '@scorebug/protocol';
import { z } from 'zod';
import { agentTool, resolveTeam, toolData, toolError, type AgentContext } from './agent-tools.js';
import type { Team as ScorebugTeam } from './directory.js';
import { teamMatches, teamOf, type Member } from './match-forwarding.js';

// The schedule tools: list_matches, add_matches, update_match, remove_match. They send the team
// object the same requests the app sends, through the same code (teamMatches), so its schemas
// and its store decide what is valid.

const MAX_MATCHES = 50;
/** The app's opponent colour, and the one used when the team itself is that colour. */
const OPPONENT_COLOR = '#f97316';
const OPPONENT_COLOR_ALT = '#2563eb';
/** The app's format for a team's first match. */
const APP_RULES: MatchRules = {
  bestOf: 3,
  pointsToWin: 25,
  decidingPointsToWin: 15,
  winBy: 2,
  pointCap: null,
};
/** The tools' device: a phone that starts the match later takes over as scorer. */
const AGENT_DEVICE = 'agent';

const STARTED = 'That match has started. Only upcoming matches can change.';
const notFound = (id: string) => `No match "${id}" on your teams.`;

// ------------------------------------------------------------------ schemas

const startTime = z.iso.datetime({
  offset: true,
  error:
    "The start time needs the venue's UTC offset, e.g. 2026-12-12T08:00:00-07:00. Look up the venue's time zone.",
});
const sideName = (side: string) =>
  z
    .string()
    .trim()
    .min(1)
    .describe(
      `The ${side} team's name as the page shows it. One side must be the user's team as list_teams names it.`,
    );
const format = z
  .object({
    bestOf: z.union([z.literal(3), z.literal(5)]).describe('Sets in the match.'),
    pointsToWin: z.number().int().optional().describe('Points to win a set.'),
    decidingPointsToWin: z.number().int().optional().describe('Points to win the deciding set.'),
  })
  .describe("Leave out for the team's usual format.");
const team = z.string().describe("The team's ID or exact name, from list_teams.");
const court = z.string().describe('The court, e.g. "Court 4".');
const tournament = z.string().describe('The event name.');

const AddInput = z.object({
  team,
  tournament: tournament.optional(),
  matches: z
    .array(
      z.object({
        home: sideName('home'),
        away: sideName('away'),
        scheduledAt: startTime
          .optional()
          .describe("Start time, ISO 8601 with the venue's UTC offset. Leave out if none."),
        court: court.optional(),
        order: z
          .number()
          .int()
          .optional()
          .describe('Order of play on the page, for matches with no time.'),
        format: format.optional(),
      }),
    )
    .min(1)
    .max(MAX_MATCHES)
    .describe(`At most ${MAX_MATCHES}.`),
});
const ListInput = z.object({
  team,
  include_ended: z.boolean().optional().describe('Also list matches that ended in the last day.'),
});
const UpdateInput = z.object({
  match: z.string().describe('The match ID, from list_matches or add_matches.'),
  home: sideName('home').optional(),
  away: sideName('away').optional(),
  scheduledAt: startTime.nullable().optional().describe('New start time; null clears it.'),
  court: court.nullable().optional(),
  tournament: tournament.nullable().optional(),
  format: format.optional(),
});
const RemoveInput = z.object({
  match: z.string().describe('The match ID, from list_matches or add_matches.'),
});

const sides = z.object({ home: z.number(), away: z.number() });
const MatchOutput = z.object({
  id: z.string(),
  status: z.enum(['upcoming', 'active', 'ended']),
  home: z.string(),
  away: z.string(),
  scheduledAt: z.string().nullable(),
  order: z.number(),
  tournament: z.string().nullable(),
  court: z.string().nullable(),
  format: z.object({
    bestOf: z.number(),
    pointsToWin: z.number(),
    decidingPointsToWin: z.number(),
  }),
  score: z.object({ sets: sides, points: sides.optional() }).optional(),
});
const ListOutput = z.object({
  team: z.object({ id: z.string(), name: z.string() }),
  matches: z.array(MatchOutput),
});
const briefFields = {
  home: z.string(),
  away: z.string(),
  scheduledAt: z.string().nullable(),
};
const AddOutput = z.object({
  created: z.array(z.object({ id: z.string(), ...briefFields })),
  skipped: z.array(
    z.object({
      existingId: z.string(),
      ...briefFields,
      reason: z.enum(['duplicate', 'time_taken']),
    }),
  ),
});
const RemoveOutput = z.object({ removed: z.string() });

// ------------------------------------------------------------------ rules of the tools

/**
 * A name for comparing: lower case, accents and apostrophes dropped, anything else but letters
 * and digits as single spaces. "St. Mary's 14" and "St Marys 14" are both "st marys 14";
 * "Élan" is "elan"; "Black-SC" is "black sc".
 */
const words = (value: string) =>
  value
    .normalize('NFKD')
    .replace(/\p{M}/gu, '')
    .toLowerCase()
    .replace(/['’]/g, '')
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim();

/** Whether `part` appears in `name` as whole words (both from `words`). */
const hasWords = (name: string, part: string) => ` ${name} `.includes(` ${part} `);

/**
 * How closely a side's name is the team: 3 its full name, 2 its short name, 1 containing or
 * contained in the full name word for word ("Coastline 14" and "Coastline 14 Black, SC" are
 * Coastline 14 Black; "Coast" and "A" are not), 0 not the team. Never part of the short name.
 */
function teamRank(name: string, team: ScorebugTeam): number {
  const side = words(name);
  const full = words(team.name);
  if (side === full) return 3;
  if (side === words(team.shortName)) return 2;
  return side && (hasWords(side, full) || hasWords(full, side)) ? 1 : 0;
}

/**
 * Which side is the team: the one that is it most closely. A message if neither is, or both are
 * equally.
 */
function teamSide(home: string, away: string, team: ScorebugTeam): Side | { message: string } {
  const homeRank = teamRank(home, team);
  const awayRank = teamRank(away, team);
  if (homeRank === 0 && awayRank === 0)
    return {
      message: `${home} vs ${away}: Neither team is ${team.name}. Use the team's name for its side.`,
    };
  if (homeRank === awayRank)
    return {
      message: `${home} vs ${away}: Both teams look like ${team.name}. Use exactly "${team.name}" for its side.`,
    };
  return homeRank > awayRank ? 'home' : 'away';
}

type Side = 'home' | 'away';
/** The team object defaults the opponent's short name from its name. */
type Opponent = { name: string; color: string };
type Sides = { home: Team | Opponent; away: Team | Opponent };

/**
 * Both sides as the team object takes them, in the page's orientation: the team's side in its
 * colour and short name, the other in the opponent colour.
 */
function colourTeams(
  home: string,
  away: string,
  team: ScorebugTeam,
): { teams: Sides; opponent: string } | { message: string } {
  const side = teamSide(home, away, team);
  if (typeof side !== 'string') return side;
  const ours: Team = { name: '', shortName: team.shortName, color: team.color };
  const opponent: Opponent = {
    name: '',
    color: team.color.toLowerCase() === OPPONENT_COLOR ? OPPONENT_COLOR_ALT : OPPONENT_COLOR,
  };
  return {
    teams: {
      home: { ...(side === 'home' ? ours : opponent), name: home },
      away: { ...(side === 'home' ? opponent : ours), name: away },
    },
    opponent: side === 'home' ? away : home,
  };
}

const utc = (value: string | null | undefined) =>
  value === null || value === undefined ? null : new Date(value).toISOString();

/** A scheduled match as add_matches compares it: who the team plays, when, at what event. */
type Slot = {
  id: string;
  /** Its opponent, from `words`; both sides when it can't tell which is the team. */
  opponents: string[];
  scheduledAt: string | null;
  tournament: string;
};

function slotOf(match: MatchSnapshot, team: ScorebugTeam): Slot {
  const { home, away } = match.teams;
  const side = teamSide(home.name, away.name, team);
  return {
    id: match.id,
    opponents:
      typeof side === 'string'
        ? [words(side === 'home' ? away.name : home.name)]
        : [words(home.name), words(away.name)],
    scheduledAt: match.scheduledAt,
    tournament: words(match.tournament ?? ''),
  };
}

/**
 * Whether a requested match is already on the schedule. A timed one is when the team already
 * plays at that instant: a duplicate against the same opponent, else the time is taken. An
 * untimed one is a duplicate of an untimed match against the same opponent at the same event.
 */
function existing(
  want: Omit<Slot, 'id'>,
  known: Slot[],
): { existingId: string; reason: 'duplicate' | 'time_taken' } | null {
  const opponent = want.opponents[0]!;
  if (want.scheduledAt !== null) {
    const same = known.filter((slot) => slot.scheduledAt === want.scheduledAt);
    const match = same.find((slot) => slot.opponents.includes(opponent));
    if (match) return { existingId: match.id, reason: 'duplicate' };
    return same[0] ? { existingId: same[0].id, reason: 'time_taken' } : null;
  }
  const match = known.find(
    (slot) =>
      slot.scheduledAt === null &&
      slot.tournament === want.tournament &&
      slot.opponents.includes(opponent),
  );
  return match ? { existingId: match.id, reason: 'duplicate' } : null;
}

/** A match as the tools show it. */
function matchView(match: MatchSnapshot): z.infer<typeof MatchOutput> {
  const { bestOf, pointsToWin, decidingPointsToWin } = match.rules;
  const { score } = match;
  return {
    id: match.id,
    status: match.status,
    home: match.teams.home.name,
    away: match.teams.away.name,
    scheduledAt: match.scheduledAt,
    order: match.order,
    tournament: match.tournament,
    court: match.court,
    format: { bestOf, pointsToWin, decidingPointsToWin },
    ...(match.status === 'upcoming'
      ? {}
      : {
          score: {
            sets: { home: score.homeSets, away: score.awaySets },
            ...(match.status === 'active'
              ? { points: { home: score.home, away: score.away } }
              : {}),
          },
        }),
  };
}

/**
 * What a 400 from the team object was about, in plain words. Its body is the zod result, whose
 * error message is the issues as JSON.
 */
async function refusal(response: Response, what: string): Promise<string> {
  const body = (await response.json().catch(() => null)) as {
    error?: { message?: unknown };
  } | null;
  let path: unknown[] = [];
  try {
    const issues = JSON.parse(String(body?.error?.message)) as { path?: unknown[] }[];
    path = issues[0]?.path ?? [];
  } catch {
    // Not a validation error: name no field.
  }
  const [first, second] = path.map(String);
  const field =
    first === 'teams'
      ? `${second ?? 'team'} team name`
      : first === 'rules'
        ? 'format'
        : first === 'scheduledAt'
          ? 'start time'
          : (first ?? 'details');
  return `Scorebug refused ${what}: check its ${field}.`;
}

// ------------------------------------------------------------------ tools

export function registerScheduleTools(server: McpServer, ctx: AgentContext): void {
  const matches = teamMatches(ctx.env, ctx.dir.now);
  const schedule = async (teamId: string, member: Member): Promise<ScheduleResponse> => {
    const response = await matches.request(teamId, member, { method: 'GET', path: '/schedule' });
    if (!response.ok) throw new Error(`schedule ${response.status}`);
    return (await response.json()) as ScheduleResponse;
  };

  /** The person's team that holds the match, or null: not theirs or not a match. */
  const matchTeam = async (personId: string, id: string) => {
    const teamId = await teamOf(ctx.env, id);
    if (!teamId) return null;
    const found = await resolveTeam(ctx.dir, personId, teamId, ctx.scopes);
    return found.ok && found.team.id === teamId ? found.team : null;
  };

  agentTool(
    server,
    ctx,
    {
      name: 'list_matches',
      scope: 'matches:read',
      title: 'List matches',
      description:
        "A team's schedule: upcoming and live matches, next first, with the IDs update_match and remove_match take.",
      inputSchema: ListInput,
      outputSchema: ListOutput,
      annotations: { readOnlyHint: true },
    },
    async (args, person) => {
      const found = await resolveTeam(ctx.dir, person.id, args.team, ctx.scopes);
      if (!found.ok) return toolError(found.message);
      const { id, name, role } = found.team;
      const { matches: all } = await schedule(id, { id: person.id, role });
      const shown = args.include_ended ? all : all.filter((match) => match.status !== 'ended');
      return toolData({ team: { id, name }, matches: shown.map(matchView) });
    },
  );

  agentTool(
    server,
    ctx,
    {
      name: 'add_matches',
      scope: 'matches:write',
      title: 'Add matches',
      description:
        "Add upcoming matches to a team's schedule. Use it after reading a tournament schedule page: find the matches the user's team plays (match on team name, club name or division), and for each give home and away team names as the page shows them, the start time as ISO 8601 with the venue's UTC offset (look up the venue's time zone; tournament pages show local time), the court, and the order of play when there is no time. Put the event name in `tournament`. Safe to repeat: matches already scheduled with the same teams and time are skipped. A match at a time the team already plays is skipped as time_taken; use update_match to change that match instead.",
      inputSchema: AddInput,
      outputSchema: AddOutput,
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true },
    },
    async (args, person) => {
      const found = await resolveTeam(ctx.dir, person.id, args.team, ctx.scopes);
      if (!found.ok) return toolError(found.message);
      const team = found.team;
      const member: Member = { id: person.id, role: team.role };

      // Check every match before adding any.
      const coloured = args.matches.map((match) => colourTeams(match.home, match.away, team));
      const problems = coloured.flatMap((c) => ('message' in c ? [c.message] : []));
      if (problems.length) return toolError([...problems, 'No matches were added.'].join('\n'));
      const sides = coloured.flatMap((c) => ('teams' in c ? [c] : []));

      // Timed first by time, then the page's order of play, then as given: the store appends
      // each new match to the schedule, so untimed ones keep this sequence.
      const sequence = args.matches
        .map((match, index) => ({
          match,
          index,
          ...sides[index]!,
          scheduledAt: utc(match.scheduledAt),
        }))
        .sort(
          (a, b) =>
            (a.scheduledAt === null ? Infinity : Date.parse(a.scheduledAt)) -
              (b.scheduledAt === null ? Infinity : Date.parse(b.scheduledAt)) ||
            (a.match.order ?? Infinity) - (b.match.order ?? Infinity) ||
            a.index - b.index,
        );

      const current = await schedule(team.id, member);
      const rules = current.defaultRules ?? APP_RULES;
      const known = current.matches
        .filter((match) => match.status !== 'ended')
        .map((match) => slotOf(match, team));
      const event = words(args.tournament ?? '');
      const created: z.infer<typeof AddOutput>['created'] = [];
      const skipped: z.infer<typeof AddOutput>['skipped'] = [];
      for (const { match, teams, opponent, scheduledAt } of sequence) {
        const want = { opponents: [words(opponent)], scheduledAt, tournament: event };
        const brief = { home: match.home, away: match.away, scheduledAt };
        const already = existing(want, known);
        if (already) {
          skipped.push({ ...already, ...brief });
          continue;
        }
        const id = randomUUID();
        const response = await matches.request(team.id, member, {
          method: 'POST',
          path: '',
          body: JSON.stringify({
            id,
            deviceId: AGENT_DEVICE,
            teams,
            rules: { ...rules, ...match.format },
            start: false,
            ...(match.scheduledAt === undefined ? {} : { scheduledAt: match.scheduledAt }),
            ...(args.tournament === undefined ? {} : { tournament: args.tournament }),
            ...(match.court === undefined ? {} : { court: match.court }),
          }),
        });
        if (response.status !== 201) {
          if (response.status !== 400) throw new Error(`create ${response.status}`);
          const added = created.length
            ? ' The matches before it were added; calling again skips them.'
            : ' No matches were added.';
          return toolError(`${await refusal(response, `${match.home} vs ${match.away}`)}${added}`);
        }
        created.push({ id, ...brief });
        known.push({ id, ...want });
      }
      return toolData({ created, skipped });
    },
  );

  agentTool(
    server,
    ctx,
    {
      name: 'update_match',
      scope: 'matches:write',
      title: 'Change a match',
      description:
        "Change a match's teams, start time, court, event or format. Use it to move a match to a new time or court, or to give an untimed match its time. Only upcoming matches; a match that has started can't be changed.",
      inputSchema: UpdateInput,
      outputSchema: MatchOutput,
      annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true },
    },
    async (args, person) => {
      const team = await matchTeam(person.id, args.match);
      if (!team) return toolError(notFound(args.match));
      const member: Member = { id: person.id, role: team.role };
      const current = (await schedule(team.id, member)).matches.find((m) => m.id === args.match);
      if (current?.status !== 'upcoming') return toolError(STARTED);
      let teams: Sides | undefined;
      if (args.home !== undefined || args.away !== undefined) {
        const coloured = colourTeams(
          args.home ?? current.teams.home.name,
          args.away ?? current.teams.away.name,
          team,
        );
        if ('message' in coloured) return toolError(coloured.message);
        teams = coloured.teams;
      }
      const response = await matches.request(team.id, member, {
        method: 'PATCH',
        path: `/${args.match}`,
        body: JSON.stringify({
          ...(teams ? { teams } : {}),
          ...(args.format ? { rules: { ...current.rules, ...args.format } } : {}),
          ...(args.scheduledAt === undefined ? {} : { scheduledAt: args.scheduledAt }),
          ...(args.court === undefined ? {} : { court: args.court }),
          ...(args.tournament === undefined ? {} : { tournament: args.tournament }),
        }),
      });
      const failed = await failure(response, args.match, 'the change');
      if (failed) return failed;
      const { snapshot } = (await response.json()) as { snapshot: MatchSnapshot };
      return toolData(matchView(snapshot));
    },
  );

  agentTool(
    server,
    ctx,
    {
      name: 'remove_match',
      scope: 'matches:write',
      title: 'Remove a match',
      description:
        "Remove a match from its team's schedule. Only upcoming matches; a match that has started can't be changed.",
      inputSchema: RemoveInput,
      outputSchema: RemoveOutput,
      annotations: { readOnlyHint: false, destructiveHint: true, idempotentHint: true },
    },
    async (args, person) => {
      const team = await matchTeam(person.id, args.match);
      if (!team) return toolError(notFound(args.match));
      const response = await matches.request(
        team.id,
        { id: person.id, role: team.role },
        { method: 'DELETE', path: `/${args.match}` },
      );
      const failed = await failure(response, args.match, 'the match');
      if (failed) return failed;
      return toolData({ removed: args.match });
    },
  );

  /** A tool error for a refused change, or null when the team object took it. */
  async function failure(response: Response, id: string, what: string) {
    if (response.ok) return null;
    if (response.status === 400) return toolError(await refusal(response, what));
    const { error } = (await response.json().catch(() => ({}))) as { error?: unknown };
    if (error === 'match_started') return toolError(STARTED);
    if (error === 'match_not_found') return toolError(notFound(id));
    throw new Error(`team object ${response.status} ${String(error)}`);
  }
}
