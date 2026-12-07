import { applyD1Migrations, env } from 'cloudflare:test';
import { expect, it } from 'vitest';

it('0005 keeps existing Google people, their teams and sessions', async () => {
  // Back to an empty database: the setup file has already applied every migration.
  const { results: tables } = await env.DB.prepare(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%'",
  ).all<{ name: string }>();
  await env.DB.batch([
    env.DB.prepare('PRAGMA defer_foreign_keys = on'),
    ...tables.map((t) => env.DB.prepare(`DROP TABLE "${t.name}"`)),
  ]);
  const before = env.TEST_MIGRATIONS.filter((m) => !m.name.startsWith('0005'));
  const accounts = env.TEST_MIGRATIONS.filter((m) => m.name.startsWith('0005'));
  await applyD1Migrations(env.DB, before);
  await env.DB.batch([
    env.DB.prepare("INSERT INTO people VALUES('p1','google-sub-1','a@example.com','A',NULL,1,1)"),
    env.DB.prepare(
      "INSERT INTO teams(id,name,short_name,color,created_at) VALUES('t1','T','T','#000000',1)",
    ),
    env.DB.prepare("INSERT INTO memberships VALUES('t1','p1','owner',1)"),
    env.DB.prepare("INSERT INTO sessions VALUES('hash','p1',NULL,1,1,NULL)"),
    env.DB.prepare("INSERT INTO auth_tickets VALUES('tk','c','p1',9,NULL)"),
  ]);
  await applyD1Migrations(env.DB, accounts);
  expect(await env.DB.prepare('SELECT * FROM people').all()).toMatchObject({
    results: [{ id: 'p1', email: 'a@example.com', name: 'A' }],
  });
  expect(
    await env.DB.prepare('SELECT provider, subject, person_id FROM identities').all(),
  ).toMatchObject({
    results: [{ provider: 'google', subject: 'google-sub-1', person_id: 'p1' }],
  });
  const fk = await env.DB.prepare('PRAGMA foreign_key_check').all();
  expect(fk.results).toEqual([]);
});

it('0006 keys live slots by stream', async () => {
  const columns = await env.DB.prepare("SELECT name FROM pragma_table_info('live_slots')").all<{
    name: string;
  }>();
  const names = columns.results.map((column) => column.name);
  expect(names).toContain('stream_id');
  expect(names).not.toContain('game_id');
});
