import {
  createMcpHandler,
  McpServer,
  type CallToolResult,
  type StandardSchemaWithJSON,
  type ToolAnnotations,
  type ToolCallback,
} from '@modelcontextprotocol/server';
import { z } from 'zod';
import type { AGENT_SCOPES, McpFetch } from './agent-oauth.js';
import { Directory, type Person, type Team, type TeamRole } from './directory.js';
import type { Env } from './env.js';

// The MCP server behind /mcp: a fresh one per request (both the 2026 and 2025 protocol eras,
// stateless), with the tools the token's scopes allow, acting as the person who approved it.

const INSTRUCTIONS =
  "Scorebug keeps a volleyball team's match schedule. To add matches from a tournament link: read the page yourself, call list_teams to find the user's team, then add_matches with that team's matches. Times need the venue's UTC offset.";
const ACCOUNT_GONE = 'This Scorebug account no longer exists. Reconnect Scorebug.';
const TOOL_FAILED = 'Scorebug could not do that just now. Try again.';

type AgentScope = (typeof AGENT_SCOPES)[number];

/** What a request's tools act with. `person` is null once the account is deleted. */
export type AgentContext = {
  env: Env;
  dir: Directory;
  scopes: readonly string[];
  person: Person | null;
};

/** Adds a group of tools to a request's server. */
export type ToolRegistrar = (server: McpServer, ctx: AgentContext) => void;

/** The tool groups every request's server gets, each tool gated by its scope. */
const REGISTRARS: ToolRegistrar[] = [registerTeamTools];

/** The /mcp handler. */
export function agentMcp(deps: { now: () => number }): McpFetch {
  return (request, env, ctx) => {
    const dir = new Directory(env.DB, deps.now);
    const handler = createMcpHandler(
      async ({ authInfo }) => {
        const personId = authInfo?.extra?.personId;
        const person = typeof personId === 'string' ? await dir.person(personId) : null;
        return createAgentServer({ env, dir, scopes: authInfo?.scopes ?? [], person });
      },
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
    { instructions: INSTRUCTIONS },
  );
  for (const register of REGISTRARS) register(server, ctx);
  return server;
}

// ------------------------------------------------------------------ tools

/** A tool's result: `data` as structured content and as JSON text, for clients that read only
 * text. */
export const toolData = (data: Record<string, unknown>): CallToolResult => ({
  structuredContent: data,
  content: [{ type: 'text', text: JSON.stringify(data) }],
});

/** A failed tool call: one plain sentence the agent can act on. */
export const toolError = (message: string): CallToolResult => ({
  isError: true,
  content: [{ type: 'text', text: message }],
});

/** Whether the token allows `scope`. Changing matches implies seeing them. */
const allows = (granted: readonly string[], scope: AgentScope) =>
  granted.includes(scope) || (scope === 'matches:read' && granted.includes('matches:write'));

type ToolArgs<In> = In extends StandardSchemaWithJSON
  ? StandardSchemaWithJSON.InferOutput<In>
  : Record<string, never>;

/**
 * Registers a tool if the token allows its scope. `run` gets the validated arguments and the
 * person; when the account is gone, or `run` throws, the agent gets a plain error instead.
 */
export function agentTool<
  Out extends StandardSchemaWithJSON,
  In extends StandardSchemaWithJSON | undefined = undefined,
>(
  server: McpServer,
  ctx: AgentContext,
  tool: {
    name: string;
    scope: AgentScope;
    title: string;
    description: string;
    inputSchema?: In;
    outputSchema: Out;
    annotations: ToolAnnotations;
  },
  run: (args: ToolArgs<In>, person: Person) => Promise<CallToolResult>,
): void {
  if (!allows(ctx.scopes, tool.scope)) return;
  const { name, scope: _scope, ...config } = tool;
  // The SDK passes (args, extra) to a tool with an input schema and (extra) to one without.
  const callback = async (...params: unknown[]): Promise<CallToolResult> => {
    if (!ctx.person) return toolError(ACCOUNT_GONE);
    try {
      return await run((tool.inputSchema ? params[0] : {}) as ToolArgs<In>, ctx.person);
    } catch (error) {
      console.error('agent_tool_failed', name, String(error));
      return toolError(TOOL_FAILED);
    }
  };
  server.registerTool(name, config, callback as ToolCallback<In>);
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

/** The person's team that `team` names: its ID, or its exact name ignoring case and spaces. */
export async function resolveTeam(
  dir: Directory,
  personId: string,
  team: string,
): Promise<{ ok: true; team: Team & { role: TeamRole } } | { ok: false; message: string }> {
  const wanted = team.trim();
  const teams = await dir.teamsFor(personId);
  const byId = teams.find((t) => t.id === wanted);
  if (byId) return { ok: true, team: byId };
  const named = teams.filter((t) => t.name.trim().toLowerCase() === wanted.toLowerCase());
  if (named.length === 1) return { ok: true, team: named[0]! };
  if (named.length > 1)
    return {
      ok: false,
      message: `More than one of your teams is named “${wanted}” (IDs ${named.map((t) => t.id).join(', ')}). Give the team ID.`,
    };
  return {
    ok: false,
    message: `No team named or with ID “${wanted}” on your account. Call list_teams.`,
  };
}
