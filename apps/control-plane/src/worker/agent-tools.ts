import type {
  CallToolResult,
  McpServer,
  StandardSchemaWithJSON,
  ToolAnnotations,
  ToolCallback,
} from '@modelcontextprotocol/server';
import type { AGENT_SCOPES } from './agent-oauth.js';
import type { Directory, Person, Team, TeamRole } from './directory.js';
import type { Env } from './env.js';

// What every agent tool is built from: the request's context, the scope gate, results and
// errors in the agent's terms, and finding the team the agent names.

const ACCOUNT_GONE = 'This Scorebug account no longer exists. Reconnect Scorebug.';
const TOOL_FAILED = 'Scorebug could not do that just now. Try again.';

type AgentScope = (typeof AGENT_SCOPES)[number];

/** What a request's tools act with: the person who approved the agent, and what they granted. */
export type AgentContext = {
  env: Env;
  dir: Directory;
  scopes: readonly string[];
  personId: string;
};

/** Adds a group of tools to a request's server. */
export type ToolRegistrar = (server: McpServer, ctx: AgentContext) => void;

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

type ToolArgs<In> = In extends StandardSchemaWithJSON
  ? StandardSchemaWithJSON.InferOutput<In>
  : Record<string, never>;

/**
 * Registers a tool if the token carries its scope (read and write are separate grants). `run`
 * gets the validated arguments and the person, looked up per call; when the account is gone, or
 * anything throws, the agent gets a plain error instead.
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
  if (!ctx.scopes.includes(tool.scope)) return;
  const { name, scope: _scope, ...config } = tool;
  // The SDK passes (args, extra) to a tool with an input schema and (extra) to one without.
  const callback = async (...params: unknown[]): Promise<CallToolResult> => {
    try {
      const person = await ctx.dir.person(ctx.personId);
      if (!person) return toolError(ACCOUNT_GONE);
      if (person.access !== 'adult') return toolError('Only adult accounts can connect an agent.');
      return await run((tool.inputSchema ? params[0] : {}) as ToolArgs<In>, person);
    } catch (error) {
      console.error('agent_tool_failed', name, String(error));
      return toolError(TOOL_FAILED);
    }
  };
  server.registerTool(name, config, callback as ToolCallback<In>);
}

// ------------------------------------------------------------------ teams

/** The person's team that `team` names: its ID, or its exact name ignoring case and surrounding
 * spaces. */
export async function resolveTeam(
  dir: Directory,
  personId: string,
  team: string,
  /** The token's scopes: without matches:read the agent can't call list_teams. */
  scopes: readonly string[],
): Promise<{ ok: true; team: Team & { role: TeamRole } } | { ok: false; message: string }> {
  const wanted = team.trim();
  const teams = (await dir.teamsFor(personId)).filter((team) => !team.paused);
  const byId = teams.find((t) => t.id === wanted);
  if (byId) return { ok: true, team: byId };
  const named = teams.filter((t) => t.name.trim().toLowerCase() === wanted.toLowerCase());
  if (named.length === 1) return { ok: true, team: named[0]! };
  if (named.length > 1)
    return {
      ok: false,
      message: `More than one of your teams is named "${wanted}" (IDs ${named.map((t) => t.id).join(', ')}). Give the team ID.`,
    };
  return {
    ok: false,
    message: `No team named or with ID "${wanted}" on your account. ${
      scopes.includes('matches:read')
        ? 'Call list_teams.'
        : "Ask the user for the team's exact name in Scorebug."
    }`,
  };
}
