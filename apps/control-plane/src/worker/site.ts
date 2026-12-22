// Scorebug's public web pages on https://scorebug.live: the home page, support, the privacy
// policy and terms (both needed for Google's OAuth verification), landing pages for team invite
// and match join links, and the apple-app-site-association file that makes those links open the
// app.
// Server-rendered, no client JS. Fonts and icons are static assets in ../../public.
import { formatInviteCode, normalizeInviteCode } from '@scorebug/protocol';
import { Hono, type Context } from 'hono';
import { html, raw } from 'hono/html';
import type { HtmlEscapedString } from 'hono/utils/html';
import type { AppEnv } from './env.js';
import { privacyBody, termsBody } from './site-legal.js';
import { normalizeTeamInviteCode } from './state.js';

export const CONTACT_EMAIL = 'hello@conleychaos.com';
export const GITHUB_URL = 'https://github.com/jdconley/scorebug';
export const APP_ID = 'B222J9J7B8.live.scorebug.app';
const YOUTUBE_FEATURES = 'https://www.youtube.com/features';
const GOOGLE_PERMISSIONS = 'https://myaccount.google.com/permissions';

export type Body = HtmlEscapedString | Promise<HtmlEscapedString>;

const CSP =
  "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; media-src 'self'; font-src 'self'; " +
  "base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

export const PUBLIC_HEADERS = {
  'Content-Security-Policy': CSP,
  'Cache-Control': 'public, max-age=300',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'X-Content-Type-Options': 'nosniff',
};

// Link pages carry a code in the URL: don't cache them, index them or leak them in a Referer.
const LINK_HEADERS = {
  ...PUBLIC_HEADERS,
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Robots-Tag': 'noindex',
};

// The app's colors (ios/Sources/Scorebug/UI/Theme.swift) and its Barlow Condensed display face,
// shared by every page (the team page too).
export const TOKENS = `
  @font-face { font-family: "Barlow Condensed"; font-weight: 700; font-display: swap;
    src: url(/fonts/BarlowCondensed-Bold.woff2) format("woff2"); }
  :root { color-scheme: dark; --ground: #0b0d10; --surface: #16191e; --raised: #1b1f25;
    --line: #262a30; --text: #f2f4f7; --secondary: #9aa3ae; --muted: #c9ced6; --live: #e5372c;
    --blue: #2563eb; --orange: #f97316; --link: #8fb4ff;
    --display: "Barlow Condensed", "Arial Narrow", system-ui, sans-serif; }
  * { box-sizing: border-box; }
  html { -webkit-text-size-adjust: 100%; }
  body { margin: 0; background: var(--ground); color: var(--text);
    font: 17px/1.55 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
`;

