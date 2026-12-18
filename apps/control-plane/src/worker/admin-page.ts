import { Hono, type Context } from 'hono';
import { deleteCookie, getCookie, setCookie } from 'hono/cookie';
import { html, raw } from 'hono/html';
import type { HtmlEscapedString } from 'hono/utils/html';
import { deliverAlert } from './alerts.js';
import { isAdmin, type AdminCallback } from './auth-routes.js';
import { isBillingEnforced, personEntitlement, resolveTeamPlan } from './billing.js';
import { ADMIN_DEVICE_NAME, type Person } from './directory.js';
import type { AppEnv } from './env.js';
import { randomToken, sha256Base64url } from './state.js';

const ADMIN_COOKIE = 'sb_admin';
const VERIFIER_COOKIE = 'sb_admin_verifier';
const CALLBACK_PATH = '/v1/auth/google/callback';
const ADMIN_MAX_AGE_S = 12 * 60 * 60;

const SECURITY_HEADERS = {
  'Content-Security-Policy':
    "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  'Cache-Control': 'no-store',
  // Not no-referrer: browsers then post this page's forms with `Origin: null`, which we refuse.
  'Referrer-Policy': 'same-origin',
  'X-Content-Type-Options': 'nosniff',
};

const STYLE = raw(`
  :root { color-scheme: light dark; --bg: #f6f7f9; --card: #fff; --ink: #14171c; --muted: #5d6673;
    --line: #dde1e6; }
  @media (prefers-color-scheme: dark) { :root { --bg: #0f1216; --card: #171b21; --ink: #e8ebef;
    --muted: #98a2b0; --line: #2a3039; } }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--ink);
    font: 15px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
  main { max-width: 860px; margin: 0 auto; padding: 32px 16px 64px; }
  h1 { font-size: 22px; margin: 0 0 4px; } h2 { font-size: 16px; margin: 0 0 12px; }
  p.lede { color: var(--muted); margin: 0 0 24px; }
  section { background: var(--card); border: 1px solid var(--line); border-radius: 12px;
    padding: 20px; margin-bottom: 20px; overflow-x: auto; }
  table { width: 100%; border-collapse: collapse; }
  th, td { text-align: left; padding: 8px 10px 8px 0; border-bottom: 1px solid var(--line);
    vertical-align: middle; }
  th { color: var(--muted); font-weight: 600; font-size: 13px; }
  tr:last-child td { border-bottom: 0; }
  .empty { color: var(--muted); }
`);

function page(title: string, body: HtmlEscapedString | Promise<HtmlEscapedString>) {
  return html`<!doctype html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>${title}</title>
        <style>
          ${STYLE}
        </style>
      </head>
      <body>
        <main>${body}</main>
      </body>
    </html>`;
}

const respond = (c: Context, status: 200 | 403, body: ReturnType<typeof page>) =>
  c.html(body, status, SECURITY_HEADERS);

const refused = (c: Context, message: string) =>
  respond(
    c,
    403,
    page(
      'Scorebug admin',
      html`<h1>Not available</h1>
        <p class="lede">${message}</p>`,
    ),
  );

/** The admin email a person signed in to Google with, if any. Not `person.email`: that is the
 * first email any sign-in brought, which may be an Apple one. */
async function adminEmail(c: Context<AppEnv>, person: Person): Promise<string | null> {
  const emails = await c.var.directory.identityEmails(person.id, 'google');
  return emails.find((email) => isAdmin(c.env, email)) ?? null;
}

async function adminPerson(c: Context<AppEnv>): Promise<{ person: Person; email: string } | null> {
  const token = getCookie(c, ADMIN_COOKIE) ?? '';
  const person = await c.var.directory.adminSessionPerson(token, ADMIN_MAX_AGE_S * 1000);
  const email = person ? await adminEmail(c, person) : null;
  return person && email ? { person, email } : null;
}

/**
 * The callback for purpose `admin`. The browser proves it started this sign-in with the
 * verifier cookie set by GET /admin. A same-origin page then moves on to /admin, because a
 * SameSite=Strict cookie set during Google's cross-site redirect would not ride a 302.
 */
