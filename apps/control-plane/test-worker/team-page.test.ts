import { env } from 'cloudflare:test';
import { beforeEach, describe, expect, it } from 'vitest';
import fixture from '../../../packages/protocol/fixtures/match-v1.json';
import { teamInputName } from '../src/worker/stream.js';
import { resetFakes, type Fakes } from './fake-media.js';
import { harness, liveReadyTeam, type Harness } from './helpers.js';

type Json = Record<string, any>;
type Owner = { token: string; teamId: string; slug: string };
let h: Harness;
let fakes: Fakes;
beforeEach(() => {
  h = harness();
  fakes = resetFakes();
});

const WORKER_AUTH = 'Bearer outbound-intercept-only-not-a-secret';
const body = async (response: Response) => (await response.json()) as Json;
/** The page's visible text, tags dropped. */
const text = (markup: string) =>
  markup
    .replace(/<[^>]+>/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
/** The markup of the section whose heading is `heading`. */
const section = (markup: string, heading: string) =>
  markup.match(new RegExp(`<section>\\s*<h2>${heading}</h2>[\\s\\S]*?</section>`))?.[0] ?? '';

async function eagles(email = 'coach@example.com'): Promise<Owner> {
  const owner = await h.signIn(email);
  const created = await h.json(
    '/v1/teams',
    { name: 'Eagles 14 Black', shortName: 'EGL', color: '#1d4ed8' },
    { headers: h.auth(owner.token) },
  );
  expect(created.status).toBe(201);
  const { team } = await body(created);
  return { token: owner.token, teamId: team.id, slug: team.slug };
}

async function slugOf(token: string, teamId: string): Promise<string> {
  return (await body(await h.call(`/v1/teams/${teamId}`, { headers: h.auth(token) }))).team.slug;
}

const LA = { cf: { timezone: 'America/Los_Angeles' } } as RequestInit;
const page = (path: string, init: RequestInit = {}) => h.call(path, init);
async function now(slug: string): Promise<Json> {
  const response = await h.call(`/${slug}/now`);
  expect(response.status).toBe(200);
  expect(response.headers.get('content-type')).toMatch(/^application\/json/);
  expect(response.headers.get('cache-control')).toBe('no-store');
  expect(response.headers.get('x-content-type-options')).toBe('nosniff');
  expect(response.headers.get('x-robots-tag')).toBe('noindex, nofollow');
  return body(response);
}

// ------------------------------------------------------------------ matches

type Seat = { session: string; credential: Json; snapshot: Json };
let commands = 0;
async function command(seat: Seat, operation: Json): Promise<void> {
  const response = await h.json(
    `/v1/matches/${seat.snapshot.id}/commands`,
    {
      commandId: `command-${++commands}`,
      gameId: seat.snapshot.id,
      deviceId: seat.credential.deviceId,
      expectedRevision: seat.snapshot.revision,
      scorerEpoch: seat.snapshot.scorer.epoch,
      issuedAt: new Date().toISOString(),
      operation,
    },
    { headers: { ...h.auth(seat.credential.token), 'x-scorebug-session': seat.session } },
  );
  const outcome = await body(response);
  expect(outcome.accepted).toBe(true);
  seat.snapshot = outcome.snapshot;
}

const side = (name: string, color: string) => ({ name, shortName: name.slice(0, 3), color });
async function match(
  owner: Owner,
  id: string,
  opts: { home?: string; away?: string; scheduledAt?: string | null } = {},
): Promise<Seat> {
  const created = await h.json(
    `/v1/teams/${owner.teamId}/matches`,
    {
      ...fixture.creation,
      id,
      deviceId: 'score-phone',
      start: false,
      teams: {
        home: side(opts.home ?? 'Eagles', '#1d4ed8'),
        away: side(opts.away ?? 'Hawks', '#b91c1c'),
      },
      scheduledAt: opts.scheduledAt === undefined ? '2026-12-12T16:55:00Z' : opts.scheduledAt,
      court: 'Court 3',
      tournament: 'Winter Classic',
    },
    { headers: h.auth(owner.token) },
  );
  expect(created.status).toBe(201);
  return { ...((await body(created)) as Seat), session: owner.token };
}

// ------------------------------------------------------------------- stream

async function goLive(owner: { token: string; teamId: string }) {
  const started = await h.call(`/v1/teams/${owner.teamId}/stream/start`, {
    method: 'POST',
    headers: { ...h.auth(owner.token), 'content-type': 'application/json' },
    body: '{}',
  });
  expect(started.status).toBe(200);
  const { stream } = await body(started);
  const status = await env.TEAM.getByName(owner.teamId).workerApi(
    'POST',
    '/v1/worker/status',
    WORKER_AUTH,
    JSON.stringify({ streamId: stream.id, output: 'live', camera: 'absent', frames: 1 }),
  );
  expect(status.status).toBe(204);
}
async function endStream(owner: { token: string; teamId: string }) {
  const ended = await h.call(`/v1/teams/${owner.teamId}/stream/end`, {
    method: 'POST',
    headers: { ...h.auth(owner.token), 'content-type': 'application/json' },
    body: '{}',
  });
  expect(ended.status).toBe(200);
}
const viewBase = (teamId: string) => {
  const uid = [...fakes.stream.inputs].find(
    ([, input]) => input.name === teamInputName(teamId, 'view'),
  )?.[0];
  return `https://customer-x.cloudflarestream.example/${uid}`;
};

// --------------------------------------------------------------------- tests

describe('off air', () => {
  it('serves the team page: name, not live, the next match, noindex', async () => {
    const owner = await eagles();
    await match(owner, 'first', { away: 'Hawks' });
    await match(owner, 'later', { away: 'Storm', scheduledAt: '2026-12-12T18:10:00Z' });
    const response = await page(`/${owner.slug}`);
    expect(response.status).toBe(200);
    expect(response.headers.get('content-type')).toMatch(/^text\/html/);
    expect(response.headers.get('x-robots-tag')).toBe('noindex, nofollow');
    expect(response.headers.get('cache-control')).toBe('no-store');
    expect(response.headers.get('referrer-policy')).toBe('strict-origin-when-cross-origin');
    expect(response.headers.get('x-content-type-options')).toBe('nosniff');
    const csp = response.headers.get('content-security-policy')!;
    expect(csp).toContain('frame-src https://www.youtube-nocookie.com');
    expect(csp).toContain("frame-ancestors 'none'");
    const markup = await response.text();
    expect(markup).toContain('Eagles 14 Black');
    expect(text(markup)).toMatch(/not live right now/i);
    expect(text(markup)).toContain('Eagles vs Hawks');
    expect(markup).toContain('<meta name="robots" content="noindex, nofollow"');
    expect(markup).toMatch(
      /<meta property="og:image" content="https:\/\/scorebug\.live\/media\/og-team\.png"/,
    );
    expect(markup).toContain(`<link rel="canonical" href="https://scorebug.live/${owner.slug}"`);
    expect(markup).toContain('content="Eagles 14 Black · Volleyball on Scorebug Live"');
    expect(markup).not.toContain('.m3u8');
    expect(markup).toContain('data-live="false"');
    expect(markup).toContain('<script src="/team.js" defer></script>');
    // The schedule, the next match tinted, and the hint.
    expect(section(markup, 'Schedule')).toContain('<li class="next">');
    expect(text(section(markup, 'Schedule'))).toContain('Eagles vs Storm');
    expect(markup).toContain('No need to reload.');
  });

  it('renders times in the viewer’s time zone', async () => {
    const owner = await eagles();
    await match(owner, 'first');
    const markup = await (await page(`/${owner.slug}`, LA)).text();
    expect(markup).toContain('8:55<small>AM · SAT</small>');
    expect(text(markup)).toMatch(/Next · Sat 8:55 AM · Court 3/);
    expect(markup).toContain('content="Next: Eagles vs Hawks · Sat 8:55 AM"');
    // UTC without a zone.
    expect(await (await page(`/${owner.slug}`)).text()).toContain('4:55<small>PM · SAT</small>');
  });

  it('the first untimed match says Next, later ones Later, both No time', async () => {
    const owner = await eagles();
    await match(owner, 'tbd', { away: 'Bracket TBD', scheduledAt: null });
    await match(owner, 'tbd-2', { away: 'Bracket Final', scheduledAt: null });
    const markup = await (await page(`/${owner.slug}`)).text();
    const rows = section(markup, 'Schedule').match(/<li[\s\S]*?<\/li>/g)!;
    expect(rows).toHaveLength(2);
    expect(rows[0]).toContain('Next<small>No time</small>');
    expect(text(rows[0]!)).toContain('Eagles vs Bracket TBD');
    expect(rows[1]).toContain('Later<small>No time</small>');
    expect(text(rows[1]!)).toContain('Eagles vs Bracket Final');
    expect(text(markup)).toMatch(/Next · Court 3 Eagles vs Bracket TBD/);
  });

  it('a match being scored is never listed as next', async () => {
    const owner = await eagles();
    const scoring = await match(owner, 'scoring', { away: 'Playing' });
    await match(owner, 'later', { away: 'Storm', scheduledAt: '2026-12-12T18:10:00Z' });
    await command(scoring, { type: 'start_match' });
    const state = await now(owner.slug);
    expect(state.live).toBe(false);
    expect(state.below).not.toContain('Playing');
    expect(state.stage).not.toContain('Playing');
    expect(text(state.stage)).toContain('Eagles vs Storm');
  });

  it('escapes team and opponent names', async () => {
    const evil = '<img src=x onerror=alert(1)>';
    const owner = await h.signIn('evil@example.com');
    const created = await h.json('/v1/teams', { name: evil }, { headers: h.auth(owner.token) });
    expect(created.status).toBe(201);
    const { team } = await body(created);
    const evilOwner = { token: owner.token, teamId: team.id, slug: team.slug };
    const markup = await (await page(`/${team.slug}`)).text();
    expect(markup).not.toContain('<img src=x');
    expect(markup).toContain('&lt;img src=x onerror=alert(1)&gt;');
    await match(evilOwner, 'evil', { away: evil });
    const state = await now(team.slug);
    for (const fragment of [state.stage, state.below, await (await page(`/${team.slug}`)).text()]) {
      expect(fragment).not.toContain('<img src=x');
      expect(fragment).toContain('&lt;img src=x onerror=alert(1)&gt;');
    }
  });

  it('with nothing scheduled it says so', async () => {
    const owner = await eagles();
    const markup = await (await page(`/${owner.slug}`)).text();
    expect(text(markup)).toContain('No matches scheduled yet.');
    expect(text(markup)).toContain("Eagles 14 Black's next stream will play here");
    expect(markup).toContain('content="Watch Eagles 14 Black&#39;s matches live."');
    const state = await now(owner.slug);
    expect(state).toMatchObject({ live: false, player: null, status: 'Not live right now' });
  });
});

describe('live', () => {
  it('without YouTube plays the view input; the page switches back at end', async () => {
    const owner = await eagles();
    await match(owner, 'first');
    await goLive(owner);
    const base = viewBase(owner.teamId);
    let state = await now(owner.slug);
    expect(state).toMatchObject({
      live: true,
      player: {
        youtube: null,
        hls: `${base}/manifest/video.m3u8`,
        poster: `${base}/thumbnails/thumbnail.jpg?height=720`,
      },
      status: 'Live now',
      stage: null,
    });
    expect(state.below).not.toContain('On court now');
    expect(state.below).toContain('Up next');

    const markup = await (await page(`/${owner.slug}`)).text();
    expect(markup).toContain(
      `<meta property="og:image" content="${base}/thumbnails/thumbnail.jpg?height=720"`,
    );
    expect(markup).toContain('data-live="true"');
    expect(markup).toContain(`data-hls="${base}/manifest/video.m3u8"`);
    expect(markup).toContain('class="page live"');

    await endStream(owner);
    state = await now(owner.slug);
    expect(state).toMatchObject({ live: false, player: null, status: 'Not live right now' });
    expect(state.stage).toMatch(/NOT LIVE/i);
    expect(state.below).toContain('Schedule');
  });

  it('with YouTube embeds the broadcast', async () => {
    const owner = await liveReadyTeam(h);
    await goLive(owner);
    const [broadcast] = [...fakes.youtube.broadcasts.values()];
    const state = await now(await slugOf(owner.token, owner.teamId));
    expect(state.live).toBe(true);
    expect(state.player.youtube).toBe(broadcast!.id);
    expect(state.player.hls).toMatch(/\/manifest\/video\.m3u8$/);
  });

  it('shows the match on court without its score, and the rest up next', async () => {
    const owner = await eagles();
    const onCourt = await match(owner, 'on-court', { away: 'Hawks' });
    await match(owner, 'after', { away: 'Storm', scheduledAt: '2026-12-12T18:10:00Z' });
    await goLive(owner);
    await command(onCourt, { type: 'start_match' });
    for (let i = 0; i < 3; i++) await command(onCourt, { type: 'award_point', side: 'home' });

    const state = await now(owner.slug);
    expect(state.status).toBe('Live now · Winter Classic');
    const card = section(state.below, 'On court now');
    expect(text(card)).toContain('Eagles VS Hawks');
    expect(text(card)).toMatch(/Court 3 Winter Classic Started \d{1,2}:\d{2} [AP]M/);
    expect(card).not.toContain('>3<');
    expect(card).not.toMatch(/class="[^"]*score/);
    const next = section(state.below, 'Up next');
    expect(text(next)).toContain('Eagles vs Storm');
    expect(next).not.toContain('Hawks');

    const markup = await (await page(`/${owner.slug}`)).text();
    expect(markup).toContain('content="Live now: Eagles vs Hawks"');
    expect(section(markup, 'On court now')).not.toContain('>3<');
  });

  it('lists at most 10 upcoming matches, none ended or on air', async () => {
    const owner = await eagles();
    const ended = await match(owner, 'ended', { away: 'Gone' });
    await command(ended, { type: 'start_match' });
    await command(ended, { type: 'end_match', reason: 'Done' });
    const onAir = await match(owner, 'on-air', { away: 'Playing' });
    for (let i = 0; i < 12; i++)
      await match(owner, `m${i}`, {
        away: `Team ${String(i).padStart(2, '0')}`,
        scheduledAt: `2026-12-12T${String(17 + Math.floor(i / 2)).padStart(2, '0')}:${i % 2 ? '30' : '00'}:00Z`,
      });
    await goLive(owner);
    await command(onAir, { type: 'start_match' });
    const next = section((await now(owner.slug)).below, 'Up next');
    expect(next.match(/<li[ >]/g)).toHaveLength(10);
    expect(next).not.toContain('Gone');
    expect(next).not.toContain('Playing');
    expect(next).toContain('Team 00');
    expect(next).toContain('Team 09');
    expect(next).not.toContain('Team 10');
  });
});

