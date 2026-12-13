// A team's permanent watch page, scorebug.live/<slug>: the link parents get in a text message.
// Server-rendered from D1 (the team) and the team object (publicState). public/team.js polls
// /<slug>/now and swaps the stage and the sections in place, so the page never reloads.
// /<slug>/player is the stage alone: the app's player is a web view of it.
import { Hono, type Context } from 'hono';
import { html, raw } from 'hono/html';
import type { HtmlEscapedString } from 'hono/utils/html';
import type { Team } from './directory.js';
import type { AppEnv } from './env.js';
import { HEAD, page, PUBLIC_HEADERS, TOKENS } from './site.js';
import type { PublicMatch, PublicTeamState } from './team-object.js';

type Fragment = HtmlEscapedString | Promise<HtmlEscapedString>;
type View = { team: Team; state: PublicTeamState; zone: string };

/** Mixed case is redirected to lowercase; the Directory decides the rest. */
const SLUG = '[A-Za-z0-9-]{3,40}';

// The player's sources: the YouTube IFrame API and embed, and our Stream view input as HLS
// (native, or hls.js from /vendor with its blob: worker).
const PLAYER_CSP =
  "default-src 'none'; script-src 'self' https://www.youtube.com https://s.ytimg.com; " +
  "style-src 'unsafe-inline'; img-src 'self' data: https://*.cloudflarestream.com https://i.ytimg.com; " +
  "media-src 'self' blob: https://*.cloudflarestream.com; connect-src 'self' https://*.cloudflarestream.com; " +
  'worker-src blob:; frame-src https://www.youtube-nocookie.com https://www.youtube.com; ' +
  "font-src 'self'; base-uri 'none'; form-action 'none'";

// A youth team's page: never cached or indexed. YouTube embeds need the referrer's origin.
const PLAYER_HEADERS = {
  'Content-Security-Policy': PLAYER_CSP,
  'Cache-Control': 'no-store',
  'X-Robots-Tag': 'noindex, nofollow',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'X-Content-Type-Options': 'nosniff',
};
const NOW_HEADERS = {
  'Cache-Control': 'no-store',
  'X-Robots-Tag': 'noindex, nofollow',
  'X-Content-Type-Options': 'nosniff',
};
const PAGE_HEADERS = {
  ...PLAYER_HEADERS,
  'Content-Security-Policy': `${PLAYER_CSP}; frame-ancestors 'none'`,
};

export function teamPageRoutes() {
  const app = new Hono<AppEnv>();
  app.get(`/:slug{${SLUG}}`, (c) => serve(c, ''));
  app.get(`/:slug{${SLUG}}/now`, (c) => serve(c, '/now'));
  app.get(`/:slug{${SLUG}}/player`, (c) => serve(c, '/player'));
  return app;
}

async function serve(c: Context<AppEnv>, suffix: '' | '/now' | '/player') {
  const slug = c.req.param('slug')!;
  const query = new URL(c.req.url).search;
  if (slug !== slug.toLowerCase())
    return c.redirect(`/${slug.toLowerCase()}${suffix}${query}`, 301);
  const found = await c.var.directory.teamBySlug(slug);
  if (!found) return suffix === '/now' ? c.json({ error: 'not_found' }, 404) : unknownTeam(c);
  // Not cached: the team may take this slug back one day.
  if (!found.current)
    return c.body(null, 301, {
      Location: `/${found.team.slug}${suffix}${query}`,
      'Cache-Control': 'no-store',
    });
  const { team } = found;
  if (await c.var.directory.paused(team.id))
    return suffix === '/now' ? c.json({ error: 'unavailable' }, 404, NOW_HEADERS) : unknownTeam(c);
  const view: View = {
    team,
    state: await c.env.TEAM.getByName(team.id).publicState(team.id),
    zone: viewerZone(c.req.raw),
  };
  if (suffix === '/now') return c.json(await now(view), 200, NOW_HEADERS);
  if (suffix === '/player') return c.html(playerPage(view), 200, PLAYER_HEADERS);
  return c.html(teamPage(c, view), 200, PAGE_HEADERS);
}

const unknownTeam = (c: Context<AppEnv>) =>
  c.html(
    page(
      c,
      {
        title: 'Team not found · Scorebug Live',
        description: "This team link doesn't work.",
        path: c.req.path,
        noindex: true,
      },
      html`<h1>Team not found</h1>
        <p class="lede">This team link doesn't work. Ask the team for a new one.</p>
        <div class="actions"><a class="button secondary" href="/">About Scorebug Live</a></div>`,
    ),
    404,
    { ...PUBLIC_HEADERS, 'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex, nofollow' },
  );

