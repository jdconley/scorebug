// node render-kit.mjs <served-url> <out-dir>   Shoots every card in kit.js, and the carousel's
// slides from the film itself. Called by ../film/build.sh, which serves the files.
import { createRequire } from 'node:module';
import { join } from 'node:path';

const { chromium } = createRequire(join(process.env.PLAYWRIGHT_DIR ?? process.cwd(), 'x.js'))(
  'playwright-core',
);
const [url, out] = process.argv.slice(2);
const cards = {
  avatar: [1080, 1080],
  'post-signal-4x5': [1080, 1350],
  'post-corner-1x1': [1080, 1080],
  'post-launch-1x1': [1080, 1080],
  'story-launch-9x16': [1080, 1920],
  'og-home': [1200, 630],
  'youtube-thumbnail': [1280, 720],
  'x-header-1500x500': [1500, 500],
  'youtube-banner-2560x1440': [2560, 1440],
  'facebook-cover-1640x624': [1640, 624],
  'linkedin-cover-2256x382': [2256, 382],
};
const slides = {
  'carousel-2-all-day': 7.4,
  'carousel-3-signal': 10.6,
  'carousel-4-between': 14.6,
  'carousel-5-saved': 19.5,
  'carousel-6-wrist': 23.8,
  'carousel-7-schedule': 27.8,
  'carousel-8-get-it': 36,
};
const browser = await chromium.launch({
  channel: 'chrome',
  args: ['--enable-gpu', '--use-angle=metal'],
});
const shoot = async (path, width, height, name) => {
  const page = await browser.newPage({ viewport: { width, height } });
  page.on('pageerror', (e) => console.error(name, e.message ?? e));
  await page.goto(`${url}/${path}`);
  await page.evaluate(() => window.ready);
  await page.waitForTimeout(150);
  await page.screenshot({ path: join(out, `${name}.png`) });
  await page.close();
};
await Promise.all([
  ...Object.entries(cards).map(([name, [w, h]]) => shoot(`kit.html?card=${name}`, w, h, name)),
  ...Object.entries(slides).map(([name, t]) =>
    shoot(`film.html?format=feed&t=${t}`, 1080, 1350, name),
  ),
]);
await browser.close();
