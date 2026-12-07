# Match Day Part 7: Agent API (remote MCP) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** JD hands Claude or Muse a tournament link and the agent fills in his team's upcoming
matches, through a remote MCP server at `https://scorebug.live/mcp` that signs in as him with OAuth.

**Architecture:** The Worker gains an OAuth 2.1 authorization server and one protected resource
(`/mcp`) from `@cloudflare/workers-oauth-provider` (functional API: `OAuthAuthorizationServer` +
`OAuthResourceServer`, grants in KV `OAUTH_KV`), mounted in the existing Hono app. `/authorize` is
ours: one consent page whose approve buttons are "Continue with Apple" and "Continue with Google";
the upstream sign-in finds an existing Scorebug person by linked identity (web sign-in never makes
accounts). `/mcp` serves a stateless MCP server (`@modelcontextprotocol/server` v2
`createMcpHandler`, both the 2025 and 2026-07-28 eras) whose tools call the same schedule code as
the app's routes (part 3). The iPhone's Settings gets a fresh layout with a "Connect an AI agent"
screen.

**Tech Stack:** Cloudflare Workers + Hono + D1 + Durable Objects + KV; `@cloudflare/workers-oauth-provider`
1.4; `@modelcontextprotocol/server` 2.4 (+ `@modelcontextprotocol/client` 2.4 in tests); zod 4;
Vitest in workerd (`@cloudflare/vitest-plugin`); SwiftUI.

**Spec:** `docs/superpowers/specs/2026-12-06-match-day-design.md` ("Agent API (remote MCP)",
"Accounts → Web sign-in", delivery item 7). Part 3's plan
(`docs/superpowers/plans/2026-12-07-match-day-3-team-stream.md`) defines the schedule routes the
tools share.

## Global Constraints

- Endpoint `https://scorebug.live/mcp`, streamable HTTP, OAuth 2.1 with dynamic client
  registration. Scopes exactly `matches:read`, `matches:write` (plus `offline_access` advertised
  only in the authorization server's `scopes_supported`, never in the resource's).
- Tools exactly: `list_teams`, `list_matches(team, include_ended?)`,
  `add_matches(team, tournament?, matches[{home, away, scheduledAt?, court?, order?, format?}])`,
  `update_match(match, fields)`, `remove_match(match)`. `update_match`/`remove_match` on upcoming
  matches only. `add_matches` returns created IDs and dedupes against existing upcoming matches
  with the same opponent and time.
- Same rules as the app: tools call the server functions the schedule routes call (validation,
  membership checks). No second copy of either.
- Login stays optional in the app. Device-only accounts can't sign in on the web until they link
  Apple or Google; the app says so where the agent feature is offered.
- No legacy, no shims. Copy is terse plain English. Pages match scorebug.live (site.ts `page()`,
  Barlow Condensed, the dark palette). Touched app screens are redesigned whole.
- Secrets come from the macOS Keychain (`scorebug-*`) piped into `wrangler secret put`; never print.
- Never commit `ios/AppUITests/DeviceDriverTests.swift`, `DeviceCheckTests.swift`, or an
  `INFOPLIST_KEY_NSLocalNetworkUsageDescription` line.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Gates: `pnpm -r typecheck && pnpm test && pnpm --filter @scorebug/control-plane test:worker && pnpm format:check`,
  plus the iOS build/test commands from part 3's plan for Task 6.

## Decisions (builder's calls)

- **Library shape:** functional API, not the `OAuthProvider` wrapper, so the existing Hono app,
  `TeamObject` export and cron stay as they are. Issuer = `PUBLIC_URL`; resource =
  `${PUBLIC_URL}/mcp` (loopback http is accepted for `wrangler dev`). Endpoints: `/authorize`,
  `/oauth/token`, `/oauth/register`, `/oauth/revoke` (whatever the library serves),
  `/.well-known/oauth-authorization-server`, `/.well-known/oauth-protected-resource/mcp`.
- **Registration:** DCR on (`/oauth/register`) and CIMD on (`clientIdMetadataDocumentEnabled`,
  compatibility flag `global_fetch_strictly_public`). Claude picks CIMD when advertised with
  `none` auth; Claude Code and Muse use DCR.
- **Required scopes:** the resource's `requiredScopes` is `['matches:read', 'matches:write']`, so
  clients ask for both up front (adding matches is the point; step-up is a second consent for no
  gain). A request with no scope gets both. The grant is the requested scopes ∩ ours.
- **Lifetimes:** access token 1 h (library default); refresh tokens rotate, `refreshTokenTTL` 365 d
  with `refreshTokenIdleTTL` 90 d, so a connected agent keeps working while used.
