import { env } from 'cloudflare:test';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Client, InMemoryTransport } from '@modelcontextprotocol/client';
import { createAgentServer } from '../src/worker/agent-mcp.js';
import { resolveTeam } from '../src/worker/agent-tools.js';
import { agentOAuth } from '../src/worker/agent-oauth.js';
import { Directory } from '../src/worker/directory.js';
import { connectAgent } from './agent-client.js';
import { harness, invite, ownerWithTeam, type Harness } from './helpers.js';

const SAM = 'sam@example.com';
const INSTRUCTIONS =
  "Scorebug keeps a volleyball team's match schedule. To add matches from a tournament link: read the page yourself, call list_teams to find the user's team, then add_matches with that team's matches. Times need the venue's UTC offset. Before adding, call list_matches; use update_match for a match whose time or court changed rather than adding it again.";
const WRITE_ONLY_INSTRUCTIONS =
  "Scorebug keeps a volleyball team's match schedule. To add matches from a tournament link: read the page yourself, ask the user for their team's exact name in Scorebug, then call add_matches with it and that team's matches. Times need the venue's UTC offset. Use update_match for a match whose time or court changed rather than adding it again.";
const BOTH = ['matches:read', 'matches:write'];

type Teams = { teams: { id: string; name: string; shortName: string; role: string }[] };

/** Sam owns Wildcats and is a member of a coach's Riptide. */
async function samOnTwoTeams(h: Harness) {
  const sam = await h.signIn(SAM);
  const created = await h.json('/v1/teams', { name: 'Wildcats' }, { headers: h.auth(sam.token) });
  const { team: wildcats } = (await created.json()) as { team: { id: string; shortName: string } };
  h.clock.now += 1000;
  const coach = await ownerWithTeam(h, 'coach@example.com', 'Riptide');
  const { code } = await invite(h, coach.token, coach.teamId);
  const joined = await h.json('/v1/team-invites/accept', { code }, { headers: h.auth(sam.token) });
  expect(joined.status).toBe(200);
  const riptide = (await (
    await h.call(`/v1/teams/${coach.teamId}`, { headers: h.auth(sam.token) })
  ).json()) as { team: { id: string; shortName: string } };
  return { sam, coach, wildcats, riptide: riptide.team };
}

const listTeams = async (client: Awaited<ReturnType<typeof connectAgent>>['client']) =>
  client.callTool({ name: 'list_teams', arguments: {} });

/** A raw MCP request with a bearer token, as a client would POST it. */
const post = (h: Harness, token: string, body: unknown) =>
  h.json('/mcp', body, {
    headers: { ...h.auth(token), accept: 'application/json, text/event-stream' },
  });

afterEach(() => {
  vi.useRealTimers();
});

describe('the MCP endpoint', () => {
  it('connects a 2026 client through OAuth with the SDK and lists list_teams', async () => {
    const h = harness();
    await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM);
    expect(client.getNegotiatedProtocolVersion()).toBe('2026-07-28');
    expect(client.getServerVersion()).toMatchObject({ name: 'scorebug', title: 'Scorebug' });
    expect(client.getInstructions()).toBe(INSTRUCTIONS);
    const { tools } = await client.listTools();
    const listTeamsTool = tools.find((tool) => tool.name === 'list_teams');
    expect(listTeamsTool).toMatchObject({
      description: "The user's Scorebug teams. Call first to find the team the user means.",
      annotations: { readOnlyHint: true },
      outputSchema: { type: 'object' },
    });
  });

  it('list_teams returns the person’s teams as structured content and as JSON text', async () => {
    const h = harness();
    const { wildcats, riptide } = await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM);
    const result = await listTeams(client);
    const expected: Teams = {
      teams: [
        { id: wildcats.id, name: 'Wildcats', shortName: wildcats.shortName, role: 'owner' },
        { id: riptide.id, name: 'Riptide', shortName: riptide.shortName, role: 'member' },
      ],
    };
    expect(result.isError).toBeFalsy();
    expect(result.structuredContent).toEqual(expected);
    expect(result.content).toEqual([{ type: 'text', text: JSON.stringify(expected) }]);
  });

  it('stops listing a team the person was removed from', async () => {
    const h = harness();
    const { sam, coach, riptide } = await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM);
    const removed = await h.call(`/v1/teams/${riptide.id}/members/${sam.personId}`, {
      method: 'DELETE',
      headers: h.auth(coach.token),
    });
    expect(removed.status).toBe(204);
    const { teams } = (await listTeams(client)).structuredContent as Teams;
    expect(teams.map((team) => team.name)).toEqual(['Wildcats']);
  });

  it('serves a 2025 client that starts with initialize', async () => {
    const h = harness();
    await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM, { era: 'legacy' });
    expect(client.getNegotiatedProtocolVersion()).toMatch(/^2025-/);
    expect(client.getInstructions()).toBe(INSTRUCTIONS);
    const { teams } = (await listTeams(client)).structuredContent as Teams;
    expect(teams).toHaveLength(2);
  });

  it('gives a write-only token no read tools and no list_teams in the instructions', async () => {
    const h = harness();
    await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM, { scope: 'matches:write' });
    const { tools } = await client.listTools();
    expect(tools.map((tool) => tool.name)).not.toContain('list_teams');
    expect(client.getInstructions()).toBe(WRITE_ONLY_INSTRUCTIONS);
  });

  it('lists list_teams for a read-only token', async () => {
    const h = harness();
    await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM, { scope: 'matches:read' });
    const { tools } = await client.listTools();
    expect(tools.map((tool) => tool.name)).toContain('list_teams');
    expect(client.getInstructions()).not.toContain('add_matches');
    expect((await listTeams(client)).isError).toBeFalsy();
  });

  it('answers with a plain error once the account is gone', async () => {
    const h = harness();
    const { sam, wildcats } = await samOnTwoTeams(h);
    const { client } = await connectAgent(h, SAM);
    // Straight from D1, so the grant outlives the person (account deletion revokes it).
    const dir = new Directory(env.DB);
    await dir.deletePerson((await dir.person(sam.personId))!, [wildcats.id]);
    const result = await listTeams(client);
    expect(result.isError).toBe(true);
    expect(result.content).toEqual([
      { type: 'text', text: 'This Scorebug account no longer exists. Reconnect Scorebug.' },
    ]);
  });

  it('refuses a revoked token with 401', async () => {
    const h = harness();
    const { sam } = await samOnTwoTeams(h);
    const { accessToken } = await connectAgent(h, SAM);
    const ping = { jsonrpc: '2.0', id: 1, method: 'ping' };
    expect((await post(h, accessToken, ping)).status).toBe(200);
    const { helpers } = agentOAuth(env);
    const { items } = await helpers.listUserGrants(sam.personId);
    for (const grant of items) await helpers.revokeGrant(grant.id, sam.personId);
    expect((await post(h, accessToken, ping)).status).toBe(401);
  });

  it('refuses an expired token with 401', async () => {
    const h = harness();
    await samOnTwoTeams(h);
    const { accessToken } = await connectAgent(h, SAM);
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(Date.now() + 2 * 60 * 60 * 1000);
    const response = await post(h, accessToken, { jsonrpc: '2.0', id: 1, method: 'ping' });
    expect(response.status).toBe(401);
  });
});

