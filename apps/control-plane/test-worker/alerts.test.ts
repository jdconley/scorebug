import {
  createExecutionContext,
  createScheduledController,
  env,
  runDurableObjectAlarm,
  runInDurableObject,
  waitOnExecutionContext,
} from 'cloudflare:test';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import {
  alertMailer,
  DAILY_CAP,
  deliverAlert,
  raiseAlert,
  REPEAT_MS,
  setAlertMailerForTests,
} from '../src/worker/alerts.js';
import type { Env } from '../src/worker/env.js';
import worker from '../src/worker/index.js';
import { STALLED_MS } from '../src/worker/team-stream.js';
import { resetFakes, type Fakes } from './fake-media.js';
import { connectYouTube, harness, liveReadyTeam, ownerWithTeam, type Harness } from './helpers.js';

type Mail = { subject: string; text: string };
let h: Harness;
let fakes: Fakes;
let mails: Mail[];
/** How many sends fail before one works. */
let failures: number;
beforeEach(() => {
  h = harness();
  fakes = resetFakes();
  mails = [];
  failures = 0;
  setAlertMailerForTests(async (subject, text) => {
    if (failures > 0) {
      failures--;
      throw new Error('mail_down');
    }
    mails.push({ subject, text });
  });
});
afterEach(() => setAlertMailerForTests(undefined));

const ORIGIN = 'https://scorebug.live';
const alerts = () => env.ALERTS.getByName('owner');
const fault = (key = 'fault') => ({ key, subject: 'a fault', text: 'Details.' });
/** Alerts go out in the background. */
const mailed = (n: number) => vi.waitFor(() => expect(mails).toHaveLength(n), { timeout: 5000 });
/** Wait long enough that an alert that should not come would have. */
const quiet = async () => {
  await new Promise((resolve) => setTimeout(resolve, 300));
};
/** As if every alert so far went out `ms` earlier. */
const age = (ms: number) =>
  runInDurableObject(alerts(), (_object, state) => {
    state.storage.sql.exec('UPDATE sent SET at=at-?', ms);
  });

type Person = { token: string; teamId: string };
const start = (who: Person) =>
  h.json(`/v1/teams/${who.teamId}/stream/start`, {}, { headers: h.auth(who.token) });
const alarm = (who: Person) => runDurableObjectAlarm(env.TEAM.getByName(who.teamId));
const fillService = async () => {
  const now = Date.now();
  for (let i = 0; i < Number(env.LIVE_STREAM_CAP); i++)
    await env.DB.prepare('INSERT INTO live_slots VALUES(?,?,?,?)')
      .bind(`other-${i}`, 't', now, now)
      .run();
};
async function editStream(teamId: string, change: (row: Record<string, any>) => void) {
  await runInDurableObject(env.TEAM.getByName(teamId), (_object, state) => {
    const { data } = state.storage.sql
      .exec<{ data: string }>('SELECT data FROM team_stream WHERE id=1')
      .one();
    const row = JSON.parse(data);
    change(row);
    state.storage.sql.exec('UPDATE team_stream SET data=? WHERE id=1', JSON.stringify(row));
  });
}

// ------------------------------------------------------------- the rate limit

it('one fault emails once an hour, then says how often it happened', async () => {
  const results = await Promise.all(Array.from({ length: 100 }, () => deliverAlert(env, fault())));
  expect(results.filter((result) => result === 'sent')).toHaveLength(1);
  expect(results.filter((result) => result === 'muted')).toHaveLength(99);
  expect(mails).toEqual([{ subject: 'Scorebug: a fault', text: 'Details.' }]);
  expect(await deliverAlert(env, fault('another'))).toBe('sent');

  await age(REPEAT_MS);
  expect(await deliverAlert(env, fault())).toBe('sent');
  expect(mails.at(-1)!.text).toContain('99 more times');
});

it('a day has a cap across every fault, which safety reports ignore', async () => {
  for (let i = 0; i < DAILY_CAP; i++)
    expect(await deliverAlert(env, fault(`fault-${i}`))).toBe('sent');
  expect(mails.at(-2)!.text).toBe('Details.');
  expect(mails.at(-1)!.text).toContain('More are muted');
  expect(await deliverAlert(env, fault('one-more'))).toBe('muted');
  const report = { ...fault('safety_report'), always: true };
  expect(await deliverAlert(env, report)).toBe('sent');
  expect(await deliverAlert(env, report)).toBe('sent');
  await age(24 * 60 * 60 * 1000);
  expect(await deliverAlert(env, fault('one-more'))).toBe('sent');
});

