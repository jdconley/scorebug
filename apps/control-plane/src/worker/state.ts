import { createHash, createHmac, randomBytes, timingSafeEqual } from 'node:crypto';
import { INVITE_CODE_ALPHABET } from '@scorebug/protocol';
import { canonical } from '../canonical-json.js';

/** Carried through Google's consent screen and back, HMAC-signed so it can't be edited. */
export type OAuthState =
  | {
      /** base64url(SHA-256(verifier)): the app (or the admin browser) proves it later. */
      challenge: string;
      purpose: 'app' | 'admin';
      exp: number;
    }
  | {
      /** Web self-service account deletion via Google (account-delete.ts). */
      challenge: string;
      purpose: 'delete';
      exp: number;
    }
  | {
      /** Web self-service account deletion via Apple (account-delete.ts). */
      challenge: string;
      purpose: 'delete_apple';
      exp: number;
    }
  | {
      /** Web billing sign-in via Google (web-billing.ts). */
      challenge: string;
      purpose: 'billing';
      exp: number;
    }
  | {
      /** Web billing sign-in via Apple (web-billing.ts). */
      challenge: string;
      purpose: 'billing_apple';
      exp: number;
    }
  | {
      /** A YouTube channel connection started by this signed-in person. The grant it
       * returns is claimed only by that person's own session (see youtube-routes.ts). */
      purpose: 'youtube';
      person: string;
      exp: number;
    }
  | {
      /** An agent's web sign-in through Google (agent-authorize.ts): `upstream` is the OAuth
       * library's state for the approved authorization request, which the callback hands back. */
      purpose: 'agent';
      upstream: string;
      exp: number;
    };
export const STATE_TTL_MS = 10 * 60 * 1000;
export const CHALLENGE_PATTERN = /^[A-Za-z0-9_-]{43}$/;
export const VERIFIER_PATTERN = /^[A-Za-z0-9._~-]{43,128}$/;
export const TEAM_INVITE_CODE_LENGTH = 8;

const mac = (secret: string, payload: string) =>
  createHmac('sha256', secret)
    .update(canonical(['oauth-state', payload]))
    .digest('base64url');

export function signState(secret: string, s: OAuthState): string {
  const payload = Buffer.from(JSON.stringify(s)).toString('base64url');
  return `${payload}.${mac(secret, payload)}`;
}

function parseSignedState(secret: string, raw: string): Record<string, unknown> | null {
  const [payload, signature, extra] = raw.split('.');
  if (!payload || !signature || extra !== undefined) return null;
  const expected = Buffer.from(mac(secret, payload));
  const given = Buffer.from(signature);
  if (expected.length !== given.length || !timingSafeEqual(expected, given)) return null;
  try {
    const value = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
    return value && typeof value === 'object' ? (value as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

/** Purpose of a state our server signed, even after expiry, so a callback can route an expired
 * sign-in back to the right error page. Null for tampered or third-party states. */
export function signedStatePurpose(secret: string, raw: string): OAuthState['purpose'] | null {
  const purpose = parseSignedState(secret, raw)?.purpose;
  if (
    purpose === 'app' ||
    purpose === 'admin' ||
    purpose === 'delete' ||
    purpose === 'delete_apple' ||
    purpose === 'billing' ||
    purpose === 'billing_apple' ||
    purpose === 'youtube' ||
    purpose === 'agent'
  )
    return purpose;
  return null;
}

export function verifyState(secret: string, raw: string, now: number): OAuthState | null {
  const value = parseSignedState(secret, raw);
  if (!value) return null;
  const s = value as Partial<OAuthState & { challenge: string; person: string; upstream: string }>;
  if (s.purpose === 'agent')
    return typeof s.upstream === 'string' &&
      /^[A-Za-z0-9_-]{16,256}$/.test(s.upstream) &&
      typeof s.exp === 'number' &&
      s.exp > now
      ? { purpose: 'agent', upstream: s.upstream, exp: s.exp }
      : null;
  if (s.purpose === 'youtube')
    return typeof s.person === 'string' &&
      /^[A-Za-z0-9_-]{1,128}$/.test(s.person) &&
      typeof s.exp === 'number' &&
      s.exp > now
      ? { purpose: 'youtube', person: s.person, exp: s.exp }
      : null;
  if (
    typeof s.challenge !== 'string' ||
    !CHALLENGE_PATTERN.test(s.challenge) ||
    (s.purpose !== 'app' &&
      s.purpose !== 'admin' &&
      s.purpose !== 'delete' &&
      s.purpose !== 'delete_apple' &&
      s.purpose !== 'billing' &&
      s.purpose !== 'billing_apple') ||
    typeof s.exp !== 'number' ||
    s.exp <= now
  )
    return null;
  return { challenge: s.challenge, purpose: s.purpose, exp: s.exp };
}

export const DEVICE_CHALLENGE_TTL_MS = 5 * 60 * 1000;
const challengeMac = (secret: string, payload: string) =>
  createHmac('sha256', secret)
    .update(canonical(['device-challenge', payload]))
    .digest('base64url');

/** A one-time App Attest challenge: random, expiring, and signed so the server keeps no state.
 * The attested key ID is what makes it single use (attest_keys). */
export function signChallenge(secret: string, now: number): string {
  const payload = `${randomBytes(24).toString('base64url')}.${now + DEVICE_CHALLENGE_TTL_MS}`;
  return `${payload}.${challengeMac(secret, payload)}`;
}

export function verifyChallenge(secret: string, challenge: string, now: number): boolean {
  const [random, exp, signature, extra] = challenge.split('.');
  if (!random || !exp || !signature || extra !== undefined || !/^\d{1,15}$/.test(exp)) return false;
  const expected = Buffer.from(challengeMac(secret, `${random}.${exp}`));
  const given = Buffer.from(signature);
  return expected.length === given.length && timingSafeEqual(expected, given) && Number(exp) > now;
}

/** Keyed hash for short codes (team invites, match join codes), so a copied D1 can't reveal
 * them. Callers normalize the code first. */
export function routeCodeHash(secret: string, purpose: string, code: string): string {
  return createHmac('sha256', secret)
    .update(canonical([purpose, code]))
    .digest('hex');
}

/** Uppercase, drop spaces and dashes; null unless exactly 8 alphabet characters remain. */
export function normalizeTeamInviteCode(input: string): string | null {
  const code = input.toUpperCase().replace(/[\s-]/g, '');
  if (code.length !== TEAM_INVITE_CODE_LENGTH) return null;
  for (const char of code) if (!INVITE_CODE_ALPHABET.includes(char)) return null;
  return code;
}

export const sha256Hex = (value: string) => createHash('sha256').update(value).digest('hex');
export const sha256Base64url = (value: string) =>
  createHash('sha256').update(value).digest('base64url');
export const randomToken = () => randomBytes(32).toString('base64url');
export const normalizeEmail = (email: string) => email.trim().toLowerCase();