- **Consent first, then sign-in, on one page** (the library's upstream pattern: state exists only
  after consent, bound to the browser). The page names the client (verified domain for CIMD,
  "registered itself" otherwise), where access goes (redirect host, loopback warning), and the two
  scopes in plain words. Buttons: Continue with Apple · Continue with Google · Cancel.
- **Web sign-in finds, never creates:** the identity must already be linked to a person
  (`identityOwner`). Unknown → a "No Scorebug account" page with how to link in the app, and a
  link back to the client with `access_denied`. Device-only people can't arrive here by
  construction.
- **Google leg** reuses the one registered redirect URI `/v1/auth/google/callback`: new signed
  `OAuthState` purpose `agent` carrying the library's upstream `state`; the callback rebuilds the
  request with that state for `finishUpstream()`.
- **Apple leg** is Sign in with Apple JS-free web flow: `response_type=code`, no scope (so
  `response_mode=query` and the Lax binding cookie rides back), `client_id` = Services ID
  `APPLE_WEB_SERVICES_ID` (a var), redirect `${PUBLIC_URL}/oauth/apple/callback`. The code is
  exchanged with a client secret signed by the existing Sign in with Apple key
  (`sub` = Services ID); the id_token's `sub` is team-scoped, so it matches the app's Apple
  identity. Empty `APPLE_WEB_SERVICES_ID` hides the Apple button and says "Signed in with Apple
  only? Add Google in the app." (The App Store Connect API cannot create Services IDs; JD
  registers `live.scorebug.web` and the var is set then.)
- **Props:** `{ personId }`. Every tool call reloads the person and checks membership; a deleted
  person gets a tool error.
- **Scope enforcement:** the MCP factory registers write tools only when the token has
  `matches:write`; read tools need `matches:read`.
- **Team argument:** team ID from `list_teams`, or the exact team name (case-insensitive); an
  ambiguous name is an error listing the IDs.
- **Dedupe:** an input match duplicates an existing upcoming one when both sides' names match
  case-insensitively after trimming (either orientation) and `scheduledAt` is the same instant
  (or both absent with the same `order`). Duplicates come back in `skipped` with the existing ID.
- **Times:** `scheduledAt` must carry an offset or `Z` (`z.iso.datetime({ offset: true })`);
  stored as UTC ISO. Tool descriptions tell the agent to find the venue's time zone.
- **Revocation:** account deletion revokes every grant of the person (`listUserGrants` +
  `revokeGrant`). The daily cron also runs `purgeExpiredData()`.
- **Order of work:** Tasks 1–3 and 5 don't touch schedule code and start before part 3 merges;
  Task 4 and Task 6 (Settings lives in HomeView.swift, which part 3 rewrites) wait for part 3,
  then the branch rebases on main.

## Review Focus

- A tournament page in another time zone than the phone: `scheduledAt` without an offset is
  refused with a message saying to add the venue's offset, never stored as UTC by accident.
- Running the same agent request twice: no duplicate matches; the second call reports skipped.
- An agent trying to edit or delete a match that already started: a clear tool error
  (`match_started`), nothing changed.
- A person removed from a team after connecting: tools on that team fail with "not a member";
  `list_teams` no longer lists it.
- Deleting the Scorebug account: the agent's next call gets 401 and must reconnect.

---

### Task 1: OAuth authorization server and protected `/mcp`

**Files:**

- Create: `apps/control-plane/src/worker/agent-oauth.ts`
- Modify: `apps/control-plane/package.json`, `pnpm-lock.yaml`, `apps/control-plane/wrangler.jsonc`
  (`kv_namespaces: [{binding: "OAUTH_KV", id: "f562033395924afd935ba14bf73b3c45"}]`,
  `compatibility_flags` + `global_fetch_strictly_public`, var `APPLE_WEB_SERVICES_ID: ""`),
  `src/worker/env.ts`, `src/worker/app.ts`, `src/worker/index.ts` (cron purge)
- Test: `apps/control-plane/test-worker/agent-oauth.test.ts`

**Interfaces:**

- Produces: `agentOAuth(env: Env): { server: OAuthAuthorizationServer<Env>; resource: string; helpers: OAuthHelpers }`
  (memoized per `PUBLIC_URL`); `AGENT_SCOPES = ['matches:read', 'matches:write'] as const`;
  `type AgentProps = { personId: string }`; `agentOAuthRoutes(mcp: McpFetch): Hono<AppEnv>` mounting
  the well-known documents, `/oauth/*` and `/mcp` (via `OAuthResourceServer`, handler = `mcp`);
  `type McpFetch = (request: Request, env: Env, ctx: OAuthResourceContext<AgentProps>) => Promise<Response>`.