const STYLE = raw(`${TOKENS}
  a { color: var(--link); text-underline-offset: 2px; }
  .wrap { max-width: 720px; margin: 0 auto; padding: 0 20px; }
  header.site { border-bottom: 1px solid var(--line); }
  header.site .wrap { display: flex; align-items: center; justify-content: space-between; gap: 12px; height: 64px; }
  header.site nav { display: flex; align-items: center; gap: 18px; }
  header.site nav a { color: var(--muted); text-decoration: none;
    font: 600 15px/1 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
  header.site nav a:hover { color: var(--text); }
  .brand { display: flex; align-items: center; gap: 10px; color: var(--text); text-decoration: none;
    font: 700 26px/1 var(--display); letter-spacing: 0.04em; text-transform: uppercase; }
  .brand b { color: var(--live); }
  .brand img { width: 34px; height: 34px; border-radius: 8px; }
  main { padding: 36px 0 56px; }
  h1, h2, h3 { font-family: var(--display); font-weight: 700; line-height: 1.05;
    letter-spacing: 0.01em; margin: 0; }
  h1 { font-size: clamp(40px, 11vw, 64px); text-transform: uppercase; margin-bottom: 16px; }
  h2 { font-size: 30px; text-transform: uppercase; margin: 40px 0 12px; }
  h3 { font-size: 22px; margin: 28px 0 8px; }
  p, ul { margin: 0 0 14px; } ul { padding-left: 22px; } li { margin-bottom: 6px; }
  .lede { font-size: 19px; color: var(--muted); margin-bottom: 28px; }
  .muted { color: var(--secondary); }
  .button { display: flex; align-items: center; justify-content: center; min-height: 58px;
    padding: 0 24px; border-radius: 16px; background: var(--text); color: var(--ground);
    text-decoration: none; font: 700 22px/1 var(--display); letter-spacing: 0.06em;
    text-transform: uppercase; }
  .button.secondary { background: var(--raised); color: var(--text); border: 1px solid var(--line); }
  .button.soon { color: var(--secondary); }
  .actions { display: grid; gap: 12px; margin: 24px 0 12px; }
  @media (min-width: 560px) { .actions { grid-template-columns: 1fr 1fr; } }
  figure { margin: 0 0 28px; }
  figure img, figure video { display: block; width: 100%; height: auto; border-radius: 16px;
    border: 1px solid var(--line); background: var(--surface); }
  figcaption { margin-top: 8px; font-size: 15px; color: var(--secondary); }
  .styles { display: grid; gap: 12px; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr));
    margin: 16px 0 8px; }
  .styles figure { margin: 0; } .styles img { border-radius: 10px; }
  .code { display: inline-block; margin: 4px 0 8px; padding: 10px 16px; border-radius: 12px;
    background: var(--raised); border: 1px solid var(--line);
    font: 700 38px/1 var(--display); letter-spacing: 0.14em; }
  .legal h1 { font-size: clamp(36px, 10vw, 52px); margin-bottom: 6px; }
  .legal h2 { font-size: 26px; margin-top: 32px; }
  .faq h2 { font-size: 26px; margin-top: 32px; }
  footer.site { border-top: 1px solid var(--line); padding: 24px 0 40px; color: var(--secondary);
    font-size: 15px; }
  footer.site nav { display: flex; flex-wrap: wrap; gap: 6px 20px; margin-bottom: 10px; }
  footer.site nav a { color: var(--muted); }
  :focus-visible { outline: 3px solid var(--link); outline-offset: 3px; }

  /* The home page's opening: the film, wider than the text column, on the brand's two glows. */
  body:has(.hero) { background: radial-gradient(closest-side, rgba(37, 99, 235, 0.34), transparent) -40vw 480px / 80vw 620px no-repeat,
      radial-gradient(closest-side, rgba(249, 115, 22, 0.24), transparent) 60vw 60px / 80vw 620px no-repeat, var(--ground); }
  .hero { width: min(1120px, 100vw - 40px); margin: 0 0 48px 50%; transform: translateX(-50%); text-align: center; }
  .hero h1 { font-size: clamp(44px, 7vw, 84px); line-height: 0.98; margin-bottom: 14px; text-wrap: balance; }
  .hero .lede { max-width: 620px; margin: 0 auto; text-wrap: balance; }
  .hero .actions { display: flex; flex-wrap: wrap; justify-content: center; margin: 24px 0 32px; }
  .hero video { display: block; width: 100%; height: auto; aspect-ratio: 16 / 9; border-radius: 20px;
    border: 1px solid var(--line); background: var(--surface); box-shadow: 0 30px 80px rgba(0, 0, 0, 0.5); }
  @media (max-width: 560px) {
    main:has(.hero) { padding-top: 28px; }
    .hero .actions { flex-direction: column; margin: 20px 0 24px; }
    .hero video { width: 100vw; margin-left: -20px; border-radius: 0; border-width: 1px 0; }
    header.site .brand img { display: none; }
  }

  /* One tournament day on one stream: the red line runs through everything that happens. */
  .full { width: min(1120px, 100vw - 40px); margin-left: 50%; transform: translateX(-50%); }
  .full > h2, .feature h2 { font-size: clamp(34px, 5vw, 52px); line-height: 1; margin: 0 0 14px; text-wrap: balance; }
  .full > p { max-width: 44em; color: var(--muted); }
  .more { margin-bottom: 64px; }
  @media (min-width: 860px) { .full .styles { gap: 20px; } .full .actions { grid-template-columns: 330px 220px; justify-content: start; } }
  .day { margin-bottom: 88px; }
  .day ol { list-style: none; margin: 26px 0 0; padding: 0; display: grid; }
  .day li { position: relative; margin: 0; padding: 0 0 22px 34px; line-height: 1.35; color: var(--muted); }
  .day li::before { content: ""; position: absolute; left: 6px; top: 8px; bottom: -8px; width: 4px; background: var(--live); }
  .day li::after { content: ""; position: absolute; left: 0; top: 4px; width: 16px; height: 16px;
    border-radius: 50%; background: var(--ground); border: 4px solid var(--live); }
  .day li:last-child::before { display: none; }
  .day li.off::after { border-color: var(--secondary); }
  .day time { display: block; font-size: 14px; color: var(--secondary); font-variant-numeric: tabular-nums; }
  .day strong { display: block; color: var(--text); font: 700 24px/1.1 var(--display); }
  .day li span { font-size: 15px; }
  @media (min-width: 860px) {
    .day ol { grid-template-columns: repeat(7, 1fr); }
    .day li { padding: 34px 18px 0 0; }
    .day li::before { left: 0; right: 0; top: 6px; bottom: auto; width: auto; height: 4px; }
    .day li::after { top: 0; }
  }
  .feature { display: grid; gap: 22px; align-items: center; margin-bottom: 72px; }
  .feature p { color: var(--muted); font-size: 18px; margin: 0; max-width: 34em; }
  .feature p + p { margin-top: 12px; }
  .feature video { display: block; width: 100%; height: auto; border-radius: 18px;
    border: 1px solid var(--line); background: var(--surface); }
  @media (min-width: 860px) {
    .feature { grid-template-columns: 5fr 7fr; gap: 56px; margin-bottom: 104px; }
    .feature.flip > div:first-child { order: 2; }
    .feature.flip { grid-template-columns: 7fr 5fr; }
  }
  .rows { list-style: none; margin: 0; padding: 0; display: grid; gap: 10px; }
  .rows li { display: flex; align-items: center; gap: 16px; margin: 0; overflow: hidden; min-height: 68px;
    padding: 0 18px; background: var(--surface); border: 1px solid var(--line); border-radius: 16px; }
  .rows strong { font: 700 25px/1.1 var(--display); border-left: 4px solid var(--c); padding-left: 12px; }
  .rows time { width: 48px; color: var(--secondary); font-size: 16px; font-variant-numeric: tabular-nums; }
  .rows span { margin-left: auto; color: var(--secondary); font-size: 15px; white-space: nowrap; }
  .rows.clips li { padding: 0 18px 0 0; }
  .rows.clips img { flex: none; width: 150px; height: 84px; object-fit: cover; }
  .rows.clips strong { border: 0; padding: 0; }
  .rows small { display: block; margin-bottom: 3px; color: var(--secondary); font: 15px/1.3 system-ui, sans-serif;
    font-variant-numeric: tabular-nums; }
  .feature .ask { max-width: none; margin: 0 0 14px; color: #fff; padding: 14px 20px; border-radius: 20px; background: var(--blue); font-size: 18px; line-height: 1.4; }
  .ask u { text-underline-offset: 3px; }
  .solo { display: flex; align-items: center; gap: 18px; }
  .solo video { flex: 1; min-width: 0; }
  .solo picture { flex: none; width: 24%; } .solo img { display: block; width: 100%; height: auto; border-radius: 22%; }
  @media (max-width: 560px) {
    .rows.clips img { width: 112px; } .rows.clips { font-size: 15px; } .rows strong { font-size: 20px; padding-left: 10px; }
    .rows li { gap: 12px; padding: 0 14px; } .rows time { width: 42px; }
    .rows small { font-size: 13px; }
  }

  /* The agent API's consent page and the pages around it (agent-pages.ts). */
  .card { max-width: 460px; margin: 0 auto; padding: 28px 22px 22px; background: var(--surface);
    border: 1px solid var(--line); border-radius: 24px; }
  @media (min-width: 560px) { .card { padding: 36px 36px 28px; } }
  .card > :last-child { margin-bottom: 0; }
  .card h1 { font-size: clamp(34px, 9vw, 44px); margin-bottom: 12px; overflow-wrap: anywhere; }
  .card h1 .verb { display: block; margin-bottom: 6px; font-size: 18px; letter-spacing: 0.16em;
    color: var(--secondary); }
  .card h1 .client { font-size: clamp(40px, 12vw, 56px); }
  .card .lede { font-size: 17px; margin-bottom: 22px; overflow-wrap: anywhere; }
  .scopes { list-style: none; padding: 0; margin: 0 0 10px; display: grid; gap: 8px; }
  .scopes li { display: flex; align-items: center; gap: 12px; margin: 0; padding: 13px 14px;
    background: var(--raised); border: 1px solid var(--line); border-radius: 14px; line-height: 1.3; }
  .scopes svg { flex: none; width: 22px; height: 22px; }
  .scopes circle { fill: var(--blue); }
  .footnote { margin: 0 0 22px; font-size: 15px; color: var(--secondary); }
  .origin { margin: 0 0 18px; padding-top: 16px; border-top: 1px solid var(--line); font-size: 14px;
    line-height: 1.45; color: var(--secondary); }
  .origin p { margin: 0 0 4px; }
  .origin strong { color: var(--muted); font-weight: 600; overflow-wrap: anywhere; }
  .callout { display: flex; gap: 10px; align-items: flex-start; margin: 0 0 20px; padding: 12px 14px;
    border-radius: 14px; background: rgba(249, 115, 22, 0.1); border: 1px solid rgba(249, 115, 22, 0.35);
    color: #fdba74; font-size: 15px; line-height: 1.4; }
  .callout svg { flex: none; width: 20px; height: 20px; margin-top: 1px; }
  .card form { display: grid; gap: 10px; margin: 0; }
  .card .button { width: 100%; gap: 12px; min-height: 56px; padding: 0 16px; border: 0;
    cursor: pointer; font-size: 19px; letter-spacing: 0.05em; white-space: nowrap; }
  @media (min-width: 560px) { .card .button { font-size: 21px; } }
  .card .button svg { flex: none; width: 22px; height: 22px; }
  .button.apple { background: #fff; color: #000; }
  .card .button.google, .card .button.secondary { border: 1px solid var(--line); }
  .button.google { background: var(--raised); color: var(--text); }
  .button.danger { background: var(--live); color: #fff; }
  .summary { list-style: none; padding: 0; margin: 0 0 18px; display: grid; gap: 8px; }
  .summary li { margin: 0; padding: 12px 14px; background: var(--raised);
    border: 1px solid var(--line); border-radius: 14px; font-size: 15px; line-height: 1.4;
    color: var(--muted); }
  .summary strong { color: var(--text); }
  .hint { margin: 4px 0 0; font-size: 14px; line-height: 1.4; color: var(--secondary);
    text-align: center; }
  .cancel { justify-self: center; margin-top: 2px; padding: 12px 20px; border: 0; border-radius: 12px;
    background: none; color: var(--secondary); font: 600 16px/1 -apple-system, BlinkMacSystemFont,
    "Segoe UI", system-ui, sans-serif; cursor: pointer; }
  .cancel:hover { color: var(--text); }
  .card .actions { margin: 8px 0 0; grid-template-columns: 1fr; }
`);