it('a failed send is tried again, and does not mute the next alert', async () => {
  failures = 2;
  expect(await deliverAlert(env, fault())).toBe('sent');
  failures = 3;
  expect(await deliverAlert(env, fault('other'))).toBe('failed: Error: mail_down');
  expect(await deliverAlert(env, fault('other'))).toBe('sent');
});

it('sends from the alerts address to ALERT_EMAIL, and not at all without it', async () => {
  setAlertMailerForTests(undefined);
  const send = vi.fn(async () => ({ messageId: 'm' }));
  const EMAIL = { send } as unknown as Env['EMAIL'];
  expect(alertMailer({ EMAIL })).toBeNull();
  await alertMailer({ EMAIL, ALERT_EMAIL: 'owner@example.com' })!('Subject', 'Text');
  expect(send).toHaveBeenCalledWith({
    from: { name: 'Scorebug alerts', email: 'alerts@conleychaos.com' },
    to: 'owner@example.com',
    subject: 'Subject',
    text: 'Text',
  });
  expect(await deliverAlert(env, fault())).toBe('not_configured');
});

// ------------------------------------------------------------- safety reports

async function report(slug: string, reason: string) {
  return h.call(`/support/report/${slug}`, {
    method: 'POST',
    headers: { origin: ORIGIN },
    body: new URLSearchParams({ reason, details: 'private words', email: 'viewer@example.com' }),
  });
}
async function slugOf(who: Person): Promise<string> {
  const response = await h.call(`/v1/teams/${who.teamId}`, { headers: h.auth(who.token) });
  return ((await response.json()) as { team: { slug: string } }).team.slug;
}

it('a safety report alerts at once, with child safety marked and nothing about the viewer', async () => {
  const owner = await ownerWithTeam(h);
  const slug = await slugOf(owner);
  expect((await report(slug, 'Child safety')).status).toBe(200);
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: CHILD SAFETY report: Wildcats');
  expect(mails[0]!.text).toContain('Category: Child safety');
  expect(mails[0]!.text).toContain('Team: Wildcats');
  expect(mails[0]!.text).toContain(`${ORIGIN}/admin#team-${owner.teamId}`);
  expect(mails[0]!.text).not.toMatch(/private words|viewer@example\.com|198\.51/);

  // Another category is a new report; the same one, still open, is not.
  expect((await report(slug, 'Harassment')).status).toBe(200);
  await mailed(2);
  expect(mails[1]!.subject).toBe('Scorebug: safety report (Harassment): Wildcats');
  expect((await report(slug, 'Child safety')).status).toBe(200);
  await quiet();
  expect(mails).toHaveLength(2);
});

it('a report is stored and answered even when the alert cannot be sent', async () => {
  const slug = await slugOf(await ownerWithTeam(h));
  const logged = vi.spyOn(console, 'error');
  failures = 3;
  expect((await report(slug, 'Child safety')).status).toBe(200);
  await vi.waitFor(
    () =>
      expect(logged).toHaveBeenCalledWith(
        'alert_undelivered',
        'safety_report',
        expect.stringContaining('mail_down'),
      ),
    { timeout: 5000 },
  );
  const row = await env.DB.prepare('SELECT COUNT(*) AS n FROM safety_reports').first();
  expect(row).toEqual({ n: 1 });
  logged.mockRestore();
});

it('an alert that cannot even be built never throws', async () => {
  const logged = vi.spyOn(console, 'error');
  raiseAlert(env, Promise.reject(new Error('no team')));
  raiseAlert({} as Env, fault());
  await vi.waitFor(() => expect(logged).toHaveBeenCalledTimes(2));
  logged.mockRestore();
});

// -------------------------------------------------------------- server errors

it('an unhandled error alerts once, naming the route but not the path', async () => {
  const broken = harness({ env: { DB: undefined as unknown as D1Database } });
  for (let i = 0; i < 5; i++)
    expect((await broken.call('/invite/SECRET99')).status).toBeLessThan(600);
  const failed = await broken.call('/v1/me', { headers: broken.auth('token') });
  expect(failed.status).toBe(500);
  expect(await failed.json()).toEqual({ error: 'internal' });
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: server error 500');
  expect(mails[0]!.text).toContain('answered 500');
  expect(mails[0]!.text).not.toContain('SECRET99');
  await broken.call('/v1/me', { headers: broken.auth('token') });
  await quiet();
  expect(mails).toHaveLength(1);
});

