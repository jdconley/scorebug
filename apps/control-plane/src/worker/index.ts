import { purgeAgentOAuth } from './agent-oauth.js';
import { raiseAlert } from './alerts.js';
import { createWorkerApp } from './app.js';
import type { Env } from './env.js';
import { realGoogle } from './google.js';
import { mediaAdapters } from './media-adapters.js';
import { sweep } from './sweep.js';

export { AlertObject } from './alerts.js';
export { TeamObject } from './team-object.js';
export { WorkerApi } from './worker-api.js';

export default {
  fetch(request, env, ctx) {
    return createWorkerApp({ env, google: realGoogle(env) }).fetch(request, env, ctx);
  },
  async scheduled(_controller, env, ctx) {
    ctx.waitUntil(daily(env));
  },
} satisfies ExportedHandler<Env>;

/** The sweep and the agent grant purge, each even if the other fails. Failures alert the owner. */
async function daily(env: Env): Promise<void> {
  const failed: string[] = [];
  const step = async (name: string, body: () => Promise<void>) => {
    try {
      await body();
    } catch (error) {
      console.error('daily_step_failed', name, String(error));
      failed.push(`${name} stopped with an error`);
    }
  };
  await Promise.all([
    step('The sweep', async () => {
      const result = await sweep(env, mediaAdapters(env));
      console.log('sweep_done', result);
      if (result.listFailed) failed.push('Cloudflare Stream would not list its inputs');
      if (result.failedTeams > 0) failed.push(`${result.failedTeams} team(s) could not be swept`);
      if (result.failedDeletes > 0)
        failed.push(`${result.failedDeletes} leftover Stream input(s) could not be deleted`);
    }),
    step('The agent grant purge', async () => {
      const result = await purgeAgentOAuth(env);
      if (result) console.log('agent_oauth_purged', result);
    }),
  ]);
  if (failed.length === 0) return;
  raiseAlert(env, {
    key: 'daily_sweep',
    subject: 'the daily sweep failed',
    text: `${failed.map((line) => `- ${line}`).join('\n')}\n\nIt runs again tomorrow. The Worker logs in the Cloudflare dashboard have the errors (try "sweep").`,
  });
  // The cron run itself shows as failed too.
  throw new Error('daily_sweep_failed');
}