/** The head lines every page starts with: charset, viewport, theme color and icons. */
export const HEAD = html`<meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <meta name="theme-color" content="#0b0d10" />
  <link rel="icon" href="/favicon.ico" sizes="48x48" />
  <link rel="icon" href="/favicon-32.png" type="image/png" sizes="32x32" />
  <link rel="apple-touch-icon" href="/apple-touch-icon.png" />`;

/** Safari's App Store banner on iPhone and iPad, once the app's store page is set. */
function smartBanner(appStoreUrl: string | undefined) {
  const id = /\/id(\d+)/.exec(appStoreUrl ?? '')?.[1];
  return id ? html`<meta name="apple-itunes-app" content="app-id=${id}" />` : '';
}

/** A site page. `noindex` pages (a link that doesn't work) carry no canonical URL. */
export function page(
  c: Context,
  opts: { title: string; description: string; path: string; noindex?: boolean },
  body: Body,
) {
  const canonical = `${c.env.PUBLIC_URL}${opts.path}`;
  return html`<!doctype html>
    <html lang="en">
      <head>
        ${HEAD}
        <title>${opts.title}</title>
        <meta name="description" content="${opts.description}" />
        ${
          opts.noindex
            ? html`<meta name="robots" content="noindex, nofollow" />`
            : html`<link rel="canonical" href="${canonical}" />`
        }
        ${smartBanner(c.env.APP_STORE_URL)}
        <meta property="og:type" content="website" />
        <meta property="og:site_name" content="Scorebug Live" />
        <meta property="og:title" content="${opts.title}" />
        <meta property="og:description" content="${opts.description}" />
        <meta property="og:url" content="${canonical}" />
        <meta property="og:image" content="${c.env.PUBLIC_URL}/media/og-home.jpg" />
        <meta property="og:image:width" content="1200" />
        <meta property="og:image:height" content="630" />
        <meta name="twitter:card" content="summary_large_image" />
        <style>
          ${STYLE}
        </style>
      </head>
      <body>
        <header class="site">
          <div class="wrap">
            <a class="brand" href="/"
              ><img src="/icon-192.png" alt="" width="34" height="34" /><span
                >Scorebug <b>Live</b></span
              ></a
            >
            <nav aria-label="Primary">
              <a href="/pricing">Pricing</a>
              <a href="/billing">Billing</a>
              <a href="${GITHUB_URL}">GitHub</a>
            </nav>
          </div>
        </header>
        <main><div class="wrap">${body}</div></main>
        <footer class="site">
          <div class="wrap">
            <nav>
              <a href="/">Home</a><a href="/pricing">Pricing</a><a href="/support">Support</a
              ><a href="/privacy">Privacy policy</a><a href="/terms">Terms</a
              ><a href="${GITHUB_URL}">GitHub</a><a href="mailto:${CONTACT_EMAIL}">Contact</a>
            </nav>
            <div>© 2026 Conley Chaos LLC</div>
          </div>
        </footer>
      </body>
    </html>`;
}

