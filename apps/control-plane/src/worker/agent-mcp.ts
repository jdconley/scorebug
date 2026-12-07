import { createMcpHandler, McpServer } from '@modelcontextprotocol/server';
import { z } from 'zod';
import type { McpFetch } from './agent-oauth.js';
import { registerScheduleTools } from './agent-schedule-tools.js';
import { agentTool, toolData, type AgentContext, type ToolRegistrar } from './agent-tools.js';
import { Directory } from './directory.js';

// The MCP server behind /mcp: a fresh one per request (both the 2026 and 2025 protocol eras,
// stateless), with the tools the token's scopes allow, acting as the person who approved it.

/** The tool groups every request's server gets, each tool gated by its scope. */
const REGISTRARS: ToolRegistrar[] = [registerTeamTools, registerScheduleTools];

/** The /mcp handler. */
export function agentMcp(deps: { now: () => number }): McpFetch {
  return (request, env, ctx) => {
    const dir = new Directory(env.DB, deps.now);
    const handler = createMcpHandler(
      ({ authInfo }) =>
        createAgentServer({
          env,
          dir,
          scopes: authInfo?.scopes ?? [],
          personId: String(authInfo?.extra?.personId),
        }),
      {
        legacy: 'stateless',
        responseMode: 'json',
        onerror: (error) => console.error('agent_mcp_error', String(error)),
      },
    );
    return handler.fetch(request, {
      authInfo: {
        token: ctx.auth.token,
        clientId: ctx.auth.clientId ?? '',
        scopes: ctx.auth.scope,
        ...(ctx.auth.expiresAt === undefined ? {} : { expiresAt: ctx.auth.expiresAt }),
        extra: { personId: ctx.props.personId },
      },
    });
  };
}

export function createAgentServer(ctx: AgentContext): McpServer {
  const server = new McpServer(
    { name: 'scorebug', title: 'Scorebug', version: '1.0.0' },
    { instructions: instructions(ctx.scopes) },
  );
  for (const register of REGISTRARS) register(server, ctx);
  return server;
}

/** How to use the tools this token has. */
function instructions(scopes: readonly string[]): string {
  const about = "Scorebug keeps a volleyball team's match schedule.";
  const offset = "Times need the venue's UTC offset.";
  const read = scopes.includes('matches:read');
  if (!scopes.includes('matches:write')) return `${about} Call list_teams to find the user's team.`;
  if (read)
    return `${about} To add matches from a tournament link: read the page yourself, call list_teams to find the user's team, then add_matches with that team's matches. ${offset} Before adding, call list_matches; use update_match for a match whose time or court changed rather than adding it again.`;
  return `${about} To add matches from a tournament link: read the page yourself, ask the user for their team's exact name in Scorebug, then call add_matches with it and that team's matches. ${offset} Use update_match for a match whose time or court changed rather than adding it again.`;
}

// ------------------------------------------------------------------ teams

const TeamsOutput = z.object({
  teams: z.array(
    z.object({
      id: z.string(),
      name: z.string(),
      shortName: z.string(),
      role: z.enum(['owner', 'member']),
    }),
  ),
});

export function registerTeamTools(server: McpServer, ctx: AgentContext): void {
  agentTool(
    server,
    ctx,
    {
      name: 'list_teams',
      scope: 'matches:read',
      title: 'List teams',
      description: "The user's Scorebug teams. Call first to find the team the user means.",
      outputSchema: TeamsOutput,
      annotations: { readOnlyHint: true },
    },
    async (_args, person) => {
      const teams = await ctx.dir.teamsFor(person.id);
      return toolData({
        teams: teams.map(({ id, name, shortName, role }) => ({ id, name, shortName, role })),
      });
    },
  );
}
