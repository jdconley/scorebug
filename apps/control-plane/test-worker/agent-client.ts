// Scripts an MCP client against the agent API: dynamic registration, an authorize URL with
// PKCE and `resource`, a browser that keeps cookies between the consent page and the callbacks,
// and the code exchange. `connectAgent` does it all with the real MCP client SDK, as Claude does.
import {
  Client,
  StreamableHTTPClientTransport,
  UnauthorizedError,
  type OAuthClientMetadata,
  type OAuthClientProvider,
  type StoredOAuthClientInformation,
  type StoredOAuthTokens,
} from '@modelcontextprotocol/client';
import { expect } from 'vitest';
import { formOrigin, pkce, type Harness } from './helpers.js';

export const ORIGIN = 'https://scorebug.live';
export const RESOURCE = `${ORIGIN}/mcp`;
export const CLAUDE_CALLBACK = 'https://claude.ai/api/mcp/auth_callback';

/** Registers a public client (DCR) and returns its client_id. */
export async function registerClient(
  h: Harness,
  opts: { name?: string; redirectUri?: string } = {},
): Promise<string> {
  const response = await h.json('/oauth/register', {
    client_name: opts.name ?? 'Claude',
    redirect_uris: [opts.redirectUri ?? CLAUDE_CALLBACK],
    token_endpoint_auth_method: 'none',
  });
  expect(response.status).toBe(201);
  return ((await response.json()) as { client_id: string }).client_id;
}

export type AuthorizeRequest = {
  clientId: string;
  redirectUri: string;
  verifier: string;
  state: string;
  /** Path and query of the authorize URL. */
  path: string;
};

/** Registers a client (unless `clientId` is given) and builds its authorize URL. */
export async function authorizeRequest(
  h: Harness,
  opts: {
    name?: string;
    redirectUri?: string;
    clientId?: string;
    scope?: string;
    state?: string;
  } = {},
): Promise<AuthorizeRequest> {
  const redirectUri = opts.redirectUri ?? CLAUDE_CALLBACK;
  const clientId =
    opts.clientId ??
    (await registerClient(h, { redirectUri, ...(opts.name ? { name: opts.name } : {}) }));
  const { verifier, challenge } = await pkce();
  const state = opts.state ?? `state-${crypto.randomUUID()}`;
  const query = new URLSearchParams({
    response_type: 'code',
    client_id: clientId,
    redirect_uri: redirectUri,
    code_challenge: challenge,
    code_challenge_method: 'S256',
    resource: RESOURCE,
    state,
  });
  // An empty `scope` sends none.
  const scope = opts.scope ?? 'matches:read matches:write';
  if (scope) query.set('scope', scope);
  return { clientId, redirectUri, verifier, state, path: `/authorize?${query}` };
}

/** A browser for the harness: sends and keeps cookies, posts forms with the Origin the page it
 * is on would give them, never follows redirects. */
export function browser(h: Harness) {
  const cookies = new Map<string, string>();
  let page: Response | undefined;
  async function go(path: string, init: RequestInit = {}): Promise<Response> {
    const headers = new Headers(init.headers);
    if (cookies.size)
      headers.set('cookie', [...cookies].map(([name, value]) => `${name}=${value}`).join('; '));
    if (init.method === 'POST' && page && !headers.has('origin'))
      headers.set('origin', formOrigin(page));
    const response = await h.call(path, { ...init, headers });
    if (response.headers.get('content-type')?.startsWith('text/html')) page = response;
    for (const line of response.headers.getSetCookie()) {
      const [pair = '', ...attributes] = line.split(';');
      const at = pair.indexOf('=');
      const name = pair.slice(0, at).trim();
      const cleared = attributes.some((a) => /^\s*max-age=0\s*$/i.test(a));
      if (cleared) cookies.delete(name);
      else cookies.set(name, pair.slice(at + 1).trim());
    }
    return response;
  }
  /** Posts the consent form. */
  const decide = (handle: string, decision: string) =>
    go('/authorize', {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ handle, decision }),
    });
  return { cookies, go, decide };
}

