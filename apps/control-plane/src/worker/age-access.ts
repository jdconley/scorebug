import { randomInt, randomUUID } from 'node:crypto';
import { Hono } from 'hono';
import { z } from 'zod';
import type { Directory, Person } from './directory.js';
import type { PersonEnv } from './env.js';
import { invalid, limited, readJson } from './http.js';
import { routeCodeHash } from './state.js';

const alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
const lifetime = 15 * 60_000;
export const enrollment = z.discriminatedUnion('band', [
  z.object({ band: z.literal('adult'), accept: z.literal(true) }).strict(),
  z
    .object({
      band: z.literal('teen'),
      accept: z.literal(true),
      code: z
        .string()
        .trim()
        .toUpperCase()
        .regex(/^[2-9A-HJ-NP-Z]{10}$/),
    })
    .strict(),
]);

export const eligible = (p: Person) => p.access === 'adult' || p.access === 'teen';
const digest = (secret: string, code: string) => routeCodeHash(secret, 'guardian', code);

/** A new device, an existing unclassified person, or reapproval after withdrawal.
 * The declaration can't be changed to adult by resubmitting it. */
export async function enroll(
  dir: Directory,
  secret: string,
  input: z.infer<typeof enrollment>,
  existing?: string,
) {
  const id = existing ?? randomUUID();
  const now = dir.now();
  const adult = input.band === 'adult';
  const source = adult
    ? 'SELECT NULL AS guardian_id'
    : `SELECT g.guardian_id FROM guardian_codes g JOIN people p ON p.id=g.guardian_id
      WHERE g.digest=?4 AND g.expires_at>?2 AND p.age_band='adult' AND p.suspended_at IS NULL AND p.id<>?1`;
  const sql = existing
    ? `UPDATE people SET age_band=?3, accepted_at=?2, guardian_id=approval.guardian_id
       FROM (${source}) approval WHERE id=?1 AND suspended_at IS NULL AND people.guardian_id IS NULL
       AND (age_band IS NULL OR (age_band='teen' AND ?3='teen'))
       AND (?3='adult' OR (NOT EXISTS(SELECT 1 FROM memberships WHERE person_id=?1 AND role='owner')
          AND NOT EXISTS(SELECT 1 FROM youtube_connections WHERE person_id=?1)))`
    : `INSERT INTO people(id,created_at,last_seen_at,age_band,accepted_at,guardian_id)
       SELECT ?1,?2,?2,?3,?2,guardian_id FROM (${source})`;
  const result = await dir.db
    .prepare(sql)
    .bind(id, now, input.band, ...(adult ? [] : [digest(secret, input.code)]))
    .run();
  return result.meta.changes ? dir.person(id) : null;
}

export function ageRoutes() {
  const app = new Hono<PersonEnv>();
  app.post('/access', async (c) => {
    const limit = await limited(c, c.env.REDEEM_LIMIT, 'age');
    if (limit) return limit;
    const input = await readJson(c, enrollment);
    if (!input) return invalid(c);
    const person = await enroll(c.var.directory, c.env.SERVER_SECRET, input, c.var.person.id);
    return person ? c.json({ person }) : c.json({ error: 'approval_required' }, 409);
  });
  app.use('/approvals/*', async (c, next) => {
    if (
      c.var.person.access !== 'adult' ||
      !(await c.var.directory.identities(c.var.person.id)).length
    )
      return c.json({ error: 'signed_in_adult_required' }, 403);
    await next();
  });
  app.post('/approvals/code', async (c) => {
    const limit = await limited(c, c.env.AUTH_LIMIT, 'guardian');
    if (limit) return limit;
    if (!(await readJson(c, z.object({ guardianConsent: z.literal(true) }).strict())))
      return invalid(c);
    const code = Array.from({ length: 10 }, () => alphabet[randomInt(alphabet.length)]).join('');
    const now = c.var.directory.now();
    await c.env.DB.prepare(
      `INSERT INTO guardian_codes(guardian_id,digest,issued_at,expires_at)
      VALUES(?,?,?,?) ON CONFLICT(guardian_id) DO UPDATE SET digest=excluded.digest,
      issued_at=excluded.issued_at,expires_at=excluded.expires_at`,
    )
      .bind(c.var.person.id, digest(c.env.SERVER_SECRET, code), now, now + lifetime)
      .run();
    return c.json({ code }, 201);
  });
  app.delete('/approvals/code', async (c) => {
    await c.env.DB.prepare('DELETE FROM guardian_codes WHERE guardian_id=?')
      .bind(c.var.person.id)
      .run();
    return c.body(null, 204);
  });
  app.get('/approvals/teens', async (c) => {
    const { results } = await c.env.DB.prepare(
      'SELECT id,name,accepted_at AS approvedAt FROM people WHERE guardian_id=? ORDER BY accepted_at DESC',
    )
      .bind(c.var.person.id)
      .all();
    return c.json({ teens: results });
  });
  app.delete('/approvals/teens/:id', async (c) => {
    const result = await c.env.DB.prepare(
      "UPDATE people SET guardian_id=NULL WHERE guardian_id=? AND id=? AND age_band='teen'",
    )
      .bind(c.var.person.id, c.req.param('id'))
      .run();
    return result.meta.changes ? c.body(null, 204) : c.json({ error: 'not_found' }, 404);
  });
  return app;
}
