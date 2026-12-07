# Agent API end-to-end check

Runs the real worker locally with a stand-in Google sign-in, connects a real MCP client through
discovery, dynamic client registration, the consent page and the token exchange, then lets an AI
agent read a sample tournament page and fill the schedule.

All commands run from `apps/control-plane`.

## 1. Start the worker

```bash
pnpm exec wrangler d1 migrations apply scorebug --local --persist-to /tmp/scorebug-e2e
pnpm exec wrangler dev e2e/agent/dev-entry.ts --ip 127.0.0.1 --port 8787 \
  --local-upstream 127.0.0.1:8787 --persist-to /tmp/scorebug-e2e \
  --var PUBLIC_URL:http://127.0.0.1:8787 \
  --var SERVER_SECRET:local-e2e-server-secret-0123456789abcdef \
  --var E2E_EMAIL:coach@example.com
```

`--local-upstream` matters: without it `wrangler dev` presents requests as the production custom
domain, the OAuth issuer check fails, and every OAuth route answers 404.

`dev-entry.ts` is the production worker with one change: "Continue with Google" signs in as
`E2E_EMAIL` without leaving the machine.

## 2. Make the coach and the team

```bash
node e2e/agent/seed.mjs http://127.0.0.1:8787
```

This signs `coach@example.com` in the way the app does and creates the team "Coastline 14 Black".

## 3. Connect and call tools

```bash
export AGENT_STATE=/tmp/scorebug-agent.json
node e2e/agent/client.mjs http://127.0.0.1:8787 connect
node e2e/agent/client.mjs http://127.0.0.1:8787 call list_teams '{}'
node e2e/agent/client.mjs http://127.0.0.1:8787 call list_matches '{"team":"Coastline 14 Black"}'
```

`connect` prints the client ID, the granted scopes and the tool list.

## 4. Let an agent fill the schedule

Serve the sample tournament page:

```bash
python3 -m http.server 8798 --bind 127.0.0.1 --directory e2e/agent
```

Then hand Claude Code the token and the link:

```bash
TOKEN=$(node e2e/agent/client.mjs http://127.0.0.1:8787 token)
claude -p "Add my team's matches from http://127.0.0.1:8798/tournament.html to Scorebug." \
  --strict-mcp-config \
  --mcp-config "{\"mcpServers\":{\"scorebug\":{\"type\":\"http\",\"url\":\"http://127.0.0.1:8787/mcp\",\"headers\":{\"Authorization\":\"Bearer $TOKEN\"}}}}" \
  --allowedTools "mcp__scorebug__list_teams,mcp__scorebug__list_matches,mcp__scorebug__add_matches,Bash(curl:*)"
```

`tournament.html` is a made-up event in Tucson, where clocks run on Arizona time (UTC−7 all year).
The prompt doesn't name the team: the agent finds it with `list_teams`.
Coastline plays three Saturday pool matches; it also works (refs) one match, and Sunday's bracket
has only placeholders. A correct run adds exactly three matches:

| Time (page)  | `scheduledAt`              | Court | Opponent          |
| ------------ | -------------------------- | ----- | ----------------- |
| Sat 8:00 AM  | `2026-12-12T15:00:00.000Z` | 7     | Mesa Storm 14 Red |
| Sat 9:00 AM  | `2026-12-12T16:00:00.000Z` | 7     | Sonoran Elite 14  |
| Sat 10:00 AM | `2026-12-12T17:00:00.000Z` | 7     | Ironwood 14 Gold  |

Run the agent a second time: every match comes back as skipped, nothing doubles.
