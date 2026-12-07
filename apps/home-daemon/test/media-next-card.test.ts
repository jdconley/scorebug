import { describe, expect, it } from 'vitest';
import type { NextCard } from '@scorebug/protocol';
import { cardLines, nextCardSvg } from '../src/media/next-card.js';

const now = Date.parse('2026-12-07T16:35:00Z');
const next = (scheduledAt: string | null, detail: string | null = null): NextCard => ({
  kind: 'next',
  title: 'Eagles vs Hawks',
  scheduledAt,
  detail,
});

describe('cardLines', () => {
  it('counts down to a scheduled start', () =>
    expect(cardLines(next('2026-12-07T17:00:00Z', 'Court 3'), now)).toEqual({
      eyebrow: 'Next · in 25 min',
      title: 'Eagles vs Hawks',
      detail: 'Court 3',
    }));
  it('says Next when unscheduled or overdue', () => {
    expect(cardLines(next(null), now).eyebrow).toBe('Next');
    expect(cardLines(next('2026-12-07T16:00:00Z'), now).eyebrow).toBe('Next');
    expect(cardLines(next('2026-12-07T16:35:00Z'), now).eyebrow).toBe('Next');
    expect(cardLines(next('nonsense'), now).eyebrow).toBe('Next');
  });
  it('rounds minutes up', () => {
    expect(cardLines(next('2026-12-07T16:35:01Z'), now).eyebrow).toBe('Next · in 1 min');
    expect(cardLines(next('2026-12-07T16:59:30Z'), now).eyebrow).toBe('Next · in 25 min');
  });
  it('uses hours past an hour', () => {
    expect(cardLines(next('2026-12-07T17:35:00Z'), now).eyebrow).toBe('Next · in 1 h');
    expect(cardLines(next('2026-12-07T17:50:00Z'), now).eyebrow).toBe('Next · in 1 h 15 min');
    expect(cardLines(next('2026-12-07T16:35:00Z'), now).eyebrow).toBe('Next');
  });
  it('shows the team name when nothing is next', () =>
    expect(cardLines({ kind: 'team', name: 'Eagles' }, now)).toEqual({
      eyebrow: 'Scorebug',
      title: 'Eagles',
      detail: null,
    }));
});

describe('nextCardSvg', () => {
  const card = next('2026-12-07T17:00:00Z', 'Court 3 · Pool B');
  // Rounding rule: every edge value is scaled from the 1920x1080 design, then rounded to the
  // nearest even pixel (2 * round(v / 2)) for yuv420p chroma alignment.
  it('sits at exactly 480,760 960x200 at 1920x1080', () =>
    expect(nextCardSvg(card, now, { width: 1920, height: 1080 }).rect).toEqual({
      x: 480,
      y: 760,
      width: 960,
      height: 200,
    }));
  it('scales proportionally at 1280x720 with even rounding', () =>
    // y 506.67 -> 506, height 133.33 -> 134
    expect(nextCardSvg(card, now, { width: 1280, height: 720 }).rect).toEqual({
      x: 320,
      y: 506,
      width: 640,
      height: 134,
    }));
  it('draws the lines at the output size', () => {
    const { svg } = nextCardSvg(card, now, { width: 1920, height: 1080 });
    expect(svg).toContain('width="1920" height="1080"');
    expect(svg).toContain('Next · in 25 min');
    expect(svg).toContain('Eagles vs Hawks');
    expect(svg).toContain('Court 3 · Pool B');
  });
  it('escapes markup in names', () => {
    const { svg } = nextCardSvg({ kind: 'team', name: 'A & <B>' }, now, hd);
    expect(svg).toContain('A &amp; &lt;B&gt;');
  });
});
const hd = { width: 1920, height: 1080 };