/** The App Store button, or "Coming soon" until APP_STORE_URL is set. */
function appStoreButton(c: Context<AppEnv>) {
  const url = c.env.APP_STORE_URL?.trim();
  return url
    ? html`<a class="button" href="${url}">Download on the App Store</a>`
    : html`<span class="button secondary soon">Coming soon to the App Store</span>`;
}

/**
 * An image from public/media (scripts/build-site-media.sh): WebP with a JPEG fallback, at 1x
 * and 2x. `width` and `height` are the 1x size, so the page doesn't jump while it loads.
 */
function picture(
  name: string,
  alt: string,
  width: number,
  height: number,
  type: 'jpg' | 'png' = 'jpg',
) {
  const src = (ext: string) => `/media/${name}.${ext} 1x, /media/${name}@2x.${ext} 2x`;
  return type === 'png'
    ? html`<picture
        ><source type="image/webp" srcset="/media/${name}.webp" />
        <img
          src="/media/${name}.png"
          alt="${alt}"
          width="${width}"
          height="${height}"
          loading="lazy"
      /></picture>`
    : html`<picture
        ><source type="image/webp" srcset="${src('webp')}" />
        <img
          src="/media/${name}.jpg"
          srcset="${src('jpg')}"
          alt="${alt}"
          width="${width}"
          height="${height}"
          loading="lazy"
      /></picture>`;
}

