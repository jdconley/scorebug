import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import assert from 'node:assert/strict';

const read = (path) => JSON.parse(readFileSync(new URL(path, import.meta.url), 'utf8'));

for (const name of ['match-v1.json', 'team-stream-v1.json']) {
  test(`Swift and TypeScript consume the same canonical ${name} contract fixture`, () => {
    assert.deepEqual(
      read(`../../ios/Packages/ScorebugCore/Tests/ScorebugCoreTests/Fixtures/${name}`),
      read(`../../packages/protocol/fixtures/${name}`),
    );
  });
}