/** What team.js polls: the player to play, or the off-air card, and the sections below. */
async function now(view: View) {
  const { state } = view;
  return {
    live: state.live,
    player: state.live
      ? { youtube: state.youtubeVideoId, hls: state.hlsUrl, poster: state.posterUrl }
      : null,
    status: statusText(state),
    stage: state.live ? null : String(await offCard(view)),
    below: String(await below(view)),
  };
}

// ------------------------------------------------------------------- times

/** Cloudflare's guess from the viewer's IP (ruling 9); UTC without one. */
function viewerZone(request: Request): string {
  const zone = (request as { cf?: { timezone?: unknown } }).cf?.timezone;
  return typeof zone === 'string' && zone !== '' ? zone : 'UTC';
}

function formatter(timeZone: string): Intl.DateTimeFormat {
  const options: Intl.DateTimeFormatOptions = {
    weekday: 'short',
    hour: 'numeric',
    minute: '2-digit',
    hour12: true,
  };
  try {
    return new Intl.DateTimeFormat('en-US', { ...options, timeZone });
  } catch {
    return new Intl.DateTimeFormat('en-US', { ...options, timeZone: 'UTC' });
  }
}

/** `{time: '8:55', meridiem: 'AM', day: 'Sat'}` in the viewer's zone. */
export function formatWhen(
  iso: string,
  timeZone: string,
): { time: string; meridiem: string; day: string } {
  const parts = formatter(timeZone).formatToParts(new Date(iso));
  const part = (type: Intl.DateTimeFormatPartTypes) =>
    parts.find((p) => p.type === type)?.value ?? '';
  return {
    time: `${part('hour')}:${part('minute')}`,
    meridiem: part('dayPeriod').toUpperCase(),
    day: part('weekday'),
  };
}

const timed = (iso: string | null): iso is string => iso !== null && !Number.isNaN(Date.parse(iso));

// ------------------------------------------------------------------- copy

const versus = (match: PublicMatch) => `${match.teams.home.name} vs ${match.teams.away.name}`;
const where = (match: PublicMatch) => [match.court, match.tournament].filter(Boolean).join(' · ');

function statusText(state: PublicTeamState): string {
  if (!state.live) return 'Not live right now';
  const tournament = state.onAir?.tournament;
  return tournament ? `Live now · ${tournament}` : 'Live now';
}

function description({ team, state, zone }: View): string {
  if (state.live) return `Live now: ${state.onAir ? versus(state.onAir) : team.name}`;
  const next = state.upcoming[0];
  if (!next) return `Watch ${team.name}'s matches live.`;
  if (!timed(next.scheduledAt)) return `Next: ${versus(next)}`;
  const when = formatWhen(next.scheduledAt, zone);
  return `Next: ${versus(next)} · ${when.day} ${when.time} ${when.meridiem}`;
}