export const adminCallback: AdminCallback = async (c, state, outcome) => {
  const verifier = getCookie(c, VERIFIER_COOKIE) ?? '';
  deleteCookie(c, VERIFIER_COOKIE, { path: CALLBACK_PATH, secure: true });
  if (!verifier || sha256Base64url(verifier) !== state.challenge)
    return refused(c, 'Start again from the admin page in this browser.');
  if (outcome.status !== 'ok' || !(await adminEmail(c, outcome.person)))
    return refused(c, 'This Google account is not a Scorebug admin.');
  const token = await c.var.directory.createSession(outcome.person.id, ADMIN_DEVICE_NAME);
  setCookie(c, ADMIN_COOKIE, token, {
    secure: true,
    httpOnly: true,
    sameSite: 'Strict',
    path: '/admin',
    maxAge: ADMIN_MAX_AGE_S,
  });
  return respond(
    c,
    200,
    page(
      'Scorebug admin',
      html`<meta http-equiv="refresh" content="0;url=/admin" />
        <p><a href="/admin">Continue to the admin page</a></p>`,
    ),
  );
};

/** Mounted at /admin: every team, for admins. Server-rendered, no client JS. */
export function adminRoutes() {
  const app = new Hono<AppEnv>();

  app.post('/moderate/:teamId', async (c) => {
    const admin = await adminPerson(c);
    if (!admin || c.req.header('origin') !== new URL(c.env.PUBLIC_URL).origin)
      return refused(c, 'Administrator access required.');
    const teamId = c.req.param('teamId');
    const dir = c.var.directory;
    const team = await dir.team(teamId);
    if (!team) return c.notFound();
    const { action, person } = await c.req.parseBody();
    const db = c.env.DB;
    if (action === 'resolve') {
      await db.prepare('DELETE FROM safety_reports WHERE team_id=?').bind(teamId).run();
    } else if (action === 'pause' || action === 'resume') {
      if (action === 'resume') {
        // An orphaned team can resume after an adult member has confirmed their age.
        await db
          .prepare(
            `UPDATE memberships SET role='owner' WHERE team_id=?1 AND
          NOT EXISTS(SELECT 1 FROM memberships WHERE team_id=?1 AND role='owner') AND
          person_id=(SELECT m.person_id FROM memberships m JOIN people p ON m.person_id=p.id
          WHERE m.team_id=?1 AND p.age_band='adult' AND p.suspended_at IS NULL ORDER BY m.created_at,m.person_id LIMIT 1)`,
          )
          .bind(teamId)
          .run();
        if (
          !(await db
            .prepare(
              `SELECT 1 FROM memberships m JOIN people p ON m.person_id=p.id
          WHERE m.team_id=? AND m.role='owner' AND p.age_band='adult' AND p.suspended_at IS NULL`,
            )
            .bind(teamId)
            .first())
        )
          return refused(c, 'An eligible adult owner is required.');
      }
      await db
        .prepare('UPDATE teams SET paused_at=? WHERE id=?')
        .bind(action === 'pause' ? dir.now() : null, teamId)
        .run();
      if (action === 'pause') await c.env.TEAM.getByName(teamId).stopForReview(teamId);
    } else if (
      (action === 'suspend' || action === 'restore') &&
      typeof person === 'string' &&
      person !== admin.person.id &&
      (await dir.membership(teamId, person))
    ) {
      await db
        .prepare('UPDATE people SET suspended_at=? WHERE id=?')
        .bind(action === 'suspend' ? dir.now() : null, person)
        .run();
      if (action === 'suspend') await c.env.TEAM.getByName(teamId).stopForReview(teamId);
    } else if (action === 'comp') {
      await db
        .prepare('UPDATE teams SET comp_until=? WHERE id=?')
        .bind(dir.now() + 365 * 24 * 60 * 60 * 1000, teamId)
        .run();
    } else if (action === 'clear_comp') {
      await db.prepare('UPDATE teams SET comp_until=NULL WHERE id=?').bind(teamId).run();
    } else return refused(c, 'Invalid action.');
    return c.redirect('/admin', 303);
  });

  app.post('/people/:personId', async (c) => {
    const admin = await adminPerson(c);
    if (!admin || c.req.header('origin') !== new URL(c.env.PUBLIC_URL).origin)
      return refused(c, 'Administrator access required.');
    const personId = c.req.param('personId');
    const dir = c.var.directory;
    const person = await dir.person(personId);
    if (!person) return c.notFound();
    const { action } = await c.req.parseBody();
    const db = c.env.DB;
    if (action === 'comp_user') {
      await db
        .prepare('UPDATE people SET comp_until=? WHERE id=?')
        .bind(dir.now() + 365 * 24 * 60 * 60 * 1000, personId)
        .run();
    } else if (action === 'clear_user_comp') {
      await db.prepare('UPDATE people SET comp_until=NULL WHERE id=?').bind(personId).run();
    } else return refused(c, 'Invalid action.');
    return c.redirect('/admin', 303);
  });

  app.post('/test-alert', async (c) => {
    const admin = await adminPerson(c);
    if (!admin || c.req.header('origin') !== new URL(c.env.PUBLIC_URL).origin)
      return refused(c, 'Administrator access required.');
    const result = await deliverAlert(c.env, {
      key: 'test',
      always: true,
      subject: 'test alert',
      text: `Alerts from ${c.env.PUBLIC_URL} reach you.`,
    });
    return respond(
      c,
      200,
      page(
        'Scorebug admin',
        html`<h1>Test alert</h1>
          <p class="lede">Result: ${result}</p>
          <p><a href="/admin">Back to the admin page</a></p>`,
      ),
    );
  });

  app.get('/', async (c) => {
    const admin = await adminPerson(c);
    if (!admin) {
      const verifier = randomToken();
      setCookie(c, VERIFIER_COOKIE, verifier, {
        secure: true,
        httpOnly: true,
        // Lax: it must ride Google's top-level redirect back to the callback.
        sameSite: 'Lax',
        path: CALLBACK_PATH,
        maxAge: 10 * 60,
      });
      const query = new URLSearchParams({ purpose: 'admin', challenge: sha256Base64url(verifier) });
      return c.redirect(`/v1/auth/google/start?${query}`, 302);
    }
    const teams = await c.var.directory.teamsWithCounts();
    const now = c.var.directory.now();
    const enforced = isBillingEnforced(c.env);
    const plans = new Map(
      await Promise.all(
        teams.map(
          async (team) =>
            [team.id, await resolveTeamPlan(c.env.DB, team.id, now, enforced)] as const,
        ),
      ),
    );
    const { results: reports } = await c.env.DB.prepare(
      'SELECT team_id,reason,reported_at FROM safety_reports ORDER BY reported_at',
    ).all<{ team_id: string; reason: string; reported_at: number }>();
    const { results: members } = await c.env.DB.prepare(
      `SELECT m.team_id,p.id,p.name,p.suspended_at,m.role FROM memberships m JOIN people p ON p.id=m.person_id
      ORDER BY m.team_id,m.role DESC`,
    ).all<{
      team_id: string;
      id: string;
      name: string | null;
      suspended_at: number | null;
      role: string;
    }>();
    const { results: people } = await c.env.DB.prepare(
      `SELECT p.id, p.name, p.email, p.age_band, p.suspended_at, p.comp_until,
        (SELECT COUNT(*) FROM memberships m WHERE m.person_id=p.id AND m.role='owner') AS owned_teams
      FROM people p ORDER BY p.created_at DESC, p.id`,
    ).all<{
      id: string;
      name: string | null;
      email: string | null;
      age_band: string | null;
      suspended_at: number | null;
      comp_until: number | null;
      owned_teams: number;
    }>();
    const entitlements = new Map(
      await Promise.all(
        people.map(async (p) => [p.id, await personEntitlement(c.env.DB, p.id, now)] as const),
      ),
    );
    const date = (iso: string) => iso.slice(0, 10);
    const planLabel = (teamId: string) => {
      const plan = plans.get(teamId);
      if (!plan) return 'Free';
      if (plan.source === 'comp')
        return `Pro (Comp until ${plan.compUntil ? date(plan.compUntil) : '—'})`;
      if (plan.source === 'subscription')
        return `${plan.tier === 'pro' ? 'Pro' : 'HD'} (${plan.planKey ?? 'Sub'})`;
      if (plan.source === 'trial') return 'Trial available';
      return 'Free (trial used)';
    };
    const userPlanLabel = (personId: string) => {
      const ent = entitlements.get(personId);
      if (!ent || !ent.active) return 'Free';
      if (ent.source === 'comp')
        return `Pro (User comp until ${ent.expiresAt ? date(ent.expiresAt) : '—'})`;
      const source = ent.source === 'stripe' ? 'Stripe' : 'Apple';
      const tier = ent.tier === 'pro' ? 'Pro' : 'HD';
      return `${tier} (${source}${ent.planKey ? ` · ${ent.planKey}` : ''})`;
    };
    return respond(
      c,
      200,
      page(
        'Scorebug admin',
        html`<h1>Scorebug admin</h1>
          <p class="lede">Signed in as ${admin.email}</p>
          <section>
            <h2>Alerts</h2>
            <form method="post" action="/admin/test-alert">
              <button>Send a test alert</button>
            </form>
          </section>
          <section>
            <h2>Open reports (${reports.length})</h2>
            ${reports.map((r) => html`<p><a href="#team-${r.team_id}">${teams.find((t) => t.id === r.team_id)?.name}</a> · ${r.reason} · ${new Date(r.reported_at).toISOString()}</p>`)}
          </section>
          <section>
            <h2>Teams (${teams.length})</h2>
            ${
              teams.length === 0
                ? html`<p class="empty">No teams yet.</p>`
                : html`<table>
                    <thead>
                      <tr>
                        <th>Team</th>
                        <th>Short name</th>
                        <th>Members</th>
                        <th>Owners</th>
                        <th>Plan</th>
                        <th>Created</th>
                        <th>Safety</th>
                      </tr>
                    </thead>
                    <tbody>
                      ${teams.map(
                        (team) =>
                          html`<tr>
                            <td>${team.name}</td>
                            <td>${team.shortName}</td>
                            <td>${team.members}</td>
                            <td>${team.owners}</td>
                            <td>${planLabel(team.id)}</td>
                            <td>${date(team.createdAt)}</td>
                            <td id="team-${team.id}">
                              <details>
                                <summary>
                                  ${team.paused ? 'Paused' : 'Review'} · ${team.slug}
                                </summary>
                                <form method="post" action="/admin/moderate/${team.id}">
                                  <button name="action" value="${team.paused ? 'resume' : 'pause'}">
                                    ${team.paused ? 'Resume team' : 'Hide team and stop stream'}
                                  </button>
                                  <button name="action" value="resolve">
                                    Clear reviewed reports
                                  </button>
                                  <button name="action" value="comp">Comp 1 year</button>
                                  ${
                                    team.compUntil
                                      ? html`<button name="action" value="clear_comp">
                                          Clear comp
                                        </button>`
                                      : ''
                                  }
                                </form>
                                ${members
                                  .filter((m) => m.team_id === team.id)
                                  .map(
                                    (m) =>
                                      html` <form method="post" action="/admin/moderate/${team.id}">
                                        <p>${m.name ?? 'Unnamed'} · ${m.role} · ${m.id}</p>
                                        <input type="hidden" name="person" value="${m.id}" />
                                        <button
                                          name="action"
                                          value="${m.suspended_at ? 'restore' : 'suspend'}"
                                        >
                                          ${m.suspended_at ? 'Restore account' : 'Suspend account and stop this stream'}
                                        </button>
                                      </form>`,
                                  )}
                              </details>
                            </td>
                          </tr>`,
                      )}
                    </tbody>
                  </table>`
            }
          </section>
          <section>
            <h2>People (${people.length})</h2>
            ${
              people.length === 0
                ? html`<p class="empty">No people yet.</p>`
                : html`<table>
                    <thead>
                      <tr>
                        <th>Person</th>
                        <th>Owned teams</th>
                        <th>Plan</th>
                        <th>Comp</th>
                      </tr>
                    </thead>
                    <tbody>
                      ${people.map(
                        (p) =>
                          html`<tr>
                            <td>
                              ${p.name ?? p.email ?? p.id}${p.email && p.name ? ` · ${p.email}` : ''}
                            </td>
                            <td>${p.owned_teams}</td>
                            <td>${userPlanLabel(p.id)}</td>
                            <td>
                              <form method="post" action="/admin/people/${p.id}">
                                <button name="action" value="comp_user">Comp user 1 yr</button>
                                ${
                                  p.comp_until
                                    ? html`<button name="action" value="clear_user_comp">
                                        Clear user comp
                                      </button>`
                                    : ''
                                }
                              </form>
                            </td>
                          </tr>`,
                      )}
                    </tbody>
                  </table>`
            }
          </section>`,
      ),
    );
  });

  return app;
}
