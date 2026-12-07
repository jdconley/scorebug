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
const notFound = (id: string) => `No match “${id}” on your teams.`;

// ------------------------------------------------------------------ schemas

const startTime = z.iso.datetime({
  offset: true,
  error:
    "The start time needs the venue's UTC offset, e.g. 2026-12-12T08:00:00-07:00. Look up the venue's time zone.",
});
const teamSide = (side: string) =>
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
        home: teamSide('home'),
        away: teamSide('away'),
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
  home: teamSide('home').optional(),
  away: teamSide('away').optional(),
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
    z.object({ existingId: z.string(), ...briefFields, reason: z.literal('duplicate') }),
  ),
});
const RemoveOutput = z.object({ removed: z.string() });

// ------------------------------------------------------------------ rules of the tools

/** Case-folded with whitespace collapsed. */
const fold = (value: string) => value.trim().replace(/\s+/g, ' ').toLowerCase();

/** Lower case, with anything but letters and digits as single spaces: "Black-SC" is "black sc". */
const words = (value: string) =>
  value
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, ' ')
    .trim();

/** Whether `part` appears in `name` as whole words (both from `words`). */
const hasWords = (name: string, part: string) => ` ${name} `.includes(` ${part} `);

/**
 * How a side's name matches the team: `exact` when it is the team's name or short name, `loose`
 * when it contains or is contained in the full name, word for word ("Coastline 14" and
 * "Coastline 14 Black, SC" are Coastline 14 Black; "Coast" and "A" are not), else null. Never
 * part of the short name.
 */
function teamMatch(name: string, team: ScorebugTeam): 'exact' | 'loose' | null {
  const side = words(name);
  const full = words(team.name);
  if (side === full || side === words(team.shortName)) return 'exact';
  return side && (hasWords(side, full) || hasWords(full, side)) ? 'loose' : null;
}

/** The team object defaults the opponent's short name from its name. */
type Opponent = { name: string; color: string };
type Sides = { home: Team | Opponent; away: Team | Opponent };

/**
 * Both sides as the team object takes them, in the page's orientation: the team's side in its
 * colour and short name, the other in the opponent colour. A message if neither is the team, or
 * both are and not just one of them has the team's exact name.
 */
function colourTeams(
  home: string,
  away: string,
  team: ScorebugTeam,
): { teams: Sides } | { message: string } {
  const homeMatch = teamMatch(home, team);
  const awayMatch = teamMatch(away, team);
  if (!homeMatch && !awayMatch)
    return {
      message: `${home} vs ${away}: Neither team is ${team.name}. Use the team's name for its side.`,
    };
  let homeIsTeam = Boolean(homeMatch);
  if (homeMatch && awayMatch) {
    // Both look like the team (a club-mate): the one named exactly is it.
    if (homeMatch === awayMatch)
      return {
        message: `${home} vs ${away}: Both teams look like ${team.name}. Use exactly "${team.name}" for its side.`,
      };
    homeIsTeam = homeMatch === 'exact';
  }
  const ours: Team = { name: '', shortName: team.shortName, color: team.color };
  const opponent: Opponent = {
    name: '',
    color: team.color.toLowerCase() === OPPONENT_COLOR ? OPPONENT_COLOR_ALT : OPPONENT_COLOR,
  };
  return {
    teams: {
      home: { ...(homeIsTeam ? ours : opponent), name: home },
      away: { ...(homeIsTeam ? opponent : ours), name: away },
    },
  };
}
const utc = (value: string | null | undefined) =>
  value === null || value === undefined ? null : new Date(value).toISOString();

type Wanted = { home: string; away: string; scheduledAt: string | null; tournament: string | null };
/** Same teams either way round, and the same instant, or both untimed in the same event. */
function sameMatch(a: Wanted, b: Wanted): boolean {
  const pair = (m: Wanted) => [fold(m.home), fold(m.away)];
  const [ah, aa] = pair(a);
  const [bh, ba] = pair(b);
  if (!((ah === bh && aa === ba) || (ah === ba && aa === bh))) return false;
  if (a.scheduledAt !== null || b.scheduledAt !== null) return a.scheduledAt === b.scheduledAt;
  return fold(a.tournament ?? '') === fold(b.tournament ?? '');
}

const wantedOf = (match: MatchSnapshot): Wanted => ({
  home: match.teams.home.name,
  away: match.teams.away.name,
  scheduledAt: match.scheduledAt,
  tournament: match.tournament,
});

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
    const found = await resolveTeam(ctx.dir, personId, teamId);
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
      const found = await resolveTeam(ctx.dir, person.id, args.team);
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
        "Add upcoming matches to a team's schedule. Use it after reading a tournament schedule page: find the matches the user's team plays (match on team name, club name or division), and for each give home and away team names as the page shows them, the start time as ISO 8601 with the venue's UTC offset (look up the venue's time zone; tournament pages show local time), the court, and the order of play when there is no time. Put the event name in `tournament`. Safe to repeat: matches already scheduled with the same teams and time are skipped.",
      inputSchema: AddInput,
      outputSchema: AddOutput,
      annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: true },
    },
    async (args, person) => {
      const found = await resolveTeam(ctx.dir, person.id, args.team);
      if (!found.ok) return toolError(found.message);
      const team = found.team;
      const member: Member = { id: person.id, role: team.role };

      // Check every match before adding any.
      const coloured = args.matches.map((match) => colourTeams(match.home, match.away, team));
      const problems = coloured.flatMap((c) => ('message' in c ? [c.message] : []));
      if (problems.length) return toolError([...problems, 'No matches were added.'].join('\n'));
      const sides = coloured.flatMap((c) => ('teams' in c ? [c.teams] : []));

      // Timed first by time, then the page's order of play, then as given: the store appends
      // each new match to the schedule, so untimed ones keep this sequence.
      const sequence = args.matches
        .map((match, index) => ({
          match,
          index,
          teams: sides[index]!,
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
        .map((match) => ({ id: match.id, ...wantedOf(match) }));
      const tournamentName = args.tournament ?? null;
      const created: z.infer<typeof AddOutput>['created'] = [];
      const skipped: z.infer<typeof AddOutput>['skipped'] = [];
      for (const { match, teams, scheduledAt } of sequence) {
        const want: Wanted = {
          home: match.home,
          away: match.away,
          scheduledAt,
          tournament: tournamentName,
        };
        const brief = { home: match.home, away: match.away, scheduledAt };
        const duplicate = known.find((other) => sameMatch(other, want));
        if (duplicate) {
          skipped.push({ existingId: duplicate.id, ...brief, reason: 'duplicate' });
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
        "Change a match's teams, start time, court, event or format. Only upcoming matches; a match that has started can't be changed.",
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
