// node render.mjs <served-url> <format> <silent.mp4> [fps] [from to]   or   --stills <dir> <t,t,...>
// With from and to, renders just that stretch without its words. Steps film.html frame by frame in headless Chrome, in parallel slices, and joins them. Needs
// playwright-core (see README.md) and ffmpeg.
import { spawn, execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';

const { chromium } = createRequire(join(process.env.PLAYWRIGHT_DIR ?? process.cwd(), 'x.js'))(
  'playwright-core',
);
const [url, format, target, ...rest] = process.argv.slice(2);
const sizes = { wide: [1920, 1080], tall: [1080, 1920], feed: [1080, 1350] };
const [width, height] = sizes[format];
const browser = await chromium.launch({
  channel: 'chrome',
  args: ['--enable-gpu', '--use-angle=metal', '--hide-scrollbars'],
});

async function open() {
  const page = await browser.newPage({ viewport: { width, height } });
  page.on('pageerror', (e) => console.error('page:', e.message ?? e));
  await page.goto(`${url}/film.html?format=${format}${rest[1] ? '&clean' : ''}`);
  await page.evaluate(() => window.ready);
  return page;
}
const shot = async (page, t) => {
  await page.evaluate(async (t) => {
    window.seek(t);
    await Promise.all(
      [...document.images].filter((i) => i.src && !i.complete).map((i) => i.decode()),
    );
  }, t);
  return page.screenshot({ type: 'jpeg', quality: 96 });
};

if (target === '--stills') {
  const [dir, times] = rest;
  const page = await open();
  for (const t of times.split(','))
    writeFileSync(join(dir, `${format}-${t}.jpg`), await shot(page, Number(t)));
} else {
  const fps = Number(rest[0] ?? 60);
  const [start, end] = rest[1]
    ? rest.slice(1).map(Number)
    : [0, await (await open()).evaluate(() => window.DURATION)];
  const frames = Math.round((end - start) * fps);
  const workers = Number(process.env.WORKERS ?? 6);
  const dir = mkdtempSync(join(tmpdir(), 'film-'));
  const parts = await Promise.all(
    Array.from({ length: workers }, async (_, w) => {
      const [from, to] = [w, w + 1].map((n) => Math.round((frames * n) / workers));
      const part = join(dir, `${w}.mp4`);
      const ff = spawn(
        'ffmpeg',
        [
          '-v',
          'error',
          '-y',
          '-f',
          'image2pipe',
          '-framerate',
          `${fps}`,
          '-c:v',
          'mjpeg',
          '-i',
          '-',
          '-vf',
          'scale=out_color_matrix=bt709:out_range=tv,format=yuv420p',
          '-colorspace',
          'bt709',
          '-color_primaries',
          'bt709',
          '-color_trc',
          'bt709',
          '-c:v',
          'libx264',
          '-preset',
          'veryfast',
          '-crf',
          '12',
          part,
        ],
        { stdio: ['pipe', 'inherit', 'inherit'] },
      );
      const page = await open();
      for (let f = from; f < to; f++)
        if (!ff.stdin.write(await shot(page, start + f / fps)))
          await new Promise((r) => ff.stdin.once('drain', r));
      ff.stdin.end();
      await new Promise((r) => ff.once('close', r));
      return part;
    }),
  );
  writeFileSync(join(dir, 'list.txt'), parts.map((p) => `file '${p}'`).join('\n'));
  execFileSync('ffmpeg', [
    '-v',
    'error',
    '-y',
    '-f',
    'concat',
    '-safe',
    '0',
    '-i',
    join(dir, 'list.txt'),
    '-c',
    'copy',
    resolve(target),
  ]);
  console.log(`${target}: ${frames} frames`);
}
await browser.close();
