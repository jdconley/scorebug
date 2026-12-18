/**
 * Draws the film's scoreboards with the stream's own renderer (apps/home-daemon), so the film
 * shows exactly what viewers see. Transparent 4K PNGs: `bar-<home>-<away>.png` for each score in
 * the film and `style-<style>.png` for every layout. Run by build.sh.
 */
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { renderScorebugPng } from '../../apps/home-daemon/src/scorebug/render.js';

const out = resolve(process.argv[2]!);
await mkdir(out, { recursive: true });
const size = { width: 3840, height: 2160 };
const match = (style: 'bar' | 'lowerThird' | 'setCard', home: number, away: number) => ({
  style,
  label: null,
  bestOf: 3 as const,
  teams: {
    home: { name: 'Wildcats 14 Blue', shortName: 'WILDCATS', color: '#2563eb' },
    away: { name: 'Mustangs 14 Orange', shortName: 'MUSTANGS', color: '#f97316' },
  },
  score: { home, away, set: 1, homeSets: 0, awaySets: 0 },
  completedSets: [],
  serving: null,
});
for (const [home, away] of [
  [21, 19],
  [22, 19],
  [24, 22],
  [25, 22],
] as const)
  await writeFile(
    resolve(out, `bar-${home}-${away}.png`),
    await renderScorebugPng(match('bar', home, away), size),
  );
for (const style of ['bar', 'lowerThird', 'setCard'] as const)
  await writeFile(
    resolve(out, `style-${style}.png`),
    await renderScorebugPng(match(style, 24, 22), size),
  );
