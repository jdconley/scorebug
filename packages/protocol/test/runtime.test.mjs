import assert from 'node:assert/strict';
import { test } from 'node:test';

test('compiled protocol exports load in plain Node without a TypeScript loader', async () => {
  const protocol = await import('@scorebug/protocol');
  assert.ok(protocol.SCOREBUG_STYLES.includes('bar'));
  const teams = {
    home: { name: 'Spikers', shortName: 'SPK', color: '#112233' },
    away: { name: 'Diggers', shortName: 'DIG', color: '#445566' },
  };
  assert.equal(protocol.matchTitle({ teams }), 'Spikers vs Diggers');
  assert.equal(
    protocol.scorebugOverlay({
      teams,
      score: { home: 1, away: 0, set: 1, homeSets: 0, awaySets: 0 },
      rules: { bestOf: 3 },
      completedSets: [],
      scorebugStyle: 'bar',
    }).score.home,
    1,
  );
  await import('@scorebug/protocol/messages');
});
