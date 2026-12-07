// Scripts an MCP client against the agent API: dynamic registration, an authorize URL with
// PKCE and `resource`, a browser that keeps cookies between the consent page and the callbacks,
// and the code exchange.
import { expect } from 'vitest';
import { pkce, type Harness } from './helpers.js';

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

/** A browser for the harness: sends and keeps cookies, never follows redirects. */
export function browser(h: Harness) {
  const cookies = new Map<string, string>();
  async function go(path: string, init: RequestInit = {}): Promise<Response> {
    const headers = new Headers(init.headers);
    if (cookies.size)
      headers.set('cookie', [...cookies].map(([name, value]) => `${name}=${value}`).join('; '));
    const response = await h.call(path, { ...init, headers });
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
