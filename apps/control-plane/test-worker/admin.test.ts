import { resetFakes } from './fake-media.js';
import { afterEach, beforeEach, expect, it } from 'vitest';
import { setAlertMailerForTests } from '../src/worker/alerts.js';
import { count, formOrigin, harness, ownerWithTeam, type Harness } from './helpers.js';

let h: Harness;
beforeEach(() => {
  h = harness();
});
afterEach(() => setAlertMailerForTests(undefined));

const cookieValue = (setCookie: string, name: string) =>
  setCookie.match(new RegExp(`${name}=([^;]*)`))?.[1] ?? '';

/** GET /admin → Google → callback, as a browser carrying the verifier cookie. */
async function adminSignIn(email: string, opts: { dropVerifier?: boolean } = {}) {
  const page = await h.call('/admin');
  expect(page.status).toBe(302);
  const start = new URL(page.headers.get('location')!, 'https://scorebug.live');
  expect(start.pathname).toBe('/v1/auth/google/start');
  expect(start.searchParams.get('purpose')).toBe('admin');
  const verifier = cookieValue(page.headers.get('set-cookie') ?? '', 'sb_admin_verifier');
  expect(verifier).not.toBe('');
  const google = await h.call(`${start.pathname}${start.search}`);
  const state = new URL(google.headers.get('location')!).searchParams.get('state')!;
  const code = h.google.grant({ email });
  return h.call(`/v1/auth/google/callback?${new URLSearchParams({ code, state })}`, {
    headers: opts.dropVerifier ? {} : { cookie: `sb_admin_verifier=${verifier}` },
  });
}

async function adminCookie(email = 'admin@example.com') {
  const response = await adminSignIn(email);
  expect(response.status).toBe(200);
  return `sb_admin=${cookieValue(response.headers.get('set-cookie') ?? '', 'sb_admin')}`;
}

it('non-admin is refused', async () => {
  const response = await adminSignIn('someone@example.com');
  expect(response.status).toBe(403);
  expect(response.headers.get('set-cookie') ?? '').not.toContain('sb_admin=');
  expect((await h.call('/admin', { headers: { cookie: 'sb_admin=forged' } })).status).toBe(302);
  // An admin sign-in by anyone else stores nothing.
  expect(await count('people')).toBe(0);
});

it('admin sign-in needs the browser that started it', async () => {
  const response = await adminSignIn('admin@example.com', { dropVerifier: true });
  expect(response.status).toBe(403);
});

it('an app session token is not an admin cookie', async () => {
  await ownerWithTeam(h, 'admin@example.com');
  const { token } = await h.signIn('admin@example.com');
  expect((await h.call('/admin', { headers: { cookie: `sb_admin=${token}` } })).status).toBe(302);
});

it('admin sees every team, escaped', async () => {
  await ownerWithTeam(h, 'coach@example.com', 'Wildcats <b>');
  const cookie = await adminCookie();
  const page = await h.call('/admin', { headers: { cookie } });
  expect(page.status).toBe(200);
  expect(page.headers.get('content-type')).toContain('text/html');
  const html = await page.text();
  expect(html).toContain('<h1>Scorebug admin</h1>');
  expect(html).toContain('Teams (1)');
  expect(html).toContain('Wildcats &lt;b&gt;');
  expect(html).not.toContain('Wildcats <b>');
});

it('cookie is scoped to /admin', async () => {
  const response = await adminSignIn('admin@example.com');
  const setCookie = response.headers.get('set-cookie') ?? '';
  const admin = setCookie.split(/,(?=\s*sb_)/).find((c) => c.trim().startsWith('sb_admin='))!;
  expect(admin).toContain('Path=/admin');
  expect(admin).toContain('HttpOnly');
  expect(admin).toContain('Secure');
  expect(admin).toContain('SameSite=Strict');
  expect(admin).toContain('Max-Age=43200');
});

