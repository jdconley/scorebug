import { expect, it } from 'vitest';
import { newSlug, RESERVED_SLUGS, slugBase, validSlug } from '../src/worker/slug.js';

it('slugBase lowercases and hyphenates', () => {
  expect(slugBase('Eagles 14 Black')).toBe('eagles-14-black');
});

it('slugBase folds accents and caps the length', () => {
  const base = slugBase('Élan Volley Club — Ñandú 16U Rojo Grande');
  expect(base).toMatch(/^[a-z0-9-]+$/);
  expect(base.length).toBeLessThanOrEqual(24);
  expect(base.endsWith('-')).toBe(false);
  expect(base.startsWith('elan-volley-club')).toBe(true);
});

it('slugBase falls back to team', () => {
  expect(slugBase('🏐🏐')).toBe('team');
});

it('newSlug appends a 5 character suffix', () => {
  expect(newSlug('Eagles', () => 0)).toBe('eagles-22222');
  expect(newSlug('Eagles')).toMatch(/^eagles-[2-9a-hjkmnp-z]{5}$/);
});

it('validSlug accepts only usable slugs', () => {
  expect(validSlug('eagles')).toBe(true);
  for (const bad of ['a', '-eagles', 'eagles-', 'eagles--x', 'Eagles', 'support', 'v1'])
    expect(validSlug(bad)).toBe(false);
});

it('reserves paths the site uses', () => {
  for (const name of 'admin api app assets auth fonts healthz help invite join live login mcp media oauth privacy robots.txt signin static support team teams terms v1 vendor watch well-known www favicon.ico'.split(
    ' ',
  ))
    expect(RESERVED_SLUGS.has(name)).toBe(true);
});