/** A silent looping clip from public/media. */
const clip = (name: string, label: string, width: number, height: number) =>
  html`<video
    src="/media/${name}.mp4"
    poster="/media/${name}.jpg"
    width="${width}"
    height="${height}"
    autoplay
    muted
    loop
    playsinline
    preload="metadata"
    aria-label="${label}"
  ></video>`;

/** The day in the film: one stream from the first match to the last. */
const DAY = [
  ['8:50', 'Start the stream', 'Once. You’re live for the day.'],
  ['9:00', 'vs Mustangs', 'The score is on the video.'],
  ['9:17', 'The signal drops', 'Viewers stay connected.'],
  ['10:42', 'Between matches', 'Camera and sound off. Next match on screen.'],
  ['11:20', 'vs Cyclones', 'Same stream, same link.'],
  ['3:45', 'vs Hawks', 'One link all season.'],
  ['4:50', 'End the stream', 'Three matches, already in Photos.'],
] as const;

const home = (c: Context<AppEnv>) =>
  page(
    c,
    {
      title: 'Scorebug Live · Volleyball streaming built for tournament day',
      description:
        'Start one volleyball stream and leave it on all day, even when the gym’s signal drops. Families keep one watch link. Every match saves to Photos by itself.',
      path: '/',
    },
    html`<div class="hero">
        <h1>Built for tournament day</h1>
        <p class="lede">
          Scorebug Live streams your volleyball team from an iPhone. Start once, and it runs through
          every match, even when the gym’s signal drops.
        </p>
        <div class="actions">
          ${appStoreButton(c)}<a class="button secondary" href="/pricing">View pricing</a>
        </div>
        <video
          src="/media/film.mp4"
          poster="/media/film.jpg"
          width="1280"
          height="720"
          autoplay
          muted
          loop
          controls
          playsinline
          preload="metadata"
          aria-label="The Scorebug Live film: one stream runs through a three-match tournament day. It stays on when the signal drops, shows a bouncing volleyball between matches, and Grandma sees the winning point."
        ></video>
      </div>
      <section class="full day">
        <h2>One stream, all day</h2>
        <p>
          A stream runs for up to 14 hours on a plan. Families keep one link all season, and it goes
          from match to match without a reload.
        </p>
        <ol>
          ${DAY.map(
            ([time, title, line], i) =>
              html`<li class="${i === DAY.length - 1 ? 'off' : ''}">
                <time>${time}</time><strong>${title}</strong><span>${line}</span>
              </li>`,
          )}
        </ol>
      </section>
      <section class="full feature">
        <div>
          <h2>The signal drops. You stay on.</h2>
          <p>
            Gyms are hard on a phone’s connection. Scorebug resends what the network loses and
            lowers the quality before the picture breaks up.
          </p>
          <p>
            If the signal goes completely, the last picture holds for a few seconds, then a
            screensaver takes over. The stream stays up, the score keeps going, and the camera comes
            back by itself.
          </p>
        </div>
        ${clip('signal', 'A live match loses its signal. The picture holds, the score goes from 22 to 23, and the camera comes back.', 1280, 720)}
      </section>
      <section class="full feature flip">
        <div>
          <h2>Mic’s off. Show’s on.</h2>
          <p>
            Between matches the camera and sound turn off by themselves, so nobody’s sideline chat
            goes out live. Families see who plays next over a bouncing volleyball, fireworks or one
            of four other screensavers.
          </p>
          <p>Yes, it can hit the corner.</p>
        </div>
        ${clip('between', 'The screen between matches: Next, Wildcats vs Cyclones, Court 2. A bouncing volleyball hits the corner and confetti flies.', 1280, 720)}
      </section>
      <section class="full feature">
        <div>
          <h2>Every match saves itself</h2>
          <p>
            When a match ends, it lands in Photos as its own video, named by date, time and teams,
            with no scoreboard on it. Recording doesn’t need a connection, and supported devices can
            film in 4K.
          </p>
        </div>
        <ul class="rows clips">
          ${[
            ['0904', 'Mustangs', '20% 60%'],
            ['1121', 'Cyclones', '90% 40%'],
            ['1546', 'Hawks', '50% 90%'],
          ].map(
            ([time, team, focus]) =>
              html`<li>
                <img
                  src="/media/court.jpg"
                  srcset="/media/court.jpg 1x, /media/court@2x.jpg 2x"
                  alt=""
                  width="150"
                  height="84"
                  loading="lazy"
                  style="object-position:${focus}"
                />
                <div><small>2026-12-19 ${time}</small><strong>Wildcats vs ${team}</strong></div>
              </li>`,
          )}
        </ul>
      </section>
      <section class="full feature flip">
        <div>
          <h2>One person can run it</h2>
          <p>
            Tap a side of the picture to score. Or put the iPhone up high, then score and check the
            shot from your Apple Watch or a second phone. If you’re offline, points wait on the
            phone and sync later.
          </p>
        </div>
        <div class="solo">
          ${clip('app', 'Scorebug filming a match while live: tapping a side of the screen adds a point', 1280, 591)}
          ${picture('watch', 'The Apple Watch app: tap a team to add a point', 150, 183, 'png')}
        </div>
      </section>
      <section class="full feature">
        <div>
          <h2>Paste the link, get the schedule</h2>
          <p>
            Connect Claude or another AI agent and give it the tournament page. It adds your team’s
            matches, courts and start times. You can also type them in yourself.
          </p>
        </div>
        <div>
          <p class="ask">Add my team’s matches from <u>the tournament page</u> to Scorebug.</p>
          <ul class="rows">
            ${[
              ['9:00', 'Mustangs', '#f97316', 'Court 4'],
              ['11:20', 'Cyclones', '#22c55e', 'Court 2'],
              ['3:45', 'Hawks', '#7c3aed', 'Court 1'],
            ].map(
              ([time, team, color, court]) =>
                html`<li style="--c:${color}">
                  <time>${time}</time><strong>Wildcats vs ${team}</strong><span>${court}</span>
                </li>`,
            )}
          </ul>
        </div>
      </section>
      <section class="full more">
        <h2>Nobody has to sign up</h2>
        <p>
          Families open your link in a browser. There’s no app, account or fee to watch. You can set
          up a team and film without signing in, too. If your team has a YouTube channel, you can
          broadcast there as well.
        </p>
      </section>
      <section class="full more">
        <h2>Pick a scoreboard</h2>
        <p>Three looks, all in your team colors.</p>
        <div class="styles">
          <figure>
            ${picture('style-bar', 'A compact scoreboard in the top corner', 360, 203)}
            <figcaption>Bar</figcaption>
          </figure>
          <figure>
            ${picture('style-lowerThird', 'Team names and the score across the bottom', 360, 203)}
            <figcaption>Lower third</figcaption>
          </figure>
          <figure>
            ${picture('style-setCard', 'Every set’s score in the top corner', 360, 203)}
            <figcaption>Set card</figcaption>
          </figure>
        </div>
      </section>
      <section class="full">
        <h2>Get Scorebug Live</h2>
        <p>
          Scorebug is free to download on iPhone and iPad for scoring, schedules, and local match
          recording. Every team includes a free trial stream; ongoing live streaming uses an
          optional auto-renewing Team Streaming plan (HD 720p, Pro 1080p, or multi-court Club Packs)
          available through Apple Subscriptions in the app or online at
          <a href="/pricing">scorebug.live/pricing</a>. Adults can create teams, film and stream.
          Ages 13–17 can join and score with a parent or guardian’s permission. No account is needed
          to watch in a browser. YouTube and Apple Watch are optional.
        </p>
        <div class="actions">
          ${appStoreButton(c)}<a class="button secondary" href="/pricing">View pricing</a>
        </div>
        <p class="muted">
          Open source on <a href="${GITHUB_URL}">GitHub</a>. Questions? See
          <a href="/support">support</a>, the <a href="/privacy">privacy policy</a> and the
          <a href="/terms">terms of service</a>.
        </p>
      </section>`,
  );

