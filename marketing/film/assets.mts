/**
 * Draws what viewers see with the stream's own code (apps/home-daemon), so the film can't drift from
 * the product. Transparent 4K scoreboards, `<opponent>-<home>-<away>.png`, for each score in the film,
 * and `break/001.jpg`…: the show between matches, ten seconds with the volleyball hitting the corner 2 s in and
 * the real Next card. Run by build.sh.
 */
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, writeFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { nextCardSvg } from '../../apps/home-daemon/src/media/next-card.js';
import { renderScorebugPng, renderSvgRgba } from '../../apps/home-daemon/src/scorebug/render.js';
import { ScreensaverFrames } from '../../apps/home-daemon/src/screensaver/frames.js';
import { generator, pick, range } from '../../apps/home-daemon/src/screensaver/random.js';
import { SLOT_SECONDS } from '../../apps/home-daemon/src/screensaver/screensaver.js';

const out = resolve(process.argv[2]!);
await mkdir(resolve(out, 'break'), { recursive: true });
const OPPONENTS = {
  mustangs: { name: 'Mustangs', shortName: 'MUSTANGS', color: '#f97316' },
  hawks: { name: 'Hawks', shortName: 'HAWKS', color: '#7c3aed' },
};
for (const [opponent, home, away] of [
  ['mustangs', 21, 19],
  ['mustangs', 22, 19],
  ['mustangs', 23, 19],
  ['hawks', 24, 22],
  ['hawks', 25, 22],
] as const)
  await writeFile(
    resolve(out, `${opponent}-${home}-${away}.png`),
    await renderScorebugPng(
      {
        style: 'bar',
        label: null,
        bestOf: 3,
        teams: {
          home: { name: 'Wildcats', shortName: 'WILDCATS', color: '#2563eb' },
          away: OPPONENTS[opponent],
        },
        score: { home, away, set: 1, homeSets: 0, awaySets: 0 },
        completedSets: [],
        serving: null,
      },
      { width: 3840, height: 2160 },
    ),
  );

// The break: find a run of the bouncing volleyball that hits the top left corner (screensaver.ts
// seeds each riff; riffs/bounce.ts aims for one corner), and start 2 s before it does.
const FPS = 30;
const riffSeed = (seed: number) => Math.floor(generator(seed, 0)() * 4294967296);
const seed = Array.from({ length: 99 }, (_, i) => i + 1).find(
  (s) => pick(4, riffSeed(s), 4) === 0,
)!;
const corner = range(0.5, 0.72, riffSeed(seed), 3) * SLOT_SECONDS;
const size = { width: 1920, height: 1080 };
const cardPath = resolve(out, 'next-card.rgba');
const now = Date.now();
await writeFile(
  cardPath,
  await renderSvgRgba(
    nextCardSvg(
      {
        kind: 'next',
        title: 'Wildcats vs Cyclones',
        detail: 'Court 2',
        scheduledAt: new Date(now + 38 * 60_000).toISOString(),
      },
      now,
      size,
    ),
    size,
  ),
);
const ffmpeg = spawn(
  'ffmpeg',
  // prettier-ignore
  ['-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'yuv420p', '-colorspace', 'bt709', '-color_range', 'tv',
    '-s', '1920x1080', '-r', `${FPS}`, '-i', '-', '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', '1920x1080', '-i', cardPath,
    '-filter_complex', '[0]scale=in_color_matrix=bt709:in_range=tv,format=gbrp[a];[a][1]overlay=format=gbrp:eof_action=repeat', '-q:v', '2', resolve(out, 'break', '%03d.jpg')],
  { stdio: ['pipe', 'inherit', 'inherit'] },
);
const painter = new ScreensaverFrames({ output: size, fps: FPS, riffs: ['bounce'] });
const frame = new Uint8Array(painter.bytes);
for (let i = 0; i < 10 * FPS; i++) {
  painter.draw(
    seed,
    Math.round((corner - 2) * FPS) + i,
    { x: 480, y: 760, width: 960, height: 200 },
    frame,
  );
  if (!ffmpeg.stdin.write(Buffer.from(frame))) await once(ffmpeg.stdin, 'drain');
}
ffmpeg.stdin.end();
const [code] = await once(ffmpeg, 'close');
if (code !== 0) throw new Error('break frames');
