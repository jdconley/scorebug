import { randomInt } from 'node:crypto';

/** Team slugs: the permanent path of a team's watch page, scorebug.live/<slug>. */
const SUFFIX_ALPHABET = '23456789abcdefghjkmnpqrstuvwxyz';
const SUFFIX_LENGTH = 5;
const BASE_MAX = 24;
const SLUG_MIN = 3;
const SLUG_MAX = 40;

/** Paths the site serves; a team can never take one. */
export const RESERVED_SLUGS: ReadonlySet<string> = new Set([
  'account',
  'admin',
  'api',
  'app',
  'assets',
  'auth',
  'billing',
  'delete',
  'favicon.ico',
  'fonts',
  'healthz',
  'help',
  'invite',
  'join',
  'live',
  'login',
  'mcp',
  'media',
  'oauth',
  'pricing',
  'privacy',
  'robots.txt',
  'signin',
  'static',
  'support',
  'team',
  'teams',
  'terms',
  'v1',
  'vendor',
  'watch',
  'well-known',
  'www',
]);

/** The team name as a slug stem: ASCII, lowercase, hyphen-separated, at most 24 characters. */
export function slugBase(name: string): string {
  const folded = name
    .normalize('NFKD')
    .replace(/\p{M}/gu, '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '');
  let base = folded;
  if (base.length > BASE_MAX) {
    base = base.slice(0, BASE_MAX);
    // Cut at a word boundary when the cut landed inside a word.
    if (folded[BASE_MAX] !== '-' && base.includes('-')) base = base.slice(0, base.lastIndexOf('-'));
    base = base.replace(/-+$/, '');
  }
  return base || 'team';
}

/** A fresh slug for a team: the stem plus a random suffix, so names never collide. */
export function newSlug(name: string, random: (n: number) => number = randomInt): string {
  let suffix = '';
  for (let i = 0; i < SUFFIX_LENGTH; i++) suffix += SUFFIX_ALPHABET[random(SUFFIX_ALPHABET.length)];
  return `${slugBase(name)}-${suffix}`;
}

export function validSlug(slug: string): boolean {
  return (
    slug.length >= SLUG_MIN &&
    slug.length <= SLUG_MAX &&
    /^[a-z0-9]+(-[a-z0-9]+)*$/.test(slug) &&
    !RESERVED_SLUGS.has(slug)
  );
}