- [ ] **Step 1: Failing tests** — `GET /.well-known/oauth-authorization-server` has `issuer`
      `https://scorebug.live`, `authorization_endpoint` `…/authorize`, `registration_endpoint`,
      `code_challenge_methods_supported: ['S256']`, `client_id_metadata_document_supported: true`,
      `scopes_supported` ⊇ `matches:read matches:write offline_access`; `GET
/.well-known/oauth-protected-resource/mcp` has `resource: 'https://scorebug.live/mcp'`,
      `scopes_supported: ['matches:read','matches:write']`; `POST /mcp` without a token is 401 with
      `WWW-Authenticate` containing `resource_metadata="https://scorebug.live/.well-known/oauth-protected-resource/mcp"`;
      `POST /oauth/register` with `{redirect_uris:['https://claude.ai/api/mcp/auth_callback'], token_endpoint_auth_method:'none'}` → 201 with a `client_id`.
- [ ] **Step 2:** Run `pnpm --filter @scorebug/control-plane test:worker -- agent-oauth`; expect failures.
- [ ] **Step 3:** Add deps, config, env (`OAUTH_KV: KVNamespace`, `APPLE_WEB_SERVICES_ID: string`),
      implement `agent-oauth.ts`; mount before the `SERVER_SECRET` check is NOT allowed (the consent
      handle needs no secret but Google's state does) — mount after it. `/mcp` handler for now answers
      `{ ok: true }` JSON. Cron: `ctx.waitUntil(agentOAuth(env).server.purgeExpiredData(env))`.
- [ ] **Step 4:** Tests pass; `pnpm -r typecheck`.
- [ ] **Step 5:** Commit `Agent API: OAuth server and a protected /mcp`.

### Task 2: Web sign-in and consent

**Files:**

- Create: `src/worker/agent-authorize.ts` (routes), `src/worker/agent-pages.ts` (HTML)
- Modify: `src/worker/site.ts` (export `page`, `STYLE` additions for the consent card),
  `src/worker/state.ts` (`OAuthState` purpose `agent` `{purpose:'agent', upstream: string, exp}`),
  `src/worker/auth-routes.ts` (callback: purpose `agent` → `agentGoogleCallback`),
  `src/worker/apple.ts` (web flow), `src/worker/app.ts`
- Test: `test-worker/agent-authorize.test.ts`, `test-worker/fake-apple.ts` (web token endpoint)

**Interfaces:**

- Consumes: Task 1 `agentOAuth`, `AGENT_SCOPES`, `AgentProps`.
- Produces: `GET/POST /authorize`, `GET /oauth/apple/callback`;
  `AppleSignIn.webAuthorizeUrl(p: { state: string; redirectUri: string }): string | null` (null when
  `APPLE_WEB_SERVICES_ID` is empty); `AppleSignIn.exchangeWeb(code: string, redirectUri: string, nowMs: number): Promise<{ subject: string }>`
  (verifies the id_token: Apple's keys, `iss`, `aud` = Services ID, `exp`); `agentGoogleCallback(c, state)`.

- [ ] **Step 1: Failing tests** (helper `authorizeRequest()` registers a DCR client and builds an
      authorize URL with PKCE and `resource`):
    - GET `/authorize` renders 200 HTML containing the client name, "claude.ai", "See your teams and
      matches", "Add, change and remove upcoming matches", both Continue buttons when
      `APPLE_WEB_SERVICES_ID` is set, only Google otherwise; headers `X-Frame-Options: DENY`.
    - POST decision `google` → 302 to Google with `prompt=select_account`, scopes `openid email profile`,
      redirect `/v1/auth/google/callback`, a signed state of purpose `agent`; sets a `__Host-` cookie.
    - The Google callback for a linked identity → 302 to the client's redirect URI with `code`,
      `state` and `iss`; exchanging the code at `/oauth/token` with the verifier returns an access
      token whose `scope` is `matches:read matches:write`.
    - The callback for an unlinked identity → 200 "No Scorebug account" page, no person created
      (`count('people')` unchanged), with a link to the client carrying `error=access_denied`.
    - POST decision `cancel` → 302 to the client with `error=access_denied`.
    - The callback without the binding cookie → 400 page "Start again from your AI app."
    - Apple: POST decision `apple` → 302 to `https://appleid.apple.com/auth/authorize` with
      `client_id` = the Services ID, `response_type=code`, `response_mode=query`, no `scope`; the
      Apple callback with a code whose id_token `sub` is linked → redirect to the client with a code.
    - An unknown `client_id` → 400 page, never a redirect.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement. Page copy (exact):
    - Title "Connect {client}". Lede: "{client} wants to use your Scorebug account."
    - Scope rows: `matches:read` → "See your teams and matches"; `matches:write` → "Add, change and
      remove upcoming matches". Footnote: "Matches that have started are never changed."
    - Origin line: CIMD "Published by **{domain}**." else "This app registered itself, so its name
      isn't verified." Then "Access goes to **{redirectHost}**." Loopback: "This sends access to an
      app on your computer. Continue only if you just started connecting it."
    - Buttons: "Continue with Apple", "Continue with Google", text button "Cancel". Under them:
      "Sign in with the Apple or Google account you use in the Scorebug app."
    - No account: h1 "No Scorebug account", "No Scorebug account uses this {Apple ID|Google
      account}. In the Scorebug app, open Settings and sign in with it first, then connect again.",
      link "Back to {client}".
    - Errors: "This link has expired or was already used. Start again from your AI app."
- [ ] **Step 4:** Tests pass. Screenshot the consent page (mobile and desktop) from `wrangler dev`.
- [ ] **Step 5:** Commit `Agent API: web sign-in with Apple or Google and a consent page`.

### Task 3: MCP endpoint, `list_teams`, scripted client end to end

**Files:**

- Create: `src/worker/agent-mcp.ts`
- Modify: `src/worker/agent-oauth.ts` (handler = MCP), `package.json` (dev dep `@modelcontextprotocol/client`)
- Test: `test-worker/agent-mcp.test.ts`, `test-worker/agent-client.ts` (scripted client helper)

**Interfaces:**

- Consumes: Task 1/2.
- Produces: `agentMcp(deps: { now: () => number }): McpFetch`; `createAgentServer(ctx: { env: Env; person: Person; scopes: string[]; dir: Directory }): McpServer`
  where tools are registered by `registerTeamTools(server, ctx)` (here) and `registerScheduleTools(server, ctx)` (Task 4).
  `agent-client.ts` exports `connectAgent(h: Harness, email: string): Promise<{ client: Client; accessToken: string }>`
  — DCR → `/authorize` → POST google → fake Google → callback → token → MCP `Client` over
  `StreamableHTTPClientTransport` whose `fetch` is the harness.
- [ ] **Step 1: Failing tests:** `connectAgent` for a person on two teams; `client.listTools()` names
      `list_teams` (and Task 4's later); `list_teams` returns
      `{ teams: [{ id, name, shortName, role }] }` as `structuredContent` and as JSON text; a token
      for a person who was then removed from a team no longer lists it; a 2025-era client
      (`initialize` handshake) also works; an expired/revoked token → HTTP 401.
- [ ] **Step 2:** Run; expect failures.
- [ ] **Step 3:** Implement with `createMcpHandler(factory, { legacy: 'stateless' })`; server name
      `scorebug`, `instructions` explaining the workflow (see Task 4 descriptions). Errors are tool
      results with `isError: true` and one plain sentence.
- [ ] **Step 4:** Tests pass.
- [ ] **Step 5:** Commit `Agent API: MCP endpoint with list_teams`.

### Task 4: Schedule tools (after part 3 merges and the branch rebases)

**Files:**

- Create: `src/worker/agent-schedule-tools.ts`
- Modify: part 3's schedule service module (extract a function only if the routes inline it), `agent-mcp.ts`
- Test: `test-worker/agent-schedule-tools.test.ts`

**Interfaces:**

- Consumes: part 3's create/patch/delete/schedule functions (the ones `POST/PATCH/DELETE
/v1/teams/:teamId/matches` and `GET …/schedule` call), with the caller's person ID for the
  membership check.
- Produces: tools
    - `list_matches({ team, include_ended? })` → `{ team, matches: [{ id, status, home, away, scheduledAt, order, tournament, court, format, score? }] }` (ended only with `include_ended`, last 24 h as part 3's schedule list defines; with `include_ended` all ended ones the store keeps).
    - `add_matches({ team, tournament?, matches })` → `{ created: [{ id, home, away, scheduledAt }], skipped: [{ existingId, home, away, scheduledAt, reason: 'duplicate' }] }`; max 50 per call; `format` is `{ bestOf: 3|5, pointsToWin?, decidingPointsToWin? }`, defaulting to the team's default rules.
    - `update_match({ match, home?, away?, scheduledAt?, court?, tournament?, order?, format? })` → the match.
    - `remove_match({ match })` → `{ removed: id }`.
- [ ] **Step 1: Failing tests:** add three matches from a fake schedule (one in `-06:00`) →
      three IDs, `list_matches` shows them in time order with UTC `scheduledAt`; repeating the call
      creates none and skips three; `scheduledAt: '2026-12-13T08:00:00'` (no offset) → error naming the
      offset; update/remove an active match → `match_started` error; a non-member team → error; a
      read-only token has no write tools.
- [ ] **Step 2–4:** Run, implement, pass. Descriptions (the agent's whole manual):
    - `add_matches`: "Add upcoming matches to a team's schedule. Use it after reading a tournament
      schedule page: find the matches the user's team plays (match on team name, club name or
      division), and for each give home and away team names as the page shows them, the start time
      as ISO 8601 with the venue's UTC offset (look up the venue's time zone; tournament pages show
      local time), the court, and the order of play when there is no time. Put the event name in
      `tournament`. Safe to repeat: matches already scheduled with the same teams and time are
      skipped."
    - `list_teams`: "The user's Scorebug teams. Call first to find the team the user means."
    - `list_matches`, `update_match`, `remove_match`: one sentence each; the last two say "Only
      upcoming matches; a match that has started can't be changed."
- [ ] **Step 5:** Commit `Agent API: schedule tools on the app's schedule code`.

### Task 5: Account deletion disconnects agents

**Files:** Modify `src/worker/account.ts`; Test `test-worker/account.test.ts`

- [ ] Failing test: after `connectAgent`, `DELETE /v1/me` → the old access token gets 401 at `/mcp`
      and `listUserGrants(personId)` is empty.
- [ ] Implement: before `deletePerson`, page through `helpers.listUserGrants(person.id)` and
      `revokeGrant` each. Update `SettingsSheet.deleteMessage` copy in Task 6 ("…disconnects AI agents…").
- [ ] Commit `Agent API: deleting an account disconnects its agents`.

### Task 6: iPhone Settings, fresh layout with "Connect an AI agent" (after part 3)

**Files:**

- Create: `ios/Sources/Scorebug/UI/SettingsView.swift` (move `SettingsSheet` out of HomeView.swift),
  `ios/Sources/Scorebug/UI/AgentConnectView.swift`
- Test: `ios/AppUITests/AccountScreensTests.swift` (extend)
- Layout: Account header; "Sign in with" (linked + Add) or "Keep your teams"; a "Team tools"
  group: Camera, **AI agent** (value "Claude, Muse"); Sign out; Delete account. `AgentConnectView`:
    - Hero: "Add matches from a tournament link", one line: "Give your AI agent a tournament
      schedule link. It finds your team's matches and adds them here."
    - Server URL `https://scorebug.live/mcp` with Copy (and share).
    - Steps, Claude: "claude.ai → Settings → Connectors → Add custom connector → paste the URL →
      Connect, then sign in with Apple or Google." Muse: "Add the URL as a remote MCP server, then
      sign in with Apple or Google when it asks."
    - Device-only: a card "Sign in first" — "Your agent signs in to Scorebug on the web with Apple
      or Google. This iPhone's account has neither yet." with Continue with Apple/Google buttons.
    - Example prompt (copyable): "Add my team's matches from <tournament link> to Scorebug."
- [ ] Screenshots SE + Pro Max, light + dark; UI test opens the screen from Settings and finds the
      URL; `deleteMessage` mentions agents.
- [ ] Commit `Settings: a fresh layout and Connect an AI agent`.

### Task 7: End-to-end proof, docs, ship

**Files:** Create `apps/control-plane/e2e/agent/` (`wrangler.e2e.jsonc` with `main` =
`dev-entry.ts` that injects fake Google/Apple whose authorize URL goes straight back to the callback
with a scripted identity; `client.mjs` scripted MCP client; `tournament.html` sample schedule with
fake teams and a venue in another time zone; `README.md`). Modify `README.md`/docs where the API is
described.

- [ ] Local: `wrangler dev -c e2e/agent/wrangler.e2e.jsonc` with a seeded person + team; run
      `client.mjs` (DCR → OAuth → `list_teams` → `add_matches` → `list_matches`), then run a real Claude
      agent (`claude -p` with the MCP server configured with the token) on "Add my team's matches from
      http://127.0.0.1:8790/tournament.html" and check the schedule.
- [ ] Production after deploy: discovery documents, DCR, the 401 challenge, the consent page
      rendering; tool calls need JD's own sign-in (record as unproven).
- [ ] PR with rulings; Auto-fix; rebase; merge on green.
