import type { VerifiedIdentity } from './directory.js';
import type { Env } from './env.js';
import { sha256Hex } from './state.js';

const APPLE = 'https://appleid.apple.com';
const KEY_CACHE_MS = 60 * 60 * 1000;

export class AppleSignInError extends Error {
  constructor(readonly code: string) {
    super(code);
  }
}

/** Sign in with Apple, server side. Network access goes through `fetcher` so tests need none. */
export interface AppleSignIn {
  /** Checks a native identity token: Apple's signature, issuer, audience (the app's bundle ID),
   * expiry and the nonce. Throws AppleSignInError. */
  verify(identityToken: string, nonce: string, nowMs: number): Promise<VerifiedIdentity>;
  /** Trades the app's authorization code for a refresh token, so account deletion can revoke
   * it. Null when no Sign in with Apple key is configured or Apple refuses the code. */
  exchange(code: string): Promise<string | null>;
  /** Revokes a refresh token (best effort; no-op without a key). */
  revoke(refreshToken: string): Promise<void>;
  /** Web sign-in (scorebug.live): Apple's authorize URL for the Services ID, asking for no
   * scopes so Apple answers with a GET to `redirectUri`. Null when APPLE_WEB_SERVICES_ID is empty. */
  webAuthorizeUrl(p: { state: string; redirectUri: string }): string | null;
  /** Trades a web sign-in code for its id_token and checks it: Apple's signature, issuer,
   * audience (the Services ID) and expiry. Throws AppleSignInError. */
  exchangeWeb(code: string, redirectUri: string, nowMs: number): Promise<{ subject: string }>;
}

type AppleEnv = Pick<
  Env,
  'APPLE_APP_ID' | 'APPLE_SIGN_IN_KEY_ID' | 'APPLE_SIGN_IN_KEY' | 'APPLE_WEB_SERVICES_ID'
>;

/** Apple's signing keys by kid, shared across requests in this isolate. */
let cache: { at: number; keys: Map<string, JsonWebKey> } | null = null;

const b64urlDecode = (text: string) =>
  Uint8Array.from(atob(text.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));
const b64url = (bytes: Uint8Array | string) =>
  btoa(typeof bytes === 'string' ? bytes : String.fromCharCode(...bytes))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');