it('a request that works, or is refused, alerts nobody', async () => {
  expect((await h.call('/healthz')).status).toBe(200);
  expect((await h.call('/v1/me')).status).toBe(401);
  expect((await h.call('/no/such/page')).status).toBe(404);
  await quiet();
  expect(mails).toEqual([]);
});

// -------------------------------------------------------------- team streams

it('a start refused by a full service alerts as busy', async () => {
  const owner = await ownerWithTeam(h);
  await fillService();
  expect((await start(owner)).status).toBe(409);
  expect((await start(owner)).status).toBe(409);
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: stream refused, service full: Wildcats');
  expect(mails[0]!.text).toContain(`All ${env.LIVE_STREAM_CAP} live streams`);
  await quiet();
  expect(mails).toHaveLength(1);
});

it('a start that Stream refuses alerts', async () => {
  const owner = await ownerWithTeam(h);
  fakes.stream.failCreate = true;
  expect((await start(owner)).status).toBe(409);
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: stream failed to start: Wildcats');
  expect(mails[0]!.text).toContain(`${ORIGIN}/admin#team-${owner.teamId}`);
});

it('a container that does not start alerts', async () => {
  const owner = await ownerWithTeam(h);
  fakes.container.start = async () => {
    throw new Error('no capacity');
  };
  expect((await start(owner)).status).toBe(200);
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: stream container did not start: Wildcats');
});

it("a start only the team can fix, and an owner's own end, alert nobody", async () => {
  const owner = await liveReadyTeam(h);
  fakes.youtube.revoked.add('refresh-owner');
  const refused = await start(owner);
  expect(await refused.json()).toEqual({ error: 'youtube_needs_reconnect' });
  fakes.youtube.revoked.clear();
  await connectYouTube(h, owner.token, { refreshToken: 'refresh-owner' });
  expect((await start(owner)).status).toBe(200);
  await alarm(owner);
  await h.json(`/v1/teams/${owner.teamId}/stream/end`, {}, { headers: h.auth(owner.token) });
  await quiet();
  expect(mails).toEqual([]);
});

it('a container that dies mid-stream alerts once, and the stream restarts', async () => {
  const owner = await ownerWithTeam(h);
  await start(owner);
  for (let i = 0; i < 3; i++) {
    fakes.container.running = false;
    await alarm(owner);
    expect(fakes.container.running).toBe(true);
  }
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: stream died and is restarting: Wildcats');
  await quiet();
  expect(mails).toHaveLength(1);
});

it('a stream that never goes live, or goes silent, alerts', async () => {
  const owner = await ownerWithTeam(h);
  await start(owner);
  await alarm(owner);
  await quiet();
  expect(mails).toEqual([]);
  await editStream(owner.teamId, (row) => (row.startedAt -= STALLED_MS));
  await alarm(owner);
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: stream never went live: Wildcats');

  await age(REPEAT_MS);
  await editStream(owner.teamId, (row) => {
    row.state = 'live';
    row.workerStatus = { report: {}, at: Date.now() };
  });
  await alarm(owner);
  await quiet();
  expect(mails).toHaveLength(1);
  await editStream(owner.teamId, (row) => (row.workerStatus.at -= STALLED_MS));
  await alarm(owner);
  await mailed(2);
  expect(mails[1]!.subject).toBe('Scorebug: stream went silent: Wildcats');
});

// ------------------------------------------------------------ the daily sweep

async function daily(over: Partial<Env> = {}) {
  const ctx = createExecutionContext();
  await worker.scheduled!(createScheduledController(), { ...env, ...over }, ctx);
  return waitOnExecutionContext(ctx).then(
    () => 'ok',
    (error: unknown) => String(error),
  );
}

it('a sweep that works is silent', async () => {
  expect(await daily()).toBe('ok');
  await quiet();
  expect(mails).toEqual([]);
});

it('a sweep that stops, or cannot list Stream inputs, alerts', async () => {
  await daily({ DB: undefined as unknown as D1Database });
  await mailed(1);
  expect(mails[0]!.subject).toBe('Scorebug: the daily sweep failed');
  expect(mails[0]!.text).toContain('The sweep stopped with an error');

  await age(REPEAT_MS);
  fakes.stream.listInputs = async () => {
    throw new Error('stream_unavailable');
  };
  await daily();
  await mailed(2);
  expect(mails[1]!.text).toContain('Cloudflare Stream would not list its inputs');
});