type LinkKind = 'invite' | 'join';

const LINK_COPY: Record<LinkKind, { title: string; what: string; invalid: string }> = {
  invite: {
    title: "You're invited to a team",
    what: 'This link adds you to a team on Scorebug, so you can score its matches. Only adults can film.',
    invalid: "This team invite link isn't complete. Ask the person who sent it for a new one.",
  },
  join: {
    title: 'Keep score for a match',
    what: 'You can score this match with a Scorebug account. Ages 13–17 need parent permission.',
    invalid: "This match link isn't complete. Ask the person filming for a new one.",
  },
};

const formatCode = (kind: LinkKind, code: string) =>
  kind === 'join' ? formatInviteCode(code) : `${code.slice(0, 4)}-${code.slice(4)}`;

function linkPage(c: Context<AppEnv>, kind: LinkKind, code: string | null) {
  const copy = LINK_COPY[kind];
  const body = code
    ? html`<h1>Open in Scorebug Live</h1>
        <p class="lede">${copy.what}</p>
        <p>
          With Scorebug installed, tapping the link opens it in the app. If it opened here instead,
          open Scorebug and enter this code:
        </p>
        <div class="code">${formatCode(kind, code)}</div>
        <h2>Don't have the app?</h2>
        <p>
          Scorebug Live is free to download on iPhone and iPad. Install it, then come back to this
          link.
        </p>
        <div class="actions">${appStoreButton(c)}</div>`
    : html`<h1>Open in Scorebug Live</h1>
        <p class="lede">${copy.invalid}</p>
        <div class="actions"><a class="button secondary" href="/">About Scorebug Live</a></div>`;
  return c.html(
    page(
      c,
      { title: `${copy.title} · Scorebug Live`, description: copy.what, path: `/${kind}` },
      body,
    ),
    code ? 200 : 404,
    LINK_HEADERS,
  );
}

