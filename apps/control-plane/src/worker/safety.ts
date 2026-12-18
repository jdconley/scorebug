import { Hono } from 'hono';
import { html } from 'hono/html';
import { raiseAlert } from './alerts.js';
import type { AppEnv } from './env.js';
import { limited } from './http.js';
import { page, PUBLIC_HEADERS, CONTACT_EMAIL } from './site.js';

const reasons = [
  'Child safety',
  'Permission to film',
  'Harassment',
  'Inappropriate content',
  'Other',
];
const headers = {
  ...PUBLIC_HEADERS,
  'Cache-Control': 'no-store',
  // Not no-referrer: browsers then post this page's forms with `Origin: null`, which we refuse.
  'Referrer-Policy': 'same-origin',
  'Content-Security-Policy': PUBLIC_HEADERS['Content-Security-Policy'].replace(
    "form-action 'none'",
    "form-action 'self'",
  ),
};

/** Viewers can flag a stream without an account or uploading identifying information. */
export function safetyRoutes() {
  const app = new Hono<AppEnv>();
  app.on(['GET', 'POST'], '/support/report/:slug', async (c) => {
    const slug = c.req.param('slug');
    if (!/^[a-z0-9-]{3,40}$/.test(slug)) return c.notFound();
    const team = (await c.var.directory.teamBySlug(slug))?.team;
    if (!team) return c.notFound();
    const sent = c.req.method === 'POST';
    if (sent) {
      if (c.req.header('origin') !== new URL(c.env.PUBLIC_URL).origin) return c.body(null, 403);
      const limit = await limited(c, c.env.REDEEM_LIMIT, 'safety');
      if (limit) return limit;
      const reason = (await c.req.parseBody()).reason;
      if (typeof reason !== 'string' || !reasons.includes(reason)) return c.body(null, 400);
      const inserted = await c.env.DB.prepare(
        'INSERT OR IGNORE INTO safety_reports(team_id,reason,reported_at) VALUES(?,?,?)',
      )
        .bind(team.id, reason, c.var.directory.now())
        .run();
      // A repeat of a report still open for this team adds nothing to review.
      if (inserted.meta.changes > 0)
        raiseAlert(c.env, {
          key: 'safety_report',
          always: true,
          subject: `${reason === 'Child safety' ? 'CHILD SAFETY report' : `safety report (${reason})`}: ${team.name}`,
          text: `A viewer reported a team.\n\nCategory: ${reason}\nTeam: ${team.name}\n\nReview it: ${c.env.PUBLIC_URL}/admin#team-${team.id}`,
        });
    }
    return c.html(
      page(
        c,
        {
          title: 'Report a concern · Scorebug Live',
          description: 'Report a stream or team.',
          path: c.req.path,
          noindex: true,
        },
        html`<h1>${sent ? 'Report received' : 'Report a concern'}</h1>
          <p>${team.name}</p>
          ${
            sent
              ? html`<p>Your report is in the review queue.</p>`
              : html` <form method="post">
                  <fieldset>
                    <legend>What should we review?</legend>
                    ${reasons.map(
                      (reason) =>
                        html`<p>
                          <label
                            ><input required type="radio" name="reason" value="${reason}" />
                            ${reason}</label
                          >
                        </p>`,
                    )}
                  </fieldset>
                  <p><button class="button" type="submit">Send report</button></p>
                </form>`
          }
          <p>
            For a removal request or more details, email
            <a href="mailto:${CONTACT_EMAIL}">${CONTACT_EMAIL}</a> with the team link and time.
            Please don’t send footage of children.
          </p>
          <p>If someone is in immediate danger, contact local emergency services.</p>`,
      ),
      200,
      headers,
    );
  });
  return app;
}