/** The consent form's handle. */
export function consentHandle(page: string): string {
  const handle = /name="handle" value="([^"]+)"/.exec(page)?.[1];
  if (!handle) throw new Error('no consent handle on the page');
  return handle;
}

/** Trades an authorization code at /oauth/token. */
export async function exchangeCode(h: Harness, request: AuthorizeRequest, code: string) {
  return h.call('/oauth/token', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      code,
      redirect_uri: request.redirectUri,
      client_id: request.clientId,
      code_verifier: request.verifier,
      resource: RESOURCE,
    }),
  });
}

/** An MCP client's OAuth state, kept in memory: what Claude stores per connector. */
class MemoryOAuthProvider implements OAuthClientProvider {
  authorizationUrl: URL | undefined;
  private client: StoredOAuthClientInformation | undefined;
  private saved: StoredOAuthTokens | undefined;
  private verifier = '';
  readonly redirectUrl = CLAUDE_CALLBACK;
  readonly clientMetadata: OAuthClientMetadata = {
    client_name: 'Claude',
    redirect_uris: [CLAUDE_CALLBACK],
    token_endpoint_auth_method: 'none',
    grant_types: ['authorization_code', 'refresh_token'],
    response_types: ['code'],
  };
  clientInformation = () => this.client;
  saveClientInformation(client: StoredOAuthClientInformation) {
    this.client = client;
  }
  tokens = () => this.saved;
  saveTokens(tokens: StoredOAuthTokens) {
    this.saved = tokens;
  }
  redirectToAuthorization(url: URL) {
    this.authorizationUrl = url;
  }
  saveCodeVerifier(verifier: string) {
    this.verifier = verifier;
  }
  codeVerifier = () => this.verifier;
}

export type AgentEra = 'modern' | 'legacy';

/**
 * Connects an MCP client the way Claude does: the SDK finds the authorization server from the
 * 401, registers itself, and sends the person to /authorize; this plays the person, approving
 * with Google as `email` (who must already have an account). Every request goes to the harness.
 * `scope` replaces the scope the SDK asks for, as a client asking for less would.
 */
export async function connectAgent(
  h: Harness,
  email: string,
  opts: { era?: AgentEra; scope?: string } = {},
): Promise<{ client: Client; accessToken: string }> {
  const fetch = async (url: string | URL, init?: RequestInit) => {
    const target = new URL(url);
    if (target.origin !== ORIGIN) throw new Error(`the agent fetched ${target.origin}`);
    return h.call(`${target.pathname}${target.search}`, init);
  };
  const provider = new MemoryOAuthProvider();
  const transport = () =>
    new StreamableHTTPClientTransport(new URL(RESOURCE), { authProvider: provider, fetch });
  const client = () =>
    new Client(
      { name: 'Claude', version: '1.0.0' },
      { versionNegotiation: { mode: opts.era === 'legacy' ? 'legacy' : { pin: '2026-07-28' } } },
    );

  const first = transport();
  await expect(client().connect(first)).rejects.toBeInstanceOf(UnauthorizedError);
  const authorize = provider.authorizationUrl;
  if (!authorize) throw new Error('the SDK never sent the person to /authorize');
  if (opts.scope !== undefined) authorize.searchParams.set('scope', opts.scope);

  const b = browser(h);
  const page = await (await b.go(`${authorize.pathname}${authorize.search}`)).text();
  const toGoogle = await b.decide(consentHandle(page), 'google');
  const state = new URL(toGoogle.headers.get('location')!).searchParams.get('state')!;
  const code = h.google.grant({ email });
  const back = await b.go(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`);
  const callback = new URL(back.headers.get('location') ?? '');
  if (
    `${callback.origin}${callback.pathname}` !== CLAUDE_CALLBACK ||
    !callback.searchParams.get('code')
  )
    throw new Error(`consent did not return a code: ${back.status} ${callback}`);
  await first.finishAuth(callback.searchParams);

  const connected = client();
  await connected.connect(transport());
  return { client: connected, accessToken: (await provider.tokens())!.access_token };
}