const support = (c: Context<AppEnv>) =>
  page(
    c,
    {
      title: 'Support · Scorebug Live',
      description:
        'What you need to stream with Scorebug, how a second phone keeps score, and how to delete your data.',
      path: '/support',
    },
    html`<article class="faq">
      <h1>Support</h1>
      <p class="lede">
        Answers to common questions. For anything else, email
        <a href="mailto:${CONTACT_EMAIL}">${CONTACT_EMAIL}</a>.
      </p>

      <h2>What do I need?</h2>
      <ul>
        <li>An iPhone or iPad to film and an internet connection to stream.</li>
        <li>
          Scorebug creates a device account after the age check and any required permission. Sign in
          with Apple or Google to keep your teams if you lose or replace your phone.
        </li>
        <li>
          YouTube is optional. To broadcast there too, enable live streaming at
          <a href="${YOUTUBE_FEATURES}">youtube.com/features</a>. Allow up to 24 hours for
          activation. A team owner can then connect the channel in Team.
        </li>
        <li>An Apple Watch, if you want to keep score from your wrist. It's optional.</li>
      </ul>

      <h2>Who can use Scorebug?</h2>
      <p>
        Adults aged 18 or older can manage teams, film and stream. Teens aged 13–17 can join and
        score with a parent or legal guardian’s approval. Under 13? Watch with a parent or guardian
        in a browser using the team’s link. No viewer account is needed.
      </p>
      <h2>How do I approve my teen?</h2>
      <p>
        On your own phone, sign in as an adult with Apple or Google. Open Account or Settings, then
        Parent permissions. Read the terms and tap Approve and get a code. Give the code only to
        your teen to enter on their device. It works once for 15 minutes. Refresh permissions to
        check the account name or withdraw permission. Withdrawal stops access to teams and scoring.
        Delete account is still available. For an incorrect age group, a teen turning 18, or help
        with a paused team, contact us. Please don’t email identity documents.
      </p>
      <h2>How do I report a stream?</h2>
      <p>
        Tap the flag in the player or Report a concern on the team page. Select a reason and send
        the report. To request removal or report a user, email
        <a href="mailto:${CONTACT_EMAIL}">${CONTACT_EMAIL}</a> with the team link and time. Please
        don’t send footage of children.
      </p>
      <h2>Does it cost anything?</h2>
      <p>
        Scorebug is free to download for scoring, schedules, and saving local match recordings to
        Photos. Every team gets one free trial stream. Ongoing team live streaming uses an optional
        auto-renewing Team Streaming subscription—HD (720p), Pro (1080p), or multi-court Club
        Packs—purchased and managed through Apple Subscriptions in the app or online at
        <a href="/pricing">scorebug.live/pricing</a> and
        <a href="/billing">scorebug.live/billing</a>. See the <a href="/terms">terms</a>.
      </p>

      <h2>Who can see the stream?</h2>
      <p>
        Your team page is unlisted. Anyone with the watch link can see the schedule, scores and live
        video. If you connect a YouTube channel, matches also go live publicly on that channel. Get
        permission to film and share before starting a stream.
      </p>

      <h2>How do I stop the stream?</h2>
      <p>
        Stop recording and leave Camera. On the schedule, tap the stream status, then
        <strong>End stream</strong> and confirm. Only a team owner can end the stream. Stopping the
        camera alone leaves the stream running between matches.
      </p>

      <h2>How does a second phone keep score?</h2>
      <p>
        On the phone that's filming, tap <strong>Invite scorer</strong>. It shows a QR code and a
        short match code. Point the second phone's camera at the QR code, or open Scorebug on it,
        tap <strong>Join a team</strong> on Welcome or <strong>Join with a code</strong> in the team
        menu and enter the code. It works only for that match and requires no sign-in.
      </p>

      <h2>How do I add people to my team?</h2>
      <p>
        Team owners invite people from the team screen in the app, by email or with an invite link.
        People you invite can film, score and go live with the team.
      </p>

      <h2>How do I delete my account and data?</h2>
      <p>
        In the app, open Settings and tap <strong>Delete account</strong>, or delete it directly on
        the web at <a href="/account/delete">scorebug.live/account/delete</a> using Apple or Google.
        Your account, your YouTube connections and teams only you are on are deleted right away;
        shared teams without an eligible successor pause. Deleting a parent account withdraws its
        approvals. Recordings on your iPhone stay there. You can also remove Scorebug's access to
        your Google account and YouTube channel at any time at
        <a href="${GOOGLE_PERMISSIONS}">myaccount.google.com/permissions</a>, and Scorebug
        automatically deletes stored YouTube data for revoked grants within 24 hours. Need help
        deleting a device-only account? Email <a href="mailto:${CONTACT_EMAIL}">${CONTACT_EMAIL}</a>
        and we complete manual requests within 7 calendar days. The
        <a href="/privacy">privacy policy</a> has the details.
      </p>

      <h2>Contact</h2>
      <p>Conley Chaos LLC · <a href="mailto:${CONTACT_EMAIL}">${CONTACT_EMAIL}</a></p>
    </article>`,
  );