export function appleSignIn(env: AppleEnv, fetcher: typeof fetch = fetch): AppleSignIn {
  const bundleId = env.APPLE_APP_ID.slice(env.APPLE_APP_ID.indexOf('.') + 1);
  const teamId = env.APPLE_APP_ID.slice(0, env.APPLE_APP_ID.indexOf('.'));
  const servicesId = (env.APPLE_WEB_SERVICES_ID ?? '').trim();

  async function keys(refresh: boolean, now: number): Promise<Map<string, JsonWebKey>> {
    if (cache && !refresh && now - cache.at < KEY_CACHE_MS) return cache.keys;
    const response = await fetcher(`${APPLE}/auth/keys`);
    if (!response.ok) throw new AppleSignInError('keys_unavailable');
    const body = (await response.json()) as { keys?: (JsonWebKey & { kid?: string })[] };
    cache = { at: now, keys: new Map((body.keys ?? []).map((k) => [k.kid ?? '', k])) };
    return cache.keys;
  }

  /** The ES256 client secret Apple's token and revoke endpoints want, for `clientId`: the
   * app's bundle ID, or the Services ID for the web sign-in. */
  async function clientSecret(nowMs: number, clientId: string): Promise<string | null> {
    if (!env.APPLE_SIGN_IN_KEY || !env.APPLE_SIGN_IN_KEY_ID) return null;
    const body = env.APPLE_SIGN_IN_KEY.replace(/-----(BEGIN|END) PRIVATE KEY-----|\s+/g, '');
    const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
    const key = await crypto.subtle.importKey(
      'pkcs8',
      der,
      { name: 'ECDSA', namedCurve: 'P-256' },
      false,
      ['sign'],
    );
    const now = Math.floor(nowMs / 1000);
    const input = `${b64url(JSON.stringify({ alg: 'ES256', kid: env.APPLE_SIGN_IN_KEY_ID }))}.${b64url(
      JSON.stringify({ iss: teamId, iat: now, exp: now + 300, aud: APPLE, sub: clientId }),
    )}`;
    const signature = await crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      key,
      new TextEncoder().encode(input),
    );
    return `${input}.${b64url(new Uint8Array(signature))}`;
  }

  /** Null when there is no key, the key is broken or Apple can't be reached: refresh tokens are
   * best effort and must never fail a sign-in or an account deletion. */
  async function post(path: string, fields: Record<string, string>): Promise<Response | null> {
    try {
      const secret = await clientSecret(Date.now(), bundleId);
      if (!secret) {
        console.warn('apple_sign_in_key_missing');
        return null;
      }
      return await fetcher(`${APPLE}${path}`, {
        method: 'POST',
        headers: { 'content-type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({ client_id: bundleId, client_secret: secret, ...fields }),
      });
    } catch (cause) {
      console.warn('apple_request_failed', path, String(cause));
      return null;
    }
  }

  /** An identity token's claims, once Apple's signature, the issuer, `audience` and expiry
   * check out, and it names a subject. */
  async function verifiedClaims(
    identityToken: string,
    audience: string,
    nowMs: number,
  ): Promise<Record<string, unknown> & { sub: string }> {
    const parts = identityToken.split('.');
    let header: { alg?: string; kid?: string };
    let claims: Record<string, unknown>;
    try {
      if (parts.length !== 3) throw new Error();
      header = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[0]!)));
      claims = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[1]!)));
    } catch {
      throw new AppleSignInError('format');
    }
    if (header.alg !== 'RS256' || !header.kid) throw new AppleSignInError('format');
    let jwk = (await keys(false, nowMs)).get(header.kid);
    jwk ??= (await keys(true, nowMs)).get(header.kid);
    if (!jwk) throw new AppleSignInError('key');
    const key = await crypto.subtle.importKey(
      'jwk',
      jwk,
      { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
      false,
      ['verify'],
    );
    const signed = await crypto.subtle.verify(
      'RSASSA-PKCS1-v1_5',
      key,
      b64urlDecode(parts[2]!),
      new TextEncoder().encode(`${parts[0]}.${parts[1]}`),
    );
    if (!signed) throw new AppleSignInError('signature');
    if (claims.iss !== APPLE) throw new AppleSignInError('issuer');
    if (claims.aud !== audience) throw new AppleSignInError('audience');
    if (typeof claims.exp !== 'number' || claims.exp * 1000 <= nowMs)
      throw new AppleSignInError('expired');
    if (typeof claims.sub !== 'string' || !claims.sub) throw new AppleSignInError('format');
    return claims as Record<string, unknown> & { sub: string };
  }

  return {
    async verify(identityToken, nonce, nowMs) {
      const claims = await verifiedClaims(identityToken, bundleId, nowMs);
      if (typeof claims.nonce !== 'string' || claims.nonce !== sha256Hex(nonce))
        throw new AppleSignInError('nonce');
      const email = typeof claims.email === 'string' && claims.email ? claims.email : null;
      return {
        provider: 'apple',
        subject: claims.sub,
        email,
        emailVerified:
          email !== null && (claims.email_verified === true || claims.email_verified === 'true'),
        name: null,
        picture: null,
      };
    },

    async exchange(code) {
      const response = await post('/auth/token', { code, grant_type: 'authorization_code' });
      if (!response) return null;
      if (!response.ok) {
        console.warn('apple_code_refused', response.status);
        return null;
      }
      const body = (await response.json()) as { refresh_token?: string };
      return body.refresh_token ?? null;
    },

    async revoke(refreshToken) {
      const response = await post('/auth/revoke', {
        token: refreshToken,
        token_type_hint: 'refresh_token',
      });
      if (response && !response.ok) console.warn('apple_revoke_failed', response.status);
    },

    webAuthorizeUrl({ state, redirectUri }) {
      if (!servicesId) return null;
      const url = new URL(`${APPLE}/auth/authorize`);
      url.search = new URLSearchParams({
        client_id: servicesId,
        redirect_uri: redirectUri,
        response_type: 'code',
        // No scope: Apple then allows a query response, a plain GET back to the callback.
        response_mode: 'query',
        state,
      }).toString();
      return url.toString();
    },

    async exchangeWeb(code, redirectUri, nowMs) {
      if (!servicesId) throw new AppleSignInError('web_not_configured');
      let secret: string | null;
      try {
        secret = await clientSecret(nowMs, servicesId);
      } catch {
        throw new AppleSignInError('key_invalid');
      }
      if (!secret) throw new AppleSignInError('key_missing');
      let response: Response;
      try {
        response = await fetcher(`${APPLE}/auth/token`, {
          method: 'POST',
          headers: { 'content-type': 'application/x-www-form-urlencoded' },
          body: new URLSearchParams({
            client_id: servicesId,
            client_secret: secret,
            grant_type: 'authorization_code',
            code,
            redirect_uri: redirectUri,
          }),
        });
      } catch {
        throw new AppleSignInError('unreachable');
      }
      if (!response.ok) throw new AppleSignInError('code_refused');
      const body = (await response.json().catch(() => ({}))) as { id_token?: unknown };
      if (typeof body.id_token !== 'string') throw new AppleSignInError('format');
      const claims = await verifiedClaims(body.id_token, servicesId, nowMs);
      return { subject: claims.sub };
    },
  };
}
