import { env } from 'cloudflare:test';
import { describe, expect, it } from 'vitest';
import { agentOAuth, purgeAgentOAuth } from '../src/worker/agent-oauth.js';
import { harness, pkce, type Harness } from './helpers.js';

const ORIGIN = 'https://scorebug.live';
const CALLBACK = 'https://claude.ai/api/mcp/auth_callback';

/** Registers a public client and runs authorize (approved in code, as the consent page will)
 * and the code exchange, returning the access token. */
async function agentToken(h: Harness, personId: string) {
  const registered = await h.json('/oauth/register', {
    client_name: 'Test agent',
    redirect_uris: [CALLBACK],
    token_endpoint_auth_method: 'none',
  });
  const { client_id } = (await registered.json()) as { client_id: string };
  const { verifier, challenge } = await pkce();
  const query = new URLSearchParams({
    response_type: 'code',
    client_id,
    redirect_uri: CALLBACK,
    code_challenge: challenge,
    code_challenge_method: 'S256',
    scope: 'matches:read matches:write',
    resource: `${ORIGIN}/mcp`,
    state: 'agent-state',
  });
  const { helpers } = agentOAuth(env);
  const request = await helpers.parseAuthRequest(new Request(`${ORIGIN}/authorize?${query}`));
  const { redirectTo } = await helpers.completeAuthorization({
    request,
    userId: personId,
    metadata: {},
    scope: request.scope,
    props: { personId },
  });
  const code = new URL(redirectTo).searchParams.get('code')!;
  const exchanged = await h.call('/oauth/token', {
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'authorization_code',
      code,
      redirect_uri: CALLBACK,
      client_id,
      code_verifier: verifier,
      resource: `${ORIGIN}/mcp`,
    }),
  });
  expect(exchanged.status).toBe(200);
  return (await exchanged.json()) as { access_token: string; refresh_token?: string };
}

describe('agent OAuth discovery', () => {
  it('publishes authorization server metadata', async () => {
    const h = harness();
    const response = await h.call('/.well-known/oauth-authorization-server');
    expect(response.status).toBe(200);
    const metadata = (await response.json()) as Record<string, unknown>;
    expect(metadata).toMatchObject({
      issuer: ORIGIN,
      authorization_endpoint: `${ORIGIN}/authorize`,
      token_endpoint: `${ORIGIN}/oauth/token`,
      registration_endpoint: `${ORIGIN}/oauth/register`,
      code_challenge_methods_supported: ['S256'],
      client_id_metadata_document_supported: true,
    });
    expect(metadata.token_endpoint_auth_methods_supported).toContain('none');
    expect(metadata.scopes_supported).toEqual(
      expect.arrayContaining(['matches:read', 'matches:write', 'offline_access']),
    );
  });

  it('publishes protected resource metadata for /mcp', async () => {
    const h = harness();
    const response = await h.call('/.well-known/oauth-protected-resource/mcp');
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      resource: `${ORIGIN}/mcp`,
      authorization_servers: [ORIGIN],
      scopes_supported: ['matches:read', 'matches:write'],
      resource_name: 'Scorebug',
    });
  });
});

describe('/mcp', () => {
  it('challenges a request without a token', async () => {
    const h = harness();
    const response = await h.json('/mcp', { jsonrpc: '2.0', id: 1, method: 'ping' });
    expect(response.status).toBe(401);
    const challenge = response.headers.get('www-authenticate') ?? '';
    expect(challenge).toContain(
      `resource_metadata="${ORIGIN}/.well-known/oauth-protected-resource/mcp"`,
    );
    expect(challenge).toContain('scope="matches:read matches:write"');
  });

  it('passes a request with a token it issued to the handler', async () => {
    const h = harness();
    const tokens = await agentToken(h, 'person-1');
    expect(tokens.refresh_token).toEqual(expect.any(String));
    const response = await h.json(
      '/mcp',
      { jsonrpc: '2.0', id: 1, method: 'ping' },
      {
        headers: { ...h.auth(tokens.access_token), accept: 'application/json, text/event-stream' },
      },
    );
    expect(response.status).toBe(200);
    // A 2025-era request: the stateless legacy transport answers over a one-event SSE stream.
    const data = /^data: (.*)$/m.exec(await response.text())?.[1] ?? '';
    expect(JSON.parse(data)).toEqual({ jsonrpc: '2.0', id: 1, result: {} });
  });

  it('refuses a token it did not issue', async () => {
    const h = harness();
    const response = await h.json(
      '/mcp',
      { jsonrpc: '2.0', id: 1, method: 'ping' },
      { headers: h.auth('not-a-real-token') },
    );
    expect(response.status).toBe(401);
    expect(response.headers.get('www-authenticate')).toContain('error="invalid_token"');
  });
});

describe('client registration', () => {
  it('registers a public client', async () => {
    const h = harness();
    const response = await h.json('/oauth/register', {
      redirect_uris: ['https://claude.ai/api/mcp/auth_callback'],
      token_endpoint_auth_method: 'none',
    });
    expect(response.status).toBe(201);
    const client = (await response.json()) as Record<string, unknown>;
    expect(client.client_id).toEqual(expect.any(String));
    expect(client.token_endpoint_auth_method).toBe('none');
    expect(client.client_secret).toBeUndefined();
  });
});

describe('the purge cron', () => {
  it('drops a cursor that fails, so the next run starts over', async () => {
    await env.OAUTH_KV.put('purge-cursor', 'not-a-real-cursor');
    expect(await purgeAgentOAuth(env)).toBeNull();
    expect(await env.OAUTH_KV.get('purge-cursor')).toBeNull();
    expect(await purgeAgentOAuth(env)).not.toBeNull();
  });
});
