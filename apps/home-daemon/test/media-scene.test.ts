import { describe, expect, it } from 'vitest';
import type { ScorebugOverlay } from '@scorebug/protocol';
import { planFrame } from '../src/media/scene.js';

const overlay: ScorebugOverlay = {
  style: 'bar',
  label: null,
  bestOf: 3,
  teams: {
    home: { name: 'Eagles', shortName: 'EAG', color: '#1D4ED8' },
    away: { name: 'Hawks', shortName: 'HWK', color: '#FACC15' },
  },
  score: { home: 1, away: 2, set: 1, homeSets: 0, awaySets: 0 },
  completedSets: [],
  serving: null,
};
const match = { kind: 'match', revision: 3, overlay } as const;
const between = (showCamera: boolean) =>
  ({ kind: 'between', showCamera, card: { kind: 'team', name: 'Eagles' } }) as const;

describe('planFrame', () => {
  it('shows camera, sound and scorebug for the match on air', () =>
    expect(planFrame(match, true)).toEqual({
      background: 'camera',
      audio: 'camera',
      overlay: { kind: 'scorebug', overlay },
    }));
  it('keeps the scorebug over dead time when the camera is gone', () =>
    expect(planFrame(match, false)).toMatchObject({
      background: 'dead',
      audio: 'silence',
      overlay: { kind: 'scorebug' },
    }));
  it('mutes and hides the camera between matches by default', () =>
    expect(planFrame(between(false), true)).toMatchObject({
      background: 'dead',
      audio: 'silence',
      overlay: { kind: 'card' },
    }));
  it('shows the muted camera between matches when asked', () =>
    expect(planFrame(between(true), true)).toMatchObject({
      background: 'camera',
      audio: 'silence',
    }));
  it('falls back to dead time when asked but no camera', () =>
    expect(planFrame(between(true), false).background).toBe('dead'));
});
