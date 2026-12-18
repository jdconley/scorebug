import { DurableObject, waitUntil } from 'cloudflare:workers';
import type { Env } from './env.js';

/** On a domain with Cloudflare Email Routing; `send_email` in wrangler.jsonc allows only it. */
const ALERT_FROM = 'alerts@conleychaos.com';
/** One fault (a `key`) emails at most once in this long. */
export const REPEAT_MS = 60 * 60 * 1000;
const DAY_MS = 24 * 60 * 60 * 1000;
/** At most this many failure alerts in any 24 hours, whatever their keys. */
export const DAILY_CAP = 30;
/** Waits before the second and third tries at sending an email. */
const RETRY_MS = [500, 2000];

export type Alert = {
  /** The fault: alerts with the same key are rate-limited together. */
  key: string;
  subject: string;
  text: string;
  /** Never rate-limited, and not counted in the daily cap: a safety report. */
  always?: boolean;
};
export type AlertResult = 'sent' | 'muted' | 'not_configured' | `failed: ${string}`;
export type AlertMailer = (subject: string, text: string) => Promise<unknown>;

let override: AlertMailer | undefined;
/** Tests only (the Worker and its objects run in one isolate there). */
export function setAlertMailerForTests(mailer: AlertMailer | undefined) {
  override = mailer;
}

/** Emails the owner, or null until the ALERT_EMAIL secret is set. */
export function alertMailer(env: Pick<Env, 'ALERT_EMAIL' | 'EMAIL'>): AlertMailer | null {
  if (override) return override;
  const to = env.ALERT_EMAIL;
  if (!to) return null;
  return (subject, text) =>
    env.EMAIL.send({ from: { name: 'Scorebug alerts', email: ALERT_FROM }, to, subject, text });
}

/**
 * Tell the owner about a problem, in the background. Never throws and never delays the caller:
 * a failed alert is only logged.
 */
export function raiseAlert(env: Env, alert: Alert | Promise<Alert>): void {
  const work = (async () => {
    const ready = await alert;
    const result = await deliverAlert(env, ready);
    if (result !== 'sent' && result !== 'muted')
      console.error('alert_undelivered', ready.key, result);
  })().catch((error: unknown) => console.error('alert_undelivered', String(error)));
  try {
    waitUntil(work);
  } catch {
    // No request to extend (a unit test); the work runs anyway.
  }
}

/** Send now and say what happened. */
export function deliverAlert(env: Env, alert: Alert): Promise<AlertResult> {
  return env.ALERTS.getByName('owner').deliver(alert);
}

/**
 * The one object every alert goes through, so its limits hold across all Worker instances. Not
 * in D1: a D1 outage is one of the faults it reports.
 */
export class AlertObject extends DurableObject<Env> {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.storage.sql.exec(
      `CREATE TABLE IF NOT EXISTS sent(
        id INTEGER PRIMARY KEY, key TEXT NOT NULL, at INTEGER NOT NULL, muted INTEGER NOT NULL DEFAULT 0)`,
    );
  }

  async deliver(alert: Alert): Promise<AlertResult> {
    const mailer = alertMailer(this.env);
    if (!mailer) return 'not_configured';
    const sql = this.ctx.storage.sql;
    let text = alert.text;
    let id: number | null = null;
    if (!alert.always) {
      // No await from the checks to the insert: two alerts at once cannot both pass.
      const now = Date.now();
      sql.exec('DELETE FROM sent WHERE at<=?', now - DAY_MS);
      const [last] = sql
        .exec<{ id: number; at: number; muted: number }>(
          'SELECT id,at,muted FROM sent WHERE key=? ORDER BY id DESC LIMIT 1',
          alert.key,
        )
        .toArray();
      if (last && now - last.at < REPEAT_MS) {
        sql.exec('UPDATE sent SET muted=muted+1 WHERE id=?', last.id);
        return 'muted';
      }
      const { n } = sql.exec<{ n: number }>('SELECT COUNT(*) AS n FROM sent').one();
      if (n >= DAILY_CAP) return 'muted';
      if (last?.muted) text += `\n\nThis happened ${last.muted} more times since the last email.`;
      if (n === DAILY_CAP - 1)
        text += `\n\nThat is ${DAILY_CAP} failure alerts in 24 hours. More are muted until some are a day old. Safety reports still come through.`;
      id = sql
        .exec<{ id: number }>('INSERT INTO sent(key,at) VALUES(?,?) RETURNING id', alert.key, now)
        .one().id;
    }
    // Team names are typed by people: one line, no control characters.
    const subject = `Scorebug: ${alert.subject.replace(/[\p{Cc}\s]+/gu, ' ')}`.slice(0, 150);
    for (let attempt = 0; ; attempt++) {
      try {
        await mailer(subject, text);
        return 'sent';
      } catch (error) {
        const wait = RETRY_MS[attempt];
        if (wait === undefined) {
          // Not told yet: the next time it happens tries again.
          if (id !== null) sql.exec('DELETE FROM sent WHERE id=?', id);
          return `failed: ${String(error)}`;
        }
        await new Promise((resolve) => setTimeout(resolve, wait));
      }
    }
  }
}