export function siteRoutes() {
  const site = new Hono<AppEnv>();
  site.get('/', (c) => c.html(home(c), 200, PUBLIC_HEADERS));
  site.get('/support', (c) => c.html(support(c), 200, PUBLIC_HEADERS));
  site.get('/privacy', (c) =>
    c.html(
      page(
        c,
        {
          title: 'Privacy policy · Scorebug Live',
          description: 'What Scorebug collects, how it uses YouTube, and how to remove your data.',
          path: '/privacy',
        },
        html`<article class="legal">${privacyBody(CONTACT_EMAIL)}</article>`,
      ),
      200,
      PUBLIC_HEADERS,
    ),
  );
  site.get('/terms', (c) =>
    c.html(
      page(
        c,
        {
          title: 'Terms of service · Scorebug Live',
          description: 'The terms for using Scorebug.',
          path: '/terms',
        },
        html`<article class="legal">${termsBody(CONTACT_EMAIL)}</article>`,
      ),
      200,
      PUBLIC_HEADERS,
    ),
  );
  site.get('/invite/:code', (c) =>
    linkPage(c, 'invite', normalizeTeamInviteCode(c.req.param('code'))),
  );
  site.get('/join/:code', (c) => linkPage(c, 'join', normalizeInviteCode(c.req.param('code'))));
  // Safari plays video only from byte ranges, which static assets don't answer, so the clips
  // come through here (wrangler.jsonc: run_worker_first for /media/*.mp4).
  site.get('/media/:file{[\\w-]+\\.mp4}', (c) => mediaClip(c));
  site.get('/.well-known/apple-app-site-association', (c) => c.json(appleAppSiteAssociation));
  return site;
}

/** A clip from public/media, whole or as the one byte range the request asks for. */
async function mediaClip(c: Context<AppEnv>) {
  const asset = await c.env.ASSETS.fetch(new URL(c.req.path, c.req.url));
  if (!asset.ok) return c.json({ error: 'not_found' }, 404);
  const body = new Uint8Array(await asset.arrayBuffer());
  const headers = {
    'Content-Type': 'video/mp4',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'public, max-age=86400',
    'X-Content-Type-Options': 'nosniff',
  };
  const range = /^bytes=(\d*)-(\d*)$/.exec(c.req.header('Range') ?? '');
  if (!range || (range[1] === '' && range[2] === '')) return c.body(body, 200, headers);
  const size = body.length;
  const start = range[1] === '' ? Math.max(0, size - Number(range[2])) : Number(range[1]);
  const end = range[1] === '' || range[2] === '' ? size - 1 : Math.min(Number(range[2]), size - 1);
  if (start > end || start >= size)
    return c.body(null, 416, { ...headers, 'Content-Range': `bytes */${size}` });
  return c.body(body.slice(start, end + 1), 206, {
    ...headers,
    'Content-Range': `bytes ${start}-${end}/${size}`,
  });
}

export const appleAppSiteAssociation = {
  applinks: {
    details: [
      {
        appIDs: [APP_ID],
        components: [{ '/': '/invite/*' }, { '/': '/join/*' }],
        // The pre-iOS 13 keys, which newer iOS ignores when `components` is present.
        appID: APP_ID,
        paths: ['/invite/*', '/join/*'],
      },
    ],
  },
};
