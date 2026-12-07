// A stand-in for appleid.apple.com: its JWKS, the token endpoint that trades an authorization
// code for a refresh token (the app's codes) or an id_token (the web sign-in's codes), and revoke.
// Identity tokens are signed with a key made per instance.

/** A throwaway P-256 key, only ever used by these tests, standing in for the Sign in with Apple
 * key (.p8) the Worker signs its client secret with. */
export const TEST_SIGN_IN_KEY = `-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg0je97JNtMXVsXliDoIW9Zc5Vx6twSttXifSFamkZyXahRANCAARdVj1LmK15Y9rUz4LN7oc3e71kBUrnDgbxck2uNCxe1IPS3OjjBrERbcidTb7dnXMnW3OovCUEo5cGAtM4MTQJ
-----END PRIVATE KEY-----`;
export const TEST_SIGN_IN_KEY_ID = 'TESTKEY123';

const b64url = (bytes: Uint8Array | string) =>
  btoa(typeof bytes === 'string' ? bytes : String.fromCharCode(...bytes))
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/, '');
export const sha256Hex = async (text: string) =>
  [...new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)))]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');

export class FakeApple {
  readonly kid = `kid-${crypto.randomUUID()}`;
  private keys?: Promise<CryptoKeyPair>;
  /** Refresh tokens the token endpoint handed out, by authorization code. */
  readonly issued = new Map<string, string>();
  readonly revoked: string[] = [];
  readonly clientSecrets: string[] = [];
  /** Web sign-in codes and the id_token each trades for. */
  private readonly webCodes = new Map<string, string>();
  /** The form of every web code exchange, to check client_id and redirect_uri. */
  readonly webTokenRequests: URLSearchParams[] = [];

  private pair() {
    return (this.keys ??= crypto.subtle.generateKey(
      {
        name: 'RSASSA-PKCS1-v1_5',
        modulusLength: 2048,
        publicExponent: new Uint8Array([1, 0, 1]),
        hash: 'SHA-256',
      },
      true,
      ['sign', 'verify'],
    ) as Promise<CryptoKeyPair>);
  }

  /** An identity token as Apple signs it; `claims` override the defaults. */
  async token(
    nonce: string,
    claims: Record<string, unknown> = {},
    opts: { kid?: string; key?: CryptoKey } = {},
  ): Promise<string> {
    const now = Math.floor(Date.now() / 1000);
    const header = b64url(JSON.stringify({ alg: 'RS256', kid: opts.kid ?? this.kid }));
    const payload = b64url(
      JSON.stringify({
        iss: 'https://appleid.apple.com',
        aud: 'live.scorebug.app',
        exp: now + 600,
        iat: now,
        sub: '001234.abcdef.1234',
        email: 'sam@privaterelay.appleid.com',
        email_verified: 'true',
        nonce: await sha256Hex(nonce),
        nonce_supported: true,
        ...claims,
      }),
    );
    const signature = await crypto.subtle.sign(
      'RSASSA-PKCS1-v1_5',
      opts.key ?? (await this.pair()).privateKey,
      new TextEncoder().encode(`${header}.${payload}`),
    );
    return `${header}.${payload}.${b64url(new Uint8Array(signature))}`;
  }

  /** Scripts a web sign-in: the code Apple sends to the callback, whose id_token carries
   * `claims` (`aud` is the Services ID). */
  async webCode(claims: { aud: string; sub?: string } & Record<string, unknown>): Promise<string> {
    const code = `web-${crypto.randomUUID()}`;
    this.webCodes.set(code, await this.token('', { nonce: undefined, ...claims }));
    return code;
  }

  fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const url = new URL(input instanceof Request ? input.url : input.toString());
    if (url.pathname === '/auth/keys') {
      const jwk = await crypto.subtle.exportKey('jwk', (await this.pair()).publicKey);
      return Response.json({ keys: [{ ...jwk, kid: this.kid, use: 'sig', alg: 'RS256' }] });
    }
    const form = new URLSearchParams(String(init?.body ?? ''));
    this.clientSecrets.push(form.get('client_secret') ?? '');
    if (url.pathname === '/auth/token') {
      const code = form.get('code') ?? '';
      if (code.startsWith('web-')) {
        this.webTokenRequests.push(form);
        const idToken = this.webCodes.get(code);
        if (!idToken) return Response.json({ error: 'invalid_grant' }, { status: 400 });
        this.webCodes.delete(code);
        return Response.json({
          access_token: `access-${code}`,
          token_type: 'Bearer',
          expires_in: 3600,
          refresh_token: `refresh-${code}`,
          id_token: idToken,
        });
      }
      if (!code.startsWith('code-'))
        return Response.json({ error: 'invalid_grant' }, { status: 400 });
      const refreshToken = `refresh-${code}`;
      this.issued.set(code, refreshToken);
      return Response.json({ refresh_token: refreshToken, token_type: 'Bearer' });
    }
    if (url.pathname === '/auth/revoke') {
      this.revoked.push(form.get('token') ?? '');
      return new Response(null, { status: 200 });
    }
    return new Response('not found', { status: 404 });
  };
}
