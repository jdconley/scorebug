// A scripted MCP client for the end-to-end check (README.md), using the real MCP client SDK the way
// Claude does: discovery from the 401, dynamic client registration, PKCE with `resource`, the
// consent page (a tiny cookie-keeping browser presses "Continue with Google"), the code exchange,
// then tool calls. Tokens are kept in $AGENT_STATE (default: the OS temp dir) between runs.
//
//   node e2e/agent/client.mjs [baseUrl] connect          # sign in and list the tools
//   node e2e/agent/client.mjs [baseUrl] call <tool> [json-arguments]
//   node e2e/agent/client.mjs [baseUrl] token            # print the access token
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  Client,
  StreamableHTTPClientTransport,
  UnauthorizedError,
} from '@modelcontextprotocol/client';

const [base = 'http://127.0.0.1:8787', command = 'connect', ...rest] = process.argv.slice(2);
const statePath = process.env.AGENT_STATE ?? join(tmpdir(), 'scorebug-agent-e2e.json');
const REDIRECT = 'http://127.0.0.1:8799/callback';
const state = existsSync(statePath) ? JSON.parse(readFileSync(statePath, 'utf8')) : {};
const save = () => writeFileSync(statePath, JSON.stringify(state, null, 2));

let authorizeUrl = null;
const provider = {
  get redirectUrl() {
    return REDIRECT;
  },
  get clientMetadata() {
    return {
      client_name: 'Scorebug e2e client',
      redirect_uris: [REDIRECT],
      token_endpoint_auth_method: 'none',
      grant_types: ['authorization_code', 'refresh_token'],
      response_types: ['code'],
    };
  },
  clientInformation: () => state.client,
  saveClientInformation: (client) => {
    state.client = client;
    save();
  },
  tokens: () => state.tokens,
  saveTokens: (tokens) => {
    state.tokens = tokens;
    save();
  },
  redirectToAuthorization: (url) => {
    authorizeUrl = url;
  },
  saveCodeVerifier: (verifier) => {
    state.verifier = verifier;
    save();
  },
  codeVerifier: () => state.verifier,
  saveDiscoveryState: (discovery) => {
    state.discovery = discovery;
    save();
  },
  discoveryState: () => state.discovery,
};

/** The person at the consent page: Continue with Google, following redirects with cookies. */
async function consent(url) {
  const jar = new Map();
  const go = async (target, init = {}) => {
    const headers = new Headers(init.headers);
    if (jar.size) headers.set('cookie', [...jar].map(([k, v]) => `${k}=${v}`).join('; '));
    const response = await fetch(target, { ...init, headers, redirect: 'manual' });
    for (const line of response.headers.getSetCookie()) {
      const [pair] = line.split(';');
      const at = pair.indexOf('=');
      jar.set(pair.slice(0, at).trim(), pair.slice(at + 1).trim());
    }
    return response;
  };
  const page = await go(url);
  const html = await page.text();
  const handle = /name="handle" value="([^"]+)"/.exec(html)?.[1];
  if (!handle) throw new Error(`no consent page (${page.status}): ${html.slice(0, 300)}`);
  console.error(
    `consent page: ${/<h1[^>]*>([\s\S]*?)<\/h1>/
      .exec(html)?.[1]
      ?.replace(/<[^>]+>/g, ' ')
      .trim()}`,
  );
  let response = await go(`${base}/authorize`, {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ handle, decision: 'google' }),
  });
  while (response.status === 302) {
    const next = new URL(response.headers.get('location'), base);
    if (next.href.startsWith(REDIRECT)) return next.searchParams;
    response = await go(next.href);
  }
  throw new Error(
    `sign-in stopped at ${response.status}: ${(await response.text()).slice(0, 300)}`,
  );
}

async function connect() {
  const url = new URL('/mcp', base);
  let transport = new StreamableHTTPClientTransport(url, { authProvider: provider });
  const client = new Client({ name: 'scorebug-e2e', version: '1.0.0' });
  try {
    await client.connect(transport);
    return client;
  } catch (error) {
    if (!(error instanceof UnauthorizedError) || !authorizeUrl) throw error;
  }
  // The whole callback query, so the SDK checks `iss` (RFC 9207) as a real client does.
  await transport.finishAuth(await consent(authorizeUrl.href));
  transport = new StreamableHTTPClientTransport(url, { authProvider: provider });
  const signedIn = new Client({ name: 'scorebug-e2e', version: '1.0.0' });
  await signedIn.connect(transport);
  return signedIn;
}

const client = await connect();
if (command === 'connect') {
  const { tools } = await client.listTools();
  console.log(
    JSON.stringify(
      {
        client_id: state.client?.client_id,
        scope: state.tokens?.scope,
        tools: tools.map((t) => t.name),
      },
      null,
      2,
    ),
  );
} else if (command === 'call') {
  const [name, args = '{}'] = rest;
  const result = await client.callTool({ name, arguments: JSON.parse(args) });
  console.log(JSON.stringify(result.structuredContent ?? result.content, null, 2));
  if (result.isError) process.exitCode = 1;
} else if (command === 'token') {
  console.log(state.tokens.access_token);
}
await client.close();