it('the page sends its security headers', async () => {
  const cookie = await adminCookie();
  const page = await h.call('/admin', { headers: { cookie } });
  expect(page.headers.get('content-security-policy')).toContain("default-src 'none'");
  expect(page.headers.get('cache-control')).toBe('no-store');
  expect(page.headers.get('referrer-policy')).toBe('same-origin');
});

it('an admin whose first sign-in was Apple still gets in with Google', async () => {
  const nonce = 'admin-nonce-0123456789';
  const apple = await h.json('/v1/auth/apple', {
    adultAcceptance: true,
    identityToken: await h.apple.token(nonce),
    nonce,
  });
  const { token } = (await apple.json()) as { token: string };
  await h.signIn('admin@example.com', { token });
  const cookie = await adminCookie();
  const page = await h.call('/admin', { headers: { cookie } });
  expect(page.status).toBe(200);
  expect(await page.text()).toContain('admin@example.com');
});

it('routes viewer reports to admins and can stop, suspend and resolve with same-origin confirmation', async () => {
  resetFakes();
  const owner = await ownerWithTeam(h);
  const { team } = (await (
    await h.call('/v1/teams/' + owner.teamId, { headers: h.auth(owner.token) })
  ).json()) as { team: { slug: string } };
  const report = '/support/report/' + team.slug;
  const form = await h.call(report);
  expect(form.status).toBe(200);
  const origin = formOrigin(form);
  const send = (origin: string) =>
    h.call(report, {
      method: 'POST',
      headers: { origin },
      body: new URLSearchParams({ reason: 'Child safety' }),
    });
  expect((await send('https://example.com')).status).toBe(403);
  expect((await send(origin)).status).toBe(200);
  expect(await count('safety_reports')).toBe(1);
  const cookie = await adminCookie();
  const page = await h.call('/admin', { headers: { cookie } });
  expect(await page.text()).toContain('Child safety');
  const change = (action: string, from = formOrigin(page), auth = cookie) =>
    h.call('/admin/moderate/' + owner.teamId, {
      method: 'POST',
      headers: { origin: from, cookie: auth },
      body: new URLSearchParams({ action, person: owner.personId }),
    });
  expect((await change('pause', 'https://example.com')).status).toBe(403);
  expect((await change('pause', origin, '')).status).toBe(403);
  const start = () =>
    h.json('/v1/teams/' + owner.teamId + '/stream/start', {}, { headers: h.auth(owner.token) });
  expect((await start()).ok).toBe(true);
  expect((await change('pause')).status).toBe(303);
  expect((await h.call('/' + team.slug)).status).toBe(404);
  expect((await start()).status).toBe(403);
  expect((await change('resume')).status).toBe(303);
  expect((await h.call('/' + team.slug)).status).toBe(200);
  expect((await change('suspend')).status).toBe(303);
  expect((await start()).status).toBe(403);
  expect((await change('restore')).status).toBe(303);
  expect((await change('resolve')).status).toBe(303);
  expect(await count('safety_reports')).toBe(0);
});

it('only an admin can send a test alert, which says what happened', async () => {
  const mails: string[] = [];
  setAlertMailerForTests(async (subject) => void mails.push(subject));
  const send = (cookie: string, origin: string) =>
    h.call('/admin/test-alert', { method: 'POST', headers: { origin, cookie } });
  const cookie = await adminCookie();
  const origin = formOrigin(await h.call('/admin', { headers: { cookie } }));
  expect((await send('', origin)).status).toBe(403);
  expect((await send(cookie, 'https://example.com')).status).toBe(403);
  expect(mails).toEqual([]);
  const sent = await send(cookie, origin);
  expect(sent.status).toBe(200);
  expect(await sent.text()).toContain('Result: sent');
  expect(mails).toEqual(['Scorebug: test alert']);
  setAlertMailerForTests(undefined);
  expect(await (await send(cookie, origin)).text()).toContain('Result: not_configured');
});