/** Team colors are validated hex; anything else gets the app's blue. */
const color = (value: string) => (/^#[0-9a-fA-F]{6}$/.test(value) ? value : '#2563eb');

// ------------------------------------------------------------------ markup

const SHARE_ICON = raw(
  '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3v12"/><path d="M8 7l4-4 4 4"/><path d="M5 12v7a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-7"/></svg>',
);

/** Not live: the team's glow over a faint net, and the next match. */
function offCard({ team, state, zone }: View): Fragment {
  const next = state.upcoming[0];
  let detail: Fragment;
  if (next) {
    const when = timed(next.scheduledAt) ? formatWhen(next.scheduledAt, zone) : null;
    const label = ['Next', when && `${when.day} ${when.time} ${when.meridiem}`, next.court]
      .filter(Boolean)
      .join(' · ');
    detail = html`<div class="next"><small>${label}</small><b>${versus(next)}</b></div>`;
  } else {
    detail = html`<p>${team.name}'s next stream will play here</p>`;
  }
  return html`<div class="off">
    <div class="net"></div>
    <div class="state">Not live<br />right now</div>
    ${detail}
  </div>`;
}

/** The stage: the off-air card, or the poster until team.js builds the player. */
function stage(view: View): Fragment {
  const { state } = view;
  return html`<div
    class="stage"
    id="stage"
    data-live="${String(state.live)}"
    data-youtube="${state.live ? (state.youtubeVideoId ?? '') : ''}"
    data-hls="${state.live ? (state.hlsUrl ?? '') : ''}"
    data-poster="${state.live ? (state.posterUrl ?? '') : ''}"
  >
    ${
      state.live
        ? state.posterUrl
          ? html`<img class="poster" src="${state.posterUrl}" alt="" />`
          : ''
        : offCard(view)
    }
  </div>`;
}

const side = (team: PublicMatch['teams']['home'], away = false) =>
  html`<div class="side${away ? ' away' : ''}">
    <span class="chip" style="background:${color(team.color)}"></span
    ><span class="name">${team.name}</span>
  </div>`;

/** On court now: the matchup, court, tournament and start. Never the score (ruling 3). */
function onCourt(match: PublicMatch, zone: string): Fragment {
  const started = timed(match.startedAt) ? formatWhen(match.startedAt, zone) : null;
  const meta = [
    match.court ? html`<span><b>${match.court}</b></span>` : '',
    match.tournament ? html`<span>${match.tournament}</span>` : '',
    started ? html`<span>Started ${started.time} ${started.meridiem}</span>` : '',
  ];
  const hasMeta = Boolean(match.court || match.tournament || started);
  return html`<section>
    <h2>On court now</h2>
    <div class="card">
      <div class="match">
        ${side(match.teams.home)}<span class="vs">VS</span>${side(match.teams.away, true)}
      </div>
      ${hasMeta ? html`<div class="meta">${meta}</div>` : ''}
    </div>
  </section>`;
}

/** A schedule row. Untimed: the first row is "Next", the rest "Later". */
function row(match: PublicMatch, zone: string, first: boolean, tinted: boolean): Fragment {
  const when = timed(match.scheduledAt) ? formatWhen(match.scheduledAt, zone) : null;
  const place = where(match);
  return html`<li${tinted ? raw(' class="next"') : ''}>
    <div class="when">
      ${
        when
          ? html`${when.time}<small>${when.meridiem} · ${when.day.toUpperCase()}</small>`
          : html`${first ? 'Next' : 'Later'}<small>No time</small>`
      }
    </div>
    <div>
      <div class="vsline">${versus(match)}</div>
      ${place ? html`<div class="where">${place}</div>` : ''}
    </div>
  </li>`;
}

/** Live: on court now and up next. Off: the schedule, the next match tinted. */
function below({ state, zone }: View): Fragment {
  const list = state.upcoming.map((match, i) => row(match, zone, i === 0, !state.live && i === 0));
  if (state.live)
    return html`${state.onAir ? onCourt(state.onAir, zone) : ''}${
      list.length
        ? html`<section>
            <h2>Up next</h2>
            <div class="card">
              <ol class="list">
                ${list}
              </ol>
            </div>
          </section>`
        : ''
    }`;
  return html`<section>
    <h2>Schedule</h2>
    <div class="card">
      ${
        list.length
          ? html`<ol class="list">
              ${list}
            </ol>`
          : html`<p class="empty">No matches scheduled yet.</p>`
      }
    </div>
  </section>`;
}

function head(title: string): Fragment {
  return html`${HEAD}
    <meta name="robots" content="noindex, nofollow" />
    <title>${title}</title>
    <style>
      ${raw(TOKENS)}${STYLE}
    </style>`;
}

function teamPage(c: Context<AppEnv>, view: View): Fragment {
  const { team, state } = view;
  const url = `${c.env.PUBLIC_URL}/${team.slug}`;
  const title = `${team.name} · Volleyball on Scorebug Live`;
  const summary = description(view);
  const image = (state.live && state.posterUrl) || `${c.env.PUBLIC_URL}/media/og-team.png`;
  return html`<!doctype html>
    <html lang="en">
      <head>
        ${head(title)}
        <meta name="description" content="${summary}" />
        <link rel="canonical" href="${url}" />
        <meta property="og:type" content="website" />
        <meta property="og:site_name" content="Scorebug Live" />
        <meta property="og:title" content="${title}" />
        <meta property="og:description" content="${summary}" />
        <meta property="og:image" content="${image}" />
        <meta property="og:url" content="${url}" />
        <meta name="twitter:card" content="summary_large_image" />
      </head>
      <body>
        <div class="page${state.live ? ' live' : ''}" id="page" style="--team:${color(team.color)}">
          <header class="top">
            <div class="crest">${team.shortName}</div>
            <div class="who">
              <h1>${team.name}</h1>
              <div class="sub">
                <span class="dot"></span><span id="status">${statusText(state)}</span>
              </div>
            </div>
            <button class="share" id="share" type="button" aria-label="Share">
              ${SHARE_ICON}<span>Share</span>
            </button>
          </header>
          ${stage(view)}
          <p class="alt" id="alt" hidden>
            <button type="button">Not playing? Use the Scorebug player</button>
          </p>
          <div id="below">${below(view)}</div>
          <p class="hint">
            This page plays the stream on its own when it starts. No need to reload.
          </p>
          <p class="toast" id="toast" role="status" hidden></p>
          <footer>
            <a href="/"
              ><img src="/icon-192.png" alt="" width="22" height="22" />Streamed with Scorebug
              Live</a
            >
            <a href="/support/report/${team.slug}">Report a concern</a>
          </footer>
        </div>
        <script src="/team.js" defer></script>
      </body>
    </html>`;
}

/** The stage alone, filling the app's web view. */
function playerPage(view: View): Fragment {
  return html`<!doctype html>
    <html lang="en">
      <head>
        ${head(`${view.team.name} · Scorebug Live`)}
      </head>
      <body class="player">
        <div
          class="page${view.state.live ? ' live' : ''}"
          id="page"
          style="--team:${color(view.team.color)}"
        >
          ${stage(view)}
        </div>
        <script src="/team.js" defer></script>
      </body>
    </html>`;
}

// The approved design: mobile first, dark, the team's color as --team.
const STYLE = raw(`
  body { line-height: 1.45; }
  .page { max-width: 880px; margin: 0 auto; padding: 0 0 40px; }
  .top { display: flex; align-items: center; gap: 14px;
    padding: max(14px, env(safe-area-inset-top)) 16px 14px; }
  .crest { flex: none; width: 44px; height: 44px; border-radius: 12px; background: var(--team);
    display: grid; place-items: center; font: 700 18px/1 var(--display); letter-spacing: 0.04em;
    color: #fff; box-shadow: inset 0 0 0 1px rgb(255 255 255 / 0.12); }
  .who { min-width: 0; flex: 1; }
  .who h1 { margin: 0; font: 700 30px/0.95 var(--display); text-transform: uppercase;
    letter-spacing: 0.02em; overflow-wrap: anywhere; display: -webkit-box; -webkit-line-clamp: 2;
    -webkit-box-orient: vertical; overflow: hidden; }
  .who .sub { margin-top: 3px; font-size: 14px; color: var(--secondary); display: flex;
    align-items: center; gap: 8px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--secondary); }
  .live .dot { background: var(--live); animation: pulse 1.6s ease-in-out infinite; }
  .live .sub { color: var(--text); }
  @keyframes pulse { 50% { opacity: 0.35; } }
  .share { flex: none; display: inline-flex; align-items: center; gap: 6px; height: 40px;
    padding: 0 14px; border-radius: 20px; border: 1px solid var(--line); background: var(--raised);
    color: var(--text); font: 600 15px/1 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    cursor: pointer; }
  .share svg { width: 18px; height: 18px; }
  @media (max-width: 420px) {
    .share span { display: none; }
    .share { width: 40px; padding: 0; justify-content: center; }
    .share.copied { width: auto; padding: 0 14px; }
    .share.copied span { display: inline; }
    .share.copied svg { display: none; }
  }
  .stage { position: relative; aspect-ratio: 16 / 9; background: #000; overflow: hidden; }
  @media (min-width: 720px) { .stage { border-radius: 18px; margin: 0 16px; }
    .page { padding-top: 12px; } }
  .stage video, .stage iframe, .stage .poster { position: absolute; inset: 0; width: 100%;
    height: 100%; border: 0; }
  .stage .poster { object-fit: cover; }
  .off { position: absolute; inset: 0; display: flex; flex-direction: column; justify-content: flex-end;
    padding: 22px 20px; background:
      radial-gradient(120% 90% at 85% 0%, color-mix(in srgb, var(--team) 55%, transparent) 0%, transparent 60%),
      radial-gradient(90% 80% at 0% 100%, color-mix(in srgb, var(--team) 22%, transparent) 0%, transparent 70%),
      var(--surface); }
  .off .net { position: absolute; inset: 0; opacity: 0.08;
    background-image: linear-gradient(var(--text) 1px, transparent 1px),
      linear-gradient(90deg, var(--text) 1px, transparent 1px);
    background-size: 22px 22px; mask-image: linear-gradient(180deg, #000 0%, transparent 55%); }
  .off .state { position: relative; font: 700 clamp(34px, 9vw, 58px)/0.95 var(--display);
    text-transform: uppercase; }
  .off .next { position: relative; margin-top: 14px; display: inline-flex; flex-direction: column; gap: 4px; }
  .off .next small { font: 600 12px/1 -apple-system, system-ui, sans-serif; letter-spacing: 0.08em;
    text-transform: uppercase; color: var(--muted); }
  .off .next b { font: 700 24px/1 var(--display); text-transform: uppercase; letter-spacing: 0.02em; }
  .off p { position: relative; margin: 8px 0 0; color: var(--muted); font-size: 15px; max-width: 30em; }
  .off.cant { justify-content: center; align-items: center; text-align: center; }
  .stage .poster + .off.cant { background: rgb(11 13 16 / 0.72); }
  .off.cant p { margin: 0; color: var(--text); font: 700 clamp(20px, 4.5vw, 30px)/1.1 var(--display);
    text-transform: uppercase; letter-spacing: 0.02em; max-width: 20em; }
  .toast { position: fixed; left: 50%; bottom: max(16px, env(safe-area-inset-bottom)); z-index: 10;
    transform: translateX(-50%); width: max-content; max-width: calc(100% - 32px); margin: 0;
    padding: 12px 16px; border-radius: 14px; border: 1px solid var(--line); background: var(--raised);
    color: var(--text); font-size: 15px; overflow-wrap: anywhere;
    box-shadow: 0 8px 24px rgb(0 0 0 / 0.45); }
  .toast[hidden] { display: none; }
  .toast b { font-weight: 600; user-select: all; -webkit-user-select: all; }
  .alt { margin: 10px 16px 0; text-align: right; font-size: 13px; }
  .alt button { padding: 0; border: 0; background: none; color: var(--secondary); font: inherit;
    text-decoration: underline; text-underline-offset: 2px; cursor: pointer; }
  section { padding: 0 16px; margin-top: 26px; }
  h2 { margin: 0 0 10px; font: 600 13px/1 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    letter-spacing: 0.08em; text-transform: uppercase; color: var(--secondary); }
  .card { background: var(--surface); border: 1px solid var(--line); border-radius: 16px; }
  .match { display: grid; grid-template-columns: 1fr auto 1fr; align-items: center; gap: 10px;
    padding: 18px 16px 14px; }
  .side { display: flex; align-items: center; gap: 10px; min-width: 0; }
  .side.away { flex-direction: row-reverse; text-align: right; }
  .chip { flex: none; width: 10px; height: 36px; border-radius: 4px; }
  .name { min-width: 0; font: 700 28px/1 var(--display); text-transform: uppercase;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .vs { font: 700 16px/1 var(--display); color: var(--secondary); letter-spacing: 0.08em; }
  .meta { padding: 10px 16px 14px; border-top: 1px solid var(--line); color: var(--secondary);
    font-size: 14px; display: flex; flex-wrap: wrap; gap: 4px 14px; }
  .meta b { color: var(--text); font-weight: 600; }
  ol.list { list-style: none; margin: 0; padding: 0; }
  ol.list li { display: grid; grid-template-columns: 74px 1fr; gap: 12px; align-items: baseline;
    padding: 14px 16px; border-top: 1px solid var(--line); }
  ol.list li:first-child { border-top: 0; border-radius: 15px 15px 0 0; }
  .when { font: 700 21px/1 var(--display); }
  .when small { display: block; margin-top: 4px;
    font: 500 12px/1 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    color: var(--secondary); letter-spacing: 0.04em; text-transform: uppercase; }
  .vsline { font-weight: 600; font-size: 17px; }
  .where { color: var(--secondary); font-size: 14px; margin-top: 2px; }
  li.next { background: linear-gradient(90deg, color-mix(in srgb, var(--team) 16%, transparent), transparent 70%); }
  .empty { margin: 0; padding: 18px 16px; color: var(--muted); }
  .hint { margin: 18px 16px 0; color: var(--secondary); font-size: 14px; text-align: center; }
  .live .hint { display: none; }
  footer { margin-top: 36px; padding: 0 16px; display: flex; align-items: center;
    justify-content: center; gap: 8px; color: var(--secondary); font-size: 14px; }
  footer a { color: var(--muted); text-decoration: none; display: inline-flex; align-items: center; gap: 8px; }
  footer img { width: 22px; height: 22px; border-radius: 6px; }
  body.player { min-height: 100vh; display: grid; place-items: center; background: #000; }
  body.player .page { width: 100%; max-width: none; padding: 0; }
  body.player .stage { width: min(100vw, calc(100vh * 16 / 9)); margin: 0 auto; border-radius: 0; }
`);