describe('links', () => {
  it('an old slug redirects to the current one', async () => {
    const owner = await eagles();
    const changed = await h.call(`/v1/teams/${owner.teamId}`, {
      method: 'PATCH',
      headers: { ...h.auth(owner.token), 'content-type': 'application/json' },
      body: JSON.stringify({ slug: 'eagles-black' }),
    });
    expect(changed.status).toBe(200);
    for (const suffix of ['', '/now', '/player']) {
      const response = await page(`/${owner.slug}${suffix}`);
      expect(response.status).toBe(301);
      expect(response.headers.get('location')).toBe(`/eagles-black${suffix}`);
    }
    const tagged = await page(`/${owner.slug}?from=text`);
    expect(tagged.headers.get('location')).toBe('/eagles-black?from=text');
    expect((await page('/eagles-black')).status).toBe(200);
  });

  it('an uppercase slug redirects to lowercase', async () => {
    const owner = await eagles();
    const upper = owner.slug.replace(/^eagles/, 'Eagles');
    for (const suffix of ['', '/now']) {
      const response = await page(`/${upper}${suffix}`);
      expect(response.status).toBe(301);
      expect(response.headers.get('location')).toBe(`/${owner.slug}${suffix}`);
    }
    const tagged = await page(`/${upper}?from=text&x=1`);
    expect(tagged.status).toBe(301);
    expect(tagged.headers.get('location')).toBe(`/${owner.slug}?from=text&x=1`);
  });

  it('an unknown slug is a noindex 404 page', async () => {
    const response = await page('/no-such-team-k3f9x');
    expect(response.status).toBe(404);
    expect(response.headers.get('content-type')).toMatch(/^text\/html/);
    expect(response.headers.get('x-robots-tag')).toBe('noindex, nofollow');
    const markup = await response.text();
    expect(markup).toContain('<meta name="robots" content="noindex, nofollow"');
    expect(text(markup)).toContain("This team link doesn't work. Ask the team for a new one.");
    expect(markup).toContain('href="/"');
    const json = await page('/no-such-team-k3f9x/now');
    expect(json.status).toBe(404);
    expect(await body(json)).toEqual({ error: 'not_found' });
  });

  it('leaves the site, the API and other paths alone', async () => {
    const support = await page('/support');
    expect(support.status).toBe(200);
    expect(await support.text()).toContain('Support');
    const me = await page('/v1/me');
    expect(me.status).toBe(401);
    expect(me.headers.get('content-type')).toMatch(/^application\/json/);
    const nested = await page('/abc/def/ghi');
    expect(nested.status).toBe(404);
    expect(await body(nested)).toEqual({ error: 'not_found' });
    expect((await page('/ab')).headers.get('content-type')).toMatch(/^application\/json/);
  });
});

describe('player page', () => {
  it('is the stage alone, embeddable by the app', async () => {
    const owner = await eagles();
    const response = await page(`/${owner.slug}/player`);
    expect(response.status).toBe(200);
    expect(response.headers.get('x-robots-tag')).toBe('noindex, nofollow');
    const csp = response.headers.get('content-security-policy')!;
    expect(csp).toContain('frame-src https://www.youtube-nocookie.com');
    expect(csp).not.toContain('frame-ancestors');
    const markup = await response.text();
    expect(markup).toMatch(/<div\s+class="stage"\s+id="stage"[^>]*\sdata-live="false"/);
    expect(markup).not.toContain('id="below"');
    expect(markup).toContain('<script src="/team.js" defer></script>');
  });
});