describe('a tool that fails', () => {
  it('answers with a plain sentence, never the error', async () => {
    const dir = new Directory(env.DB);
    dir.teamsFor = async () => {
      throw new Error('D1_ERROR: no such table: memberships');
    };
    const { personId } = await harness().signIn(SAM);
    const server = createAgentServer({ env, dir, scopes: ['matches:read'], personId });
    const [clientSide, serverSide] = InMemoryTransport.createLinkedPair();
    await server.connect(serverSide);
    const client = new Client({ name: 'test', version: '1.0.0' });
    await client.connect(clientSide);
    const result = await client.callTool({ name: 'list_teams', arguments: {} });
    expect(result).toMatchObject({
      isError: true,
      content: [{ type: 'text', text: 'Scorebug could not do that just now. Try again.' }],
    });
  });
});

describe('the person lookup', () => {
  it('happens once per tool call, not for ping or tools/list', async () => {
    const { personId } = await harness().signIn(SAM);
    const dir = new Directory(env.DB);
    const person = vi.spyOn(dir, 'person');
    const server = createAgentServer({ env, dir, scopes: ['matches:read'], personId });
    const [clientSide, serverSide] = InMemoryTransport.createLinkedPair();
    await server.connect(serverSide);
    const client = new Client({ name: 'test', version: '1.0.0' });
    await client.connect(clientSide);
    await client.ping();
    await client.listTools();
    expect(person).not.toHaveBeenCalled();
    await client.callTool({ name: 'list_teams', arguments: {} });
    expect(person).toHaveBeenCalledTimes(1);
  });
});

describe('resolveTeam', () => {
  it('finds a team by ID or by name, ignoring case and spaces', async () => {
    const h = harness();
    const { sam, wildcats, riptide } = await samOnTwoTeams(h);
    const dir = new Directory(env.DB);
    expect(await resolveTeam(dir, sam.personId, wildcats.id, BOTH)).toMatchObject({
      ok: true,
      team: { id: wildcats.id, name: 'Wildcats', role: 'owner' },
    });
    expect(await resolveTeam(dir, sam.personId, '  riptide ', BOTH)).toMatchObject({
      ok: true,
      team: { id: riptide.id, role: 'member' },
    });
  });

  it('refuses a team the person is not on', async () => {
    const h = harness();
    const { sam } = await samOnTwoTeams(h);
    const other = await ownerWithTeam(h, 'other@example.com', 'Sharks');
    const dir = new Directory(env.DB);
    for (const team of [other.teamId, 'Sharks']) {
      expect(await resolveTeam(dir, sam.personId, team, BOTH)).toEqual({
        ok: false,
        message: `No team named or with ID "${team}" on your account. Call list_teams.`,
      });
      // Without matches:read there is no list_teams to point at.
      expect(await resolveTeam(dir, sam.personId, team, ['matches:write'])).toEqual({
        ok: false,
        message: `No team named or with ID "${team}" on your account. Ask the user for the team's exact name in Scorebug.`,
      });
    }
  });

  it('asks for an ID when two teams share the name', async () => {
    const h = harness();
    const { sam, wildcats } = await samOnTwoTeams(h);
    h.clock.now += 1000;
    const again = await h.json('/v1/teams', { name: 'WILDCATS' }, { headers: h.auth(sam.token) });
    const { team: second } = (await again.json()) as { team: { id: string } };
    const result = await resolveTeam(new Directory(env.DB), sam.personId, 'wildcats', BOTH);
    expect(result).toEqual({
      ok: false,
      message: `More than one of your teams is named "wildcats" (IDs ${wildcats.id}, ${second.id}). Give the team ID.`,
    });
  });
});
